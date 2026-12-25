//! VLESS v0, TCP command. Vision runs directly on a verified TLS 1.3 socket.
//! Its uplink and downlink padding commands are independent. We end uplink
//! padding inside TLS and keep protecting *all* writes with the outer TLS.
//! The server may switch its downlink to the inner TLS stream (command 2).
use crate::{Node, Stream};
use rustls::{ClientConfig, RootCertStore, pki_types::ServerName};
use std::{
    io,
    net::IpAddr,
    pin::Pin,
    sync::{Arc, LazyLock},
    task::{Context, Poll, ready},
};
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio_rustls::{TlsConnector, client::TlsStream};
use uuid::Uuid;

const VISION: &str = "xtls-rprx-vision";

fn option<'a>(node: &'a Node, key: &str) -> &'a str {
    node.options.get(key).map_or("", String::as_str)
}

fn user(node: &Node) -> io::Result<Uuid> {
    Uuid::parse_str(node.options.get("uuid").unwrap_or(&node.password))
        .map_err(|_| io::ErrorKind::InvalidInput.into())
}

pub(crate) fn vision(node: &Node) -> bool {
    option(node, "flow") == VISION
}

pub(crate) fn supports(node: &Node) -> bool {
    user(node).is_ok()
        && matches!(option(node, "encryption"), "" | "none")
        && matches!(option(node, "cipher"), "" | "none")
        && option(node, "reality").is_empty()
        && match option(node, "flow") {
            "" => matches!(option(node, "network"), "" | "tcp" | "ws"),
            VISION => {
                matches!(option(node, "network"), "" | "tcp") && option(node, "tls") == "true"
            }
            _ => false,
        }
}

fn request(id: Uuid, flow: bool, host: &str, port: u16) -> io::Result<Vec<u8>> {
    if port == 0 || !crate::valid_host(host) {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let mut buf = Vec::with_capacity(64 + host.len());
    buf.push(0);
    buf.extend(id.as_bytes());
    if flow {
        // Addons.Flow is protobuf field 1, a length-delimited UTF-8 string.
        buf.extend([(VISION.len() + 2) as u8, 0x0a, VISION.len() as u8]);
        buf.extend(VISION.as_bytes());
    } else {
        buf.push(0);
    }
    buf.push(1);
    buf.extend(port.to_be_bytes());
    match host.parse::<IpAddr>() {
        Ok(IpAddr::V4(ip)) => {
            buf.push(1);
            buf.extend(ip.octets());
        }
        Ok(IpAddr::V6(ip)) => {
            buf.push(3);
            buf.extend(ip.octets());
        }
        Err(_) => {
            buf.extend([2, host.len() as u8]);
            buf.extend(host.as_bytes());
        }
    }
    if flow {
        // A complete empty block lets server-first protocols start immediately.
        buf.extend(id.as_bytes());
        let pad = 1 + usize::from(Uuid::new_v4().as_bytes()[0]);
        buf.extend([1, 0, 0]);
        buf.extend((pad as u16).to_be_bytes());
        buf.resize(buf.len() + pad, 0);
    }
    Ok(buf)
}

fn connector(roots: RootCertStore) -> TlsConnector {
    let cfg = ClientConfig::builder_with_protocol_versions(&[&rustls::version::TLS13])
        .with_root_certificates(roots)
        .with_no_client_auth();
    TlsConnector::from(Arc::new(cfg))
}

static TLS: LazyLock<TlsConnector> = LazyLock::new(|| {
    connector(RootCertStore::from_iter(
        webpki_roots::TLS_SERVER_ROOTS.iter().cloned(),
    ))
});

pub(crate) async fn connect(
    stream: Stream,
    node: &Node,
    host: &str,
    port: u16,
) -> io::Result<Stream> {
    if !supports(node) {
        return Err(io::ErrorKind::Unsupported.into());
    }
    let id = user(node)?;
    let flow = vision(node);
    let header = request(id, flow, host, port)?;
    let mut wire = if flow {
        let name = match option(node, "servername") {
            "" => &node.host,
            name => name,
        };
        tls_wire(stream, name, &TLS).await?
    } else {
        Wire::Plain(stream)
    };
    wire.writer().write_all(&header).await?;
    wire.writer().flush().await?;
    // Reading a response here deadlocks when the target waits for a ClientHello.
    Ok(Box::new(Response::new(wire, id)))
}

async fn tls_wire(stream: Stream, name: &str, tls: &TlsConnector) -> io::Result<Wire> {
    let name = ServerName::try_from(name.to_owned()).map_err(|_| io::ErrorKind::InvalidInput)?;
    Ok(Wire::Vision(Box::new(
        tls.connect(name, Records::new(stream)).await?,
    )))
}

enum Wire {
    Plain(Stream),
    Vision(Box<TlsStream<Records>>),
}

impl Wire {
    fn writer(&mut self) -> &mut dyn crate::Io {
        match self {
            Self::Plain(io) => io,
            Self::Vision(io) => io,
        }
    }
}

// Never let rustls read the first inner TLS record as another outer record
// if both are queued in the socket when the final padded block is received.
struct Records {
    inner: Stream,
    header: [u8; 5],
    used: usize,
    payload: usize,
}

impl Records {
    fn new(inner: Stream) -> Self {
        Self {
            inner,
            header: [0; 5],
            used: 0,
            payload: 0,
        }
    }
}

fn read_limit(
    reader: &mut dyn crate::Io,
    cx: &mut Context<'_>,
    buf: &mut ReadBuf<'_>,
    n: usize,
) -> Poll<io::Result<usize>> {
    let mut limited = ReadBuf::new(buf.initialize_unfilled_to(n.min(buf.remaining())));
    ready!(Pin::new(reader).poll_read(cx, &mut limited))?;
    let count = limited.filled().len();
    buf.advance(count);
    Poll::Ready(Ok(count))
}

impl AsyncRead for Records {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if this.payload > 0 {
            this.payload -= ready!(read_limit(&mut this.inner, cx, buf, this.payload))?;
        } else {
            let start = buf.filled().len();
            let n = ready!(read_limit(&mut this.inner, cx, buf, 5 - this.used))?;
            this.header[this.used..this.used + n].copy_from_slice(&buf.filled()[start..]);
            this.used += n;
            if this.used == 5 {
                this.payload = u16::from_be_bytes([this.header[3], this.header[4]]) as usize;
                this.used = 0;
            }
        }
        Poll::Ready(Ok(()))
    }
}

impl AsyncWrite for Records {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

#[derive(Clone, Copy)]
enum Step {
    Response,
    Addons,
    User,
    Block,
    Data,
    Padding,
    Relay,
    Direct,
}

struct Response {
    wire: Wire,
    id: Uuid,
    step: Step,
    left: usize,
    scratch: [u8; 256],
    command: u8,
    padding: usize,
}

impl Response {
    fn new(wire: Wire, id: Uuid) -> Self {
        Self {
            wire,
            id,
            step: Step::Response,
            left: 2,
            scratch: [0; 256],
            command: 0,
            padding: 0,
        }
    }

    fn next(&mut self) -> io::Result<()> {
        let h = &self.scratch;
        (self.step, self.left) = match self.step {
            Step::Response if h[0] == 0 => (Step::Addons, usize::from(h[1])),
            Step::Addons if matches!(self.wire, Wire::Vision(_)) => (Step::User, 16),
            Step::Addons => (Step::Relay, 0),
            Step::User if h[0..16] == self.id.as_bytes()[..] => (Step::Block, 5),
            Step::Block if h[0] <= 2 => {
                self.command = h[0];
                self.padding = usize::from(u16::from_be_bytes([h[3], h[4]]));
                (Step::Data, usize::from(u16::from_be_bytes([h[1], h[2]])))
            }
            Step::Data => (Step::Padding, self.padding),
            Step::Padding => match self.command {
                0 => (Step::Block, 5),
                1 => (Step::Relay, 0),
                _ => (Step::Direct, 0),
            },
            _ => return Err(io::ErrorKind::InvalidData.into()),
        };
        Ok(())
    }
}

impl AsyncRead for Response {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if buf.remaining() == 0 {
            return Poll::Ready(Ok(()));
        }
        loop {
            match this.step {
                Step::Relay => return Pin::new(this.wire.writer()).poll_read(cx, buf),
                Step::Direct => {
                    let Wire::Vision(tls) = &mut this.wire else {
                        return Poll::Ready(Err(io::ErrorKind::InvalidData.into()));
                    };
                    let (records, session) = tls.get_mut();
                    // The peer can append some inner data to its last outer record.
                    match std::io::Read::read(&mut session.reader(), buf.initialize_unfilled()) {
                        Ok(n) if n > 0 => {
                            buf.advance(n);
                            return Poll::Ready(Ok(()));
                        }
                        Err(e) if e.kind() != io::ErrorKind::WouldBlock => {
                            return Poll::Ready(Err(e));
                        }
                        _ => return Pin::new(&mut records.inner).poll_read(cx, buf),
                    }
                }
                _ if this.left == 0 => this.next()?,
                Step::Data => {
                    let n = ready!(read_limit(this.wire.writer(), cx, buf, this.left))?;
                    if n == 0 {
                        return Poll::Ready(Err(io::ErrorKind::UnexpectedEof.into()));
                    }
                    this.left -= n;
                    return Poll::Ready(Ok(()));
                }
                step => {
                    let start = match step {
                        Step::Response => 2 - this.left,
                        Step::User => 16 - this.left,
                        Step::Block => 5 - this.left,
                        _ => 0,
                    };
                    let mut part = ReadBuf::new(&mut this.scratch[start..]);
                    let n = ready!(read_limit(this.wire.writer(), cx, &mut part, this.left))?;
                    if n == 0 {
                        return Poll::Ready(Err(io::ErrorKind::UnexpectedEof.into()));
                    }
                    this.left -= n;
                }
            }
        }
    }
}

impl AsyncWrite for Response {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(self.wire.writer()).poll_write(cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(self.wire.writer()).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(self.wire.writer()).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_tls::TEST_TLS;
    use tokio::{
        io::{AsyncReadExt, duplex},
        net::{TcpListener, TcpStream},
        time::{Duration, timeout},
    };

    fn node(id: Uuid) -> Node {
        Node {
            kind: "vless".into(),
            host: "proxy.test".into(),
            options: [("uuid".to_owned(), id.to_string())].into(),
            ..Default::default()
        }
    }

    #[test]
    fn validates_flow_and_request_address_formats() {
        let id = Uuid::new_v4();
        let mut node = node(id);
        assert!(supports(&node));
        node.options.insert("flow".into(), VISION.into());
        assert!(!supports(&node));
        node.options.insert("tls".into(), "true".into());
        assert!(supports(&node));
        node.options.insert("network".into(), "ws".into());
        assert!(!supports(&node));
        node.options.insert("flow".into(), "unknown".into());
        assert!(!supports(&node));
        node.options.remove("flow");
        node.options.insert("reality".into(), "true".into());
        assert!(!supports(&node));
        assert_eq!(
            &request(id, false, "1.2.3.4", 443).unwrap()[17..],
            &[0, 1, 1, 187, 1, 1, 2, 3, 4]
        );
        let request = request(id, true, "2001:db8::1", 443).unwrap();
        assert_eq!(&request[17..36], b"\x12\x0a\x10xtls-rprx-vision");
        assert_eq!(&request[36..40], &[1, 1, 187, 3]);
        assert_eq!(
            &request[40..56],
            &"2001:db8::1"
                .parse::<std::net::Ipv6Addr>()
                .unwrap()
                .octets()
        );
        assert_eq!(&request[56..72], id.as_bytes());
        assert_eq!(&request[72..75], &[1, 0, 0]);
        assert_eq!(
            request.len(),
            77 + usize::from(u16::from_be_bytes([request[75], request[76]]))
        );
    }

    #[tokio::test]
    async fn loopback_client_first_and_fragmented_response() {
        let id = Uuid::new_v4();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let tcp = TcpStream::connect(listener.local_addr().unwrap())
            .await
            .unwrap();
        let (mut peer, _) = listener.accept().await.unwrap();
        let mut client = timeout(
            Duration::from_secs(2),
            connect(Box::new(tcp), &node(id), "host.test", 80),
        )
        .await
        .unwrap()
        .unwrap();
        client.write_all(b"hello").await.unwrap();
        let mut bytes = [0; 37];
        peer.read_exact(&mut bytes).await.unwrap();
        assert_eq!(bytes[0], 0);
        assert_eq!(&bytes[1..17], id.as_bytes());
        assert_eq!(&bytes[17..], b"\x00\x01\x00\x50\x02\x09host.testhello");
        for byte in b"\x00\x04skipworld" {
            peer.write_u8(*byte).await.unwrap();
        }
        let mut out = [0; 5];
        client.read_exact(&mut out).await.unwrap();
        assert_eq!(&out, b"world");
    }

    #[tokio::test]
    async fn rejects_invalid_version_and_truncated_addons() {
        for bytes in [b"\x01\x00".as_slice(), b"\x00\x05abc"] {
            let (io, mut peer) = duplex(1024);
            let mut client = connect(Box::new(io), &node(Uuid::new_v4()), "host.test", 80)
                .await
                .unwrap();
            peer.write_all(bytes).await.unwrap();
            peer.shutdown().await.unwrap();
            assert!(client.read_u8().await.is_err());
        }
    }

    #[tokio::test]
    async fn vision_rejects_untrusted_cert_and_wrong_name() {
        let (tls, accept) = &*TEST_TLS;
        for (name, trust) in [("wrong.test", tls), ("proxy.test", &*TLS)] {
            let (a, b) = duplex(32 * 1024);
            let (client, _) = tokio::join!(tls_wire(Box::new(a), name, trust), accept.accept(b));
            assert!(client.is_err());
        }
    }

    #[tokio::test]
    async fn vision_preserves_inner_stream_at_record_boundary() {
        let (tls, accept) = &*TEST_TLS;
        for command in [1, 2, 3] {
            let (a, b) = duplex(32 * 1024);
            let (wire, peer) =
                tokio::join!(tls_wire(Box::new(a), "proxy.test", tls), accept.accept(b));
            let mut peer = peer.unwrap();
            assert_eq!(
                peer.get_ref().1.protocol_version(),
                Some(rustls::ProtocolVersion::TLSv1_3)
            );
            let id = Uuid::new_v4();
            let mut client = Response::new(wire.unwrap(), id);
            peer.write_all(&[0, 0]).await.unwrap();
            peer.write_all(id.as_bytes()).await.unwrap();
            peer.write_all(b"\x00\x00\x03\x00\x02abcxx").await.unwrap();
            peer.write_all(&[command, 0, 2, 0, 1, b'd', b'e', 0])
                .await
                .unwrap();
            peer.flush().await.unwrap();
            if command == 2 {
                peer.get_mut()
                    .0
                    .write_all(b"\x17\x03\x03\x00\x04data")
                    .await
                    .unwrap();
            } else {
                peer.write_all(b"\x17\x03\x03\x00\x04data").await.unwrap();
                peer.flush().await.unwrap();
            }
            let mut data = [0; 14];
            let read = timeout(Duration::from_secs(2), client.read_exact(&mut data))
                .await
                .unwrap();
            if command == 3 {
                assert!(read.is_err());
                continue;
            }
            read.unwrap();
            assert_eq!(&data, b"abcde\x17\x03\x03\x00\x04data");
            // Downlink direct must never direct subsequent client writes.
            client.write_all(b"secret").await.unwrap();
            client.flush().await.unwrap();
            let mut received = [0; 6];
            peer.read_exact(&mut received).await.unwrap();
            assert_eq!(&received, b"secret");
        }
    }
}
