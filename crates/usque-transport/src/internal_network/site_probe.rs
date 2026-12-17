//! User-initiated HTTPS measurement confined to one final network.
use super::{
    HttpsIo, HttpsPurpose, InternalHttpError, InternalNetwork, InternalRequest, RuntimeHealth,
};
use std::{
    net::IpAddr,
    sync::{Arc, OnceLock},
    time::Duration,
};
use tokio::time::{Instant, timeout};
use usque_core::endpoint_subscriptions::validate_subscription_url;

pub struct SiteMeasurement {
    pub status: u16,
    pub ttfb: Duration,
    pub target_ip: IpAddr,
    pub target_location: Option<usque_core::GeoLocation>,
}

#[derive(Default)]
pub(super) struct Observation {
    pub(super) peer: OnceLock<IpAddr>,
    first_byte: Arc<OnceLock<Instant>>,
}

impl Observation {
    // Observe decrypted HTTP bytes. Neither the TLS handshake nor the time
    // taken to finish reading the headers is a first response byte.
    pub(super) fn observe(&self, stream: Box<dyn HttpsIo>) -> Box<dyn HttpsIo> {
        let first = self.first_byte.clone();
        Box::new(tokio_util::io::InspectReader::new(stream, move |bytes| {
            if !bytes.is_empty() {
                first.get_or_init(Instant::now);
            }
        }))
    }
}

fn public_site(url: &str) -> Result<String, &'static str> {
    if url.len() > 512
        || url.contains(['?', '#', '\\'])
        || url.chars().any(|c| c.is_control() || c.is_whitespace())
        || url
            .strip_prefix("https://")
            .and_then(|rest| rest.split('/').next())
            .is_none_or(|host| host.is_empty() || host.contains('@'))
    {
        return Err("invalid");
    }
    validate_subscription_url(url).map_err(|_| "invalid")
}

fn safe_error(error: InternalHttpError) -> &'static str {
    match error {
        InternalHttpError::Cancelled => "stale",
        InternalHttpError::Timeout => "timeout",
        InternalHttpError::Dns => "dns",
        InternalHttpError::Connect => "connect",
        InternalHttpError::Tls => "tls",
        _ => "protocol",
    }
}

impl InternalNetwork {
    /// No redirects, cookies, authentication, frontend routing or system fallback.
    /// An IP lookup sends the selected public IP to ip.sb only with explicit opt-in.
    pub async fn probe_site(
        &self,
        url: &str,
        locate_target: bool,
    ) -> Result<SiteMeasurement, &'static str> {
        let url = public_site(url)?;
        let mut health = self.health();
        let initial = health.borrow_and_update().clone();
        if !matches!(initial, RuntimeHealth::Connected { .. }) {
            return Err("unavailable");
        }
        let cancel = self.cancellation.child_token();
        let _guard = cancel.clone().drop_guard();
        let measure = async {
            let observation = Observation::default();
            let start = Instant::now();
            let response = timeout(
                Duration::from_secs(8),
                self.exchange_https_for(
                    InternalRequest {
                        url: &url,
                        method: http::Method::HEAD,
                        headers: vec![],
                        body: bytes::Bytes::new(),
                        limit: 1,
                        ipv6: None,
                    },
                    &cancel,
                    HttpsPurpose::SiteProbe(&observation),
                ),
            )
            .await
            .map_err(|_| "timeout")?
            .map_err(safe_error)?;
            let first_byte = observation.first_byte.get().ok_or("protocol")?;
            let target_ip = observation.peer.into_inner().ok_or("protocol")?;
            let target_location = if locate_target {
                timeout(
                    Duration::from_secs(2),
                    self.probe_geo(Some(target_ip), &cancel, HttpsPurpose::SiteLocation),
                )
                .await
                .ok()
                .flatten()
            } else {
                None
            };
            Ok(SiteMeasurement {
                status: response.status,
                ttfb: first_byte.duration_since(start),
                target_ip,
                target_location,
            })
        };
        tokio::select! {
            biased;
            _ = cancel.cancelled() => Err("stale"),
            _ = health.wait_for(|current| *current != initial) => Err("stale"),
            result = measure => result,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[test]
    fn site_probe_only_accepts_public_https_without_secrets() {
        assert_eq!(
            public_site("https://example.org:8443/test").unwrap(),
            "https://example.org:8443/test"
        );
        for url in [
            "http://example.org",
            "https://foo:pw@example.org/",
            "https://@example.org/",
            "https://example.org/?key=secret",
            "https://example.org/#secret",
            "https://example.org/\\foo",
            "https://example.org/\n",
            "https://intranet/",
            "https://127.0.0.1/",
            "https://[::1]/",
            "https://10.0.0.1/",
            "https://169.254.169.254/",
            "https://0x7f000001/",
            "https://[::ffff:127.0.0.1]/",
            &format!("https://example.org/{}", "a".repeat(513)),
        ] {
            assert_eq!(public_site(url), Err("invalid"));
        }
    }

    #[tokio::test(start_paused = true)]
    async fn site_probe_stops_at_the_first_decrypted_byte() {
        let observation = Observation::default();
        let (client, mut server) = tokio::io::duplex(256);
        let mut stream = observation.observe(Box::new(client));
        let first = Instant::now();
        server.write_all(b"H").await.unwrap();
        assert_eq!(stream.read_u8().await.unwrap(), b'H');
        tokio::time::advance(Duration::from_secs(1)).await;
        server
            .write_all(b"TTP/1.1 302 Found\r\n\r\n")
            .await
            .unwrap();
        assert_eq!(stream.read_u8().await.unwrap(), b'T');
        assert_eq!(observation.first_byte.get(), Some(&first));
    }
}
