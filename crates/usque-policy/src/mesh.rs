//! Read only the app-owned mesh helper's atomic peer snapshot. The helper
//! rechecks name + address against live membership before opening the stream.
use std::{
    collections::HashMap, fs::File, io, net::IpAddr, os::unix::fs::MetadataExt, path::PathBuf,
    sync::Mutex,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::UnixStream,
};

type Devices = HashMap<String, IpAddr>;
static CACHE: Mutex<Option<(File, Devices)>> = Mutex::new(None);

fn root() -> Option<PathBuf> {
    std::env::var_os("USQUE_MESH_DIR").map(PathBuf::from)
}

fn key(host: &str) -> String {
    host.parse::<IpAddr>().map_or_else(
        |_| host.trim_end_matches('.').to_ascii_lowercase(),
        |ip| ip.to_string(),
    )
}

pub(crate) fn lookup(host: &str) -> io::Result<Option<IpAddr>> {
    let Some(root) = root() else { return Ok(None) };
    let file = match File::open(root.join("routes")) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        other => other?,
    };
    let meta = file.metadata()?;
    let mut cache = CACHE.lock().map_err(|_| io::ErrorKind::InvalidData)?;
    if let Some((old, devices)) = cache.as_ref() {
        let prev = old.metadata()?;
        if prev.dev() == meta.dev() && prev.ino() == meta.ino() {
            return peer(devices, host);
        }
    }
    let devices = serde_json::from_reader(&file)?;
    let found = peer(&devices, host)?;
    *cache = Some((file, devices));
    Ok(found)
}

fn peer(devices: &Devices, host: &str) -> io::Result<Option<IpAddr>> {
    let ip = devices.get(&key(host)).copied();
    if let (Ok(literal), Some(found)) = (host.parse::<IpAddr>(), ip)
        && literal != found
    {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(ip)
}

pub(crate) async fn dial(host: &str, ip: IpAddr, port: u16) -> io::Result<crate::Stream> {
    let path = root().ok_or(io::ErrorKind::NotFound)?.join("tcp");
    let mut socket = UnixStream::connect(path).await?;
    let mut request = serde_json::to_vec(&(key(host), ip, port))?;
    request.push(b'\n');
    socket.write_all(&request).await?;
    if socket.read_u8().await? != 1 {
        return Err(io::ErrorKind::ConnectionRefused.into());
    }
    Ok(Box::new(socket))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_exact_device_keys() {
        let addr = "100.64.0.10".parse().unwrap();
        let map = Devices::from([("nas.ts.net".into(), addr), ("100.64.0.11".into(), addr)]);
        assert_eq!(peer(&map, "NAS.ts.net.").unwrap(), Some(addr));
        assert_eq!(peer(&map, "other.nas.ts.net").unwrap(), None);
        assert_eq!(peer(&map, "100.64.0.12").unwrap(), None);
        assert!(peer(&map, "100.64.0.11").is_err());
    }
}
