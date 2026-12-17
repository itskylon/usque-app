//! Manual measurements are scoped to the final exit of a single live session.
use crate::{ControlService, location_to_proto};
use std::{sync::atomic::Ordering, time::Duration};
use usque_core::{ConnectionPhase, vpngate::GateStage};
use usque_ipc::v1::{SessionSiteProbe, SessionSiteProbeRequest};
use usque_transport::{InternalNetwork, RuntimeHealth};
use uuid::Uuid;

#[derive(PartialEq, Eq)]
struct ProbeSession {
    generation: u64,
    gate_generation: u64,
    reconnects: u32,
    instance: Option<Uuid>,
}

impl ControlService {
    async fn probe_network(
        &self,
        profile: Uuid,
        expected: Option<Uuid>,
    ) -> Result<(ProbeSession, InternalNetwork), &'static str> {
        let plane = self.data_plane.lock().await;
        let active = plane.as_ref().ok_or("unavailable")?;
        if active.profile_id != profile
            || active.session_generation
                == self.superseded_session_generation.load(Ordering::Acquire)
        {
            return Err("stale");
        }
        if !matches!(
            self.state.lock().await.snapshot().phase,
            ConnectionPhase::Connected | ConnectionPhase::Degraded
        ) {
            return Err("unavailable");
        }
        let RuntimeHealth::Connected {
            reconnect_count, ..
        } = active.runtime.health()
        else {
            return Err("unavailable");
        };
        let gate = active.runtime.gate_status();
        if (active.profile.chain_enabled() && gate.stage != GateStage::Connected)
            || !matches!(gate.stage, GateStage::Disabled | GateStage::Connected)
        {
            return Err("unavailable");
        }
        let instance = active
            .runtime
            .subscribe_network_quality()
            .borrow()
            .connection_id
            .map(|id| id.0);
        if instance != expected {
            return Err("stale");
        }
        // The second handle is the WARP underlay for bootstrapping the chain.
        // A platform tunnel without a final network cannot be probed here.
        let (network, _) = active.runtime.internal_networks().ok_or("unavailable")?;
        Ok((
            ProbeSession {
                generation: active.session_generation,
                gate_generation: gate.generation,
                reconnects: reconnect_count,
                instance,
            },
            network,
        ))
    }

    pub(super) async fn session_site_probe(
        &self,
        request: SessionSiteProbeRequest,
    ) -> SessionSiteProbe {
        let mut response = SessionSiteProbe::default();
        let run = async {
            let profile = request.profile_id.parse::<Uuid>().map_err(|_| "invalid")?;
            let expected = (!request.connection_instance_id.is_empty())
                .then(|| request.connection_instance_id.parse::<Uuid>())
                .transpose()
                .map_err(|_| "invalid")?;
            response.profile_id = profile.to_string();
            response.connection_instance_id = expected.map(|id| id.to_string()).unwrap_or_default();
            let (session, network) = self.probe_network(profile, expected).await?;
            // No control service lock is held across DNS or HTTPS.
            let result = network
                .probe_site(&request.url, request.locate_target)
                .await;
            let (current, _) = self
                .probe_network(profile, session.instance)
                .await
                .map_err(|_| "stale")?;
            if session != current {
                return Err("stale");
            }
            let result = result?;
            response.http_status = u32::from(result.status);
            response.ttfb_microseconds = result.ttfb.as_micros().try_into().unwrap_or(u64::MAX);
            response.target_ip = result.target_ip.to_string();
            response.target_location = result.target_location.as_ref().map(location_to_proto);
            Ok(())
        };
        if let Err(error) = tokio::time::timeout(Duration::from_secs(12), run)
            .await
            .unwrap_or(Err("timeout"))
        {
            response.error = error.to_owned();
        }
        response
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use usque_core::storage::ConfigStore;
    use usque_ipc::{
        decode_frame, encode_frame,
        v1::{self, control_request, control_response},
    };

    #[tokio::test]
    async fn site_probe_rejects_mismatches_and_never_substitutes_the_system_network() {
        let dir = tempfile::tempdir().unwrap();
        let service = ControlService::open(ConfigStore::new(dir.path().join("test.json"))).unwrap();
        let profile = service.config_snapshot().await.active_profile().unwrap();
        let id = profile.id;
        let probe = async |profile_id: Uuid, instance: &str| {
            let request = v1::ControlRequest {
                request_id: "probe".into(),
                payload: Some(control_request::Payload::SessionSiteProbe(
                    SessionSiteProbeRequest {
                        profile_id: profile_id.to_string(),
                        connection_instance_id: instance.into(),
                        url: "https://example.org/test".into(),
                        locate_target: true,
                    },
                )),
            };
            let reply = service.handle(request).await;
            let Some(control_response::Payload::SessionSiteProbe(probe)) = reply.payload else {
                panic!("expected a bounded probe response");
            };
            assert!(probe.target_ip.is_empty() && probe.target_location.is_none());
            assert_eq!(probe.http_status, 0);
            probe.error
        };
        assert_eq!(probe(id, "").await, "unavailable");
        service
            .install_test_session(profile, false, 0)
            .await
            .unwrap();
        assert_eq!(probe(Uuid::new_v4(), "").await, "stale");
        assert_eq!(probe(id, "bad").await, "invalid");
        assert_eq!(probe(id, &Uuid::new_v4().to_string()).await, "stale");
        // A missing ID cannot bind to a session that already has one.
        assert_eq!(probe(id, "").await, "stale");
        let generation = service
            .data_plane
            .lock()
            .await
            .as_ref()
            .unwrap()
            .session_generation;
        service
            .superseded_session_generation
            .store(generation, Ordering::Release);
        assert_eq!(probe(id, "").await, "stale");
    }

    #[test]
    fn site_probe_destinations_only_travel_in_the_binary_reply_and_request() {
        let request = SessionSiteProbeRequest {
            url: "https://private.example.org/path".into(),
            ..Default::default()
        };
        let response = SessionSiteProbe {
            target_ip: "192.0.2.10".into(),
            target_location: Some(v1::GeoLocation {
                city: "SensitiveCity".into(),
                ..Default::default()
            }),
            ..Default::default()
        };
        for text in [
            format!("{request:?} {response:?}"),
            serde_json::to_string(&(&request, &response)).unwrap(),
        ] {
            assert!(!text.contains("private.example.org"));
            assert!(!text.contains("192.0.2.10"));
            assert!(!text.contains("SensitiveCity"));
        }
        assert_eq!(
            decode_frame::<SessionSiteProbeRequest>(encode_frame(&request).unwrap()).unwrap(),
            request
        );
        assert_eq!(
            decode_frame::<SessionSiteProbe>(encode_frame(&response).unwrap()).unwrap(),
            response
        );
    }
}
