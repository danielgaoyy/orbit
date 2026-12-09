//! Shared embedded daemon, allowlisted relay, host profile, and fleet mesh test helpers.

use std::collections::HashSet;
use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use orbit_client_core::{
    HostConnectionState, HostRouteMode, HostSessionHandle, SavedHostProfile, connect_direct,
    connect_smart_with_mesh_and_progress,
};
use orbit_daemon::{DaemonRuntime, spawn_embedded_daemon};
use orbit_protocol::{ConnectedHostStatus, MeshMemberSpec, ProviderKind};
use orbit_relay::{RelayConfig, run_relay};
use tokio::task::JoinHandle;

use super::{free_addr, wait_until};

/// Start an in-process allowlisted `orbit-relay` on a free loopback port, returning
/// `(relay_url, listen_addr, join_handle)`.
pub async fn start_allowlisted_relay_with_addr(
    pubkeys: &[String],
) -> (String, SocketAddr, JoinHandle<()>) {
    let relay_addr = free_addr().await;
    let allow: HashSet<String> = pubkeys.iter().cloned().collect();
    let cfg = RelayConfig {
        listen_addr: relay_addr,
        allowed_pubkeys: Arc::new(allow),
        fleet_token: None,
    };
    let handle = tokio::spawn(async move {
        let _ = run_relay(cfg).await;
    });
    tokio::time::sleep(Duration::from_millis(80)).await;
    (format!("ws://{relay_addr}"), relay_addr, handle)
}

/// Start an in-process allowlisted `orbit-relay` on a free loopback port.
pub async fn start_allowlisted_relay(pubkeys: &[String]) -> (String, JoinHandle<()>) {
    let (url, _, handle) = start_allowlisted_relay_with_addr(pubkeys).await;
    (url, handle)
}

/// Start an in-process `orbit-relay` guarded exclusively by a dynamic `fleet_token`.
pub async fn start_fleet_token_relay(fleet_token: &str) -> (String, SocketAddr, JoinHandle<()>) {
    let relay_addr = free_addr().await;
    let cfg = RelayConfig {
        listen_addr: relay_addr,
        allowed_pubkeys: Arc::new(HashSet::new()),
        fleet_token: Some(fleet_token.to_string()),
    };
    let handle = tokio::spawn(async move {
        let _ = run_relay(cfg).await;
    });
    tokio::time::sleep(Duration::from_millis(80)).await;
    (
        format!("ws://{relay_addr}?ft={fleet_token}"),
        relay_addr,
        handle,
    )
}

/// Retry `orbit_client_core::connect_via_relay` briefly until the daemon finishes Relay PoP registration.
pub async fn connect_via_relay_retry(
    relay_url: &str,
    pubkey_b64: &str,
    pairing_secret: &str,
) -> HostSessionHandle {
    let mut last_err = None;
    for _ in 0..40 {
        match orbit_client_core::connect_via_relay(relay_url, pubkey_b64, pairing_secret, None)
            .await
        {
            Ok(sess) => return sess,
            Err(e) => {
                last_err = Some(e);
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        }
    }
    panic!("connect_via_relay_retry({relay_url}) timed out: {last_err:?}");
}

/// Fixture holding a bootstrapped embedded daemon wired outbound to an allowlisted relay.
pub struct RelayDaemonFixture {
    pub daemon_addr: SocketAddr,
    pub runtime: Arc<DaemonRuntime>,
    pub relay_url: String,
    pub relay_handle: JoinHandle<()>,
    pub pubkey_b64: String,
    pub pairing_secret: String,
}

impl RelayDaemonFixture {
    /// Build a pairing QR URI whose direct endpoint is unreachable so clients route via E2EE relay.
    pub fn relay_only_qr_uri(&self) -> String {
        self.runtime
            .build_pairing_offer(
                vec!["ws://127.0.0.1:1/ws".into()],
                Some(self.relay_url.clone()),
            )
            .expect("relay pairing offer")
            .to_qr_uri()
            .expect("relay qr uri")
    }
}

impl Drop for RelayDaemonFixture {
    fn drop(&mut self) {
        self.relay_handle.abort();
    }
}

/// Bootstrap a daemon home directory, start a private allowlisted relay for its pubkey (plus any
/// extra pubkeys), and spawn the embedded daemon attached outbound to that relay.
pub async fn start_relay_with_daemon(home: &Path, extra_pubkeys: &[String]) -> RelayDaemonFixture {
    let pre_rt = DaemonRuntime::bootstrap(home)
        .await
        .expect("bootstrap daemon");
    let pubkey_b64 = pre_rt.keypair.public_key_b64.clone();
    let pairing_secret = pre_rt.pairing_secret.clone();
    drop(pre_rt);

    let mut allow = vec![pubkey_b64.clone()];
    allow.extend_from_slice(extra_pubkeys);
    let (relay_url, relay_handle) = start_allowlisted_relay(&allow).await;

    let (daemon_addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), Some(relay_url.clone()))
        .await
        .expect("spawn embedded daemon");
    tokio::time::sleep(Duration::from_millis(160)).await;

    RelayDaemonFixture {
        daemon_addr,
        runtime,
        relay_url,
        relay_handle,
        pubkey_b64,
        pairing_secret,
    }
}

/// Spawn an embedded daemon and build its direct `orbit://pair/...` QR URI.
pub async fn spawn_daemon_with_uri(
    home: &Path,
    relay_url: Option<String>,
) -> (SocketAddr, Arc<DaemonRuntime>, String) {
    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), relay_url.clone())
        .await
        .expect("spawn embedded daemon");
    let uri = direct_pairing_uri(&rt, addr, relay_url);
    (addr, rt, uri)
}

/// Build a direct `orbit://pair/...` QR URI for a running embedded daemon.
pub fn direct_pairing_uri(
    rt: &DaemonRuntime,
    addr: SocketAddr,
    relay_url: Option<String>,
) -> String {
    rt.build_pairing_offer(vec![format!("ws://{addr}/ws")], relay_url)
        .expect("build pairing offer")
        .to_qr_uri()
        .expect("encode qr uri")
}

/// Connect directly over `/ws` to a running embedded daemon using its current pairing secret.
pub async fn connect_direct_daemon(addr: SocketAddr, rt: &DaemonRuntime) -> HostSessionHandle {
    let secret = rt
        .active_pairing_secret()
        .unwrap_or_else(|| rt.pairing_secret.clone());
    connect_direct(&format!("ws://{addr}/ws"), &secret, None)
        .await
        .expect("connect direct ws")
}

/// Construct a `SavedHostProfile` for direct, relay, or smart-route client connections.
pub fn make_host_profile(
    host_id: &str,
    hostname: &str,
    pubkey_b64: &str,
    direct_endpoints: Vec<String>,
    relay_url: Option<String>,
    secret: &str,
    route_mode: HostRouteMode,
) -> SavedHostProfile {
    SavedHostProfile {
        host_id: host_id.to_string(),
        hostname: hostname.to_string(),
        custom_name: None,
        ssh_alias: None,
        route_mode,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: pubkey_b64.to_string(),
        direct_endpoints,
        relay_url,
        pairing_secret: secret.to_string(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::Disconnected,
    }
}

/// Connect directly to a daemon with an optional scoped `mesh_id`.
pub async fn connect_direct_scoped(
    rt: &Arc<DaemonRuntime>,
    addr: SocketAddr,
    secret: &str,
    mesh_id: Option<&str>,
) -> HostSessionHandle {
    let profile = make_host_profile(
        &rt.host_info.host_id,
        &rt.host_info.hostname,
        &rt.keypair.public_key_b64,
        vec![format!("ws://{addr}/ws")],
        None,
        secret,
        HostRouteMode::DirectOnly,
    );
    connect_smart_with_mesh_and_progress(&profile, &[], None, mesh_id, |_| {})
        .await
        .expect("connect direct scoped")
}

/// Connect to a daemon through an E2EE relay with an optional scoped `mesh_id`, retrying briefly
/// until the daemon's outbound relay tunnel finishes registering.
pub async fn connect_relay_scoped(
    rt: &Arc<DaemonRuntime>,
    relay_url: &str,
    secret: &str,
    mesh_id: Option<&str>,
) -> HostSessionHandle {
    let profile = make_host_profile(
        &rt.host_info.host_id,
        &rt.host_info.hostname,
        &rt.keypair.public_key_b64,
        Vec::new(),
        Some(relay_url.to_string()),
        secret,
        HostRouteMode::RelayOnly,
    );
    let mut last_err = None;
    for _ in 0..40 {
        match connect_smart_with_mesh_and_progress(&profile, &[], None, mesh_id, |_| {}).await {
            Ok(sess) => return sess,
            Err(e) => {
                last_err = Some(e);
                tokio::time::sleep(Duration::from_millis(75)).await;
            }
        }
    }
    panic!("connect_relay_scoped timed out: {last_err:?}");
}

/// Build a direct `MeshMemberSpec` pointing at an embedded daemon.
pub fn member_spec_direct(
    rt: &Arc<DaemonRuntime>,
    addr: SocketAddr,
    label: &str,
    updated_at_ms: i64,
) -> MeshMemberSpec {
    let secret = rt.active_pairing_secret().expect("active pairing secret");
    MeshMemberSpec {
        host_id: rt.host_info.host_id.clone(),
        label: label.to_string(),
        daemon_pubkey_b64: rt.keypair.public_key_b64.clone(),
        direct_endpoints: vec![format!("ws://{addr}/ws")],
        relay_url: None,
        auth_secret: secret,
        token_id: None,
        ssh_alias: None,
        remote_daemon_port: None,
        hostname: Some(rt.host_info.hostname.clone()),
        available_providers: vec![ProviderKind::ClaudeCode],
        updated_at_ms,
    }
}

/// Build a relay-routed `MeshMemberSpec` pointing at an embedded daemon.
pub fn member_spec_relay(
    rt: &Arc<DaemonRuntime>,
    relay_url: &str,
    label: &str,
    updated_at_ms: i64,
) -> MeshMemberSpec {
    let secret = rt.active_pairing_secret().expect("active pairing secret");
    MeshMemberSpec {
        host_id: rt.host_info.host_id.clone(),
        label: label.to_string(),
        daemon_pubkey_b64: rt.keypair.public_key_b64.clone(),
        direct_endpoints: Vec::new(),
        relay_url: Some(relay_url.to_string()),
        auth_secret: secret,
        token_id: None,
        ssh_alias: None,
        remote_daemon_port: None,
        hostname: Some(rt.host_info.hostname.clone()),
        available_providers: vec![ProviderKind::ClaudeCode],
        updated_at_ms,
    }
}

/// Wait for a `HostSessionHandle` broadcast receiver to observe `Disconnected` or channel close.
pub async fn wait_session_disconnected(
    mut rx: tokio::sync::broadcast::Receiver<orbit_client_core::ClientInboundEvent>,
    timeout: Duration,
) -> bool {
    let deadline = tokio::time::Instant::now() + timeout;
    while tokio::time::Instant::now() < deadline {
        match tokio::time::timeout(Duration::from_millis(250), rx.recv()).await {
            Ok(Ok(orbit_client_core::ClientInboundEvent::Disconnected))
            | Ok(Err(tokio::sync::broadcast::error::RecvError::Closed)) => return true,
            _ => continue,
        }
    }
    false
}

/// Pair `dst_rt` onto `src_rt.connected_hosts` via its direct pairing URI and wait until online.
pub async fn add_peer_and_wait_online(
    src_rt: &DaemonRuntime,
    dst_rt: &DaemonRuntime,
    dst_addr: SocketAddr,
    label: &str,
) {
    let uri = direct_pairing_uri(dst_rt, dst_addr, None);
    src_rt
        .connected_hosts
        .add_from_pairing_uri(Some(label.to_string()), &uri)
        .await
        .expect("add peer via pairing uri");
    let dst_id = dst_rt.host_info.host_id.clone();
    let online = wait_until(Duration::from_secs(10), || async {
        src_rt
            .connected_hosts
            .list_summaries()
            .await
            .iter()
            .any(|h| {
                h.host_id.as_deref() == Some(dst_id.as_str())
                    && h.status == ConnectedHostStatus::Online
            })
    })
    .await;
    assert!(online, "peer `{label}` ({dst_id}) must come online in mesh");
}
