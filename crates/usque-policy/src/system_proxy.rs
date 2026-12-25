//! Legacy per-user journal migration only. New leases belong to the Agent.
//! Keep recovery here so user-writable journal data never crosses into root.
use std::{
    fs::{self, File, OpenOptions},
    io::{self, BufRead, Read, Write},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
};
use usque_platform::macos_proxy::{Backend, Error, Journal, NativeBackend, Result};

const LIMIT: u64 = 4 * 1024 * 1024;

pub(super) fn serve() -> io::Result<()> {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .ok_or(io::ErrorKind::InvalidInput)?;
    let dir = home.join("Library/Application Support/Usque/PolicyProxy");
    commands(
        &dir,
        &NativeBackend::default(),
        io::stdin().lock(),
        io::stdout().lock(),
    )
}

fn commands(
    dir: &Path,
    backend: &dyn Backend,
    mut input: impl BufRead,
    mut output: impl Write,
) -> io::Result<()> {
    loop {
        let line = super::read_message(&mut input, 64)?;
        let response = match line.as_slice() {
            b"" => return Ok(()),
            b"enable\n" => Err(Error::AgentRequired),
            b"disable\n" | b"recover\n" => {
                Lease::open(dir).and_then(|lease| lease.restore(backend, line == b"disable\n"))
            }
            _ => Err(Error::Unavailable),
        };
        match response {
            Ok(()) => writeln!(output, "OK")?,
            Err(error) => writeln!(output, "ERR {}", error.code())?,
        }
        output.flush()?;
    }
}

struct Lease {
    _lock: File,
    journal: PathBuf,
}

fn private_file(file: &File) -> bool {
    file.metadata()
        .is_ok_and(|m| m.is_file() && m.nlink() == 1 && private(&m))
}
fn private(m: &fs::Metadata) -> bool {
    // SAFETY: geteuid takes no arguments and has no preconditions.
    let uid = unsafe { libc::geteuid() };
    uid != 0 && m.uid() == uid && m.mode() & 0o077 == 0
}

impl Lease {
    fn open(dir: &Path) -> Result<Self> {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)
            .map_err(|_| Error::Unavailable)?;
        let metadata = dir.symlink_metadata().map_err(|_| Error::Unavailable)?;
        if !metadata.is_dir() || !private(&metadata) {
            return Err(Error::Unavailable);
        }
        let lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(dir.join("lease.lock"))
            .map_err(|_| Error::Unavailable)?;
        if !private_file(&lock) {
            return Err(Error::Unavailable);
        }
        lock.try_lock().map_err(|_| Error::Conflict)?;
        Ok(Self {
            _lock: lock,
            journal: dir.join("journal.json"),
        })
    }

    fn sync_dir(&self) -> Result<()> {
        File::open(self.journal.parent().ok_or(Error::RecoveryPending)?)
            .and_then(|dir| dir.sync_all())
            .map_err(|_| Error::RecoveryPending)
    }

    fn restore(&self, backend: &dyn Backend, interactive: bool) -> Result<()> {
        let file = match OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(&self.journal)
        {
            Ok(file) if private_file(&file) => file,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
            _ => return Err(Error::RecoveryPending),
        };
        let mut data = Vec::new();
        file.take(LIMIT + 1)
            .read_to_end(&mut data)
            .map_err(|_| Error::RecoveryPending)?;
        if data.len() as u64 > LIMIT {
            return Err(Error::RecoveryPending);
        }
        let journal: Journal = serde_json::from_slice(&data).map_err(|_| Error::RecoveryPending)?;
        journal.validate()?;
        backend.transaction(interactive, &mut |services| {
            Ok(journal.restore_patches(services))
        })?;
        fs::remove_file(&self.journal).map_err(|_| Error::RecoveryPending)?;
        self.sync_dir()
    }
}

#[cfg(test)]
mod tests;
