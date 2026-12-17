//! Account-local history of the same cumulative counters as live statistics.
//! Sampling never changes the rate cursor and never sums frontends with tunnels.

use std::{
    collections::{BTreeMap, HashMap},
    fs,
    io::{self, Read, Write},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use serde::{Deserialize, Serialize};
use usque_core::AppConfig;
use usque_ipc::v1;
use usque_transport::TrafficSnapshot;
use uuid::Uuid;

use crate::{ActiveDataPlane, ControlService, ControlServiceError, parse_profile_id};

const BUCKET: u64 = 15 * 60;
const RETENTION: u64 = 90 * 24 * 60 * 60;
const SAMPLE: u64 = 10;
const MAX_FILE_BYTES: u64 = 1024 * 1024;
const PENDING_PREFIX: &str = ".pending-usage-";

fn clock() -> Duration {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
}

fn floor(seconds: u64) -> u64 {
    seconds - seconds % BUCKET
}

#[derive(Clone, Copy, Serialize, Deserialize)]
struct Cursor {
    generation: u64,
    at: u64,
    received: u64,
    sent: u64,
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct Bucket {
    received: u64,
    sent: u64,
    partial: bool,
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct Account {
    first: u64,
    last: u64,
    buckets: BTreeMap<u64, Bucket>,
    cursor: Option<Cursor>,
    #[serde(skip)]
    dirty: bool,
    #[serde(skip)]
    degraded: bool,
}

impl Account {
    fn observe(&mut self, generation: u64, bytes: TrafficSnapshot, now: u64) {
        let previous = self.cursor.replace(Cursor {
            generation,
            at: now,
            received: bytes.bytes_received,
            sent: bytes.bytes_sent,
        });
        self.dirty = true;
        self.last = now;
        if self.first == 0 {
            self.first = now;
        }
        let Some(prev) = previous.filter(|c| c.generation == generation) else {
            // Existing sessions may already have carried traffic before the
            // engine attached. Only subsequent changes have a known interval.
            self.buckets.entry(floor(now)).or_default().partial |= self.degraded;
            return;
        };
        // At a calendar boundary, the just-finished sample belongs to the
        // preceding period. During a long sleep never invent intermediate bins.
        let gap = now < prev.at || now.saturating_sub(prev.at) > 3 * SAMPLE;
        let end = if !gap && prev.at < now && now.is_multiple_of(BUCKET) {
            now - 1
        } else {
            now
        };
        let bucket = self.buckets.entry(floor(end)).or_default();
        let received = bytes.bytes_received.checked_sub(prev.received);
        let sent = bytes.bytes_sent.checked_sub(prev.sent);
        bucket.received = bucket.received.saturating_add(received.unwrap_or_default());
        bucket.sent = bucket.sent.saturating_add(sent.unwrap_or_default());
        bucket.partial |= gap || received.is_none() || sent.is_none();
    }

    fn prune(&mut self, now: u64) {
        let cutoff = now.saturating_sub(RETENTION);
        while self
            .buckets
            .first_key_value()
            .is_some_and(|(&at, _)| at < cutoff)
        {
            self.buckets.pop_first();
            self.dirty = true;
        }
        while self
            .buckets
            .last_key_value()
            .is_some_and(|(&at, _)| at > now)
        {
            self.buckets.pop_last();
            self.dirty = true;
        }
        if let Some((&start, _)) = self.buckets.first_key_value() {
            self.first = self.first.max(start).min(now);
            self.last = self.last.min(now);
        } else {
            self.first = 0;
            self.last = 0;
        }
    }

    fn load(path: &Path, now: u64) -> io::Result<Self> {
        let file = fs::File::open(path)?;
        let mut data = Vec::new();
        file.take(MAX_FILE_BYTES + 1).read_to_end(&mut data)?;
        if data.len() as u64 > MAX_FILE_BYTES {
            return Err(io::ErrorKind::InvalidData.into());
        }
        let mut account: Self = serde_json::from_slice(&data)?;
        if account.buckets.keys().any(|at| !at.is_multiple_of(BUCKET)) {
            return Err(io::ErrorKind::InvalidData.into());
        }
        // A persisted open cursor means shutdown missed the final sample.
        // Generation numbers are process-local and must never cross restarts.
        if account.cursor.take().is_some() {
            if let Some((_, bucket)) = account.buckets.iter_mut().next_back() {
                bucket.partial = true;
            }
            account.dirty = true;
        }
        account.prune(now);
        Ok(account)
    }

    fn save(&self, path: &Path) -> io::Result<()> {
        if self.buckets.is_empty() {
            return remove(path);
        }
        let directory = path.parent().expect("account has a parent directory");
        fs::create_dir_all(directory)?;
        let mut tmp = tempfile::Builder::new()
            .prefix(PENDING_PREFIX)
            .tempfile_in(directory)?;
        tmp.write_all(&serde_json::to_vec(self)?)?;
        tmp.as_file().sync_all()?;
        tmp.persist(path)?;
        Ok(())
    }

    fn response(&self, id: Uuid, since: u64) -> v1::TrafficHistory {
        v1::TrafficHistory {
            profile_id: id.to_string(),
            bucket_seconds: BUCKET as u32,
            first_observed_unix_seconds: self.first,
            sampled_at_unix_seconds: self.last,
            storage_degraded: self.degraded,
            buckets: self
                .buckets
                .range(floor(since)..)
                .map(|(&start, b)| v1::TrafficBucket {
                    start_unix_seconds: start,
                    bytes_received: b.received,
                    bytes_sent: b.sent,
                    partial: b.partial,
                })
                .collect(),
        }
    }
}

fn remove(path: &Path) -> io::Result<()> {
    match fs::remove_file(path) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        result => result,
    }
}

pub(super) struct Store {
    directory: PathBuf,
    accounts: Mutex<HashMap<Uuid, Account>>,
    // All writers take this on the blocking pool, *before* snapshotting.
    // A late periodic save cannot resurrect cleared data or stale cursors.
    writer: Mutex<()>,
}

impl Store {
    pub(super) fn open(root: &Path, config: &AppConfig) -> Arc<Self> {
        let directory = root.join("traffic-history");
        let now = clock().as_secs();
        let mut accounts = HashMap::new();
        if let Ok(files) = fs::read_dir(&directory) {
            for file in files.flatten() {
                if !file.file_type().is_ok_and(|kind| kind.is_file()) {
                    continue;
                }
                let path = file.path();
                if file
                    .file_name()
                    .to_string_lossy()
                    .starts_with(PENDING_PREFIX)
                {
                    // An interrupted atomic save may leave a private staging
                    // file behind. It is never a valid source of observations.
                    let _ = remove(&path);
                    continue;
                }
                let Some(id) = path
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .and_then(|s| Uuid::parse_str(s).ok())
                else {
                    continue;
                };
                if path.file_name() != Some(std::ffi::OsStr::new(&format!("{id}.json"))) {
                    continue;
                }
                if !config.profiles.iter().any(|p| p.id == id) {
                    let _ = remove(&path);
                    continue;
                }
                let account = Account::load(&path, now).unwrap_or_else(|_| Account {
                    degraded: true,
                    ..Default::default()
                });
                accounts.insert(id, account);
            }
        }
        let store = Arc::new(Self {
            directory,
            accounts: Mutex::new(accounts),
            writer: Mutex::new(()),
        });
        let _ = store.flush_sync();
        store
    }

    fn records(&self) -> MutexGuard<'_, HashMap<Uuid, Account>> {
        self.accounts.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn path(&self, id: Uuid) -> PathBuf {
        self.directory.join(format!("{id}.json"))
    }

    fn begin(&self, active: &ActiveDataPlane) {
        let mut records = self.records();
        for account in records.values_mut() {
            if account.cursor.take().is_some() {
                account.dirty = true;
            }
        }
        records.entry(active.profile_id).or_default().observe(
            active.session_generation,
            active.runtime.statistics(),
            clock().as_secs(),
        );
    }

    pub(super) fn sample(&self, active: &ActiveDataPlane) {
        self.capture(active, false);
    }

    pub(super) fn finish(&self, active: &ActiveDataPlane) {
        self.capture(active, true);
    }

    fn capture(&self, active: &ActiveDataPlane, finish: bool) {
        let mut records = self.records();
        if let Some(account) = records.get_mut(&active.profile_id)
            && account
                .cursor
                .is_some_and(|c| c.generation == active.session_generation)
        {
            account.observe(
                active.session_generation,
                active.runtime.statistics(),
                clock().as_secs(),
            );
            if finish {
                account.cursor = None;
            }
        }
    }

    fn flush_sync(&self) -> io::Result<()> {
        let _writer = self.writer.lock().unwrap_or_else(|e| e.into_inner());
        let now = clock().as_secs();
        let pending: Vec<_> = self
            .records()
            .iter_mut()
            .filter_map(|(&id, record)| {
                record.prune(now);
                std::mem::take(&mut record.dirty).then(|| (id, record.clone()))
            })
            .collect();
        let mut result = Ok(());
        for (id, snapshot) in pending {
            let saved = snapshot.save(&self.path(id));
            if let Some(record) = self.records().get_mut(&id) {
                record.degraded = saved.is_err();
                record.dirty |= saved.is_err();
            }
            result = result.and(saved);
        }
        result
    }

    pub(super) async fn flush(self: &Arc<Self>) -> Result<(), ControlServiceError> {
        let store = Arc::clone(self);
        tokio::task::spawn_blocking(move || store.flush_sync())
            .await
            .map_err(|_| ControlServiceError::TrafficHistoryStorage)?
            .map_err(|_| ControlServiceError::TrafficHistoryStorage)
    }

    pub(super) async fn erase(
        self: &Arc<Self>,
        id: Uuid,
        keep_session: bool,
    ) -> Result<(), ControlServiceError> {
        let store = Arc::clone(self);
        tokio::task::spawn_blocking(move || {
            let _writer = store.writer.lock().unwrap_or_else(|e| e.into_inner());
            remove(&store.path(id))?;
            let mut records = store.records();
            if let Some(record) = records.remove(&id)
                && keep_session
                && record.cursor.is_some()
            {
                // Keep the live baseline only in memory. The next observation
                // cannot import bytes from before the user's confirmation.
                records.insert(
                    id,
                    Account {
                        cursor: record.cursor,
                        ..Default::default()
                    },
                );
            }
            Ok::<_, io::Error>(())
        })
        .await
        .map_err(|_| ControlServiceError::TrafficHistoryStorage)?
        .map_err(|_| ControlServiceError::TrafficHistoryStorage)
    }

    pub(super) async fn clear_all(self: &Arc<Self>) -> Result<(), ControlServiceError> {
        let ids: Vec<_> = self.records().keys().copied().collect();
        let mut result = Ok(());
        for id in ids {
            result = result.and(self.erase(id, false).await);
        }
        result
    }
}

impl ControlService {
    pub(super) async fn start_traffic_sampling(&self) {
        let (profile, generation) = {
            let plane = self.data_plane.lock().await;
            let Some(active) = plane.as_ref() else { return };
            self.traffic_history.begin(active);
            (active.profile_id, active.session_generation)
        };
        // A normal transport retry retains the counter Arc. Engine installs
        // and hot Gate replacements advance the generation and rebase it.
        let weak = Arc::downgrade(&self.inner);
        tokio::spawn(async move {
            let mut saved_minute = None;
            loop {
                let Some(service) = weak.upgrade() else {
                    return;
                };
                let store = &service.traffic_history;
                if store
                    .records()
                    .get(&profile)
                    .and_then(|a| a.cursor)
                    .is_none_or(|c| c.generation != generation)
                {
                    return;
                }
                if let Some(active) = service.data_plane.lock().await.as_ref()
                    && active.session_generation == generation
                {
                    store.sample(active);
                }
                let minute = clock().as_secs() / 60;
                if saved_minute != Some(minute) {
                    let _ = store.flush().await;
                    saved_minute = Some(minute);
                }
                drop(service);
                let now = clock();
                let next = (now.as_secs() / SAMPLE + 1) * SAMPLE;
                tokio::time::sleep(Duration::from_secs(next) - now).await;
            }
        });
    }

    pub(super) async fn traffic_history(
        &self,
        request: v1::TrafficHistoryRequest,
    ) -> Result<v1::TrafficHistory, ControlServiceError> {
        let id = parse_profile_id(&request.profile_id)?;
        let _mutation = if request.clear {
            Some(self.mutation_lock.lock().await)
        } else {
            None
        };
        if self.config.read().await.active_profile_id != Some(id) {
            return Err(ControlServiceError::InvalidRequest(
                "traffic history requires the current account".into(),
            ));
        }
        if let Some(active) = self
            .data_plane
            .lock()
            .await
            .as_ref()
            .filter(|a| a.profile_id == id)
        {
            self.traffic_history.sample(active);
        }
        if request.clear {
            self.traffic_history.erase(id, true).await?;
            // Reply at the deletion boundary. A concurrent sampler can already
            // be recording a new, valid zero-byte interval for this session.
            return Ok(Account::default().response(id, 0));
        }
        let mut records = self.traffic_history.records();
        let record = records.entry(id).or_default();
        record.prune(clock().as_secs());
        Ok(record.response(id, request.since_unix_seconds))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ActiveRuntime, tests::MemoryVault};
    use usque_core::{Profile, storage::ConfigStore};

    fn bytes(received: u64, sent: u64) -> TrafficSnapshot {
        TrafficSnapshot {
            bytes_received: received,
            bytes_sent: sent,
        }
    }

    fn totals(history: &v1::TrafficHistory) -> (u64, u64) {
        history.buckets.iter().fold((0, 0), |(rx, tx), b| {
            (rx + b.bytes_received, tx + b.bytes_sent)
        })
    }

    #[test]
    fn deltas_are_per_direction_and_epoch_without_backfill() {
        let mut account = Account::default();
        let id = Uuid::new_v4();
        account.observe(1, bytes(200, 100), 1);
        account.observe(1, bytes(200, 100), 2);
        assert_eq!(totals(&account.response(id, 0)), (0, 0));
        account.observe(1, bytes(220, 120), 3);
        account.observe(1, bytes(220, 120), 4);
        // Only RX reset, so TX's last 5 bytes must still be counted.
        account.observe(1, bytes(10, 125), 5);
        account.observe(1, bytes(20, 135), 6);
        account.observe(2, bytes(700, 800), 7);
        account.observe(2, bytes(708, 802), 8);
        let result = account.response(id, 0);
        assert_eq!(totals(&result), (38, 37));
        assert_eq!(result.first_observed_unix_seconds, 1);
        assert_eq!(result.sampled_at_unix_seconds, 8);
        assert!(result.buckets[0].partial);
    }

    #[test]
    fn boundary_sample_finishes_previous_period_and_sleep_leaves_holes() {
        let mut account = Account::default();
        let id = Uuid::new_v4();
        // 2025-01-01 00:00 Asia/Singapore, a local day and month boundary.
        let boundary = 1_735_660_800;
        account.observe(1, bytes(0, 0), boundary - SAMPLE);
        account.observe(1, bytes(10, 60), boundary);
        account.observe(1, bytes(16, 62), boundary + SAMPLE);
        account.observe(1, bytes(17, 62), boundary + 5 * BUCKET);
        let history = account.response(id, 0);
        assert_eq!(history.buckets.len(), 3);
        assert_eq!(history.buckets[0].start_unix_seconds, boundary - BUCKET);
        assert_eq!(history.buckets[0].bytes_received, 10);
        assert_eq!(history.buckets[1].bytes_sent, 2);
        assert!(!history.buckets[0].partial);
        assert!(history.buckets[2].partial);
        assert_eq!(totals(&account.response(id, boundary + 2)), (7, 2));
    }

    #[test]
    fn retention_and_wire_size_are_bounded_even_with_maximum_values() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("history.json");
        let mut account = Account::default();
        let now = 2 * RETENTION;
        for i in 0..=now / BUCKET {
            account.buckets.insert(
                i * BUCKET,
                Bucket {
                    received: u64::MAX,
                    sent: u64::MAX,
                    partial: true,
                },
            );
        }
        account.prune(now);
        assert_eq!(account.buckets.len() as u64, RETENTION / BUCKET + 1);
        account.save(&path).unwrap();
        assert!(path.metadata().unwrap().len() < MAX_FILE_BYTES);
        let history = Account::load(&path, now)
            .unwrap()
            .response(Uuid::new_v4(), 0);
        assert!(usque_ipc::encode_frame(&history).unwrap().len() < usque_ipc::MAX_FRAME_SIZE);
        assert!(
            !serde_json::to_string(&history)
                .unwrap()
                .contains("bytes_received")
        );
        assert!(!format!("{history:?}").contains("bytes_sent"));
        account.prune(now + RETENTION + BUCKET);
        assert!(account.buckets.is_empty());
        assert_eq!(account.first, 0);
    }

    #[test]
    fn interrupted_checkpoint_marks_gap_and_reused_generation_gets_a_new_baseline() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("history.json");
        let mut account = Account::default();
        account.observe(1, bytes(50, 10), 1);
        account.observe(1, bytes(95, 20), 2);
        account.save(&path).unwrap();
        let mut restored = Account::load(&path, 8).unwrap();
        assert!(restored.cursor.is_none());
        restored.observe(1, bytes(500, 200), 8);
        restored.observe(1, bytes(510, 210), 9);
        let history = restored.response(Uuid::nil(), 0);
        assert_eq!(totals(&history), (55, 20));
        assert!(history.buckets[0].partial);
    }

    fn open(path: &Path) -> ControlService {
        ControlService::open_with_vault(
            ConfigStore::new(path.join("config.json")),
            Arc::new(MemoryVault::default()),
        )
        .unwrap()
    }

    async fn set_traffic(service: &ControlService, bytes: TrafficSnapshot) {
        let mut data = service.data_plane.lock().await;
        let ActiveRuntime::Harness(harness) = &mut data.as_mut().unwrap().runtime else {
            panic!("test runtime")
        };
        harness.traffic = bytes;
    }

    async fn request(
        service: &ControlService,
        id: Uuid,
        clear: bool,
    ) -> Result<v1::TrafficHistory, String> {
        let reply = service
            .handle(v1::ControlRequest {
                request_id: "history".into(),
                payload: Some(v1::control_request::Payload::TrafficHistory(
                    v1::TrafficHistoryRequest {
                        profile_id: id.to_string(),
                        clear,
                        since_unix_seconds: 0,
                    },
                )),
            })
            .await;
        match reply.payload {
            Some(v1::control_response::Payload::TrafficHistory(history)) => Ok(history),
            _ => Err(reply.error.unwrap().code),
        }
    }

    #[tokio::test]
    async fn clear_preserves_live_counters_and_disconnect_flushes_only_new_bytes() {
        let temp = tempfile::tempdir().unwrap();
        let service = open(temp.path());
        let profile = service.config_snapshot().await.active_profile().unwrap();
        let id = profile.id;
        service
            .install_test_session(profile, false, 0)
            .await
            .unwrap();
        set_traffic(&service, bytes(100, 200)).await;
        for _ in 0..2 {
            assert_eq!(
                totals(&request(&service, id, false).await.unwrap()),
                (100, 200)
            );
        }
        assert_eq!(
            request(&service, Uuid::new_v4(), true).await.unwrap_err(),
            "INVALID_ARGUMENT"
        );
        assert_eq!(
            totals(&request(&service, id, false).await.unwrap()),
            (100, 200)
        );
        let cleared = request(&service, id, true).await.unwrap();
        assert!(cleared.buckets.is_empty());
        assert_eq!(cleared.first_observed_unix_seconds, 0);
        assert_eq!(
            service.status_snapshot().await.statistics.bytes_received,
            100
        );
        set_traffic(&service, bytes(170, 204)).await;
        service.disconnect_locked().await.unwrap();
        service.await_disconnect_cleanup().await.unwrap();
        let reopened = open(temp.path());
        let restored = request(&reopened, id, false).await.unwrap();
        assert_eq!(totals(&restored), (70, 4));
        assert!(!restored.buckets[0].partial);
        assert_eq!(restored.bucket_seconds, 900);
        let path = reopened.traffic_history.path(id);
        let disk = fs::read_to_string(&path).unwrap();
        assert!(!disk.contains("Default"));
        assert!(!disk.contains("127.0.0.1"));
        let other = reopened
            .upsert_profile(Profile {
                id: Uuid::new_v4(),
                name: "Other".to_owned(),
                ..Default::default()
            })
            .await
            .unwrap();
        reopened.set_active_profile(other.id).await.unwrap();
        assert!(
            request(&reopened, other.id, false)
                .await
                .unwrap()
                .buckets
                .is_empty()
        );
        assert!(request(&reopened, id, false).await.is_err());
        reopened.delete_profile(id).await.unwrap();
        assert!(!path.exists());
    }

    #[tokio::test]
    async fn corrupt_history_is_reported_and_clear_failure_is_visible() {
        let temp = tempfile::tempdir().unwrap();
        let service = open(temp.path());
        let id = service.config_snapshot().await.active_profile_id.unwrap();
        let path = service.traffic_history.path(id);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, b"{invalid").unwrap();
        let staging = path.with_file_name(format!("{PENDING_PREFIX}interrupted"));
        fs::write(&staging, b"aborted").unwrap();
        let reopened = open(temp.path());
        assert!(!staging.exists());
        assert!(
            request(&reopened, id, false)
                .await
                .unwrap()
                .storage_degraded
        );
        fs::remove_file(&path).unwrap();
        fs::create_dir(&path).unwrap();
        assert_eq!(
            request(&reopened, id, true).await.unwrap_err(),
            "TRAFFIC_HISTORY_STORAGE"
        );
        fs::remove_dir(&path).unwrap();
        assert!(!request(&reopened, id, true).await.unwrap().storage_degraded);
    }

    #[tokio::test(start_paused = true)]
    async fn sampler_runs_without_status_reads_and_follows_hot_gate_replacement() {
        let temp = tempfile::tempdir().unwrap();
        let service = open(temp.path());
        let profile = service.config_snapshot().await.active_profile().unwrap();
        let id = profile.id;
        service
            .install_test_session(profile.clone(), false, 0)
            .await
            .unwrap();
        set_traffic(&service, bytes(40, 12)).await;
        tokio::time::sleep(Duration::from_secs(2 * SAMPLE)).await;
        let stored = service.traffic_history.records()[&id].response(id, 0);
        assert_eq!(totals(&stored), (40, 12));
        assert_eq!(
            service
                .data_plane
                .lock()
                .await
                .as_ref()
                .unwrap()
                .last_bytes_received,
            0
        );
        set_traffic(&service, bytes(100, 27)).await;
        service.hot_replace_gate(&profile).await.unwrap();
        set_traffic(&service, bytes(130, 60)).await;
        tokio::time::sleep(Duration::from_secs(2 * SAMPLE)).await;
        let stored = service.traffic_history.records()[&id].response(id, 0);
        assert_eq!(totals(&stored), (130, 60));
        service.traffic_history.flush().await.unwrap();
        let path = service.traffic_history.path(id);
        assert!(path.is_file());
        service.clear_all_data(true).await.unwrap();
        assert!(!path.exists());
        assert!(service.traffic_history.records().is_empty());
    }
}
