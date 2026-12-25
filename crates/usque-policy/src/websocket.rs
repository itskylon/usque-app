//! RFC 6455 binary transport. The proxy protocol runs inside the upgraded stream.
use std::io;
use std::pin::Pin;
use std::task::{Context, Poll, ready};
use std::time::Duration;

use base64::{Engine, engine::general_purpose::STANDARD};
use bytes::Bytes;
use http::{Request, StatusCode, header, uri::Authority};
use http_body_util::Empty;
use hyper_util::rt::TokioIo;
use ring::{
    digest,
    rand::{SecureRandom, SystemRandom},
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream, ReadBuf};
use tokio::sync::Mutex;
use tokio::task::JoinHandle;
use tokio::time::timeout;

use crate::Stream;

const CHUNK: usize = 16 * 1024;
const MAX_MESSAGE: u64 = 16 * 1024 * 1024;
const BINARY: u8 = 2;
const CLOSE: u8 = 8;
const PING: u8 = 9;
const PONG: u8 = 10;

fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid WebSocket transport")
}

fn random<const N: usize>() -> io::Result<[u8; N]> {
    let mut bytes = [0; N];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| io::Error::other("WebSocket RNG"))?;
    Ok(bytes)
}

fn accept_key(key: &str) -> String {
    let challenge = format!("{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    STANDARD.encode(digest::digest(
        &digest::SHA1_FOR_LEGACY_USE_ONLY,
        challenge.as_bytes(),
    ))
}

pub(crate) async fn connect(stream: Stream, authority: &str, path: &str) -> io::Result<Stream> {
    let path = if path.is_empty() { "/" } else { path };
    if authority.len() > 512
        || authority.contains('@')
        || authority.parse::<Authority>().is_err()
        || !path.starts_with('/')
        || path.len() > 8192
        || path.contains('#')
        || !path.bytes().all(|b| b.is_ascii_graphic())
    {
        return Err(invalid());
    }
    let key = STANDARD.encode(random::<16>()?);
    let request = Request::get(path)
        .header(header::HOST, authority)
        .header(header::CONNECTION, "Upgrade")
        .header(header::UPGRADE, "websocket")
        .header(header::SEC_WEBSOCKET_VERSION, "13")
        .header(header::SEC_WEBSOCKET_KEY, &key)
        .body(Empty::<Bytes>::new())
        .map_err(|_| invalid())?;
    let (mut sender, conn) = hyper::client::conn::http1::Builder::new()
        .max_headers(64)
        .max_buf_size(16 * 1024)
        .handshake(TokioIo::new(stream))
        .await
        .map_err(|_| invalid())?;
    // Drive both futures together so a timeout also cancels the HTTP driver.
    let handshake = async {
        let response = sender.send_request(request).await.map_err(|_| invalid())?;
        let headers = response.headers();
        let connection_upgrade = headers
            .get_all(header::CONNECTION)
            .iter()
            .filter_map(|v| v.to_str().ok())
            .flat_map(|v| v.split(','))
            .any(|token| token.trim().eq_ignore_ascii_case("upgrade"));
        if response.version() != http::Version::HTTP_11
            || response.status() != StatusCode::SWITCHING_PROTOCOLS
            || !connection_upgrade
            || headers.get_all(header::UPGRADE).iter().count() != 1
            || !headers[header::UPGRADE]
                .as_bytes()
                .eq_ignore_ascii_case(b"websocket")
            || headers.get_all(header::SEC_WEBSOCKET_ACCEPT).iter().count() != 1
            || headers[header::SEC_WEBSOCKET_ACCEPT] != accept_key(&key)
            || headers.contains_key(header::SEC_WEBSOCKET_EXTENSIONS)
            || headers.contains_key(header::SEC_WEBSOCKET_PROTOCOL)
        {
            return Err(invalid());
        }
        hyper::upgrade::on(response).await.map_err(|_| invalid())
    };
    let drive = async { conn.with_upgrades().await.map_err(|_| invalid()) };
    let (_, upgraded) = tokio::try_join!(drive, handshake)?;
    let (app, pump) = tokio::io::duplex(CHUNK * 2);
    let job = tokio::spawn(bridge(TokioIo::new(upgraded), pump));
    Ok(Box::new(WebSocket {
        app,
        job: Some(job),
    }))
}

// A separate pump keeps pings responsive while the proxy is idle. Dropping the
// stream must release its socket even when a frame or a write is blocked.
struct WebSocket {
    app: DuplexStream,
    job: Option<JoinHandle<io::Result<()>>>,
}

impl Drop for WebSocket {
    fn drop(&mut self) {
        if let Some(job) = self.job.take() {
            job.abort();
        }
    }
}

impl AsyncRead for WebSocket {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let before = buf.remaining();
        ready!(Pin::new(&mut self.app).poll_read(cx, buf))?;
        if before != 0
            && before == buf.remaining()
            && let Some(job) = self.job.as_mut()
        {
            let result = ready!(Pin::new(job).poll(cx));
            self.job = None;
            result.map_err(io::Error::other)??;
        }
        Poll::Ready(Ok(()))
    }
}

impl AsyncWrite for WebSocket {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.app).poll_write(cx, bytes)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.app).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.app).poll_shutdown(cx)
    }
}

struct Writer<W> {
    io: W,
    closing: bool,
    buf: Vec<u8>,
}

impl<W: AsyncWrite + Unpin> Writer<W> {
    async fn send(&mut self, opcode: u8, payload: &[u8]) -> io::Result<()> {
        if self.closing {
            return Ok(());
        }
        self.closing = opcode == CLOSE;
        let mask = random::<4>()?;
        let buf = &mut self.buf;
        buf.clear();
        buf.push(0x80 | opcode);
        match payload.len() {
            0..=125 => buf.push(0x80 | payload.len() as u8),
            126..=CHUNK => {
                buf.push(0xfe);
                buf.extend_from_slice(&(payload.len() as u16).to_be_bytes());
            }
            _ => return Err(invalid()),
        }
        buf.extend_from_slice(&mask);
        buf.extend(
            payload
                .iter()
                .enumerate()
                .map(|(i, byte)| byte ^ mask[i % 4]),
        );
        self.io.write_all(buf).await?;
        self.io.flush().await
    }
}

async fn bridge(io: impl AsyncRead + AsyncWrite + Unpin, app: DuplexStream) -> io::Result<()> {
    let (reader, writer) = tokio::io::split(io);
    let writer = Mutex::new(Writer {
        io: writer,
        closing: false,
        buf: Vec::with_capacity(CHUNK + 8),
    });
    let (mut up, mut down) = tokio::io::split(app);
    let upload = async {
        let mut bytes = vec![0; CHUNK];
        loop {
            let n = up.read(&mut bytes).await?;
            if n == 0 {
                return writer
                    .lock()
                    .await
                    .send(CLOSE, &1000u16.to_be_bytes())
                    .await;
            }
            writer.lock().await.send(BINARY, &bytes[..n]).await?;
        }
    };
    let download = receive(tokio::io::BufReader::new(reader), &writer, &mut down);
    tokio::pin!(download);
    tokio::select! {
        result = &mut download => result,
        result = upload => {
            result?;
            timeout(Duration::from_secs(3), download).await?
        }
    }
}

async fn receive(
    mut reader: impl AsyncRead + Unpin,
    writer: &Mutex<Writer<impl AsyncWrite + Unpin>>,
    down: &mut (impl AsyncWrite + Unpin),
) -> io::Result<()> {
    let mut buf = vec![0; CHUNK];
    let mut fragmented = false;
    let mut size = 0;
    loop {
        let first = reader.read_u8().await?;
        let last = first & 0x80 != 0;
        let opcode = first & 0x0f;
        let length = reader.read_u8().await?;
        if first & 0x70 != 0 || length & 0x80 != 0 {
            return Err(invalid());
        }
        if opcode >= CLOSE {
            if !last || length > 125 {
                return Err(invalid());
            }
            let payload = &mut buf[..length as usize];
            reader.read_exact(payload).await?;
            match opcode {
                PING => writer.lock().await.send(PONG, payload).await?,
                PONG => {}
                CLOSE => {
                    if !payload.is_empty()
                        && (payload.len() < 2
                            || !matches!(u16::from_be_bytes([payload[0], payload[1]]), 1000..=1003 | 1007..=1014 | 3000..=4999)
                            || std::str::from_utf8(&payload[2..]).is_err())
                    {
                        return Err(invalid());
                    }
                    return writer.lock().await.send(CLOSE, payload).await;
                }
                _ => return Err(invalid()),
            }
            continue;
        }
        let expected_opcode = if fragmented { 0 } else { BINARY };
        if opcode != expected_opcode {
            return Err(invalid());
        }
        let mut remaining = match length {
            126 => u64::from(reader.read_u16().await?),
            127 => reader.read_u64().await?,
            n => u64::from(n),
        };
        if (length == 126 && remaining < 126)
            || (length == 127 && remaining <= u16::MAX.into())
            || remaining > MAX_MESSAGE - size
        {
            return Err(invalid());
        }
        fragmented = !last;
        size = if last { 0 } else { size + remaining };
        while remaining != 0 {
            let n = usize::min(remaining as usize, CHUNK);
            let n = reader.read(&mut buf[..n]).await?;
            if n == 0 {
                return Err(io::ErrorKind::UnexpectedEof.into());
            }
            down.write_all(&buf[..n]).await?;
            remaining -= n as u64;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::net::{TcpListener, TcpStream};

    async fn server_upgrade(io: &mut (impl AsyncRead + AsyncWrite + Unpin), extra: &[u8]) {
        let mut buf = Vec::new();
        while !buf.ends_with(b"\r\n\r\n") {
            buf.push(io.read_u8().await.unwrap());
            assert!(buf.len() < 2048);
        }
        let request = String::from_utf8(buf).unwrap();
        assert!(request.starts_with("GET /tunnel?x=1 HTTP/1.1\r\n"));
        let field = |name: &str| {
            request
                .lines()
                .filter_map(|line| line.split_once(':'))
                .find(|(k, _)| k.eq_ignore_ascii_case(name))
                .unwrap()
                .1
                .trim()
        };
        assert_eq!(field("Host"), "cdn.example:8080");
        assert_eq!(field("Sec-WebSocket-Version"), "13");
        let key = field("Sec-WebSocket-Key");
        assert_eq!(STANDARD.decode(key).unwrap().len(), 16);
        let mut response = format!(
            "HTTP/1.1 101 Switching Protocols\r\nConnection: keep-alive, Upgrade\r\nUpgrade: WebSocket\r\nSec-WebSocket-Accept: {}\r\n\r\n",
            accept_key(key)
        ).into_bytes();
        response.extend_from_slice(extra);
        io.write_all(&response).await.unwrap();
    }

    async fn client_frame(io: &mut (impl AsyncRead + Unpin), opcode: u8, expected: &[u8]) {
        assert_eq!(io.read_u8().await.unwrap(), 0x80 | opcode);
        let len = io.read_u8().await.unwrap();
        assert_ne!(len & 0x80, 0);
        let len = match len & 127 {
            126 => usize::from(io.read_u16().await.unwrap()),
            n => usize::from(n),
        };
        assert_eq!(len, expected.len());
        let mut mask = [0; 4];
        io.read_exact(&mut mask).await.unwrap();
        let mut bytes = vec![0; len];
        io.read_exact(&mut bytes).await.unwrap();
        for (i, b) in bytes.iter_mut().enumerate() {
            *b ^= mask[i % 4];
        }
        assert_eq!(bytes, expected);
    }

    #[tokio::test]
    async fn loopback_binary_continuation_ping_and_close() {
        timeout(Duration::from_secs(3), async {
            assert_eq!(
                accept_key("dGhlIHNhbXBsZSBub25jZQ=="),
                "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
            );
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let server = async {
                let (mut io, _) = listener.accept().await.unwrap();
                server_upgrade(&mut io, b"\x02\x01a\x89\x01p\x80\x01b").await;
                client_frame(&mut io, PONG, b"p").await;
                client_frame(&mut io, BINARY, &[7; 256]).await;
                io.write_all(b"\x88\x02\x03\xe8").await.unwrap();
                client_frame(&mut io, CLOSE, &1000u16.to_be_bytes()).await;
            };
            let client = async {
                let io = TcpStream::connect(address).await.unwrap();
                let mut ws = connect(Box::new(io), "cdn.example:8080", "/tunnel?x=1")
                    .await
                    .unwrap();
                let mut received = [0; 2];
                ws.read_exact(&mut received).await.unwrap();
                assert_eq!(&received, b"ab");
                ws.write_all(&[7; 256]).await.unwrap();
                assert_eq!(ws.read(&mut received).await.unwrap(), 0);
            };
            tokio::join!(server, client);
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn streams_long_frames_with_bounded_backpressure() {
        timeout(Duration::from_secs(3), async {
            let (client, mut server) = tokio::io::duplex(1024);
            let peer = async {
                server_upgrade(&mut server, &[0x82, 127]).await;
                server.write_u64(65536).await.unwrap();
                server.write_all(&vec![42; 65536]).await.unwrap();
                client_frame(&mut server, CLOSE, &1000u16.to_be_bytes()).await;
                server.write_all(b"\x88\x00").await.unwrap();
            };
            let app = async {
                let mut stream = connect(Box::new(client), "cdn.example:8080", "/tunnel?x=1")
                    .await
                    .unwrap();
                let mut bytes = vec![0; 65536];
                stream.read_exact(&mut bytes).await.unwrap();
                assert!(bytes.iter().all(|b| *b == 42));
                stream.shutdown().await.unwrap();
                assert_eq!(stream.read(&mut [0]).await.unwrap(), 0);
            };
            tokio::join!(peer, app);
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn rejects_injection_and_bad_accept() {
        for (host, path) in [
            ("node\r\ninjected: 1", "/"),
            ("node", "/x\r\nX: 1"),
            ("node", "https://other/"),
        ] {
            let (a, _b) = tokio::io::duplex(1024);
            assert!(connect(Box::new(a), host, path).await.is_err());
        }
        let (client, mut server) = tokio::io::duplex(1024);
        server.write_all(b"HTTP/1.1 101 OK\r\nConnection: upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: unrelated\r\n\r\n").await.unwrap();
        assert!(connect(Box::new(client), "cdn.example", "/").await.is_err());
    }

    #[tokio::test]
    async fn rejects_invalid_frames_and_releases_socket_on_drop() {
        timeout(Duration::from_secs(3), async {
            for bytes in [
                &b"\x82\x80"[..],
                b"\x80\x00",
                b"\x09\x00",
                b"\x82\x7e\x00\x01",
                b"\x82\x7f\xff\xff\xff\xff\xff\xff\xff\xff",
                b"\x88\x01x",
                b"\x82",
            ] {
                let (client, mut server) = tokio::io::duplex(1024);
                let (stream, _) = tokio::join!(
                    connect(Box::new(client), "cdn.example:8080", "/tunnel?x=1"),
                    server_upgrade(&mut server, bytes)
                );
                let mut stream = stream.unwrap();
                if bytes.len() > 1 {
                    assert_eq!(
                        stream.read_u8().await.unwrap_err().kind(),
                        io::ErrorKind::InvalidData
                    );
                }
                drop(stream);
                assert_eq!(server.read(&mut [0]).await.unwrap(), 0);
            }
        })
        .await
        .unwrap();
    }
}
