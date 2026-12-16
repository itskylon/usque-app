//! A device policy belongs to one WARP session. Never pass the overlay back
//! to the shared profile store, settings IPC, or hot-update rollback.

use std::{borrow::Cow, time::Duration};
use tokio_util::sync::CancellationToken;
use usque_core::{
    DnsMode, IdentityProvider, Profile, ProxyDnsMode, RegistrationError, WarpDnsMode,
    WarpDnsSettings, WarpIdentity,
    config::{DEFAULT_DNS_V4, DEFAULT_DNS_V6},
};
use usque_ipc::v1::{self, SessionDnsSource as Source};

const POLICY_TIMEOUT: Duration = Duration::from_secs(3);

const DEFAULT_SERVERS: [std::net::IpAddr; 2] = [
    std::net::IpAddr::V4(DEFAULT_DNS_V4),
    std::net::IpAddr::V6(DEFAULT_DNS_V6),
];

pub(super) fn eligible(profile: &Profile) -> bool {
    usque_transport::ENCRYPTED_DIRECT_DNS_ENABLED
        && !profile.chain_enabled()
        && profile.warp_dns == WarpDnsSettings::default()
        && profile.dns_mode == DnsMode::Tunnel
        && profile.dns_servers == DEFAULT_SERVERS
        && profile.proxy.dns_mode == ProxyDnsMode::Remote
        && profile.proxy.dns_servers == DEFAULT_SERVERS
}

/// Only the installed runtime owns the policy result. Other modes follow the
/// applied profile so hot listener changes are reflected without another GET.
#[derive(Default)]
pub(crate) enum Policy {
    #[default]
    None,
    Gateway(String),
    Unavailable,
}

impl Policy {
    pub(super) fn session_dns(&self, profile: &Profile) -> v1::SessionDns {
        let mut dns = v1::SessionDns {
            profile_id: profile.id.to_string(),
            ..Default::default()
        };
        if profile.chain_enabled() {
            // The final exit can replace the underlay resolver.
            dns.set_source(Source::Chain);
            return dns;
        }
        if !profile.frontends.tunnel {
            match profile.proxy.dns_mode {
                ProxyDnsMode::System => dns.set_source(Source::System),
                ProxyDnsMode::EdgeResolved => dns.set_source(Source::Edge),
                ProxyDnsMode::LocalConfigured => {
                    dns.set_source(Source::Custom);
                    dns.set_mode(v1::WarpDnsMode::Plain);
                    dns.servers = profile
                        .proxy
                        .dns_servers
                        .iter()
                        .map(ToString::to_string)
                        .collect();
                }
                ProxyDnsMode::Remote => {}
            }
            if dns.source() != Source::Unspecified {
                return dns;
            }
        }
        if let Self::Gateway(url) = self {
            dns.set_source(Source::Gateway);
            dns.set_mode(v1::WarpDnsMode::Doh);
            dns.servers.push(url.clone());
        } else if profile.uses_encrypted_warp_dns() {
            let resolver = &profile.warp_dns;
            dns.set_source(Source::Custom);
            dns.set_mode(if resolver.mode == WarpDnsMode::Dot {
                v1::WarpDnsMode::Dot
            } else {
                v1::WarpDnsMode::Doh
            });
            // User-supplied DoH paths may contain access tokens.
            dns.servers
                .push(format!("{}:{}", resolver.server_name, resolver.port));
        } else {
            dns.set_source(if profile.dns_servers == DEFAULT_SERVERS {
                Source::Warp
            } else {
                Source::Custom
            });
            dns.set_mode(v1::WarpDnsMode::Plain);
            dns.servers = profile
                .dns_servers
                .iter()
                .map(ToString::to_string)
                .collect();
            dns.policy_unavailable = matches!(self, Self::Unavailable);
        }
        dns
    }
}

/// None only on cancellation. A missing device policy leaves the existing
/// remote resolver intact. Once selected, Gateway answers are authoritative.
pub(super) async fn runtime_profile<'a>(
    profile: &'a Profile,
    identity: &WarpIdentity,
    cancel: &CancellationToken,
) -> Option<(Cow<'a, Profile>, Policy)> {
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
) -> Option<(Cow<'a, Profile>, Policy)> {
    if provider.organization().is_none() || !eligible(profile) {
        return Some((Cow::Borrowed(profile), Policy::None));
    }
    let result = tokio::select! {
        biased;
        () = cancel.cancelled() => return None,
        result = tokio::time::timeout(POLICY_TIMEOUT, lookup) => result,
    };
    match result {
        Ok(Ok(Some(settings))) => {
            // zero_trust_dns only returns a validated Gateway HTTPS endpoint.
            let url = format!("https://{}{}", settings.server_name, settings.doh_path);
            let mut effective = profile.clone();
            effective.warp_dns = settings;
            tracing::info!("Zero Trust Gateway DNS selected for this WARP session");
            Some((Cow::Owned(effective), Policy::Gateway(url)))
        }
        Ok(Ok(None)) => {
            tracing::info!("Zero Trust policy has no Gateway DNS");
            Some((Cow::Borrowed(profile), Policy::None))
        }
        Ok(Err(_)) | Err(_) => {
            // Registration errors may contain device URLs. Log no payloads.
            tracing::warn!("Zero Trust DNS policy unavailable; keeping configured remote DNS");
            Some((Cow::Borrowed(profile), Policy::Unavailable))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
            let (effective, policy) = select(&original, &provider, &cancel, async {
                Ok(Some(resolver(team)))
            })
            .await
            .unwrap();
            assert!(effective.uses_encrypted_warp_dns());
            assert_eq!(effective.warp_dns, resolver(team));
            assert_eq!(effective.proxy, original.proxy);
            let dns = policy.session_dns(&original);
            assert_eq!(dns.source(), Source::Gateway);
            assert_eq!(dns.mode(), v1::WarpDnsMode::Doh);
            assert_eq!(
                dns.servers,
                [format!("https://{team}.cloudflare-gateway.com/dns-query")]
            );
            assert!(!format!("{dns:?}").contains(team));
            assert!(!serde_json::to_string(&dns).unwrap().contains(team));
        }
        assert_eq!(original, Profile::default());
        let (consumer, policy) = select(&original, &IdentityProvider::Consumer, &cancel, async {
            panic!("consumer must not contact the device policy API")
        })
        .await
        .unwrap();
        assert!(matches!(consumer, Cow::Borrowed(_)));
        assert!(!consumer.uses_encrypted_warp_dns());
        assert_eq!(policy.session_dns(&consumer).source(), Source::Warp);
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
            let (effective, policy) = select(&original, &provider, &cancel, async {
                panic!("explicit resolver or chain should skip discovery")
            })
            .await
            .unwrap();
            assert!(matches!(effective, Cow::Borrowed(_)));
            assert_eq!(*effective, original);
            assert_ne!(policy.session_dns(&original).source(), Source::Gateway);
        }
    }

    #[test]
    fn reports_applied_resolver_without_private_paths_or_chain_underlay() {
        let mut profile = Profile::default();
        profile.frontends.tunnel = false;
        profile.warp_dns = resolver("manual");
        profile.warp_dns.doh_path = "/private-token".into();
        let manual = Policy::None.session_dns(&profile);
        assert_eq!(manual.source(), Source::Custom);
        assert_eq!(manual.servers, ["manual.cloudflare-gateway.com:443"]);
        profile.proxy.dns_mode = ProxyDnsMode::LocalConfigured;
        profile.proxy.dns_servers = vec!["192.0.2.10".parse().unwrap()];
        assert_eq!(Policy::None.session_dns(&profile).servers, ["192.0.2.10"]);
        profile.proxy.dns_mode = ProxyDnsMode::System;
        assert_eq!(Policy::None.session_dns(&profile).source(), Source::System);
        profile.proxy.dns_mode = ProxyDnsMode::EdgeResolved;
        assert_eq!(Policy::None.session_dns(&profile).source(), Source::Edge);
        profile.frontends.tunnel = true;
        assert_eq!(Policy::None.session_dns(&profile).source(), Source::Custom);
        profile.vpn_gate.enabled = true;
        let chain = Policy::None.session_dns(&profile);
        assert_eq!(chain.source(), Source::Chain);
        assert!(chain.servers.is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn unavailable_policy_preserves_remote_dns_and_cancellation_aborts_startup() {
        let profile = Profile::default();
        let provider = IdentityProvider::zero_trust("alpha").unwrap();
        let cancel = CancellationToken::new();
        for result in [Ok(None), Err(RegistrationError::InvalidApiResponse)] {
            let failed = result.is_err();
            let (effective, policy) = select(&profile, &provider, &cancel, async { result })
                .await
                .unwrap();
            assert!(matches!(effective, Cow::Borrowed(_)));
            let dns = policy.session_dns(&profile);
            assert_eq!(dns.policy_unavailable, failed);
            assert_eq!(dns.source(), Source::Warp);
            assert_eq!(dns.servers, DEFAULT_SERVERS.map(|ip| ip.to_string()));
        }
        let start = tokio::time::Instant::now();
        let (fallback, policy) = select(&profile, &provider, &cancel, std::future::pending())
            .await
            .unwrap();
        assert!(matches!(fallback, Cow::Borrowed(_)));
        assert!(policy.session_dns(&profile).policy_unavailable);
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
