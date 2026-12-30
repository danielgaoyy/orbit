//! Ultra-lightweight (`< 5.5MB` RSS) zero-knowledge E2EE Relay for Orbit.
//!
//! Designed to run on a personal AWS devbox or micro-VPS with `--allow-pubkey` admission locking
//! so strangers or open-source users can NEVER consume memory or egress bandwidth on your server.

use std::collections::hash_map::Entry;
use std::collections::{HashMap, HashSet};
use std::fmt;
use std::future::Future;
use std::io::Write;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use axum::{
    Router,
    extract::{
        Path as AxumPath, Query, State,
        ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade, close_code},
    },
    http::{HeaderMap, StatusCode},
    response::IntoResponse,
    routing::get,
};
use futures_util::{FutureExt, SinkExt, StreamExt};
use orbit_crypto::{
    RELAY_POP_MSG_LEN, RelayPopInitiator, SecureChannel, TUNNEL_ATTACH_MAC_LEN,
    TUNNEL_ATTACH_NONCE_LEN, decode_key_32, encode_key_32, verify_tunnel_attach_mac,
};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use tokio::sync::{OwnedSemaphorePermit, RwLock, Semaphore, mpsc, oneshot};
use tracing::{error, info, warn};
use zeroize::Zeroizing;

/// Max WebSocket frame & message size across tunnel/client relay endpoints (48 MiB, safely carrying up to
/// 25 MiB base64/E2EE multimodal payloads without tearing down sessions).
pub const MAX_RELAY_WS_FRAME_BYTES: usize = 48 * 1024 * 1024;
/// Tight WebSocket frame & message cap on `/v1/daemon/control` (carries only 48-byte PoP frames
/// and small encrypted JSON control notifications, preventing unauthenticated memory-amplification DoS).
const MAX_CONTROL_WS_FRAME_BYTES: usize = 64 * 1024;
/// Default timeout for completing the 1-RTT Noise_NK Proof-of-Possession handshake on `/v1/daemon/control`.
pub const DAEMON_POP_TIMEOUT: Duration = Duration::from_secs(5);
/// Bounded timeout for sending a WebSocket Close frame when tearing down rejected/ended sockets.
const DAEMON_CLOSE_TIMEOUT: Duration = Duration::from_secs(2);
/// Hard cap on simultaneous unauthenticated daemon PoP handshakes before shedding load with 503.
pub const MAX_CONCURRENT_CONTROL_POPS: usize = 64;
/// Hard cap on simultaneous unauthenticated `/v1/daemon/tunnel` attach handshakes.
const MAX_CONCURRENT_TUNNEL_ATTACHES: usize = 128;
/// Default bounded queue depth of pending client upgrades per registered daemon before returning 503.
const DEFAULT_DAEMON_ACCEPT_QUEUE_CAP: usize = 32;
/// Bounded outbound control frame queue per daemon (prevents slow control writes from stalling heartbeats).
const CONTROL_OUTBOUND_QUEUE_CAP: usize = 64;
/// Upper bound on flushing a single small control frame to a daemon control WebSocket.
const RELAY_CONTROL_WRITE_TIMEOUT: Duration = Duration::from_secs(5);
/// Shared deadline covering encrypted `open_tunnel` dispatch and daemon `/v1/daemon/tunnel` attachment.
const TUNNEL_ATTACH_TIMEOUT: Duration = Duration::from_secs(10);
/// Body returned by `GET /v1/daemon/probe` on HTTP 200 so clients can confirm an Orbit Relay endpoint.
pub const RELAY_PROBE_OK_BODY: &str = "orbit-relay-ok";
/// Sentinel allowlist entry injected by [`RelayPersistedConfig::load`] when an existing `relay.json`
/// cannot be read or parsed, ensuring legacy callers fail CLOSED instead of opening the relay.
pub const FAIL_CLOSED_CONFIG_SENTINEL: &str = "!orbit-relay-corrupt-config-fail-closed!";
const RELAY_CONTROL_PING_INTERVAL: Duration = Duration::from_secs(20);
const RELAY_CONTROL_DEADLINE: Duration = Duration::from_secs(65);
const HEX_LUT: &[u8; 16] = b"0123456789abcdef";

#[derive(Clone, Serialize, Deserialize)]
pub struct RelayPersistedConfig {
    pub listen_addr: SocketAddr,
    pub allowed_pubkeys: Vec<String>,
    /// Optional shared fleet admission token allowing any host in the user's fleet
    /// to register/connect without pre-registering individual pubkeys.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fleet_token: Option<String>,
}

impl fmt::Debug for RelayPersistedConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RelayPersistedConfig")
            .field("listen_addr", &self.listen_addr)
            .field("allowed_pubkeys", &self.allowed_pubkeys)
            .field(
                "fleet_token",
                &self.fleet_token.as_ref().map(|_| "<redacted>"),
            )
            .finish()
    }
}

impl Default for RelayPersistedConfig {
    fn default() -> Self {
        Self {
            listen_addr: SocketAddr::from(([0, 0, 0, 0], 7878)),
            allowed_pubkeys: Vec::new(),
            fleet_token: None,
        }
    }
}

impl RelayPersistedConfig {
    /// Strictly load `relay.json` from `home_dir`.
    ///
    /// Returns `Ok(None)` **only** when `relay.json` does not exist. Any I/O or JSON parse error
    /// returns `Err(...)` so callers fail closed rather than silently starting an open relay.
    pub fn load_strict(home_dir: &Path) -> anyhow::Result<Option<Self>> {
        let path = home_dir.join("relay.json");
        let raw = match std::fs::read_to_string(&path) {
            Ok(s) => Zeroizing::new(s),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(err) => {
                return Err(anyhow::Error::new(err)
                    .context(format!("failed to read relay config {}", path.display())));
            }
        };
        let cfg: Self = serde_json::from_str(&raw).map_err(|err| {
            anyhow::Error::new(err).context(format!(
                "failed to parse relay config {} (refusing to fail open)",
                path.display()
            ))
        })?;
        Ok(Some(cfg))
    }

    /// Load `relay.json` from `home_dir`. Prefer [`Self::load_strict`] for explicit error handling.
    ///
    /// When `relay.json` does not exist, returns [`Self::default()`]. When `relay.json` exists
    /// but is corrupt or unreadable, logs an error and returns a **fail-closed** configuration
    /// that denies all requests and refuses accidental overwrite on [`Self::save`].
    pub fn load(home_dir: &Path) -> Self {
        match Self::load_strict(home_dir) {
            Ok(Some(cfg)) => cfg,
            Ok(None) => Self::default(),
            Err(err) => {
                error!(
                    path = %home_dir.join("relay.json").display(),
                    error = %err,
                    "Failed to load relay.json; failing CLOSED (denying all requests) instead of falling back to an open relay"
                );
                Self {
                    listen_addr: Self::default().listen_addr,
                    allowed_pubkeys: vec![FAIL_CLOSED_CONFIG_SENTINEL.to_string()],
                    fleet_token: None,
                }
            }
        }
    }

    /// Returns `true` if this configuration was constructed in fail-closed mode after a corrupt read.
    pub fn is_fail_closed(&self) -> bool {
        self.allowed_pubkeys
            .iter()
            .any(|k| k == FAIL_CLOSED_CONFIG_SENTINEL)
    }

    /// Atomically persist `relay.json` with `0o600` mode set at temp-file creation time before
    /// writing any bytes, followed by `sync_all()` and atomic `rename()`.
    pub fn save(&self, home_dir: &Path) -> std::io::Result<()> {
        if self.is_fail_closed() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "refusing to overwrite corrupt relay.json loaded in fail-closed state",
            ));
        }
        #[cfg(windows)]
        relay_acl(home_dir, "registered-orbit-daemon", true)?;
        std::fs::create_dir_all(home_dir)?;
        let path = home_dir.join("relay.json");
        #[cfg(windows)]
        let role = "registered-orbit-relay";
        let tmp_path = home_dir.join(format!(
            "relay.json.tmp.{}.{}",
            std::process::id(),
            &rand_hex_256()[..16]
        ));
        let raw =
            Zeroizing::new(serde_json::to_string_pretty(self).map_err(std::io::Error::other)?);

        let write_result: std::io::Result<()> = (|| {
            let mut opts = std::fs::OpenOptions::new();
            opts.write(true).create_new(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(0o600);
            }
            let mut file = opts.open(&tmp_path)?;
            #[cfg(windows)]
            relay_acl(&tmp_path, role, false)?;
            file.write_all(raw.as_bytes())?;
            file.sync_all()?;
            drop(file);
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&tmp_path, std::fs::Permissions::from_mode(0o600))?;
            }
            std::fs::rename(&tmp_path, &path)?;
            #[cfg(windows)]
            relay_acl(&path, role, false)?;
            Ok(())
        })();

        if write_result.is_err() {
            let _ = std::fs::remove_file(&tmp_path);
        }
        write_result
    }
}

#[derive(Clone)]
pub struct RelayConfig {
    pub listen_addr: SocketAddr,
    /// If non-empty (and no matching `fleet_token` is supplied), ONLY daemons whose `pubkey` is in
    /// this allowlist can register or receive clients.
    pub allowed_pubkeys: Arc<HashSet<String>>,
    /// Optional shared fleet token enabling dynamic zero-config fleet admission.
    pub fleet_token: Option<String>,
}

impl fmt::Debug for RelayConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RelayConfig")
            .field("listen_addr", &self.listen_addr)
            .field("allowed_pubkeys_count", &self.allowed_pubkeys.len())
            .field(
                "fleet_token",
                &self.fleet_token.as_ref().map(|_| "<redacted>"),
            )
            .finish()
    }
}

/// Live-reloadable admission policy checked on new daemon/client connections without severing
/// active E2EE sessions.
#[derive(Clone)]
pub struct RelayAuthPolicy {
    pub allowed_pubkeys: HashSet<String>,
    pub fleet_token: Option<Zeroizing<String>>,
    pub fail_closed: bool,
}

impl fmt::Debug for RelayAuthPolicy {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RelayAuthPolicy")
            .field("allowed_pubkeys_count", &self.allowed_pubkeys.len())
            .field(
                "fleet_token",
                &self.fleet_token.as_ref().map(|_| "<redacted>"),
            )
            .field("fail_closed", &self.fail_closed)
            .finish()
    }
}

impl RelayAuthPolicy {
    pub fn from_parts(allowed_pubkeys: HashSet<String>, fleet_token: Option<String>) -> Self {
        let fail_closed = allowed_pubkeys.contains(FAIL_CLOSED_CONFIG_SENTINEL);
        let clean_keys: HashSet<String> = allowed_pubkeys
            .into_iter()
            .filter(|k| !k.trim().is_empty() && k != FAIL_CLOSED_CONFIG_SENTINEL)
            .collect();
        let clean_token = fleet_token
            .map(|t| t.trim().to_string())
            .filter(|t| !t.is_empty())
            .map(Zeroizing::new);
        Self {
            allowed_pubkeys: clean_keys,
            fleet_token: clean_token,
            fail_closed,
        }
    }

    pub fn from_persisted(cfg: &RelayPersistedConfig) -> Self {
        Self::from_parts(
            cfg.allowed_pubkeys.iter().cloned().collect(),
            cfg.fleet_token.clone(),
        )
    }

    pub fn is_authorized(
        &self,
        pubkey: &str,
        headers: &HeaderMap,
        query_token: Option<&str>,
    ) -> bool {
        if self.fail_closed {
            return false;
        }
        if self.allowed_pubkeys.is_empty() && self.fleet_token.is_none() {
            return true;
        }
        if self.allowed_pubkeys.contains(pubkey) {
            return true;
        }
        if let Some(expected) = self.fleet_token.as_deref()
            && let Some(candidate) = extract_bearer_token(headers).or(query_token)
        {
            return orbit_crypto::constant_time_eq(expected.as_bytes(), candidate.as_bytes());
        }
        false
    }
}

/// Thread-safe handle to the active [`RelayAuthPolicy`], supporting live updates and `SIGHUP` reloads.
#[derive(Clone)]
pub struct RelayPolicyHandle {
    inner: Arc<RwLock<RelayAuthPolicy>>,
}

impl RelayPolicyHandle {
    pub fn new(policy: RelayAuthPolicy) -> Self {
        Self {
            inner: Arc::new(RwLock::new(policy)),
        }
    }

    pub fn from_config(config: &RelayConfig) -> Self {
        Self::new(RelayAuthPolicy::from_parts(
            (*config.allowed_pubkeys).clone(),
            config.fleet_token.clone(),
        ))
    }

    /// Atomically replace the active auth policy without dropping existing sessions.
    pub async fn update(&self, policy: RelayAuthPolicy) {
        *self.inner.write().await = policy;
    }

    /// Snapshot the currently active auth policy.
    pub async fn snapshot(&self) -> RelayAuthPolicy {
        self.inner.read().await.clone()
    }

    /// Strictly reload `relay.json` from `home_dir` and atomically apply the new policy.
    ///
    /// - Returns `Ok(true)` if `relay.json` existed, parsed cleanly, and updated the policy.
    /// - Returns `Ok(false)` if `relay.json` does not exist (active policy unchanged).
    /// - Returns `Err(...)` if `relay.json` is corrupt/unreadable, keeping the previous valid
    ///   in-memory policy intact rather than disrupting active service or failing open.
    pub async fn reload_from_home(&self, home_dir: &Path) -> anyhow::Result<bool> {
        let Some(cfg) = RelayPersistedConfig::load_strict(home_dir)? else {
            return Ok(false);
        };
        let next = RelayAuthPolicy::from_persisted(&cfg);
        let allowlist_count = next.allowed_pubkeys.len();
        let has_fleet_token = next.fleet_token.is_some();
        self.update(next).await;
        info!(
            allowlist_count,
            has_fleet_token,
            path = %home_dir.join("relay.json").display(),
            "Live-reloaded Orbit Relay auth policy"
        );
        Ok(true)
    }
}

struct RegisteredHost {
    /// Monotonic connection identifier preventing a stale control loop exit from evicting a newer registration.
    conn_id: u64,
    /// Bounded channel transferring upgraded client WebSockets directly to the Daemon control task.
    accept_tx: mpsc::Sender<WebSocket>,
}

struct WaitingTunnel {
    /// Public key of the host daemon that owns this pending tunnel slot.
    expected_pubkey: String,
    /// Per-tunnel 32-byte CSPRNG attach secret sent over the encrypted control channel.
    attach_secret: Zeroizing<[u8; 32]>,
    /// Shared deadline bounding tunnel attachment & authentication.
    deadline: tokio::time::Instant,
    tx: oneshot::Sender<WebSocket>,
}

const REJECTION_LOG_WINDOW: Duration = Duration::from_secs(60);

#[derive(Debug, Clone, Copy)]
#[repr(usize)]
enum RejectionLogKind {
    Unauthorized = 0,
    NonCanonicalPubkey = 1,
    InvalidPubkey = 2,
    PopLimitReached = 3,
}

#[derive(Default)]
struct RejectionSlot {
    last_logged: Option<std::time::Instant>,
    suppressed: u64,
}

/// Fixed-size per-reason warning rate limiter (zero per-pubkey/per-IP allocation) so sustained
/// unauthorized probes or malformed handshakes cannot flood `relay.log` while preserving the first
/// warning in every 60-second window plus exact suppressed counts per distinct reason.
struct RejectionLogRateLimiter {
    slots: std::sync::Mutex<[RejectionSlot; 4]>,
    window: Duration,
}

impl RejectionLogRateLimiter {
    fn new(window: Duration) -> Self {
        Self {
            slots: std::sync::Mutex::new(std::array::from_fn(|_| RejectionSlot::default())),
            window,
        }
    }

    /// Returns `Some(suppressed_since_last_log)` when a warning should be emitted now, or `None`
    /// when suppressed within the active window.
    fn should_log(&self, kind: RejectionLogKind, now: std::time::Instant) -> Option<u64> {
        let Ok(mut guard) = self.slots.lock() else {
            return Some(0);
        };
        let slot = &mut guard[kind as usize];
        let emit = slot
            .last_logged
            .is_none_or(|ts| now.saturating_duration_since(ts) >= self.window);
        if emit {
            let suppressed = std::mem::take(&mut slot.suppressed);
            slot.last_logged = Some(now);
            Some(suppressed)
        } else {
            slot.suppressed = slot.suppressed.saturating_add(1);
            None
        }
    }
}

#[derive(Clone)]
struct RelayState {
    policy: RelayPolicyHandle,
    hosts: Arc<RwLock<HashMap<String, RegisteredHost>>>,
    waiting_tunnels: Arc<RwLock<HashMap<String, WaitingTunnel>>>,
    next_conn_id: Arc<AtomicU64>,
    pop_semaphore: Arc<Semaphore>,
    attach_semaphore: Arc<Semaphore>,
    pop_timeout: Duration,
    tunnel_timeout: Duration,
    accept_queue_cap: usize,
    rejection_log_limiter: Arc<RejectionLogRateLimiter>,
}

impl RelayState {
    fn new(
        policy: RelayPolicyHandle,
        pop_timeout: Duration,
        max_concurrent_pops: usize,
        tunnel_timeout: Duration,
    ) -> Self {
        Self {
            policy,
            hosts: Arc::new(RwLock::new(HashMap::new())),
            waiting_tunnels: Arc::new(RwLock::new(HashMap::new())),
            next_conn_id: Arc::new(AtomicU64::new(0)),
            pop_semaphore: Arc::new(Semaphore::new(max_concurrent_pops)),
            attach_semaphore: Arc::new(Semaphore::new(MAX_CONCURRENT_TUNNEL_ATTACHES)),
            pop_timeout,
            tunnel_timeout,
            accept_queue_cap: DEFAULT_DAEMON_ACCEPT_QUEUE_CAP,
            rejection_log_limiter: Arc::new(RejectionLogRateLimiter::new(REJECTION_LOG_WINDOW)),
        }
    }
}

struct AbortOnDrop(tokio::task::JoinHandle<()>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

fn default_orbit_home() -> Option<PathBuf> {
    if let Some(explicit) = std::env::var_os("ORBIT_HOME").filter(|v| !v.is_empty()) {
        return Some(PathBuf::from(explicit));
    }
    std::env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .or_else(|| std::env::var_os("USERPROFILE").filter(|v| !v.is_empty()))
        .map(|h| PathBuf::from(h).join(".orbit"))
}

#[cfg(unix)]
fn spawn_sighup_reloader(policy: RelayPolicyHandle, home_dir: PathBuf) -> Option<AbortOnDrop> {
    match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::hangup()) {
        Ok(mut sig) => Some(AbortOnDrop(tokio::spawn(async move {
            while sig.recv().await.is_some() {
                if let Err(err) = policy.reload_from_home(&home_dir).await {
                    warn!(
                        error = %err,
                        path = %home_dir.join("relay.json").display(),
                        "SIGHUP relay policy reload failed; keeping previous active policy"
                    );
                }
            }
        }))),
        Err(err) => {
            warn!(error = %err, "Failed to register SIGHUP reload handler");
            None
        }
    }
}

#[cfg(not(unix))]
fn spawn_sighup_reloader(_policy: RelayPolicyHandle, _home_dir: PathBuf) -> Option<AbortOnDrop> {
    None
}

async fn shutdown_signal() {
    let ctrl_c = async {
        if let Err(err) = tokio::signal::ctrl_c().await {
            warn!(error = %err, "Failed to install Ctrl+C shutdown handler");
            std::future::pending::<()>().await;
        }
    };

    #[cfg(unix)]
    let terminate = async {
        match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            Ok(mut sig) => {
                sig.recv().await;
            }
            Err(err) => {
                warn!(error = %err, "Failed to install SIGTERM shutdown handler");
                std::future::pending::<()>().await;
            }
        }
    };

    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        _ = ctrl_c => {
            info!("Received SIGINT, initiating graceful shutdown of Orbit Relay");
        }
        _ = terminate => {
            info!("Received SIGTERM, initiating graceful shutdown of Orbit Relay");
        }
    }
}

#[derive(Deserialize)]
struct HostRegisterQuery {
    pubkey: String,
    #[serde(default)]
    token: Option<String>,
}

#[derive(Deserialize)]
struct TunnelAttachQuery {
    tunnel_id: String,
    pubkey: String,
    #[serde(default)]
    token: Option<String>,
}

#[derive(Deserialize, Default)]
struct ClientConnectQuery {
    #[serde(default)]
    token: Option<String>,
}

fn build_relay_router(state: RelayState) -> Router {
    // Non-secret, per-process correlation tag. A tunnel must lead back to this exact
    // listener before the supervisor can advertise it. Never use it as authorization.
    let instance = rand_hex_256();
    Router::new()
        .route(
            "/healthz",
            get(move || {
                let tag = instance.clone();
                async move {
                    (
                        [
                            ("x-orbit-instance", tag),
                            ("cache-control", "no-store".to_string()),
                        ],
                        "ok",
                    )
                }
            }),
        )
        .route("/v1/daemon/probe", get(http_daemon_probe))
        .route("/v1/daemon/control", get(ws_daemon_control))
        .route("/v1/daemon/tunnel", get(ws_daemon_tunnel))
        .route("/v1/client/{pubkey}", get(ws_client_connect))
        .with_state(state)
}

pub async fn run_relay(config: RelayConfig) -> anyhow::Result<()> {
    run_relay_with_web(config, None).await
}

pub async fn run_relay_with_web(config: RelayConfig, web: Option<Router>) -> anyhow::Result<()> {
    run_relay_with_options(config, web, default_orbit_home(), shutdown_signal()).await
}

/// Run the Orbit Relay server with an optional custom reload home directory (used for Unix
/// `SIGHUP` live policy reloads) and an explicit graceful shutdown trigger.
pub async fn run_relay_with_options<F>(
    config: RelayConfig,
    web: Option<Router>,
    reload_home_dir: Option<PathBuf>,
    shutdown: F,
) -> anyhow::Result<()>
where
    F: Future<Output = ()> + Send + 'static,
{
    let policy = RelayPolicyHandle::from_config(&config);
    let listener = tokio::net::TcpListener::bind(config.listen_addr).await?;
    serve_relay_with_shutdown(listener, policy, web, reload_home_dir, shutdown).await
}

/// Serve Orbit Relay on an already-bound [`tokio::net::TcpListener`] with a live-reloadable
/// [`RelayPolicyHandle`] and graceful shutdown future.
pub async fn serve_relay_with_shutdown<F>(
    listener: tokio::net::TcpListener,
    policy: RelayPolicyHandle,
    web: Option<Router>,
    reload_home_dir: Option<PathBuf>,
    shutdown: F,
) -> anyhow::Result<()>
where
    F: Future<Output = ()> + Send + 'static,
{
    let snap = policy.snapshot().await;
    let _sighup_guard = reload_home_dir.and_then(|dir| spawn_sighup_reloader(policy.clone(), dir));
    let state = RelayState::new(
        policy,
        DAEMON_POP_TIMEOUT,
        MAX_CONCURRENT_CONTROL_POPS,
        TUNNEL_ATTACH_TIMEOUT,
    );
    let app = build_relay_router(state);
    let app = match web {
        Some(routes) => app.merge(routes),
        None => app,
    };

    let bound_addr = listener.local_addr()?;
    info!(
        addr = %bound_addr,
        allowlist_count = snap.allowed_pubkeys.len(),
        has_fleet_token = snap.fleet_token.is_some(),
        fail_closed = snap.fail_closed,
        "Orbit Zero-Knowledge Relay listening"
    );
    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown)
        .await?;
    Ok(())
}

fn extract_bearer_token(headers: &HeaderMap) -> Option<&str> {
    let raw = headers
        .get(axum::http::header::AUTHORIZATION)?
        .to_str()
        .ok()?
        .trim();
    raw.strip_prefix("Bearer ")
        .or_else(|| raw.strip_prefix("bearer "))
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

async fn is_request_authorized(
    state: &RelayState,
    pubkey: &str,
    headers: &HeaderMap,
    query_token: Option<&str>,
) -> bool {
    let policy = state.policy.inner.read().await;
    policy.is_authorized(pubkey, headers, query_token)
}

/// Pure read-only preflight probe for CLI onboarding (`orbit use-relay`).
/// Never opens a control socket or mutates `state.hosts`, so live daemons are never displaced.
async fn http_daemon_probe(
    headers: HeaderMap,
    Query(q): Query<HostRegisterQuery>,
    State(state): State<RelayState>,
) -> impl IntoResponse {
    if !is_request_authorized(&state, &q.pubkey, &headers, q.token.as_deref()).await {
        return (StatusCode::FORBIDDEN, "forbidden");
    }
    if q.pubkey.trim() != q.pubkey || decode_key_32(&q.pubkey).is_err() {
        return (StatusCode::BAD_REQUEST, "invalid pubkey");
    }
    (StatusCode::OK, RELAY_PROBE_OK_BODY)
}

async fn ws_daemon_control(
    ws: WebSocketUpgrade,
    headers: HeaderMap,
    Query(q): Query<HostRegisterQuery>,
    State(state): State<RelayState>,
) -> impl IntoResponse {
    let now = std::time::Instant::now();
    if !is_request_authorized(&state, &q.pubkey, &headers, q.token.as_deref()).await {
        if let Some(suppressed) = state
            .rejection_log_limiter
            .should_log(RejectionLogKind::Unauthorized, now)
        {
            warn!(
                pubkey = %q.pubkey,
                suppressed,
                "Rejected unauthorized daemon registration"
            );
        }
        return StatusCode::FORBIDDEN.into_response();
    }
    if q.pubkey.trim() != q.pubkey {
        if let Some(suppressed) = state
            .rejection_log_limiter
            .should_log(RejectionLogKind::NonCanonicalPubkey, now)
        {
            warn!(
                suppressed,
                "Rejected daemon registration with non-canonical pubkey whitespace"
            );
        }
        return StatusCode::BAD_REQUEST.into_response();
    }
    let Ok(pubkey_bytes) = decode_key_32(&q.pubkey) else {
        if let Some(suppressed) = state
            .rejection_log_limiter
            .should_log(RejectionLogKind::InvalidPubkey, now)
        {
            warn!(
                pubkey = %q.pubkey,
                suppressed,
                "Rejected daemon registration with invalid X25519 pubkey"
            );
        }
        return StatusCode::BAD_REQUEST.into_response();
    };
    let Ok(pop_permit) = Arc::clone(&state.pop_semaphore).try_acquire_owned() else {
        if let Some(suppressed) = state
            .rejection_log_limiter
            .should_log(RejectionLogKind::PopLimitReached, now)
        {
            warn!(
                pubkey = %q.pubkey,
                suppressed,
                "Rejected daemon control connection: concurrent PoP handshake limit reached"
            );
        }
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    };
    ws.max_frame_size(MAX_CONTROL_WS_FRAME_BYTES)
        .max_message_size(MAX_CONTROL_WS_FRAME_BYTES)
        .on_upgrade(move |socket| {
            handle_daemon_control(socket, q.pubkey, pubkey_bytes, state, pop_permit)
        })
}

async fn close_socket_bounded(socket: &mut WebSocket, code: u16, reason: &'static str) {
    let _ = tokio::time::timeout(DAEMON_CLOSE_TIMEOUT, async {
        let _ = socket
            .send(Message::Close(Some(CloseFrame {
                code,
                reason: reason.into(),
            })))
            .await;
        let _ = SinkExt::close(socket).await;
    })
    .await;
}

async fn perform_daemon_pop(
    socket: &mut WebSocket,
    pubkey_bytes: &[u8; 32],
    timeout: Duration,
) -> Result<SecureChannel, &'static str> {
    let (initiator, msg1) =
        RelayPopInitiator::new(pubkey_bytes).map_err(|_| "failed to construct PoP challenge")?;

    tokio::time::timeout(timeout, socket.send(Message::Binary(msg1.into())))
        .await
        .map_err(|_| "timed out sending PoP challenge")?
        .map_err(|_| "failed sending PoP challenge")?;

    let msg2 = tokio::time::timeout(timeout, async {
        while let Some(frame) = socket.recv().await {
            match frame {
                Ok(Message::Binary(b)) => return Ok(b),
                Ok(Message::Ping(p)) => {
                    if socket.send(Message::Pong(p)).await.is_err() {
                        return Err("failed replying pong during PoP");
                    }
                }
                Ok(Message::Pong(_)) => {}
                Ok(Message::Close(_)) => return Err("peer closed before PoP response"),
                Ok(Message::Text(_)) => return Err("unexpected text frame during PoP"),
                Err(_) => return Err("websocket error during PoP"),
            }
        }
        Err("socket closed before PoP response")
    })
    .await
    .map_err(|_| "timed out waiting for PoP response")??;

    if msg2.len() != RELAY_POP_MSG_LEN {
        return Err("invalid PoP response length");
    }

    initiator
        .finalize(&msg2)
        .map_err(|_| "cryptographic PoP verification failed")
}

async fn handle_daemon_control(
    mut socket: WebSocket,
    pubkey: String,
    pubkey_bytes: [u8; 32],
    state: RelayState,
    pop_permit: OwnedSemaphorePermit,
) {
    let mut control_chan =
        match perform_daemon_pop(&mut socket, &pubkey_bytes, state.pop_timeout).await {
            Ok(chan) => {
                // Release unauthenticated PoP handshake concurrency slot immediately once authenticated.
                drop(pop_permit);
                chan
            }
            Err(reason) => {
                // Drop permit BEFORE bounded close so slow attackers cannot pin semaphore slots.
                drop(pop_permit);
                warn!(
                    pubkey = %pubkey,
                    reason = %reason,
                    "Rejected daemon control socket: Proof-of-Possession failed"
                );
                close_socket_bounded(&mut socket, close_code::POLICY, reason).await;
                return;
            }
        };

    let my_conn_id = state.next_conn_id.fetch_add(1, Ordering::Relaxed) + 1;
    let (accept_tx, mut accept_rx) = mpsc::channel::<WebSocket>(state.accept_queue_cap);
    state.hosts.write().await.insert(
        pubkey.clone(),
        RegisteredHost {
            conn_id: my_conn_id,
            accept_tx,
        },
    );
    info!(
        pubkey = %pubkey,
        conn_id = my_conn_id,
        "Host daemon authenticated (PoP) and registered on relay"
    );

    let write_timeout = state.tunnel_timeout.min(RELAY_CONTROL_WRITE_TIMEOUT);
    let registered_ack = serde_json::json!({ "op": "registered" }).to_string();
    let ack_sent = match control_chan.seal_record(registered_ack.as_bytes()) {
        Ok(ct) => tokio::time::timeout(write_timeout, socket.send(Message::Binary(ct.into())))
            .await
            .is_ok_and(|res| res.is_ok()),
        Err(_) => false,
    };

    if ack_sent {
        let (mut ctrl_sink, mut ctrl_stream) = socket.split();
        let (ctrl_out_tx, mut ctrl_out_rx) = mpsc::channel::<Message>(CONTROL_OUTBOUND_QUEUE_CAP);
        let mut writer_handle = tokio::spawn(async move {
            while let Some(msg) = ctrl_out_rx.recv().await {
                if !tokio::time::timeout(write_timeout, ctrl_sink.send(msg))
                    .await
                    .is_ok_and(|res| res.is_ok())
                {
                    break;
                }
            }
            let _ = tokio::time::timeout(DAEMON_CLOSE_TIMEOUT, ctrl_sink.close()).await;
        });

        let mut ping_interval = tokio::time::interval(RELAY_CONTROL_PING_INTERVAL);
        ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        ping_interval.tick().await;
        let mut last_seen = tokio::time::Instant::now();

        loop {
            tokio::select! {
                _ = &mut writer_handle => {
                    break;
                }
                _ = ping_interval.tick() => {
                    if last_seen.elapsed() > RELAY_CONTROL_DEADLINE {
                        warn!(
                            pubkey = %pubkey,
                            conn_id = my_conn_id,
                            "Daemon relay control heartbeat timed out"
                        );
                        break;
                    }
                    if matches!(
                        ctrl_out_tx.try_send(Message::Ping(b"hb".to_vec().into())),
                        Err(mpsc::error::TrySendError::Closed(_))
                    ) {
                        break;
                    }
                }
                maybe_client = accept_rx.recv() => {
                    let Some(mut client_ws) = maybe_client else { break; };
                    // Reserve outbound control slot BEFORE sealing so a full queue never
                    // advances the Noise transport nonce without transmitting the frame.
                    let write_permit = match ctrl_out_tx.try_reserve() {
                        Ok(permit) => permit,
                        Err(mpsc::error::TrySendError::Full(_)) => {
                            warn!(
                                pubkey = %pubkey,
                                conn_id = my_conn_id,
                                "Daemon control outbound queue full; shedding incoming client tunnel"
                            );
                            tokio::spawn(async move {
                                close_socket_bounded(
                                    &mut client_ws,
                                    close_code::AGAIN,
                                    "daemon control queue busy",
                                )
                                .await;
                            });
                            continue;
                        }
                        Err(mpsc::error::TrySendError::Closed(_)) => {
                            tokio::spawn(async move {
                                close_socket_bounded(
                                    &mut client_ws,
                                    close_code::AWAY,
                                    "daemon disconnected",
                                )
                                .await;
                            });
                            break;
                        }
                    };

                    let tunnel_id = generate_tunnel_id();
                    let mut attach_secret = Zeroizing::new([0u8; 32]);
                    rand::rng().fill_bytes(&mut *attach_secret);
                    let attach_secret_b64 = encode_key_32(&attach_secret);
                    let deadline = tokio::time::Instant::now() + state.tunnel_timeout;

                    let (tun_tx, tun_rx) = oneshot::channel::<WebSocket>();
                    state.waiting_tunnels.write().await.insert(
                        tunnel_id.clone(),
                        WaitingTunnel {
                            expected_pubkey: pubkey.clone(),
                            attach_secret,
                            deadline,
                            tx: tun_tx,
                        },
                    );

                    let notify = Zeroizing::new(
                        serde_json::json!({
                            "op": "open_tunnel",
                            "tunnel_id": tunnel_id,
                            "attach_secret": attach_secret_b64,
                        })
                        .to_string(),
                    );
                    let Ok(ct) = control_chan.seal_record(notify.as_bytes()) else {
                        state.waiting_tunnels.write().await.remove(&tunnel_id);
                        tokio::spawn(async move {
                            close_socket_bounded(
                                &mut client_ws,
                                close_code::ERROR,
                                "control encryption failure",
                            )
                            .await;
                        });
                        break;
                    };

                    // Non-blocking send off the control select! loop so slow writes cannot
                    // stall heartbeats or control frame reads.
                    write_permit.send(Message::Binary(ct.into()));

                    let waiting_tunnels = state.waiting_tunnels.clone();
                    let tid_cleanup = tunnel_id;
                    tokio::spawn(async move {
                        if let Ok(Ok(daemon_ws)) =
                            tokio::time::timeout_at(deadline, tun_rx).await
                        {
                            bridge_ciphertext_streams(client_ws, daemon_ws).await;
                        } else {
                            waiting_tunnels.write().await.remove(&tid_cleanup);
                            close_socket_bounded(
                                &mut client_ws,
                                close_code::NORMAL,
                                "tunnel attach timeout",
                            )
                            .await;
                        }
                    });
                }
                msg = ctrl_stream.next() => {
                    match msg {
                        Some(Ok(Message::Ping(p))) => {
                            last_seen = tokio::time::Instant::now();
                            if matches!(
                                ctrl_out_tx.try_send(Message::Pong(p)),
                                Err(mpsc::error::TrySendError::Closed(_))
                            ) {
                                break;
                            }
                        }
                        Some(Ok(Message::Close(_))) | Some(Err(_)) | None => break,
                        Some(Ok(_)) => {
                            last_seen = tokio::time::Instant::now();
                        }
                    }
                }
            }
        }
        drop(ctrl_out_tx);
    }

    let removed = {
        let mut hosts = state.hosts.write().await;
        if hosts
            .get(&pubkey)
            .is_some_and(|entry| entry.conn_id == my_conn_id)
        {
            hosts.remove(&pubkey);
            true
        } else {
            false
        }
    };
    if removed {
        info!(pubkey = %pubkey, conn_id = my_conn_id, "Host daemon disconnected from relay");
    } else {
        info!(
            pubkey = %pubkey,
            conn_id = my_conn_id,
            "Stale host daemon control connection closed (newer registration remains active)"
        );
    }
}

async fn authenticate_tunnel_attach(
    socket: &mut WebSocket,
    tunnel_id: &str,
    attach_secret: &[u8; 32],
    deadline: tokio::time::Instant,
) -> Result<(), &'static str> {
    let mut nonce = [0u8; TUNNEL_ATTACH_NONCE_LEN];
    rand::rng().fill_bytes(&mut nonce);

    tokio::time::timeout_at(
        deadline,
        socket.send(Message::Binary(nonce.to_vec().into())),
    )
    .await
    .map_err(|_| "timed out sending tunnel attach nonce")?
    .map_err(|_| "failed sending tunnel attach nonce")?;

    let mac_bytes = tokio::time::timeout_at(deadline, async {
        while let Some(frame) = socket.recv().await {
            match frame {
                Ok(Message::Binary(b)) => return Ok(b),
                Ok(Message::Ping(p)) => {
                    if socket.send(Message::Pong(p)).await.is_err() {
                        return Err("failed replying pong during tunnel attach");
                    }
                }
                Ok(Message::Pong(_)) => {}
                Ok(Message::Close(_)) => return Err("peer closed before tunnel attach MAC"),
                Ok(Message::Text(_)) => return Err("unexpected text frame during tunnel attach"),
                Err(_) => return Err("websocket error during tunnel attach"),
            }
        }
        Err("socket closed before tunnel attach MAC")
    })
    .await
    .map_err(|_| "timed out waiting for tunnel attach MAC")??;

    if mac_bytes.len() != TUNNEL_ATTACH_MAC_LEN {
        return Err("invalid tunnel attach MAC length");
    }
    if !verify_tunnel_attach_mac(attach_secret, &nonce, tunnel_id, &mac_bytes) {
        return Err("tunnel attach HMAC verification failed");
    }
    Ok(())
}

async fn ws_daemon_tunnel(
    ws: WebSocketUpgrade,
    headers: HeaderMap,
    Query(q): Query<TunnelAttachQuery>,
    State(state): State<RelayState>,
) -> impl IntoResponse {
    if !is_request_authorized(&state, &q.pubkey, &headers, q.token.as_deref()).await {
        return StatusCode::FORBIDDEN.into_response();
    }
    let (attach_secret, deadline) = {
        let waiting = state.waiting_tunnels.read().await;
        match waiting.get(&q.tunnel_id) {
            None => return StatusCode::NOT_FOUND.into_response(),
            Some(entry) if entry.expected_pubkey != q.pubkey => {
                warn!(
                    tunnel_id = %q.tunnel_id,
                    claimed_pubkey = %q.pubkey,
                    "Rejected daemon tunnel attach with mismatched pubkey"
                );
                return StatusCode::FORBIDDEN.into_response();
            }
            Some(entry) if tokio::time::Instant::now() >= entry.deadline => {
                return StatusCode::NOT_FOUND.into_response();
            }
            Some(entry) => (Zeroizing::new(*entry.attach_secret), entry.deadline),
        }
    };
    let Ok(attach_permit) = Arc::clone(&state.attach_semaphore).try_acquire_owned() else {
        warn!(
            tunnel_id = %q.tunnel_id,
            "Rejected daemon tunnel attach: concurrent attach limit reached"
        );
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    };
    ws.max_frame_size(MAX_RELAY_WS_FRAME_BYTES)
        .max_message_size(MAX_RELAY_WS_FRAME_BYTES)
        .on_upgrade(move |mut socket| async move {
            let auth_res =
                authenticate_tunnel_attach(&mut socket, &q.tunnel_id, &attach_secret, deadline)
                    .await;
            drop(attach_permit);
            if let Err(reason) = auth_res {
                warn!(
                    tunnel_id = %q.tunnel_id,
                    pubkey = %q.pubkey,
                    reason = %reason,
                    "Rejected unauthenticated daemon tunnel attach without consuming slot"
                );
                close_socket_bounded(&mut socket, close_code::POLICY, reason).await;
                return;
            }

            let tun_tx = {
                let mut waiting = state.waiting_tunnels.write().await;
                match waiting.entry(q.tunnel_id.clone()) {
                    Entry::Occupied(entry) if entry.get().expected_pubkey == q.pubkey => {
                        Some(entry.remove().tx)
                    }
                    _ => None,
                }
            };
            if let Some(tx) = tun_tx {
                let _ = tx.send(socket);
            } else {
                close_socket_bounded(&mut socket, close_code::NORMAL, "tunnel slot expired").await;
            }
        })
}

async fn ws_client_connect(
    ws: WebSocketUpgrade,
    headers: HeaderMap,
    AxumPath(pubkey): AxumPath<String>,
    Query(q): Query<ClientConnectQuery>,
    State(state): State<RelayState>,
) -> impl IntoResponse {
    if !is_request_authorized(&state, &pubkey, &headers, q.token.as_deref()).await {
        return StatusCode::FORBIDDEN.into_response();
    }
    let accept_tx = state
        .hosts
        .read()
        .await
        .get(&pubkey)
        .map(|h| h.accept_tx.clone());
    let Some(accept_tx) = accept_tx else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    let permit = match accept_tx.try_reserve_owned() {
        Ok(permit) => permit,
        Err(mpsc::error::TrySendError::Full(_)) => {
            warn!(
                pubkey = %pubkey,
                "Rejected client connect: daemon accept queue full"
            );
            return StatusCode::SERVICE_UNAVAILABLE.into_response();
        }
        Err(mpsc::error::TrySendError::Closed(_)) => {
            return StatusCode::BAD_GATEWAY.into_response();
        }
    };

    ws.max_frame_size(MAX_RELAY_WS_FRAME_BYTES)
        .max_message_size(MAX_RELAY_WS_FRAME_BYTES)
        .on_upgrade(move |client_ws| async move {
            permit.send(client_ws);
        })
}

async fn pump_ws_batched(
    stream: &mut futures_util::stream::SplitStream<WebSocket>,
    sink: &mut futures_util::stream::SplitSink<WebSocket, Message>,
) {
    const MAX_BATCH_FRAMES: usize = 32;
    while let Some(Ok(first)) = stream.next().await {
        let mut saw_close = matches!(first, Message::Close(_));
        if sink.feed(first).await.is_err() {
            break;
        }
        if !saw_close {
            for _ in 1..MAX_BATCH_FRAMES {
                let Some(next_item) = stream.next().now_or_never() else {
                    break;
                };
                match next_item {
                    Some(Ok(msg)) => {
                        let is_close = matches!(msg, Message::Close(_));
                        if sink.feed(msg).await.is_err() {
                            return;
                        }
                        if is_close {
                            saw_close = true;
                            break;
                        }
                    }
                    Some(Err(_)) | None => {
                        let _ = sink.flush().await;
                        return;
                    }
                }
            }
        }
        if sink.flush().await.is_err() || saw_close {
            break;
        }
    }
}

async fn bridge_ciphertext_streams(client_ws: WebSocket, daemon_ws: WebSocket) {
    let (mut c_sink, mut c_stream) = client_ws.split();
    let (mut d_sink, mut d_stream) = daemon_ws.split();

    {
        let c_to_d = pump_ws_batched(&mut c_stream, &mut d_sink);
        let d_to_c = pump_ws_batched(&mut d_stream, &mut c_sink);
        tokio::select! {
            _ = c_to_d => {}
            _ = d_to_c => {}
        }
    }

    let _ = tokio::join!(
        tokio::time::timeout(DAEMON_CLOSE_TIMEOUT, c_sink.close()),
        tokio::time::timeout(DAEMON_CLOSE_TIMEOUT, d_sink.close()),
    );
}

/// Generate a 256-bit CSPRNG tunnel identifier (`tun_<64 lowercase hex chars>`).
fn generate_tunnel_id() -> String {
    format!("tun_{}", rand_hex_256())
}

fn rand_hex_256() -> String {
    let mut bytes = [0u8; 32];
    rand::rng().fill_bytes(&mut bytes);
    let mut out = String::with_capacity(64);
    for b in bytes {
        out.push(HEX_LUT[(b >> 4) as usize] as char);
        out.push(HEX_LUT[(b & 0x0f) as usize] as char);
    }
    out
}

#[cfg(windows)]
fn relay_acl(path: &Path, role: &str, directory: bool) -> std::io::Result<()> {
    use std::{
        io,
        os::windows::{fs::MetadataExt, process::CommandExt},
    };
    let path = std::path::absolute(path)?;
    for part in path.ancestors().collect::<Vec<_>>().into_iter().rev() {
        match part.symlink_metadata() {
            Err(e) if directory && e.kind() == io::ErrorKind::NotFound => {
                std::fs::create_dir(part)?
            }
            result => {
                result?;
            }
        }
        if part.symlink_metadata()?.file_attributes() & 0x400 != 0 {
            return Err(io::Error::other("unsafe relay path"));
        }
    }
    let root = std::env::var_os("SystemRoot")
        .map(std::path::PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or_else(|| io::Error::other("missing SystemRoot"))?;
    let out =
        std::process::Command::new(root.join(r"System32\WindowsPowerShell\v1.0\powershell.exe"))
            .creation_flags(0x08000000)
            .env(
                "PSModulePath",
                root.join(r"System32\WindowsPowerShell\v1.0\Modules"),
            )
            .env_remove("ORBIT_ACL_PATHS_B64")
            .env("ORBIT_ACL_PATH", path)
            .env("ORBIT_ACL_SERVICE", role)
            .args([
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                include_str!("../../orbit-shim/src/private_acl.ps1"),
            ])
            .output()?;
    if !out.status.success() {
        return Err(io::Error::other(
            String::from_utf8_lossy(&out.stderr).into_owned(),
        ));
    }
    Ok(())
}

#[cfg(windows)]
#[test]
fn relay_save_protects_parent_and_replacement() -> std::io::Result<()> {
    let dir = std::env::temp_dir().join(rand_hex_256());
    for _ in 0..2 {
        RelayPersistedConfig::default().save(&dir)?;
        for path in [&dir, &dir.join("relay.json")] {
            let out = std::process::Command::new("icacls.exe")
                .arg(path)
                .output()?;
            assert!(out.status.success() && !String::from_utf8_lossy(&out.stdout).contains("(I)"));
        }
    }
    std::fs::remove_dir_all(dir)
}

#[cfg(windows)]
#[test]
fn relay_save_succeeds_with_poisoned_pwsh7_psmodulepath() -> std::io::Result<()> {
    const STAGE_ENV: &str = "ORBIT_TEST_RELAY_POISONED_PSMODULEPATH_STAGE";
    const DIR_ENV: &str = "ORBIT_TEST_RELAY_POISONED_DIR";
    if std::env::var(STAGE_ENV).as_deref() == Ok("child") {
        let poisoned = std::env::var_os("PSModulePath")
            .map(|v| v.to_string_lossy().into_owned())
            .unwrap_or_default();
        assert!(
            poisoned.contains("fake_ps7_modules"),
            "child must inherit poisoned PSModulePath: {poisoned}"
        );
        let dir = std::path::PathBuf::from(
            std::env::var_os(DIR_ENV).ok_or_else(|| std::io::Error::other("missing relay dir"))?,
        );
        RelayPersistedConfig::default().save(&dir)?;
        return Ok(());
    }

    struct CleanupDir(std::path::PathBuf);
    impl Drop for CleanupDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
    let base = std::env::temp_dir().join(rand_hex_256());
    let _cleanup = CleanupDir(base.clone());
    let fake_modules = base.join("fake_ps7_modules");
    let fake_sec = fake_modules.join("Microsoft.PowerShell.Security");
    let relay_dir = base.join("relay-home");
    std::fs::create_dir_all(&fake_sec)?;
    std::fs::write(
        fake_sec.join("Microsoft.PowerShell.Security.psd1"),
        "@{ GUID = 'a94c8c7e-9810-47c0-b8af-65d89c14031f'; ModuleVersion = '7.0.0.0'; PowerShellVersion = '7.0'; CompatiblePSEditions = @('Core'); RootModule = 'Microsoft.PowerShell.Security.NonExistent.dll'; CmdletsToExport = @('Get-Acl', 'Set-Acl') }\r\n",
    )?;
    let root = std::env::var_os("SystemRoot")
        .map(std::path::PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or_else(|| std::io::Error::other("missing SystemRoot"))?;
    let poisoned = format!(
        "{};{};{}",
        fake_modules.display(),
        r"C:\Program Files\PowerShell\7\Modules",
        root.join(r"System32\WindowsPowerShell\v1.0\Modules")
            .display()
    );
    let probe = base.join("probe.txt");
    std::fs::write(&probe, b"ok")?;
    let raw =
        std::process::Command::new(root.join(r"System32\WindowsPowerShell\v1.0\powershell.exe"))
            .env("PSModulePath", &poisoned)
            .env("ORBIT_TEST_PATH", &probe)
            .args([
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                "$ErrorActionPreference='Stop'; $null = Get-Acl -LiteralPath $env:ORBIT_TEST_PATH",
            ])
            .output()?;
    let raw_stderr = String::from_utf8_lossy(&raw.stderr).to_ascii_lowercase();
    assert!(
        !raw.status.success()
            && (raw_stderr.contains("microsoft.powershell.security")
                || raw_stderr.contains("couldnotautoloadmatchingmodule")
                || raw_stderr.contains("powershellversion")),
        "expected unisolated powershell.exe to fail module auto-load under poisoned PSModulePath; status={:?}, stderr={}",
        raw.status,
        String::from_utf8_lossy(&raw.stderr)
    );
    let exe = std::env::current_exe()?;
    let child = std::process::Command::new(exe)
        .args([
            "--exact",
            "relay_save_succeeds_with_poisoned_pwsh7_psmodulepath",
        ])
        .env(STAGE_ENV, "child")
        .env(DIR_ENV, &relay_dir)
        .env("PSModulePath", &poisoned)
        .output()?;
    let stdout = String::from_utf8_lossy(&child.stdout);
    let stderr = String::from_utf8_lossy(&child.stderr);
    assert!(
        child.status.success() && stdout.contains("1 passed"),
        "isolated relay save child failed under poisoned PSModulePath:\nstdout: {stdout}\nstderr: {stderr}"
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_crypto::{HostIdentityKeypair, RelayPopResponder};
    use tokio_tungstenite::{
        connect_async,
        tungstenite::{Error as TungError, Message as TungMsg},
    };

    type TestWs = tokio_tungstenite::WebSocketStream<
        tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
    >;

    async fn spawn_test_relay(
        allowed_pubkeys: HashSet<String>,
        pop_timeout: Duration,
    ) -> (SocketAddr, RelayState, tokio::task::JoinHandle<()>) {
        spawn_test_relay_with_limits(
            allowed_pubkeys,
            pop_timeout,
            MAX_CONCURRENT_CONTROL_POPS,
            TUNNEL_ATTACH_TIMEOUT,
        )
        .await
    }

    async fn spawn_test_relay_with_limits(
        allowed_pubkeys: HashSet<String>,
        pop_timeout: Duration,
        max_concurrent_pops: usize,
        tunnel_timeout: Duration,
    ) -> (SocketAddr, RelayState, tokio::task::JoinHandle<()>) {
        spawn_test_relay_with_token(
            allowed_pubkeys,
            None,
            pop_timeout,
            max_concurrent_pops,
            tunnel_timeout,
        )
        .await
    }

    async fn spawn_test_relay_with_token(
        allowed_pubkeys: HashSet<String>,
        fleet_token: Option<String>,
        pop_timeout: Duration,
        max_concurrent_pops: usize,
        tunnel_timeout: Duration,
    ) -> (SocketAddr, RelayState, tokio::task::JoinHandle<()>) {
        let policy =
            RelayPolicyHandle::new(RelayAuthPolicy::from_parts(allowed_pubkeys, fleet_token));
        let state = RelayState::new(policy, pop_timeout, max_concurrent_pops, tunnel_timeout);
        let app = build_relay_router(state.clone());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind test relay");
        let addr = listener.local_addr().expect("local addr");
        let handle = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        (addr, state, handle)
    }

    async fn recv_encrypted_control_json(
        ws: &mut TestWs,
        chan: &mut SecureChannel,
    ) -> (serde_json::Value, Vec<u8>) {
        let ct = match tokio::time::timeout(Duration::from_secs(3), ws.next())
            .await
            .expect("control frame timeout")
            .expect("control frame")
            .expect("control frame ok")
        {
            TungMsg::Binary(b) => b.to_vec(),
            other => panic!("expected encrypted binary control frame, got: {other:?}"),
        };
        let plain = chan.open_record(&ct).expect("decrypt control frame");
        let json: serde_json::Value =
            serde_json::from_slice(&plain).expect("parse decrypted control json");
        (json, ct)
    }

    async fn connect_authenticated_daemon(
        addr: SocketAddr,
        kp: &HostIdentityKeypair,
    ) -> (TestWs, SecureChannel) {
        let url = format!("ws://{addr}/v1/daemon/control?pubkey={}", kp.public_key_b64);
        let (mut ws, _) = connect_async(&url).await.expect("connect control ws");

        let challenge = match tokio::time::timeout(Duration::from_secs(3), ws.next())
            .await
            .expect("challenge timeout")
            .expect("challenge frame")
            .expect("challenge ok")
        {
            TungMsg::Binary(b) => b,
            other => panic!("expected binary PoP challenge, got: {other:?}"),
        };
        assert_eq!(challenge.len(), RELAY_POP_MSG_LEN);

        let priv_bytes = kp.private_bytes().expect("priv bytes");
        let (mut chan, response) =
            RelayPopResponder::accept(&priv_bytes, &challenge).expect("pop accept");
        assert_eq!(response.len(), RELAY_POP_MSG_LEN);
        ws.send(TungMsg::Binary(response.into()))
            .await
            .expect("send pop response");

        let (ack, raw_ct) = recv_encrypted_control_json(&mut ws, &mut chan).await;
        assert!(
            !String::from_utf8_lossy(&raw_ct).contains("registered"),
            "registered ack must be encrypted on the wire"
        );
        assert_eq!(ack.get("op").and_then(|v| v.as_str()), Some("registered"));
        (ws, chan)
    }

    async fn attach_authenticated_tunnel(
        addr: SocketAddr,
        pubkey: &str,
        tunnel_id: &str,
        attach_secret: &[u8; 32],
    ) -> TestWs {
        let tun_url = format!("ws://{addr}/v1/daemon/tunnel?tunnel_id={tunnel_id}&pubkey={pubkey}");
        let (mut ws, _) = connect_async(&tun_url).await.expect("connect tunnel ws");
        let nonce_bytes = match tokio::time::timeout(Duration::from_secs(3), ws.next())
            .await
            .expect("nonce timeout")
            .expect("nonce frame")
            .expect("nonce ok")
        {
            TungMsg::Binary(b) => b,
            other => panic!("expected binary tunnel attach nonce, got: {other:?}"),
        };
        let nonce: [u8; TUNNEL_ATTACH_NONCE_LEN] = nonce_bytes
            .as_ref()
            .try_into()
            .expect("16-byte attach nonce");
        let mac = orbit_crypto::compute_tunnel_attach_mac(attach_secret, &nonce, tunnel_id);
        ws.send(TungMsg::Binary(mac.to_vec().into()))
            .await
            .expect("send tunnel attach MAC");
        ws
    }

    async fn assert_ws_http_status(url: &str, expected_status: u16) {
        let err = connect_async(url)
            .await
            .expect_err("expected HTTP rejection before WS upgrade");
        match err {
            TungError::Http(resp) => {
                assert_eq!(
                    resp.status().as_u16(),
                    expected_status,
                    "unexpected HTTP status for {url}"
                );
            }
            other => panic!("expected HTTP {expected_status} for {url}, got: {other:?}"),
        }
    }

    #[test]
    fn relay_ws_frame_limit_covers_25mib_base64_media_payloads() {
        assert_eq!(MAX_RELAY_WS_FRAME_BYTES, 48 * 1024 * 1024);
    }

    #[test]
    fn csprng_tunnel_ids_have_256bit_hex_format_and_are_unique() {
        let count = 256;
        let mut seen = HashSet::with_capacity(count);
        for _ in 0..count {
            let tid = generate_tunnel_id();
            assert!(tid.starts_with("tun_"), "missing tun_ prefix: {tid}");
            let hex = &tid[4..];
            assert_eq!(hex.len(), 64, "expected 256-bit (64 hex char) tunnel id");
            assert!(
                hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')),
                "tunnel id must be lowercase hex: {tid}"
            );
            assert!(seen.insert(tid), "CSPRNG tunnel_id collision detected");
        }
        assert_eq!(seen.len(), count);
    }

    #[tokio::test]
    async fn legitimate_daemon_pop_registration_and_encrypted_control_tunnel_bridging_succeeds() {
        let kp = HostIdentityKeypair::generate().expect("keygen");
        let mut allowed = HashSet::new();
        allowed.insert(kp.public_key_b64.clone());

        let (addr, _state, server) = spawn_test_relay(allowed, Duration::from_secs(5)).await;
        let (mut daemon_ctrl, mut ctrl_chan) = connect_authenticated_daemon(addr, &kp).await;

        // Client connects to the registered host
        let client_url = format!("ws://{addr}/v1/client/{}", kp.public_key_b64);
        let (mut client_ws, _) = connect_async(&client_url).await.expect("client connect");

        // Daemon receives ENCRYPTED open_tunnel notification with tunnel_id + attach_secret
        let (open_json, raw_ct) =
            recv_encrypted_control_json(&mut daemon_ctrl, &mut ctrl_chan).await;
        assert_eq!(
            open_json.get("op").and_then(|v| v.as_str()),
            Some("open_tunnel")
        );
        let tunnel_id = open_json
            .get("tunnel_id")
            .and_then(|v| v.as_str())
            .expect("tunnel_id");
        let secret_b64 = open_json
            .get("attach_secret")
            .and_then(|v| v.as_str())
            .expect("attach_secret");
        let attach_secret = decode_key_32(secret_b64).expect("decode attach_secret");
        assert!(tunnel_id.starts_with("tun_"));
        assert_eq!(tunnel_id.len(), 68);
        let wire_lossy = String::from_utf8_lossy(&raw_ct);
        assert!(
            !wire_lossy.contains("open_tunnel")
                && !wire_lossy.contains(tunnel_id)
                && !wire_lossy.contains(secret_b64),
            "open_tunnel, tunnel_id, and attach_secret must never appear in plaintext on the wire"
        );

        // Daemon attaches to the tunnel and authenticates with HMAC-SHA256(attach_secret, nonce || tunnel_id)
        let mut daemon_tun =
            attach_authenticated_tunnel(addr, &kp.public_key_b64, tunnel_id, &attach_secret).await;

        // Verify bidirectional ciphertext forwarding
        client_ws
            .send(TungMsg::Binary(b"client-ciphertext-1".to_vec().into()))
            .await
            .expect("client send");
        let got_at_daemon = tokio::time::timeout(Duration::from_secs(3), daemon_tun.next())
            .await
            .expect("daemon recv timeout")
            .expect("daemon frame")
            .expect("daemon ok");
        assert_eq!(
            got_at_daemon,
            TungMsg::Binary(b"client-ciphertext-1".to_vec().into())
        );

        daemon_tun
            .send(TungMsg::Binary(b"daemon-ciphertext-2".to_vec().into()))
            .await
            .expect("daemon send");
        let got_at_client = tokio::time::timeout(Duration::from_secs(3), client_ws.next())
            .await
            .expect("client recv timeout")
            .expect("client frame")
            .expect("client ok");
        assert_eq!(
            got_at_client,
            TungMsg::Binary(b"daemon-ciphertext-2".to_vec().into())
        );

        server.abort();
    }

    #[tokio::test]
    async fn attacker_without_private_key_fails_pop_and_cannot_register_or_evict_legitimate_daemon()
    {
        let victim_kp = HostIdentityKeypair::generate().expect("victim keygen");
        let attacker_kp = HostIdentityKeypair::generate().expect("attacker keygen");
        let mut allowed = HashSet::new();
        allowed.insert(victim_kp.public_key_b64.clone());

        let (addr, state, server) = spawn_test_relay(allowed, Duration::from_secs(5)).await;
        let ctrl_url = format!(
            "ws://{addr}/v1/daemon/control?pubkey={}",
            victim_kp.public_key_b64
        );

        // 1. Before legitimate daemon registers: attacker claims victim's allowlisted pubkey
        //    and responds with a different keypair / forged bytes -> must be rejected & NOT registered.
        {
            let (mut attacker_ws, _) = connect_async(&ctrl_url).await.expect("attacker upgrade");
            let challenge = match tokio::time::timeout(Duration::from_secs(3), attacker_ws.next())
                .await
                .expect("challenge timeout")
                .expect("challenge frame")
                .expect("challenge ok")
            {
                TungMsg::Binary(b) => b,
                other => panic!("expected challenge, got: {other:?}"),
            };

            // Wrong private key cannot decrypt challenge
            let wrong_priv = attacker_kp.private_bytes().expect("attacker priv");
            assert!(RelayPopResponder::accept(&wrong_priv, &challenge).is_err());

            // Attacker sends arbitrary bogus bytes (same length as a valid response)
            let forged = vec![0xABu8; RELAY_POP_MSG_LEN];
            attacker_ws
                .send(TungMsg::Binary(forged.into()))
                .await
                .expect("send forged");

            // Relay must reject and close the socket
            let next_frame = tokio::time::timeout(Duration::from_secs(3), attacker_ws.next())
                .await
                .expect("close timeout");
            assert!(
                matches!(
                    next_frame,
                    None | Some(Ok(TungMsg::Close(_))) | Some(Err(_))
                ),
                "expected relay to close attacker socket, got: {next_frame:?}"
            );

            // Victim slot MUST remain empty -> client gets 502 Bad Gateway
            assert!(
                !state
                    .hosts
                    .read()
                    .await
                    .contains_key(&victim_kp.public_key_b64)
            );
            assert_ws_http_status(
                &format!("ws://{addr}/v1/client/{}", victim_kp.public_key_b64),
                502,
            )
            .await;
        }

        // 2. Now legitimate daemon registers cleanly
        let (mut victim_ctrl, mut victim_chan) =
            connect_authenticated_daemon(addr, &victim_kp).await;
        let orig_conn_id = state
            .hosts
            .read()
            .await
            .get(&victim_kp.public_key_b64)
            .expect("victim registered")
            .conn_id;

        // 3. Attacker tries to hijack/evict the active legitimate daemon (both forged binary & text & immediate drop)
        for mode in ["forged_binary", "unexpected_text", "drop_immediately"] {
            let (mut attacker_ws, _) = connect_async(&ctrl_url).await.expect("attacker upgrade");
            let _challenge = tokio::time::timeout(Duration::from_secs(3), attacker_ws.next())
                .await
                .expect("challenge timeout")
                .expect("challenge frame")
                .expect("challenge ok");
            match mode {
                "forged_binary" => {
                    let _ = attacker_ws
                        .send(TungMsg::Binary(vec![0x55u8; RELAY_POP_MSG_LEN].into()))
                        .await;
                    let _ = tokio::time::timeout(Duration::from_secs(3), attacker_ws.next()).await;
                }
                "unexpected_text" => {
                    let _ = attacker_ws
                        .send(TungMsg::Text("{\"op\":\"hijack\"}".into()))
                        .await;
                    let _ = tokio::time::timeout(Duration::from_secs(3), attacker_ws.next()).await;
                }
                _ => {
                    drop(attacker_ws);
                    tokio::time::sleep(Duration::from_millis(30)).await;
                }
            }
        }

        // Legitimate daemon's registration & conn_id MUST remain completely intact!
        let current_conn_id = state
            .hosts
            .read()
            .await
            .get(&victim_kp.public_key_b64)
            .expect("victim must still be registered")
            .conn_id;
        assert_eq!(current_conn_id, orig_conn_id);

        // Verify a real client still reaches the legitimate daemon over encrypted control channel
        let (_client_ws, _) = connect_async(&format!(
            "ws://{addr}/v1/client/{}",
            victim_kp.public_key_b64
        ))
        .await
        .expect("client must reach victim");
        let (open_json, _) = recv_encrypted_control_json(&mut victim_ctrl, &mut victim_chan).await;
        assert_eq!(
            open_json.get("op").and_then(|v| v.as_str()),
            Some("open_tunnel")
        );

        server.abort();
    }

    #[tokio::test]
    async fn daemon_pop_timeout_closes_silent_socket_without_registering() {
        let kp = HostIdentityKeypair::generate().expect("keygen");
        let mut allowed = HashSet::new();
        allowed.insert(kp.public_key_b64.clone());

        let (addr, state, server) = spawn_test_relay(allowed, Duration::from_millis(150)).await;
        let url = format!("ws://{addr}/v1/daemon/control?pubkey={}", kp.public_key_b64);
        let (mut silent_ws, _) = connect_async(&url).await.expect("connect");

        // Receive challenge and intentionally do NOT reply
        let _challenge = tokio::time::timeout(Duration::from_secs(2), silent_ws.next())
            .await
            .expect("challenge timeout")
            .expect("challenge frame")
            .expect("challenge ok");

        // Relay must close after pop_timeout
        let closed = tokio::time::timeout(Duration::from_secs(2), silent_ws.next())
            .await
            .expect("relay did not enforce pop_timeout");
        assert!(
            matches!(closed, None | Some(Ok(TungMsg::Close(_))) | Some(Err(_))),
            "expected close after PoP timeout, got: {closed:?}"
        );
        assert!(!state.hosts.read().await.contains_key(&kp.public_key_b64));

        server.abort();
    }

    #[tokio::test]
    async fn concurrent_pop_semaphore_sheds_excess_load_and_releases_after_auth() {
        let kp = HostIdentityKeypair::generate().expect("keygen");
        let mut allowed = HashSet::new();
        allowed.insert(kp.public_key_b64.clone());

        let (addr, _state, server) =
            spawn_test_relay_with_limits(allowed, Duration::from_secs(5), 2, TUNNEL_ATTACH_TIMEOUT)
                .await;
        let ctrl_url = format!("ws://{addr}/v1/daemon/control?pubkey={}", kp.public_key_b64);

        // Hold 2 in-flight unauthenticated PoP handshakes
        let (mut stalled_1, _) = connect_async(&ctrl_url).await.expect("stalled 1");
        let _ = stalled_1.next().await;
        let (mut stalled_2, _) = connect_async(&ctrl_url).await.expect("stalled 2");
        let _ = stalled_2.next().await;

        // 3rd unauthenticated control connection MUST be rejected with 503 Service Unavailable
        assert_ws_http_status(&ctrl_url, 503).await;

        // Release one stalled connection -> permit returns -> legitimate daemon authenticates
        drop(stalled_1);
        tokio::time::sleep(Duration::from_millis(50)).await;
        let (_authed_ctrl, _chan) = connect_authenticated_daemon(addr, &kp).await;

        // Authenticated steady-state daemon has already released its PoP permit,
        // so one more unauthenticated PoP handshake fits (total in-flight = 2: stalled_2 + third_ws)
        let (mut third_ws, _) = connect_async(&ctrl_url)
            .await
            .expect("authenticated daemon must release its PoP permit");
        let _ = third_ws.next().await;
        assert_ws_http_status(&ctrl_url, 503).await;

        drop(stalled_2);
        drop(third_ws);
        server.abort();
    }

    #[tokio::test]
    async fn daemon_control_rejects_unallowlisted_and_malformed_pubkeys() {
        let allowed_kp = HostIdentityKeypair::generate().expect("allowed keygen");
        let stranger_kp = HostIdentityKeypair::generate().expect("stranger keygen");
        let mut allowed = HashSet::new();
        allowed.insert(allowed_kp.public_key_b64.clone());

        let (addr, _state, server) = spawn_test_relay(allowed, Duration::from_secs(5)).await;

        // Unallowlisted pubkey -> 403 Forbidden
        assert_ws_http_status(
            &format!(
                "ws://{addr}/v1/daemon/control?pubkey={}",
                stranger_kp.public_key_b64
            ),
            403,
        )
        .await;

        // Open relay (empty allowlist) still rejects non-32-byte malformed pubkey -> 400 Bad Request
        let (open_addr, _open_state, open_server) =
            spawn_test_relay(HashSet::new(), Duration::from_secs(5)).await;
        assert_ws_http_status(
            &format!("ws://{open_addr}/v1/daemon/control?pubkey=not_a_valid_key"),
            400,
        )
        .await;

        server.abort();
        open_server.abort();
    }

    #[tokio::test]
    async fn rapid_daemon_reconnect_old_disconnect_does_not_evict_new_connection() {
        let kp = HostIdentityKeypair::generate().expect("keygen");
        let mut allowed = HashSet::new();
        allowed.insert(kp.public_key_b64.clone());

        let (addr, state, server) = spawn_test_relay(allowed, Duration::from_secs(5)).await;

        // Connection 1 registers
        let (mut old_ctrl, _old_chan) = connect_authenticated_daemon(addr, &kp).await;
        let conn1_id = state
            .hosts
            .read()
            .await
            .get(&kp.public_key_b64)
            .expect("conn1 registered")
            .conn_id;

        // Connection 2 reconnects & authenticates BEFORE connection 1 closes
        let (mut new_ctrl, mut new_chan) = connect_authenticated_daemon(addr, &kp).await;
        let conn2_id = state
            .hosts
            .read()
            .await
            .get(&kp.public_key_b64)
            .expect("conn2 registered")
            .conn_id;
        assert!(conn2_id > conn1_id);

        // Now forcefully close connection 1 and wait for its server-side cleanup task to run
        let _ = old_ctrl.close(None).await;
        drop(old_ctrl);
        tokio::time::sleep(Duration::from_millis(80)).await;

        // Connection 2 MUST still be registered with conn2_id!
        let active_conn_id = state
            .hosts
            .read()
            .await
            .get(&kp.public_key_b64)
            .expect("conn2 must not be evicted by conn1 disconnect")
            .conn_id;
        assert_eq!(active_conn_id, conn2_id);

        // End-to-end verification: incoming client triggers encrypted open_tunnel on connection 2!
        let (mut client_ws, _) =
            connect_async(&format!("ws://{addr}/v1/client/{}", kp.public_key_b64))
                .await
                .expect("client connect after reconnect");

        let (open_json, _) = recv_encrypted_control_json(&mut new_ctrl, &mut new_chan).await;
        let tunnel_id = open_json
            .get("tunnel_id")
            .and_then(|v| v.as_str())
            .expect("tunnel_id");
        let attach_secret = decode_key_32(
            open_json
                .get("attach_secret")
                .and_then(|v| v.as_str())
                .expect("attach_secret"),
        )
        .expect("decode attach_secret");

        let mut daemon_tun =
            attach_authenticated_tunnel(addr, &kp.public_key_b64, tunnel_id, &attach_secret).await;

        client_ws
            .send(TungMsg::Binary(b"post-reconnect-ping".to_vec().into()))
            .await
            .expect("send ping");
        let got = tokio::time::timeout(Duration::from_secs(3), daemon_tun.next())
            .await
            .expect("recv timeout")
            .expect("recv frame")
            .expect("recv ok");
        assert_eq!(got, TungMsg::Binary(b"post-reconnect-ping".to_vec().into()));

        server.abort();
    }

    #[tokio::test]
    async fn tunnel_attach_rejects_unknown_id_wrong_pubkey_and_forged_mac_without_consuming_slot() {
        let daemon_a = HostIdentityKeypair::generate().expect("daemon A");
        let daemon_b = HostIdentityKeypair::generate().expect("daemon B");
        let stranger = HostIdentityKeypair::generate().expect("stranger");

        let mut allowed = HashSet::new();
        allowed.insert(daemon_a.public_key_b64.clone());
        allowed.insert(daemon_b.public_key_b64.clone());

        let (addr, _state, server) = spawn_test_relay(allowed, Duration::from_secs(5)).await;
        let (mut ctrl_a, mut chan_a) = connect_authenticated_daemon(addr, &daemon_a).await;

        // 1. Unknown tunnel_id with allowlisted pubkey -> 404 Not Found
        assert_ws_http_status(
            &format!(
                "ws://{addr}/v1/daemon/tunnel?tunnel_id=tun_nonexistent&pubkey={}",
                daemon_a.public_key_b64
            ),
            404,
        )
        .await;

        // 2. Client connects to Daemon A -> creates a pending tunnel bound to daemon_a
        let (mut client_ws, _) = connect_async(&format!(
            "ws://{addr}/v1/client/{}",
            daemon_a.public_key_b64
        ))
        .await
        .expect("client connect");
        let (open_json, _) = recv_encrypted_control_json(&mut ctrl_a, &mut chan_a).await;
        let tunnel_id = open_json
            .get("tunnel_id")
            .and_then(|v| v.as_str())
            .expect("tunnel_id");
        let attach_secret = decode_key_32(
            open_json
                .get("attach_secret")
                .and_then(|v| v.as_str())
                .expect("attach_secret"),
        )
        .expect("decode attach_secret");

        // 3. Unlisted stranger trying to hijack tunnel_id -> 403 Forbidden
        assert_ws_http_status(
            &format!(
                "ws://{addr}/v1/daemon/tunnel?tunnel_id={tunnel_id}&pubkey={}",
                stranger.public_key_b64
            ),
            403,
        )
        .await;

        // 4. Another ALLOWLISTED daemon (daemon_b) trying to steal daemon_a's tunnel_id -> 403 Forbidden!
        assert_ws_http_status(
            &format!(
                "ws://{addr}/v1/daemon/tunnel?tunnel_id={tunnel_id}&pubkey={}",
                daemon_b.public_key_b64
            ),
            403,
        )
        .await;

        // 5. Attacker knowing BOTH tunnel_id AND daemon_a's pubkey but lacking attach_secret
        //    fails HMAC-SHA256 verification and MUST NOT consume the pending tunnel slot!
        {
            let tun_url = format!(
                "ws://{addr}/v1/daemon/tunnel?tunnel_id={tunnel_id}&pubkey={}",
                daemon_a.public_key_b64
            );
            let (mut attacker_tun, _) = connect_async(&tun_url).await.expect("attacker upgrade");
            let nonce = tokio::time::timeout(Duration::from_secs(3), attacker_tun.next())
                .await
                .expect("nonce timeout")
                .expect("nonce frame")
                .expect("nonce ok");
            assert!(matches!(nonce, TungMsg::Binary(ref b) if b.len() == TUNNEL_ATTACH_NONCE_LEN));
            attacker_tun
                .send(TungMsg::Binary(vec![0xEEu8; TUNNEL_ATTACH_MAC_LEN].into()))
                .await
                .expect("send forged mac");
            let closed = tokio::time::timeout(Duration::from_secs(3), attacker_tun.next())
                .await
                .expect("close timeout");
            assert!(
                matches!(closed, None | Some(Ok(TungMsg::Close(_))) | Some(Err(_))),
                "expected relay to reject forged tunnel MAC, got: {closed:?}"
            );
        }

        // 6. Failed attempts must NOT have consumed/evicted the waiting tunnel slot:
        //    daemon_a can STILL authenticate with attach_secret and bridge ciphertext!
        let mut daemon_tun =
            attach_authenticated_tunnel(addr, &daemon_a.public_key_b64, tunnel_id, &attach_secret)
                .await;

        client_ws
            .send(TungMsg::Binary(b"still-alive".to_vec().into()))
            .await
            .expect("client send");
        let got = tokio::time::timeout(Duration::from_secs(3), daemon_tun.next())
            .await
            .expect("daemon recv timeout")
            .expect("daemon frame")
            .expect("daemon ok");
        assert_eq!(got, TungMsg::Binary(b"still-alive".to_vec().into()));

        // 7. Re-attaching to the already-consumed tunnel_id -> 404 Not Found
        assert_ws_http_status(
            &format!(
                "ws://{addr}/v1/daemon/tunnel?tunnel_id={tunnel_id}&pubkey={}",
                daemon_a.public_key_b64
            ),
            404,
        )
        .await;

        server.abort();
    }

    #[tokio::test]
    async fn client_socket_closes_promptly_when_pending_tunnel_times_out() {
        let kp = HostIdentityKeypair::generate().expect("keygen");
        let mut allowed = HashSet::new();
        allowed.insert(kp.public_key_b64.clone());

        let (addr, _state, server) = spawn_test_relay_with_limits(
            allowed,
            Duration::from_secs(5),
            MAX_CONCURRENT_CONTROL_POPS,
            Duration::from_millis(150),
        )
        .await;
        let (_daemon_ctrl, _ctrl_chan) = connect_authenticated_daemon(addr, &kp).await;

        // Client connects, but daemon intentionally ignores open_tunnel and never attaches
        let (mut client_ws, _) =
            connect_async(&format!("ws://{addr}/v1/client/{}", kp.public_key_b64))
                .await
                .expect("client connect");

        let closed = tokio::time::timeout(Duration::from_secs(2), client_ws.next())
            .await
            .expect("client socket hung instead of closing on tunnel timeout");
        assert!(
            matches!(closed, None | Some(Ok(TungMsg::Close(_))) | Some(Err(_))),
            "expected prompt close when tunnel timed out, got: {closed:?}"
        );

        server.abort();
    }

    #[tokio::test]
    async fn http_daemon_probe_is_read_only_and_never_displaces_live_daemon() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let allowed_kp = HostIdentityKeypair::generate().expect("allowed");
        let stranger_kp = HostIdentityKeypair::generate().expect("stranger");
        let mut allowed = HashSet::new();
        allowed.insert(allowed_kp.public_key_b64.clone());

        let (addr, state, server) = spawn_test_relay(allowed, Duration::from_secs(5)).await;
        let (_daemon_ctrl, _ctrl_chan) = connect_authenticated_daemon(addr, &allowed_kp).await;
        let orig_conn_id = state
            .hosts
            .read()
            .await
            .get(&allowed_kp.public_key_b64)
            .expect("registered")
            .conn_id;

        async fn raw_http_get(addr: SocketAddr, path: &str) -> (u16, String) {
            let mut stream = tokio::net::TcpStream::connect(addr).await.expect("tcp");
            let req = format!("GET {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n");
            stream.write_all(req.as_bytes()).await.expect("write");
            let mut buf = Vec::new();
            stream.read_to_end(&mut buf).await.expect("read");
            let text = String::from_utf8_lossy(&buf);
            let status = text
                .lines()
                .next()
                .and_then(|l| l.split_whitespace().nth(1))
                .and_then(|c| c.parse::<u16>().ok())
                .expect("status");
            let body = text
                .split_once("\r\n\r\n")
                .map(|(_, b)| b.to_string())
                .unwrap_or_default();
            (status, body)
        }

        // Allowlisted valid pubkey -> 200 orbit-relay-ok
        let (st, body) = raw_http_get(
            addr,
            &format!("/v1/daemon/probe?pubkey={}", allowed_kp.public_key_b64),
        )
        .await;
        assert_eq!(st, 200);
        assert_eq!(body, RELAY_PROBE_OK_BODY);

        // Unallowlisted pubkey -> 403
        let (st, _) = raw_http_get(
            addr,
            &format!("/v1/daemon/probe?pubkey={}", stranger_kp.public_key_b64),
        )
        .await;
        assert_eq!(st, 403);

        // Live daemon registration & conn_id remain completely untouched!
        let current_conn_id = state
            .hosts
            .read()
            .await
            .get(&allowed_kp.public_key_b64)
            .expect("live daemon still registered")
            .conn_id;
        assert_eq!(current_conn_id, orig_conn_id);

        // Open relay rejects malformed pubkey -> 400
        let (open_addr, _open_state, open_server) =
            spawn_test_relay(HashSet::new(), Duration::from_secs(5)).await;
        let (st, _) = raw_http_get(open_addr, "/v1/daemon/probe?pubkey=not_a_key").await;
        assert_eq!(st, 400);

        server.abort();
        open_server.abort();
    }

    #[tokio::test]
    async fn relay_fleet_token_authorizes_unlisted_pubkey_and_rejects_invalid_token() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let allowed_kp = HostIdentityKeypair::generate().expect("allowed");
        let fleet_kp = HostIdentityKeypair::generate().expect("fleet");
        let stranger_kp = HostIdentityKeypair::generate().expect("stranger");

        let mut allow = HashSet::new();
        allow.insert(allowed_kp.public_key_b64.clone());
        let token = "fleet_tok_0123456789abcdef0123456789abcdef".to_string();

        let (addr, _state, server) = spawn_test_relay_with_token(
            allow,
            Some(token.clone()),
            Duration::from_secs(5),
            MAX_CONCURRENT_CONTROL_POPS,
            TUNNEL_ATTACH_TIMEOUT,
        )
        .await;
        tokio::time::sleep(Duration::from_millis(40)).await;

        async fn raw_http_get_with_auth(
            addr: SocketAddr,
            path: &str,
            bearer: Option<&str>,
        ) -> (u16, String) {
            let mut stream = tokio::net::TcpStream::connect(addr).await.expect("tcp");
            let auth_hdr = bearer
                .map(|t| format!("Authorization: Bearer {t}\r\n"))
                .unwrap_or_default();
            let req = format!(
                "GET {path} HTTP/1.1\r\nHost: {addr}\r\n{auth_hdr}Connection: close\r\n\r\n"
            );
            stream.write_all(req.as_bytes()).await.expect("write");
            let mut buf = Vec::new();
            stream.read_to_end(&mut buf).await.expect("read");
            let text = String::from_utf8_lossy(&buf);
            let status = text
                .lines()
                .next()
                .and_then(|l| l.split_whitespace().nth(1))
                .and_then(|c| c.parse::<u16>().ok())
                .expect("status");
            let body = text
                .split_once("\r\n\r\n")
                .map(|(_, b)| b.to_string())
                .unwrap_or_default();
            (status, body)
        }

        // Static allowlist key still works without token
        let (st, body) = raw_http_get_with_auth(
            addr,
            &format!("/v1/daemon/probe?pubkey={}", allowed_kp.public_key_b64),
            None,
        )
        .await;
        assert_eq!(st, 200);
        assert_eq!(body, RELAY_PROBE_OK_BODY);

        // New host NOT in static allowlist is denied without token
        let (st, _) = raw_http_get_with_auth(
            addr,
            &format!("/v1/daemon/probe?pubkey={}", fleet_kp.public_key_b64),
            None,
        )
        .await;
        assert_eq!(st, 403);

        // Wrong token is denied
        let (st, _) = raw_http_get_with_auth(
            addr,
            &format!("/v1/daemon/probe?pubkey={}", stranger_kp.public_key_b64),
            Some("wrong-token"),
        )
        .await;
        assert_eq!(st, 403);

        // Matching bearer fleet token admits unlisted host dynamically
        let (st, body) = raw_http_get_with_auth(
            addr,
            &format!("/v1/daemon/probe?pubkey={}", fleet_kp.public_key_b64),
            Some(&token),
        )
        .await;
        assert_eq!(st, 200);
        assert_eq!(body, RELAY_PROBE_OK_BODY);

        server.abort();
    }

    #[test]
    fn corrupt_relay_json_fails_closed_and_atomic_save_enforces_0600() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_relay_cfg_test_{}_{}",
            std::process::id(),
            &rand_hex_256()[..12]
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");

        // 1. Missing file -> load_strict returns Ok(None), load returns default (open)
        assert!(
            RelayPersistedConfig::load_strict(&dir)
                .expect("missing ok")
                .is_none()
        );
        let missing_cfg = RelayPersistedConfig::load(&dir);
        assert!(!missing_cfg.is_fail_closed());

        // 2. Corrupt relay.json -> load_strict returns Err, load fails CLOSED, save refuses clobber
        let cfg_path = dir.join("relay.json");
        std::fs::write(&cfg_path, "{ not valid json").expect("write corrupt");
        assert!(
            RelayPersistedConfig::load_strict(&dir).is_err(),
            "corrupt relay.json must return Err from load_strict"
        );
        let loaded_corrupt = RelayPersistedConfig::load(&dir);
        assert!(loaded_corrupt.is_fail_closed());
        let policy = RelayAuthPolicy::from_persisted(&loaded_corrupt);
        assert!(policy.fail_closed);
        let empty_headers = HeaderMap::new();
        assert!(!policy.is_authorized("any_pubkey", &empty_headers, None));
        assert!(!policy.is_authorized(FAIL_CLOSED_CONFIG_SENTINEL, &empty_headers, None));
        assert!(
            loaded_corrupt.save(&dir).is_err(),
            "save() must refuse to overwrite corrupt relay.json from fail-closed state"
        );
        assert_eq!(
            std::fs::read_to_string(&cfg_path).expect("read corrupt"),
            "{ not valid json"
        );

        // 3. Valid atomic save creates 0o600 file with no leftover temp files and redacted Debug
        let secret = "fleet_tok_super_secret_0600";
        let valid_cfg = RelayPersistedConfig {
            listen_addr: SocketAddr::from(([127, 0, 0, 1], 7879)),
            allowed_pubkeys: vec!["pk_one".to_string()],
            fleet_token: Some(secret.to_string()),
        };
        valid_cfg.save(&dir).expect("atomic save");

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&cfg_path)
                .expect("stat")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600, "relay.json must be strictly 0o600");
        }

        let leftover_tmps: Vec<_> = std::fs::read_dir(&dir)
            .expect("readdir")
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().contains(".tmp."))
            .collect();
        assert!(leftover_tmps.is_empty(), "no temp files should remain");

        let reloaded = RelayPersistedConfig::load_strict(&dir)
            .expect("strict reload")
            .expect("some cfg");
        assert_eq!(reloaded.listen_addr, valid_cfg.listen_addr);
        assert_eq!(reloaded.allowed_pubkeys, valid_cfg.allowed_pubkeys);
        assert_eq!(reloaded.fleet_token.as_deref(), Some(secret));

        let dbg_persisted = format!("{reloaded:?}");
        assert!(!dbg_persisted.contains(secret));
        assert!(dbg_persisted.contains("<redacted>"));

        let runtime_cfg = RelayConfig {
            listen_addr: reloaded.listen_addr,
            allowed_pubkeys: Arc::new(reloaded.allowed_pubkeys.into_iter().collect()),
            fleet_token: reloaded.fleet_token,
        };
        let dbg_runtime = format!("{runtime_cfg:?}");
        assert!(!dbg_runtime.contains(secret));
        assert!(dbg_runtime.contains("<redacted>"));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn client_connect_sheds_load_with_503_when_daemon_accept_queue_is_full() {
        let kp = HostIdentityKeypair::generate().expect("keygen");
        let mut allowed = HashSet::new();
        allowed.insert(kp.public_key_b64.clone());

        let (addr, state, server) = spawn_test_relay(allowed, Duration::from_secs(5)).await;

        // Register a host with a capacity-1 accept queue whose receiver does not drain yet.
        let (accept_tx, mut accept_rx) = mpsc::channel::<WebSocket>(1);
        state.hosts.write().await.insert(
            kp.public_key_b64.clone(),
            RegisteredHost {
                conn_id: 999,
                accept_tx,
            },
        );

        let client_url = format!("ws://{addr}/v1/client/{}", kp.public_key_b64);
        // 1st client fills the single accept slot
        let (mut first_client, _) = connect_async(&client_url).await.expect("first client");
        // 2nd client MUST be shed before upgrade with HTTP 503 Service Unavailable
        assert_ws_http_status(&client_url, 503).await;

        // Draining the first WebSocket frees the slot and verifies direct WebSocket delivery
        let mut received_ws = tokio::time::timeout(Duration::from_secs(2), accept_rx.recv())
            .await
            .expect("recv timeout")
            .expect("received client ws");
        first_client
            .send(TungMsg::Binary(b"direct-socket-frame".to_vec().into()))
            .await
            .expect("send direct");
        let frame = tokio::time::timeout(Duration::from_secs(2), received_ws.recv())
            .await
            .expect("ws recv timeout")
            .expect("ws frame")
            .expect("ws ok");
        assert_eq!(
            frame,
            Message::Binary(b"direct-socket-frame".to_vec().into())
        );

        server.abort();
    }

    #[tokio::test]
    async fn live_policy_reload_admits_new_host_without_severing_active_tunnel() {
        let daemon_a = HostIdentityKeypair::generate().expect("daemon a");
        let daemon_b = HostIdentityKeypair::generate().expect("daemon b");
        let mut allowed = HashSet::new();
        allowed.insert(daemon_a.public_key_b64.clone());

        let (addr, state, server) = spawn_test_relay(allowed, Duration::from_secs(5)).await;
        let (mut ctrl_a, mut chan_a) = connect_authenticated_daemon(addr, &daemon_a).await;

        // Establish an active client<->daemon_a bridged tunnel
        let (mut client_ws, _) = connect_async(&format!(
            "ws://{addr}/v1/client/{}",
            daemon_a.public_key_b64
        ))
        .await
        .expect("client connect");
        let (open_json, _) = recv_encrypted_control_json(&mut ctrl_a, &mut chan_a).await;
        let tunnel_id = open_json
            .get("tunnel_id")
            .and_then(|v| v.as_str())
            .expect("tunnel_id");
        let attach_secret = decode_key_32(
            open_json
                .get("attach_secret")
                .and_then(|v| v.as_str())
                .expect("attach_secret"),
        )
        .expect("decode attach_secret");
        let mut daemon_a_tun =
            attach_authenticated_tunnel(addr, &daemon_a.public_key_b64, tunnel_id, &attach_secret)
                .await;

        // Before reload, daemon_b is rejected with 403
        assert_ws_http_status(
            &format!(
                "ws://{addr}/v1/daemon/control?pubkey={}",
                daemon_b.public_key_b64
            ),
            403,
        )
        .await;

        // Persist updated relay.json authorizing daemon_b and live-reload
        let home_dir = std::env::temp_dir().join(format!(
            "orbit_relay_reload_{}_{}",
            std::process::id(),
            &rand_hex_256()[..12]
        ));
        let updated = RelayPersistedConfig {
            listen_addr: addr,
            allowed_pubkeys: vec![
                daemon_a.public_key_b64.clone(),
                daemon_b.public_key_b64.clone(),
            ],
            fleet_token: None,
        };
        updated.save(&home_dir).expect("save updated relay.json");
        assert!(
            state
                .policy
                .reload_from_home(&home_dir)
                .await
                .expect("reload ok")
        );

        // After reload, daemon_b authenticates immediately
        let (_ctrl_b, _chan_b) = connect_authenticated_daemon(addr, &daemon_b).await;

        // And daemon_a's pre-existing bridged tunnel remains completely uninterrupted!
        client_ws
            .send(TungMsg::Binary(b"post-reload-c2d".to_vec().into()))
            .await
            .expect("c2d send");
        let got_d = tokio::time::timeout(Duration::from_secs(2), daemon_a_tun.next())
            .await
            .expect("d recv timeout")
            .expect("d frame")
            .expect("d ok");
        assert_eq!(got_d, TungMsg::Binary(b"post-reload-c2d".to_vec().into()));

        daemon_a_tun
            .send(TungMsg::Binary(b"post-reload-d2c".to_vec().into()))
            .await
            .expect("d2c send");
        let got_c = tokio::time::timeout(Duration::from_secs(2), client_ws.next())
            .await
            .expect("c recv timeout")
            .expect("c frame")
            .expect("c ok");
        assert_eq!(got_c, TungMsg::Binary(b"post-reload-d2c".to_vec().into()));

        // Corrupting relay.json on a subsequent reload fails closed on reload while preserving active policy
        std::fs::write(home_dir.join("relay.json"), "{{broken").expect("corrupt");
        assert!(state.policy.reload_from_home(&home_dir).await.is_err());
        let snap = state.policy.snapshot().await;
        assert!(snap.allowed_pubkeys.contains(&daemon_b.public_key_b64));
        assert!(!snap.fail_closed);

        let _ = std::fs::remove_dir_all(&home_dir);
        server.abort();
    }

    #[tokio::test]
    async fn serve_relay_with_shutdown_exits_cleanly_on_signal() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let addr = listener.local_addr().expect("addr");
        let policy = RelayPolicyHandle::new(RelayAuthPolicy::from_parts(HashSet::new(), None));
        let (tx, rx) = oneshot::channel::<()>();

        let server = tokio::spawn(serve_relay_with_shutdown(
            listener,
            policy,
            None,
            None,
            async move {
                let _ = rx.await;
            },
        ));

        // Verify server is live
        let mut stream = tokio::net::TcpStream::connect(addr).await.expect("tcp");
        stream
            .write_all(
                format!("GET /healthz HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n")
                    .as_bytes(),
            )
            .await
            .expect("write");
        let mut resp = Vec::new();
        stream.read_to_end(&mut resp).await.expect("read");
        assert!(String::from_utf8_lossy(&resp).contains("200 OK"));

        // Trigger graceful shutdown and confirm prompt clean exit
        let _ = tx.send(());
        let res = tokio::time::timeout(Duration::from_secs(2), server)
            .await
            .expect("graceful shutdown timed out")
            .expect("join ok");
        assert!(res.is_ok(), "relay server should exit cleanly: {res:?}");
    }

    #[test]
    fn rejection_log_rate_limiter_isolates_reasons_and_reports_suppressed_count() {
        let limiter = RejectionLogRateLimiter::new(Duration::from_secs(60));
        let t0 = std::time::Instant::now();

        assert_eq!(
            limiter.should_log(RejectionLogKind::Unauthorized, t0),
            Some(0)
        );
        assert_eq!(
            limiter.should_log(RejectionLogKind::Unauthorized, t0 + Duration::from_secs(1)),
            None
        );
        assert_eq!(
            limiter.should_log(RejectionLogKind::Unauthorized, t0 + Duration::from_secs(2)),
            None
        );
        // Distinct rejection reason is never suppressed by Unauthorized flood.
        assert_eq!(
            limiter.should_log(RejectionLogKind::InvalidPubkey, t0 + Duration::from_secs(2)),
            Some(0)
        );
        // Once the window elapses, next log reports exact suppressed count.
        assert_eq!(
            limiter.should_log(RejectionLogKind::Unauthorized, t0 + Duration::from_secs(61)),
            Some(2)
        );
    }
}
