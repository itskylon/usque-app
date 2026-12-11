use std::net::{Ipv4Addr, Ipv6Addr};

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use super::{DEFAULT_PROFILE_ID, EndpointSettings, verified_zero_trust_ipv4_only_ingress};

/// Account-scoped Zero Trust endpoint addresses. Port and SNI remain in
/// the device-wide network settings. Only registration and legacy recovery
/// require the official ingress ranges; manual overrides accept any IP pair.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ManagedEndpointIps {
    pub ipv4: Ipv4Addr,
    pub ipv6: Ipv6Addr,
}

impl ManagedEndpointIps {
    pub fn from_endpoint(endpoint: &EndpointSettings) -> Self {
        Self {
            ipv4: endpoint.ipv4,
            ipv6: endpoint.ipv6,
        }
    }

    /// Apply the registration ingress policy when recovering an older schema
    /// from its migration backup or deciding whether an address is managed.
    pub fn matches_zero_trust_contract(&self) -> bool {
        (self.ipv4.octets()[..3] == [162, 159, 197]
            && self.ipv6.segments()[..3] == [0x2606, 0x4700, 0x0102])
            || (Some(self.ipv4) == verified_zero_trust_ipv4_only_ingress()
                && self.ipv6.is_unspecified())
    }
}

/// Persisted WARP account. Network settings live on [`super::AppConfig::network`].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Account {
    pub id: Uuid,
    pub name: String,
    /// Zero Trust IPv4/IPv6 returned by registration. Schema 10 stored the
    /// same addresses inside a full `managed_endpoint` object.
    #[serde(
        default,
        alias = "managed_endpoint",
        skip_serializing_if = "Option::is_none"
    )]
    pub managed_endpoint_ips: Option<ManagedEndpointIps>,
    /// Explicit local override; the registration-owned pair remains available
    /// for reset and is never replaced by a network-settings edit.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub zero_trust_endpoint_override: Option<ManagedEndpointIps>,
    /// Active Zero Trust endpoint subscription selected for this account.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub zero_trust_subscription_id: Option<Uuid>,
}

impl Account {
    pub fn new(id: Uuid, name: impl Into<String>) -> Self {
        Self {
            id,
            name: name.into(),
            managed_endpoint_ips: None,
            zero_trust_endpoint_override: None,
            zero_trust_subscription_id: None,
        }
    }

    pub fn default_account() -> Self {
        Self::new(DEFAULT_PROFILE_ID, "Default")
    }
}
