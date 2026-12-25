//! Route only the first connection locally. Every subsequent destination,
//! including its name, is carried by the preceding proxy tunnel.
use super::{Snapshot, blocked, company};
use crate::{Node, Stream, direct, mesh, outbound, supports, valid_host};
use serde::Deserialize;
use std::{io, net::IpAddr, time::Duration};
use tokio::time::timeout;
use uuid::Uuid;

#[derive(Deserialize)]
pub(super) struct Chain {
    via: String,
    peer: Option<Node>,
    hops: Vec<Vec<String>>,
}

enum Entry {
    Direct,
    Warp,
    Mesh(IpAddr),
}

struct Plan<'a> {
    entry: Entry,
    paths: Vec<Vec<&'a Node>>,
}

// Limit both failed combinations (e.g. all alternatives point at one
// endpoint) and the number of connections attempted for a single request.
const MAX_STEPS: usize = 1024;
const MAX_PATHS: usize = 8;

fn same_endpoint(node: &Node, host: &str, port: u16) -> bool {
    node.port == port
        && match (node.host.parse::<IpAddr>(), host.parse::<IpAddr>()) {
            (Ok(a), Ok(b)) => a.to_canonical() == b.to_canonical(),
            _ => node
                .host
                .trim_end_matches('.')
                .eq_ignore_ascii_case(host.trim_end_matches('.')),
        }
}

fn reserved(name: &str) -> bool {
    matches!(name, "DIRECT" | "REJECT" | "WARP" | "TAILSCALE")
        || name.starts_with("chain:")
        || company(name)
}

impl Snapshot {
    fn allowed_endpoint(&self, host: &str, port: u16) -> bool {
        self.protected_rule(&host.trim_end_matches('.').to_ascii_lowercase(), port)
            .is_none()
    }

    fn chain_plan(&self, id: &str, host: &str, port: u16) -> Option<Plan<'_>> {
        let key = id.strip_prefix("chain:")?;
        if key.len() != 36
            || Uuid::parse_str(key).is_err()
            || !valid_host(host)
            || port == 0
            || !self.allowed_endpoint(host, port)
        {
            return None;
        }
        let chain = self.chains.get(id)?;
        let mut path = Vec::with_capacity(4);
        let entry = match (chain.via.as_str(), chain.peer.as_ref(), chain.hops.len()) {
            ("direct", None, 2..=4) => Entry::Direct,
            ("warp", None, 1..=4) if !self.warp.is_empty() => Entry::Warp,
            ("mesh", Some(peer), 0..=3)
                if matches!(peer.kind.as_str(), "http" | "socks5")
                    && !peer.name.trim().is_empty()
                    && !reserved(&peer.name)
                    && peer.options.is_empty()
                    && supports(peer)
                    && self.allowed_endpoint(&peer.host, peer.port)
                    && !same_endpoint(peer, host, port)
                    && !self.nodes.contains_key(&peer.name) =>
            {
                let ip = mesh::lookup(&peer.host).ok()??;
                let address = ip.to_string();
                if !self.allowed_endpoint(&address, peer.port)
                    || !valid_host(&address)
                    || (port == peer.port
                        && host
                            .parse::<IpAddr>()
                            .is_ok_and(|dest| dest.to_canonical() == ip.to_canonical()))
                    || self.nodes.values().any(|n| {
                        same_endpoint(n, &peer.host, peer.port)
                            || same_endpoint(n, &address, peer.port)
                    })
                {
                    return None;
                }
                path.push(peer);
                Entry::Mesh(ip)
            }
            _ => return None,
        };
        let mut plan = Plan {
            entry,
            paths: Vec::new(),
        };
        let mut steps = MAX_STEPS;
        plan.expand(self, (host, port), &chain.hops, &mut path, &mut steps);
        (!plan.paths.is_empty()).then_some(plan)
    }

    pub(super) fn chain_path(&self, id: &str, host: &str, port: u16) -> Option<Vec<&str>> {
        let plan = self.chain_plan(id, host, port)?;
        let mut names = match plan.entry {
            Entry::Direct => vec![],
            Entry::Warp => vec!["WARP"],
            Entry::Mesh(_) => vec!["Tailscale"],
        };
        names.extend(plan.paths.first()?.iter().map(|node| node.name.as_str()));
        Some(names)
    }

    pub(crate) async fn dial_chain(&self, id: &str, host: &str, port: u16) -> io::Result<Stream> {
        self.dial_chain_logged(id, host, port, None).await
    }

    pub(super) async fn dial_chain_logged(
        &self,
        id: &str,
        host: &str,
        port: u16,
        log: Option<(&crate::request_log::Entry, &super::Decision<'_>)>,
    ) -> io::Result<Stream> {
        let plan = self.chain_plan(id, host, port).ok_or_else(blocked)?;
        timeout(Duration::from_secs(20), async {
            for path in plan.paths {
                if let Some((entry, decision)) = log {
                    // This is the actual combination being tried, which may
                    // differ from the first path shown by a policy preview.
                    let mut hops = match plan.entry {
                        Entry::Direct => Vec::new(),
                        Entry::Warp => vec!["WARP"],
                        Entry::Mesh(_) => vec!["TAILSCALE"],
                    };
                    hops.extend(path.iter().map(|node| node.name.as_str()));
                    let dns = if host.parse::<IpAddr>().is_ok() {
                        "literal"
                    } else {
                        "PROXY"
                    };
                    entry.route(
                        decision.rule,
                        decision.group,
                        hops.last().copied().unwrap_or(""),
                        &hops.join(" → "),
                        dns,
                    );
                }
                let attempt = async {
                    let first = path[0];
                    let mut stream = match plan.entry {
                        Entry::Direct => direct(&first.host, first.port).await?,
                        Entry::Warp => {
                            self.dial_warp(&first.host, first.port, log.map(|(entry, _)| entry))
                                .await?
                        }
                        Entry::Mesh(ip) => mesh::dial(&first.host, ip, first.port).await?,
                    };
                    for (index, node) in path.iter().enumerate() {
                        let (next_host, next_port) = path
                            .get(index + 1)
                            .map_or((host, port), |next| (next.host.as_str(), next.port));
                        stream =
                            outbound::negotiate(stream, node, next_host, next_port, &outbound::TLS)
                                .await?;
                    }
                    Ok::<_, io::Error>(stream)
                };
                if let Ok(Ok(stream)) = timeout(Duration::from_secs(10), attempt).await {
                    return Ok(stream);
                }
            }
            Err(blocked())
        })
        .await?
    }
}

impl<'a> Plan<'a> {
    // Swift already resolved groups. Walk their alternatives lazily, without
    // expanding groups, skipping hops or materializing the Cartesian product.
    fn expand(
        &mut self,
        policy: &'a Snapshot,
        destination: (&str, u16),
        hops: &[Vec<String>],
        path: &mut Vec<&'a Node>,
        steps: &mut usize,
    ) {
        let Some((choices, rest)) = hops.split_first() else {
            self.paths.push(path.clone());
            return;
        };
        for name in choices {
            if *steps == 0 || self.paths.len() >= MAX_PATHS {
                break;
            }
            *steps -= 1;
            let Some(node) = policy.nodes.get(name) else {
                continue;
            };
            if reserved(name)
                || same_endpoint(node, destination.0, destination.1)
                || path
                    .iter()
                    .any(|prior| same_endpoint(prior, &node.host, node.port))
                || !policy.allowed_endpoint(&node.host, node.port)
            {
                continue;
            }
            path.push(node);
            self.expand(policy, destination, rest, path, steps);
            path.pop();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
    };

    const ID: &str = "chain:12345678-ABCD-4321-9000-123456789ABC";
    const DEST: &str = "destination.test";

    fn config(chain: Value) -> Value {
        json!({
            "rules": [
                {"type":"FINAL","target":ID},
                {"type":"DOMAIN-SUFFIX","value":"corp.test","target":"KNGROUP"}
            ],
            "routes": { (ID): ["DIRECT"] },
            "chains": { (ID): chain },
            "nodes": [
                {"name":"one","type":"http","host":"first.test","port":8080},
                {"name":"alias","type":"http","host":"FIRST.TEST.","port":8080},
                {"name":"two","type":"socks5","host":"second.test","port":1080},
                {"name":"corp","type":"http","host":"web.corp.test","port":8080}
            ]
        })
    }

    fn snapshot(config: Value) -> Snapshot {
        Snapshot::parse(&serde_json::to_vec(&config).unwrap()).unwrap()
    }

    #[test]
    fn first_available_path_keeps_every_hop_and_skips_loops() {
        let policy = snapshot(config(json!({
            "via":"direct","hops":[["removed", "one"],["alias","corp","two"]]
        })));
        let result = policy.preview(DEST, 443).unwrap();
        assert_eq!(result["candidates"], json!([ID]));
        assert_eq!(result["path"], json!(["one", "two"]));
        assert_eq!(
            policy.preview("second.test", 1080).unwrap()["candidates"],
            json!(["REJECT"])
        );
        let mut cfg = config(json!({"via":"direct","hops":[["one"],["alias"]]}));
        cfg["nodes"][0]["host"] = json!("::ffff:192.0.2.1");
        cfg["nodes"][1]["host"] = json!("192.0.2.1");
        assert_eq!(
            snapshot(cfg).preview(DEST, 443).unwrap()["candidates"],
            json!(["REJECT"])
        );
    }

    #[tokio::test]
    async fn protected_destinations_cannot_be_probed_through_a_chain() {
        let policy = snapshot(config(json!({"via":"direct","hops":[["one"],["two"]]})));
        for host in ["git.KN.Work.", "git.corp.test"] {
            let result = policy.preview(host, 443).unwrap();
            assert_eq!(result["candidates"], json!(["WARP"]));
            assert!(result.get("path").is_none());
            assert!(policy.dial_chain(ID, host, 443).await.is_err());
        }
    }

    #[tokio::test]
    async fn unavailable_chain_never_uses_its_namesake_route() {
        for chain in [
            json!({"via":"other","hops":[["one"],["two"]]}),
            json!({"via":"direct","hops":[["one"]]}),
            json!({"via":"direct","hops":[["one"],[],["two"]]}),
            json!({"via":"direct","hops":[["one"],["alias"]]}),
            json!({"via":"direct","hops":[["one"],["corp"]]}),
            json!({"via":"direct","hops":[["one"],["missing"]]}),
            json!({"via":"direct","hops":[["one"],[ID]]}),
            json!({"via":"direct","hops":[["one"],["DIRECT"]]}),
            json!({"via":"direct","hops":[["one"],["two"]],"peer":{}}),
            json!({"via":"warp","hops":[["one"]]}),
            json!({"via":"mesh","hops":[]}),
            json!({"via":"mesh","peer":{"name":"device","type":"https","host":"vpn.test","port":443},"hops":[]}),
        ] {
            let policy = snapshot(config(chain));
            let result = policy.preview(DEST, 443).unwrap();
            assert_eq!(result["candidates"], json!(["REJECT"]));
            assert!(result.get("path").is_none());
            assert!(
                matches!(policy.dial(DEST, 443).await, Err(e) if e.kind() == io::ErrorKind::PermissionDenied)
            );
        }
        let mut mixed = config(json!({"via":"direct","hops":[["one"],["two"]]}));
        mixed["rules"][0]["target"] = json!("bad");
        mixed["routes"]["bad"] = json!([ID, "DIRECT"]);
        let invalid = snapshot(mixed);
        assert_eq!(
            invalid.preview(DEST, 443).unwrap()["candidates"],
            json!(["REJECT"])
        );
        assert!(invalid.dial(DEST, 443).await.is_err());
        let mut cfg = config(json!({}));
        cfg["chains"] = json!({});
        assert_eq!(
            snapshot(cfg).preview(DEST, 443).unwrap()["candidates"],
            json!(["REJECT"])
        );
    }

    #[test]
    fn combinations_and_hop_count_are_bounded() {
        let mut cfg = config(json!({"via":"direct","hops":[["one"],["two"]]}));
        let mut names = Vec::new();
        for index in 0..12 {
            let name = format!("n{index}");
            cfg["nodes"].as_array_mut().unwrap().push(json!({
                "name":name,"type":"http","host":"other.test","port":8100 + index
            }));
            names.push(name);
        }
        cfg["chains"][ID]["hops"] = json!([names, names, names, names]);
        let policy = snapshot(cfg.clone());
        let plan = policy.chain_plan(ID, DEST, 443).unwrap();
        assert_eq!(plan.paths.len(), MAX_PATHS);
        assert_eq!(
            policy.chain_path(ID, DEST, 443).unwrap(),
            ["n0", "n1", "n2", "n3"]
        );
        cfg["chains"][ID]["hops"] = json!([names, names, names, names, names]);
        assert!(snapshot(cfg).chain_plan(ID, DEST, 443).is_none());
    }

    async fn expect_data(stream: &mut impl crate::Io, expected: &[u8]) {
        let mut bytes = vec![0; expected.len()];
        stream.read_exact(&mut bytes).await.unwrap();
        assert_eq!(bytes, expected);
    }

    async fn accept_http(stream: &mut impl crate::Io, authority: &str) {
        let request = format!("CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\n\r\n");
        expect_data(stream, request.as_bytes()).await;
        stream.write_all(b"HTTP/1.1 200 OK\r\n\r\n").await.unwrap();
    }

    #[tokio::test]
    async fn warp_retries_from_the_entry_then_nests_http_and_socks_without_local_dns() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mut cfg = config(json!({"via":"warp","hops":[["failed","one"],["two"]]}));
        cfg["rules"][0]["target"] = json!("selected");
        cfg["routes"]["selected"] = json!([ID]);
        cfg["warpHTTP"] = json!(listener.local_addr().unwrap().port());
        cfg["nodes"].as_array_mut().unwrap().push(json!({
            "name":"failed","type":"http","host":"fail.test","port":8080
        }));
        let policy = snapshot(cfg);
        let preview = policy.preview(DEST, 443).unwrap();
        assert_eq!(preview["target"], "selected");
        assert_eq!(preview["candidates"], json!([ID]));
        assert_eq!(preview["path"], json!(["WARP", "failed", "two"]));
        let server = async {
            let (mut first, _) = listener.accept().await.unwrap();
            accept_http(&mut first, "fail.test:8080").await;
            drop(first);
            let (mut stream, _) = listener.accept().await.unwrap();
            accept_http(&mut stream, "first.test:8080").await;
            accept_http(&mut stream, "second.test:1080").await;
            expect_data(&mut stream, &[5, 1, 0]).await;
            stream.write_all(&[5, 0]).await.unwrap();
            expect_data(&mut stream, b"\x05\x01\x00\x03\x10destination.test\x01\xbb").await;
            stream
                .write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
                .await
                .unwrap();
            expect_data(&mut stream, b"ping").await;
            stream.write_all(b"pong").await.unwrap();
        };
        let client = async {
            let mut stream = policy.dial(DEST, 443).await.unwrap();
            stream.write_all(b"ping").await.unwrap();
            expect_data(&mut stream, b"pong").await;
        };
        timeout(Duration::from_secs(3), async {
            tokio::join!(server, client)
        })
        .await
        .unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn mesh_dials_only_the_selected_device_proxy() {
        use std::{env, fs, os::unix::fs::DirBuilderExt, path::PathBuf, process::Command};
        use tokio::net::UnixListener;

        // Isolate USQUE_MESH_DIR from parallel tests and from the real app.
        if env::var_os("USQUE_MOCK_MESH").is_none() {
            let root = PathBuf::from(format!("/tmp/usque-chain-{}", Uuid::new_v4()));
            fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
            let status = Command::new(env::current_exe().unwrap())
                .args([
                    "--exact",
                    "routing::chain::tests::mesh_dials_only_the_selected_device_proxy",
                ])
                .env("USQUE_MESH_DIR", &root)
                .env("USQUE_MOCK_MESH", "1")
                .status();
            fs::remove_dir_all(&root).unwrap();
            assert!(status.unwrap().success());
            return;
        }
        let root = PathBuf::from(env::var_os("USQUE_MESH_DIR").unwrap());
        let mut cfg = config(json!({
            "via":"mesh",
            "peer":{"name":"Office","type":"http","host":"device.test","port":3128},
            "hops":[]
        }));
        let policy = snapshot(cfg.clone());
        assert_eq!(
            policy.preview(DEST, 443).unwrap()["candidates"],
            json!(["REJECT"])
        );
        fs::write(root.join("routes"), br#"{"device.test":"100.64.0.7"}"#).unwrap();
        let listener = UnixListener::bind(root.join("tcp")).unwrap();
        let preview = policy.preview(DEST, 443).unwrap();
        assert_eq!(preview["path"], json!(["Tailscale", "Office"]));
        cfg["chains"][ID]["hops"] = json!([["one"]]);
        let nested = snapshot(cfg.clone());
        assert_eq!(
            nested.preview(DEST, 443).unwrap()["path"],
            json!(["Tailscale", "Office", "one"])
        );
        let server = async {
            for nested in [false, true] {
                let (mut socket, _) = listener.accept().await.unwrap();
                expect_data(&mut socket, b"[\"device.test\",\"100.64.0.7\",3128]\n").await;
                socket.write_u8(1).await.unwrap();
                if nested {
                    accept_http(&mut socket, "first.test:8080").await;
                }
                accept_http(&mut socket, "destination.test:443").await;
                expect_data(&mut socket, b"ping").await;
            }
        };
        let client = async {
            for snapshot in [&policy, &nested] {
                let mut stream = snapshot.dial(DEST, 443).await.unwrap();
                stream.write_all(b"ping").await.unwrap();
            }
        };
        timeout(Duration::from_secs(3), async {
            tokio::join!(server, client)
        })
        .await
        .unwrap();
        for (key, value) in [
            ("type", json!("https")),
            ("name", json!("one")),
            ("options", json!({"tls":"true"})),
            ("host", json!("unknown.test")),
        ] {
            let mut bad = cfg.clone();
            bad["chains"][ID]["peer"][key] = value;
            assert!(snapshot(bad).chain_plan(ID, DEST, 443).is_none());
        }
        cfg["nodes"][0]["host"] = json!("100.64.0.7");
        cfg["nodes"][0]["port"] = json!(3128);
        assert!(snapshot(cfg).chain_plan(ID, DEST, 443).is_none());
        fs::remove_file(root.join("routes")).unwrap();
        assert!(policy.dial(DEST, 443).await.is_err());
    }
}
