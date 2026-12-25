//! Session-bound bridge from the app's authenticated tsnet listener. This
//! module never listens on an IP address or dials via the host network.
mod http;

use crate::{
    InternalNetwork,
    geo_direct::{GeoTarget, mesh::CompanyNames},
    netstack::RuntimeHealth,
    tcp::FlowClass,
};
use std::{
    fs, io,
    os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt},
    path::PathBuf,
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::AsyncReadExt,
    net::{UnixListener, UnixStream},
    task::JoinSet,
    time::{Instant, timeout},
};
use tokio_util::{sync::CancellationToken, task::AbortOnDropHandle};
use uuid::Uuid;

fn uid() -> u32 {
    // SAFETY: geteuid has no arguments or preconditions.
    unsafe { libc::geteuid() }
}

#[derive(serde::Deserialize)]
struct Grant {
    version: Uuid,
    profile: Uuid,
    socket: u64,
    names: CompanyNames,
}

impl Grant {
    fn permits(&self, host: &str, port: u16) -> bool {
        matches!(port, 80 | 443)
            && usque_core::config::canonical_bypass_domain(host).as_deref() == Some(host)
            && self.names.matches(GeoTarget::Host(host))
    }
}

struct Bridge {
    path: PathBuf,
    socket: u64,
    profile: Uuid,
}

impl Bridge {
    fn bind(path: PathBuf, profile: Uuid) -> io::Result<(Self, UnixListener)> {
        let denied = io::ErrorKind::PermissionDenied;
        let dir = path.parent().ok_or(denied)?.symlink_metadata()?;
        if !path.is_absolute()
            || path.file_name() != Some("warp-share.sock".as_ref())
            || !dir.is_dir()
            || dir.uid() != uid()
            || dir.mode() & 0o077 != 0
        {
            return Err(denied.into());
        }
        // A previous engine might have crashed. Never replace a live endpoint.
        if let Ok(old) = path.symlink_metadata() {
            if !old.file_type().is_socket()
                || old.uid() != uid()
                || !matches!(std::os::unix::net::UnixStream::connect(&path),
                   Err(e) if e.kind() == io::ErrorKind::ConnectionRefused)
            {
                return Err(denied.into());
            }
            fs::remove_file(&path)?;
        }
        let listener = UnixListener::bind(&path)?;
        let socket = path.symlink_metadata()?.ino();
        let bridge = Self {
            path,
            socket,
            profile,
        };
        fs::set_permissions(&bridge.path, fs::Permissions::from_mode(0o600))?;
        bridge.revoke();
        Ok((bridge, listener))
    }

    fn current(&self) -> bool {
        self.path
            .symlink_metadata()
            .is_ok_and(|m| m.ino() == self.socket && m.file_type().is_socket())
    }

    fn revoke(&self) {
        if self.current() {
            let _ = fs::remove_file(self.path.with_extension("json"));
        }
    }

    fn grant(&self, version: Uuid) -> io::Result<(Grant, u64)> {
        let file = fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(self.path.with_extension("json"))?;
        let meta = file.metadata()?;
        if !meta.is_file()
            || meta.uid() != uid()
            || meta.mode() & 0o077 != 0
            || meta.len() > 1_048_576
            || !self.current()
        {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        let grant: Grant = serde_json::from_reader(io::BufReader::new(file))?;
        if grant.version != version
            || grant.profile != self.profile
            || grant.socket != self.socket
            || !grant.names.valid_for_sharing()
        {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        Ok((grant, meta.ino()))
    }

    fn valid(&self, inode: u64) -> bool {
        self.path
            .with_extension("json")
            .symlink_metadata()
            .is_ok_and(|m| {
                m.ino() == inode && m.is_file() && m.uid() == uid() && m.mode() & 0o077 == 0
            })
    }
}

impl Drop for Bridge {
    fn drop(&mut self) {
        if self.current() {
            self.revoke();
            let _ = fs::remove_file(&self.path);
        }
    }
}

pub(crate) struct Server {
    _task: AbortOnDropHandle<()>,
}

impl Server {
    pub(crate) fn start(profile: Uuid, network: InternalNetwork) -> Option<Self> {
        let path = std::env::var_os("USQUE_WARP_SHARE_SOCKET")?;
        let (bridge, listener) = Bridge::bind(path.into(), profile).ok()?;
        Some(Self {
            _task: AbortOnDropHandle::new(tokio::spawn(run(Arc::new(bridge), listener, network))),
        })
    }
}

async fn run(bridge: Arc<Bridge>, listener: UnixListener, network: InternalNetwork) {
    let mut health = network.health();
    let mut generation = health.borrow_and_update().reconnect_count();
    let mut clients = JoinSet::new();
    loop {
        tokio::select! {
            biased;
            result = health.changed() => {
                if result.is_err() { break; }
                let state = health.borrow_and_update();
                if !matches!(*state, RuntimeHealth::Connected { .. }) || generation != state.reconnect_count() {
                    bridge.revoke();
                    clients.abort_all();
                }
                generation = state.reconnect_count();
            }
            Some(_) = clients.join_next(), if !clients.is_empty() => (),
            accepted = listener.accept() => {
                let Ok((client,_)) = accepted else { break };
                if clients.len() < 64 && matches!(*health.borrow(), RuntimeHealth::Connected { .. })
                    && client.peer_cred().is_ok_and(|cred| cred.uid() == uid()) {
                    clients.spawn(serve(client, bridge.clone(), network.clone()));
                }
            }
        }
    }
}

async fn read_version(client: &mut UnixStream) -> io::Result<Uuid> {
    let mut line = [0u8; 37];
    timeout(Duration::from_secs(3), client.read_exact(&mut line)).await??;
    if line[36] != b'\n' {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Uuid::try_parse_ascii(&line[..36]).map_err(|_| io::ErrorKind::InvalidData.into())
}

async fn serve(
    mut client: UnixStream,
    bridge: Arc<Bridge>,
    network: InternalNetwork,
) -> io::Result<()> {
    let version = read_version(&mut client).await?;
    let (grant, inode) = bridge.grant(version)?;
    let watch = bridge.clone();
    let relay = http::serve(client, move |host, port| async move {
        if !grant.permits(&host, port) || !bridge.valid(inode) {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        let (stream, _) = network
            .connect_endpoint(
                &usque_core::chain_exit::Endpoint { host, port },
                &CancellationToken::new(),
                Instant::now() + Duration::from_secs(12),
                FlowClass::Business,
            )
            .await
            .map_err(|_| io::ErrorKind::NotConnected)?;
        if !bridge.valid(inode) {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        Ok(stream)
    });
    // The helper closes both sides on revocation. Also cancel established
    // streams if the app withdraws the grant before the helper acknowledges.
    tokio::select! {
        result = relay => result,
        _ = async { while watch.valid(inode) { tokio::time::sleep(Duration::from_millis(500)).await; } }
            => Err(io::ErrorKind::PermissionDenied.into()),
    }
}

#[cfg(test)]
mod tests;
