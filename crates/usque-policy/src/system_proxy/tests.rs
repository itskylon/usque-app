use super::*;
use std::sync::Mutex;
use usque_platform::macos_proxy::{Edit, Service, Value, Values};

struct Fake {
    service: Mutex<Service>,
    calls: Mutex<Vec<bool>>,
    fail_commits: Mutex<usize>,
}

impl Fake {
    fn new() -> Self {
        Self {
            service: Mutex::new(Service {
                id: "test".into(),
                eligible: true,
                values: Values::from([
                    ("HTTPEnable".into(), Value::Integer(1)),
                    ("HTTPProxy".into(), Value::Text("127.0.0.1".into())),
                    ("HTTPPort".into(), Value::Integer(9000)),
                    ("ProxyAutoConfigEnable".into(), Value::Integer(1)),
                ]),
                pac_fingerprint: "a".repeat(64),
            }),
            calls: Mutex::default(),
            fail_commits: Mutex::default(),
        }
    }

    fn values(&self) -> Values {
        self.service.lock().unwrap().values.clone()
    }

    // Simulate a previous release being interrupted after committing its proxy.
    fn legacy_lease(&self, dir: &Path) -> Lease {
        let lease = Lease::open(dir).unwrap();
        self.transaction(true, &mut |services| {
            let journal = Journal::capture(services, ([127, 0, 0, 1], 1090).into())?;
            let file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&lease.journal)
                .unwrap();
            serde_json::to_writer(file, &journal).unwrap();
            Ok(journal.apply_patches())
        })
        .unwrap();
        lease
    }

    fn run(&self, dir: &Path, input: &[u8]) -> String {
        let mut output = Vec::new();
        commands(dir, self, input, &mut output).unwrap();
        String::from_utf8(output).unwrap()
    }
}

impl Backend for Fake {
    fn transaction(&self, interactive: bool, edit: &mut Edit<'_>) -> Result<()> {
        self.calls.lock().unwrap().push(interactive);
        let mut service = self.service.lock().unwrap();
        let patches = edit(std::slice::from_ref(&service))?;
        for patch in patches {
            assert_eq!(patch.service, service.id);
            assert_eq!(patch.before.as_ref(), service.values.get(&patch.key));
            if let Some(after) = patch.after {
                service.values.insert(patch.key, after);
            } else {
                service.values.remove(&patch.key);
            }
        }
        let mut remaining = self.fail_commits.lock().unwrap();
        if *remaining > 0 {
            *remaining -= 1;
            return Err(Error::Unavailable);
        }
        Ok(())
    }
}

#[test]
fn exclusive_owner_restores_only_unchanged_groups() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("control");
    let backend = Fake::new();
    let lease = backend.legacy_lease(&dir);
    assert_eq!(lease.journal.metadata().unwrap().mode() & 0o777, 0o600);
    for prefix in ["HTTP", "HTTPS"] {
        let values = backend.values();
        assert_eq!(values[&format!("{prefix}Port")], Value::Integer(1090));
        assert_eq!(
            values[&format!("{prefix}Proxy")],
            Value::Text("127.0.0.1".into())
        );
        assert_eq!(values[&format!("{prefix}Enable")], Value::Integer(1));
    }
    assert_eq!(
        backend.run(&dir, b"recover\n"),
        "ERR SYSTEM_PROXY_CONFLICT\n"
    );
    backend
        .service
        .lock()
        .unwrap()
        .values
        .insert("HTTPPort".into(), Value::Integer(7777));
    lease.restore(&backend, true).unwrap();
    assert_eq!(backend.values()["HTTPPort"], Value::Integer(7777));
    assert!(!backend.values().contains_key("HTTPSPort"));
    assert_eq!(backend.values()["ProxyAutoConfigEnable"], Value::Integer(0));
    assert!(!lease.journal.exists());
}

#[test]
fn old_clients_cannot_acquire_interactive_rights_or_create_new_leases() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("control");
    let backend = Fake::new();
    let before = backend.values();
    assert_eq!(
        backend.run(&dir, b"enable\n"),
        "ERR MACOS_PROXY_AGENT_REQUIRED\n"
    );
    assert!(!dir.exists());
    assert_eq!(backend.run(&dir, b"disable\nrecover\n"), "OK\nOK\n");
    assert_eq!(backend.values(), before);
    assert!(backend.calls.lock().unwrap().is_empty());
}

#[test]
fn restart_recovers_a_stale_journal_and_rejects_corruption() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("control");
    let backend = Fake::new();
    let before = backend.values();
    drop(backend.legacy_lease(&dir));
    assert_eq!(backend.run(&dir, b"recover\n"), "OK\n");
    assert_eq!(backend.values(), before);
    drop(backend.legacy_lease(&dir));
    let journal = dir.join("journal.json");
    fs::write(&journal, b"{").unwrap();
    assert_eq!(
        backend.run(&dir, b"recover\n"),
        "ERR SYSTEM_PROXY_RECOVERY_PENDING\n"
    );
    assert!(journal.exists());
    assert_eq!(*backend.calls.lock().unwrap(), [true, false, true]);
}

#[test]
fn failed_legacy_restore_can_be_retried_explicitly() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("control");
    let backend = Fake::new();
    let before = backend.values();
    drop(backend.legacy_lease(&dir));
    *backend.fail_commits.lock().unwrap() = 1;
    assert_eq!(
        backend.run(&dir, b"recover\n"),
        "ERR SYSTEM_PROXY_UNAVAILABLE\n"
    );
    assert!(dir.join("journal.json").exists());
    assert_eq!(backend.run(&dir, b"disable\n"), "OK\n");
    assert!(!dir.join("journal.json").exists());
    assert_eq!(backend.values(), before);
    assert_eq!(*backend.calls.lock().unwrap(), [true, false, true]);
}
