//! One loopback listener for SOCKS5 CONNECT, HTTP CONNECT and plain HTTP.

use crate::{Snapshot, Stream, request_log};
use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Method, Request, Response, StatusCode, Uri, header};
use http_body_util::{BodyExt, Empty, combinators::UnsyncBoxBody};
use hyper::{body::Incoming, server::conn::http1, service::service_fn};
use hyper_util::rt::{TokioIo, TokioTimer};
use std::{
    convert::Infallible,
    io,
    net::{Ipv4Addr, Ipv6Addr},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt, copy},
    net::TcpStream,
    sync::{Mutex, watch},
    task::JoinSet,
    time::{Instant, timeout, timeout_at},
};

const HANDSHAKE: Duration = Duration::from_secs(12);
const DRAIN: Duration = Duration::from_secs(30);
const HEADER_LIMIT: usize = 64 * 1024;

pub(crate) async fn handle(
    client: TcpStream,
    current: watch::Receiver<Arc<Snapshot>>,
) -> io::Result<()> {
    let entry = request_log::begin(&client);
    entry.clone().run(serve(client, current, &entry)).await
}

async fn serve(
    mut client: TcpStream,
    current: watch::Receiver<Arc<Snapshot>>,
    entry: &request_log::Entry,
) -> io::Result<()> {
    let deadline = Instant::now() + HANDSHAKE;
    let mut first = [0];
    if timeout_at(deadline, client.peek(&mut first)).await?? == 0 {
        return Ok(());
    }
    if first[0] == 5 {
        let (host, port) = timeout_at(deadline, socks_request(&mut client)).await??;
        let snapshot = current.borrow().clone();
        let upstream = snapshot.dial_logged(&host, port, entry).await;
        socks_reply(&mut client, u8::from(upstream.is_err())).await?;
        return relay(client, upstream?).await;
    }

    // Keep ownership of both directions for the lifetime of this accepted socket.
    // Dropping the set also cancels a plain HTTP upstream on client disconnect.
    let jobs = Mutex::new(JoinSet::new());
    let tunnel = Mutex::new(None);
    let service = service_fn(|req| {
        let snapshot = current.borrow().clone();
        http_request(req, snapshot, &tunnel, &jobs, entry)
    });
    let http1::Parts { io, read_buf, .. } = http1::Builder::new()
        .timer(TokioTimer::new())
        .header_read_timeout(deadline.saturating_duration_since(Instant::now()))
        .max_buf_size(HEADER_LIMIT)
        .auto_date_header(false)
        .keep_alive(false)
        .half_close(true)
        .serve_connection(TokioIo::new(client), service)
        .without_shutdown()
        .await
        .map_err(io::Error::other)?;
    if let Some(mut upstream) = tunnel.into_inner() {
        // CONNECT clients can send their TLS hello alongside the HTTP headers.
        if !read_buf.is_empty() {
            timeout(DRAIN, async {
                upstream.write_all(&read_buf).await?;
                upstream.flush().await
            })
            .await??;
        }
        relay(io.into_inner(), upstream).await?;
    }
    Ok(())
}

async fn relay(mut client: TcpStream, mut upstream: Stream) -> io::Result<()> {
    let (mut reader, mut writer) = client.split();
    let (mut remote, mut sink) = tokio::io::split(&mut upstream);
    let download = copy(&mut remote, &mut writer);
    tokio::pin!(download);
    tokio::select! {
        result = &mut download => { result?; }
        result = copy(&mut reader, &mut sink) => {
            result?;
            timeout(DRAIN, async {
                sink.shutdown().await?;
                download.await
            }).await??;
        }
    }
    Ok(())
}

async fn socks_reply(client: &mut TcpStream, status: u8) -> io::Result<()> {
    client.write_all(&[5, status, 0, 1, 0, 0, 0, 0, 0, 0]).await
}

async fn socks_request(client: &mut TcpStream) -> io::Result<(String, u16)> {
    let invalid = || io::Error::from(io::ErrorKind::InvalidData);
    if client.read_u8().await? != 5 {
        return Err(invalid());
    }
    let mut methods = [0; 255];
    let methods = &mut methods[..usize::from(client.read_u8().await?)];
    client.read_exact(methods).await?;
    if !methods.contains(&0) {
        client.write_all(&[5, 255]).await?;
        return Err(invalid());
    }
    client.write_all(&[5, 0]).await?;
    let mut request = [0; 4];
    client.read_exact(&mut request).await?;
    if request[..3] != [5, 1, 0] {
        socks_reply(client, 7).await?;
        return Err(invalid());
    }
    let host = match request[3] {
        1 => Ipv4Addr::from(client.read_u32().await?).to_string(),
        4 => Ipv6Addr::from(client.read_u128().await?).to_string(),
        3 => {
            let len = usize::from(client.read_u8().await?);
            let mut name = vec![0; len];
            client.read_exact(&mut name).await?;
            String::from_utf8(name).map_err(|_| invalid())?
        }
        _ => {
            socks_reply(client, 8).await?;
            return Err(invalid());
        }
    };
    Ok((host, client.read_u16().await?))
}

type Body = UnsyncBoxBody<Bytes, hyper::Error>;

fn empty(status: StatusCode) -> Response<Body> {
    let mut response = Response::new(Empty::new().map_err(|never| match never {}).boxed_unsync());
    *response.status_mut() = status;
    response
}

fn destination(uri: &Uri, connect: bool) -> Option<(&str, u16)> {
    let authority = uri.authority()?;
    if authority.as_str().contains('@') {
        return None;
    }
    let port = if connect {
        if uri.scheme().is_some() || uri.path_and_query().is_some() {
            return None;
        }
        authority.port_u16()?
    } else {
        if uri.scheme_str() != Some("http") {
            return None;
        }
        if authority.as_str() == authority.host() {
            80
        } else {
            authority.port_u16()?
        }
    };
    let host = authority.host();
    Some((
        host.strip_prefix('[')
            .and_then(|s| s.strip_suffix(']'))
            .unwrap_or(host),
        port,
    ))
}

fn strip_hop_headers(headers: &mut HeaderMap) {
    let names: Vec<_> = headers
        .get_all(header::CONNECTION)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|s| s.split(','))
        .filter_map(|s| s.trim().parse::<http::HeaderName>().ok())
        .collect();
    for name in names {
        headers.remove(name);
    }
    for name in [
        "proxy-authorization",
        "proxy-authenticate",
        "proxy-connection",
        "connection",
        "keep-alive",
        "upgrade",
        "te",
        "trailer",
        "transfer-encoding",
        "expect",
    ] {
        headers.remove(name);
    }
}

fn filtered(body: Incoming) -> Body {
    body.map_frame(|mut frame| {
        if let Some(trailers) = frame.trailers_mut() {
            strip_hop_headers(trailers);
        }
        frame
    })
    .boxed_unsync()
}

async fn http_request(
    req: Request<Incoming>,
    snapshot: Arc<Snapshot>,
    tunnel: &Mutex<Option<Stream>>,
    jobs: &Mutex<JoinSet<Result<(), hyper::Error>>>,
    entry: &request_log::Entry,
) -> Result<Response<Body>, Infallible> {
    let connect = req.method() == Method::CONNECT;
    let Some((host, port)) = destination(req.uri(), connect) else {
        entry.fail("invalid HTTP request");
        return Ok(empty(StatusCode::BAD_REQUEST));
    };
    let Ok(upstream) = snapshot.dial_logged(host, port, entry).await else {
        return Ok(empty(StatusCode::BAD_GATEWAY));
    };
    if connect {
        *tunnel.lock().await = Some(upstream);
        let mut response = empty(StatusCode::OK);
        response
            .extensions_mut()
            .insert(hyper::ext::ReasonPhrase::from_static(
                b"Connection Established",
            ));
        return Ok(response);
    }

    // Exactly one request per policy decision. Rebuild origin form and Host from
    // the absolute URI, never from a second client-supplied routing hint.
    let (mut parts, body) = req.into_parts();
    strip_hop_headers(&mut parts.headers);
    let mut uri = parts.uri.into_parts();
    let Some(authority) = uri.authority.take() else {
        entry.fail("invalid HTTP request");
        return Ok(empty(StatusCode::BAD_REQUEST));
    };
    uri.scheme = None;
    let (Ok(host), Ok(path)) = (
        HeaderValue::from_str(authority.as_str()),
        Uri::from_parts(uri),
    ) else {
        entry.fail("invalid HTTP request");
        return Ok(empty(StatusCode::BAD_REQUEST));
    };
    parts.uri = path;
    parts.headers.insert(header::HOST, host);
    parts
        .headers
        .insert(header::CONNECTION, HeaderValue::from_static("close"));
    let req = Request::from_parts(parts, filtered(body));
    let Ok((mut tx, conn)) = hyper::client::conn::http1::handshake(TokioIo::new(upstream)).await
    else {
        entry.fail("HTTP handshake failed");
        return Ok(empty(StatusCode::BAD_GATEWAY));
    };
    jobs.lock().await.spawn(conn);
    let Ok(Ok(mut response)) = timeout(DRAIN, tx.send_request(req)).await else {
        entry.fail("HTTP exchange failed");
        return Ok(empty(StatusCode::BAD_GATEWAY));
    };
    strip_hop_headers(response.headers_mut());
    Ok(response.map(filtered))
}

#[cfg(test)]
mod tests;
