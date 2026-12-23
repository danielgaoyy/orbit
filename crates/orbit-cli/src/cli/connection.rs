//! Unified Orbit CLI connection layer: shared HTTP pools, single `OrbitClient` RPC dispatcher
//! backed by `WireMessage::response_request_id()`, endpoint/secret resolution, read-only local
//! identity inspection, and shared session-mode authority resolution.

use std::net::SocketAddr;
use std::path::Path;
use std::sync::OnceLock;
use std::time::Duration;

use orbit_client_core::{
    ClientCoreError, ClientInboundEvent, HostConnectionState, HostRouteMode, HostSessionHandle,
    SavedHostProfile, connect_direct, connect_direct_verified, connect_smart,
};
use orbit_crypto::{HostIdentityKeypair, PairingOffer};
use orbit_daemon::advertised_direct_endpoints_for_listen;
use orbit_protocol::{AgentSummary, HostInfo, SessionMode, WireMessage};
use uuid::Uuid;

use crate::cli::CliMode;
use crate::service::{PortOwnership, connectable_ip_for_bind, probe_daemon_addr};

// ==================== SHARED LAZY HTTP CLIENTS ====================

fn build_http_client(no_proxy: bool, allow_redirects: bool) -> Result<reqwest::Client, String> {
    let mut builder =
        reqwest::Client::builder().user_agent(format!("orbit-cli/{}", env!("CARGO_PKG_VERSION")));
    if no_proxy {
        builder = builder.no_proxy();
    }
    if !allow_redirects {
        builder = builder.redirect(reqwest::redirect::Policy::none());
    }
    builder.build().map_err(|e| e.to_string())
}

/// Shared reusable external HTTP client (honors redirects; pass per-request `.timeout(...)`).
pub fn http_client() -> anyhow::Result<&'static reqwest::Client> {
    static CLIENT: OnceLock<Result<reqwest::Client, String>> = OnceLock::new();
    CLIENT
        .get_or_init(|| build_http_client(false, true))
        .as_ref()
        .map_err(|e| anyhow::anyhow!("failed to initialize HTTP client: {e}"))
}

/// Shared reusable external HTTP client with redirects disabled (e.g. GitHub release redirect probe).
pub fn http_client_no_redirect() -> anyhow::Result<&'static reqwest::Client> {
    static CLIENT: OnceLock<Result<reqwest::Client, String>> = OnceLock::new();
    CLIENT
        .get_or_init(|| build_http_client(false, false))
        .as_ref()
        .map_err(|e| anyhow::anyhow!("failed to initialize no-redirect HTTP client: {e}"))
}

/// Shared reusable loopback/local HTTP client (`no_proxy`, no redirects; pass per-request `.timeout(...)`).
pub fn loopback_http_client() -> anyhow::Result<&'static reqwest::Client> {
    static CLIENT: OnceLock<Result<reqwest::Client, String>> = OnceLock::new();
    CLIENT
        .get_or_init(|| build_http_client(true, false))
        .as_ref()
        .map_err(|e| anyhow::anyhow!("failed to initialize loopback HTTP client: {e}"))
}

// ==================== UNIFIED RPC CLIENT ====================

/// Structured daemon-returned `WireMessage::RpcError` surfaced immediately by [`OrbitClient::rpc`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteRpcError {
    pub code: String,
    pub message: String,
}

impl std::fmt::Display for RemoteRpcError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let prefix = format!("{}: ", self.code);
        let clean_msg = self.message.strip_prefix(&prefix).unwrap_or(&self.message);
        write!(f, "[{}] {}", self.code, clean_msg)
    }
}

impl std::error::Error for RemoteRpcError {}

fn parse_bracketed_rpc_error(raw: &str) -> Option<(&str, &str)> {
    let rest = raw.strip_prefix('[')?;
    let (code, tail) = rest.split_once("] ")?;
    if code.is_empty()
        || !code
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    {
        return None;
    }
    Some((code, tail))
}

/// Unified Orbit CLI RPC client wrapping [`HostSessionHandle`].
///
/// Correlates every RPC request exhaustively through [`WireMessage::response_request_id`] and
/// immediately surfaces `WireMessage::RpcError` as `Err(RemoteRpcError)` without ever hanging
/// until timeout.
#[derive(Clone)]
pub struct OrbitClient {
    inner: HostSessionHandle,
}

impl OrbitClient {
    /// Connect to a local or remote Orbit Daemon via direct WS URL or `orbit://pair/...` URI.
    pub async fn connect(home_dir: &Path, server: &str, via_relay: bool) -> anyhow::Result<Self> {
        let trimmed = server.trim();
        let handle = if trimmed.starts_with("orbit://pair/") {
            let offer = PairingOffer::from_qr_uri(trimmed)?;
            let custom_name = offer.normalized_label();
            let profile = SavedHostProfile {
                host_id: offer.host_id,
                hostname: offer.hostname,
                custom_name,
                ssh_alias: None,
                route_mode: if via_relay {
                    HostRouteMode::RelayOnly
                } else {
                    HostRouteMode::Auto
                },
                remote_daemon_port: 6868,
                custom_direct_endpoint: None,
                daemon_pubkey_b64: offer.daemon_pubkey_b64,
                direct_endpoints: offer.direct_endpoints,
                relay_url: offer.relay_url,
                pairing_secret: offer.pairing_secret,
                pairing_secret_updated_at_ms: 0,
                mesh_participate: true,
                state: HostConnectionState::Disconnected,
            };
            connect_smart(&profile, None).await?
        } else {
            let env_secret = std::env::var("ORBIT_PAIRING_SECRET").ok();
            let (secret, expected_host_id) =
                resolve_cli_direct_secret(home_dir, trimmed, env_secret.as_deref()).await?;
            if let Some(host_id) = expected_host_id {
                connect_direct_verified(&host_id, trimmed, &secret, None).await?
            } else {
                connect_direct(trimmed, &secret, None).await?
            }
        };
        Ok(Self { inner: handle })
    }

    /// Connect directly to an already-verified local daemon using explicit host identity & secret.
    pub async fn connect_verified(
        host_id: &str,
        ws_url: &str,
        secret: &str,
    ) -> anyhow::Result<Self> {
        let handle = connect_direct_verified(host_id, ws_url, secret, None).await?;
        Ok(Self { inner: handle })
    }

    /// Send a request and await the correlated response using exhaustive
    /// [`WireMessage::response_request_id`]. Immediately returns `Err(RemoteRpcError)` on
    /// `WireMessage::RpcError`.
    pub async fn rpc(
        &self,
        req_id: Uuid,
        req: WireMessage,
        timeout: Duration,
    ) -> anyhow::Result<WireMessage> {
        let resp = self
            .inner
            .request_by_id(req_id, req, timeout, move |msg| {
                msg.response_request_id() == Some(req_id)
            })
            .await;
        match resp {
            Ok(WireMessage::RpcError { code, message, .. }) => {
                Err(anyhow::Error::new(RemoteRpcError { code, message }))
            }
            Ok(other) => Ok(other),
            Err(ClientCoreError::Transport(ref msg)) => {
                if let Some((code, body)) = parse_bracketed_rpc_error(msg) {
                    Err(anyhow::Error::new(RemoteRpcError {
                        code: code.to_string(),
                        message: body.to_string(),
                    }))
                } else {
                    Err(anyhow::anyhow!("{msg}"))
                }
            }
            Err(err) => Err(err.into()),
        }
    }

    /// Subscribe to inbound daemon events (timeline streaming, agent updates, disconnect).
    pub fn subscribe(&self) -> tokio::sync::broadcast::Receiver<ClientInboundEvent> {
        self.inner.subscribe()
    }

    /// Send a fire-and-forget wire message over the session.
    pub async fn send_wire(&self, msg: WireMessage) -> anyhow::Result<()> {
        self.inner
            .send_wire(msg)
            .await
            .map_err(|e| anyhow::anyhow!("{e}"))
    }

    /// Host metadata advertised during the daemon `Welcome` handshake.
    pub fn welcome_host(&self) -> Option<&HostInfo> {
        self.inner.welcome_host.as_ref()
    }
}

// ==================== READ-ONLY LOCAL IDENTITY & ENDPOINT RESOLUTION ====================

/// Read the local host's persisted keypair without creating any files or SQLite DBs.
pub fn read_local_host_keypair(home_dir: &Path) -> Option<HostIdentityKeypair> {
    let raw = std::fs::read_to_string(home_dir.join("host-keypair.json")).ok()?;
    serde_json::from_str::<HostIdentityKeypair>(&raw).ok()
}

/// Read `(host_id, public_key_b64)` from `$ORBIT_HOME/host-keypair.json` strictly read-only.
pub fn read_local_host_identity(home_dir: &Path) -> Option<(String, String)> {
    let kp = read_local_host_keypair(home_dir)?;
    let host_id = kp.host_id().ok()?;
    Some((host_id, kp.public_key_b64))
}

/// Resolve the local machine hostname without bootstrapping `DaemonRuntime` or SQLite.
pub fn resolve_local_hostname() -> String {
    fn non_empty_trimmed(raw: &str) -> Option<String> {
        let trimmed = raw.trim();
        (!trimmed.is_empty()).then(|| trimmed.to_string())
    }
    if let Ok(env_host) = std::env::var("HOSTNAME")
        && let Some(clean) = non_empty_trimmed(&env_host)
    {
        return clean;
    }
    if let Ok(file_host) = std::fs::read_to_string("/etc/hostname")
        && let Some(clean) = non_empty_trimmed(&file_host)
    {
        return clean;
    }
    #[cfg(target_os = "macos")]
    {
        for args in [
            &["--get", "LocalHostName"][..],
            &["--get", "ComputerName"][..],
        ] {
            if let Ok(out) = std::process::Command::new("/usr/sbin/scutil")
                .args(args)
                .output()
                && out.status.success()
                && let Some(clean) = non_empty_trimmed(&String::from_utf8_lossy(&out.stdout))
            {
                return clean;
            }
        }
    }
    #[cfg(unix)]
    {
        for (bin, args) in [
            ("/bin/hostname", &["-s"][..]),
            ("hostname", &["-s"][..]),
            ("hostname", &[][..]),
        ] {
            if let Ok(out) = std::process::Command::new(bin).args(args).output()
                && out.status.success()
                && let Some(clean) = non_empty_trimmed(&String::from_utf8_lossy(&out.stdout))
            {
                return clean;
            }
        }
    }
    if let Ok(comp) = std::env::var("COMPUTERNAME")
        && let Some(clean) = non_empty_trimmed(&comp)
    {
        return clean;
    }
    "orbit-host".to_string()
}

pub fn advertised_direct_endpoints(bind_ip: std::net::IpAddr, port: u16) -> Vec<String> {
    advertised_direct_endpoints_for_listen(SocketAddr::new(bind_ip, port))
}

/// Resolve the effective WebSocket URL for the target Orbit Daemon.
pub fn resolve_server_url(home_dir: &Path, explicit_server: Option<String>) -> String {
    if let Some(s) = explicit_server.filter(|v| !v.trim().is_empty()) {
        return s;
    }
    if let Some(live_addr) = orbit_daemon::read_live_daemon_addr(home_dir) {
        let ip = connectable_ip_for_bind(live_addr.ip());
        let sock = SocketAddr::new(ip, live_addr.port());
        return format!("ws://{sock}/ws");
    }
    let port = orbit_daemon::read_live_daemon_port(home_dir);
    format!("ws://127.0.0.1:{port}/ws")
}

/// Extract `(host, port)` from a plain `ws://` URL (`127.0.0.1`, `localhost`, `[::1]`, or explicit IP).
pub fn parse_direct_ws_host_port(raw_url: &str) -> Option<(String, u16)> {
    let trimmed = raw_url.trim();
    if trimmed.len() < 5 || !trimmed[..5].eq_ignore_ascii_case("ws://") {
        return None;
    }
    parse_ws_authority(&trimmed[5..])
}

fn parse_ws_authority(rest: &str) -> Option<(String, u16)> {
    let authority = rest.split(['/', '?', '#']).next()?;
    if authority.is_empty()
        || authority.contains('@')
        || authority.contains('\\')
        || authority.chars().any(char::is_whitespace)
    {
        return None;
    }
    if let Some(bracketed) = authority.strip_prefix('[') {
        let (host, after) = bracketed.split_once(']')?;
        let _: std::net::Ipv6Addr = host.parse().ok()?;
        if after.is_empty() {
            return Some((host.to_string(), 80));
        }
        let port: u16 = after.strip_prefix(':')?.parse().ok()?;
        return (port > 0).then_some((host.to_string(), port));
    }
    let (host, port) = match authority.rsplit_once(':') {
        Some((h, p)) => {
            if h.is_empty() || h.contains(':') {
                return None;
            }
            let parsed: u16 = p.parse().ok()?;
            if parsed == 0 {
                return None;
            }
            (h, parsed)
        }
        None => (authority, 80),
    };
    if host.is_empty() {
        return None;
    }
    Some((host.to_string(), port))
}

fn is_valid_ws_or_wss_url(raw_url: &str) -> bool {
    let trimmed = raw_url.trim();
    if trimmed.len() >= 5 && trimmed[..5].eq_ignore_ascii_case("ws://") {
        parse_ws_authority(&trimmed[5..]).is_some()
    } else if trimmed.len() >= 6 && trimmed[..6].eq_ignore_ascii_case("wss://") {
        parse_ws_authority(&trimmed[6..]).is_some()
    } else {
        false
    }
}

fn is_loopback_host(host: &str) -> bool {
    host.eq_ignore_ascii_case("localhost")
        || host
            .parse::<std::net::IpAddr>()
            .is_ok_and(|ip| ip.is_loopback())
}

/// Extract the TCP port if `raw_url` is a plain `ws://` URL targeting a local loopback host
/// (`127.0.0.0/8`, `localhost`, or `[::1]`). Rejects remote hosts, TLS URLs, userinfo (`@`), and
/// parser-differential characters so local daemon credentials are never sent to remote targets.
#[cfg(test)]
pub fn parse_loopback_ws_port(raw_url: &str) -> Option<u16> {
    let (host, port) = parse_direct_ws_host_port(raw_url)?;
    is_loopback_host(&host).then_some(port)
}

pub async fn resolve_cli_direct_secret(
    home_dir: &Path,
    server_url: &str,
    explicit_secret: Option<&str>,
) -> anyhow::Result<(String, Option<String>)> {
    let trimmed = server_url.trim();
    if !is_valid_ws_or_wss_url(trimmed) {
        anyhow::bail!(
            "invalid --server URL `{trimmed}`: expected `ws://host:port/ws`, `wss://host:port/ws`, or `orbit://pair/...`"
        );
    }
    if let Some(secret) = explicit_secret.map(str::trim).filter(|s| !s.is_empty()) {
        return Ok((secret.to_string(), None));
    }
    let live_addr = orbit_daemon::read_live_daemon_addr(home_dir);
    let probe_addr = if let Some((host, port)) = parse_direct_ws_host_port(trimmed)
        && is_loopback_host(&host)
    {
        if let Ok(ip) = host.parse::<std::net::IpAddr>() {
            SocketAddr::new(ip, port)
        } else {
            SocketAddr::from(([127, 0, 0, 1], port))
        }
    } else if let Some((host, port)) = parse_direct_ws_host_port(trimmed)
        && let Ok(ip) = host.parse::<std::net::IpAddr>()
        && let Some(la) = live_addr
        && la.port() == port
        && (la.ip() == ip || la.ip().is_unspecified())
    {
        SocketAddr::new(ip, port)
    } else {
        anyhow::bail!(
            "refusing to send local daemon pairing secret to remote server `{trimmed}`; pass `--server orbit://pair/...` or set `ORBIT_PAIRING_SECRET` for this remote target"
        );
    };

    let Some((local_host_id, _)) = read_local_host_identity(home_dir) else {
        match probe_daemon_addr(probe_addr, "").await {
            PortOwnership::Free => anyhow::bail!(
                "Orbit daemon is not running on {probe_addr} — run `orbit daemon up` to start it (home: {})",
                home_dir.display()
            ),
            PortOwnership::OccupiedByOther | PortOwnership::Mine => anyhow::bail!(
                "Orbit daemon is not initialized at {} (and {probe_addr} is occupied by another process) — run `orbit daemon up` or pass `--server orbit://pair/...` / set `ORBIT_PAIRING_SECRET`",
                home_dir.display()
            ),
        }
    };

    match probe_daemon_addr(probe_addr, &local_host_id).await {
        PortOwnership::Mine => {}
        PortOwnership::Free => {
            anyhow::bail!(
                "Orbit daemon is not running on {probe_addr} — run `orbit daemon up` to start it"
            );
        }
        PortOwnership::OccupiedByOther => {
            anyhow::bail!(
                "refusing to send local daemon pairing secret to `{trimmed}`: {probe_addr} is occupied by another process (not local daemon `{local_host_id}`); pass `--server orbit://pair/...` or set `ORBIT_PAIRING_SECRET`"
            );
        }
    }

    let secret = orbit_daemon::read_pairing_secret(home_dir).ok_or_else(|| {
        anyhow::anyhow!(
            "missing pairing secret at {} (start the local daemon or pass `--server orbit://pair/...`)",
            home_dir.join(orbit_daemon::PAIRING_SECRET_FILENAME).display()
        )
    })?;
    Ok((secret, Some(local_host_id)))
}

// ==================== CALLER LINEAGE RESOLUTION (ANTI-ENV-STRIP) ====================

/// Resolved Orbit agent caller identity for local CLI commands (`run`, `send`, `fork`, `schedule`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CliCallerContext {
    pub agent_id: Option<String>,
    pub host_id: Option<String>,
    /// `true` when `agent_id` was recovered from an ancestor process after `$ORBIT_AGENT_ID`
    /// was stripped from the child process environment (e.g. `env -u ORBIT_AGENT_ID`).
    pub recovered_from_ancestor: bool,
}

#[cfg(any(target_os = "linux", test))]
fn normalized_home_key(path: &Path) -> std::path::PathBuf {
    std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

#[cfg(any(target_os = "linux", test))]
fn parse_ppid_from_proc_stat(stat_contents: &str) -> Option<u32> {
    // `/proc/<pid>/stat` format: `<pid> (<comm>) <state> <ppid> ...`
    // `<comm>` may contain spaces or `)`, so anchor strictly on the LAST `)`.
    let after_comm = stat_contents.rsplit_once(')')?.1;
    let mut fields = after_comm.split_whitespace();
    let _state = fields.next()?;
    let ppid: u32 = fields.next()?.parse().ok()?;
    (ppid > 0).then_some(ppid)
}

#[cfg(any(target_os = "linux", test))]
fn parse_orbit_env_from_nul_bytes(
    raw: &[u8],
) -> (
    Option<String>,
    Option<String>,
    Option<String>,
    Option<String>,
) {
    let mut agent_id = None;
    let mut host_id = None;
    let mut orbit_home = None;
    let mut orbit_server = None;
    for entry in raw.split(|&b| b == 0) {
        let Ok(s) = std::str::from_utf8(entry) else {
            continue;
        };
        let Some((k, v)) = s.split_once('=') else {
            continue;
        };
        let trimmed = v.trim();
        if trimmed.is_empty() {
            continue;
        }
        match k {
            "ORBIT_AGENT_ID" => agent_id = Some(trimmed.to_string()),
            "ORBIT_HOST_ID" => host_id = Some(trimmed.to_string()),
            "ORBIT_HOME" => orbit_home = Some(trimmed.to_string()),
            "ORBIT_SERVER" => orbit_server = Some(trimmed.to_string()),
            _ => {}
        }
    }
    (agent_id, host_id, orbit_home, orbit_server)
}

#[cfg(any(target_os = "linux", test))]
fn ancestor_matches_target_daemon(
    anc_home: Option<&str>,
    anc_server: Option<&str>,
    target_home: &Path,
    target_server: &str,
) -> bool {
    let home_matches = anc_home
        .map(Path::new)
        .is_some_and(|h| normalized_home_key(h) == normalized_home_key(target_home));
    let server_matches = anc_server.is_some_and(|s| {
        !s.trim().is_empty() && s.trim().eq_ignore_ascii_case(target_server.trim())
    });
    home_matches || server_matches
}

#[cfg(target_os = "linux")]
fn recover_caller_from_linux_ancestors(home_dir: &Path, server: &str) -> Option<CliCallerContext> {
    let mut visited = std::collections::HashSet::new();
    let mut cur_pid = std::process::id();
    for _ in 0..64 {
        let stat_path = format!("/proc/{cur_pid}/stat");
        let stat_raw = std::fs::read_to_string(&stat_path).ok()?;
        let ppid = parse_ppid_from_proc_stat(&stat_raw)?;
        if ppid <= 1 || !visited.insert(ppid) {
            break;
        }
        if let Ok(env_bytes) = std::fs::read(format!("/proc/{ppid}/environ")) {
            let (aid, hid, anc_home, anc_server) = parse_orbit_env_from_nul_bytes(&env_bytes);
            if let Some(agent_id) = aid
                && ancestor_matches_target_daemon(
                    anc_home.as_deref(),
                    anc_server.as_deref(),
                    home_dir,
                    server,
                )
            {
                return Some(CliCallerContext {
                    agent_id: Some(agent_id),
                    host_id: hid,
                    recovered_from_ancestor: true,
                });
            }
        }
        cur_pid = ppid;
    }
    None
}

/// Resolve the active Orbit agent caller from `$ORBIT_AGENT_ID` / `$ORBIT_HOST_ID`, falling back
/// on Linux to home/server-scoped ancestor `/proc/<ppid>/environ` inspection so child processes
/// that strip `$ORBIT_AGENT_ID` (`env -u ORBIT_AGENT_ID`) cannot bypass Session Sovereignty,
/// mode ceilings, or `--auto-approve` prohibitions against the same Orbit daemon.
pub fn resolve_cli_caller_context(home_dir: &Path, server: &str) -> CliCallerContext {
    let env_agent = std::env::var("ORBIT_AGENT_ID")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let env_host = std::env::var("ORBIT_HOST_ID")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    if env_agent.is_some() {
        return CliCallerContext {
            agent_id: env_agent,
            host_id: env_host,
            recovered_from_ancestor: false,
        };
    }
    #[cfg(target_os = "linux")]
    if let Some(recovered) = recover_caller_from_linux_ancestors(home_dir, server) {
        return recovered;
    }
    #[cfg(not(target_os = "linux"))]
    let _ = (home_dir, server);
    CliCallerContext {
        agent_id: None,
        host_id: env_host,
        recovered_from_ancestor: false,
    }
}

// ==================== SHARED SESSION-MODE RESOLUTION ====================

/// Pure session-mode resolution and caller authority ceiling enforcement.
pub fn resolve_spawn_mode_pure(
    explicit_mode: Option<CliMode>,
    profile_mode: Option<SessionMode>,
    caller_agent_id: Option<&str>,
    caller: Option<&AgentSummary>,
    account_default_mode: Option<SessionMode>,
) -> anyhow::Result<SessionMode> {
    let explicit_req = match explicit_mode {
        Some(m) => orbit_daemon::tools::SpawnModeRequest::Explicit(SessionMode::from(m)),
        None => orbit_daemon::tools::SpawnModeRequest::Inherit,
    };
    let ceiling = orbit_daemon::tools::resolve_caller_authority_ceiling(
        caller_agent_id,
        caller,
        account_default_mode.clone(),
    )?;
    let resolved = orbit_daemon::tools::resolve_spawned_session_mode(
        explicit_req.clone(),
        profile_mode,
        caller,
        account_default_mode,
    );
    orbit_daemon::tools::enforce_spawn_mode_authority(&explicit_req, resolved, ceiling.as_ref())
}

/// Resolve the effective `SessionMode` for `orbit run`, `orbit schedule create`, and
/// `orbit profile create` by querying caller authority, account default mode, and optional
/// profile mode concurrently via [`OrbitClient::rpc`].
pub async fn resolve_cli_session_mode(
    client: &OrbitClient,
    explicit_mode: Option<CliMode>,
    profile: Option<&str>,
    caller_agent_id: Option<&str>,
) -> anyhow::Result<SessionMode> {
    let caller_fut = async {
        let Some(cid) = caller_agent_id else {
            return Ok::<Option<AgentSummary>, anyhow::Error>(None);
        };
        let req_id = Uuid::new_v4();
        let resp = client
            .rpc(
                req_id,
                WireMessage::ListAgents {
                    request_id: req_id,
                    workspace_id: None,
                    include_archived: true,
                    include_background: true,
                    parent_agent_id: None,
                },
                Duration::from_secs(5),
            )
            .await
            .map_err(|e| {
                anyhow::anyhow!(
                    "failed to verify caller agent `{cid}` authority before resolving CLI mode: {e}"
                )
            })?;
        match resp {
            WireMessage::AgentsSnapshot { agents, .. } => {
                let found = agents
                    .into_iter()
                    .find(|a| a.agent_id == cid)
                    .ok_or_else(|| {
                        anyhow::anyhow!(
                            "unknown_caller_agent: caller `{cid}` not found; refusing CLI mode resolution"
                        )
                    })?;
                Ok(Some(found))
            }
            other => anyhow::bail!(
                "unexpected reply while verifying caller agent `{cid}` authority: {other:?}"
            ),
        }
    };

    let cfg_fut = async {
        let cfg_req_id = Uuid::new_v4();
        match client
            .rpc(
                cfg_req_id,
                WireMessage::GetOrchestrationConfig {
                    request_id: cfg_req_id,
                },
                Duration::from_secs(5),
            )
            .await
        {
            Ok(WireMessage::OrchestrationConfigSnapshot { config, .. }) => {
                config.default_session_mode
            }
            _ => None,
        }
    };

    let profile_fut = async {
        let Some(pid) = profile else {
            return Ok::<Option<SessionMode>, anyhow::Error>(None);
        };
        let prof_req_id = Uuid::new_v4();
        let resp = client
            .rpc(
                prof_req_id,
                WireMessage::ListProfiles {
                    request_id: prof_req_id,
                },
                Duration::from_secs(5),
            )
            .await
            .map_err(|e| anyhow::anyhow!("failed to resolve profile `{pid}`: {e}"))?;
        match resp {
            WireMessage::ProfilesSnapshot { profiles, .. } => {
                let found = profiles
                    .into_iter()
                    .find(|p| p.profile_id == pid || p.name == pid)
                    .ok_or_else(|| anyhow::anyhow!("profile `{pid}` not found"))?;
                Ok(Some(found.mode))
            }
            other => anyhow::bail!("unexpected reply while resolving profile `{pid}`: {other:?}"),
        }
    };

    let (caller_res, account_default, profile_res) = tokio::join!(caller_fut, cfg_fut, profile_fut);
    let caller = caller_res?;
    let profile_mode = profile_res?;

    resolve_spawn_mode_pure(
        explicit_mode,
        profile_mode,
        caller_agent_id,
        caller.as_ref(),
        account_default,
    )
}

/// Fail closed when targeting an older daemon that lacks exact `default` (Ask) mode overrides
/// with `--profile`.
pub fn ensure_exact_default_mode_supported(
    client: &OrbitClient,
    effective_mode: &SessionMode,
    has_profile: bool,
    context: &str,
) -> anyhow::Result<()> {
    if matches!(effective_mode, SessionMode::Default)
        && has_profile
        && !client
            .welcome_host()
            .is_some_and(|h| h.supports_exact_create_mode)
    {
        anyhow::bail!(
            "connected daemon does not support exact `default` (Ask) mode overrides {context} with `--profile`; upgrade the daemon or omit `--profile`"
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_daemon::DaemonRuntime;
    use orbit_protocol::{AgentStatus, AttentionState, ProviderKind};

    #[test]
    fn parse_loopback_ws_port_accepts_only_plain_loopback() {
        assert_eq!(parse_loopback_ws_port("ws://127.0.0.1:6868/ws"), Some(6868));
        assert_eq!(
            parse_loopback_ws_port("WS://LOCALHOST:6870/ws?x=1"),
            Some(6870)
        );
        assert_eq!(parse_loopback_ws_port("ws://[::1]:6868/ws"), Some(6868));
        assert_eq!(parse_loopback_ws_port("ws://127.0.0.2:6868/ws"), Some(6868));

        // Remote hosts, TLS, userinfo spoofs, and parser differentials must be rejected
        assert_eq!(parse_loopback_ws_port("ws://192.168.1.10:6868/ws"), None);
        assert_eq!(parse_loopback_ws_port("ws://evil.example:6868/ws"), None);
        assert_eq!(parse_loopback_ws_port("wss://127.0.0.1:6868/ws"), None);
        assert_eq!(
            parse_loopback_ws_port("ws://127.0.0.1@evil.example:6868/ws"),
            None
        );
        assert_eq!(
            parse_loopback_ws_port("ws://127.0.0.1.evil.example:6868/ws"),
            None
        );
        assert_eq!(
            parse_loopback_ws_port("ws://127.0.0.1\\@evil.example:6868/ws"),
            None
        );
    }

    #[tokio::test]
    async fn resolve_cli_direct_secret_distinguishes_invalid_missing_occupied_and_remote() {
        let tmp = std::env::temp_dir().join(format!("orbit_cli_sec_test_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).expect("mkdir");

        // 1. Invalid URL fails fast with invalid --server URL error
        let bad = resolve_cli_direct_secret(&tmp, "not-a-valid-url", None)
            .await
            .expect_err("invalid URL must error");
        assert!(
            bad.to_string().contains("invalid --server URL"),
            "unexpected error: {bad}"
        );

        // 2. Empty home + free local port reports daemon is not running (and creates NO files!)
        let free_listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind free");
        let free_port = free_listener.local_addr().expect("addr").port();
        drop(free_listener);
        let free_url = format!("ws://127.0.0.1:{free_port}/ws");
        let not_running = resolve_cli_direct_secret(&tmp, &free_url, None)
            .await
            .expect_err("stopped daemon must report not running");
        assert!(
            not_running
                .to_string()
                .contains("Orbit daemon is not running"),
            "unexpected error: {not_running}"
        );
        assert!(
            !tmp.join("orbit.db").exists(),
            "missing-daemon check must not create orbit.db"
        );

        // 3. Initialized home + free port reports clear daemon-not-running message
        let _rt = DaemonRuntime::bootstrap(&tmp).await.expect("bootstrap");
        let stopped_err = resolve_cli_direct_secret(&tmp, &free_url, None)
            .await
            .expect_err("stopped initialized daemon must report not running");
        assert!(
            stopped_err
                .to_string()
                .contains("Orbit daemon is not running")
                && stopped_err.to_string().contains("orbit daemon up"),
            "unexpected error: {stopped_err}"
        );

        // 4. Occupied by another process reports OccupiedByOther refusal
        let other = std::net::TcpListener::bind("127.0.0.1:0").expect("bind other");
        let other_port = other.local_addr().expect("other addr").port();
        let occ_err =
            resolve_cli_direct_secret(&tmp, &format!("ws://127.0.0.1:{other_port}/ws"), None)
                .await
                .expect_err("occupied port must refuse sending local secret");
        assert!(
            occ_err.to_string().contains("occupied by another process"),
            "unexpected error: {occ_err}"
        );
        drop(other);

        // 5. Remote target without explicit credential MUST refuse sending local secret
        let err = resolve_cli_direct_secret(&tmp, "ws://remote.example:6868/ws", None)
            .await
            .expect_err("must refuse sending local secret to remote URL");
        assert!(
            err.to_string()
                .contains("refusing to send local daemon pairing secret"),
            "unexpected error: {err}"
        );

        // 6. Explicit secret is still honored for intentional remote targets
        let (sec, expected_hid) = resolve_cli_direct_secret(
            &tmp,
            "ws://remote.example:6868/ws",
            Some("explicit-remote-secret"),
        )
        .await
        .expect("explicit secret allowed");
        assert_eq!(sec, "explicit-remote-secret");
        assert!(expected_hid.is_none());

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn advertised_direct_endpoints_respects_bind_address() {
        assert_eq!(
            advertised_direct_endpoints(std::net::IpAddr::from([127, 0, 0, 1]), 6868),
            vec!["ws://127.0.0.1:6868/ws".to_string()]
        );
        assert_eq!(
            advertised_direct_endpoints(std::net::IpAddr::V6(std::net::Ipv6Addr::LOCALHOST), 6868),
            vec!["ws://[::1]:6868/ws".to_string()]
        );
        assert_eq!(
            advertised_direct_endpoints(std::net::IpAddr::from([10, 20, 30, 40]), 6900),
            vec!["ws://10.20.30.40:6900/ws".to_string()]
        );
        let wildcard = advertised_direct_endpoints(std::net::IpAddr::from([0, 0, 0, 0]), 6868);
        assert!(!wildcard.is_empty());
    }

    #[test]
    fn resolve_spawn_mode_pure_enforces_inheritance_profiles_and_ceilings() {
        let now = chrono::Utc::now();
        let parent_full = AgentSummary {
            agent_id: "ag_p".into(),
            workspace_id: "ws_p".into(),
            cwd: "/tmp/repo".into(),
            title: "Parent".into(),
            provider: ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: std::collections::HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        };
        assert_eq!(
            resolve_spawn_mode_pure(None, None, Some("ag_parent_full"), Some(&parent_full), None)
                .expect("inherit full"),
            SessionMode::FullAccess
        );
        assert_eq!(
            resolve_spawn_mode_pure(
                Some(CliMode::Plan),
                None,
                Some("ag_parent_full"),
                Some(&parent_full),
                None
            )
            .expect("explicit plan"),
            SessionMode::Plan
        );
        assert_eq!(
            resolve_spawn_mode_pure(
                None,
                Some(SessionMode::AcceptEdits),
                Some("ag_parent_full"),
                Some(&parent_full),
                None
            )
            .expect("profile non-downgrade"),
            SessionMode::FullAccess
        );
        assert_eq!(
            resolve_spawn_mode_pure(
                None,
                Some(SessionMode::Plan),
                Some("ag_parent_full"),
                Some(&parent_full),
                None
            )
            .expect("plan profile"),
            SessionMode::Plan
        );
        let mut parent_ask = parent_full.clone();
        parent_ask.agent_id = "ag_parent_ask".into();
        parent_ask.mode = SessionMode::Default;
        assert_eq!(
            resolve_spawn_mode_pure(
                None,
                Some(SessionMode::FullAccess),
                Some("ag_parent_ask"),
                Some(&parent_ask),
                None
            )
            .expect("clamped ask"),
            SessionMode::Default
        );
        assert!(
            resolve_spawn_mode_pure(
                Some(CliMode::FullAccess),
                None,
                Some("ag_parent_ask"),
                Some(&parent_ask),
                None
            )
            .is_err()
        );
        assert!(
            resolve_spawn_mode_pure(
                None,
                None,
                Some("ag_ghost"),
                None,
                Some(SessionMode::FullAccess)
            )
            .is_err()
        );
        assert_eq!(
            resolve_spawn_mode_pure(None, None, None, None, Some(SessionMode::FullAccess))
                .expect("account default full"),
            SessionMode::FullAccess
        );
        assert_eq!(
            resolve_spawn_mode_pure(None, Some(SessionMode::Default), None, None, None)
                .expect("profile ask"),
            SessionMode::Default
        );
        assert_eq!(
            resolve_spawn_mode_pure(None, None, None, None, None).expect("fallback accept_edits"),
            SessionMode::AcceptEdits
        );
    }

    #[test]
    fn parse_bracketed_rpc_error_handles_valid_and_invalid_inputs() {
        assert_eq!(
            parse_bracketed_rpc_error("[not_found] custom ACP agent not found"),
            Some(("not_found", "custom ACP agent not found"))
        );
        assert_eq!(parse_bracketed_rpc_error("channel closed"), None);
        assert_eq!(parse_bracketed_rpc_error("[] empty"), None);
        assert_eq!(parse_bracketed_rpc_error("[bad code] msg"), None);
    }

    #[test]
    fn proc_stat_and_environ_helpers_recover_home_scoped_ancestor_caller() {
        // comm containing spaces AND nested closing parens must still parse exact ppid
        assert_eq!(
            parse_ppid_from_proc_stat("4242 (my (weird) proc) S 1337 1337 1337 0 -1"),
            Some(1337)
        );
        assert_eq!(parse_ppid_from_proc_stat("1 (systemd) S 0 0 0"), None);

        let raw = b"PATH=/usr/bin\0ORBIT_AGENT_ID=ag_parent_99\0ORBIT_HOST_ID=host_abc\0ORBIT_HOME=/home/test/.orbit\0ORBIT_SERVER=ws://127.0.0.1:6869/ws\0";
        let (aid, hid, home, srv) = parse_orbit_env_from_nul_bytes(raw);
        assert_eq!(aid.as_deref(), Some("ag_parent_99"));
        assert_eq!(hid.as_deref(), Some("host_abc"));
        assert_eq!(home.as_deref(), Some("/home/test/.orbit"));
        assert_eq!(srv.as_deref(), Some("ws://127.0.0.1:6869/ws"));

        // Same home matches even with different server string
        assert!(ancestor_matches_target_daemon(
            home.as_deref(),
            srv.as_deref(),
            Path::new("/home/test/.orbit"),
            "ws://127.0.0.1:9999/ws"
        ));
        // Same server matches even if caller passes a decoy --home
        assert!(ancestor_matches_target_daemon(
            home.as_deref(),
            srv.as_deref(),
            Path::new("/tmp/decoy-home"),
            "ws://127.0.0.1:6869/ws"
        ));
        // Different home AND different server (e.g. isolated test daemon) MUST NOT match
        assert!(!ancestor_matches_target_daemon(
            home.as_deref(),
            srv.as_deref(),
            Path::new("/tmp/test-daemon-home"),
            "ws://127.0.0.1:41234/ws"
        ));
    }
}
