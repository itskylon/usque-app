//! A device policy belongs to one WARP session. Never pass the overlay back
//! to the shared profile store, settings IPC, or hot-update rollback.

use std::{borrow::Cow, time::Duration};
use tokio_util::sync::CancellationToken;
use usque_core::{
    DnsMode, IdentityProvider, Profile, ProxyDnsMode, RegistrationError, WarpDnsSettings,
    WarpIdentity,
    config::{DEFAULT_DNS_V4, DEFAULT_DNS_V6},
};

const POLICY_TIMEOUT: Duration = Duration::from_secs(3);

pub(super) fn eligible(profile: &Profile) -> bool {
    let defaults = [
        std::net::IpAddr::V4(DEFAULT_DNS_V4),
        std::net::IpAddr::V6(DEFAULT_DNS_V6),
    ];
    usque_transport::ENCRYPTED_DIRECT_DNS_ENABLED
        && !profile.chain_enabled()
        && profile.warp_dns == WarpDnsSettings::default()
        && profile.dns_mode == DnsMode::Tunnel
        && profile.dns_servers == defaults
        && profile.proxy.dns_mode == ProxyDnsMode::Remote
        && profile.proxy.dns_servers == defaults
}

/// None only on cancellation. A missing device policy leaves the existing
/// remote resolver intact. Once selected, Gateway answers are authoritative.
pub(super) async fn runtime_profile<'a>(
    profile: &'a Profile,
    identity: &WarpIdentity,
    cancel: &CancellationToken,
) -> Option<Cow<'a, Profile>> {
    select(profile, identity.provider(), cancel, async {
        #[cfg(not(test))]
        {
            usque_core::ConsumerRegistrationClient::new()?
                .zero_trust_dns(identity)
                .await
        }
        #[cfg(test)]
        Ok(None) // Unit fixtures must not contact a live registration service.
    })
    .await
}

async fn select<'a>(
    profile: &'a Profile,
    provider: &IdentityProvider,
    cancel: &CancellationToken,
    lookup: impl Future<Output = Result<Option<WarpDnsSettings>, RegistrationError>>,
) -> Option<Cow<'a, Profile>> {
    let mut effective = Cow::Borrowed(profile);
    if provider.organization().is_none() || !eligible(profile) {
        return Some(effective);
    }
    let result = tokio::select! {
        biased;
        () = cancel.cancelled() => return None,
        result = tokio::time::timeout(POLICY_TIMEOUT, lookup) => result,
    };
    match result {
        Ok(Ok(Some(settings))) => {
            effective.to_mut().warp_dns = settings;
            tracing::info!("Zero Trust Gateway DNS selected for this WARP session");
        }
        Ok(Ok(None)) => tracing::info!("Zero Trust policy has no Gateway DNS"),
        Ok(Err(_)) | Err(_) => {
            // Registration errors may contain device URLs. Log no payloads.
            tracing::warn!("Zero Trust DNS policy unavailable; keeping configured remote DNS");
        }
    }
    Some(effective)
}

#[cfg(test)]
mod tests {
    use super::*;
    use usque_core::WarpDnsMode;

    fn resolver(id: &str) -> WarpDnsSettings {
        WarpDnsSettings {
            mode: WarpDnsMode::Doh,
            server_name: format!("{id}.cloudflare-gateway.com"),
            doh_path: "/dns-query".into(),
            port: 443,
            bootstrap_ips: vec![],
        }
    }

    #[tokio::test]
    async fn sessions_are_isolated_and_never_change_the_shared_profile() {
        let original = Profile::default();
        let cancel = CancellationToken::new();
        for team in ["alpha", "beta"] {
            let provider = IdentityProvider::zero_trust(team).unwrap();
            let effective = select(&original, &provider, &cancel, async {
                Ok(Some(resolver(team)))
            })
            .await
            .unwrap();
            assert!(effective.uses_encrypted_warp_dns());
            assert_eq!(effective.warp_dns, resolver(team));
            assert_eq!(effective.proxy, original.proxy);
        }
        assert_eq!(original, Profile::default());
        let consumer = select(&original, &IdentityProvider::Consumer, &cancel, async {
            panic!("consumer must not contact the device policy API")
        })
        .await
        .unwrap();
        assert!(matches!(consumer, Cow::Borrowed(_)));
        assert!(!consumer.uses_encrypted_warp_dns());
    }

    #[tokio::test]
    async fn skips_manual_dns_and_chained_connections_without_fetching_policy() {
        let provider = IdentityProvider::zero_trust("alpha").unwrap();
        let cancel = CancellationToken::new();
        let overrides: [fn(&mut Profile); 9] = [
            |p| p.proxy.dns_mode = ProxyDnsMode::System,
            |p| p.proxy.dns_mode = ProxyDnsMode::LocalConfigured,
            |p| p.proxy.dns_mode = ProxyDnsMode::EdgeResolved,
            |p| p.dns_mode = DnsMode::System,
            |p| p.dns_mode = DnsMode::LocalConfigured,
            |p| p.proxy.dns_servers = vec!["192.0.2.1".parse().unwrap()],
            |p| p.dns_servers = vec!["192.0.2.1".parse().unwrap()],
            |p| p.warp_dns = resolver("manual"),
            |p| p.vpn_gate.enabled = true,
        ];
        for customize in overrides {
            let mut original = Profile::default();
            customize(&mut original);
            let effective = select(&original, &provider, &cancel, async {
                panic!("explicit resolver or chain should skip discovery")
            })
            .await
            .unwrap();
            assert!(matches!(effective, Cow::Borrowed(_)));
            assert_eq!(*effective, original);
        }
    }

    #[tokio::test(start_paused = true)]
    async fn unavailable_policy_preserves_remote_dns_and_cancellation_aborts_startup() {
        let profile = Profile::default();
        let provider = IdentityProvider::zero_trust("alpha").unwrap();
        let cancel = CancellationToken::new();
        for result in [Ok(None), Err(RegistrationError::InvalidApiResponse)] {
            let effective = select(&profile, &provider, &cancel, async { result })
                .await
                .unwrap();
            assert!(matches!(effective, Cow::Borrowed(_)));
        }
        let start = tokio::time::Instant::now();
        let fallback = select(&profile, &provider, &cancel, std::future::pending())
            .await
            .unwrap();
        assert!(matches!(fallback, Cow::Borrowed(_)));
        assert_eq!(start.elapsed(), POLICY_TIMEOUT);
        cancel.cancel();
        assert!(
            select(&profile, &provider, &cancel, async {
                Ok(Some(resolver("alpha")))
            })
            .await
            .is_none()
        );
    }
}
