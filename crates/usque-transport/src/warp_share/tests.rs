use super::*;
use crate::{
    netstack::RuntimePath,
    tcp::{DialError, TcpDialer, TcpStream, TcpTarget},
};
use tokio::{io::AsyncWriteExt, sync::watch};

struct NoNetwork;

#[async_trait::async_trait]
impl TcpDialer for NoNetwork {
    async fn connect(
        &self,
        _: TcpTarget,
        _: Instant,
        _: &CancellationToken,
        _: FlowClass,
    ) -> Result<TcpStream, DialError> {
        panic!("no dial is allowed without the enterprise resolver")
    }
}

fn publish(bridge: &Bridge, version: Uuid) {
    let grant = serde_json::json!({
        "version": version.to_string().to_uppercase(),
        "profile": bridge.profile,
        "socket": bridge.socket,
        "names": { "exact": ["portal.test"], "suffix": ["example.test"] }
    });
    let path = bridge.path.with_extension("json");
    fs::write(&path, grant.to_string()).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
}

fn tempdir() -> tempfile::TempDir {
    let dir = tempfile::tempdir_in("/private/tmp").unwrap();
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
    dir
}

#[tokio::test]
async fn grants_require_private_paths_current_socket_profile_and_version() {
    let dir = tempdir();
    let path = dir.path().join("warp-share.sock");
    let id = Uuid::new_v4();
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o755)).unwrap();
    assert!(Bridge::bind(path.clone(), id).is_err());
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let (mut bridge, listener) = Bridge::bind(path.clone(), id).unwrap();
    assert_eq!(path.symlink_metadata().unwrap().mode() & 0o777, 0o600);
    assert!(Bridge::bind(path.clone(), id).is_err());
    let version = Uuid::new_v4();
    assert!(bridge.grant(version).is_err());
    publish(&bridge, version);
    let (grant, inode) = bridge.grant(version).unwrap();
    assert!(grant.permits("portal.test", 80) && grant.permits("git.example.test", 443));
    assert!(grant.permits("example.test", 443));
    for host in [
        "x.portal.test",
        "notexample.test",
        "example.test.org",
        "127.0.0.1",
    ] {
        assert!(!grant.permits(host, 443));
    }
    assert!(!grant.permits("portal.test", 22));
    assert!(bridge.grant(Uuid::new_v4()).is_err());
    bridge.profile = Uuid::new_v4();
    assert!(bridge.grant(version).is_err());
    bridge.profile = id;
    let file = path.with_extension("json");
    fs::set_permissions(&file, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(!bridge.valid(inode) && bridge.grant(version).is_err());
    let old = fs::read(&file).unwrap();
    drop(listener);
    drop(bridge);
    assert!(!path.exists() && !file.exists());
    let (new, _) = Bridge::bind(path, id).unwrap();
    fs::write(&file, old).unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
    assert!(new.grant(version).is_err());
}

#[test]
fn refuse_overbroad_or_malformed_rules() {
    for suffix in [
        vec![],
        vec!["com"],
        vec!["example.test", "*.test"],
        vec!["10.0.0.1"],
    ] {
        let names: CompanyNames = serde_json::from_value(serde_json::json!({
            "exact": [], "suffix": suffix
        }))
        .unwrap();
        assert!(!names.valid_for_sharing());
    }
}

#[tokio::test]
async fn local_bridge_rejects_unknown_hosts_and_revokes_on_reconnect() {
    let dir = tempdir();
    let path = dir.path().join("warp-share.sock");
    let (bridge, listener) = Bridge::bind(path.clone(), Uuid::new_v4()).unwrap();
    let version = Uuid::new_v4();
    publish(&bridge, version);
    let connected = |reconnect_count| RuntimeHealth::Connected {
        path: RuntimePath {
            transport: usque_core::Transport::Http3,
            endpoint_family: usque_core::AddressFamily::Ipv4,
            ipv4_available: true,
            ipv6_available: false,
        },
        reconnect_count,
    };
    let (health, rx) = watch::channel(connected(0));
    let network = InternalNetwork::for_streams(Arc::new(NoNetwork), rx, CancellationToken::new());
    assert!(
        network
            .clone()
            .for_warp_share(Arc::new(crate::geo_direct::GeoDirectPolicy::disabled()))
            .is_none()
    );
    let task = tokio::spawn(run(Arc::new(bridge), listener, network));
    for (host, status) in [("notexample.test", 403), ("git.example.test", 502)] {
        let mut client = UnixStream::connect(&path).await.unwrap();
        let req = format!("{version}\nCONNECT {host}:443 HTTP/1.1\r\nHost: {host}:443\r\n\r\n");
        client.write_all(req.as_bytes()).await.unwrap();
        let mut reply = String::new();
        timeout(Duration::from_secs(2), client.read_to_string(&mut reply))
            .await
            .unwrap()
            .unwrap();
        assert!(reply.starts_with(&format!("HTTP/1.1 {status} ")), "{reply}");
    }
    let mut pending = UnixStream::connect(&path).await.unwrap();
    pending
        .write_all(format!("{version}\n").as_bytes())
        .await
        .unwrap();
    health.send_replace(connected(1));
    let result = timeout(Duration::from_secs(2), pending.read_u8())
        .await
        .unwrap();
    assert!(result.is_err() && !path.with_extension("json").exists());
    drop(health);
    task.await.unwrap();
    assert!(!path.exists());
}

struct TestWebsite;

#[async_trait::async_trait]
impl TcpDialer for TestWebsite {
    async fn connect(
        &self,
        target: TcpTarget,
        _: Instant,
        _: &CancellationToken,
        class: FlowClass,
    ) -> Result<TcpStream, DialError> {
        assert_eq!(class, FlowClass::Business);
        assert!(matches!(
            target.authority(),
            "192.0.2.17:80" | "[2001:db8::17]:80"
        ));
        let (client, mut site) = tokio::io::duplex(4096);
        tokio::spawn(async move {
            let mut data = vec![];
            while !data.ends_with(b"\r\n\r\n") {
                data.push(site.read_u8().await.unwrap());
            }
            let request = String::from_utf8(data).unwrap().to_ascii_lowercase();
            assert!(request.starts_with("get /probe http/1.1\r\n"));
            assert!(request.contains("\r\nhost: git.example.test\r\n"));
            site.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\nallowed")
                .await
                .unwrap();
        });
        Ok(Box::new(client))
    }
}

#[tokio::test]
async fn authorized_peer_reaches_company_site_through_in_memory_gateway() {
    crate::encrypted_dns::tests::with_test_gateway(async |resolver| {
        let dir = tempdir();
        let path = dir.path().join("warp-share.sock");
        let (bridge, listener) = Bridge::bind(path.clone(), Uuid::new_v4()).unwrap();
        let version = Uuid::new_v4();
        publish(&bridge, version);
        let (health, rx) = watch::channel(RuntimeHealth::Connected {
            path: RuntimePath {
                transport: usque_core::Transport::Http3,
                endpoint_family: usque_core::AddressFamily::Ipv4,
                ipv4_available: true,
                ipv6_available: false,
            },
            reconnect_count: 0,
        });
        let network = InternalNetwork::for_streams(Arc::new(TestWebsite), rx, CancellationToken::new())
            .with_resolver(resolver)
            .for_warp_share(Arc::new(crate::geo_direct::GeoDirectPolicy::disabled()))
            .unwrap();
        let task = tokio::spawn(run(Arc::new(bridge), listener, network));
        let mut client = UnixStream::connect(&path).await.unwrap();
        let request = format!("{version}\nGET http://git.example.test/probe HTTP/1.1\r\nHost: git.example.test\r\n\r\n");
        client.write_all(request.as_bytes()).await.unwrap();
        let mut reply = String::new();
        timeout(Duration::from_secs(4), client.read_to_string(&mut reply)).await.unwrap().unwrap();
        assert!(reply.starts_with("HTTP/1.1 200 ") && reply.ends_with("allowed"), "{reply}");
        drop(health);
        task.await.unwrap();
    }).await;
}
