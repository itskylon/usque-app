//! Usque's loopback TCP policy service. The app sends snapshots on a private
//! pipe and owns the lifetime of the process. Never log configuration or errors
//! originating from the upstream, as either may contain credentials.
mod chain_probe;
mod inbound;
#[cfg(unix)]
mod mesh;
#[cfg(not(unix))]
mod mesh {
    use std::{io, net::IpAddr};

    pub(crate) fn lookup(_: &str) -> io::Result<Option<IpAddr>> {
        Ok(None)
    }

    pub(crate) async fn dial(_: &str, _: IpAddr, _: u16) -> io::Result<crate::Stream> {
        Err(io::ErrorKind::Unsupported.into())
    }
}
mod outbound;
#[path = "../../usque-transport/src/request_log.rs"]
mod request_log;
mod routing;
mod shadowsocks;
#[cfg(target_os = "macos")]
mod system_proxy;
#[cfg(test)]
mod test_tls;
mod vless;
mod vmess;
mod websocket;

pub(crate) use outbound::{connect, direct, socks_addr, supports, valid_host};
pub(crate) use routing::Snapshot;
use std::{
    collections::HashMap,
    io::{self, BufRead, Read, Write},
    sync::Arc,
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::TcpListener,
    sync::{Semaphore, mpsc, watch},
};

const MAX_BYTES: u64 = 64 << 20;
const LOCAL_PORT: u16 = 1090;
pub(crate) trait Io: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Io for T {}
pub(crate) type Stream = Box<dyn Io>;

#[derive(Clone, Default, serde::Deserialize)]
#[serde(default)]
pub(crate) struct Node {
    name: String,
    #[serde(rename = "type")]
    kind: String,
    host: String,
    port: u16,
    username: String,
    password: String,
    options: HashMap<String, String>,
}

fn read_message(input: &mut impl BufRead, limit: u64) -> io::Result<Vec<u8>> {
    let mut data = Vec::new();
    input.take(limit + 1).read_until(b'\n', &mut data)?;
    if data.len() as u64 > limit {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(data)
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Control {
    dashboard: Dashboard,
}

#[derive(serde::Deserialize, Default)]
#[serde(default, deny_unknown_fields)]
struct Dashboard {
    after: u64,
    close: String,
    clear: bool,
}

// The app serializes requests on the same private pipe as configuration
// updates. Read and write these on the blocking thread so a large dashboard
// response can't stall the single-threaded relay reactor.
fn dashboard(line: &[u8]) -> io::Result<bool> {
    if line.len() > 1024 {
        return Ok(false);
    }
    let Ok(Control { dashboard: command }) = serde_json::from_slice::<Control>(line) else {
        return Ok(false);
    };
    let response = request_log::query(command.after, &command.close, command.clear);
    let mut output = io::stdout().lock();
    writeln!(output, "{response}")?;
    output.flush()?;
    Ok(true)
}

enum Update {
    Snapshot(Arc<Snapshot>),
    Proxy(bool),
}

fn update(line: &[u8]) -> io::Result<Update> {
    match line {
        b"proxy-enable\n" => Ok(Update::Proxy(true)),
        b"proxy-disable\n" => Ok(Update::Proxy(false)),
        _ => Snapshot::parse(line).map(|snapshot| Update::Snapshot(Arc::new(snapshot))),
    }
}

fn updates() -> mpsc::Receiver<io::Result<Update>> {
    let (tx, rx) = mpsc::channel(1);
    // A blocking stdin read must not keep the runtime alive on bind failure.
    std::thread::spawn(move || {
        let mut input = io::stdin().lock();
        loop {
            let next = match read_message(&mut input, MAX_BYTES) {
                Ok(line) if line.is_empty() => break,
                Ok(line) => match dashboard(&line) {
                    Ok(true) => continue,
                    Ok(false) => update(&line),
                    Err(_) => break,
                },
                Err(e) => Err(e),
            };
            let failed = next.is_err();
            if tx.blocking_send(next).is_err() || failed {
                break;
            }
        }
    });
    rx
}

/// Only the installed Engine implements the privileged service client. Keep
/// this capability off the network and separate from imported routing data.
pub trait ProxyControl {
    fn set_enabled(
        &mut self,
        listener: &TcpListener,
        enabled: bool,
    ) -> impl Future<Output = Result<(), &'static str>>;
    fn healthy(&self) -> bool;
}

struct LocalOnly;
impl ProxyControl for LocalOnly {
    async fn set_enabled(&mut self, _: &TcpListener, _: bool) -> Result<(), &'static str> {
        Err("MACOS_PROXY_AGENT_REQUIRED")
    }
    fn healthy(&self) -> bool {
        true
    }
}

async fn traffic(listener: &TcpListener, view: watch::Receiver<Arc<Snapshot>>) -> io::Result<()> {
    let slots = Arc::new(Semaphore::new(256));
    loop {
        let (client, _) = listener.accept().await?;
        let Ok(permit) = slots.clone().try_acquire_owned() else {
            continue;
        };
        let view = view.clone();
        tokio::spawn(async move {
            let _permit = permit;
            let _ = inbound::handle(client, view).await;
        });
    }
}

async fn controls(
    listener: &TcpListener,
    mut commands: mpsc::Receiver<io::Result<Update>>,
    current: watch::Sender<Arc<Snapshot>>,
    proxy: &mut impl ProxyControl,
    mut reply: impl FnMut(&str) -> io::Result<()>,
) -> io::Result<()> {
    let mut check = tokio::time::interval(std::time::Duration::from_secs(1));
    loop {
        tokio::select! {
            next = commands.recv() => {
                let Some(next) = next else { return Ok(()) };
                match next? {
                    Update::Snapshot(snapshot) => {
                        current.send_replace(snapshot);
                        reply("READY")?;
                    }
                    Update::Proxy(enabled) => match proxy.set_enabled(listener, enabled).await {
                        Ok(()) => reply("OK")?,
                        Err(code) => reply(&format!("ERR {code}"))?,
                    },
                }
            }
            _ = check.tick() => if !proxy.healthy() {
                return Err(io::ErrorKind::ConnectionAborted.into());
            }
        }
    }
}

pub async fn serve_with_proxy(mut proxy: impl ProxyControl) -> io::Result<()> {
    let mut commands = updates();
    let Some(initial) = commands.recv().await else {
        return Ok(());
    };
    let Update::Snapshot(initial) = initial? else {
        return Err(io::ErrorKind::InvalidInput.into());
    };
    let (current, view) = watch::channel(initial);
    let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, LOCAL_PORT)).await?;
    let reply = |line: &str| {
        let mut output = io::stdout().lock();
        writeln!(output, "{line}")?;
        output.flush()
    };
    reply("READY")?;
    // Continue forwarding during Agent requests. EOF, malformed snapshots and
    // failed replies all relinquish the lease before dropping the listener.
    let result = tokio::select! {
        result = controls(&listener, commands, current, &mut proxy, reply) => result,
        result = traffic(&listener, view) => result,
    };
    let _ = proxy.set_enabled(&listener, false).await;
    result
}

pub async fn run() -> io::Result<()> {
    match std::env::args().nth(1).as_deref() {
        None => serve_with_proxy(LocalOnly).await,
        #[cfg(target_os = "macos")]
        Some("system-proxy") => system_proxy::serve(),
        Some("preview") => {
            let mut input = io::stdin().lock();
            let (host, port): (String, u16) =
                serde_json::from_slice(&read_message(&mut input, 4096)?)?;
            let policy = Snapshot::parse(&read_message(&mut input, MAX_BYTES)?)?;
            serde_json::to_writer(io::stdout().lock(), &policy.preview(&host, port)?)?;
            Ok(())
        }
        Some("validate") => {
            Snapshot::parse(&read_message(&mut io::stdin().lock(), MAX_BYTES)?)?;
            Ok(())
        }
        Some("capabilities") => {
            let data = read_message(&mut io::stdin().lock(), MAX_BYTES)?;
            let nodes: Vec<Node> = serde_json::from_slice(&data)?;
            let flags: Vec<bool> = nodes.iter().map(supports).collect();
            serde_json::to_writer(io::stdout().lock(), &flags)?;
            Ok(())
        }
        Some("probe-chain") => {
            let (id, policy) = {
                let mut input = io::stdin().lock();
                let id: String = serde_json::from_slice(&read_message(&mut input, 128)?)?;
                (id, Snapshot::parse(&read_message(&mut input, MAX_BYTES)?)?)
            };
            chain_probe::probe(policy, &id).await
        }
        Some("probe") => {
            let data = read_message(&mut io::stdin().lock(), 1 << 20)?;
            let node = serde_json::from_slice(&data)?;
            println!("{}", outbound::probe(&node).await.unwrap_or(-1));
            Ok(())
        }
        _ => Err(io::ErrorKind::InvalidInput.into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SNAPSHOT: &[u8] = br#"{"rules":[],"routes":{},"command":"proxy-enable"}"#;

    #[test]
    fn only_exact_commands_can_change_proxy_state() {
        assert!(matches!(update(SNAPSHOT), Ok(Update::Snapshot(_))));
        assert!(matches!(update(b"proxy-enable\n"), Ok(Update::Proxy(true))));
        assert!(matches!(
            update(b"proxy-disable\n"),
            Ok(Update::Proxy(false))
        ));
        for input in [
            b"proxy-enable".as_slice(),
            b"proxy-enable \n",
            b"proxy-disable\nextra",
        ] {
            assert!(update(input).is_err());
        }
    }

    #[derive(Default)]
    struct TestProxy {
        changes: Vec<bool>,
        lost: bool,
    }
    impl ProxyControl for TestProxy {
        async fn set_enabled(
            &mut self,
            _: &TcpListener,
            enabled: bool,
        ) -> Result<(), &'static str> {
            self.changes.push(enabled);
            Ok(())
        }
        fn healthy(&self) -> bool {
            !self.lost
        }
    }

    #[tokio::test]
    async fn listener_serializes_controls_with_hot_updates_and_stops_on_agent_loss() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        assert_eq!(
            LocalOnly.set_enabled(&listener, true).await,
            Err("MACOS_PROXY_AGENT_REQUIRED")
        );
        let (current, _) = watch::channel(Arc::new(Snapshot::parse(SNAPSHOT).unwrap()));
        let (tx, rx) = mpsc::channel(6);
        for _ in 0..2 {
            for line in [b"proxy-enable\n".as_slice(), SNAPSHOT, b"proxy-disable\n"] {
                tx.try_send(update(line)).unwrap();
            }
        }
        drop(tx);
        let mut proxy = TestProxy::default();
        let mut replies = Vec::new();
        controls(&listener, rx, current.clone(), &mut proxy, |reply| {
            replies.push(reply.to_string());
            Ok(())
        })
        .await
        .unwrap();
        assert_eq!(proxy.changes, [true, false, true, false]);
        assert_eq!(replies, ["OK", "READY", "OK", "OK", "READY", "OK"]);

        let (_tx, rx) = mpsc::channel(1);
        proxy.lost = true;
        let error = controls(&listener, rx, current, &mut proxy, |_| Ok(()))
            .await
            .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::ConnectionAborted);
    }

    #[test]
    fn snapshots_are_bounded_and_separate() {
        let mut input = &b"one\ntwo\nlonger"[..];
        assert_eq!(super::read_message(&mut input, 4).unwrap(), b"one\n");
        assert_eq!(super::read_message(&mut input, 4).unwrap(), b"two\n");
        assert!(super::read_message(&mut input, 4).is_err());
    }
}
