//! Immutable policy snapshot sent by the native app over stdin.
mod chain;

use crate::request_log::Entry;
use crate::{LOCAL_PORT, Node, Stream, connect, direct, supports, valid_host};
use ipnet::IpNet;
use regex::Regex;
use serde::Deserialize;
use std::{collections::HashMap, io, net::IpAddr, time::Duration};
use tokio::time::timeout;

#[derive(Deserialize)]
struct Config {
    rules: Vec<Rule>,
    routes: HashMap<String, Vec<String>>,
    #[serde(default)]
    chains: HashMap<String, chain::Chain>,
    #[serde(default)]
    nodes: Vec<Node>,
    #[serde(default, rename = "warpSocks")]
    warp_socks: u16,
    #[serde(default, rename = "warpHTTP")]
    warp_http: u16,
}

#[derive(Deserialize)]
struct Rule {
    #[serde(rename = "type")]
    kind: String,
    #[serde(default)]
    value: String,
    target: String,
}

pub(crate) struct Snapshot {
    protected: RuleSet,
    regular: RuleSet,
    mesh_order: Option<usize>,
    routes: HashMap<String, Vec<String>>,
    chains: HashMap<String, chain::Chain>,
    nodes: HashMap<String, Node>,
    warp: Vec<Node>,
}

fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid policy snapshot")
}

fn blocked() -> io::Error {
    io::Error::new(io::ErrorKind::PermissionDenied, "unavailable route")
}

fn company(name: &str) -> bool {
    name.trim().eq_ignore_ascii_case("KNGROUP")
}

struct Decision<'a> {
    index: usize,
    target: &'a str,
    rule: &'a str,
    group: &'a str,
    peer: Option<IpAddr>,
}

struct Target {
    rule: String,
    order: usize,
    name: String,
}

#[derive(Default)]
struct RuleSet {
    exact: HashMap<String, Target>,
    suffix: HashMap<String, Target>,
    other: Vec<(Matcher, Target)>,
}

enum Matcher {
    Final,
    Keyword(String),
    Wildcard(Regex),
    Network(IpNet),
    Port(u16),
}

// Translate path-style globs once, escaping regex metacharacters in the feed.
// A wildcard can match a dot. Hostnames never contain path separators.
fn wildcard(pattern: &str) -> io::Result<Regex> {
    let mut expr = String::from(r"\A");
    let mut chars = pattern.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '*' => expr.push_str(".*"),
            '?' => expr.push('.'),
            '[' => {
                expr.push('[');
                if chars.next_if_eq(&'^').is_some() {
                    expr.push('^');
                }
                let mut count = 0;
                loop {
                    match chars.next().ok_or_else(invalid)? {
                        ']' if count > 0 => break,
                        ']' | '-' => return Err(invalid()),
                        '\\' => expr.push_str(&regex::escape(
                            &chars.next().ok_or_else(invalid)?.to_string(),
                        )),
                        ch => expr.push_str(&regex::escape(&ch.to_string())),
                    }
                    if chars.next_if_eq(&'-').is_some() {
                        let end = match chars.next().ok_or_else(invalid)? {
                            ']' | '-' => return Err(invalid()),
                            '\\' => chars.next().ok_or_else(invalid)?,
                            ch => ch,
                        };
                        expr.push('-');
                        expr.push_str(&regex::escape(&end.to_string()));
                    }
                    count += 1;
                }
                expr.push(']');
            }
            '\\' => expr.push_str(&regex::escape(
                &chars.next().ok_or_else(invalid)?.to_string(),
            )),
            ch => expr.push_str(&regex::escape(&ch.to_string())),
        }
    }
    expr.push_str(r"\z");
    Regex::new(&expr).map_err(|_| invalid())
}

impl RuleSet {
    fn add(&mut self, order: usize, rule: Rule) -> io::Result<()> {
        let value = rule.value.trim().to_ascii_lowercase();
        if rule.target.trim().is_empty()
            || value.len() > 512
            || (rule.kind != "FINAL" && value.is_empty())
        {
            return Err(invalid());
        }
        // Keep only a matcher description, never a raw line from a feed.
        let label = if rule.kind == "FINAL"
            || value.contains(['@', '?', '#'])
            || (value.contains('/') && !matches!(rule.kind.as_str(), "IP-CIDR" | "IP-CIDR6"))
        {
            rule.kind.clone()
        } else {
            format!("{},{}", rule.kind, value)
        };
        let target = Target {
            rule: label,
            order,
            name: rule.target,
        };
        let other = match rule.kind.as_str() {
            "DOMAIN" | "DOMAIN-SUFFIX" => {
                let domain = value.trim_matches('.');
                if domain.is_empty() {
                    return Err(invalid());
                }
                let index = if rule.kind == "DOMAIN" {
                    &mut self.exact
                } else {
                    &mut self.suffix
                };
                index.entry(domain.to_owned()).or_insert(target);
                return Ok(());
            }
            "DOMAIN-KEYWORD" => Matcher::Keyword(value),
            "DOMAIN-WILDCARD" => Matcher::Wildcard(wildcard(&value)?),
            "IP-CIDR" | "IP-CIDR6" => {
                let net: IpNet = value.parse().map_err(|_| invalid())?;
                if net.addr().is_ipv6() != (rule.kind == "IP-CIDR6") {
                    return Err(invalid());
                }
                Matcher::Network(net)
            }
            "DEST-PORT" => Matcher::Port(
                value
                    .parse::<u16>()
                    .ok()
                    .filter(|p| *p != 0)
                    .ok_or_else(invalid)?,
            ),
            "FINAL" => Matcher::Final,
            _ => return Err(invalid()),
        };
        self.other.push((other, target));
        Ok(())
    }

    fn find(&self, host: &str, port: u16) -> Option<&Target> {
        // Prefer the earliest rule, even when a later one is more specific.
        let mut best = self.exact.get(host);
        let mut suffix = host;
        while !suffix.is_empty() {
            if let Some(candidate) = self.suffix.get(suffix)
                && best.is_none_or(|current| candidate.order < current.order)
            {
                best = Some(candidate);
            }
            let Some((_, rest)) = suffix.split_once('.') else {
                break;
            };
            suffix = rest;
        }
        // Only literal IP destinations match CIDRs. Never resolve company names here.
        let ip = host.parse::<IpAddr>().ok();
        for (matcher, target) in &self.other {
            if best.is_some_and(|current| current.order < target.order) {
                break;
            }
            let matches = match matcher {
                Matcher::Final => true,
                Matcher::Keyword(word) => host.contains(word),
                Matcher::Wildcard(pattern) => pattern.is_match(host),
                Matcher::Network(net) => ip.is_some_and(|ip| net.contains(&ip)),
                Matcher::Port(expected) => *expected == port,
            };
            if matches {
                return Some(target);
            }
        }
        best
    }
}

impl Snapshot {
    pub(crate) fn parse(line: &[u8]) -> io::Result<Self> {
        // Do not return deserialization errors that may include credentials.
        let config: Config = serde_json::from_slice(line).map_err(|_| invalid())?;
        if config.rules.len() > 250_000
            || config.warp_socks == LOCAL_PORT
            || config.warp_http == LOCAL_PORT
        {
            return Err(invalid());
        }
        let mut nodes = HashMap::with_capacity(config.nodes.len());
        for node in config.nodes {
            if node.name.trim().is_empty()
                || node.options.contains_key("localBridge")
                || !supports(&node)
                || nodes.insert(node.name.clone(), node).is_some()
            {
                return Err(invalid());
            }
        }
        let mut protected = RuleSet::default();
        let mut regular = RuleSet::default();
        let mut mesh_order = None;
        for (order, rule) in config.rules.into_iter().enumerate() {
            if rule.kind == "TAILSCALE" {
                if rule.target != "TAILSCALE" || mesh_order.replace(order).is_some() {
                    return Err(invalid());
                }
                continue;
            }
            let set = if company(&rule.target) {
                &mut protected
            } else {
                &mut regular
            };
            set.add(order, rule)?;
        }
        // Only a single selection can choose a chain. A malformed fallback
        // group must never bypass it via another candidate such as DIRECT.
        let mut routes = config.routes;
        for (group, choices) in &mut routes {
            if choices.len() > 1
                && (group.to_ascii_lowercase().contains("claude")
                    || choices.iter().any(|name| name.starts_with("chain:")))
            {
                choices.clear();
            }
        }
        let warp = [("socks5", config.warp_socks), ("http", config.warp_http)]
            .into_iter()
            .filter(|(_, port)| *port != 0)
            .map(|(kind, port)| Node {
                kind: kind.into(),
                host: "127.0.0.1".into(),
                port,
                ..Default::default()
            })
            .collect();
        Ok(Self {
            protected,
            regular,
            mesh_order,
            nodes,
            routes,
            chains: config.chains,
            warp,
        })
    }

    // Both normal routing and explicit chain probes honor these destinations.
    fn protected_rule(&self, host: &str, port: u16) -> Option<(usize, &str)> {
        self.protected
            .find(host, port)
            .map(|rule| (rule.order, rule.rule.as_str()))
            .or_else(|| {
                (host == "kn.work" || host.ends_with(".kn.work"))
                    .then_some((usize::MAX, "DOMAIN-SUFFIX,kn.work"))
            })
    }

    fn decide(&self, host: &str, port: u16) -> io::Result<Decision<'_>> {
        if port == 0 || !valid_host(host) {
            return Err(blocked());
        }
        let host = host.trim_end_matches('.').to_ascii_lowercase();
        if let Some((index, rule)) = self.protected_rule(&host, port) {
            return Ok(Decision {
                index,
                rule,
                group: "KNGROUP",
                target: "WARP",
                peer: None,
            });
        }
        let rule = self.regular.find(&host, port);
        if let Some(index) = self.mesh_order
            && rule.is_none_or(|r| index < r.order)
            && let Some(ip) = crate::mesh::lookup(&host)?
        {
            return Ok(Decision {
                index,
                rule: "TAILSCALE",
                group: "TAILSCALE",
                target: "TAILSCALE",
                peer: Some(ip),
            });
        }
        Ok(Decision {
            index: rule.map_or(usize::MAX, |r| r.order),
            rule: rule.map_or("", |r| &r.rule),
            group: rule.map_or("", |r| &r.name),
            target: rule.map_or("REJECT", |r| &r.name),
            peer: None,
        })
    }

    pub(crate) fn preview(&self, host: &str, port: u16) -> io::Result<serde_json::Value> {
        let decision = self.decide(host, port)?;
        let mut path = None;
        let mut candidates = if let Some(id) = self.chain_target(decision.target) {
            path = self.chain_path(id, host, port);
            if path.is_some() {
                vec![id]
            } else {
                vec!["REJECT"]
            }
        } else if decision.peer.is_some() {
            vec!["TAILSCALE"]
        } else {
            self.candidates(decision.target)
                .filter(|name| {
                    matches!(*name, "WARP" | "DIRECT" | "REJECT")
                        || company(name)
                        || self.nodes.contains_key(*name)
                })
                .collect()
        };
        if candidates.is_empty() {
            candidates.push("REJECT");
        }
        let mut result = serde_json::json!({
            "index": isize::try_from(decision.index).unwrap_or(-1),
            "target": decision.target,
            "candidates": candidates,
        });
        if let Some(path) = path {
            result["path"] = serde_json::json!(path);
        }
        Ok(result)
    }

    #[cfg(test)]
    fn resolve<'a>(&'a self, host: &str, port: u16) -> impl Iterator<Item = &'a str> {
        self.candidates(self.decide(host, port).unwrap().target)
    }

    fn candidates<'a>(&'a self, target: &'a str) -> impl Iterator<Item = &'a str> {
        // Borrow the pre-flattened group. An empty group must stay empty.
        let group = match target {
            "DIRECT" | "REJECT" | "WARP" | "TAILSCALE" => None,
            _ if target.starts_with("chain:") => None,
            _ => self.routes.get(target),
        };
        group
            .into_iter()
            .flatten()
            .map(String::as_str)
            .chain(group.is_none().then_some(target))
    }

    // A group may select a chain as its only egress. Never let a route
    // table entry redirect a chain ID or a protected WARP destination.
    fn chain_target<'a>(&'a self, target: &'a str) -> Option<&'a str> {
        self.candidates(target)
            .next()
            .filter(|name| name.starts_with("chain:"))
    }

    async fn dial_warp(&self, host: &str, port: u16, log: Option<&Entry>) -> io::Result<Stream> {
        for node in &self.warp {
            if let Ok(stream) = connect(node, host, port, true, log).await {
                return Ok(stream);
            }
        }
        Err(blocked())
    }

    #[cfg(test)]
    async fn dial(&self, host: &str, port: u16) -> io::Result<Stream> {
        self.dial_inner(host, port, None).await
    }

    pub(crate) async fn dial_logged(
        &self,
        host: &str,
        port: u16,
        log: &Entry,
    ) -> io::Result<Stream> {
        if valid_host(host) {
            log.target(host, port);
        }
        match self.dial_inner(host, port, Some(log)).await {
            Ok(stream) => {
                log.opened();
                Ok(Box::new(log.meter(stream)))
            }
            Err(error) => {
                // Never format upstream errors, which may contain credentials.
                log.fail(match error.kind() {
                    io::ErrorKind::PermissionDenied => "route unavailable or blocked",
                    io::ErrorKind::TimedOut => "connection timed out",
                    io::ErrorKind::ConnectionRefused => "connection refused",
                    _ => "connection failed",
                });
                Err(error)
            }
        }
    }

    async fn dial_inner(&self, host: &str, port: u16, log: Option<&Entry>) -> io::Result<Stream> {
        let decision = self.decide(host, port)?;
        let record = |exit: &str, dns: &str| {
            if let Some(entry) = log {
                let dns = if !dns.is_empty() && host.parse::<IpAddr>().is_ok() {
                    "literal"
                } else {
                    dns
                };
                entry.route(decision.rule, decision.group, exit, exit, dns);
            }
        };
        record("", "");
        if let Some(id) = self.chain_target(decision.target) {
            return self
                .dial_chain_logged(id, host, port, log.map(|e| (e, &decision)))
                .await;
        }
        timeout(Duration::from_secs(20), async {
            if let Some(ip) = decision.peer {
                record("TAILSCALE", "TAILSCALE");
                return crate::mesh::dial(host, ip, port).await;
            }
            for name in self.candidates(decision.target) {
                match name {
                    "REJECT" => {
                        record("REJECT", "");
                        return Err(blocked());
                    }
                    "DIRECT" => {
                        record("DIRECT", "SYSTEM");
                        return direct(host, port).await;
                    }
                    _ if name == "WARP" || company(name) => {
                        // A failed WARP route must never fall through to another egress.
                        record("WARP", "WARP");
                        return self.dial_warp(host, port, log).await;
                    }
                    _ => {
                        if let Some(node) = self.nodes.get(name) {
                            record(name, "PROXY");
                            if let Ok(stream) = connect(node, host, port, false, None).await {
                                return Ok(stream);
                            }
                        }
                    }
                }
            }
            Err(blocked())
        })
        .await?
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};
    use tokio::{
        io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
        net::TcpListener,
    };

    fn parsed(config: Value) -> Snapshot {
        Snapshot::parse(&serde_json::to_vec(&config).unwrap()).unwrap()
    }

    #[test]
    fn manual_claude_group_does_not_fail_over() {
        for (choices, expected) in [
            (json!(["WARP"]), json!(["WARP"])),
            (json!(["WARP", "DIRECT"]), json!(["REJECT"])),
        ] {
            let snapshot = parsed(json!({
                "rules":[{"type":"FINAL","target":"🤖 Claude SG"}],
                "routes":{"🤖 Claude SG":choices}
            }));
            assert_eq!(
                snapshot.preview("example.test", 443).unwrap()["candidates"],
                expected
            );
        }
    }

    #[test]
    fn company_overrides_regular_rules_and_route_table() {
        let policy = parsed(json!({
            "rules":[
                {"type":"DOMAIN","value":"git.company.test","target":"DIRECT"},
                {"type":"FINAL","target":"REJECT"},
                {"type":"DOMAIN-SUFFIX","value":".Company.Test.","target":" kngroup "},
                {"type":"DOMAIN-WILDCARD","value":"secure-*.test","target":"KNGROUP"}
            ],
            "routes":{"KNGROUP":["DIRECT"],"REJECT":["DIRECT"],"WARP":["DIRECT"]}
        }));
        for host in [
            "git.kn.work",
            "KN.WORK.",
            "GiT.Company.Test.",
            "company.test",
            "secure-app.test",
        ] {
            assert_eq!(
                policy.resolve(host, 443).collect::<Vec<_>>(),
                ["WARP"],
                "{host}"
            );
        }
        for host in ["evilkn.work", "evilcompany.test", "kn.work.example"] {
            assert_eq!(
                policy.resolve(host, 443).collect::<Vec<_>>(),
                ["REJECT"],
                "{host}"
            );
        }
        let empty = parsed(json!({"rules":[],"routes":{}}));
        assert_eq!(
            empty.resolve("other.test", 443).collect::<Vec<_>>(),
            ["REJECT"]
        );
    }

    #[test]
    fn preview_skips_missing_nodes_and_blocks_empty_routes() {
        for (routes, expected) in [
            (json!({}), "REJECT"),
            (json!({"group":[]}), "REJECT"),
            (json!({"group":["removed", "DIRECT"]}), "DIRECT"),
        ] {
            let policy =
                parsed(json!({"rules":[{"type":"FINAL", "target":"group"}], "routes":routes}));
            let result = policy.preview("example.test", 443).unwrap();
            assert_eq!(result["candidates"], json!([expected]));
        }
    }

    #[test]
    fn first_match_wins_across_indexes_globs_and_ports() {
        let policy = parsed(json!({
            "rules":[
                {"type":"DOMAIN-WILDCARD","value":"*.us.example","target":"wild"},
                {"type":"DOMAIN-WILDCARD","value":"[a-c]?[^0-9].example","target":"class"},
                {"type":"DOMAIN-KEYWORD","value":"block","target":"REJECT"},
                {"type":"DOMAIN","value":"single.example","target":"single"},
                {"type":"DOMAIN","value":"single.example","target":"later"},
                {"type":"DOMAIN-SUFFIX","value":"example","target":"group"},
                {"type":"DOMAIN-SUFFIX","value":"sub.example","target":"later"},
                {"type":"DOMAIN","value":"exact.example","target":"later"},
                {"type":"IP-CIDR","value":"192.0.2.0/24","target":"v4"},
                {"type":"IP-CIDR6","value":"2001:db8::/32","target":"v6"},
                {"type":"DEST-PORT","value":"993","target":"mail"},
                {"type":"FINAL","target":"DIRECT"}
            ], "routes":{"group":["first","second"],"DIRECT":["REJECT"]}
        }));
        for (host, want) in [
            ("test.us.example", "wild"),
            ("sub.test.us.example", "wild"),
            ("B2c.example", "class"),
            ("block.example", "REJECT"),
            ("single.example", "single"),
            ("192.0.2.1", "v4"),
            ("2001:db8::1", "v6"),
            ("other.test", "DIRECT"),
        ] {
            assert_eq!(
                policy.resolve(host, 443).collect::<Vec<_>>(),
                [want],
                "{host}"
            );
        }
        for host in ["exact.example", "a.sub.example", "a12.example"] {
            assert_eq!(
                policy.resolve(host, 993).collect::<Vec<_>>(),
                ["first", "second"]
            );
        }
        assert_eq!(
            policy.resolve("other.test", 993).collect::<Vec<_>>(),
            ["mail"]
        );
    }

    #[test]
    fn rejects_invalid_snapshots_and_untrusted_local_routes() {
        let node = json!({"type":"http","name":"test","host":"proxy.test","port":8080,"username":"","password":"","options":{}});
        parsed(json!({"rules":[],"routes":{},"nodes":[node]}));
        for config in [
            json!({"rules":[]}),
            json!({"routes":{}}),
            json!({"rules":[],"routes":{},"warpSocks":1090}),
            json!({"rules":[],"routes":{},"warpHTTP":1090}),
            json!({"rules":[],"routes":{},"warpHTTP":65536}),
            json!({"rules":[],"routes":{},"nodes":[node,node]}),
        ] {
            assert!(Snapshot::parse(&serde_json::to_vec(&config).unwrap()).is_err());
        }
        for (key, value) in [
            ("host", json!("127.0.0.1")),
            ("host", json!("::1")),
            ("host", json!("::ffff:127.0.0.1")),
            ("type", json!("unknown")),
            ("options", json!({"localBridge":"external"})),
            ("port", json!(0)),
            ("name", json!("")),
        ] {
            let mut invalid_node = node.clone();
            invalid_node[key] = value;
            let config = json!({"rules":[],"routes":{},"nodes":[invalid_node]});
            assert!(Snapshot::parse(&serde_json::to_vec(&config).unwrap()).is_err());
        }
        for (kind, value) in [
            ("RULE-SET", "unexpanded"),
            ("DOMAIN-SUFFIX", "."),
            ("IP-CIDR", "192.0.2.0/33"),
            ("IP-CIDR6", "192.0.2.0/24"),
            ("DOMAIN-WILDCARD", "[abc"),
            ("DOMAIN-WILDCARD", "a\\"),
            ("DEST-PORT", "0"),
            ("DEST-PORT", "65536"),
        ] {
            let config =
                json!({"rules":[{"type":kind,"value":value,"target":"KNGROUP"}],"routes":{}});
            assert!(
                Snapshot::parse(&serde_json::to_vec(&config).unwrap()).is_err(),
                "{kind} {value}"
            );
        }
    }

    #[test]
    fn preserve_empty_groups_and_unmapped_node_names() {
        let policy = parsed(json!({
            "rules":[
                {"type":"DOMAIN","value":"absent.test","target":"empty"},
                {"type":"FINAL","target":"node"}
            ],
            "routes":{"empty":[]}
        }));
        assert_eq!(policy.resolve("absent.test", 443).next(), None);
        assert!(policy.resolve("elsewhere.test", 443).eq(["node"]));
    }

    #[tokio::test]
    async fn unavailable_warp_never_tries_another_egress() {
        let policy = parsed(json!({
            "rules":[{"type":"FINAL","target":"group"}],
            "routes":{"group":["missing","WARP","DIRECT"]},
            "warpSocks":0,"warpHTTP":0
        }));
        for host in ["git.kn.work", "example.test"] {
            let result = policy.dial(host, 443).await;
            assert!(matches!(result, Err(err) if err.kind() == io::ErrorKind::PermissionDenied));
        }
    }

    #[tokio::test]
    async fn warp_falls_back_to_http_without_resolving_the_destination() {
        let socks = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let http = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let policy = parsed(json!({
            "rules":[{"type":"FINAL","target":"REJECT"}],"routes":{},
            "warpSocks":socks.local_addr().unwrap().port(),
            "warpHTTP":http.local_addr().unwrap().port()
        }));
        let server = async {
            let (mut failed, _) = socks.accept().await.unwrap();
            assert_eq!(failed.read_u8().await.unwrap(), 5);
            drop(failed);
            let (stream, _) = http.accept().await.unwrap();
            let mut reader = BufReader::new(stream);
            let mut line = String::new();
            reader.read_line(&mut line).await.unwrap();
            assert_eq!(line, "CONNECT git.kn.work:443 HTTP/1.1\r\n");
            while line != "\r\n" {
                line.clear();
                assert_ne!(reader.read_line(&mut line).await.unwrap(), 0);
            }
            reader
                .get_mut()
                .write_all(b"HTTP/1.1 200 OK\r\n\r\n")
                .await
                .unwrap();
            let mut buf = [0; 4];
            reader.read_exact(&mut buf).await.unwrap();
            assert_eq!(&buf, b"ping");
        };
        let client = async {
            let mut tunnel = policy.dial("git.kn.work", 443).await.unwrap();
            tunnel.write_all(b"ping").await.unwrap();
        };
        timeout(Duration::from_secs(3), async {
            tokio::join!(server, client)
        })
        .await
        .unwrap();
    }
}
