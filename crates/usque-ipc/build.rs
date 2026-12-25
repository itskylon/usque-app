use std::path::PathBuf;

fn main() {
    let manifest = PathBuf::from(std::env::var_os("CARGO_MANIFEST_DIR").expect("manifest dir"));
    let proto_root = manifest.join("../../proto");
    let control = proto_root.join("usque/v1/control.proto");
    let agent = proto_root.join("usque/agent/v1/agent.proto");
    let protoc = protoc_bin_vendored::protoc_bin_path().expect("vendored protoc");

    // SAFETY: Cargo executes each build script in its own process. This changes
    // only the child environment used immediately by prost-build.
    unsafe {
        std::env::set_var("PROTOC", protoc);
    }

    let mut config = prost_build::Config::new();
    config.type_attribute(".", "#[derive(serde::Serialize, serde::Deserialize)]");
    // Clipboard credentials travel only in the authenticated protobuf reply.
    // Logging/diagnostic JSON and Debug must never expose their bytes.
    config.field_attribute(".usque.v1.SensitiveClipboardValue.utf8", "#[serde(skip)]");
    // Resolver addresses can identify an organization. Keep them out of JSON.
    config.field_attribute(".usque.v1.ConnectionSnapshot.session_dns", "#[serde(skip)]");
    config.field_attribute(".usque.v1.SessionDns.servers", "#[serde(skip)]");
    config.field_attribute(
        ".usque.v1.NetworkQualitySnapshot.handshake_colo",
        "#[serde(skip)]",
    );
    config.field_attribute(
        ".usque.v1.GetStatusRequest.include_handshake_colo",
        "#[serde(default)]",
    );
    config.field_attribute(
        ".usque.v1.GetStatusRequest.include_session_dns",
        "#[serde(default)]",
    );
    for field in [
        ".usque.v1.GeoLocation.lat_e5_plus_90",
        ".usque.v1.GeoLocation.lon_e5_plus_180",
        ".usque.v1.RequestJournalDelta.json",
        ".usque.v1.TrafficHistory.buckets",
        ".usque.v1.SessionSiteProbeRequest.url",
        ".usque.v1.SessionSiteProbe.target_ip",
        ".usque.v1.SessionSiteProbe.target_location",
        ".usque.v1.ProtonVpnRequest.sensitive_input",
        ".usque.v1.ProtonVpnResponse.sensitive_handoff",
    ] {
        config.field_attribute(field, "#[serde(skip)]");
    }
    config.skip_debug([
        ".usque.v1.RequestJournalDelta",
        ".usque.v1.TrafficHistory",
        ".usque.v1.SessionSiteProbeRequest",
        ".usque.v1.SessionSiteProbe",
        ".usque.v1.SessionDns",
        ".usque.v1.SensitiveClipboardValue",
        ".usque.v1.ProtonVpnRequest",
        ".usque.v1.ProtonVpnResponse",
    ]);
    for message in ["RecoveryObservation", "RecoveryResourceObservation"] {
        config.type_attribute(format!(".usque.agent.v1.{message}"), "#[serde(default)]");
    }
    // Keep control envelopes small enough to pass cheaply across async queues.
    config.boxed(".usque.v1.ProfileList.shared_network_profile");
    config.boxed(".usque.v1.ControlRequest.payload.upsert_profile");
    config.boxed(".usque.v1.ControlRequest.payload.create_profile_with_identity");
    config.boxed(".usque.v1.ControlRequest.payload.reconfigure_active_profile");
    config.boxed(".usque.v1.ControlRequest.payload.save_network_settings");
    config.boxed(".usque.v1.ControlResponse.payload.network_settings");
    config.boxed(".usque.v1.EventEnvelope.payload.network_settings_changed");
    config.boxed(".usque.v1.ControlResponse.payload.status");
    config.boxed(".usque.v1.ControlResponse.payload.session_site_probe");
    config.boxed(".usque.v1.ControlResponse.payload.profile");
    config.boxed(".usque.v1.ControlResponse.payload.reconfigure");
    config.boxed(".usque.v1.ControlResponse.payload.connection_timeline");
    config.boxed(".usque.v1.ControlResponse.payload.network_quality");
    config.boxed(".usque.v1.ControlResponse.payload.vpn_gate_directory");
    config.boxed(".usque.v1.ControlRequest.payload.chain_profile");
    config.boxed(".usque.v1.EventEnvelope.payload.state_changed");
    config.boxed(".usque.v1.EventEnvelope.payload.exit_info_updated");
    config.boxed(".usque.v1.EventEnvelope.payload.network_quality_updated");
    config.boxed(".usque.v1.ConnectionSnapshot.network_quality");
    config.boxed(".usque.v1.NetworkQualityUpdated.snapshot");
    config.boxed(".usque.agent.v1.AgentState.plan");
    config.boxed(".usque.agent.v1.AgentState.replacement");
    config.boxed(".usque.agent.v1.TunnelReplacementStatus.target_plan");
    // The optional diagnostic extension must not inflate every Agent envelope.
    config.boxed(".usque.agent.v1.PlatformState.recovery_diagnostics");
    config.boxed(".usque.agent.v1.AgentError.linux_detail");
    config
        .compile_protos(&[control, agent], &[proto_root])
        .expect("compile protobuf contracts");
    println!("cargo:rerun-if-changed=../../proto/usque/v1/control.proto");
    println!("cargo:rerun-if-changed=../../proto/usque/agent/v1/agent.proto");
}
