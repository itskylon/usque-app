//! Exercise the actual helper, including its private update pipe and mesh bridge.
//! Every potential egress in these snapshots is either loopback, a Unix socket,
//! or REJECT. Never probe an existing application's listener.
#![cfg(unix)]

use serde_json::{Value, json};
use std::{
    fs,
    io::{BufRead, BufReader, ErrorKind, Write},
    os::unix::fs::DirBuilderExt,
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::mpsc,
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream, UnixListener},
    time::timeout,
};

const ENTRY: &str = "127.0.0.1:1090";
const WAIT: Duration = Duration::from_secs(5);

struct Helper {
    child: Child,
    root: PathBuf,
}

impl Drop for Helper {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = fs::remove_dir_all(&self.root);
    }
}

async fn request(host: &str, status: u8) -> TcpStream {
    let mut stream = TcpStream::connect(ENTRY).await.unwrap();
    stream.write_all(&[5, 1, 0]).await.unwrap();
    assert_eq!(stream.read_u16().await.unwrap(), 0x0500);
    let mut request = vec![5, 1, 0, 3, host.len() as u8];
    request.extend_from_slice(host.as_bytes());
    request.extend_from_slice(&443_u16.to_be_bytes());
    stream.write_all(&request).await.unwrap();
    let mut reply = [0; 10];
    stream.read_exact(&mut reply).await.unwrap();
    assert_eq!(&reply[..2], &[5, status]);
    stream
}

#[tokio::test]
async fn priority_reload_preserves_connections_and_protects_company() {
    match std::net::TcpListener::bind(ENTRY) {
        Ok(listener) => drop(listener),
        Err(e) if e.kind() == ErrorKind::AddrInUse => {
            eprintln!("SKIP priority smoke test: {ENTRY} is in use");
            return;
        }
        Err(e) => panic!("{e}"),
    }
    // Keep the Unix socket path under macOS's sockaddr_un limit.
    let root = PathBuf::from(format!("/tmp/usque-policy-{}", uuid::Uuid::new_v4()));
    fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
    let child = Command::new(env!("CARGO_BIN_EXE_usque-policy"))
        .env_clear()
        .env("USQUE_MESH_DIR", &root)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut helper = Helper { child, root };
    let output = helper.child.stdout.take().unwrap();
    let (tx, replies) = mpsc::channel();
    std::thread::spawn(move || {
        for line in BufReader::new(output).lines() {
            if tx.send(line).is_err() {
                break;
            }
        }
    });
    fs::write(
        helper.root.join("routes"),
        br#"{"nas.test":"100.64.0.2","git.corp.test":"100.64.0.3"}"#,
    )
    .unwrap();
    let mesh = UnixListener::bind(helper.root.join("tcp")).unwrap();
    let warp = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut send = |command: Value| {
        writeln!(helper.child.stdin.as_mut().unwrap(), "{command}").unwrap();
        replies.recv_timeout(WAIT).unwrap().unwrap()
    };
    let config = |first: &Value, second: &Value| {
        json!({
            "rules": [first, second, {"type":"DOMAIN-SUFFIX","value":"corp.test","target":"KNGROUP"},
                      {"type":"FINAL","target":"REJECT"}],
            "routes": {}, "warpHTTP": warp.local_addr().unwrap().port()
        })
    };
    let peer = json!({"type":"TAILSCALE","value":"","target":"TAILSCALE"});
    let reject = json!({"type":"DOMAIN-SUFFIX","value":"test","target":"REJECT"});
    assert_eq!(send(config(&peer, &reject)), "READY");
    timeout(WAIT, async {
        let fake_peer = async {
            let (socket, _) = mesh.accept().await.unwrap();
            let mut reader = tokio::io::BufReader::new(socket);
            let mut line = String::new();
            reader.read_line(&mut line).await.unwrap();
            assert_eq!(
                serde_json::from_str::<Value>(&line).unwrap(),
                json!(["nas.test", "100.64.0.2", 443])
            );
            reader.get_mut().write_u8(1).await.unwrap();
            reader.into_inner()
        };
        let (mut existing, mut peer_stream) = tokio::join!(request("nas.test", 0), fake_peer);

        // The same company host also appears in the mesh and the reject rule.
        let fake_warp = async {
            let (socket, addr) = warp.accept().await.unwrap();
            let mut reader = tokio::io::BufReader::new(socket);
            let mut line = String::new();
            reader.read_line(&mut line).await.unwrap();
            assert_eq!(line, "CONNECT git.corp.test:443 HTTP/1.1\r\n");
            while line != "\r\n" {
                line.clear();
                assert_ne!(reader.read_line(&mut line).await.unwrap(), 0);
            }
            reader
                .get_mut()
                .write_all(b"HTTP/1.1 200 OK\r\n\r\n")
                .await
                .unwrap();
            addr.port()
        };
        let (_, bridge) = tokio::join!(request("git.corp.test", 0), fake_warp);
        assert_eq!(send(config(&reject, &peer)), "READY");
        request("nas.test", 1).await;
        existing.write_u8(42).await.unwrap();
        assert_eq!(peer_stream.read_u8().await.unwrap(), 42);
        peer_stream.write_u8(17).await.unwrap();
        assert_eq!(existing.read_u8().await.unwrap(), 17);

        let mut dashboard = |command: Value| -> Value {
            serde_json::from_str(&send(json!({"dashboard": command}))).unwrap()
        };
        let snapshot = dashboard(json!({}));
        let rows = snapshot["rows"].as_array().unwrap();
        assert_eq!(rows.len(), 3);
        let active = &rows[0];
        assert_eq!(active["entry"], 1090);
        assert_eq!(active["state"], "active");
        assert_eq!(active["host"], "nas.test");
        assert_eq!(active["rule"], "TAILSCALE");
        assert_eq!(active["up"], 1);
        assert_eq!(active["down"], 1);
        assert_eq!(rows[1]["rule"], "DOMAIN-SUFFIX,corp.test");
        assert_eq!(rows[1]["group"], "KNGROUP");
        assert_eq!(rows[1]["exit"], "WARP");
        assert_eq!(rows[1]["bridge"], bridge);
        assert_eq!(rows[1]["dns"], "WARP");
        assert_eq!(rows[2]["exit"], "REJECT");
        assert_eq!(rows[2]["error"], "route unavailable or blocked");

        let close = dashboard(json!({"after":snapshot["cursor"],"close":active["id"]}));
        assert_eq!(close["accepted"], true);
        assert_eq!(
            existing.read_u8().await.unwrap_err().kind(),
            ErrorKind::UnexpectedEof
        );
        // A closed socket can be observed just before the journal receives
        // its final update. The outer timeout bounds this wait.
        loop {
            let closed = dashboard(json!({"after":close["cursor"]}));
            if closed["rows"].as_array().unwrap().iter().any(|r|
                r["id"] == active["id"] && r["state"] == "cancelled"
            ) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }

        let mut http = TcpStream::connect(ENTRY).await.unwrap();
        http.write_all(b"GET http://blocked.test/private?q=hidden HTTP/1.1\r\nHost: blocked.test\r\nAuthorization: secret\r\n\r\n").await.unwrap();
        let mut response = String::new();
        http.read_to_string(&mut response).await.unwrap();
        assert!(response.starts_with("HTTP/1.1 502"));
        let snapshot = dashboard(json!({}));
        assert_eq!(snapshot["rows"][3]["host"], "blocked.test");
        let text = snapshot.to_string();
        assert!(!text.contains("private") && !text.contains("hidden") && !text.contains("secret"));
    })
    .await
    .unwrap();
}
