//! An explicit user test, never part of route matching or background refresh.
use crate::{Snapshot, outbound};
use std::{
    io,
    net::IpAddr,
    time::{Duration, Instant},
};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

async fn trace(reader: impl tokio::io::AsyncRead + Unpin) -> io::Result<IpAddr> {
    let mut lines = BufReader::new(reader.take(16384)).lines();
    let status = lines.next_line().await?.unwrap_or_default();
    if !matches!(status.split_ascii_whitespace().nth(1), Some("200")) {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut body = false;
    while let Some(line) = lines.next_line().await? {
        if body && let Some(ip) = line.strip_prefix("ip=") {
            return ip.parse().map_err(|_| io::ErrorKind::InvalidData.into());
        }
        body |= line.is_empty();
    }
    Err(io::ErrorKind::InvalidData.into())
}

pub(crate) async fn probe(policy: Snapshot, id: &str) -> io::Result<()> {
    let start = Instant::now();
    let ip = tokio::time::timeout(Duration::from_secs(25), async {
        let host = "www.cloudflare.com";
        let stream = policy.dial_chain(id, host, 443).await?;
        let mut stream = outbound::tls(stream, host, &outbound::TLS).await?;
        stream.write_all(b"GET /cdn-cgi/trace HTTP/1.0\r\nHost: www.cloudflare.com\r\nConnection: close\r\n\r\n").await?;
        stream.flush().await?;
        trace(stream).await
    }).await??;
    serde_json::to_writer(
        io::stdout().lock(),
        &(ip, start.elapsed().as_millis().max(1)),
    )?;
    Ok(())
}

#[cfg(test)]
mod tests {
    #[tokio::test]
    async fn accepts_only_ip_in_success_body() {
        let good = b"HTTP/1.1 200 OK\r\nip=1.1.1.1\r\n\r\nfl=a\nip=2001:db8::1\n";
        assert_eq!(
            super::trace(&good[..]).await.unwrap().to_string(),
            "2001:db8::1"
        );
        for bad in [
            "HTTP/1.1 302 Redirect\r\n\r\nip=1.1.1.1\n",
            "HTTP/1.1 200 OK\r\n\r\nip=foo\n",
        ] {
            assert!(super::trace(bad.as_bytes()).await.is_err());
        }
    }
}
