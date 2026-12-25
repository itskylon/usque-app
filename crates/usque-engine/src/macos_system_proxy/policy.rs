//! The installed, unprivileged Engine runs the rules listener in a dedicated
//! process. Its Agent connection outlives WARP restarts, but not listener loss.
use super::*;
use tokio::net::TcpListener;
use usque_policy::ProxyControl;

#[derive(Default)]
struct PolicyProxy {
    guard: Option<MacSystemProxyGuard>,
    pending: Mutex<Option<Uuid>>,
    needs_recovery: bool,
}

fn installed() -> bool {
    std::env::current_exe().is_ok_and(|path| path == Path::new(crate::macos_agent::ENGINE_PATH))
}

pub async fn serve_policy() -> std::io::Result<()> {
    usque_policy::serve_with_proxy(PolicyProxy::default()).await
}

fn recovery_action(status: &p::MacosPlatformStatus) -> Result<bool> {
    if !status.system_proxy_supported
        || !status.policy_proxy_supported
        || status.system_proxy_active
    {
        return Err(Error::RecoveryPending);
    }
    Ok(status.system_proxy_recovery_pending)
}

/// Used only when the UI still has a recovery marker and the original
/// pipe was lost. Never release an active proxy by a new connection.
pub async fn recover_policy_proxy() -> Result<()> {
    if !installed() {
        return Err(Error::RecoveryPending);
    }
    let client = MacAgentClient::connect()
        .await
        .map_err(|_| Error::RecoveryPending)?;
    let status = client.status().await.map_err(|_| Error::RecoveryPending)?;
    if recovery_action(&status)? {
        client
            .empty(Operation::RecoverProxy(p::Empty {}))
            .await
            .map_err(|_| Error::RecoveryPending)?;
        let after = client.status().await.map_err(|_| Error::RecoveryPending)?;
        if recovery_action(&after)? {
            return Err(Error::RecoveryPending);
        }
    }
    Ok(())
}

impl PolicyProxy {
    async fn enable(&mut self, listener: &TcpListener) -> Result<()> {
        if self.needs_recovery || !self.healthy() {
            return Err(Error::RecoveryPending);
        }
        if self.guard.is_some() {
            return Ok(());
        }
        let addr = listener.local_addr().map_err(|_| Error::InvalidListener)?;
        if addr != SocketAddr::from(([127, 0, 0, 1], 1090)) {
            return Err(Error::InvalidListener);
        }
        if !installed() {
            return Err(Error::AgentRequired);
        }
        self.guard = Some(acquire_proxy(addr, true, &self.pending).await?);
        Ok(())
    }

    async fn disable(&mut self) -> Result<()> {
        if let Some(guard) = self.guard.as_mut() {
            guard.shutdown(false).await?;
            self.guard = None;
        } else if self.needs_recovery {
            drain_pending(&self.pending).await?;
            recover_policy_proxy().await?;
        }
        Ok(())
    }
}

impl ProxyControl for PolicyProxy {
    async fn set_enabled(
        &mut self,
        listener: &TcpListener,
        enabled: bool,
    ) -> std::result::Result<(), &'static str> {
        let result = if enabled {
            self.enable(listener).await
        } else {
            self.disable().await
        };
        self.needs_recovery = result == Err(Error::RecoveryPending);
        result.map_err(Error::code)
    }

    fn healthy(&self) -> bool {
        self.guard.as_ref().is_none_or(MacSystemProxyGuard::active)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recovery_never_releases_an_active_lease_or_trusts_an_old_agent() {
        let mut status = p::MacosPlatformStatus {
            system_proxy_supported: true,
            ..Default::default()
        };
        assert_eq!(recovery_action(&status), Err(Error::RecoveryPending));
        status.policy_proxy_supported = true;
        assert_eq!(recovery_action(&status), Ok(false));
        status.system_proxy_recovery_pending = true;
        assert_eq!(recovery_action(&status), Ok(true));
        status.system_proxy_active = true;
        assert_eq!(recovery_action(&status), Err(Error::RecoveryPending));
        status.own_policy_proxy_active = true;
        assert_eq!(recovery_action(&status), Err(Error::RecoveryPending));
    }

    #[tokio::test]
    async fn only_the_bound_policy_listener_can_request_a_lease() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let mut proxy = PolicyProxy::default();
        assert_eq!(proxy.enable(&listener).await, Err(Error::InvalidListener));
        assert!(proxy.guard.is_none());
        proxy.disable().await.unwrap();
    }
}
