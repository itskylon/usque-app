//! One HTTP request or one TLS tunnel per authenticated tailnet connection.
//! Only the caller's company policy and WARP dialer can provide an upstream.

use std::{convert::Infallible, future::Future, io, time::Duration};

use bytes::Bytes;
use http::{HeaderValue, Method, Request, Response, StatusCode, Uri, header};
use http_body_util::{BodyExt, Empty, combinators::UnsyncBoxBody};
use hyper::{body::Incoming, server::conn::http1, service::service_fn};
use hyper_util::rt::{TokioIo, TokioTimer};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::{sync::Mutex, task::JoinSet, time::timeout};

use crate::http_proxy::strip_hop_by_hop;

const HEADER_LIMIT: usize = 32 * 1024;
const HELLO_LIMIT: usize = 64 * 1024;
const HANDSHAKE: Duration = Duration::from_secs(10);

type Body = UnsyncBoxBody<Bytes, hyper::Error>;

fn empty(status: StatusCode) -> Response<Body> {
    let mut response = Response::new(Empty::new().map_err(|never| match never {}).boxed_unsync());
    *response.status_mut() = status;
    response
}

fn destination<B>(req: &Request<B>) -> Option<(String, u16)> {
    let headers = req.headers();
    if headers.get_all(header::HOST).iter().count() != 1
        || headers.contains_key(header::UPGRADE)
        || headers.contains_key(header::TRANSFER_ENCODING)
        || headers.contains_key(header::TRAILER)
        || headers.get_all(header::CONTENT_LENGTH).iter().count() > 1
    {
        return None;
    }
    let uri = req.uri();
    let authority = uri.authority()?.as_str();
    let (host, port) = match *req.method() {
        Method::CONNECT
            if uri.scheme().is_none()
                && uri.path_and_query().is_none()
                && !headers.contains_key(header::CONTENT_LENGTH) =>
        {
            (authority.strip_suffix(":443")?, 443)
        }
        Method::GET
        | Method::HEAD
        | Method::POST
        | Method::PUT
        | Method::PATCH
        | Method::DELETE
        | Method::OPTIONS
            if uri.scheme_str() == Some("http") && !uri.path().starts_with("//") =>
        {
            (authority.strip_suffix(":80").unwrap_or(authority), 80)
        }
        _ => return None,
    };
    let declared = headers.get(header::HOST)?.to_str().ok()?;
    if !declared.eq_ignore_ascii_case(host)
        && !declared.eq_ignore_ascii_case(&format!("{host}:{port}"))
    {
        return None;
    }
    // Keep the same DNS syntax and numeric-host checks as the company list.
    // Only casing may differ from the normalized name on the wire.
    let normalized = usque_core::config::canonical_bypass_domain(host)?;
    (host.contains('.') && host.eq_ignore_ascii_case(&normalized)).then_some((normalized, port))
}

pub(super) async fn serve<S, F, Fut, T>(client: S, connect: F) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    F: FnOnce(String, u16) -> Fut + Send + 'static,
    Fut: Future<Output = io::Result<T>> + Send,
    T: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let dial = &Mutex::new(Some(connect));
    let tunnel = Mutex::new(None);
    // Dropping this set also cancels a plain HTTP upstream on revocation.
    let jobs = &Mutex::new(JoinSet::new());
    let service = service_fn(|req: Request<Incoming>| {
        let tunnel = &tunnel;
        async move {
            let Some((host, port)) = destination(&req) else {
                return Ok::<_, Infallible>(empty(StatusCode::FORBIDDEN));
            };
            let Some(connect) = dial.lock().await.take() else {
                return Ok(empty(StatusCode::FORBIDDEN));
            };
            let upstream = match timeout(Duration::from_secs(15), connect(host.clone(), port)).await
            {
                Ok(Ok(stream)) => stream,
                Ok(Err(e)) if e.kind() == io::ErrorKind::PermissionDenied => {
                    return Ok(empty(StatusCode::FORBIDDEN));
                }
                _ => return Ok(empty(StatusCode::BAD_GATEWAY)),
            };
            if port == 443 {
                *tunnel.lock().await = Some((host, upstream));
                return Ok(empty(StatusCode::OK));
            }
            let response = forward(req, host, upstream, jobs).await;
            Ok(response.unwrap_or_else(|| empty(StatusCode::BAD_GATEWAY)))
        }
    });
    let http1::Parts { io, read_buf, .. } = http1::Builder::new()
        .timer(TokioTimer::new())
        .header_read_timeout(HANDSHAKE)
        .max_buf_size(HEADER_LIMIT)
        .auto_date_header(false)
        .keep_alive(false)
        .half_close(true)
        .serve_connection(TokioIo::new(client), service)
        .without_shutdown()
        .await
        .map_err(io::Error::other)?;
    if let Some((host, mut upstream)) = tunnel.into_inner() {
        let mut client = io.into_inner();
        timeout(HANDSHAKE, async {
            let bytes = matched_hello(&mut client, read_buf, &host).await?;
            upstream.write_all(&bytes).await?;
            upstream.flush().await
        })
        .await??;
        crate::relay::copy_bidirectional(&mut client, &mut upstream).await?;
    }
    Ok(())
}

async fn forward<T: AsyncRead + AsyncWrite + Unpin + Send + 'static>(
    mut req: Request<Incoming>,
    host: String,
    upstream: T,
    jobs: &Mutex<JoinSet<hyper::Result<()>>>,
) -> Option<Response<Body>> {
    let mut parts = req.uri().clone().into_parts();
    parts.authority = None;
    parts.scheme = None;
    *req.uri_mut() = Uri::from_parts(parts).ok()?;
    strip_hop_by_hop(req.headers_mut());
    req.headers_mut().remove(header::EXPECT);
    req.headers_mut()
        .insert(header::HOST, HeaderValue::from_str(&host).ok()?);
    req.headers_mut()
        .insert(header::CONNECTION, HeaderValue::from_static("close"));
    let (mut tx, connection) = hyper::client::conn::http1::handshake(TokioIo::new(upstream))
        .await
        .ok()?;
    jobs.lock().await.spawn(connection);
    let mut response = timeout(Duration::from_secs(30), tx.send_request(req))
        .await
        .ok()?
        .ok()?;
    if response.status() == StatusCode::SWITCHING_PROTOCOLS {
        return None;
    }
    strip_hop_by_hop(response.headers_mut());
    Some(response.map(BodyExt::boxed_unsync))
}

// Inspect the ClientHello without terminating TLS. Retain bytes read ahead by
// Hyper and rustls, and release none of them until the requested SNI matches.
async fn matched_hello(
    client: &mut (impl AsyncRead + Unpin),
    prefix: Bytes,
    host: &str,
) -> io::Result<Vec<u8>> {
    let mut acceptor = rustls::server::Acceptor::default();
    let mut bytes = prefix.to_vec();
    let mut pos = 0;
    loop {
        if pos == bytes.len() {
            let remaining = HELLO_LIMIT.saturating_sub(bytes.len());
            if remaining == 0
                || (&mut *client)
                    .take(remaining as u64)
                    .read_buf(&mut bytes)
                    .await?
                    == 0
            {
                return Err(io::ErrorKind::UnexpectedEof.into());
            }
        }
        let count = acceptor.read_tls(&mut &bytes[pos..])?;
        if count == 0 {
            return Err(io::ErrorKind::InvalidData.into());
        }
        pos += count;
        if let Some(accepted) = acceptor.accept().map_err(|_| io::ErrorKind::InvalidData)? {
            let hello = accepted.client_hello();
            let matches_host = hello
                .server_name()
                .is_some_and(|sni| sni.eq_ignore_ascii_case(host));
            // HTTP/1.1 clients may omit ALPN entirely.
            let web_only = hello
                .alpn()
                .is_none_or(|mut protocols| protocols.all(|p| matches!(p, b"http/1.1" | b"h2")));
            if matches_host && web_only {
                return Ok(bytes);
            }
            return Err(io::ErrorKind::PermissionDenied.into());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{DuplexStream, duplex};

    #[test]
    fn requires_a_single_matching_dns_authority_and_a_web_port() {
        for (method, uri, host) in [
            ("CONNECT", "company.test:80", "company.test"),
            ("CONNECT", "company.test:443", "other.test"),
            ("CONNECT", "[::1]:443", "[::1]"),
            ("CONNECT", "127.1:443", "127.1"),
            ("CONNECT", "0x7f.0x1:443", "0x7f.0x1"),
            ("GET", "http://a@company.test/", "a@company.test"),
            ("GET", "http://company.test:999/", "company.test:999"),
            ("GET", "http://company.test//other.test", "company.test"),
            ("GET", "https://company.test/", "company.test"),
            ("GET", "http://-bad.company.test/", "-bad.company.test"),
            ("GET", "/relative", "company.test"),
        ] {
            let req = Request::builder()
                .method(method)
                .uri(uri)
                .header(header::HOST, host)
                .body(())
                .unwrap();
            assert_eq!(destination(&req), None, "{uri}");
        }
        let mut req = Request::get("http://company.test/").body(()).unwrap();
        assert!(destination(&req).is_none());
        req.headers_mut()
            .insert(header::HOST, HeaderValue::from_static("company.test"));
        assert_eq!(destination(&req), Some(("company.test".to_owned(), 80)));
        for key in [
            header::HOST,
            header::UPGRADE,
            header::TRANSFER_ENCODING,
            header::TRAILER,
        ] {
            let mut invalid = req.clone();
            invalid
                .headers_mut()
                .append(key, HeaderValue::from_static("company.test"));
            assert!(destination(&invalid).is_none());
        }
    }

    const CONNECT: &[u8] = b"CONNECT COMPANY.test:443 HTTP/1.1\r\nHost: company.test:443\r\n\r\n";

    #[tokio::test]
    async fn denies_policy_and_warp_failures_without_fallback() {
        for (kind, status) in [
            (io::ErrorKind::PermissionDenied, "403"),
            (io::ErrorKind::NotConnected, "502"),
        ] {
            let (mut client, server) = duplex(4096);
            client.write_all(CONNECT).await.unwrap();
            serve(server, move |host, port| async move {
                assert_eq!((host, port), ("company.test".to_string(), 443));
                Err::<DuplexStream, _>(io::Error::from(kind))
            })
            .await
            .unwrap();
            let mut response = String::new();
            client.read_to_string(&mut response).await.unwrap();
            assert!(
                response.starts_with(&format!("HTTP/1.1 {status}")),
                "{response}"
            );
        }
    }

    #[tokio::test]
    async fn plain_http_only_forwards_one_origin_request_and_strips_proxy_headers() {
        let (mut client, server) = duplex(4096);
        let (upstream, mut site) = duplex(4096);
        let proxy = tokio::spawn(serve(server, move |host, port| async move {
            assert_eq!((host, port), ("company.test".to_string(), 80));
            Ok(upstream)
        }));
        client.write_all(b"GET http://company.test:80/demo?q=1 HTTP/1.1\r\nHost: company.test\r\nProxy-Authorization: hidden\r\n\r\nGET http://other.test/ HTTP/1.1\r\nHost: other.test\r\n\r\n").await.unwrap();
        let mut buffer = [0; 4096];
        let n = timeout(Duration::from_secs(2), site.read(&mut buffer))
            .await
            .unwrap()
            .unwrap();
        let request = String::from_utf8_lossy(&buffer[..n]).to_lowercase();
        assert!(request.starts_with("get /demo?q=1 http/1.1\r\n"));
        assert!(request.contains("host: company.test\r\n"));
        assert!(!request.contains("hidden") && !request.contains("other.test"));
        site.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
            .await
            .unwrap();
        let mut response = String::new();
        client.read_to_string(&mut response).await.unwrap();
        assert!(response.ends_with("\r\n\r\nok"), "{response}");
        proxy.await.unwrap().unwrap();
        assert_eq!(site.read(&mut buffer).await.unwrap(), 0);
    }

    fn hello(name: &'static str, alpn: &[u8]) -> Vec<u8> {
        let mut config = rustls::ClientConfig::builder_with_provider(
            crate::rustls_provider::ring_provider().into(),
        )
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_root_certificates(rustls::RootCertStore::empty())
        .with_no_client_auth();
        config.alpn_protocols = vec![alpn.to_vec()];
        let mut client =
            rustls::ClientConnection::new(config.into(), name.try_into().unwrap()).unwrap();
        let mut bytes = vec![];
        client.write_tls(&mut bytes).unwrap();
        bytes
    }

    #[tokio::test]
    async fn tunnel_requires_matching_hello_before_forwarding_any_client_bytes() {
        for (payload, allowed) in [
            (hello("company.test", b"h2"), true),
            (hello("other.test", b"h2"), false),
            (hello("company.test", b"mqtt"), false),
            (hello("127.0.0.1", b"http/1.1"), false),
            (b"SSH-2.0\r\n".to_vec(), false),
        ] {
            let (mut client, server) = duplex(4096);
            let (upstream, mut site) = duplex(4096);
            client.write_all(CONNECT).await.unwrap();
            client.write_all(&payload).await.unwrap();
            client.shutdown().await.unwrap();
            site.shutdown().await.unwrap();
            let result = serve(server, move |_, _| async move { Ok(upstream) }).await;
            assert_eq!(result.is_ok(), allowed, "{result:?}");
            let mut forwarded = Vec::new();
            site.read_to_end(&mut forwarded).await.unwrap();
            assert_eq!(forwarded, if allowed { payload } else { vec![] });
        }
    }

    #[tokio::test]
    async fn fragmented_hello_retains_read_ahead_exactly_once() {
        let bytes = hello("company.test", b"http/1.1");
        let mut rest = &bytes[3..];
        let prefix = Bytes::copy_from_slice(&bytes[..3]);
        assert_eq!(
            matched_hello(&mut rest, prefix, "company.test")
                .await
                .unwrap(),
            bytes
        );
    }

    #[tokio::test(start_paused = true)]
    async fn partial_headers_and_silent_tls_clients_time_out() {
        let (mut client, server) = duplex(4096);
        client.write_all(b"CONNECT com").await.unwrap();
        let never = |_, _| -> std::future::Ready<io::Result<DuplexStream>> {
            panic!("incomplete headers must not dial")
        };
        assert!(serve(server, never).await.is_err());

        let (mut client, server) = duplex(4096);
        let (upstream, _site) = duplex(4096);
        client.write_all(CONNECT).await.unwrap();
        let err = serve(server, move |_, _| async move { Ok(upstream) })
            .await
            .unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::TimedOut);
    }
}
