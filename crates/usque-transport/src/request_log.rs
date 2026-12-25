//! Process-local connection journal. No request bytes, headers, URLs or error
//! descriptions cross this boundary. Both frontends use the same delta format.
use serde::Serialize;
use std::{
    collections::VecDeque,
    future::Future,
    io,
    pin::Pin,
    sync::{Arc, LazyLock, Mutex, MutexGuard},
    task::{Context, Poll},
    time::{Instant, SystemTime, UNIX_EPOCH},
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    net::TcpStream,
    sync::Notify,
};

// The native client starts two independent producers (engine and policy).
// Split the in-memory history budget even when no dashboard is polling.
const LIMIT: usize = 2_000 / 2;
#[derive(Default, Serialize, Clone)]
struct Row {
    id: String,
    started: u64,
    entry: u16,
    peer: u16,
    bridge: u16,
    app: String,
    host: String,
    port: u16,
    rule: String,
    group: String,
    exit: String,
    chain: String,
    dns: String,
    up: u64,
    down: u64,
    ms: Option<u64>,
    state: &'static str,
    error: String,
}
impl Row {
    fn active(&self) -> bool {
        matches!(self.state, "connecting" | "active")
    }
}
struct Slot {
    row: Row,
    changed: u64,
    dirty: bool,
    stop: Arc<Notify>,
    app: Arc<Mutex<String>>,
}
type Shared = Arc<Mutex<Slot>>;
#[derive(Default)]
struct Journal {
    rows: VecDeque<Shared>,
    revision: u64,
}
static LOG: LazyLock<Mutex<Journal>> = LazyLock::new(Default::default);
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}
fn label(s: &str, max: usize) -> String {
    if s.contains("://") || s.contains('@') || s.contains(['?', '#']) {
        return String::new();
    }
    s[..s.floor_char_boundary(max.min(s.len()))]
        .chars()
        .filter(|c| !c.is_control() && !matches!(c, '"' | '\\'))
        .collect()
}

#[derive(Clone, Default)]
pub(crate) struct Source {
    entry: u16,
    peer: u16,
    app: Arc<Mutex<String>>,
}
pub(crate) fn source(client: &TcpStream) -> Source {
    let (Ok(local), Ok(peer)) = (client.local_addr(), client.peer_addr()) else {
        return Source::default();
    };
    let src = Source {
        entry: local.port(),
        peer: peer.port(),
        ..Source::default()
    };
    #[cfg(target_os = "macos")]
    if peer.ip().is_loopback() {
        lookup::submit(format!("{peer}->{local}"), src.app.clone());
    }
    src
}
#[allow(dead_code)]
pub(crate) fn begin(client: &TcpStream) -> Entry {
    source(client).begin()
}

// Coalesce bursts. A single background worker inspects only the requested
// loopback ports. Match the full reverse tuple, never the proxy's own socket.
#[cfg(target_os = "macos")]
mod lookup {
    use super::*;
    use std::{process::Command, sync::mpsc, time::Duration};
    type Job = (String, Arc<Mutex<String>>);
    static TX: LazyLock<mpsc::SyncSender<Job>> = LazyLock::new(|| {
        let (tx, rx) = mpsc::sync_channel::<Job>(256);
        let _ = std::thread::Builder::new()
            .name("request-origin".into())
            .spawn(move || {
                while let Ok(first) = rx.recv() {
                    let mut batch = vec![first];
                    batch.extend(rx.try_iter().take(127));
                    let ports = batch
                        .iter()
                        .filter_map(|(pair, _)| pair.rsplit_once(':').map(|v| v.1))
                        .collect::<std::collections::BTreeSet<_>>()
                        .into_iter()
                        .collect::<Vec<_>>()
                        .join(",");
                    if let Ok(output) = Command::new("/usr/sbin/lsof")
                        .args([
                            "-nP",
                            "-Fpcn",
                            "-a",
                            "-sTCP:ESTABLISHED",
                            &format!("-iTCP:{ports}"),
                        ])
                        .output()
                    {
                        let mut app = String::new();
                        for line in String::from_utf8_lossy(&output.stdout).lines() {
                            if line.starts_with('p') {
                                app.clear()
                            }
                            if let Some(name) = line.strip_prefix('c') {
                                app = label(name, 64)
                            }
                            if let Some(net) = line.strip_prefix('n') {
                                for (pair, value) in &batch {
                                    if pair == net {
                                        *lock(value) = app.clone();
                                    }
                                }
                            }
                        }
                    }
                    std::thread::sleep(Duration::from_millis(120));
                }
            });
        tx
    });
    pub(super) fn submit(pair: String, app: Arc<Mutex<String>>) {
        let _ = TX.try_send((pair, app));
    }
}
struct Live {
    slot: Shared,
    start: Instant,
}
impl Drop for Live {
    fn drop(&mut self) {
        let mut s = lock(&self.slot);
        if s.row.active() {
            s.row.state = if s.row.error.is_empty() {
                "cancelled"
            } else {
                "failed"
            };
            s.dirty = true;
        }
    }
}
#[derive(Clone)]
pub(crate) struct Entry(Arc<Live>);
impl Journal {
    fn insert(&mut self, src: &Source) -> Entry {
        let row = Row {
            id: uuid::Uuid::new_v4().to_string(),
            started: SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_millis() as u64,
            entry: src.entry,
            peer: src.peer,
            state: "connecting",
            ..Row::default()
        };
        let slot = Arc::new(Mutex::new(Slot {
            row,
            changed: 0,
            dirty: true,
            stop: Arc::default(),
            app: src.app.clone(),
        }));
        if self.rows.len() == LIMIT {
            let i = self
                .rows
                .iter()
                .position(|s| !lock(s).row.active())
                .unwrap_or(0);
            self.rows.remove(i);
        }
        self.rows.push_back(slot.clone());
        Entry(Arc::new(Live {
            slot,
            start: Instant::now(),
        }))
    }
    fn delta(&mut self, after: u64, close: &str, clear: bool) -> serde_json::Value {
        if clear {
            self.rows.retain(|s| lock(s).row.active())
        }
        self.revision += 1;
        let mut accepted = false;
        let mut rows = Vec::new();
        let mut ids = Vec::new();
        for slot in &self.rows {
            let mut s = lock(slot);
            if s.row.id == close && s.row.active() {
                s.stop.notify_one();
                accepted = true;
            }
            if s.row.app.is_empty() {
                let app = lock(&s.app).clone();
                if !app.is_empty() {
                    s.row.app = app;
                    s.dirty = true
                }
            }
            if s.dirty {
                s.changed = self.revision;
                s.dirty = false
            }
            if s.changed > after || after >= self.revision {
                rows.push(s.row.clone())
            }
            ids.push(s.row.id.clone());
        }
        serde_json::json!({"cursor":self.revision,"rows":rows,"ids":ids,"accepted":accepted})
    }
}
pub fn query(after: u64, close: &str, clear: bool) -> String {
    let result = lock(&LOG).delta(after, close, clear);
    result.to_string()
}
impl Source {
    pub(crate) fn begin(&self) -> Entry {
        lock(&LOG).insert(self)
    }
}
#[allow(dead_code)]
impl Entry {
    fn edit(&self, edit: impl FnOnce(&mut Row)) {
        let mut s = lock(&self.0.slot);
        edit(&mut s.row);
        s.dirty = true;
    }
    pub(crate) fn target(&self, host: &str, port: u16) {
        self.edit(|r| {
            if host.parse::<std::net::IpAddr>().is_ok()
                || (host.len() <= 255
                    && host
                        .chars()
                        .all(|c| c.is_alphanumeric() || matches!(c, '.' | '-' | '_')))
            {
                r.host = label(host, 255);
            }
            r.port = port;
        })
    }
    pub(crate) fn bridge(&self, port: u16) {
        self.edit(|r| r.bridge = port)
    }
    pub(crate) fn route(&self, rule: &str, group: &str, exit: &str, chain: &str, dns: &str) {
        self.edit(|r| {
            r.rule = label(rule, 128);
            r.group = label(group, 80);
            r.exit = label(exit, 80);
            r.chain = label(chain, 192);
            r.dns = label(dns, 64);
        })
    }
    pub(crate) fn opened(&self) {
        self.edit(|r| {
            r.ms = Some(self.0.start.elapsed().as_millis() as u64);
            r.state = "active";
        })
    }
    pub(crate) fn fail(&self, error: &'static str) {
        self.edit(|r| r.error = label(error, 64))
    }
    pub(crate) fn upload(&self, n: usize) {
        if n > 0 {
            self.edit(|r| r.up = r.up.saturating_add(n as u64))
        }
    }
    pub(crate) fn download(&self, n: usize) {
        if n > 0 {
            self.edit(|r| r.down = r.down.saturating_add(n as u64))
        }
    }
    pub(crate) fn meter<T>(&self, inner: T) -> Meter<T> {
        Meter {
            inner,
            entry: self.clone(),
        }
    }
    pub(crate) async fn cancelled(&self) {
        let stop = lock(&self.0.slot).stop.clone();
        stop.notified().await;
    }
    pub(crate) async fn run<E>(&self, f: impl Future<Output = Result<(), E>>) -> Result<(), E> {
        let stop = lock(&self.0.slot).stop.clone();
        let (result, state) = tokio::select! {
            biased;
            _=stop.notified()=>(Ok(()),"cancelled"),
            v=f=>{let state=if v.is_err(){"failed"}else{"closed"};(v,state)}
        };
        self.edit(|r| {
            r.state = if state == "closed" && !r.error.is_empty() {
                "failed"
            } else {
                state
            };
            if state == "failed" && r.error.is_empty() {
                r.error = if r.ms.is_some() {
                    "transfer"
                } else {
                    "connect"
                }
                .into()
            }
        });
        result
    }
}
pub(crate) struct Meter<T> {
    inner: T,
    entry: Entry,
}
impl<T: AsyncRead + Unpin> AsyncRead for Meter<T> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let len = buf.filled().len();
        let result = Pin::new(&mut self.inner).poll_read(cx, buf);
        if let Poll::Ready(Ok(())) = result {
            self.entry.download(buf.filled().len() - len)
        }
        result
    }
}
impl<T: AsyncWrite + Unpin> AsyncWrite for Meter<T> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        let result = Pin::new(&mut self.inner).poll_write(cx, buf);
        if let Poll::Ready(Ok(n)) = result {
            self.entry.upload(n)
        }
        result
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn bounded_incremental_and_cancellable() {
        let mut journal = Journal::default();
        let src = Source::default();
        let live = journal.insert(&src);
        live.target("private@example.org/path", 443);
        let id = lock(&live.0.slot).row.id.clone();
        for _ in 0..LIMIT + 3 {
            drop(journal.insert(&src))
        }
        assert_eq!(journal.rows.len(), LIMIT);
        assert_eq!(2 * LIMIT, 2000);
        let first = journal.delta(0, "", false);
        assert_eq!(first["rows"][0]["host"], "");
        assert_eq!(journal.delta(1, "", false)["rows"], serde_json::json!([]));
        live.upload(8);
        live.download(15);
        let diff = journal.delta(2, &id, false);
        assert_eq!(diff["rows"].as_array().unwrap().len(), 1);
        assert_eq!(diff["rows"][0]["up"], 8);
        assert_eq!(diff["rows"][0]["down"], 15);
        assert_eq!(diff["accepted"], true);
        live.run(std::future::pending::<io::Result<()>>())
            .await
            .unwrap();
        assert_eq!(journal.delta(3, "", false)["rows"][0]["state"], "cancelled");
        assert_eq!(journal.delta(0, "", true)["ids"], serde_json::json!([]));
    }
}
