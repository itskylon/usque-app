// Only the original proxy authority reaches this module, never DNS candidates.
use super::{GeoDirectPolicy, GeoRoute, GeoTarget};
use std::{collections::HashMap, io, net::IpAddr, path::Path, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::UnixStream,
};

type Devices = HashMap<String, IpAddr>;

fn key(target: GeoTarget<'_>) -> String {
    match target {
        GeoTarget::Host(host) => host.trim_end_matches('.').to_ascii_lowercase(),
        GeoTarget::Ip(ip) => ip.to_string(),
    }
}

fn protected(policy: &GeoDirectPolicy, target: GeoTarget<'_>) -> bool {
    let GeoTarget::Host(host) = target else {
        return false;
    };
    let name = key(target);
    name == "kn.work"
        || name.ends_with(".kn.work")
        || policy.custom_host(host) == Some(GeoRoute::Tunnel)
}

fn lookup(devices: &Devices, target: GeoTarget<'_>) -> Option<IpAddr> {
    let ip = *devices.get(&key(target))?;
    match target {
        GeoTarget::Ip(literal) if literal != ip => None,
        _ => Some(ip),
    }
}

#[derive(Debug, PartialEq)]
pub(crate) enum Route {
    Existing,
    Warp,
    Device(std::path::PathBuf, IpAddr),
    Unavailable,
}

fn classify(
    policy: &GeoDirectPolicy,
    target: GeoTarget<'_>,
    root: &Path,
    devices: &Devices,
) -> Route {
    if protected(policy, target) {
        return Route::Warp;
    }
    match lookup(devices, target) {
        Some(ip) => Route::Device(root.join("tcp"), ip),
        None => Route::Existing,
    }
}

// The helper atomically renames a new snapshot only on membership changes.
// Cache its parsed contents, retaining the previous file so its inode cannot be reused.
pub(crate) fn route(policy: &GeoDirectPolicy, target: GeoTarget<'_>) -> Route {
    use std::{fs::File, os::unix::fs::MetadataExt, sync::Mutex};
    static CACHE: Mutex<Option<(File, u64, Devices)>> = Mutex::new(None);
    let Some(dir) = std::env::var_os("USQUE_MESH_DIR") else {
        return Route::Existing;
    };
    let root = Path::new(&dir);
    let path = root.join("routes");
    let metadata = match path.metadata() {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Route::Existing,
        Err(_) => return Route::Unavailable,
    };
    let mut cache = CACHE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((_, inode, devices)) = cache.as_ref()
        && *inode == metadata.ino()
    {
        return classify(policy, target, root, devices);
    }
    let Ok(file) = File::open(path) else {
        return Route::Unavailable;
    };
    let Ok(meta) = file.metadata() else {
        return Route::Unavailable;
    };
    let Ok(devices) = serde_json::from_reader(&file) else {
        return Route::Unavailable;
    };
    let result = classify(policy, target, root, &devices);
    *cache = Some((file, meta.ino(), devices));
    result
}

pub(super) async fn dial(
    path: &Path,
    target: GeoTarget<'_>,
    ip: IpAddr,
    port: u16,
) -> io::Result<UnixStream> {
    tokio::time::timeout(Duration::from_secs(15), async {
        let mut socket = UnixStream::connect(path).await?;
        let request = serde_json::to_vec(&(key(target), ip, port))?;
        socket.write_all(&request).await?;
        socket.write_all(b"\n").await?;
        if socket.read_u8().await? != 1 {
            return Err(io::ErrorKind::ConnectionRefused.into());
        }
        Ok(socket)
    })
    .await?
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn original_destination_only() {
        let policy = GeoDirectPolicy::disabled();
        let ip = "100.78.2.3".parse().unwrap();
        let peers = Devices::from([("nas.tail.ts.net".into(), ip), ("100.78.2.3".into(), ip)]);
        for host in ["kn.work", "Git.KN.WORK."] {
            let conflict = Devices::from([(key(GeoTarget::Host(host)), ip)]);
            assert_eq!(
                classify(&policy, GeoTarget::Host(host), Path::new("/"), &conflict),
                Route::Warp
            );
        }
        assert_eq!(
            lookup(&peers, GeoTarget::Host("NAS.tail.ts.net.")),
            Some(ip)
        );
        assert_eq!(lookup(&peers, GeoTarget::Ip(ip)), Some(ip));
        assert_eq!(lookup(&peers, GeoTarget::from_host("100.78.2.4")), None);
        assert_eq!(lookup(&peers, GeoTarget::Host("resolved.example")), None);
        assert_eq!(lookup(&Devices::new(), GeoTarget::Ip(ip)), None);
        let Route::Device(socket, addr) =
            classify(&policy, GeoTarget::Ip(ip), Path::new("/dev/null"), &peers)
        else {
            panic!("unexpected fallback")
        };
        assert!(dial(&socket, GeoTarget::Ip(ip), addr, 443).await.is_err());
    }
}

// The native UI publishes only matching company names, never proxy credentials.
// This file is independent from Tailscale and is scoped to the owned engine.
pub(super) fn company_route(target: GeoTarget<'_>) -> io::Result<bool> {
    use std::{fs::File, os::unix::fs::MetadataExt, sync::Mutex};
    static CACHE: Mutex<Option<(File, u64, CompanyNames)>> = Mutex::new(None);
    let Some(path) = std::env::var_os("USQUE_COMPANY_NAMES") else {
        return Ok(false);
    };
    let metadata = match std::fs::metadata(&path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error),
    };
    let mut cached = CACHE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((_, inode, names)) = cached.as_ref()
        && *inode == metadata.ino()
    {
        return Ok(names.matches(target));
    }
    let file = File::open(path)?;
    let inode = file.metadata()?.ino();
    let names: CompanyNames = serde_json::from_reader(&file)?;
    let matched = names.matches(target);
    *cached = Some((file, inode, names));
    Ok(matched)
}

#[derive(serde::Deserialize)]
pub(crate) struct CompanyNames {
    exact: std::collections::HashSet<String>,
    suffix: std::collections::HashSet<String>,
}

impl CompanyNames {
    pub(crate) fn valid_for_sharing(&self) -> bool {
        !(self.exact.is_empty() && self.suffix.is_empty())
            && self.exact.iter().chain(&self.suffix).all(|name| {
                name.contains('.')
                    && name.parse::<IpAddr>().is_err()
                    && usque_core::config::canonical_bypass_domain(name).as_deref() == Some(name)
            })
    }

    pub(crate) fn matches(&self, target: GeoTarget<'_>) -> bool {
        let name = key(target);
        if self.exact.contains(&name) {
            return true;
        }
        let mut label = name.as_str();
        loop {
            if self.suffix.contains(label) {
                return true;
            }
            let Some((_, rest)) = label.split_once('.') else {
                return false;
            };
            label = rest;
        }
    }
}

#[cfg(test)]
#[test]
fn company_route_respects_dns_label_boundaries() {
    let names = CompanyNames {
        exact: ["host.example".into()].into(),
        suffix: ["corp.example".into()].into(),
    };
    for name in ["corp.example", "Git.Corp.Example.", "host.example"] {
        assert!(names.matches(GeoTarget::Host(name)));
    }
    for name in ["notcorp.example", "sub.host.example", "corp.example.test"] {
        assert!(!names.matches(GeoTarget::Host(name)));
    }
}
