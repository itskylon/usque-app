use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};
use std::time::Duration;

use crate::UtcTimestamp;
use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use p256::elliptic_curve::Generate;
use reqwest::header::HeaderValue;
use reqwest::{Client, Method, StatusCode, Url};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use thiserror::Error;
use zeroize::Zeroizing;

use crate::config::{EndpointSettings, WarpDnsMode, WarpDnsSettings};
use crate::identity::{
    ConsumerEntitlement, EndpointPin, IdentityError, IdentityProvider, MasqueKeyPair, WarpIdentity,
};

const API_ROOT: &str = "https://api.cloudflareclient.com/";
const FALLBACK_API_ROOT: &str = "https://api.devices.cloudflare.com/";
const API_VERSION: &str = "v0a4471";

#[derive(Clone, Copy)]
struct RegistrationHeaders {
    user_agent: &'static str,
    client_version: &'static str,
}

const LEGACY_HEADERS: RegistrationHeaders = RegistrationHeaders {
    user_agent: "WARP for Android",
    client_version: "a-6.35-4471",
};

// Only the new device POST and its immediate MASQUE PATCH share this profile.
// Keep the wire API revision independent of the version of Usque itself.
#[cfg(target_os = "macos")]
const ZERO_TRUST_HEADERS: RegistrationHeaders = RegistrationHeaders {
    user_agent: concat!("Usque/", env!("CARGO_PKG_VERSION"), " (macOS)"),
    client_version: concat!("m-", env!("CARGO_PKG_VERSION"), "-1"),
};
#[cfg(not(target_os = "macos"))]
const ZERO_TRUST_HEADERS: RegistrationHeaders = LEGACY_HEADERS;

const MAX_API_RESPONSE_BYTES: usize = 1024 * 1024;
const MAX_ZERO_TRUST_CALLBACK_BYTES: usize = 64 * 1024;
pub const ZERO_TRUST_SNI: &str = "zt-masque.cloudflareclient.com";
pub const ZERO_TRUST_PORT: u16 = 443;
pub const REGISTRATION_API_HOST: &str = "api.cloudflareclient.com";
pub const REGISTRATION_API_PORT: u16 = 443;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ZeroTrustRegistrationStage {
    DeviceRegistration,
    MasqueEnrollment,
}

impl ZeroTrustRegistrationStage {
    pub const fn as_code(self) -> &'static str {
        match self {
            Self::DeviceRegistration => "device_registration",
            Self::MasqueEnrollment => "masque_enrollment",
        }
    }
}

impl std::fmt::Display for ZeroTrustRegistrationStage {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.as_code())
    }
}

/// A validated one-time Cloudflare Access callback. Its assertion is always
/// redacted from `Debug` and zeroized on drop.
pub struct ZeroTrustCallback {
    organization: String,
    assertion: Zeroizing<String>,
}

impl ZeroTrustCallback {
    pub fn organization(&self) -> &str {
        &self.organization
    }

    fn assertion(&self) -> &str {
        &self.assertion
    }
}

impl std::fmt::Debug for ZeroTrustCallback {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("ZeroTrustCallback")
            .field("organization", &self.organization)
            .field("assertion", &"[REDACTED]")
            .finish()
    }
}

#[derive(Debug)]
pub struct ZeroTrustRegistrationResult {
    pub identity: WarpIdentity,
    pub endpoint: EndpointSettings,
}

pub fn normalize_zero_trust_team(team: &str) -> Result<String, RegistrationError> {
    let normalized = team.trim().to_ascii_lowercase();
    IdentityProvider::zero_trust(normalized.clone())
        .map(|_| normalized)
        .map_err(|_| RegistrationError::InvalidZeroTrustTeam)
}

pub fn zero_trust_login_url(team: &str) -> Result<Url, RegistrationError> {
    let team = normalize_zero_trust_team(team)?;
    Url::parse(&format!("https://{team}.cloudflareaccess.com/warp"))
        .map_err(|_| RegistrationError::InvalidZeroTrustTeam)
}

/// Returns true when a persisted profile still carries a Zero Trust ingress
/// marker. This is intentionally broader than enrollment validation: any one
/// marker is enough to prevent missing identity metadata from silently
/// reclassifying an organization profile as Consumer WARP.
pub fn is_zero_trust_endpoint(endpoint: &EndpointSettings) -> bool {
    endpoint.is_zero_trust_managed()
}

pub fn parse_zero_trust_callback(
    team: &str,
    callback_uri: &str,
) -> Result<ZeroTrustCallback, RegistrationError> {
    let organization = normalize_zero_trust_team(team)?;
    if callback_uri.len() > MAX_ZERO_TRUST_CALLBACK_BYTES {
        return Err(RegistrationError::InvalidZeroTrustCallback);
    }
    let callback_uri = callback_uri.trim();
    if callback_uri.is_empty() {
        return Err(RegistrationError::InvalidZeroTrustCallback);
    }
    let callback =
        Url::parse(callback_uri).map_err(|_| RegistrationError::InvalidZeroTrustCallback)?;
    let expected_host = format!("{organization}.cloudflareaccess.com");
    if callback.scheme() != "com.cloudflare.warp"
        || callback.host_str() != Some(expected_host.as_str())
        || callback.path() != "/auth"
        || !callback.username().is_empty()
        || callback.password().is_some()
        || callback.port().is_some()
        || callback.fragment().is_some()
    {
        return Err(RegistrationError::InvalidZeroTrustCallback);
    }

    let mut assertion = None;
    for (key, value) in callback.query_pairs() {
        if key != "token" || assertion.is_some() || value.is_empty() {
            return Err(RegistrationError::InvalidZeroTrustCallback);
        }
        assertion = Some(value.into_owned());
    }
    let assertion = assertion.ok_or(RegistrationError::InvalidZeroTrustCallback)?;
    HeaderValue::from_str(&assertion).map_err(|_| RegistrationError::InvalidZeroTrustCallback)?;
    Ok(ZeroTrustCallback {
        organization,
        assertion: Zeroizing::new(assertion),
    })
}

#[derive(Debug, Clone)]
pub struct RegistrationOptions {
    pub terms_accepted: bool,
    pub model: String,
    pub device_name: Option<String>,
    pub locale: String,
}

impl Default for RegistrationOptions {
    fn default() -> Self {
        Self {
            terms_accepted: false,
            model: "PC".to_owned(),
            device_name: None,
            locale: "en_US".to_owned(),
        }
    }
}

/// Result of an authenticated enrollment refresh after a pin mismatch.
///
/// The engine may install this pin only after this method succeeds, and may
/// retry the failed tunnel exactly once. The orchestrator owns that retry
/// budget; this type does not make unauthenticated pin replacement possible.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EndpointPinRefresh {
    pub endpoint_pin: EndpointPin,
    pub assigned_ipv4: Ipv4Addr,
    pub assigned_ipv6: Ipv6Addr,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WarpAccountStatus {
    pub account_type: String,
    pub entitlement: ConsumerEntitlement,
}

/// Bounds the optional online check of imported credentials. The registration
/// client may retry through its fallback host, which would otherwise make an
/// offline import wait for about a minute.
pub const CREDENTIAL_CHECK_TIMEOUT: Duration = Duration::from_secs(15);

/// What a best-effort Cloudflare lookup found out about imported credentials.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum CredentialCheck {
    /// Cloudflare accepted the credentials and reported this tier.
    Verified(ConsumerEntitlement),
    /// Cloudflare explicitly refused the credentials.
    Rejected,
    /// Offline, throttled, timed out or otherwise inconclusive. An import
    /// proceeds and the tier stays unknown until a later lookup learns it.
    #[default]
    Unverified,
}

/// A bounded, authenticated endpoint-pin refresh request for a platform
/// transport that must create and protect its own socket.
///
/// The bearer token is always redacted from `Debug` output and zeroized when
/// this value is dropped. The request body contains only the public MASQUE key
/// and an optional device name.
pub struct PreparedEndpointPinRefresh {
    path_and_query: String,
    bearer_token: Zeroizing<String>,
    body: Vec<u8>,
}

impl PreparedEndpointPinRefresh {
    pub const fn user_agent(&self) -> &'static str {
        LEGACY_HEADERS.user_agent
    }

    pub const fn client_version(&self) -> &'static str {
        LEGACY_HEADERS.client_version
    }

    pub fn path_and_query(&self) -> &str {
        &self.path_and_query
    }

    pub fn bearer_token(&self) -> &str {
        &self.bearer_token
    }

    pub fn body(&self) -> &[u8] {
        &self.body
    }
}

impl std::fmt::Debug for PreparedEndpointPinRefresh {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("PreparedEndpointPinRefresh")
            .field("path_and_query", &self.path_and_query)
            .field("bearer_token", &"[REDACTED]")
            .field("body_bytes", &self.body.len())
            .finish()
    }
}

/// Prepares the exact authenticated PATCH used to refresh an enrolled
/// Consumer WARP endpoint pin. Platform transports use this form when their
/// socket must be exempted from a VPN interface or constrained by a kill
/// switch before it connects.
pub fn prepare_endpoint_pin_refresh(
    identity: &WarpIdentity,
    device_name: Option<&str>,
) -> Result<PreparedEndpointPinRefresh, RegistrationError> {
    let path_and_query = registration_path(identity.device_id())?;
    if identity.access_token().trim().is_empty() {
        return Err(RegistrationError::InvalidApiResponse);
    }
    let body = EnrollmentRequest {
        key: BASE64_STANDARD.encode(identity.key_pair.public_spki_der()?),
        key_type: "secp256r1",
        tunnel_type: "masque",
        name: device_name.filter(|name| !name.trim().is_empty()),
    };
    let body = serde_json::to_vec(&body).map_err(|_| RegistrationError::RequestSerialization)?;
    Ok(PreparedEndpointPinRefresh {
        path_and_query,
        bearer_token: Zeroizing::new(identity.access_token().to_owned()),
        body,
    })
}

/// Validates a bounded registration response returned by a protected platform
/// transport. A non-200 status can never install a replacement pin.
pub fn parse_endpoint_pin_refresh_response(
    status: u16,
    bytes: &[u8],
) -> Result<EndpointPinRefresh, RegistrationError> {
    if bytes.len() > MAX_API_RESPONSE_BYTES {
        return Err(RegistrationError::ApiResponseTooLarge);
    }
    let status = StatusCode::from_u16(status).map_err(|_| RegistrationError::InvalidApiResponse)?;
    if status != StatusCode::OK {
        return Err(api_error(status, bytes));
    }
    let enrollment = serde_json::from_slice::<AccountData>(bytes)
        .map_err(|_| RegistrationError::InvalidApiResponse)?;
    enrollment_snapshot(&enrollment)
}

#[derive(Clone)]
pub struct ConsumerRegistrationClient {
    http: Client,
    api_root: Url,
    fallback_api_root: Option<Url>,
}

impl ConsumerRegistrationClient {
    pub fn new() -> Result<Self, RegistrationError> {
        let http = Client::builder()
            .connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(20))
            .build()?;
        let api_root = Url::parse(API_ROOT).map_err(|_| RegistrationError::InvalidApiUrl)?;
        let fallback_api_root =
            Some(Url::parse(FALLBACK_API_ROOT).map_err(|_| RegistrationError::InvalidApiUrl)?);
        Ok(Self {
            http,
            api_root,
            fallback_api_root,
        })
    }

    #[cfg(test)]
    fn with_api_root(api_root: Url) -> Result<Self, RegistrationError> {
        let http = Client::builder()
            .connect_timeout(Duration::from_secs(2))
            .timeout(Duration::from_secs(5))
            .build()?;
        Ok(Self {
            http,
            api_root,
            fallback_api_root: None,
        })
    }

    /// Creates a Consumer WARP registration and immediately enrolls a fresh
    /// P-256 MASQUE key.
    pub async fn register(
        &self,
        options: &RegistrationOptions,
    ) -> Result<WarpIdentity, RegistrationError> {
        validate_options(options)?;

        let request = RegistrationRequest::new(options);
        let registration_url = self.registration_url(None)?;
        let registered: AccountData = self
            .send_json(
                Method::POST,
                registration_url,
                RequestAuthentication::None,
                ApiRequestContext::Consumer,
                &request,
            )
            .await?;
        if registered.id.trim().is_empty() || registered.token.trim().is_empty() {
            return Err(RegistrationError::InvalidApiResponse);
        }

        let key_pair = MasqueKeyPair::generate();
        let enrolled = self
            .enroll(
                &registered.id,
                &registered.token,
                &key_pair.public_spki_der()?,
                options.device_name.as_deref(),
                ApiRequestContext::Consumer,
            )
            .await?;
        identity_from_enrollment(
            key_pair,
            registered.token,
            IdentityProvider::Consumer,
            enrolled,
            false,
        )
    }

    /// Exchanges a one-time Cloudflare Access assertion for a persistent
    /// organization device registration, then enrolls a fresh P-256 MASQUE
    /// identity. The Access assertion is never returned or persisted.
    pub async fn register_zero_trust(
        &self,
        options: &RegistrationOptions,
        team: &str,
        callback_uri: &str,
    ) -> Result<ZeroTrustRegistrationResult, RegistrationError> {
        validate_options(options)?;
        let callback = parse_zero_trust_callback(team, callback_uri)?;
        let request = RegistrationRequest::zero_trust(options).await?;
        let registered: AccountData = self
            .send_json(
                Method::POST,
                self.registration_url(None)?,
                RequestAuthentication::AccessAssertion(callback.assertion()),
                ApiRequestContext::ZeroTrustLogin,
                &request,
            )
            .await
            .map_err(zero_trust_contract_error)?;
        if registered.id.trim().is_empty() || registered.token.trim().is_empty() {
            return Err(RegistrationError::ZeroTrustContractChanged);
        }

        let registration_id = registered.id;
        let device_token = registered.token;
        let key_pair = MasqueKeyPair::generate();
        let enrolled = self
            .enroll(
                &registration_id,
                &device_token,
                &key_pair.public_spki_der()?,
                options.device_name.as_deref(),
                ApiRequestContext::ZeroTrustEnrollment,
            )
            .await
            .map_err(zero_trust_contract_error)?;
        let endpoint = zero_trust_endpoint(&enrolled)?;
        let team = callback.organization();
        let mut confirm_device = false;
        if endpoint.ipv6.is_unspecified() {
            // Some enrollment responses omit account metadata. Only trust a
            // nonstandard ingress once the device is bound to the login team.
            let organizations = [
                registered.account.organization.as_deref(),
                enrolled.account.organization.as_deref(),
            ];
            if organizations
                .iter()
                .flatten()
                .any(|org| !org.eq_ignore_ascii_case(team))
            {
                return Err(RegistrationError::ZeroTrustContractChanged);
            }
            confirm_device = organizations.iter().all(Option::is_none);
        }
        let provider = IdentityProvider::zero_trust(team.to_owned())
            .map_err(|_| RegistrationError::InvalidZeroTrustTeam)?;
        let identity = identity_from_enrollment(key_pair, device_token, provider, enrolled, false)
            .map_err(|error| match error {
                RegistrationError::InvalidApiResponse | RegistrationError::Identity(_) => {
                    RegistrationError::ZeroTrustContractChanged
                }
                other => other,
            })?;
        if confirm_device {
            self.device_policy(&identity)
                .await
                .and_then(|device| device.validate_owner(identity.device_id(), team))
                .map_err(zero_trust_contract_error)?;
        }
        Ok(ZeroTrustRegistrationResult { identity, endpoint })
    }

    /// Creates a new Consumer device, binds it to an existing WARP License,
    /// and re-enrolls the MASQUE key against the resulting account.
    pub async fn register_with_license(
        &self,
        options: &RegistrationOptions,
        license_key: &str,
    ) -> Result<WarpIdentity, RegistrationError> {
        validate_license_key(license_key)?;
        let identity = self.register(options).await?;
        self.bind_license(&identity, license_key).await?;
        let access_token = identity.access_token().to_owned();
        let enrolled = self
            .enroll(
                identity.device_id(),
                identity.access_token(),
                &identity.key_pair.public_spki_der()?,
                options.device_name.as_deref(),
                ApiRequestContext::Consumer,
            )
            .await?;
        identity_from_enrollment(
            identity.key_pair,
            access_token,
            IdentityProvider::Consumer,
            enrolled,
            true,
        )
    }

    /// Read the current device policy, including for identities enrolled before
    /// Gateway support. This never re-enrolls a device or changes its pin.
    pub async fn zero_trust_dns(
        &self,
        identity: &WarpIdentity,
    ) -> Result<Option<WarpDnsSettings>, RegistrationError> {
        let Some(team) = identity.provider().organization() else {
            return Ok(None);
        };
        self.device_policy(identity)
            .await?
            .settings(identity.device_id(), team)
    }

    async fn device_policy(
        &self,
        identity: &WarpIdentity,
    ) -> Result<DeviceDnsPolicy, RegistrationError> {
        self.send_without_body(
            Method::GET,
            self.registration_url(Some(identity.device_id()))?,
            identity.access_token(),
        )
        .await
    }

    pub async fn account_status(
        &self,
        identity: &WarpIdentity,
    ) -> Result<WarpAccountStatus, RegistrationError> {
        let account: Account = self
            .send_without_body(
                Method::GET,
                self.account_url(identity.device_id())?,
                identity.access_token(),
            )
            .await?;
        Ok(WarpAccountStatus {
            account_type: account.account_type.clone(),
            entitlement: consumer_entitlement(&account),
        })
    }

    /// Read-only lookup of an identity the user brought along. Only an explicit
    /// refusal counts against the credentials; the registration client may
    /// retry through its fallback host, so `timeout` bounds the whole check
    /// and an offline import never waits for a full retry cycle.
    pub async fn check_credentials(
        &self,
        identity: &WarpIdentity,
        timeout: Duration,
    ) -> CredentialCheck {
        match tokio::time::timeout(timeout, self.account_status(identity)).await {
            Ok(Ok(status)) => CredentialCheck::Verified(status.entitlement),
            Ok(Err(error)) if error.is_credential_rejection() => CredentialCheck::Rejected,
            Ok(Err(_)) | Err(_) => CredentialCheck::Unverified,
        }
    }

    pub async fn bind_license(
        &self,
        identity: &WarpIdentity,
        license_key: &str,
    ) -> Result<(), RegistrationError> {
        validate_license_key(license_key)?;
        self.send_empty(
            Method::PUT,
            self.account_url(identity.device_id())?,
            identity.access_token(),
            Some(&LicenseUpdate {
                license: license_key,
            }),
        )
        .await
    }

    pub async fn unbind_license(&self, identity: &WarpIdentity) -> Result<(), RegistrationError> {
        self.send_empty::<LicenseUpdate<'_>>(
            Method::DELETE,
            self.account_url(identity.device_id())?,
            identity.access_token(),
            None,
        )
        .await
    }

    /// Re-enrolls the existing public key using the stored device bearer token.
    /// This is the only supported source for replacing an endpoint pin.
    pub async fn refresh_endpoint_pin(
        &self,
        identity: &WarpIdentity,
        device_name: Option<&str>,
    ) -> Result<EndpointPinRefresh, RegistrationError> {
        let enrolled = self
            .enroll(
                identity.device_id(),
                identity.access_token(),
                &identity.key_pair.public_spki_der()?,
                device_name,
                if matches!(identity.provider(), IdentityProvider::ZeroTrust { .. }) {
                    ApiRequestContext::ZeroTrustPinRefresh
                } else {
                    ApiRequestContext::Consumer
                },
            )
            .await?;
        enrollment_snapshot(&enrolled)
    }

    async fn enroll(
        &self,
        device_id: &str,
        access_token: &str,
        public_spki_der: &[u8],
        device_name: Option<&str>,
        context: ApiRequestContext,
    ) -> Result<AccountData, RegistrationError> {
        validate_device_id(device_id)?;
        if access_token.trim().is_empty() {
            return Err(RegistrationError::InvalidApiResponse);
        }
        let body = EnrollmentRequest {
            key: BASE64_STANDARD.encode(public_spki_der),
            key_type: "secp256r1",
            tunnel_type: "masque",
            name: device_name.filter(|name| !name.trim().is_empty()),
        };
        self.send_json(
            Method::PATCH,
            self.registration_url(Some(device_id))?,
            RequestAuthentication::Bearer(access_token),
            context,
            &body,
        )
        .await
    }

    async fn send_json<Request, Response>(
        &self,
        method: Method,
        url: Url,
        authentication: RequestAuthentication<'_>,
        context: ApiRequestContext,
        body: &Request,
    ) -> Result<Response, RegistrationError>
    where
        Request: Serialize + ?Sized,
        Response: DeserializeOwned,
    {
        let headers = context.headers();
        let mut request = self
            .http
            .request(method, url)
            .header("User-Agent", headers.user_agent)
            .header("CF-Client-Version", headers.client_version)
            .header("Content-Type", "application/json; charset=UTF-8")
            .header("Connection", "Keep-Alive")
            .json(body);
        match authentication {
            RequestAuthentication::None => {}
            RequestAuthentication::Bearer(token) => request = request.bearer_auth(token),
            RequestAuthentication::AccessAssertion(assertion) => {
                let assertion = HeaderValue::from_str(assertion)
                    .map_err(|_| RegistrationError::InvalidZeroTrustCallback)?;
                request = request.header("CF-Access-Jwt-Assertion", assertion);
            }
        }

        let response = self
            .send(request)
            .await
            .map_err(|error| request_error_for_context(context, error))?;
        let (status, bytes) = bounded_response(response)
            .await
            .map_err(|error| response_error_for_context(context, error))?;
        if status != StatusCode::OK {
            return Err(api_error_for_context(context, status, &bytes));
        }
        serde_json::from_slice(&bytes).map_err(|_| match context.zero_trust_stage() {
            None => RegistrationError::InvalidApiResponse,
            Some(_) => RegistrationError::ZeroTrustContractChanged,
        })
    }

    async fn send_without_body<Response>(
        &self,
        method: Method,
        url: Url,
        bearer_token: &str,
    ) -> Result<Response, RegistrationError>
    where
        Response: DeserializeOwned,
    {
        let request = self
            .http
            .request(method, url)
            .header("User-Agent", LEGACY_HEADERS.user_agent)
            .header("CF-Client-Version", LEGACY_HEADERS.client_version)
            .header("Connection", "Keep-Alive")
            .bearer_auth(bearer_token);
        let response = self.send(request).await?;
        let (status, bytes) = bounded_response(response).await?;
        if status != StatusCode::OK {
            return Err(api_error(status, &bytes));
        }
        serde_json::from_slice(&bytes).map_err(|_| RegistrationError::InvalidApiResponse)
    }

    async fn send_empty<Request>(
        &self,
        method: Method,
        url: Url,
        bearer_token: &str,
        body: Option<&Request>,
    ) -> Result<(), RegistrationError>
    where
        Request: Serialize + ?Sized,
    {
        let mut request = self
            .http
            .request(method, url)
            .header("User-Agent", LEGACY_HEADERS.user_agent)
            .header("CF-Client-Version", LEGACY_HEADERS.client_version)
            .header("Connection", "Keep-Alive")
            .bearer_auth(bearer_token);
        if let Some(body) = body {
            request = request
                .header("Content-Type", "application/json; charset=UTF-8")
                .json(body);
        }
        let response = self.send(request).await?;
        let (status, bytes) = bounded_response(response).await?;
        if status != StatusCode::OK {
            return Err(api_error(status, &bytes));
        }
        Ok(())
    }

    async fn send(
        &self,
        request: reqwest::RequestBuilder,
    ) -> Result<reqwest::Response, reqwest::Error> {
        let mut request = request.build()?;
        let response = self
            .http
            .execute(
                request
                    .try_clone()
                    .expect("registration requests have buffered JSON bodies"),
            )
            .await;
        let retry = match &response {
            Ok(response) => {
                response.status().is_server_error()
                    || response.status() == StatusCode::TOO_MANY_REQUESTS
            }
            Err(_) => true,
        };
        if retry && let Some(root) = &self.fallback_api_root {
            // Retry the same operation once, including enrollment and license
            // binding, so registration can finish when the primary is blocked.
            let mut url = root.clone();
            url.set_path(request.url().path());
            url.set_query(request.url().query());
            *request.url_mut() = url;
            return self.http.execute(request).await;
        }
        response
    }

    fn registration_url(&self, device_id: Option<&str>) -> Result<Url, RegistrationError> {
        let mut url = self.api_root.clone();
        append_registration_path(&mut url, device_id)?;
        Ok(url)
    }

    fn account_url(&self, device_id: &str) -> Result<Url, RegistrationError> {
        validate_device_id(device_id)?;
        let mut url = self.registration_url(Some(device_id))?;
        url.path_segments_mut()
            .map_err(|_| RegistrationError::InvalidApiUrl)?
            .push("account");
        Ok(url)
    }
}

async fn bounded_response(
    mut response: reqwest::Response,
) -> Result<(StatusCode, Vec<u8>), RegistrationError> {
    let status = response.status();
    if response
        .content_length()
        .is_some_and(|length| length > MAX_API_RESPONSE_BYTES as u64)
    {
        return Err(RegistrationError::ApiResponseTooLarge);
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await? {
        let next_length = bytes
            .len()
            .checked_add(chunk.len())
            .ok_or(RegistrationError::ApiResponseTooLarge)?;
        if next_length > MAX_API_RESPONSE_BYTES {
            return Err(RegistrationError::ApiResponseTooLarge);
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok((status, bytes))
}

#[derive(Serialize)]
struct RegistrationRequest<'a> {
    key: String,
    install_id: &'static str,
    fcm_token: &'static str,
    tos: String,
    model: &'a str,
    #[serde(rename = "type", skip_serializing_if = "Option::is_none")]
    device_type: Option<&'static str>,
    serial_number: String,
    os_version: String,
    key_type: &'static str,
    tunnel_type: &'static str,
    locale: &'a str,
}

impl<'a> RegistrationRequest<'a> {
    fn new(options: &'a RegistrationOptions) -> Self {
        let wireguard_placeholder = <[u8; 32]>::generate();
        let serial = <[u8; 8]>::generate();
        Self {
            key: BASE64_STANDARD.encode(wireguard_placeholder),
            install_id: "",
            fcm_token: "",
            tos: UtcTimestamp::now().to_rfc3339_millis(),
            model: options.model.trim(),
            device_type: None,
            serial_number: hex_lower(&serial),
            os_version: String::new(),
            key_type: "curve25519",
            tunnel_type: "wireguard",
            locale: options.locale.trim(),
        }
    }

    async fn zero_trust(options: &'a RegistrationOptions) -> Result<Self, RegistrationError> {
        #[cfg(target_os = "macos")]
        {
            let os_version = tokio::task::spawn_blocking(|| {
                let output = std::process::Command::new("/usr/bin/sw_vers")
                    .arg("-productVersion")
                    .output()
                    .ok()?;
                let version = std::str::from_utf8(&output.stdout).ok()?.trim();
                (output.status.success()
                    && version.len() <= 32
                    && version.contains('.')
                    && version.split('.').all(|part| part.parse::<u32>().is_ok()))
                .then(|| version.to_owned())
            })
            .await
            .ok()
            .flatten()
            .ok_or(RegistrationError::InvalidRegistrationOptions)?;
            Ok(Self {
                device_type: Some("mac"),
                model: "Mac",
                os_version,
                // Do not collect the Mac's hardware serial or claim a generated one.
                serial_number: String::new(),
                ..Self::new(options)
            })
        }
        #[cfg(not(target_os = "macos"))]
        Ok(Self::new(options))
    }
}

#[derive(Serialize)]
struct EnrollmentRequest<'a> {
    key: String,
    key_type: &'static str,
    #[serde(rename = "tunnel_type")]
    tunnel_type: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    name: Option<&'a str>,
}

#[derive(Serialize)]
struct LicenseUpdate<'a> {
    license: &'a str,
}

// Decode only the fields used for DNS. The full registration response can
// include keys and other organization policy that must not reach logs or IPC.
#[derive(Deserialize)]
struct DeviceDnsPolicy {
    id: String,
    account: DeviceAccount,
    policy: Option<GatewayPolicy>,
}

#[derive(Deserialize)]
struct DeviceAccount {
    organization: String,
}

#[derive(Deserialize)]
struct GatewayPolicy {
    organization: Option<String>,
    gateway_unique_id: Option<String>,
}

impl DeviceDnsPolicy {
    fn validate_owner(&self, device_id: &str, team: &str) -> Result<(), RegistrationError> {
        if self.id != device_id
            || !self.account.organization.eq_ignore_ascii_case(team)
            || self
                .policy
                .as_ref()
                .and_then(|p| p.organization.as_deref())
                .is_some_and(|org| !org.eq_ignore_ascii_case(team))
        {
            return Err(RegistrationError::InvalidApiResponse);
        }
        Ok(())
    }

    fn settings(
        self,
        device_id: &str,
        team: &str,
    ) -> Result<Option<WarpDnsSettings>, RegistrationError> {
        self.validate_owner(device_id, team)?;
        let Some(policy) = self.policy else {
            return Ok(None);
        };
        let Some(id) = policy.gateway_unique_id.filter(|id| !id.is_empty()) else {
            return Ok(None);
        };
        // Gateway IDs are single DNS labels. Never accept a URL, a second
        // hostname, or an endpoint inferred from the Access team name.
        if !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
            return Err(RegistrationError::InvalidApiResponse);
        }
        let settings = WarpDnsSettings {
            mode: WarpDnsMode::Doh,
            server_name: format!("{}.cloudflare-gateway.com", id.to_ascii_lowercase()),
            doh_path: "/dns-query".into(),
            port: 443,
            // Resolve the Gateway hostname through WARP's existing bootstrap.
            bootstrap_ips: Vec::new(),
        };
        settings
            .validate()
            .map_err(|_| RegistrationError::InvalidApiResponse)?;
        Ok(Some(settings))
    }
}

#[derive(Serialize, Deserialize)]
struct AccountData {
    id: String,
    #[serde(default)]
    token: String,
    #[serde(default)]
    account: Account,
    config: AccountConfig,
}

#[derive(Default, Serialize, Deserialize)]
struct Account {
    #[serde(default)]
    organization: Option<String>,
    #[serde(default)]
    account_type: String,
    #[serde(default)]
    warp_plus: bool,
    #[serde(default)]
    premium_data: u64,
    #[serde(default)]
    quota: u64,
    #[serde(default)]
    license: Option<String>,
}

/// Cloudflare's `warp_plus` boolean is true for brand-new Free accounts.
/// Entitlement comes from remaining Plus data or an unlimited account type.
fn consumer_entitlement(account: &Account) -> ConsumerEntitlement {
    let kind = account.account_type.trim().to_ascii_lowercase();
    if matches!(kind.as_str(), "unlimited" | "plus" | "premium") {
        return ConsumerEntitlement::WarpPlus;
    }
    if account.premium_data > 0 || account.quota > 0 {
        return ConsumerEntitlement::WarpPlus;
    }
    ConsumerEntitlement::Free
}

#[derive(Serialize, Deserialize)]
struct AccountConfig {
    peers: Vec<Peer>,
    interface: Interface,
}

#[derive(Serialize, Deserialize)]
struct Peer {
    public_key: String,
    #[serde(default)]
    endpoint: Option<PeerEndpoint>,
}

#[derive(Default, Serialize, Deserialize)]
struct PeerEndpoint {
    #[serde(default)]
    v4: String,
    #[serde(default)]
    v6: String,
    #[serde(default)]
    host: String,
    #[serde(default)]
    ports: Vec<u16>,
}

#[derive(Serialize, Deserialize)]
struct Interface {
    addresses: AssignedAddresses,
}

#[derive(Serialize, Deserialize)]
struct AssignedAddresses {
    v4: String,
    v6: String,
}

#[derive(Deserialize)]
struct ApiErrorEnvelope {
    #[serde(default)]
    errors: Vec<ApiErrorItem>,
}

#[derive(Deserialize)]
struct ApiErrorItem {
    #[serde(default)]
    message: String,
}

fn validate_options(options: &RegistrationOptions) -> Result<(), RegistrationError> {
    if !options.terms_accepted {
        return Err(RegistrationError::TermsNotAccepted);
    }
    if options.model.trim().is_empty()
        || options.model.chars().count() > 128
        || options.locale.trim().is_empty()
        || options.locale.chars().count() > 32
        || options
            .device_name
            .as_ref()
            .is_some_and(|name| name.chars().count() > 128)
    {
        return Err(RegistrationError::InvalidRegistrationOptions);
    }
    Ok(())
}

/// Validates the opaque registration identifier returned by Cloudflare.
///
/// Consumer registrations currently look UUID-like, but Zero Trust
/// registrations are not covered by that wire-format guarantee. Keep the
/// value bounded and free of whitespace/control bytes, then always pass it to
/// `Url::path_segments_mut().push()` so it cannot create additional API path
/// segments.
pub(crate) fn validate_device_id(device_id: &str) -> Result<(), RegistrationError> {
    if device_id.is_empty()
        || device_id.len() > 256
        || matches!(device_id, "." | "..")
        || !device_id.bytes().all(|byte| byte.is_ascii_graphic())
    {
        return Err(RegistrationError::InvalidDeviceId);
    }
    Ok(())
}

fn append_registration_path(
    url: &mut Url,
    device_id: Option<&str>,
) -> Result<(), RegistrationError> {
    if let Some(device_id) = device_id {
        validate_device_id(device_id)?;
    }
    let mut segments = url
        .path_segments_mut()
        .map_err(|_| RegistrationError::InvalidApiUrl)?;
    segments.pop_if_empty().push(API_VERSION).push("reg");
    if let Some(device_id) = device_id {
        segments.push(device_id);
    }
    Ok(())
}

fn registration_path(device_id: &str) -> Result<String, RegistrationError> {
    let mut url = Url::parse("https://registration.invalid/")
        .map_err(|_| RegistrationError::InvalidApiUrl)?;
    append_registration_path(&mut url, Some(device_id))?;
    Ok(url.path().to_owned())
}

fn validate_license_key(license_key: &str) -> Result<(), RegistrationError> {
    let value = license_key.trim();
    let valid = value.len() == 26
        && value.as_bytes().get(8) == Some(&b'-')
        && value.as_bytes().get(17) == Some(&b'-')
        && value
            .bytes()
            .enumerate()
            .all(|(index, byte)| matches!(index, 8 | 17) || byte.is_ascii_alphanumeric());
    if valid {
        Ok(())
    } else {
        Err(RegistrationError::InvalidLicenseKey)
    }
}

fn enrollment_snapshot(enrollment: &AccountData) -> Result<EndpointPinRefresh, RegistrationError> {
    let peer = enrollment
        .config
        .peers
        .first()
        .ok_or(RegistrationError::InvalidApiResponse)?;
    Ok(EndpointPinRefresh {
        endpoint_pin: EndpointPin::from_pem(&peer.public_key)?,
        assigned_ipv4: enrollment
            .config
            .interface
            .addresses
            .v4
            .parse()
            .map_err(|_| RegistrationError::InvalidApiResponse)?,
        assigned_ipv6: enrollment
            .config
            .interface
            .addresses
            .v6
            .parse()
            .map_err(|_| RegistrationError::InvalidApiResponse)?,
    })
}

fn zero_trust_endpoint(enrollment: &AccountData) -> Result<EndpointSettings, RegistrationError> {
    let endpoint = enrollment
        .config
        .peers
        .first()
        .and_then(|peer| peer.endpoint.as_ref())
        .ok_or(RegistrationError::ZeroTrustContractChanged)?;
    let ipv4 =
        parse_endpoint_ipv4(&endpoint.v4).ok_or(RegistrationError::ZeroTrustContractChanged)?;
    let ipv6 =
        parse_endpoint_ipv6(&endpoint.v6).ok_or(RegistrationError::ZeroTrustContractChanged)?;
    // Only the authenticated enrollment peer can supply a new single-stack
    // ingress. Require its exact socket format before dropping the wire ports.
    let ips = crate::ManagedEndpointIps { ipv4, ipv6 };
    if !ips.matches_zero_trust_contract()
        || (ipv6.is_unspecified()
            && (endpoint.v4 != format!("{ipv4}:{ZERO_TRUST_PORT}") || endpoint.v6 != "[::]:0"))
    {
        return Err(RegistrationError::ZeroTrustContractChanged);
    }
    let settings = EndpointSettings {
        ipv4,
        ipv6,
        port: ZERO_TRUST_PORT,
        sni: ZERO_TRUST_SNI.to_owned(),
        selection: crate::EndpointSelection::Custom,
        preset_region: None,
        subscription_id: None,
    };
    settings
        .validate()
        .map_err(|_| RegistrationError::ZeroTrustContractChanged)?;
    Ok(settings)
}

fn parse_endpoint_ipv4(value: &str) -> Option<Ipv4Addr> {
    value.parse::<Ipv4Addr>().ok().or_else(|| {
        value
            .parse::<SocketAddr>()
            .ok()?
            .ip()
            .to_string()
            .parse()
            .ok()
    })
}

fn parse_endpoint_ipv6(value: &str) -> Option<Ipv6Addr> {
    value.parse::<Ipv6Addr>().ok().or_else(|| {
        value
            .parse::<SocketAddr>()
            .ok()?
            .ip()
            .to_string()
            .parse()
            .ok()
    })
}

fn identity_from_enrollment(
    key_pair: MasqueKeyPair,
    access_token: String,
    provider: IdentityProvider,
    mut enrollment: AccountData,
    retain_consumer_license: bool,
) -> Result<WarpIdentity, RegistrationError> {
    validate_device_id(&enrollment.id)?;
    let snapshot = enrollment_snapshot(&enrollment)?;
    let (license, entitlement) = if matches!(provider, IdentityProvider::ZeroTrust { .. }) {
        // Zero Trust does not use Consumer license binding. Some private API
        // variants may still include the account field, so ignore it without
        // weakening WarpIdentity's provider invariant.
        (None, None)
    } else {
        let entitlement = consumer_entitlement(&enrollment.account);
        let license = if retain_consumer_license {
            enrollment.account.license.take()
        } else {
            None
        };
        (license, Some(entitlement))
    };
    WarpIdentity::new(
        key_pair,
        snapshot.endpoint_pin,
        enrollment.id,
        access_token,
        license,
        provider,
        entitlement,
        snapshot.assigned_ipv4,
        snapshot.assigned_ipv6,
    )
    .map_err(Into::into)
}

#[derive(Debug, Clone, Copy)]
enum ApiRequestContext {
    Consumer,
    ZeroTrustLogin,
    ZeroTrustEnrollment,
    ZeroTrustPinRefresh,
}

impl ApiRequestContext {
    const fn headers(self) -> RegistrationHeaders {
        match self {
            Self::ZeroTrustLogin | Self::ZeroTrustEnrollment => ZERO_TRUST_HEADERS,
            Self::Consumer | Self::ZeroTrustPinRefresh => LEGACY_HEADERS,
        }
    }

    const fn zero_trust_stage(self) -> Option<ZeroTrustRegistrationStage> {
        match self {
            Self::Consumer => None,
            Self::ZeroTrustLogin => Some(ZeroTrustRegistrationStage::DeviceRegistration),
            Self::ZeroTrustEnrollment | Self::ZeroTrustPinRefresh => {
                Some(ZeroTrustRegistrationStage::MasqueEnrollment)
            }
        }
    }
}

#[derive(Clone, Copy)]
enum RequestAuthentication<'a> {
    None,
    Bearer(&'a str),
    AccessAssertion(&'a str),
}

fn zero_trust_contract_error(error: RegistrationError) -> RegistrationError {
    match error {
        RegistrationError::ApiResponseTooLarge
        | RegistrationError::InvalidApiResponse
        | RegistrationError::Identity(_) => RegistrationError::ZeroTrustContractChanged,
        other => other,
    }
}

fn request_error_for_context(
    context: ApiRequestContext,
    error: reqwest::Error,
) -> RegistrationError {
    match context.zero_trust_stage() {
        Some(stage) => RegistrationError::ZeroTrustNetwork { stage },
        None => RegistrationError::Http(error),
    }
}

fn response_error_for_context(
    context: ApiRequestContext,
    error: RegistrationError,
) -> RegistrationError {
    match (context.zero_trust_stage(), error) {
        (Some(stage), RegistrationError::Http(_)) => RegistrationError::ZeroTrustNetwork { stage },
        (_, error) => error,
    }
}

fn api_error_for_context(
    context: ApiRequestContext,
    status: StatusCode,
    bytes: &[u8],
) -> RegistrationError {
    match context.zero_trust_stage() {
        None => api_error(status, bytes),
        Some(_) if status == StatusCode::UNAUTHORIZED => RegistrationError::ZeroTrustLoginExpired,
        Some(_) if status == StatusCode::FORBIDDEN => RegistrationError::ZeroTrustLoginDenied,
        Some(stage) => RegistrationError::ZeroTrustRegistrationFailed { stage, status },
    }
}

fn api_error(status: StatusCode, bytes: &[u8]) -> RegistrationError {
    let message = serde_json::from_slice::<ApiErrorEnvelope>(bytes)
        .ok()
        .and_then(|envelope| {
            envelope
                .errors
                .into_iter()
                .find_map(|error| (!error.message.trim().is_empty()).then_some(error.message))
        })
        .map(|message| message.chars().take(256).collect())
        .unwrap_or_else(|| "Cloudflare registration request failed".to_owned());
    RegistrationError::Api { status, message }
}

fn hex_lower(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[derive(Debug, Error)]
pub enum RegistrationError {
    #[error("Cloudflare terms must be accepted before device registration")]
    TermsNotAccepted,
    #[error("registration model, locale, or device name is invalid")]
    InvalidRegistrationOptions,
    #[error("the registration API URL is invalid")]
    InvalidApiUrl,
    #[error("the registration API returned an invalid device identifier")]
    InvalidDeviceId,
    #[error("the WARP License Key format is invalid")]
    InvalidLicenseKey,
    #[error("the Cloudflare Zero Trust team name is invalid")]
    InvalidZeroTrustTeam,
    #[error("the Cloudflare Zero Trust login callback is invalid")]
    InvalidZeroTrustCallback,
    #[error("the Cloudflare Zero Trust login expired; start the organization login again")]
    ZeroTrustLoginExpired,
    #[error("the Cloudflare Zero Trust organization denied this device login")]
    ZeroTrustLoginDenied,
    #[error("Cloudflare Zero Trust {stage} failed with HTTP {status}")]
    ZeroTrustRegistrationFailed {
        stage: ZeroTrustRegistrationStage,
        status: StatusCode,
    },
    #[error("Cloudflare Zero Trust {stage} could not reach the registration service")]
    ZeroTrustNetwork { stage: ZeroTrustRegistrationStage },
    #[error("the experimental Cloudflare Zero Trust registration contract changed")]
    ZeroTrustContractChanged,
    #[error("the registration API returned more than 1 MiB")]
    ApiResponseTooLarge,
    #[error("the registration API returned an invalid response")]
    InvalidApiResponse,
    #[error("the registration request could not be serialized")]
    RequestSerialization,
    #[error("Cloudflare registration failed with {status}: {message}")]
    Api { status: StatusCode, message: String },
    #[error("registration network error: {0}")]
    Http(#[from] reqwest::Error),
    #[error(transparent)]
    Identity(#[from] IdentityError),
}

impl RegistrationError {
    /// True when Cloudflare answered that it does not accept the credentials
    /// (rejected token, or a device it does not know). Anything else, such as
    /// throttling, a server error or a network failure, says nothing about the
    /// credentials.
    pub fn is_credential_rejection(&self) -> bool {
        matches!(
            self,
            Self::Api { status, .. }
                if matches!(
                    *status,
                    StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN | StatusCode::NOT_FOUND
                )
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use p256::PublicKey;
    use p256::pkcs8::{DecodePublicKey, EncodePublicKey, LineEnding};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    fn enrollment(key: &MasqueKeyPair) -> AccountData {
        let public = PublicKey::from_public_key_der(&key.public_spki_der().unwrap()).unwrap();
        AccountData {
            id: "device-123".to_owned(),
            token: String::new(),
            account: Account {
                organization: None,
                account_type: String::new(),
                warp_plus: true,
                premium_data: 0,
                quota: 0,
                license: Some("license".to_owned()),
            },
            config: AccountConfig {
                peers: vec![Peer {
                    public_key: public.to_public_key_pem(LineEnding::LF).unwrap(),
                    endpoint: Some(PeerEndpoint {
                        v4: "162.159.197.2:0".to_owned(),
                        v6: "[2606:4700:102::2]:0".to_owned(),
                        host: ZERO_TRUST_SNI.to_owned(),
                        ports: vec![443],
                    }),
                }],
                interface: Interface {
                    addresses: AssignedAddresses {
                        v4: "172.16.0.2".to_owned(),
                        v6: "2606:4700:110:8f13::2".to_owned(),
                    },
                },
            },
        }
    }

    async fn serve_registration_response(
        listener: &tokio::net::TcpListener,
        response: &[u8],
    ) -> String {
        serve_api_response(listener, Some(StatusCode::OK), response).await
    }

    async fn serve_api_response(
        listener: &tokio::net::TcpListener,
        status: Option<StatusCode>,
        response: &[u8],
    ) -> String {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        let header_end = loop {
            let mut chunk = [0_u8; 4096];
            let read = stream.read(&mut chunk).await.unwrap();
            assert!(read > 0);
            request.extend_from_slice(&chunk[..read]);
            if let Some(index) = request.windows(4).position(|value| value == b"\r\n\r\n") {
                break index + 4;
            }
        };
        let headers = String::from_utf8_lossy(&request[..header_end]).to_ascii_lowercase();
        let content_length = headers
            .lines()
            .find_map(|line| line.strip_prefix("content-length:"))
            .and_then(|value| value.trim().parse::<usize>().ok())
            .unwrap_or_default();
        while request.len() < header_end + content_length {
            let mut chunk = [0_u8; 4096];
            let read = stream.read(&mut chunk).await.unwrap();
            assert!(read > 0);
            request.extend_from_slice(&chunk[..read]);
        }
        if let Some(status) = status {
            let head = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                response.len()
            );
            stream.write_all(head.as_bytes()).await.unwrap();
            stream.write_all(response).await.unwrap();
        }
        stream.shutdown().await.unwrap();
        String::from_utf8_lossy(&request).into_owned()
    }

    #[tokio::test]
    async fn fallback_completes_registration_enrollment_and_license_binding() {
        for primary_status in [
            None,
            Some(StatusCode::BAD_GATEWAY),
            Some(StatusCode::TOO_MANY_REQUESTS),
        ] {
            let primary = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let fallback = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let primary_addr = primary.local_addr().unwrap();
            let fallback_addr = fallback.local_addr().unwrap();
            let primary_server = tokio::spawn(async move {
                let mut requests = Vec::new();
                for _ in 0..5 {
                    requests.push(serve_api_response(&primary, primary_status, b"").await);
                }
                requests
            });
            let mut enrolled = enrollment(&MasqueKeyPair::generate());
            enrolled.token = "device-bearer".to_owned();
            enrolled.account.account_type = "unlimited".to_owned();
            enrolled.account.license = Some("12345678-abcdefgh-ABCDEFGH".to_owned());
            let account = serde_json::to_vec(&enrolled.account).unwrap();
            let enrolled = serde_json::to_vec(&enrolled).unwrap();
            let fallback_server = tokio::spawn(async move {
                let mut requests = Vec::new();
                for body in [&enrolled[..], &enrolled, b"", &enrolled, &account] {
                    requests.push(serve_registration_response(&fallback, body).await);
                }
                requests
            });
            let mut client = ConsumerRegistrationClient::with_api_root(
                Url::parse(&format!("http://{primary_addr}/")).unwrap(),
            )
            .unwrap();
            client.fallback_api_root =
                Some(Url::parse(&format!("http://{fallback_addr}/")).unwrap());
            let identity = client
                .register_with_license(
                    &RegistrationOptions {
                        terms_accepted: true,
                        ..RegistrationOptions::default()
                    },
                    "12345678-abcdefgh-ABCDEFGH",
                )
                .await
                .unwrap();
            assert_eq!(identity.device_id(), "device-123");
            assert_eq!(identity.access_token(), "device-bearer");
            assert_eq!(identity.license(), Some("12345678-abcdefgh-ABCDEFGH"));
            assert_eq!(
                client.account_status(&identity).await.unwrap().entitlement,
                ConsumerEntitlement::WarpPlus
            );
            let primary_requests = primary_server.await.unwrap();
            let fallback_requests = fallback_server.await.unwrap();
            for ((primary, fallback), path) in
                primary_requests.iter().zip(&fallback_requests).zip([
                    "POST /v0a4471/reg ",
                    "PATCH /v0a4471/reg/device-123 ",
                    "PUT /v0a4471/reg/device-123/account ",
                    "PATCH /v0a4471/reg/device-123 ",
                    "GET /v0a4471/reg/device-123/account ",
                ])
            {
                assert!(fallback.starts_with(path));
                let headers = fallback.to_ascii_lowercase();
                assert!(headers.contains("user-agent: warp for android\r\n"));
                assert!(headers.contains("cf-client-version: a-6.35-4471\r\n"));
                assert_eq!(
                    primary.replace(&primary_addr.to_string(), &fallback_addr.to_string()),
                    *fallback
                );
            }
        }
    }

    /// A client whose primary and fallback hosts are local listeners, so a
    /// test can never reach the real API.
    async fn local_client() -> (
        ConsumerRegistrationClient,
        tokio::net::TcpListener,
        tokio::net::TcpListener,
    ) {
        let primary = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let fallback = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mut client = ConsumerRegistrationClient::with_api_root(
            Url::parse(&format!("http://{}/", primary.local_addr().unwrap())).unwrap(),
        )
        .unwrap();
        client.fallback_api_root =
            Some(Url::parse(&format!("http://{}/", fallback.local_addr().unwrap())).unwrap());
        (client, primary, fallback)
    }

    fn imported_identity() -> WarpIdentity {
        let key = MasqueKeyPair::generate();
        let mut enrolled = enrollment(&key);
        enrolled.token = "device-bearer".to_owned();
        identity_from_enrollment(
            key,
            "device-bearer".to_owned(),
            IdentityProvider::Consumer,
            enrolled,
            false,
        )
        .unwrap()
    }

    #[tokio::test]
    async fn the_credential_check_reports_the_tier_of_accepted_credentials() {
        for (account, expected) in [
            (r#"{"account_type":"free"}"#, ConsumerEntitlement::Free),
            (
                r#"{"account_type":"unlimited"}"#,
                ConsumerEntitlement::WarpPlus,
            ),
        ] {
            let (client, primary, _fallback) = local_client().await;
            let server = tokio::spawn(async move {
                serve_api_response(&primary, Some(StatusCode::OK), account.as_bytes()).await
            });
            assert_eq!(
                client
                    .check_credentials(&imported_identity(), Duration::from_secs(5))
                    .await,
                CredentialCheck::Verified(expected)
            );
            let request = server.await.unwrap();
            assert!(request.starts_with("GET /v0a4471/reg/device-123/account "));
        }
    }

    #[tokio::test]
    async fn only_an_explicit_refusal_rejects_the_credentials() {
        for status in [
            StatusCode::UNAUTHORIZED,
            StatusCode::FORBIDDEN,
            StatusCode::NOT_FOUND,
        ] {
            let (client, primary, fallback) = local_client().await;
            let server =
                tokio::spawn(
                    async move { serve_api_response(&primary, Some(status), b"{}").await },
                );
            assert_eq!(
                client
                    .check_credentials(&imported_identity(), Duration::from_secs(5))
                    .await,
                CredentialCheck::Rejected,
                "{status}"
            );
            server.await.unwrap();
            // A refusal is final: the fallback host is not asked to overrule it.
            assert!(
                tokio::time::timeout(Duration::from_millis(20), fallback.accept())
                    .await
                    .is_err()
            );
        }
    }

    #[tokio::test]
    async fn throttling_server_errors_and_silence_leave_the_credentials_unverified() {
        for status in [
            StatusCode::TOO_MANY_REQUESTS,
            StatusCode::INTERNAL_SERVER_ERROR,
            StatusCode::BAD_GATEWAY,
        ] {
            let (client, primary, fallback) = local_client().await;
            let primary_server =
                tokio::spawn(async move { serve_api_response(&primary, Some(status), b"").await });
            let fallback_server =
                tokio::spawn(async move { serve_api_response(&fallback, Some(status), b"").await });
            assert_eq!(
                client
                    .check_credentials(&imported_identity(), Duration::from_secs(5))
                    .await,
                CredentialCheck::Unverified,
                "{status}"
            );
            primary_server.await.unwrap();
            fallback_server.await.unwrap();
        }

        // A host that accepts the connection and never answers is bounded by
        // the caller's timeout instead of stalling the import.
        let (client, primary, _fallback) = local_client().await;
        let silent = tokio::spawn(async move {
            let (stream, _) = primary.accept().await.unwrap();
            tokio::time::sleep(Duration::from_secs(30)).await;
            drop(stream);
        });
        let started = std::time::Instant::now();
        assert_eq!(
            client
                .check_credentials(&imported_identity(), Duration::from_millis(100))
                .await,
            CredentialCheck::Unverified
        );
        assert!(started.elapsed() < Duration::from_secs(5));
        silent.abort();

        // No listener at all (offline) is inconclusive as well.
        let (client, primary, fallback) = local_client().await;
        drop((primary, fallback));
        assert_eq!(
            client
                .check_credentials(&imported_identity(), Duration::from_secs(5))
                .await,
            CredentialCheck::Unverified
        );
    }

    #[tokio::test]
    async fn success_and_other_client_errors_do_not_contact_fallback() {
        for status in [200, 400, 401, 403] {
            let status = StatusCode::from_u16(status).unwrap();
            let primary = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let fallback = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let mut client = ConsumerRegistrationClient::with_api_root(
                Url::parse(&format!("http://{}/", primary.local_addr().unwrap())).unwrap(),
            )
            .unwrap();
            client.fallback_api_root =
                Some(Url::parse(&format!("http://{}/", fallback.local_addr().unwrap())).unwrap());
            let server =
                tokio::spawn(
                    async move { serve_api_response(&primary, Some(status), b"{}").await },
                );
            let response = client
                .send(client.http.post(client.registration_url(None).unwrap()))
                .await
                .unwrap();
            assert_eq!(response.status(), status);
            server.await.unwrap();
            assert!(
                tokio::time::timeout(Duration::from_millis(20), fallback.accept())
                    .await
                    .is_err()
            );
        }
    }

    #[tokio::test]
    async fn fallback_failure_is_returned_without_further_retries() {
        for fallback_status in [
            None,
            Some(StatusCode::SERVICE_UNAVAILABLE),
            Some(StatusCode::TOO_MANY_REQUESTS),
        ] {
            let primary = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let fallback = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let mut client = ConsumerRegistrationClient::with_api_root(
                Url::parse(&format!("http://{}/", primary.local_addr().unwrap())).unwrap(),
            )
            .unwrap();
            client.fallback_api_root =
                Some(Url::parse(&format!("http://{}/", fallback.local_addr().unwrap())).unwrap());
            let primary_server = tokio::spawn(async move {
                serve_api_response(&primary, Some(StatusCode::BAD_GATEWAY), b"").await
            });
            let fallback_server =
                tokio::spawn(
                    async move { serve_api_response(&fallback, fallback_status, b"").await },
                );
            let response = client
                .send(client.http.post(client.registration_url(None).unwrap()))
                .await;
            if let Some(status) = fallback_status {
                assert_eq!(response.unwrap().status(), status);
            } else {
                assert!(response.is_err());
            }
            primary_server.await.unwrap();
            fallback_server.await.unwrap();
        }
    }

    #[test]
    fn registration_requires_terms_acceptance() {
        assert!(matches!(
            validate_options(&RegistrationOptions::default()),
            Err(RegistrationError::TermsNotAccepted)
        ));
    }

    #[test]
    fn only_an_explicit_refusal_counts_as_a_credential_rejection() {
        for status in [
            StatusCode::UNAUTHORIZED,
            StatusCode::FORBIDDEN,
            StatusCode::NOT_FOUND,
        ] {
            assert!(
                api_error(status, b"{}").is_credential_rejection(),
                "{status}"
            );
        }
        for status in [
            StatusCode::BAD_REQUEST,
            StatusCode::REQUEST_TIMEOUT,
            StatusCode::TOO_MANY_REQUESTS,
            StatusCode::INTERNAL_SERVER_ERROR,
            StatusCode::BAD_GATEWAY,
            StatusCode::SERVICE_UNAVAILABLE,
        ] {
            assert!(
                !api_error(status, b"{}").is_credential_rejection(),
                "{status}"
            );
        }
        assert!(!RegistrationError::InvalidApiResponse.is_credential_rejection());
        assert!(!RegistrationError::ApiResponseTooLarge.is_credential_rejection());
    }

    #[test]
    fn zero_trust_team_and_callback_are_strict_and_redacted() {
        assert_eq!(
            normalize_zero_trust_team(" Example-Team ").unwrap(),
            "example-team"
        );
        for invalid in ["", ".team", "team.example", "-team", "team-", "team_name"] {
            assert!(matches!(
                normalize_zero_trust_team(invalid),
                Err(RegistrationError::InvalidZeroTrustTeam)
            ));
        }

        let callback = parse_zero_trust_callback(
            "example-team",
            "com.cloudflare.warp://example-team.cloudflareaccess.com/auth?token=secret-assertion",
        )
        .unwrap();
        assert_eq!(callback.organization(), "example-team");
        assert!(!format!("{callback:?}").contains("secret-assertion"));

        for invalid in [
            "https://example-team.cloudflareaccess.com/auth?token=x",
            "com.cloudflare.warp://other.cloudflareaccess.com/auth?token=x",
            "com.cloudflare.warp://example-team.cloudflareaccess.com/warp?token=x",
            "com.cloudflare.warp://user@example-team.cloudflareaccess.com/auth?token=x",
            "com.cloudflare.warp://example-team.cloudflareaccess.com:443/auth?token=x",
            "com.cloudflare.warp://example-team.cloudflareaccess.com/auth?token=x#fragment",
            "com.cloudflare.warp://example-team.cloudflareaccess.com/auth",
            "com.cloudflare.warp://example-team.cloudflareaccess.com/auth?token=",
            "com.cloudflare.warp://example-team.cloudflareaccess.com/auth?token=x&token=y",
            "com.cloudflare.warp://example-team.cloudflareaccess.com/auth?token=x&state=y",
        ] {
            assert!(matches!(
                parse_zero_trust_callback("example-team", invalid),
                Err(RegistrationError::InvalidZeroTrustCallback)
            ));
        }

        let oversized = format!(
            "com.cloudflare.warp://example-team.cloudflareaccess.com/auth?token={}",
            "x".repeat(MAX_ZERO_TRUST_CALLBACK_BYTES)
        );
        assert!(matches!(
            parse_zero_trust_callback("example-team", &oversized),
            Err(RegistrationError::InvalidZeroTrustCallback)
        ));

        let oversized_outer_whitespace = format!(
            "{}com.cloudflare.warp://example-team.cloudflareaccess.com/auth?token=x",
            " ".repeat(MAX_ZERO_TRUST_CALLBACK_BYTES)
        );
        assert!(matches!(
            parse_zero_trust_callback("example-team", &oversized_outer_whitespace),
            Err(RegistrationError::InvalidZeroTrustCallback)
        ));
    }

    #[test]
    fn zero_trust_endpoint_follows_the_enrolled_ipv4_across_logins() {
        let mut enrolled = enrollment(&MasqueKeyPair::generate());
        let mut config = crate::AppConfig::default();
        config.network.ip_policy = crate::IpPolicy::PreferIpv6;
        let id = uuid::Uuid::new_v4();
        for ipv4 in [Ipv4Addr::new(1, 1, 1, 42), Ipv4Addr::new(1, 0, 0, 42)] {
            let peer = enrolled.config.peers[0].endpoint.as_mut().unwrap();
            peer.v4 = format!("{ipv4}:443");
            peer.v6 = "[::]:0".to_owned();
            let endpoint = zero_trust_endpoint(&enrolled).unwrap();
            assert_eq!(endpoint.ipv4, ipv4);
            assert!(endpoint.ipv6.is_unspecified());
            assert_eq!(endpoint.port, 443);
            assert_eq!(endpoint.sni, ZERO_TRUST_SNI);

            let ips = crate::ManagedEndpointIps::from_endpoint(&endpoint);
            if config.account(id).is_some() {
                config.set_managed_endpoint_ips(id, ips).unwrap();
            } else {
                config.insert_account(id, "Work".into(), Some(ips)).unwrap();
            }
            config = serde_json::from_slice(&serde_json::to_vec(&config).unwrap()).unwrap();
            let mut profile = config.runtime_profile(id).unwrap();
            assert_eq!(profile.endpoint.ipv4, ipv4);
            assert!(profile.matches_zero_trust_ingress());
            assert_eq!(profile.ip_policy, crate::IpPolicy::PreferIpv6);
            assert_eq!(profile.endpoint_ip_policy(), crate::IpPolicy::Ipv4Only);
            profile.ip_policy = crate::IpPolicy::Ipv6Only;
            assert_eq!(
                profile.validate(),
                Err(crate::config::ConfigError::MissingZeroTrustIpv6Endpoint),
            );
            profile.endpoint.subscription_id = Some(uuid::Uuid::new_v4());
            assert!(!profile.matches_zero_trust_ingress());
            assert_eq!(profile.endpoint_ip_policy(), crate::IpPolicy::Ipv6Only);
            assert_eq!(profile.validate(), Ok(()));
        }
    }

    #[test]
    fn zero_trust_endpoint_requires_the_registered_source_for_ipv4_only() {
        let ips = crate::ManagedEndpointIps {
            ipv4: Ipv4Addr::new(1, 1, 1, 42),
            ipv6: Ipv6Addr::UNSPECIFIED,
        };
        let mut account = crate::Account::default_account();
        let network = crate::SharedNetworkSettings::default();
        account.managed_endpoint_ips = Some(ips.clone());
        let mut profile = network.hydrate(&account);
        assert!(profile.matches_zero_trust_ingress());
        let imported: crate::Profile =
            serde_json::from_slice(&serde_json::to_vec(&profile).unwrap()).unwrap();
        assert!(!imported.matches_zero_trust_ingress());
        assert!(!imported.endpoint.is_zero_trust_managed());
        profile.endpoint.ipv4 = Ipv4Addr::new(1, 0, 0, 42);
        assert!(!profile.matches_zero_trust_ingress());

        let mut preset_network = network.clone();
        preset_network.ip_policy = crate::IpPolicy::PreferIpv6;
        preset_network.endpoint.preset_region = Some(crate::EndpointPresetRegion::De);
        let preset = preset_network.hydrate(&account);
        assert_eq!(
            preset.endpoint.preset_region,
            preset_network.endpoint.preset_region
        );
        assert_eq!(preset.endpoint_ip_policy(), crate::IpPolicy::PreferIpv6);
        assert!(!preset.matches_zero_trust_ingress());

        account.zero_trust_subscription_id = Some(uuid::Uuid::new_v4());
        let subscription = network.hydrate(&account);
        assert!(!subscription.matches_zero_trust_ingress());
        assert_eq!(subscription.endpoint_ip_policy(), network.ip_policy);
        account.zero_trust_subscription_id = None;
        account.zero_trust_endpoint_override = Some(ips);
        let manual = network.hydrate(&account);
        assert!(!manual.matches_zero_trust_ingress());
        assert_eq!(manual.endpoint_ip_policy(), network.ip_policy);
    }

    #[test]
    fn zero_trust_endpoint_rejects_invalid_ipv4_only_responses() {
        let mut enrolled = enrollment(&MasqueKeyPair::generate());
        for (v4, v6) in [
            ("1.1.1.1", "[::]:0"),
            ("1.1.1.1:444", "[::]:0"),
            ("1.1.1.1:443", "[::]:443"),
            ("1.1.1.1:443", "::"),
            ("1.1.1.1:443", "[2001:db8::1]:0"),
            ("example.org:443", "[::]:0"),
            ("0.0.0.0:443", "[::]:0"),
            ("127.0.0.1:443", "[::]:0"),
            ("10.0.0.1:443", "[::]:0"),
            ("100.64.0.1:443", "[::]:0"),
            ("169.254.169.254:443", "[::]:0"),
            ("192.0.2.42:443", "[::]:0"),
            ("224.0.0.1:443", "[::]:0"),
            ("255.255.255.255:443", "[::]:0"),
        ] {
            let peer = enrolled.config.peers[0].endpoint.as_mut().unwrap();
            peer.v4 = v4.to_owned();
            peer.v6 = v6.to_owned();
            assert!(matches!(
                zero_trust_endpoint(&enrolled),
                Err(RegistrationError::ZeroTrustContractChanged)
            ));
        }
    }

    #[test]
    fn zero_trust_endpoint_requires_the_documented_dual_stack_ranges() {
        let mut enrolled = enrollment(&MasqueKeyPair::generate());
        let endpoint = zero_trust_endpoint(&enrolled).unwrap();
        assert_eq!(endpoint.ipv4.to_string(), "162.159.197.2");
        assert_eq!(endpoint.ipv6.to_string(), "2606:4700:102::2");
        assert_eq!(endpoint.port, 443);
        assert_eq!(endpoint.sni, ZERO_TRUST_SNI);

        enrolled.config.peers[0].endpoint.as_mut().unwrap().v4 = "162.159.198.2:443".to_owned();
        assert!(matches!(
            zero_trust_endpoint(&enrolled),
            Err(RegistrationError::ZeroTrustContractChanged)
        ));

        let mut enrolled = enrollment(&MasqueKeyPair::generate());
        enrolled.config.peers[0].endpoint.as_mut().unwrap().v6 =
            "[2606:4700:103::2]:443".to_owned();
        assert!(matches!(
            zero_trust_endpoint(&enrolled),
            Err(RegistrationError::ZeroTrustContractChanged)
        ));

        // The private API has returned empty/legacy host and port metadata in
        // the wild. The authenticated endpoint IPs remain authoritative while
        // Usque deliberately fixes the Zero Trust SNI and primary port.
        let mut enrolled = enrollment(&MasqueKeyPair::generate());
        enrolled.config.peers[0]
            .endpoint
            .as_mut()
            .unwrap()
            .host
            .clear();
        enrolled.config.peers[0].endpoint.as_mut().unwrap().ports = vec![500];
        let endpoint = zero_trust_endpoint(&enrolled).unwrap();
        assert_eq!(endpoint.port, ZERO_TRUST_PORT);
        assert_eq!(endpoint.sni, ZERO_TRUST_SNI);

        let mut enrolled = enrollment(&MasqueKeyPair::generate());
        enrolled.config.peers.clear();
        assert!(matches!(
            zero_trust_endpoint(&enrolled),
            Err(RegistrationError::ZeroTrustContractChanged)
        ));
    }

    #[test]
    fn zero_trust_enrollment_rejects_invalid_pin_and_assigned_addresses() {
        let mut enrolled = enrollment(&MasqueKeyPair::generate());
        enrolled.config.peers[0].public_key = "not-a-public-key".to_owned();
        assert!(matches!(
            identity_from_enrollment(
                MasqueKeyPair::generate(),
                "device-token".to_owned(),
                IdentityProvider::zero_trust("example-team").unwrap(),
                enrolled,
                false,
            ),
            Err(RegistrationError::Identity(
                IdentityError::InvalidEndpointPin
            ))
        ));

        let mut enrolled = enrollment(&MasqueKeyPair::generate());
        enrolled.config.interface.addresses.v4 = "not-an-ip".to_owned();
        assert!(matches!(
            identity_from_enrollment(
                MasqueKeyPair::generate(),
                "device-token".to_owned(),
                IdentityProvider::zero_trust("example-team").unwrap(),
                enrolled,
                false,
            ),
            Err(RegistrationError::InvalidApiResponse)
        ));

        let mut enrolled = enrollment(&MasqueKeyPair::generate());
        enrolled.config.interface.addresses.v6 = "not-an-ip".to_owned();
        assert!(matches!(
            identity_from_enrollment(
                MasqueKeyPair::generate(),
                "device-token".to_owned(),
                IdentityProvider::zero_trust("example-team").unwrap(),
                enrolled,
                false,
            ),
            Err(RegistrationError::InvalidApiResponse)
        ));
    }

    #[tokio::test]
    async fn enterprise_dns_reads_the_enrolled_device_with_its_bearer() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let socket = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            serve_registration_response(
                &listener,
                br#"{"id":"device-123","account":{"organization":"Example-Team"},
                "policy":{"organization":"example-team","gateway_unique_id":"ABC-123"}}"#,
            )
            .await
        });
        let client = ConsumerRegistrationClient::with_api_root(
            Url::parse(&format!("http://{socket}/")).unwrap(),
        )
        .unwrap();
        let identity = identity_from_enrollment(
            MasqueKeyPair::generate(),
            "device-bearer".into(),
            IdentityProvider::zero_trust("example-team").unwrap(),
            enrollment(&MasqueKeyPair::generate()),
            false,
        )
        .unwrap();
        let settings = client.zero_trust_dns(&identity).await.unwrap().unwrap();
        let request = server.await.unwrap().to_ascii_lowercase();
        assert!(request.starts_with("get /v0a4471/reg/device-123 "));
        assert!(request.contains("authorization: bearer device-bearer"));
        assert!(!request.contains("cf-access-jwt-assertion:"));
        assert_eq!(settings.mode, WarpDnsMode::Doh);
        assert_eq!(settings.server_name, "abc-123.cloudflare-gateway.com");
        assert_eq!(settings.doh_path, "/dns-query");
        assert_eq!(settings.port, 443);
        assert!(settings.bootstrap_ips.is_empty());
    }

    #[test]
    fn enterprise_dns_requires_matching_identity_and_a_single_valid_label() {
        let policy = |id: &str, account: &str, team: &str, gateway: &str| {
            serde_json::from_value::<DeviceDnsPolicy>(serde_json::json!({
                "id": id, "account": {"organization": account},
                "policy": {"organization": team, "gateway_unique_id": gateway}
            }))
            .unwrap()
            .settings("device-123", "example")
        };
        assert!(policy("another", "example", "example", "valid").is_err());
        assert!(policy("device-123", "another", "example", "valid").is_err());
        assert!(policy("device-123", "example", "another", "valid").is_err());
        for label in [
            "a.b",
            "https://bad",
            "foo/bar",
            "a@b",
            "-a",
            "a-",
            "x ",
            &"a".repeat(64),
        ] {
            assert!(
                policy("device-123", "example", "example", label).is_err(),
                "{label}"
            );
        }
        for no_gateway in [
            "null",
            "{}",
            r#"{"gateway_unique_id":""}"#,
            r#"{"gateway_unique_id":null}"#,
        ] {
            let device: DeviceDnsPolicy = serde_json::from_value(serde_json::json!({
                "id": "device-123", "account": {"organization": "example"},
                "policy": serde_json::from_str::<serde_json::Value>(no_gateway).unwrap()
            }))
            .unwrap();
            assert!(device.settings("device-123", "example").unwrap().is_none());
        }
    }

    #[tokio::test]
    async fn zero_trust_ipv4_only_requires_a_matching_organization() {
        for (post_org, patch_org, device_org, accepted) in [
            (Some("other"), Some("example-team"), None, false),
            (Some("example-team"), Some("other"), None, false),
            (None, None, Some("Example-Team"), true),
            (None, None, Some("other"), false),
        ] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let socket = listener.local_addr().unwrap();
            let mut device = enrollment(&MasqueKeyPair::generate());
            device.token = "device-bearer".to_owned();
            device.account.organization = post_org.map(str::to_owned);
            let registered = serde_json::to_vec(&device).unwrap();
            device.account.organization = patch_org.map(str::to_owned);
            let peer = device.config.peers[0].endpoint.as_mut().unwrap();
            peer.v4 = "1.1.1.42:443".into();
            peer.v6 = "[::]:0".into();
            let enrolled = serde_json::to_vec(&device).unwrap();
            let server = tokio::spawn(async move {
                serve_registration_response(&listener, &registered).await;
                serve_registration_response(&listener, &enrolled).await;
                if let Some(org) = device_org {
                    let response = serde_json::to_vec(&serde_json::json!({
                        "id": "device-123", "account": { "organization": org }
                    }))
                    .unwrap();
                    let request = serve_registration_response(&listener, &response)
                        .await
                        .to_ascii_lowercase();
                    assert!(request.starts_with("get /v0a4471/reg/device-123 "));
                    assert!(request.contains("authorization: bearer device-bearer"));
                    assert!(!request.contains("cf-access-jwt-assertion:"));
                }
            });
            let client = ConsumerRegistrationClient::with_api_root(
                Url::parse(&format!("http://{socket}/")).unwrap(),
            )
            .unwrap();
            let result = client.register_zero_trust(
                &RegistrationOptions { terms_accepted: true, ..RegistrationOptions::default() },
                "example-team",
                "com.cloudflare.warp://example-team.cloudflareaccess.com/auth?token=assertion-for-test",
            ).await;
            if accepted {
                assert!(result.is_ok());
            } else {
                assert!(matches!(
                    result,
                    Err(RegistrationError::ZeroTrustContractChanged)
                ));
            }
            tokio::time::timeout(Duration::from_secs(5), server)
                .await
                .unwrap()
                .unwrap();
        }
    }

    #[tokio::test]
    async fn zero_trust_assertion_is_post_only_and_device_bearer_is_patch_only() {
        check_zero_trust_registration(None).await;
        check_zero_trust_registration(Some(Ipv4Addr::new(1, 1, 1, 1))).await;
    }

    async fn check_zero_trust_registration(ipv4_only: Option<Ipv4Addr>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let socket = listener.local_addr().unwrap();
        let endpoint_key = MasqueKeyPair::generate();
        let mut registered = enrollment(&endpoint_key);
        registered.token = "device-bearer".to_owned();
        let registered = serde_json::to_vec(&registered).unwrap();
        let mut enrolled = enrollment(&endpoint_key);
        enrolled.id = "physical-device-456".to_owned();
        if let Some(ipv4) = ipv4_only {
            enrolled.account.organization = Some("Example-Team".into());
            let endpoint = enrolled.config.peers[0].endpoint.as_mut().unwrap();
            endpoint.v4 = format!("{ipv4}:443");
            endpoint.v6 = "[::]:0".to_owned();
        }
        let enrolled = serde_json::to_vec(&enrolled).unwrap();
        let server = tokio::spawn(async move {
            let post = serve_registration_response(&listener, &registered).await;
            let patch = serve_registration_response(&listener, &enrolled).await;
            (post.to_ascii_lowercase(), patch.to_ascii_lowercase())
        });
        let client = ConsumerRegistrationClient::with_api_root(
            Url::parse(&format!("http://{socket}/")).unwrap(),
        )
        .unwrap();
        let registration = client
            .register_zero_trust(
                &RegistrationOptions {
                    terms_accepted: true,
                    ..RegistrationOptions::default()
                },
                "example-team",
                "com.cloudflare.warp://example-team.cloudflareaccess.com/auth?token=assertion-for-test",
            )
            .await
            .unwrap();
        if let Some(ipv4) = ipv4_only {
            assert!(registration.endpoint.ipv4 == ipv4);
            assert!(registration.endpoint.ipv6.is_unspecified());
        }
        let identity = registration.identity;
        assert_eq!(identity.access_token(), "device-bearer");
        assert_eq!(identity.device_id(), "physical-device-456");
        assert!(identity.license().is_none());

        let (post, patch) = server.await.unwrap();
        assert!(post.starts_with("post /v0a4471/reg "));
        assert!(post.contains("cf-access-jwt-assertion: assertion-for-test"));
        assert!(!post.contains("authorization:"));
        assert!(patch.starts_with("patch /v0a4471/reg/device-123 "));
        assert!(patch.contains("authorization: bearer device-bearer"));
        assert!(!patch.contains("cf-access-jwt-assertion:"));
        let body: serde_json::Value =
            serde_json::from_str(post.split_once("\r\n\r\n").unwrap().1).unwrap();
        if cfg!(target_os = "macos") {
            for request in [&post, &patch] {
                assert!(request.contains(concat!(
                    "user-agent: usque/",
                    env!("CARGO_PKG_VERSION"),
                    " (macos)\r\n"
                )));
                assert!(request.contains(concat!(
                    "cf-client-version: m-",
                    env!("CARGO_PKG_VERSION"),
                    "-1\r\n"
                )));
                assert!(!request.contains("android"));
            }
            assert_eq!(body["type"], "mac");
            assert_eq!(body["model"], "mac");
            let version = body["os_version"].as_str().unwrap();
            assert!(version.contains('.') && version.split('.').all(|v| v.parse::<u32>().is_ok()));
            assert_eq!(body["serial_number"], "");
        } else {
            assert!(post.contains("cf-client-version: a-6.35-4471\r\n"));
            assert!(patch.contains("cf-client-version: a-6.35-4471\r\n"));
            assert!(body.get("type").is_none());
        }
    }

    #[tokio::test]
    async fn bounded_response_stops_chunked_bodies_at_one_mebibyte() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let socket = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut request = [0_u8; 4096];
            let _ = stream.read(&mut request).await.unwrap();
            stream
                .write_all(
                    b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n",
                )
                .await
                .unwrap();
            let body = vec![b'x'; MAX_API_RESPONSE_BYTES + 1];
            let _ = stream
                .write_all(format!("{:x}\r\n", body.len()).as_bytes())
                .await;
            let _ = stream.write_all(&body).await;
            let _ = stream.write_all(b"\r\n0\r\n\r\n").await;
        });
        let response = reqwest::get(format!("http://{socket}/")).await.unwrap();
        assert!(matches!(
            bounded_response(response).await,
            Err(RegistrationError::ApiResponseTooLarge)
        ));
        server.await.unwrap();
    }

    #[test]
    fn zero_trust_http_errors_are_structured_without_response_text() {
        let secret_body = br#"{"errors":[{"message":"assertion-for-test"}]}"#;
        assert!(matches!(
            api_error_for_context(
                ApiRequestContext::ZeroTrustLogin,
                StatusCode::UNAUTHORIZED,
                secret_body,
            ),
            RegistrationError::ZeroTrustLoginExpired
        ));
        assert!(matches!(
            api_error_for_context(
                ApiRequestContext::ZeroTrustLogin,
                StatusCode::FORBIDDEN,
                secret_body,
            ),
            RegistrationError::ZeroTrustLoginDenied
        ));
        assert!(matches!(
            api_error_for_context(
                ApiRequestContext::ZeroTrustEnrollment,
                StatusCode::UNAUTHORIZED,
                secret_body,
            ),
            RegistrationError::ZeroTrustLoginExpired
        ));
        let error = api_error_for_context(
            ApiRequestContext::ZeroTrustEnrollment,
            StatusCode::BAD_GATEWAY,
            secret_body,
        );
        match &error {
            RegistrationError::ZeroTrustRegistrationFailed { stage, status } => {
                assert_eq!(*stage, ZeroTrustRegistrationStage::MasqueEnrollment);
                assert_eq!(*status, StatusCode::BAD_GATEWAY);
            }
            other => panic!("unexpected Zero Trust error: {other:?}"),
        }
        assert!(!format!("{error:?}").contains("assertion-for-test"));
    }

    #[test]
    fn request_matches_frozen_android_oracle_contract() {
        let options = RegistrationOptions {
            terms_accepted: true,
            ..RegistrationOptions::default()
        };
        let request = RegistrationRequest::new(&options);
        let json = serde_json::to_value(request).unwrap();
        assert_eq!(json["key_type"], "curve25519");
        assert_eq!(json["tunnel_type"], "wireguard");
        assert_eq!(json["model"], "PC");
        assert_eq!(json["os_version"], "");
        assert!(json.get("type").is_none());
        assert_eq!(json["locale"], "en_US");
        assert_eq!(
            BASE64_STANDARD
                .decode(json["key"].as_str().unwrap())
                .unwrap()
                .len(),
            32
        );
        assert_eq!(json["serial_number"].as_str().unwrap().len(), 16);
    }

    #[test]
    fn maps_authenticated_enrollment_to_secret_identity() {
        let key_pair = MasqueKeyPair::generate();
        let identity = identity_from_enrollment(
            key_pair,
            "token".to_owned(),
            IdentityProvider::Consumer,
            enrollment(&MasqueKeyPair::generate()),
            false,
        )
        .unwrap();
        assert_eq!(identity.device_id(), "device-123");
        assert_eq!(identity.access_token(), "token");
        assert_eq!(identity.assigned_ipv4.to_string(), "172.16.0.2");
        assert!(identity.license().is_none());
        assert_eq!(identity.entitlement(), Some(ConsumerEntitlement::Free));
    }

    #[test]
    fn consumer_entitlement_ignores_the_api_warp_plus_boolean() {
        let free = Account {
            warp_plus: true,
            ..Account::default()
        };
        assert_eq!(consumer_entitlement(&free), ConsumerEntitlement::Free);

        let plus_data = Account {
            warp_plus: true,
            premium_data: 1_000_000_000,
            ..Account::default()
        };
        assert_eq!(
            consumer_entitlement(&plus_data),
            ConsumerEntitlement::WarpPlus
        );

        let plus_quota = Account {
            quota: 1,
            ..Account::default()
        };
        assert_eq!(
            consumer_entitlement(&plus_quota),
            ConsumerEntitlement::WarpPlus
        );

        for account_type in ["unlimited", "plus", "premium", " Unlimited "] {
            let unlimited = Account {
                account_type: account_type.to_owned(),
                ..Account::default()
            };
            assert_eq!(
                consumer_entitlement(&unlimited),
                ConsumerEntitlement::WarpPlus,
                "{account_type}"
            );
        }
    }

    #[test]
    fn free_enrollment_does_not_keep_the_api_sharing_license() {
        let mut enrolled = enrollment(&MasqueKeyPair::generate());
        enrolled.account.license = Some("api-sharing-key".to_owned());
        let identity = identity_from_enrollment(
            MasqueKeyPair::generate(),
            "token".to_owned(),
            IdentityProvider::Consumer,
            enrolled,
            false,
        )
        .unwrap();
        assert!(identity.license().is_none());
        assert_eq!(identity.entitlement(), Some(ConsumerEntitlement::Free));
    }

    #[test]
    fn licensed_enrollment_keeps_the_bound_key_when_account_is_plus() {
        let mut enrolled = enrollment(&MasqueKeyPair::generate());
        enrolled.account.premium_data = 1_000_000_000;
        enrolled.account.license = Some("bound-license".to_owned());
        let identity = identity_from_enrollment(
            MasqueKeyPair::generate(),
            "token".to_owned(),
            IdentityProvider::Consumer,
            enrolled,
            true,
        )
        .unwrap();
        assert_eq!(identity.license(), Some("bound-license"));
        assert_eq!(identity.entitlement(), Some(ConsumerEntitlement::WarpPlus));
    }

    #[test]
    fn binding_a_free_sharing_license_is_not_warp_plus() {
        let mut enrolled = enrollment(&MasqueKeyPair::generate());
        enrolled.account.warp_plus = true;
        enrolled.account.license = Some("free-sharing-key".to_owned());
        let identity = identity_from_enrollment(
            MasqueKeyPair::generate(),
            "token".to_owned(),
            IdentityProvider::Consumer,
            enrolled,
            true,
        )
        .unwrap();
        assert_eq!(identity.license(), Some("free-sharing-key"));
        assert_eq!(identity.entitlement(), Some(ConsumerEntitlement::Free));
    }

    #[test]
    fn opaque_registration_id_cannot_escape_the_api_path() {
        let root = Url::parse("http://127.0.0.1:12345/base/").unwrap();
        let client = ConsumerRegistrationClient::with_api_root(root).unwrap();
        let url = client.registration_url(Some("../account:slot=1")).unwrap();
        let segments = url.path_segments().unwrap().collect::<Vec<_>>();

        assert_eq!(segments.len(), 4);
        assert_eq!(&segments[..3], &["base", API_VERSION, "reg"]);
        assert_eq!(segments[3], "..%2Faccount:slot=1");
        assert_eq!(
            registration_path("../account:slot=1").unwrap(),
            url.path()[5..]
        );
        assert!(matches!(
            validate_device_id(".."),
            Err(RegistrationError::InvalidDeviceId)
        ));
        assert!(matches!(
            validate_device_id("registration id"),
            Err(RegistrationError::InvalidDeviceId)
        ));
    }

    #[test]
    fn test_client_keeps_injected_api_root() {
        let root = Url::parse("http://127.0.0.1:12345/base/").unwrap();
        let client = ConsumerRegistrationClient::with_api_root(root).unwrap();
        assert_eq!(
            client.registration_url(Some("device-1")).unwrap().as_str(),
            "http://127.0.0.1:12345/base/v0a4471/reg/device-1"
        );
        assert_eq!(
            client.account_url("device-1").unwrap().as_str(),
            "http://127.0.0.1:12345/base/v0a4471/reg/device-1/account"
        );
    }

    #[tokio::test]
    async fn account_status_treats_zero_quota_as_free_even_when_api_warp_plus_is_true() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let socket = listener.local_addr().unwrap();
        let body = serde_json::to_vec(&Account {
            organization: None,
            account_type: "free".to_owned(),
            warp_plus: true,
            premium_data: 0,
            quota: 0,
            license: Some("sharing-key".to_owned()),
        })
        .unwrap();
        let server =
            tokio::spawn(async move { serve_registration_response(&listener, &body).await });
        let identity = identity_from_enrollment(
            MasqueKeyPair::generate(),
            "device-bearer".to_owned(),
            IdentityProvider::Consumer,
            enrollment(&MasqueKeyPair::generate()),
            false,
        )
        .unwrap();
        let client = ConsumerRegistrationClient::with_api_root(
            Url::parse(&format!("http://{socket}/")).unwrap(),
        )
        .unwrap();
        let status = client.account_status(&identity).await.unwrap();
        assert_eq!(status.entitlement, ConsumerEntitlement::Free);
        assert_eq!(status.account_type, "free");
        let request = server.await.unwrap();
        assert!(
            request
                .to_ascii_lowercase()
                .starts_with("get /v0a4471/reg/device-123/account ")
        );
        assert!(
            request
                .to_ascii_lowercase()
                .contains("authorization: bearer device-bearer")
        );
    }

    #[test]
    fn license_key_validation_is_strict_and_never_logs_the_value() {
        assert!(validate_license_key("12345678-abcdefgh-ABCDEFGH").is_ok());
        assert!(matches!(
            validate_license_key("12345678-abcdefgh-too-long"),
            Err(RegistrationError::InvalidLicenseKey)
        ));
        assert!(!format!("{:?}", RegistrationError::InvalidLicenseKey).contains("12345678"));
    }

    #[test]
    fn protected_refresh_request_redacts_the_bearer_and_matches_the_wire_contract() {
        let identity = identity_from_enrollment(
            MasqueKeyPair::generate(),
            "super-secret-token".to_owned(),
            IdentityProvider::Consumer,
            enrollment(&MasqueKeyPair::generate()),
            false,
        )
        .unwrap();
        let request = prepare_endpoint_pin_refresh(&identity, Some("Usque")).unwrap();
        assert_eq!(request.path_and_query(), "/v0a4471/reg/device-123");
        assert_eq!(request.bearer_token(), "super-secret-token");
        let body: serde_json::Value = serde_json::from_slice(request.body()).unwrap();
        assert_eq!(body["key_type"], "secp256r1");
        assert_eq!(body["tunnel_type"], "masque");
        assert_eq!(body["name"], "Usque");
        assert!(!format!("{request:?}").contains("super-secret-token"));
    }

    #[test]
    fn protected_refresh_response_rejects_errors_and_parses_only_success() {
        let key = MasqueKeyPair::generate();
        let response = serde_json::to_vec(&enrollment(&key)).unwrap();
        let refresh = parse_endpoint_pin_refresh_response(200, &response).unwrap();
        assert_eq!(
            refresh.assigned_ipv4,
            "172.16.0.2".parse::<Ipv4Addr>().unwrap()
        );
        assert!(matches!(
            parse_endpoint_pin_refresh_response(
                401,
                br#"{"errors":[{"message":"invalid token"}]}"#
            ),
            Err(RegistrationError::Api { status, .. }) if status == StatusCode::UNAUTHORIZED
        ));
    }
}
