use crate::{LOCAL_PORT, Node, Stream, shadowsocks, vless, vmess, websocket};
use base64::{Engine, engine::general_purpose::STANDARD};
use sha2::{Digest, Sha224};
use std::{
    io,
    net::{IpAddr, Ipv4Addr},
    sync::{Arc, LazyLock},
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpStream, lookup_host},
    time::timeout,
};
use tokio_rustls::TlsConnector;

fn invalid() -> io::Error {
    io::ErrorKind::InvalidInput.into()
}

fn routable(ip: IpAddr) -> bool {
    let ip = ip.to_canonical();
    !ip.is_loopback() && !ip.is_unspecified() && !ip.is_multicast()
}

pub(crate) fn valid_host(host: &str) -> bool {
    if let Ok(addr) = host.parse() {
        return routable(addr);
    }
    let name = host.trim_end_matches('.').to_ascii_lowercase();
    !name.is_empty()
        && host.len() <= 255
        && name != "localhost"
        && !name.ends_with(".localhost")
        && name.split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && label
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
        })
        && !name.split('.').all(|s| {
            s.bytes().all(|b| b.is_ascii_digit())
                || s.strip_prefix("0x")
                    .is_some_and(|s| s.bytes().all(|b| b.is_ascii_hexdigit()))
        })
}

pub(crate) fn socks_addr(host: &str, port: u16) -> io::Result<Vec<u8>> {
    if !valid_host(host) || port == 0 {
        return Err(invalid());
    }
    let mut addr = Vec::with_capacity(host.len() + 4);
    match host.parse::<IpAddr>() {
        Ok(IpAddr::V4(ip)) => {
            addr.push(1);
            addr.extend(ip.octets());
        }
        Ok(IpAddr::V6(ip)) => {
            addr.push(4);
            addr.extend(ip.octets());
        }
        Err(_) => {
            addr.extend([3, host.len() as u8]);
            addr.extend(host.as_bytes());
        }
    }
    addr.extend(port.to_be_bytes());
    Ok(addr)
}

fn authority(host: &str, port: u16) -> String {
    if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    }
}

// Older Surge snapshots retained the quotes in ws-headers=Host:"example.com".
fn ws_host(node: &Node) -> Option<&str> {
    let s = node.options.get("ws-host")?.trim();
    if s.is_empty() {
        return None;
    }
    Some(
        s.strip_prefix('"')
            .and_then(|v| v.strip_suffix('"'))
            .unwrap_or(s),
    )
}

pub(crate) fn supports(node: &Node) -> bool {
    let opt = |key: &str| node.options.get(key).map_or("", String::as_str);
    if node.port == 0
        || !valid_host(&node.host)
        || ["plugin", "reality", "localBridge", "unsupported"]
            .iter()
            .any(|k| !opt(k).is_empty())
        || !matches!(opt("tls"), "" | "true" | "false")
        || (!opt("flow").is_empty() && node.kind != "vless")
    {
        return false;
    }
    match opt("network") {
        "" | "tcp" => (),
        "ws" if matches!(node.kind.as_str(), "vmess" | "vless" | "trojan") => {
            if !opt("ws-path").is_empty()
                && (!opt("ws-path").starts_with('/')
                    || opt("ws-path").contains('#')
                    || !opt("ws-path").bytes().all(|b| b.is_ascii_graphic())
                    || opt("ws-path").parse::<http::uri::PathAndQuery>().is_err())
            {
                return false;
            }
            if let Some(host) = ws_host(node)
                && (host.contains('@')
                    || host.len() > 512
                    || host.parse::<http::uri::Authority>().is_err())
            {
                return false;
            }
        }
        _ => return false,
    }
    match node.kind.as_str() {
        "http" | "https" => true,
        "socks5" => node.username.len() <= 255 && node.password.len() <= 255,
        "vmess" => vmess::supports(node),
        "vless" => vless::supports(node),
        "ss" => opt("tls") != "true" && shadowsocks::supports(node),
        "trojan" => !node.password.is_empty(),
        _ => false,
    }
}

pub(crate) async fn direct(host: &str, port: u16) -> io::Result<Stream> {
    if port == 0 || !valid_host(host) {
        return Err(invalid());
    }
    timeout(Duration::from_secs(6), async {
        let addrs: Vec<_> = lookup_host((host, port))
            .await?
            .filter(|addr| routable(addr.ip()))
            .collect();
        if addrs.is_empty() {
            return Err(invalid());
        }
        let tcp = TcpStream::connect(&addrs[..]).await?;
        tcp.set_nodelay(true)?;
        Ok(Box::new(tcp) as Stream)
    })
    .await?
}

pub(crate) static TLS: LazyLock<TlsConnector> = LazyLock::new(|| {
    let roots = rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let cfg = rustls::ClientConfig::builder()
        .with_root_certificates(roots)
        .with_no_client_auth();
    TlsConnector::from(Arc::new(cfg))
});

pub(crate) async fn tls(
    stream: Stream,
    hostname: &str,
    connector: &TlsConnector,
) -> io::Result<Stream> {
    let server =
        rustls::pki_types::ServerName::try_from(hostname.to_owned()).map_err(|_| invalid())?;
    Ok(Box::new(connector.connect(server, stream).await?))
}

pub(crate) async fn connect(
    node: &Node,
    host: &str,
    port: u16,
    warp: bool,
    log: Option<&crate::request_log::Entry>,
) -> io::Result<Stream> {
    if !valid_host(host) || port == 0 {
        return Err(invalid());
    }
    timeout(Duration::from_secs(7), async {
        let stream: Stream = if warp {
            if node.host != "127.0.0.1"
                || matches!(node.port, 0 | LOCAL_PORT)
                || !matches!(node.kind.as_str(), "http" | "socks5")
            {
                return Err(invalid());
            }
            let tcp = timeout(
                Duration::from_millis(750),
                TcpStream::connect((Ipv4Addr::LOCALHOST, node.port)),
            )
            .await??;
            tcp.set_nodelay(true)?;
            if let Some(entry) = log
                && let Ok(address) = tcp.local_addr()
            {
                entry.bridge(address.port());
            }
            Box::new(tcp)
        } else {
            if !supports(node) {
                return Err(invalid());
            }
            direct(&node.host, node.port).await?
        };
        negotiate(stream, node, host, port, &TLS).await
    })
    .await?
}

pub(crate) async fn negotiate(
    mut stream: Stream,
    node: &Node,
    host: &str,
    port: u16,
    connector: &TlsConnector,
) -> io::Result<Stream> {
    if node.kind == "vless" && vless::vision(node) {
        return vless::connect(stream, node, host, port).await;
    }
    let opt = |key: &str| {
        node.options
            .get(key)
            .map(String::as_str)
            .filter(|s| !s.is_empty())
    };
    if matches!(node.kind.as_str(), "https" | "trojan") || opt("tls") == Some("true") {
        stream = tls(stream, opt("servername").unwrap_or(&node.host), connector).await?;
    }
    if opt("network") == Some("ws") {
        let server = authority(&node.host, node.port);
        stream = websocket::connect(
            stream,
            ws_host(node).unwrap_or(&server),
            opt("ws-path").unwrap_or("/"),
        )
        .await?;
    }
    match node.kind.as_str() {
        "socks5" => socks_connect(&mut stream, node, host, port).await?,
        "http" | "https" => http_connect(&mut stream, node, host, port).await?,
        "vmess" => return vmess::connect(stream, node, host, port).await,
        "vless" => return vless::connect(stream, node, host, port).await,
        "ss" => return shadowsocks::connect(stream, node, host, port).await,
        "trojan" => {
            stream
                .write_all(&trojan_request(&node.password, host, port)?)
                .await?;
            stream.flush().await?;
        }
        _ => return Err(invalid()),
    }
    Ok(stream)
}

fn trojan_request(password: &str, host: &str, port: u16) -> io::Result<Vec<u8>> {
    use std::fmt::Write;
    let mut hash = String::with_capacity(56);
    for byte in Sha224::digest(password.as_bytes()) {
        write!(hash, "{byte:02x}").map_err(|_| invalid())?;
    }
    let mut request = hash.into_bytes();
    request.extend(b"\r\n\x01");
    request.extend(socks_addr(host, port)?);
    request.extend(b"\r\n");
    Ok(request)
}

async fn socks_connect(stream: &mut Stream, node: &Node, host: &str, port: u16) -> io::Result<()> {
    let method = if node.username.is_empty() && node.password.is_empty() {
        0
    } else {
        2
    };
    stream.write_all(&[5, 1, method]).await?;
    stream.flush().await?;
    let mut answer = [0; 2];
    stream.read_exact(&mut answer).await?;
    if answer != [5, method] {
        return Err(invalid());
    }
    if method == 2 {
        let mut auth = vec![1, u8::try_from(node.username.len()).map_err(|_| invalid())?];
        auth.extend(node.username.as_bytes());
        auth.push(u8::try_from(node.password.len()).map_err(|_| invalid())?);
        auth.extend(node.password.as_bytes());
        stream.write_all(&auth).await?;
        stream.flush().await?;
        stream.read_exact(&mut answer).await?;
        if answer != [1, 0] {
            return Err(invalid());
        }
    }
    let mut request = vec![5, 1, 0];
    request.extend(socks_addr(host, port)?);
    stream.write_all(&request).await?;
    stream.flush().await?;
    let mut header = [0; 4];
    stream.read_exact(&mut header).await?;
    if header[..3] != [5, 0, 0] {
        return Err(invalid());
    }
    let len = match header[3] {
        1 => 4,
        4 => 16,
        3 => usize::from(stream.read_u8().await?),
        _ => return Err(invalid()),
    };
    stream.read_exact(&mut [0; 257][..len + 2]).await?;
    Ok(())
}

// Do not consume the first tunneled bytes, even when coalesced with the reply.
async fn status(stream: &mut Stream) -> io::Result<u16> {
    let mut header = Vec::with_capacity(256);
    while header.len() < 65536 {
        header.push(stream.read_u8().await?);
        if header.ends_with(b"\r\n\r\n") {
            let mut fields = header.split(|b| matches!(b, b' ' | b'\r'));
            if !matches!(fields.next(), Some(b"HTTP/1.1" | b"HTTP/1.0")) {
                return Err(invalid());
            }
            let code = fields.next().filter(|s| s.len() == 3).ok_or_else(invalid)?;
            return std::str::from_utf8(code)
                .ok()
                .and_then(|v| v.parse().ok())
                .ok_or_else(invalid);
        }
    }
    Err(invalid())
}

async fn http_connect(stream: &mut Stream, node: &Node, host: &str, port: u16) -> io::Result<()> {
    let addr = authority(host, port);
    let mut request = format!("CONNECT {addr} HTTP/1.1\r\nHost: {addr}\r\n");
    if !node.username.is_empty() || !node.password.is_empty() {
        let token = STANDARD.encode(format!("{}:{}", node.username, node.password));
        request.push_str(&format!("Proxy-Authorization: Basic {token}\r\n"));
    }
    request.push_str("\r\n");
    stream.write_all(request.as_bytes()).await?;
    stream.flush().await?;
    if status(stream).await? != 200 {
        return Err(invalid());
    }
    Ok(())
}

pub(crate) async fn probe(node: &Node) -> io::Result<i64> {
    let start = Instant::now();
    timeout(Duration::from_secs(8), async {
        let host = "www.gstatic.com";
        let mut stream = tls(connect(node, host, 443, false, None).await?, host, &TLS).await?;
        stream
            .write_all(
                b"GET /generate_204 HTTP/1.1\r\nHost: www.gstatic.com\r\nConnection: close\r\n\r\n",
            )
            .await?;
        stream.flush().await?;
        if status(&mut stream).await? != 204 {
            return Err(invalid());
        }
        Ok((start.elapsed().as_millis() as i64).max(1))
    })
    .await?
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_tls::TEST_TLS;
    use tokio::io::duplex;

    fn proxy(kind: &str) -> Node {
        Node {
            kind: kind.into(),
            host: "proxy.test".into(),
            port: 443,
            username: "u".into(),
            password: "password".into(),
            ..Node::default()
        }
    }

    #[test]
    fn validates_hosts_and_migrates_quoted_ws_authority() {
        for host in [
            "localhost",
            "x.localhost.",
            "127.0.0.1",
            "127.1",
            "0x7f000001",
            "::ffff:127.0.0.1",
            "::",
            "::1",
            "0.0.0.0",
            "bad\r\nHost: other",
        ] {
            assert!(!valid_host(host));
        }
        let mut node = proxy("trojan");
        node.options.insert("network".into(), "ws".into());
        node.options
            .insert("ws-host".into(), "\"edge.test\"".into());
        assert!(supports(&node));
        assert_eq!(ws_host(&node), Some("edge.test"));
        node.options
            .insert("ws-host".into(), "edge.test\r\nX: x".into());
        assert!(!supports(&node));
    }

    #[tokio::test]
    async fn trojan_and_https_send_credentials_inside_verified_tls() {
        let (tls, accept) = &*TEST_TLS;
        for kind in ["trojan", "https"] {
            let node = proxy(kind);
            let (client, server) = duplex(32 * 1024);
            let peer = async {
                let mut peer = accept.accept(server).await.unwrap();
                let bytes: &[u8] = if kind == "trojan" {
                    b"d63dc919e201d7bc4c825630d2cf25fdc93d4b2f0d46706d29038d01\r\n\x01\x03\x08dst.test\x01\xbb\r\n"
                } else {
                    b"CONNECT dst.test:443 HTTP/1.1\r\nHost: dst.test:443\r\nProxy-Authorization: Basic dTpwYXNzd29yZA==\r\n\r\n"
                };
                let mut msg = vec![0; bytes.len()];
                peer.read_exact(&mut msg).await.unwrap();
                assert_eq!(msg, bytes);
                if kind == "https" {
                    peer.write_all(b"HTTP/1.1 200 OK\r\n\r\n").await.unwrap();
                }
                peer.write_all(b"ok").await.unwrap();
                peer.flush().await.unwrap();
            };
            let (connect, _) = tokio::join!(
                negotiate(Box::new(client), &node, "dst.test", 443, tls),
                peer
            );
            let mut payload = [0; 2];
            connect.unwrap().read_exact(&mut payload).await.unwrap();
            assert_eq!(&payload, b"ok");
        }
    }

    #[tokio::test]
    async fn socks_authentication_and_ipv6_reply_preserve_payload() {
        let node = proxy("socks5");
        let (client, mut peer) = duplex(256);
        let server = async {
            for (msg, response) in [
                (&b"\x05\x01\x02"[..], &b"\x05\x02"[..]),
                (b"\x01\x01u\x08password", b"\x01\x00"),
                (b"\x05\x01\x00\x03\x08dst.test\x01\xbb", b"\x05\x00\x00\x04"),
            ] {
                let mut data = vec![0; msg.len()];
                peer.read_exact(&mut data).await.unwrap();
                assert_eq!(data, msg);
                peer.write_all(response).await.unwrap();
            }
            peer.write_all(&[0; 18]).await.unwrap();
            peer.write_all(b"a").await.unwrap();
        };
        let (client, _) = tokio::join!(
            negotiate(Box::new(client), &node, "dst.test", 443, &TLS),
            server
        );
        assert_eq!(client.unwrap().read_u8().await.unwrap(), b'a');
    }
}
