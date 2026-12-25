use super::*;
use tokio::{net::TcpListener, task::JoinHandle};

const LIMIT: Duration = Duration::from_secs(3);

async fn setup() -> (TcpStream, TcpListener, JoinHandle<io::Result<()>>) {
    let proxy = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let warp = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let config = serde_json::json!({
        "rules": [{"type":"DOMAIN","value":"site.invalid","target":"WARP"}],
        "routes": {}, "nodes": [], "warpSocks": 0,
        "warpHTTP": warp.local_addr().unwrap().port(),
    });
    let snapshot = Snapshot::parse(config.to_string().as_bytes()).unwrap();
    let (_, view) = watch::channel(Arc::new(snapshot));
    let client = TcpStream::connect(proxy.local_addr().unwrap())
        .await
        .unwrap();
    let (socket, _) = proxy.accept().await.unwrap();
    (client, warp, tokio::spawn(handle(socket, view)))
}

async fn headers(socket: &mut TcpStream) -> String {
    let mut result = Vec::new();
    while !result.ends_with(b"\r\n\r\n") {
        result.push(socket.read_u8().await.unwrap());
        assert!(result.len() < HEADER_LIMIT);
    }
    String::from_utf8(result).unwrap().to_ascii_lowercase()
}

async fn accept_warp(listener: TcpListener, port: u16) -> TcpStream {
    let (mut remote, _) = listener.accept().await.unwrap();
    let head = headers(&mut remote).await;
    assert!(head.starts_with(&format!("connect site.invalid:{port} http/1.1\r\n")));
    assert!(!head.contains("secret"));
    remote.write_all(b"HTTP/1.1 200 OK\r\n\r\n").await.unwrap();
    remote
}

#[tokio::test]
async fn connect_and_socks_keep_remote_names_and_early_data() {
    for socks in [true, false] {
        timeout(LIMIT, async {
            let (mut client, listener, task) = setup().await;
            let request: &[u8] = if socks {
                b"\x05\x01\x00\x05\x01\x00\x03\x0csite.invalid\x01\xbbping"
            } else {
                b"CONNECT site.invalid:443 HTTP/1.1\r\nHost: other.invalid\r\nProxy-Authorization: secret\r\n\r\nping"
            };
            client.write_all(request).await.unwrap();
            let mut remote = accept_warp(listener, 443).await;
            if socks {
                let mut reply = [0; 12];
                client.read_exact(&mut reply).await.unwrap();
                assert_eq!(reply, [5, 0, 5, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
            } else {
                assert!(headers(&mut client).await.starts_with("http/1.1 200 connection established\r\n"));
            }
            client.shutdown().await.unwrap();
            let mut data = Vec::new();
            remote.read_to_end(&mut data).await.unwrap();
            assert_eq!(data, b"ping");
            remote.write_all(b"pong").await.unwrap();
            remote.shutdown().await.unwrap();
            data.clear();
            client.read_to_end(&mut data).await.unwrap();
            assert_eq!(data, b"pong");
            task.await.unwrap().unwrap();
        }).await.unwrap();
    }
}

#[tokio::test]
async fn plain_http_forwards_one_request_without_proxy_credentials() {
    timeout(LIMIT, async {
        let (mut client, listener, task) = setup().await;
        client.write_all(b"POST http://site.invalid/test?q=1 HTTP/1.1\r\nHost: other.invalid\r\nConnection: X-Private\r\nX-Private: secret\r\nProxy-Authorization: secret\r\nProxy-Connection: keep-alive\r\nContent-Length: 4\r\n\r\npingGET http://other.invalid/ HTTP/1.1\r\nHost: other.invalid\r\n\r\n").await.unwrap();
        let mut remote = accept_warp(listener, 80).await;
        let head = headers(&mut remote).await;
        assert!(head.starts_with("post /test?q=1 http/1.1\r\n"));
        assert!(head.contains("\r\nhost: site.invalid\r\n"));
        assert!(head.contains("\r\nconnection: close\r\n"));
        assert!(!head.contains("secret") && !head.contains("proxy-"));
        let mut body = [0; 4];
        remote.read_exact(&mut body).await.unwrap();
        assert_eq!(&body, b"ping");
        remote.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\npong").await.unwrap();
        assert!(headers(&mut client).await.starts_with("http/1.1 200 "));
        let mut data = Vec::new();
        client.read_to_end(&mut data).await.unwrap();
        assert_eq!(data, b"pong");
        task.await.unwrap().unwrap();
        assert_eq!(remote.read(&mut body).await.unwrap(), 0);
    }).await.unwrap();
}

#[tokio::test]
async fn socks_rejects_password_only_and_udp_requests() {
    for (req, expected) in [
        (&[5, 1, 2][..], &[5, 255][..]),
        (
            &[5, 1, 0, 5, 3, 0, 1],
            &[5, 0, 5, 7, 0, 1, 0, 0, 0, 0, 0, 0],
        ),
    ] {
        let (mut client, _, task) = setup().await;
        client.write_all(req).await.unwrap();
        let mut data = Vec::new();
        timeout(LIMIT, client.read_to_end(&mut data))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(data, expected);
        assert!(task.await.unwrap().is_err());
    }
}

#[test]
fn only_connect_authorities_and_absolute_http_urls_are_routable() {
    let parse = |uri: &'static str, connect| {
        destination(&Uri::from_static(uri), connect).map(|(host, port)| (host.to_owned(), port))
    };
    assert_eq!(
        parse("[2001:db8::1]:443", true),
        Some(("2001:db8::1".into(), 443))
    );
    assert_eq!(
        parse("http://[2001:db8::1]/", false),
        Some(("2001:db8::1".into(), 80))
    );
    assert_eq!(
        parse("http://site.invalid:8080/", false),
        Some(("site.invalid".into(), 8080))
    );
    assert!(parse("/test", false).is_none());
    assert!(parse("https://site.invalid/", false).is_none());
    assert!(parse("http://user:pass@site.invalid/", false).is_none());
    assert!(parse("http://site.invalid:99999/", false).is_none());
    assert!(parse("http://site.invalid:80/", true).is_none());
    assert!(parse("site.invalid", true).is_none());
}

#[tokio::test]
async fn refused_warp_dial_reports_failure_to_both_protocols() {
    timeout(LIMIT, async {
        for socks in [true, false] {
            let (mut client, warp, task) = setup().await;
            let req: &[u8] = if socks {
                b"\x05\x01\x00\x05\x01\x00\x03\x0csite.invalid\x01\xbb"
            } else {
                b"CONNECT site.invalid:443 HTTP/1.1\r\nHost: site.invalid\r\n\r\n"
            };
            client.write_all(req).await.unwrap();
            let (mut upstream, _) = warp.accept().await.unwrap();
            headers(&mut upstream).await;
            upstream.shutdown().await.unwrap();
            if socks {
                let mut status = [0; 4];
                client.read_exact(&mut status).await.unwrap();
                assert_eq!(status, [5, 0, 5, 1]);
                assert!(task.await.unwrap().is_err());
            } else {
                assert!(headers(&mut client).await.starts_with("http/1.1 502 "));
                task.await.unwrap().unwrap();
            }
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn chunked_body_preserves_payload_but_not_proxy_trailers() {
    timeout(LIMIT, async {
        let (mut client, listener, task) = setup().await;
        client
            .write_all(
                concat!(
                    "POST http://site.invalid/ HTTP/1.1\r\nHost: site.invalid\r\n",
                    "Transfer-Encoding: chunked\r\nTrailer: Proxy-Authorization\r\n\r\n",
                    "4\r\nping\r\n0\r\nProxy-Authorization: secret\r\n\r\n",
                )
                .as_bytes(),
            )
            .await
            .unwrap();
        let mut remote = accept_warp(listener, 80).await;
        let head = headers(&mut remote).await;
        assert!(head.contains("\r\ntransfer-encoding: chunked\r\n"));
        assert!(!head.contains("proxy-authorization"));
        assert_eq!(headers(&mut remote).await, "4\r\nping\r\n0\r\n\r\n");
        remote
            .write_all(b"HTTP/1.1 204 No Content\r\n\r\n")
            .await
            .unwrap();
        assert!(headers(&mut client).await.starts_with("http/1.1 204 "));
        task.await.unwrap().unwrap();
    })
    .await
    .unwrap();
}
