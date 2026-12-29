//! HTTP/WebSocket daemon server, E2EE/Relay transport, authentication, exhaustive security
//! policy, tracked session management, and modular RPC dispatch.

pub(crate) mod auth;
pub(crate) mod catalog_cache;
pub(crate) mod command_expansion;
pub(crate) mod policy;
pub(crate) mod relay;
mod rpc_agents;
mod rpc_collab;
mod rpc_fleet;
mod rpc_tools;
mod rpc_workspace;
pub(crate) mod runtime;
pub(crate) mod session;
pub(crate) mod upgrade;

#[cfg(test)]
mod tests;

use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use axum::{
    Router,
    body::Body,
    extract::{
        DefaultBodyLimit, State,
        ws::{
            Message as AxumWsMsg, WebSocket, WebSocketUpgrade, rejection::WebSocketUpgradeRejection,
        },
    },
    http::{HeaderMap, Request, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use futures_util::{SinkExt, StreamExt};
use orbit_protocol::{DIRECT_BIN_MEDIA, MeshScope, TerminalBinaryFrame, WireMessage};
use orbit_relay_transport::redact_relay_url;
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::Message as TungMsg;
use tracing::{info, warn};

use crate::{DaemonConfig, DaemonPersistedConfig, DaemonRuntime, telemetry};

#[cfg(unix)]
use self::auth::enforce_unix_permissions;
use self::auth::{
    SessionAuth, ensure_private_dir, extract_bearer_token, validate_request_origin,
    verify_bearer_token,
};
use self::relay::{
    DIRECT_E2EE_HANDSHAKE_SEM, axum_msg_to_tung, serve_e2ee_ws_transport, tung_msg_to_axum,
};
use self::session::{
    MediaOutboundFrame, MediaStreamRegistry, SessionExitReason, SessionFrame, SessionMediaChannels,
    encode_wire_frame_direct, extract_request_id_from_malformed_json,
    extract_request_id_from_malformed_zstd, format_concise_wire_decode_error,
    run_supervised_client_session_with_media,
};

pub(crate) const DIRECT_BIN_ZSTD_WIRE: u8 = 0x00;

/// Header carrying the host pairing secret for loopback-only internal control RPCs
/// (`POST /internal/shutdown`) issued by the local `orbit` CLI / service manager.
pub(crate) const PAIRING_SECRET_HEADER: &str = "x-orbit-pairing-secret";

/// Per-runtime latch fired by the authenticated `POST /internal/shutdown` RPC. Awaited by
/// [`run_daemon_until_with_web`] alongside the caller-provided shutdown future so the full
/// graceful sequence (cursor flush, browser/LSP/keep-awake teardown) runs cleanly.
#[derive(Clone)]
pub(crate) struct GracefulShutdownTrigger {
    tx: Arc<tokio::sync::watch::Sender<bool>>,
}

impl Default for GracefulShutdownTrigger {
    fn default() -> Self {
        Self {
            tx: Arc::new(tokio::sync::watch::channel(false).0),
        }
    }
}

impl GracefulShutdownTrigger {
    /// Fire the latch (idempotent). Also wakes the process-wide signal waiter used by
    /// [`wait_daemon_shutdown_signal`].
    pub(crate) fn trigger(&self) {
        self.tx.send_replace(true);
        request_process_graceful_shutdown();
    }

    pub(crate) fn is_triggered(&self) -> bool {
        *self.tx.borrow()
    }

    /// Resolve once [`Self::trigger`] has been called (immediately if it already was).
    pub(crate) async fn wait(&self) {
        let mut rx = self.tx.subscribe();
        if rx.wait_for(|fired| *fired).await.is_err() {
            std::future::pending::<()>().await;
        }
    }
}

static PROCESS_GRACEFUL_SHUTDOWN: std::sync::LazyLock<tokio::sync::watch::Sender<bool>> =
    std::sync::LazyLock::new(|| tokio::sync::watch::channel(false).0);

fn request_process_graceful_shutdown() {
    PROCESS_GRACEFUL_SHUTDOWN.send_replace(true);
}

async fn wait_process_graceful_shutdown() {
    let mut rx = PROCESS_GRACEFUL_SHUTDOWN.subscribe();
    if rx.wait_for(|fired| *fired).await.is_err() {
        std::future::pending::<()>().await;
    }
}

/// Authorize a loopback internal control request: `Authorization: Bearer <mcp-token>` OR
/// `X-Orbit-Pairing-Secret: <pairing-secret>`, both compared in constant time and failing
/// closed on empty secrets or duplicated headers.
pub(crate) fn authorize_internal_control(
    headers: &HeaderMap,
    mcp_token: &str,
    pairing_secret: Option<&str>,
) -> bool {
    if verify_bearer_token(headers, mcp_token) {
        return true;
    }
    let Some(expected) = pairing_secret.filter(|s| !s.is_empty()) else {
        return false;
    };
    let mut values = headers.get_all(PAIRING_SECRET_HEADER).iter();
    let (Some(first), None) = (values.next(), values.next()) else {
        return false;
    };
    let Ok(provided) = first.to_str() else {
        return false;
    };
    let provided = provided.trim();
    !provided.is_empty() && orbit_crypto::constant_time_eq(expected.as_bytes(), provided.as_bytes())
}

pub const DAEMON_ADDR_FILENAME: &str = "daemon.addr";
pub const DAEMON_LOCK_FILENAME: &str = "daemon.lock";
pub const DAEMON_PID_FILENAME: &str = "daemon.pid";
pub const DAEMON_RELAY_FILENAME: &str = "daemon.relay";

pub(crate) fn write_live_relay_file(home_dir: &Path, relay_url: Option<&str>) {
    let relay_file = home_dir.join(DAEMON_RELAY_FILENAME);
    match relay_url.map(str::trim).filter(|s| !s.is_empty()) {
        Some(url) => {
            if std::fs::write(&relay_file, format!("{url}\n")).is_ok() {
                #[cfg(unix)]
                let _ = enforce_unix_permissions(&relay_file, 0o600);
            }
        }
        None => {
            let _ = std::fs::remove_file(&relay_file);
        }
    }
}

/// Read the active live Relay URL from `$ORBIT_HOME/daemon.relay` (covers foreground `--relay` flags).
pub fn read_live_daemon_relay(home_dir: &Path) -> Option<String> {
    let raw = std::fs::read_to_string(home_dir.join(DAEMON_RELAY_FILENAME)).ok()?;
    let trimmed = raw.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

pub(crate) struct DaemonInstanceLockGuard {
    _file: std::fs::File,
    home_dir: PathBuf,
}

impl DaemonInstanceLockGuard {
    pub(crate) fn acquire(home_dir: &Path) -> anyhow::Result<Self> {
        use std::io::Write;
        ensure_private_dir(home_dir)?;
        let lock_path = home_dir.join(DAEMON_LOCK_FILENAME);
        let mut lock_opts = std::fs::OpenOptions::new();
        lock_opts.read(true).write(true).create(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            lock_opts.mode(0o600);
        }
        let mut file = lock_opts.open(&lock_path)?;
        file.try_lock().map_err(|err| {
            let existing_pid = std::fs::read_to_string(home_dir.join(DAEMON_PID_FILENAME))
                .ok()
                .and_then(|s| s.trim().split(':').next()?.parse::<u32>().ok());
            anyhow::anyhow!(
                "another orbit daemon instance is already running for {}{} ({err})",
                home_dir.display(),
                existing_pid
                    .map(|pid| format!(" (pid {pid})"))
                    .unwrap_or_default()
            )
        })?;
        let _ = file.set_len(0);
        let _ = writeln!(file, "{}", std::process::id());
        let _ = file.flush();
        let pid_path = home_dir.join(DAEMON_PID_FILENAME);
        let record = std::process::id().to_string();
        let mut tmp = tempfile::NamedTempFile::new_in(home_dir)?;
        writeln!(tmp, "{record}")?;
        tmp.persist(pid_path)?;
        Ok(Self {
            _file: file,
            home_dir: home_dir.to_path_buf(),
        })
    }
}

impl Drop for DaemonInstanceLockGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(self.home_dir.join(DAEMON_PID_FILENAME));
        let _ = std::fs::remove_file(self.home_dir.join(DAEMON_RELAY_FILENAME));
    }
}

pub(crate) fn write_live_addr_files(home_dir: &Path, bound_addr: SocketAddr) {
    let addr_file = home_dir.join(DAEMON_ADDR_FILENAME);
    let _ = std::fs::write(&addr_file, format!("{bound_addr}\n"));
    let port_file = home_dir.join("daemon-port");
    let _ = std::fs::write(&port_file, format!("{}\n", bound_addr.port()));
    #[cfg(unix)]
    {
        let _ = enforce_unix_permissions(&addr_file, 0o600);
        let _ = enforce_unix_permissions(&port_file, 0o600);
    }
}

/// Read the active bound local Daemon `SocketAddr` from `$ORBIT_HOME/daemon.addr`.
pub fn read_live_daemon_addr(home_dir: &Path) -> Option<SocketAddr> {
    let raw = std::fs::read_to_string(home_dir.join(DAEMON_ADDR_FILENAME)).ok()?;
    let addr = raw.trim().parse::<SocketAddr>().ok()?;
    (addr.port() > 0).then_some(addr)
}

/// Read the active local Daemon port (prefers `$ORBIT_HOME/daemon.addr`, then `daemon-port`, `config.json`, or `6868`).
pub fn read_live_daemon_port(home_dir: &Path) -> u16 {
    if let Some(addr) = read_live_daemon_addr(home_dir) {
        return addr.port();
    }
    if let Ok(raw) = std::fs::read_to_string(home_dir.join("daemon-port"))
        && let Ok(port) = raw.trim().parse::<u16>()
        && port > 0
    {
        return port;
    }
    DaemonPersistedConfig::load(home_dir)
        .listen_addr
        .map(|a| a.port())
        .filter(|&p| p > 0)
        .unwrap_or(6868)
}

pub(crate) fn build_http_router(runtime: Arc<DaemonRuntime>, web: Option<Router>) -> Router {
    let im_webhook_routes = Router::new()
        .route(
            "/im/lark/{channel_id}",
            post(crate::im_channels::lark_webhook_handler),
        )
        .route(
            "/im/slack/{channel_id}",
            post(crate::im_channels::slack_webhook_handler),
        )
        .route(
            "/im/telegram/{channel_id}",
            post(crate::im_channels::telegram_webhook_handler),
        )
        .route(
            "/im/discord/{channel_id}",
            post(crate::im_channels::discord_webhook_handler),
        )
        .layer(axum::extract::DefaultBodyLimit::max(
            crate::im_channels::MAX_WEBHOOK_BODY_BYTES,
        ));

    let app = Router::new()
        .route("/health", get(healthz_handler))
        .route("/healthz", get(healthz_handler))
        .route("/metrics", get(metrics_handler))
        .route("/ws", get(ws_handler))
        .route("/ws/e2ee", get(ws_e2ee_handler))
        .route("/mcp/agents", post(crate::mcp::mcp_agents_handler))
        .route(
            "/internal/pre-tool-use",
            post(internal_pre_tool_use_handler),
        )
        .route("/internal/shutdown", post(internal_shutdown_handler))
        .route(
            "/webhooks/{trigger_id}",
            post(crate::triggers::webhook_ingress_handler).layer(DefaultBodyLimit::max(
                crate::triggers::MAX_WEBHOOK_BODY_BYTES,
            )),
        )
        .merge(im_webhook_routes);
    let app = match web {
        Some(assets) => app
            .layer(axum::Extension(ServingWeb))
            .fallback_service(assets),
        None => app.fallback(not_found_fallback),
    };
    app.layer(axum::middleware::from_fn_with_state(
        Arc::clone(&runtime),
        service_reverse_proxy_host_middleware,
    ))
    .with_state(runtime)
}

/// Intercept requests targeting a registered `*.localhost` workspace service BEFORE daemon routes
/// (`/ws`, `/healthz`, etc.) so Webpack/Vite/Next.js HMR endpoints on `/ws` proxy cleanly.
async fn service_reverse_proxy_host_middleware(
    State(runtime): State<Arc<DaemonRuntime>>,
    req: Request<Body>,
    next: axum::middleware::Next,
) -> Response {
    let mut host_iter = req.headers().get_all(axum::http::header::HOST).iter();
    let first_host = host_iter.next();
    if host_iter.next().is_some() {
        return (
            StatusCode::BAD_REQUEST,
            "Multiple Host headers are not allowed",
        )
            .into_response();
    }
    if let Some(host_val) = first_host.and_then(|v| v.to_str().ok())
        && let Some(auth) = runtime
            .orchestrator
            .scripts
            .resolve_proxy_service(host_val)
            .await
    {
        let listen_port = *runtime.listen_port.read().await;
        let expected_port = auth
            .advertised_port
            .or_else(|| (listen_port > 0).then_some(listen_port));
        let expected_host = auth.proxy_host.clone().unwrap_or_else(|| {
            crate::workspace_runtime::parse_http_host_header(host_val)
                .map(|(h, _)| h)
                .unwrap_or_else(|| host_val.to_ascii_lowercase())
        });
        let authority = crate::workspace_runtime::PreviewAuthority::DotLocalhost {
            host: expected_host,
            expected_port,
        };
        return runtime
            .orchestrator
            .scripts
            .proxy_http_request_authorized(&auth, &authority, req)
            .await;
    }
    next.run(req).await
}

async fn not_found_fallback() -> Response {
    (StatusCode::NOT_FOUND, "Not Found").into_response()
}

pub async fn run_daemon(config: DaemonConfig) -> anyhow::Result<()> {
    run_daemon_until_with_web(config, None, None, wait_daemon_shutdown_signal()).await
}

pub async fn run_daemon_until(
    config: DaemonConfig,
    exporter: Option<Arc<telemetry::Exporter>>,
    shutdown: impl std::future::Future<Output = ()> + Send + 'static,
) -> anyhow::Result<()> {
    run_daemon_until_with_web(config, exporter, None, shutdown).await
}

const PORT_BIND_RETRY_ATTEMPTS: usize = 5;
const PORT_BIND_RETRY_DELAY: Duration = Duration::from_millis(200);

async fn occupied_by_other_orbit_daemon(requested: SocketAddr, self_host_id: &str) -> bool {
    let probe_ip = if requested.ip().is_unspecified() {
        if requested.is_ipv6() {
            std::net::IpAddr::V6(std::net::Ipv6Addr::LOCALHOST)
        } else {
            std::net::IpAddr::V4(std::net::Ipv4Addr::LOCALHOST)
        }
    } else {
        requested.ip()
    };
    let probe_addr = SocketAddr::new(probe_ip, requested.port());
    let Ok(client) = reqwest::Client::builder()
        .no_proxy()
        .timeout(Duration::from_millis(300))
        .build()
    else {
        return false;
    };
    let Ok(resp) = client
        .get(format!("http://{probe_addr}/healthz"))
        .send()
        .await
    else {
        return false;
    };
    if !resp.status().is_success() {
        return false;
    }
    let Ok(body) = resp.json::<serde_json::Value>().await else {
        return false;
    };
    body.get("host_id")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .is_some_and(|hid| !hid.is_empty() && hid != self_host_id)
}

pub(crate) async fn bind_daemon_listener(
    requested: SocketAddr,
    home_dir: &Path,
    self_host_id: &str,
    persisted_listen_addr: Option<SocketAddr>,
    explicit_listen: bool,
    retry_attempts: usize,
    retry_delay: Duration,
) -> anyhow::Result<tokio::net::TcpListener> {
    let mut last_err = match tokio::net::TcpListener::bind(requested).await {
        Ok(l) => return Ok(l),
        Err(e) if e.kind() == std::io::ErrorKind::AddrInUse && requested.port() != 0 => e,
        Err(e) => return Err(e.into()),
    };

    // Short retry absorbs graceful hot-restart / TIME_WAIT handoffs without drifting off 6868.
    for _ in 0..retry_attempts {
        tokio::time::sleep(retry_delay).await;
        match tokio::net::TcpListener::bind(requested).await {
            Ok(l) => return Ok(l),
            Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
                last_err = e;
            }
            Err(e) => return Err(e.into()),
        }
    }

    if explicit_listen {
        anyhow::bail!(
            "explicit daemon listen address {requested} is already occupied by another process ({last_err})"
        );
    }

    // Only persist an auto-isolated fallback port into `config.json` for brand-new multi-user
    // installations where another Orbit daemon already owns `requested`. Already-configured single
    // users (or transient non-Orbit conflicts) fall back ephemerally via `daemon.addr` so the next
    // restart automatically returns to the configured port (e.g. `6868`).
    let persist_isolation = persisted_listen_addr.is_none()
        && occupied_by_other_orbit_daemon(requested, self_host_id).await;

    for candidate_port in 6868u16..=6999 {
        if candidate_port == requested.port() {
            continue;
        }
        let addr = SocketAddr::new(requested.ip(), candidate_port);
        if let Ok(l) = tokio::net::TcpListener::bind(addr).await {
            if persist_isolation {
                warn!(
                    requested = %requested,
                    rebound = %addr,
                    "Requested port already in use by another Orbit daemon; automatically isolated and persisted free port"
                );
                DaemonPersistedConfig::update(home_dir, |cfg| cfg.listen_addr = Some(addr))?;
            } else {
                warn!(
                    requested = %requested,
                    rebound = %addr,
                    "Requested port temporarily in use; bound ephemeral fallback port without overwriting configured listen_addr"
                );
            }
            return Ok(l);
        }
    }

    Err(last_err.into())
}

pub async fn run_daemon_until_with_web(
    config: DaemonConfig,
    exporter: Option<Arc<telemetry::Exporter>>,
    web: Option<Router>,
    shutdown: impl std::future::Future<Output = ()> + Send + 'static,
) -> anyhow::Result<()> {
    run_daemon_until_with_maintenance(config, exporter, web, shutdown, |_| std::future::pending())
        .await
}

/// Run optional host maintenance in the server's lifetime. Dropping the server
/// cancels pending work; a completed maintenance task cannot stop the daemon.
pub async fn run_daemon_until_with_maintenance<F>(
    config: DaemonConfig,
    exporter: Option<Arc<telemetry::Exporter>>,
    web: Option<Router>,
    shutdown: impl std::future::Future<Output = ()> + Send + 'static,
    maintenance: impl FnOnce(Arc<DaemonRuntime>) -> F,
) -> anyhow::Result<()>
where
    F: std::future::Future<Output = ()> + Send + 'static,
{
    let _instance_lock = DaemonInstanceLockGuard::acquire(&config.home_dir)?;
    crate::browser::BrowserManager::sweep_stale_profiles_if_owner_dead(&config.home_dir);
    let persisted = DaemonPersistedConfig::load(&config.home_dir);
    let effective_relay = config.relay_url.or_else(|| persisted.relay_url.clone());
    let cleaned_sockets =
        orbit_shim::cleanup_stale_shim_sockets(&config.home_dir.join("shims")).await;
    if cleaned_sockets > 0 {
        info!(
            removed = cleaned_sockets,
            "Cleaned up stale shim sockets from previous runs"
        );
    }
    let runtime = DaemonRuntime::bootstrap(&config.home_dir).await?;
    if let Some(handle) = exporter {
        let _ = runtime.exporter.set(handle);
    }
    let listener = bind_daemon_listener(
        config.listen_addr,
        &config.home_dir,
        &runtime.host_info.host_id,
        persisted.listen_addr,
        config.explicit_listen,
        PORT_BIND_RETRY_ATTEMPTS,
        PORT_BIND_RETRY_DELAY,
    )
    .await?;
    let bound_addr = listener.local_addr()?;
    runtime.activate_server(bound_addr).await;

    let (ipc_shutdown_tx, ipc_shutdown_rx) = tokio::sync::watch::channel(false);
    let ipc_accept_task = match orbit_os_ipc::OsIpcListener::bind(&config.home_dir) {
        Ok(ipc_listener) => {
            info!(
                ipc = %ipc_listener.endpoint_display(),
                "Orbit local binary IPC fast-path ready"
            );
            Some(tokio::spawn(serve_local_os_ipc_listener(
                ipc_listener,
                Arc::clone(&runtime),
                ipc_shutdown_rx,
            )))
        }
        Err(orbit_os_ipc::IpcError::PathTooLong(path)) => {
            tracing::debug!(
                path = %path,
                "Skipping local Unix Domain Socket fast-path (ORBIT_HOME path exceeds OS sun_path limit); loopback WS remains active"
            );
            None
        }
        Err(err) => {
            warn!(
                error = %err,
                "Failed to bind local binary IPC fast-path; loopback WS remains active"
            );
            None
        }
    };

    let redacted_relay = effective_relay.as_deref().map(redact_relay_url);

    info!(
        host_id = %runtime.host_info.host_id,
        hostname = %runtime.host_info.hostname,
        providers = ?runtime.host_info.available_providers,
        listen = %bound_addr,
        mcp_url = %format!("http://127.0.0.1:{}/mcp/agents", bound_addr.port()),
        relay = ?redacted_relay,
        "Orbit Daemon ready"
    );
    info!(
        host_id = %runtime.host_info.host_id,
        "Run `orbit pair` to print this host's Multi-Host pairing URI"
    );

    if let Some(relay_url) = effective_relay {
        let _ = runtime.set_outbound_relay(Some(relay_url), false).await;
    }

    let runtime_shutdown = runtime.clone();
    let internal_trigger = runtime.graceful_shutdown.clone();
    let background = maintenance(runtime.clone());
    let app = build_http_router(runtime, web);
    axum::serve(
        listener,
        app.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(async move {
        tokio::select! {
            () = shutdown => {}
            () = async {background.await; std::future::pending::<()>().await} => {}
            () = internal_trigger.wait() => {
                info!("Graceful daemon shutdown requested via loopback /internal/shutdown RPC");
            }
        }
        let _ = ipc_shutdown_tx.send(true);
        if let Some(handle) = ipc_accept_task {
            let _ = tokio::time::timeout(Duration::from_millis(500), handle).await;
        }
        runtime_shutdown.shutdown_outbound_relay().await;
        runtime_shutdown.orchestrator.flush_all_shim_cursors().await;
        runtime_shutdown.orchestrator.shutdown_worktree_pool().await;
        runtime_shutdown.conditional_timers.shutdown().await;
        runtime_shutdown.goals.shutdown_all().await;
        runtime_shutdown.triggers.shutdown().await;
        runtime_shutdown.workflows.shutdown_all().await;
        runtime_shutdown.im_channels.shutdown_all().await;
        runtime_shutdown.push.shutdown_all().await;
        runtime_shutdown.lsp.shutdown_all().await;
        runtime_shutdown.browser.shutdown_all().await;
        runtime_shutdown.side_sessions.shutdown_all().await;
        runtime_shutdown.keep_awake.shutdown();
        if let Some(exporter) = runtime_shutdown.exporter.get() {
            exporter.flush_and_shutdown().await;
        }
    })
    .await?;
    Ok(())
}

/// Resolve on the first OS shutdown signal (`SIGTERM` / `SIGINT`) OR an internal
/// graceful-shutdown RPC (`POST /internal/shutdown`).
pub async fn wait_daemon_shutdown_signal() {
    #[cfg(unix)]
    let os_signals = async {
        use tokio::signal::unix::{SignalKind, signal};
        let mut sigterm = signal(SignalKind::terminate()).ok();
        let mut sigint = signal(SignalKind::interrupt()).ok();
        match (sigterm.as_mut(), sigint.as_mut()) {
            (Some(t), Some(i)) => {
                tokio::select! {
                    _ = t.recv() => {}
                    _ = i.recv() => {}
                }
            }
            (Some(t), None) => {
                let _ = t.recv().await;
            }
            (None, Some(i)) => {
                let _ = i.recv().await;
            }
            (None, None) => {
                let _ = tokio::signal::ctrl_c().await;
            }
        }
    };
    #[cfg(not(unix))]
    let os_signals = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    tokio::select! {
        () = os_signals => {}
        () = wait_process_graceful_shutdown() => {}
    }
}

/// Spawn an embedded Daemon on a dynamic local port (ideal for integration tests & local attach).
pub async fn spawn_embedded_daemon(
    home_dir: PathBuf,
    relay_url: Option<String>,
) -> anyhow::Result<(SocketAddr, Arc<DaemonRuntime>)> {
    let runtime = DaemonRuntime::bootstrap(&home_dir).await?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    runtime.activate_server(addr).await;

    if let Ok(ipc_listener) = orbit_os_ipc::OsIpcListener::bind(&home_dir) {
        let (ipc_tx, ipc_rx) = tokio::sync::watch::channel(false);
        let rt_weak = Arc::downgrade(&runtime);
        let rt_ipc = Arc::clone(&runtime);
        // Shut down the embedded IPC listener automatically once all external `Arc<DaemonRuntime>`
        // owners drop (keep only a `Weak` inside the watchdog so `serve_local_os_ipc_listener`
        // doesn't keep itself alive forever).
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_millis(250)).await;
                if rt_weak.strong_count() <= 1 {
                    let _ = ipc_tx.send(true);
                    break;
                }
            }
        });
        tokio::spawn(async move {
            serve_local_os_ipc_listener(ipc_listener, rt_ipc, ipc_rx).await;
        });
    }

    if let Some(r_url) = relay_url {
        let _ = runtime.set_outbound_relay(Some(r_url), false).await;
    }

    let app = build_http_router(runtime.clone(), None);
    tokio::spawn(async move {
        let _ = axum::serve(
            listener,
            app.into_make_service_with_connect_info::<SocketAddr>(),
        )
        .await;
    });

    Ok((addr, runtime))
}

#[derive(serde::Deserialize)]
struct InternalPreToolUseReq {
    agent_id: String,
    tool_name: String,
    #[serde(default)]
    tool_input: serde_json::Value,
    #[serde(default)]
    tool_use_id: Option<String>,
}

async fn internal_pre_tool_use_handler(
    State(rt): State<Arc<DaemonRuntime>>,
    axum::extract::ConnectInfo(peer): axum::extract::ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    axum::Json(body): axum::Json<InternalPreToolUseReq>,
) -> axum::response::Response {
    if !peer.ip().is_loopback()
        || validate_request_origin(&headers).is_err()
        || !verify_bearer_token(&headers, &rt.mcp_token)
    {
        return StatusCode::UNAUTHORIZED.into_response();
    }
    if let Some(reason) = rt
        .orchestrator
        .evaluate_claude_pre_tool_use(
            &body.agent_id,
            &body.tool_name,
            &body.tool_input,
            body.tool_use_id.as_deref(),
        )
        .await
    {
        return axum::Json(serde_json::json!({
            "decision": "deny",
            "reason": reason
        }))
        .into_response();
    }
    axum::Json(serde_json::json!({ "decision": "allow" })).into_response()
}

/// `POST /internal/shutdown`: loopback-only, authenticated graceful shutdown RPC used by the
/// local CLI / service supervisor.
async fn internal_shutdown_handler(
    State(rt): State<Arc<DaemonRuntime>>,
    axum::extract::ConnectInfo(peer): axum::extract::ConnectInfo<SocketAddr>,
    headers: HeaderMap,
) -> axum::response::Response {
    let pairing_secret = rt.active_pairing_secret();
    if !peer.ip().is_loopback()
        || validate_request_origin(&headers).is_err()
        || !authorize_internal_control(&headers, &rt.mcp_token, pairing_secret.as_deref())
    {
        warn!(peer = %peer, "Rejected unauthorized /internal/shutdown request");
        return StatusCode::UNAUTHORIZED.into_response();
    }
    if !rt.graceful_shutdown.is_triggered() {
        info!(peer = %peer, "Accepted authenticated /internal/shutdown request");
    }
    rt.graceful_shutdown.trigger();
    axum::Json(serde_json::json!({ "ok": true, "shutting_down": true })).into_response()
}

async fn metrics_handler(
    State(rt): State<Arc<DaemonRuntime>>,
    axum::extract::ConnectInfo(peer): axum::extract::ConnectInfo<SocketAddr>,
    headers: HeaderMap,
) -> axum::response::Response {
    if !peer.ip().is_loopback()
        || validate_request_origin(&headers).is_err()
        || !rt
            .active_pairing_secret()
            .is_some_and(|s| verify_bearer_token(&headers, &s))
    {
        return StatusCode::FORBIDDEN.into_response();
    }
    let agents = rt.orchestrator.list_live_agent_ids().await.len() as u64;
    let store = rt.store.clone();
    let home = rt.home_dir.clone();
    let rpc = rt.rpc_count.load(std::sync::atomic::Ordering::Relaxed);
    match tokio::task::spawn_blocking(move || -> anyhow::Result<String> {
        let shims = std::fs::read_dir(home.join("shims"))?
            .flatten()
            .filter(|f| f.path().extension().is_some_and(|s| s == "sock"))
            .count() as u64;
        Ok(telemetry::openmetrics([
            agents,
            shims,
            store.audit_count(Some("permission"), Some("allow"))?
                + store.audit_count(Some("permission"), Some("allow_always"))?,
            store.audit_count(Some("permission"), Some("deny"))?,
            store.audit_count(Some("egress"), Some("block"))?,
            store.audit_count(None, None)?,
            rpc,
            store.audit_count(Some("compaction"), None)?,
        ]))
    })
    .await
    {
        Ok(Ok(s)) => (
            [(
                axum::http::header::CONTENT_TYPE,
                "application/openmetrics-text; version=1.0.0; charset=utf-8",
            )],
            s,
        )
            .into_response(),
        _ => StatusCode::INTERNAL_SERVER_ERROR.into_response(),
    }
}

async fn healthz_handler(State(runtime): State<Arc<DaemonRuntime>>) -> impl IntoResponse {
    axum::Json(serde_json::json!({
        "status": "ok",
        "host_id": runtime.host_info.host_id,
        "version": runtime.host_info.daemon_version,
    }))
}

#[derive(Clone, Copy)]
struct ServingWeb;

fn same_web_origin(headers: &HeaderMap) -> bool {
    use axum::http::{
        Uri,
        header::{HOST, ORIGIN},
    };
    let mut origins = headers.get_all(ORIGIN).iter();
    let mut hosts = headers.get_all(HOST).iter();
    let Some(origin) = origins.next().and_then(|h| h.to_str().ok()) else {
        return false;
    };
    let Some(host) = hosts.next().and_then(|h| h.to_str().ok()) else {
        return false;
    };
    let Ok(uri) = origin.parse::<Uri>() else {
        return false;
    };
    origins.next().is_none()
        && hosts.next().is_none()
        && matches!(uri.scheme_str(), Some("http" | "https"))
        && uri
            .authority()
            .is_some_and(|a| a.as_str().eq_ignore_ascii_case(host))
        && origin
            .strip_prefix("https://")
            .or_else(|| origin.strip_prefix("http://"))
            .is_some_and(|a| a.eq_ignore_ascii_case(host))
}

/// Direct Noise_NKpsk0 E2EE WebSocket endpoint (`/ws/e2ee`) used by Peer-Bridged multi-hop
/// tunneling over LAN / SSH so intermediate bridge Daemons never see plaintext.
async fn ws_e2ee_handler(
    headers: HeaderMap,
    serving: Option<axum::Extension<ServingWeb>>,
    State(runtime): State<Arc<DaemonRuntime>>,
    ws: Result<WebSocketUpgrade, WebSocketUpgradeRejection>,
) -> Response {
    if let Err(status) = validate_request_origin(&headers)
        && !(serving.is_some() && same_web_origin(&headers))
    {
        warn!(
            origin = ?headers.get(axum::http::header::ORIGIN),
            "Rejected /ws/e2ee request due to disallowed Origin header"
        );
        return (status, "Forbidden Origin").into_response();
    }
    if runtime.active_pairing_secret().is_none() {
        warn!("Rejected /ws/e2ee upgrade: persisted pairing-secret is missing (fail-closed)");
        return (StatusCode::UNAUTHORIZED, "Unauthorized").into_response();
    }
    let Ok(permit) = Arc::clone(&DIRECT_E2EE_HANDSHAKE_SEM).try_acquire_owned() else {
        return (StatusCode::SERVICE_UNAVAILABLE, "Busy").into_response();
    };
    match ws {
        Ok(upgrade) => upgrade
            .max_frame_size(orbit_protocol::MAX_WS_FRAME_BYTES)
            .max_message_size(orbit_protocol::MAX_WS_FRAME_BYTES)
            .on_upgrade(move |socket| async move {
                handle_direct_e2ee_socket(socket, runtime, permit).await;
            })
            .into_response(),
        Err(rejection) => rejection.into_response(),
    }
}

async fn handle_direct_e2ee_socket(
    socket: WebSocket,
    runtime: Arc<DaemonRuntime>,
    handshake_permit: tokio::sync::OwnedSemaphorePermit,
) {
    let Ok(priv_bytes) = runtime.keypair.private_bytes() else {
        return;
    };
    let (raw_sink, raw_stream) = socket.split();
    let sink = Box::pin(futures_util::sink::unfold(
        raw_sink,
        |mut s, msg: TungMsg| async move {
            s.send(tung_msg_to_axum(msg)).await?;
            Ok::<_, axum::Error>(s)
        },
    ));
    let stream = raw_stream.map(|res| res.map(axum_msg_to_tung));
    if let Err(err) = serve_e2ee_ws_transport(
        runtime,
        sink,
        stream,
        priv_bytes,
        "direct_e2ee",
        Some(handshake_permit),
    )
    .await
    {
        tracing::debug!(error = %err, "direct /ws/e2ee session ended");
    }
}

// --- Direct Axum WebSocket Handler ---

async fn ws_handler(
    headers: HeaderMap,
    State(runtime): State<Arc<DaemonRuntime>>,
    ws: Result<WebSocketUpgrade, WebSocketUpgradeRejection>,
) -> Response {
    if let Err(status) = validate_request_origin(&headers) {
        warn!(
            origin = ?headers.get(axum::http::header::ORIGIN),
            "Rejected /ws request due to disallowed Origin header"
        );
        return (status, "Forbidden Origin").into_response();
    }

    let Some(expected_secret) = runtime.active_pairing_secret() else {
        warn!(
            "Rejected /ws upgrade request: persisted pairing-secret is missing or malformed (fail-closed)"
        );
        return (StatusCode::UNAUTHORIZED, "Unauthorized").into_response();
    };
    let Some(provided_token) = extract_bearer_token(&headers) else {
        warn!("Rejected unauthenticated /ws upgrade request");
        return (StatusCode::UNAUTHORIZED, "Unauthorized").into_response();
    };
    let session_auth = if !expected_secret.is_empty()
        && orbit_crypto::constant_time_eq(expected_secret.as_bytes(), provided_token.as_bytes())
    {
        SessionAuth::Master {
            secret: expected_secret,
        }
    } else {
        let store = Arc::clone(&runtime.store);
        let tok_secret = provided_token.clone();
        let now = chrono::Utc::now();
        let found = tokio::task::spawn_blocking(move || {
            let tok = store
                .find_active_mesh_token_by_secret(&tok_secret, now)
                .ok()
                .flatten()?;
            let _ = store.touch_mesh_token_last_used(&tok.token_id, now);
            Some(tok)
        })
        .await
        .ok()
        .flatten();
        match found {
            Some(tok) => match MeshScope::new(tok.mesh_id.clone(), tok.allowed_host_ids.clone()) {
                Some(scope) => SessionAuth::MeshToken {
                    token_id: tok.token_id,
                    secret: provided_token,
                    scope,
                    expires_at: tok.expires_at,
                },
                None => {
                    warn!("Rejected /ws upgrade request: invalid scoped mesh token");
                    return (StatusCode::UNAUTHORIZED, "Unauthorized").into_response();
                }
            },
            None => {
                warn!("Rejected unauthenticated /ws upgrade request");
                return (StatusCode::UNAUTHORIZED, "Unauthorized").into_response();
            }
        }
    };

    match ws {
        Ok(upgrade) => upgrade
            .max_frame_size(orbit_protocol::MAX_WS_FRAME_BYTES)
            .max_message_size(orbit_protocol::MAX_WS_FRAME_BYTES)
            .on_upgrade(move |socket| handle_direct_socket(socket, runtime, session_auth))
            .into_response(),
        Err(rejection) => rejection.into_response(),
    }
}

async fn handle_direct_socket(socket: WebSocket, runtime: Arc<DaemonRuntime>, auth: SessionAuth) {
    let (mut sink, mut stream) = socket.split();
    let (in_tx, in_rx) = mpsc::channel::<SessionFrame>(256);
    let (out_tx, mut out_rx) = mpsc::channel::<SessionFrame>(256);
    let (media_fast_tx, mut media_fast_rx) = mpsc::channel::<MediaOutboundFrame>(64);
    let (media_bulk_tx, mut media_bulk_rx) = mpsc::channel::<MediaOutboundFrame>(64);
    let media_streams = Arc::new(MediaStreamRegistry::default());
    let media_channels = SessionMediaChannels {
        fast_tx: media_fast_tx,
        bulk_tx: media_bulk_tx,
        streams: Arc::clone(&media_streams),
    };

    let writer_streams = Arc::clone(&media_streams);
    let writer_task = tokio::spawn(async move {
        let mut fast_closed = false;
        let mut bulk_closed = false;
        loop {
            let ws_msg = tokio::select! {
                biased;
                maybe_ctrl = out_rx.recv() => {
                    let Some(frame) = maybe_ctrl else { break; };
                    match frame {
                        SessionFrame::Wire { msg, zstd } => match encode_wire_frame_direct(msg, zstd).await {
                            Some(encoded) => encoded,
                            None => continue,
                        },
                        SessionFrame::SharedTimelineLive { shared, zstd } => {
                            let est = self::session::estimate_timeline_payload_bytes(&shared.payload);
                            match shared
                                .encode_direct_with(zstd, est, |ev| WireMessage::TimelineLive {
                                    event: Box::new(ev),
                                })
                                .await
                            {
                                Some(encoded) => encoded,
                                None => continue,
                            }
                        }
                        SessionFrame::SharedSubagentTimelineLive { shared, zstd } => {
                            let est = self::session::estimate_timeline_payload_bytes(&shared.payload);
                            match shared
                                .encode_direct_with(zstd, est, |ev| {
                                    WireMessage::ProviderSubagentTimelineLive {
                                        event: Box::new(ev),
                                    }
                                })
                                .await
                            {
                                Some(encoded) => encoded,
                                None => continue,
                            }
                        }
                        SessionFrame::Terminal(t) => AxumWsMsg::Binary(t.encode().into()),
                        SessionFrame::Media(m) => {
                            let enc = m.encode();
                            let mut buf = Vec::with_capacity(1 + enc.len());
                            buf.push(DIRECT_BIN_MEDIA);
                            buf.extend_from_slice(&enc);
                            AxumWsMsg::Binary(buf.into())
                        }
                    }
                }
                maybe_fast = media_fast_rx.recv(), if !fast_closed => {
                    let Some(m) = maybe_fast else {
                        fast_closed = true;
                        continue;
                    };
                    if writer_streams.is_cancelled(m.stream_id) {
                        continue;
                    }
                    let enc = m.frame.encode();
                    let mut buf = Vec::with_capacity(1 + enc.len());
                    buf.push(DIRECT_BIN_MEDIA);
                    buf.extend_from_slice(&enc);
                    AxumWsMsg::Binary(buf.into())
                }
                maybe_bulk = media_bulk_rx.recv(), if !bulk_closed => {
                    let Some(m) = maybe_bulk else {
                        bulk_closed = true;
                        continue;
                    };
                    if writer_streams.is_cancelled(m.stream_id) {
                        continue;
                    }
                    let enc = m.frame.encode();
                    let mut buf = Vec::with_capacity(1 + enc.len());
                    buf.push(DIRECT_BIN_MEDIA);
                    buf.extend_from_slice(&enc);
                    AxumWsMsg::Binary(buf.into())
                }
            };
            if sink.send(ws_msg).await.is_err() {
                break;
            }
        }
        let _ = sink.close().await;
    });

    let err_out_tx = out_tx.clone();
    let reader_task = tokio::spawn(async move {
        while let Some(Ok(msg)) = stream.next().await {
            match msg {
                AxumWsMsg::Text(txt) => match WireMessage::from_json_str(&txt) {
                    Ok(wire) => {
                        if in_tx
                            .send(SessionFrame::Wire {
                                msg: wire,
                                zstd: false,
                            })
                            .await
                            .is_err()
                        {
                            break;
                        }
                    }
                    Err(err) => {
                        let summary = format_concise_wire_decode_error(&err);
                        let request_id = extract_request_id_from_malformed_json(&txt);
                        tracing::warn!(
                            error = %summary,
                            request_id = ?request_id,
                            bytes = txt.len(),
                            "failed to decode direct JSON wire message"
                        );
                        let _ = err_out_tx
                            .send(SessionFrame::Wire {
                                msg: WireMessage::RpcError {
                                    request_id,
                                    code: "invalid_wire_message".to_string(),
                                    message: format!("Failed to decode wire message: {summary}"),
                                },
                                zstd: false,
                            })
                            .await;
                    }
                },
                AxumWsMsg::Binary(bin) if !bin.is_empty() => {
                    if bin[0] == DIRECT_BIN_ZSTD_WIRE {
                        match WireMessage::decode_zstd(&bin[1..]) {
                            Ok(wire) => {
                                if in_tx
                                    .send(SessionFrame::Wire {
                                        msg: wire,
                                        zstd: true,
                                    })
                                    .await
                                    .is_err()
                                {
                                    break;
                                }
                            }
                            Err(err) => {
                                let summary = format_concise_wire_decode_error(&err);
                                let request_id = extract_request_id_from_malformed_zstd(&bin[1..]);
                                tracing::warn!(
                                    error = %summary,
                                    request_id = ?request_id,
                                    bytes = bin.len(),
                                    "failed to decode direct zstd wire message"
                                );
                                let _ = err_out_tx
                                    .send(SessionFrame::Wire {
                                        msg: WireMessage::RpcError {
                                            request_id,
                                            code: "invalid_wire_message".to_string(),
                                            message: format!(
                                                "Failed to decode compressed wire message: {summary}"
                                            ),
                                        },
                                        zstd: false,
                                    })
                                    .await;
                            }
                        }
                    } else if let Ok(term) = TerminalBinaryFrame::decode(&bin)
                        && in_tx.send(SessionFrame::Terminal(term)).await.is_err()
                    {
                        break;
                    }
                }
                AxumWsMsg::Close(_) => break,
                _ => {}
            }
        }
    });

    let exit_reason = run_supervised_client_session_with_media(
        runtime,
        in_rx,
        out_tx,
        Some(media_channels),
        auth,
        None,
    )
    .await;
    reader_task.abort();
    match exit_reason {
        SessionExitReason::Revoked => {
            writer_task.abort();
        }
        SessionExitReason::Normal => {
            let writer_abort = writer_task.abort_handle();
            if tokio::time::timeout(Duration::from_millis(300), writer_task)
                .await
                .is_err()
            {
                writer_abort.abort();
            }
        }
    }
}

// --- Local OS IPC Binary Fast-Path (`$ORBIT_HOME/run/daemon.sock` / Named Pipe) ---

async fn serve_local_os_ipc_listener(
    listener: orbit_os_ipc::OsIpcListener,
    runtime: Arc<DaemonRuntime>,
    mut shutdown_rx: tokio::sync::watch::Receiver<bool>,
) {
    let listener = Arc::new(listener);
    let handshake_sem = Arc::new(tokio::sync::Semaphore::new(64));
    loop {
        tokio::select! {
            res = shutdown_rx.changed() => {
                if res.is_err() || *shutdown_rx.borrow() {
                    break;
                }
            }
            permit_res = Arc::clone(&handshake_sem).acquire_owned() => {
                let Ok(hs_permit) = permit_res else { break; };
                let raw_res = tokio::select! {
                    res = shutdown_rx.changed() => {
                        if res.is_err() || *shutdown_rx.borrow() {
                            break;
                        }
                        continue;
                    }
                    accepted = listener.accept_raw() => accepted,
                };
                let mut raw_stream = match raw_res {
                    Ok(s) => s,
                    Err(err) => {
                        tracing::debug!(error = %err, "local IPC accept failed");
                        tokio::time::sleep(Duration::from_millis(25)).await;
                        continue;
                    }
                };
                let rt = Arc::clone(&runtime);
                tokio::spawn(async move {
                    let Some(expected_secret) = rt.active_pairing_secret() else {
                        return;
                    };
                    if orbit_os_ipc::server_handshake(&mut raw_stream, &expected_secret)
                        .await
                        .is_err()
                    {
                        warn!("Rejected unauthenticated local OS IPC connection");
                        return;
                    }
                    drop(hs_permit);
                    if !rt.pairing_secret_cache.is_current_cached(&expected_secret) {
                        return;
                    }
                    let (r, w) = tokio::io::split(raw_stream);
                    let reader = orbit_os_ipc::IpcFrameReader::new(r);
                    let writer = orbit_os_ipc::IpcFrameWriter::new(w);
                    handle_local_os_ipc_session(
                        reader,
                        writer,
                        rt,
                        SessionAuth::Master {
                            secret: expected_secret,
                        },
                    )
                    .await;
                });
            }
        }
    }
}

async fn handle_local_os_ipc_session<R, W>(
    mut reader: orbit_os_ipc::IpcFrameReader<R>,
    mut writer: orbit_os_ipc::IpcFrameWriter<W>,
    runtime: Arc<DaemonRuntime>,
    auth: SessionAuth,
) where
    R: tokio::io::AsyncRead + Unpin + Send + 'static,
    W: tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let (in_tx, in_rx) = mpsc::channel::<SessionFrame>(256);
    let (out_tx, mut out_rx) = mpsc::channel::<SessionFrame>(256);
    let (media_fast_tx, mut media_fast_rx) = mpsc::channel::<MediaOutboundFrame>(64);
    let (media_bulk_tx, mut media_bulk_rx) = mpsc::channel::<MediaOutboundFrame>(64);
    let media_streams = Arc::new(MediaStreamRegistry::default());
    let media_channels = SessionMediaChannels {
        fast_tx: media_fast_tx,
        bulk_tx: media_bulk_tx,
        streams: Arc::clone(&media_streams),
    };

    let writer_streams = Arc::clone(&media_streams);
    let writer_task = tokio::spawn(async move {
        let mut fast_closed = false;
        let mut bulk_closed = false;
        loop {
            let write_res = tokio::select! {
                biased;
                maybe_ctrl = out_rx.recv() => {
                    let Some(frame) = maybe_ctrl else { break; };
                    match frame {
                        SessionFrame::Wire { msg, .. } => {
                            writer.write_frame(&orbit_os_ipc::IpcFrame::Wire(Box::new(msg))).await
                        }
                        SessionFrame::SharedTimelineLive { shared, .. } => {
                            let tlv = shared.encode_ipc_tlv_with(orbit_protocol::TimelineBinaryFrame::encode_timeline_live_ref);
                            writer.write_raw_tagged(orbit_os_ipc::IPC_TAG_TIMELINE_BINARY, &tlv).await
                        }
                        SessionFrame::SharedSubagentTimelineLive { shared, .. } => {
                            let tlv = shared.encode_ipc_tlv_with(orbit_protocol::TimelineBinaryFrame::encode_subagent_live_ref);
                            writer.write_raw_tagged(orbit_os_ipc::IPC_TAG_TIMELINE_BINARY, &tlv).await
                        }
                        SessionFrame::Terminal(t) => {
                            writer.write_frame(&orbit_os_ipc::IpcFrame::Terminal(t)).await
                        }
                        SessionFrame::Media(m) => {
                            writer.write_frame(&orbit_os_ipc::IpcFrame::Media(m)).await
                        }
                    }
                }
                maybe_fast = media_fast_rx.recv(), if !fast_closed => {
                    let Some(m) = maybe_fast else {
                        fast_closed = true;
                        continue;
                    };
                    if writer_streams.is_cancelled(m.stream_id) {
                        continue;
                    }
                    writer.write_frame(&orbit_os_ipc::IpcFrame::Media(m.frame)).await
                }
                maybe_bulk = media_bulk_rx.recv(), if !bulk_closed => {
                    let Some(m) = maybe_bulk else {
                        bulk_closed = true;
                        continue;
                    };
                    if writer_streams.is_cancelled(m.stream_id) {
                        continue;
                    }
                    writer.write_frame(&orbit_os_ipc::IpcFrame::Media(m.frame)).await
                }
            };
            if write_res.is_err() {
                break;
            }
        }
    });

    let pong_tx = out_tx.clone();
    let reader_task = tokio::spawn(async move {
        loop {
            match reader.read_frame().await {
                Ok(Some(orbit_os_ipc::IpcFrame::Wire(wire))) => {
                    if in_tx
                        .send(SessionFrame::Wire {
                            msg: *wire,
                            zstd: false,
                        })
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                Ok(Some(orbit_os_ipc::IpcFrame::TimelineBinary(tb))) => {
                    if let Some(wire) = tb.into_wire_message()
                        && in_tx
                            .send(SessionFrame::Wire {
                                msg: wire,
                                zstd: false,
                            })
                            .await
                            .is_err()
                    {
                        break;
                    }
                }
                Ok(Some(orbit_os_ipc::IpcFrame::Terminal(term))) => {
                    if in_tx.send(SessionFrame::Terminal(term)).await.is_err() {
                        break;
                    }
                }
                Ok(Some(orbit_os_ipc::IpcFrame::Ping(ts_ms))) => {
                    let _ = pong_tx
                        .send(SessionFrame::Wire {
                            msg: WireMessage::Pong { ts_ms },
                            zstd: false,
                        })
                        .await;
                }
                Ok(Some(orbit_os_ipc::IpcFrame::Media(_)))
                | Ok(Some(orbit_os_ipc::IpcFrame::Pong(_))) => {}
                Ok(None) | Err(_) => break,
            }
        }
    });

    let exit_reason = run_supervised_client_session_with_media(
        runtime,
        in_rx,
        out_tx,
        Some(media_channels),
        auth,
        None,
    )
    .await;
    reader_task.abort();
    match exit_reason {
        SessionExitReason::Revoked => {
            writer_task.abort();
        }
        SessionExitReason::Normal => {
            let writer_abort = writer_task.abort_handle();
            if tokio::time::timeout(Duration::from_millis(300), writer_task)
                .await
                .is_err()
            {
                writer_abort.abort();
            }
        }
    }
}
