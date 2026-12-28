//! Daemon runtime state, persisted config, LAN endpoint discovery, detached tool shim runner,
//! and cached provider model/quota probing.

use std::collections::HashMap;
use std::future::Future;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use orbit_crypto::{HostIdentityKeypair, PairingOffer};
use orbit_protocol::{
    AgentMessageKind, HostInfo, OrchestrationConfig, PROTOCOL_VERSION, ProviderKind,
    ProviderModelCatalog, ProviderQuotaSnapshot, WireMessage,
};
use orbit_providers::{
    discover_installed_providers, probe_all_provider_models_with_overrides,
    probe_provider_quotas_with_options,
};
use orbit_relay_transport::normalize_relay_url;
use orbit_store::OrbitStore;
use serde::{Deserialize, Serialize};
use tokio::sync::{Mutex as AsyncMutex, RwLock, broadcast, mpsc};
use tracing::warn;
use uuid::Uuid;

use crate::attachments::AttachmentStagingManager;
use crate::browser::BrowserManager;
use crate::connected_hosts::ConnectedHostsManager;
use crate::egress_proxy;
use crate::finish_subscriptions::FinishSubscriptionManager;
use crate::goals::GoalMonitorEngine;
use crate::hooks::HooksEngine;
use crate::idle_cleanup::IdleRuntimeCleanup;
use crate::im_channels::ImChannelBridge;
use crate::keep_awake::KeepAwakeManager;
use crate::lsp::LspManager;
use crate::manager::{AgentOrchestrator, DaemonBroadcast};
use crate::memory;
use crate::messaging::{AgentMessageDelivery, DEFAULT_COALESCE_WINDOW};
use crate::plugins;
use crate::push::PushManager;
use crate::sandbox;
use crate::scheduler::ScheduleEngine;
use crate::server::auth::{
    MeshTokenRevocationEvent, PAIRING_SECRET_FILENAME, PairingSecretCache,
    load_or_create_pairing_secret_with_hardened, read_pairing_secret_strict, rotate_pairing_secret,
    spawn_pairing_secret_watcher,
};
use crate::server::catalog_cache::{
    load_fresh_model_catalog_cache, remove_model_catalog_cache, save_model_catalog_cache,
};
use crate::server::relay::outbound_relay_loop;
use crate::server::session::{SessionContext, SessionFrame, rpc_err};
use crate::server::upgrade::{authorize_workspace_mutation_cwd, hostname_string};
use crate::server::{write_live_addr_files, write_live_relay_file};
use crate::symbols::WorkspaceSymbolIndex;
use crate::telemetry;
use crate::timers::ConditionalTimerEngine;
use crate::triggers::EventTriggerEngine;
use crate::voice;
use crate::workflows::WorkflowEngine;
use crate::workspace_runtime::WorkspaceScriptRegistry;

// ==================== PERSISTED CONFIG & LAN DISCOVERY ====================

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct DaemonPersistedConfig {
    #[serde(default)]
    pub sandbox_policy: Option<orbit_protocol::SandboxPolicy>,
    #[serde(default)]
    pub daily_budget_usd: Option<f64>,
    #[serde(default)]
    pub monthly_budget_usd: Option<f64>,
    #[serde(default)]
    pub auto_compact_threshold_pct: Option<u8>,
    #[serde(default)]
    pub telemetry_endpoint: Option<String>,
    pub listen_addr: Option<SocketAddr>,
    pub relay_url: Option<String>,
    #[serde(default)]
    pub orchestration: OrchestrationConfig,
    #[serde(default)]
    pub memory_embedding: orbit_protocol::MemoryEmbeddingConfig,
}

fn ensure_private_dir(dir: &Path) -> std::io::Result<()> {
    orbit_shim::ensure_private_dir(dir)
}

impl DaemonPersistedConfig {
    pub fn load(home_dir: &Path) -> Self {
        std::fs::read_to_string(home_dir.join("config.json"))
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    /// Serialize read-modify-write operations across daemon, shim and CLI processes.
    pub fn update(home: &Path, edit: impl FnOnce(&mut Self)) -> std::io::Result<()> {
        ensure_private_dir(home)?;
        let lock = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .open(home.join("config.lock"))?;
        lock.lock()?;
        let mut cfg = match std::fs::read(home.join("config.json")) {
            Ok(b) => serde_json::from_slice(&b).map_err(std::io::Error::other)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Self::default(),
            Err(e) => return Err(e),
        };
        edit(&mut cfg);
        cfg.save_without_reharden(home)
    }

    pub fn save(&self, home_dir: &Path) -> std::io::Result<()> {
        ensure_private_dir(home_dir)?;
        self.save_without_reharden(home_dir)
    }

    fn save_without_reharden(&self, home_dir: &Path) -> std::io::Result<()> {
        let raw = serde_json::to_string_pretty(self).map_err(std::io::Error::other)?;
        let config_path = home_dir.join("config.json");
        use std::io::Write;
        let mut temp = tempfile::NamedTempFile::new_in(home_dir)?;
        temp.write_all(raw.as_bytes())?;
        temp.persist(config_path)?;
        Ok(())
    }
}

fn is_ignored_lan_iface(iface: &str) -> bool {
    let clean = iface
        .trim()
        .trim_end_matches(':')
        .split('@')
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    if matches!(clean.as_str(), "lo" | "lo0") || clean.contains("clash") || clean.contains("mihomo")
    {
        return true;
    }
    if let Some(suffix) = clean.strip_prefix("ap")
        && (suffix.is_empty() || suffix.chars().all(|c| c.is_ascii_digit()))
    {
        return true;
    }
    [
        "docker", "br-", "virbr", "veth", "cni", "flannel", "cali", "kube", "podman", "incusbr",
        "lxdbr", "mpqemubr", "vmnet", "bridge", "anpi", "awdl", "llw", "gif", "stf",
    ]
    .iter()
    .any(|prefix| clean.starts_with(prefix))
}

fn is_usable_lan_ipv4(ip: &str) -> bool {
    let Ok(addr) = ip.trim().parse::<std::net::Ipv4Addr>() else {
        return false;
    };
    let octets = addr.octets();
    let is_tun_fake_ip = octets[0] == 198 && matches!(octets[1], 18 | 19);
    !addr.is_loopback()
        && !addr.is_link_local()
        && !addr.is_unspecified()
        && !addr.is_multicast()
        && !addr.is_broadcast()
        && !is_tun_fake_ip
}

/// Legacy `ip -4 -o addr show` parser (kept for diagnostics / regression tests).
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn parse_linux_ip_addr_ipv4s(text: &str) -> Vec<String> {
    let mut ips = Vec::new();
    for line in text.lines() {
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() >= 4 {
            let iface = parts[1];
            if is_ignored_lan_iface(iface) {
                continue;
            }
            if let Some(ip_cidr) = parts.iter().skip(2).find(|p| p.contains('/'))
                && let Some(ip) = ip_cidr.split('/').next()
                && is_usable_lan_ipv4(ip)
                && !ips.iter().any(|existing| existing == ip)
            {
                ips.push(ip.to_string());
            }
        }
    }
    ips
}

/// Legacy macOS `ifconfig` parser (kept for diagnostics / regression tests).
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn parse_macos_ifconfig_ipv4s(text: &str) -> Vec<String> {
    let mut ips = Vec::new();
    let mut current_iface: Option<&str> = None;
    for line in text.lines() {
        if !line.starts_with(char::is_whitespace) {
            current_iface = line.split(':').next().map(str::trim);
        }
        let trimmed = line.trim();
        if current_iface.is_some_and(is_ignored_lan_iface) {
            continue;
        }
        if let Some(rest) = trimmed.strip_prefix("inet ")
            && let Some(ip) = rest.split_whitespace().next()
            && is_usable_lan_ipv4(ip)
            && !ips.iter().any(|existing| existing == ip)
        {
            ips.push(ip.to_string());
        }
    }
    ips
}

/// Pure filter turning `(interface name, IPv4)` pairs into usable, de-duplicated LAN /
/// Tailscale (`100.x`) addresses, skipping loopback, link-local, container / VM bridges and
/// proxy TUN interfaces (shared by every OS via `if-addrs`).
pub(crate) fn collect_lan_ipv4s_from_interfaces<'a>(
    ifaces: impl IntoIterator<Item = (&'a str, std::net::Ipv4Addr)>,
) -> Vec<String> {
    let mut ips: Vec<String> = Vec::new();
    for (name, addr) in ifaces {
        if is_ignored_lan_iface(name) {
            continue;
        }
        let ip = addr.to_string();
        if is_usable_lan_ipv4(&ip) && !ips.contains(&ip) {
            ips.push(ip);
        }
    }
    ips
}

/// Enumerate operational IPv4 interfaces in-process (`getifaddrs` / `GetAdaptersAddresses`)
/// with zero subprocesses, so Windows never flashes consoles and catches Tailscale / Wi-Fi /
/// secondary NICs that `ip` / `ifconfig` subprocess parsing missed.
fn enumerate_interface_lan_ipv4s() -> Vec<String> {
    let Ok(ifaces) = if_addrs::get_if_addrs() else {
        return Vec::new();
    };
    let pairs: Vec<(String, std::net::Ipv4Addr)> = ifaces
        .into_iter()
        .filter(|iface| {
            !matches!(
                iface.oper_status,
                if_addrs::IfOperStatus::Down | if_addrs::IfOperStatus::NotPresent
            )
        })
        .filter_map(|iface| match iface.ip() {
            std::net::IpAddr::V4(v4) => Some((iface.name, v4)),
            std::net::IpAddr::V6(_) => None,
        })
        .collect();
    collect_lan_ipv4s_from_interfaces(pairs.iter().map(|(n, ip)| (n.as_str(), *ip)))
}

/// Auto-discover non-loopback LAN / Tailscale IPv4 WebSocket endpoints on the current host.
pub fn discover_lan_ws_endpoints(port: u16) -> Vec<String> {
    let mut ips = Vec::new();

    // 1. Primary outbound route interface IP via UDP connect trick (no packets sent!)
    if let Ok(sock) = std::net::UdpSocket::bind("0.0.0.0:0")
        && sock.connect("8.8.8.8:80").is_ok()
        && let Ok(local) = sock.local_addr()
    {
        let ip = local.ip().to_string();
        if is_usable_lan_ipv4(&ip) {
            ips.push(ip);
        }
    }

    // 2. Enumerate all interfaces in-process for Tailscale (`100.x`) / secondary LANs.
    for ip in enumerate_interface_lan_ipv4s() {
        if !ips.contains(&ip) {
            ips.push(ip);
        }
    }

    if ips.is_empty() {
        vec![format!("ws://127.0.0.1:{port}/ws")]
    } else {
        ips.into_iter()
            .map(|ip| format!("ws://{ip}:{port}/ws"))
            .collect()
    }
}

/// Compute the direct WebSocket endpoints a daemon listening on `addr` should advertise.
pub fn advertised_direct_endpoints_for_listen(addr: SocketAddr) -> Vec<String> {
    let port = addr.port();
    if addr.ip().is_unspecified() {
        discover_lan_ws_endpoints(port)
    } else if addr.ip().is_ipv6() {
        vec![format!("ws://[{}]:{port}/ws", addr.ip())]
    } else {
        vec![format!("ws://{}:{port}/ws", addr.ip())]
    }
}

pub struct DaemonConfig {
    pub home_dir: PathBuf,
    pub listen_addr: SocketAddr,
    pub relay_url: Option<String>,
    /// When `true` (e.g. explicit `--listen <IP:PORT>`), fail fast if the port is already
    /// occupied instead of silently falling back into `6868..=6999`.
    pub explicit_listen: bool,
}

pub(crate) const QUOTA_CACHE_TTL: Duration = Duration::from_secs(60);
pub(crate) const QUOTA_ERROR_CACHE_TTL: Duration = Duration::from_secs(15);
pub(crate) const ANTIGRAVITY_ACTIVE_AGENT_QUOTA_TTL: Duration = Duration::from_secs(300);

#[derive(Clone)]
pub(crate) struct CachedQuotaSnapshots {
    pub(crate) snapshots: Vec<ProviderQuotaSnapshot>,
    pub(crate) fetched_at: std::time::Instant,
    pub(crate) antigravity_fetched_at: Option<std::time::Instant>,
    pub(crate) has_error: bool,
    pub(crate) auth_fingerprints: orbit_providers::ProviderAuthFingerprints,
}

// ==================== DAEMON RUNTIME ====================

type LastAccountResetFired = (chrono::DateTime<chrono::Utc>, std::time::Instant);

pub struct DaemonRuntime {
    pub(crate) exporter: std::sync::OnceLock<Arc<telemetry::Exporter>>,
    pub(crate) rpc_count: std::sync::atomic::AtomicU64,
    pub(crate) relay_connected: std::sync::atomic::AtomicBool,
    pub plugins: Arc<plugins::PluginRuntime>,
    pub host_info: HostInfo,
    pub keypair: HostIdentityKeypair,
    pub store: Arc<OrbitStore>,
    pub orchestrator: Arc<AgentOrchestrator>,
    pub attachments: Arc<AttachmentStagingManager>,
    pub home_dir: PathBuf,
    pub pairing_secret: String,
    pub(crate) pairing_secret_cache: PairingSecretCache,
    pairing_secret_watcher: AsyncMutex<Option<notify::RecommendedWatcher>>,
    provider_auth_watcher: AsyncMutex<Option<notify::RecommendedWatcher>>,
    provider_auth_watch_gen: Arc<std::sync::atomic::AtomicU64>,
    last_observed_auth_fingerprints: Arc<RwLock<orbit_providers::ProviderAuthFingerprints>>,
    pub pairing_secret_rotated_tx: broadcast::Sender<()>,
    pub(crate) mesh_token_revoked_tx: broadcast::Sender<MeshTokenRevocationEvent>,
    pub(crate) mesh_token_revocation_gen: std::sync::atomic::AtomicU64,
    pub(crate) active_session_meshes: std::sync::RwLock<HashMap<String, usize>>,
    pub mcp_token: String,
    pub side_mcp_tokens: crate::mcp::SideMcpTokenRegistry,
    pub listen_port: Arc<RwLock<u16>>,
    pub listen_addr: Arc<RwLock<Option<SocketAddr>>>,
    pub orch_config: Arc<RwLock<OrchestrationConfig>>,
    pub delivery: Arc<AgentMessageDelivery>,
    pub finish_subs: Arc<FinishSubscriptionManager>,
    pub connected_hosts: Arc<ConnectedHostsManager>,
    pub scheduler: Arc<ScheduleEngine>,
    pub conditional_timers: Arc<ConditionalTimerEngine>,
    pub idle_cleanup: Arc<IdleRuntimeCleanup>,
    pub keep_awake: Arc<KeepAwakeManager>,
    pub goals: Arc<GoalMonitorEngine>,
    pub triggers: Arc<EventTriggerEngine>,
    pub workflows: Arc<WorkflowEngine>,
    pub symbol_index: Arc<WorkspaceSymbolIndex>,
    pub workspace_watcher: Arc<crate::workspace_watcher::WorkspaceWatcherManager>,
    pub lsp: Arc<LspManager>,
    pub browser: Arc<BrowserManager>,
    pub side_sessions: Arc<crate::side_session::SideSessionManager>,
    pub hooks: Arc<HooksEngine>,
    pub im_channels: Arc<ImChannelBridge>,
    pub personal_router: Arc<crate::personal_router::PersonalRouterManager>,
    pub account_slots: Arc<crate::account_slots::AccountSlotsManager>,
    pub account_login: Arc<crate::account_login::AccountLoginManager>,
    pub task_router: Arc<crate::task_router::TaskRouterManager>,
    pub harness_installer: Arc<crate::harness_installer::CliInstallerManager>,
    pub push: Arc<PushManager>,
    pub(crate) voice: voice::VoiceService,
    pub(crate) media_preview: Arc<crate::media_preview::MediaPreviewService>,
    available_providers: Arc<RwLock<Vec<ProviderKind>>>,
    provider_catalogs: Arc<RwLock<Option<Vec<ProviderModelCatalog>>>>,
    provider_catalogs_auth_fingerprints:
        Arc<RwLock<Option<orbit_providers::ProviderAuthFingerprints>>>,
    provider_catalogs_binaries:
        Arc<RwLock<Option<Vec<crate::server::catalog_cache::ProviderBinaryFingerprint>>>>,
    quota_cache: Arc<RwLock<Option<CachedQuotaSnapshots>>>,
    account_reset_wakeup_gen: Arc<std::sync::atomic::AtomicU64>,
    account_reset_wakeup_target: Arc<RwLock<Option<chrono::DateTime<chrono::Utc>>>>,
    account_reset_last_fired: Arc<RwLock<Option<LastAccountResetFired>>>,
    pub mcp_probe_cache: Arc<RwLock<HashMap<String, orbit_protocol::McpProbeResult>>>,
    pub mcp_config_lock: Arc<AsyncMutex<()>>,
    pub relay_url: Arc<RwLock<Option<String>>>,
    relay_task: AsyncMutex<Option<tokio::task::JoinHandle<()>>>,
    catalog_refresh_lock: AsyncMutex<()>,
    capabilities_refresh_lock: AsyncMutex<()>,
    cli_discovery_watch_gen: Arc<std::sync::atomic::AtomicU64>,
    quota_refresh_lock: AsyncMutex<()>,
    pub(crate) upgrade_lock: AsyncMutex<()>,
    /// Internal graceful-shutdown trigger fired by the authenticated loopback
    /// `POST /internal/shutdown` RPC (Windows has no `SIGTERM`; `schtasks /End` and
    /// `taskkill /F` would otherwise skip cursor flushing and resource cleanup).
    pub(crate) graceful_shutdown: crate::server::GracefulShutdownTrigger,
}

fn write_temp_keypair_file_0600(home_dir: &Path, raw: &str) -> std::io::Result<PathBuf> {
    use std::io::Write;
    crate::platform::reject_link_or_reparse_point(home_dir)?;
    let tmp_path = home_dir.join(format!(
        ".host-keypair.json.tmp.{}",
        Uuid::new_v4().simple()
    ));
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut file = opts.open(&tmp_path)?;
    if let Err(err) = crate::platform::harden_private_file(&tmp_path)
        .and_then(|()| file.write_all(raw.as_bytes()))
        .and_then(|()| file.sync_all())
    {
        drop(file);
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err);
    }
    drop(file);
    Ok(tmp_path)
}

fn load_or_create_host_keypair_with_hardened(
    home_dir: &Path,
    file_hardened: bool,
) -> anyhow::Result<HostIdentityKeypair> {
    let keypair_path = home_dir.join("host-keypair.json");
    crate::platform::reject_link_or_reparse_point(&keypair_path)?;
    if keypair_path.try_exists()? {
        if !file_hardened {
            crate::platform::harden_private_file(&keypair_path)?;
        }
        let raw = std::fs::read_to_string(&keypair_path)?;
        return Ok(serde_json::from_str::<HostIdentityKeypair>(&raw)?);
    }
    let generated = HostIdentityKeypair::generate()?;
    let raw = serde_json::to_string_pretty(&generated)?;
    // Temp file + 0600 / protected DACL + exclusive hard_link publication so concurrent
    // first-time bootstraps converge on a single host identity with zero overwrite race.
    let tmp_path = write_temp_keypair_file_0600(home_dir, &raw)?;
    let link_res = std::fs::hard_link(&tmp_path, &keypair_path);
    let _ = std::fs::remove_file(&tmp_path);
    match link_res {
        Ok(()) => Ok(generated),
        Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => {
            crate::platform::reject_link_or_reparse_point(&keypair_path)?;
            crate::platform::harden_private_file(&keypair_path)?;
            let winning = std::fs::read_to_string(&keypair_path)?;
            Ok(serde_json::from_str::<HostIdentityKeypair>(&winning)?)
        }
        Err(err) => Err(err.into()),
    }
}

fn open_signed_store(
    home_dir: &Path,
    keypair: &HostIdentityKeypair,
) -> anyhow::Result<Arc<OrbitStore>> {
    let store = Arc::new(OrbitStore::open(home_dir.join("orbit.db"))?);
    use sha2::Digest as _;
    let mut digest = sha2::Sha256::new();
    digest.update(b"orbit/audit-ed25519/v1");
    digest.update(*zeroize::Zeroizing::new(keypair.private_bytes()?));
    let key_bytes = zeroize::Zeroizing::new(<[u8; 32]>::from(digest.finalize()));
    store.set_audit_identity(
        keypair.host_id()?,
        ed25519_dalek::SigningKey::from_bytes(&key_bytes),
    )?;
    Ok(store)
}

/// Own the child egress listener in the detached shim so daemon restarts preserve its address and token.
pub async fn run_tool_shim(
    socket: &Path,
    mut spec: orbit_shim::ShimSpawnSpec,
) -> anyhow::Result<()> {
    struct CleanupPathsGuard(Vec<PathBuf>);
    impl Drop for CleanupPathsGuard {
        fn drop(&mut self) {
            for p in &self.0 {
                let _ = std::fs::remove_file(p);
            }
        }
    }
    let mut early_cleanup = CleanupPathsGuard(spec.cleanup_paths.clone());
    let Some(policy) = spec
        .sandbox
        .clone()
        .filter(|p| p.mode != orbit_protocol::SandboxMode::Off)
    else {
        early_cleanup.0.clear();
        return Ok(orbit_shim::run_shim(socket, spec).await?);
    };
    let home = spec
        .env
        .get("ORBIT_HOME")
        .map(PathBuf::from)
        .ok_or_else(|| anyhow::anyhow!("sandbox host home missing"))?;
    let store = tokio::task::spawn_blocking(move || -> anyhow::Result<_> {
        let keypair =
            serde_json::from_reader(std::fs::File::open(home.join("host-keypair.json"))?)?;
        open_signed_store(&home, &keypair)
    })
    .await??;
    let agent = spec.env.get("ORBIT_AGENT_ID").cloned();
    let proxy = if policy.allow_network && spec.egress_proxy_url.is_none() {
        let proxy = egress_proxy::start(policy, store.clone(), agent.clone()).await?;
        spec.egress_proxy_url = Some(proxy.url.clone());
        Some(proxy)
    } else {
        None
    };
    let bridge_socket = proxy
        .as_ref()
        .and_then(|p| p.bridge_socket())
        .map(Path::to_path_buf);
    let orbit_exe = crate::manager::resolve_orbit_exe();
    early_cleanup.0.clear();
    let result = orbit_shim::run_shim_with_bridge(
        socket,
        spec,
        bridge_socket.as_deref(),
        Some(orbit_exe.as_path()),
    )
    .await;
    if result.is_err() {
        let store_bg = store.clone();
        let agent_bg = agent.clone();
        let _ = tokio::task::spawn_blocking(move || {
            let _ = store_bg.append_audit_event(
                "sandbox",
                "launch",
                "shim",
                agent_bg.as_deref(),
                "block",
                &serde_json::Value::Null,
            );
        })
        .await;
    }
    drop(proxy);
    Ok(result?)
}

pub(crate) fn resolve_user_home() -> PathBuf {
    crate::platform::resolve_user_home_dir().unwrap_or_else(|| PathBuf::from("."))
}

impl DaemonRuntime {
    pub(crate) fn spawn_memory_rpc<
        F: Future<Output = anyhow::Result<WireMessage>> + Send + 'static,
    >(
        &self,
        session: &SessionContext,
        request_id: Uuid,
        path: PathBuf,
        out_tx: &mpsc::Sender<SessionFrame>,
        zstd: bool,
        run: impl FnOnce(memory::MemoryEngine, String) -> F + Send + 'static,
    ) {
        let store = self.store.clone();
        let engine = self.orchestrator.memory.clone();
        let tx = out_tx.clone();
        session.spawn_tracked(async move {
            let msg = match authorize_workspace_mutation_cwd(&store, &path).await {
                Ok(root) => match root.to_str() {
                    Some(root) => run(engine, root.to_owned())
                        .await
                        .unwrap_or_else(|e| rpc_err(request_id, "project_memory_error", e)),
                    None => rpc_err(
                        request_id,
                        "project_memory_error",
                        "workspace path must be UTF-8",
                    ),
                },
                Err(e) => rpc_err(request_id, "workspace_denied", e),
            };
            let _ = tx.send(SessionFrame::Wire { msg, zstd }).await;
        });
    }

    /// Lightweight, side-effect-free runtime bootstrap (safe for `orbit pair`, `orbit status`,
    /// and tests). Call [`DaemonRuntime::activate_server`] after binding the TCP listener to start
    /// shim recovery, connected hosts, finish subscriptions, scheduler, and idle cleanup.
    pub async fn bootstrap(home_dir: &Path) -> anyhow::Result<Arc<Self>> {
        orbit_providers::antigravity::install_log_opener(crate::plugins::open_log);
        let shims_dir = home_dir.join("shims");
        let runtime_dir = home_dir.join("runtime");
        #[cfg(not(windows))]
        {
            ensure_private_dir(home_dir)?;
            ensure_private_dir(&shims_dir)?;
            ensure_private_dir(&runtime_dir)?;
        }
        #[cfg(windows)]
        {
            for dir in [home_dir, shims_dir.as_path(), runtime_dir.as_path()] {
                crate::platform::reject_link_or_reparse_point(dir)?;
                std::fs::create_dir_all(dir)?;
            }
        }

        let keypair_path = home_dir.join("host-keypair.json");
        let pairing_path = home_dir.join(PAIRING_SECRET_FILENAME);
        let mcp_path = home_dir.join("mcp-token");
        for cred in [
            keypair_path.as_path(),
            pairing_path.as_path(),
            mcp_path.as_path(),
        ] {
            crate::platform::reject_link_or_reparse_point(cred)?;
        }
        let keypair_exists = keypair_path.try_exists()?;
        let pairing_exists = pairing_path.try_exists()?;
        let mcp_exists = mcp_path.try_exists()?;

        let mut bootstrap_batch: Vec<(&Path, bool)> = Vec::with_capacity(6);
        #[cfg(windows)]
        {
            bootstrap_batch.push((home_dir, true));
            bootstrap_batch.push((shims_dir.as_path(), true));
            bootstrap_batch.push((runtime_dir.as_path(), true));
        }
        if keypair_exists {
            bootstrap_batch.push((keypair_path.as_path(), false));
        }
        if pairing_exists {
            bootstrap_batch.push((pairing_path.as_path(), false));
        }
        if mcp_exists {
            bootstrap_batch.push((mcp_path.as_path(), false));
        }
        orbit_shim::harden_private_paths(&bootstrap_batch)?;
        orbit_providers::set_snapshot_orbit_home(home_dir);

        let keypair = load_or_create_host_keypair_with_hardened(home_dir, keypair_exists)?;

        let persisted = DaemonPersistedConfig::load(home_dir);
        let pairing_secret =
            load_or_create_pairing_secret_with_hardened(home_dir, true, pairing_exists)?;
        let pairing_secret_cache =
            PairingSecretCache::new(home_dir.to_path_buf(), pairing_secret.clone());
        let mcp_token =
            crate::mcp::load_or_create_mcp_token_with_hardened(home_dir, true, mcp_exists)?;
        let listen_port = Arc::new(RwLock::new(
            persisted.listen_addr.map(|a| a.port()).unwrap_or(0),
        ));
        let listen_addr = Arc::new(RwLock::new(persisted.listen_addr));
        let keep_awake_enabled = persisted.orchestration.keep_awake_while_running;
        let orch_config = Arc::new(RwLock::new(persisted.orchestration));

        let host_id = keypair.host_id()?;
        let store = open_signed_store(home_dir, &keypair)?;
        match store.reconcile_failed_launch_provider_subagents() {
            Ok(healed) if healed > 0 => {
                tracing::info!(
                    healed,
                    "reconciled stale running provider subagents whose launch tool call failed"
                );
            }
            Ok(_) => {}
            Err(err) => {
                tracing::warn!(
                    error = %err,
                    "failed to reconcile stale provider subagents on startup"
                );
            }
        }
        sandbox::register(home_dir, &store);
        let scripts = WorkspaceScriptRegistry::new();
        let keep_awake = Arc::new(KeepAwakeManager::new(keep_awake_enabled));
        let provider_catalogs = Arc::new(RwLock::new(None));
        let hooks = HooksEngine::new(home_dir.to_path_buf());
        let _ = hooks.audit_store.set(store.clone());
        let orchestrator = AgentOrchestrator::new(
            home_dir.to_path_buf(),
            host_id.clone(),
            mcp_token.clone(),
            listen_port.clone(),
            orch_config.clone(),
            store.clone(),
            scripts,
            keep_awake.clone(),
            provider_catalogs.clone(),
            hooks.clone(),
        )
        .await;
        let ka_bcast_tx = orchestrator.broadcast_tx.clone();
        keep_awake.set_on_status_change(move |status| {
            let _ = ka_bcast_tx.send(DaemonBroadcast::KeepAwakeStatusUpdated(status));
        });
        let attachments = Arc::new(AttachmentStagingManager::new(home_dir));

        let orch_for_dispatch = orchestrator.clone();
        let delivery = AgentMessageDelivery::new(
            DEFAULT_COALESCE_WINDOW,
            Arc::new(move |batch| {
                let orch = orch_for_dispatch.clone();
                Box::pin(async move { orch.dispatch_coalesced_batch(batch).await })
            }),
        );
        orchestrator.set_message_delivery(delivery.clone()).await;

        let connected_hosts = ConnectedHostsManager::new(host_id.clone(), store.clone());
        let finish_subs = FinishSubscriptionManager::new(
            host_id.clone(),
            store.clone(),
            orchestrator.clone(),
            delivery.clone(),
            connected_hosts.clone(),
        );
        let scheduler = ScheduleEngine::new(store.clone(), orchestrator.clone(), delivery.clone());
        let conditional_timers =
            ConditionalTimerEngine::new(store.clone(), orchestrator.clone(), delivery.clone());
        orchestrator
            .set_conditional_timers(conditional_timers.clone())
            .await;
        let timers_for_admission = conditional_timers.clone();
        delivery
            .set_on_admitted(Arc::new(move |recipient_id, kind, sender_id| {
                let timers = Arc::clone(&timers_for_admission);
                Box::pin(async move {
                    if matches!(
                        kind,
                        AgentMessageKind::DirectMessage | AgentMessageKind::FinishNotification
                    ) {
                        timers
                            .notify_agent_message(&recipient_id, sender_id.as_deref())
                            .await;
                    }
                })
            }))
            .await;
        let goals = GoalMonitorEngine::new(
            store.clone(),
            &orchestrator,
            delivery.clone(),
            keep_awake.clone(),
        );
        goals.set_evaluator(Arc::new(crate::goals::HardenedCliGoalEvaluator::new(Some(
            provider_catalogs.clone(),
        ))));
        orchestrator.set_goals(&goals).await;
        let triggers = EventTriggerEngine::new(
            store.clone(),
            orchestrator.clone(),
            delivery.clone(),
            listen_port.clone(),
            home_dir,
        );
        let workflows = WorkflowEngine::new(store.clone(), &orchestrator, keep_awake.clone());
        let idle_cleanup = IdleRuntimeCleanup::new(
            store.clone(),
            orchestrator.clone(),
            delivery.clone(),
            finish_subs.clone(),
            orch_config.clone(),
        );
        let lsp = LspManager::new(home_dir.to_path_buf());
        let browser = BrowserManager::new(home_dir.to_path_buf());
        let im_channels =
            ImChannelBridge::new(store.clone(), orchestrator.clone(), listen_port.clone());
        let host_display_name = hostname_string();
        let push = PushManager::from_home(
            store.clone(),
            orchestrator.clone(),
            host_id.clone(),
            host_display_name.clone(),
            home_dir,
        )?;

        let home_for_probe = home_dir.to_path_buf();
        let available_providers = tokio::task::spawn_blocking(move || {
            let discovered = discover_installed_providers();
            let mut providers: Vec<orbit_protocol::ProviderKind> =
                discovered.into_iter().map(|d| d.kind).collect();
            if orbit_providers::has_any_installed_acp_agent(&home_for_probe) {
                providers.push(orbit_protocol::ProviderKind::Acp);
            }
            providers
        })
        .await
        .map_err(|e| anyhow::anyhow!("provider discovery task failed: {e}"))?;

        let persisted_relay = persisted.relay_url.clone();
        let advertised_listen = persisted
            .listen_addr
            .unwrap_or_else(|| SocketAddr::from(([127, 0, 0, 1], 6868)));
        let host_info = HostInfo {
            host_id,
            hostname: host_display_name,
            os: std::env::consts::OS.to_string(),
            arch: std::env::consts::ARCH.to_string(),
            public_key_b64: keypair.public_key_b64.clone(),
            protocol_version: PROTOCOL_VERSION,
            daemon_version: env!("CARGO_PKG_VERSION").to_string(),
            available_providers,
            relay_url: persisted_relay.clone(),
            direct_endpoints: advertised_direct_endpoints_for_listen(advertised_listen),
            supports_safe_queue_flush: true,
            board_cas_supported: true,
            composer_draft_sync_supported: true,
            supports_rich_side_sessions: true,
            supports_exact_create_mode: true,
            supports_media_preview: true,
            supports_cli_install: true,
            supports_command_kernel_v2: true,
        };
        let live_available_providers = Arc::new(RwLock::new(host_info.available_providers.clone()));

        let (pairing_secret_rotated_tx, _) = broadcast::channel(16);
        let (mesh_token_revoked_tx, _) = broadcast::channel(32);
        let side_mcp_tokens = crate::mcp::SideMcpTokenRegistry::default();
        let side_sessions = crate::side_session::SideSessionManager::new(
            home_dir.to_path_buf(),
            store.clone(),
            orchestrator.clone(),
            listen_port.clone(),
            side_mcp_tokens.clone(),
            orch_config.clone(),
        );
        let personal_router = crate::personal_router::PersonalRouterManager::new(
            home_dir.to_path_buf(),
            host_info.clone(),
            listen_port.clone(),
            mcp_token.clone(),
            store.clone(),
            orchestrator.clone(),
            connected_hosts.clone(),
        );
        let account_slots = crate::account_slots::AccountSlotsManager::open(home_dir)?;
        let account_login = crate::account_login::AccountLoginManager::new(home_dir);
        let task_router = crate::task_router::TaskRouterManager::open(home_dir);
        let harness_installer = crate::harness_installer::CliInstallerManager::new(
            home_dir.to_path_buf(),
            store.clone(),
            orchestrator.broadcast_tx.clone(),
        );
        orchestrator
            .set_personal_router(personal_router.clone())
            .await;
        orchestrator.set_account_slots(account_slots.clone()).await;
        im_channels
            .set_personal_router(personal_router.clone())
            .await;

        let symbol_index = Arc::new(WorkspaceSymbolIndex::with_external_provider(Arc::new(
            crate::lsp::LspExternalSymbolProvider::new(Arc::clone(&lsp)),
        )));
        let sym_for_watch = Arc::clone(&symbol_index);
        let orch_for_watch = Arc::clone(&orchestrator);
        let bcast_for_watch = orchestrator.broadcast_tx.clone();
        let workspace_watcher = crate::workspace_watcher::WorkspaceWatcherManager::new(
            move |batch| {
                if batch.is_primary_root_event {
                    sym_for_watch.invalidate(&batch.canonical_root);
                    let root = batch.canonical_root.clone();
                    if root.exists() {
                        let memory = orch_for_watch.memory.clone();
                        let paths = if batch.revalidation_paths.is_empty() {
                            batch.changed_paths.clone()
                        } else {
                            batch.revalidation_paths
                        };
                        tokio::spawn(async move {
                            if !root.exists() {
                                tracing::debug!(
                                    root = %root.display(),
                                    "skipping project memory watcher reconciliation for deleted workspace"
                                );
                                return;
                            }
                            if let Some(cwd) = root.to_str()
                                && let Err(error) = memory.changed(cwd, paths).await
                            {
                                tracing::warn!(%error, "project memory watcher reconciliation failed");
                            }
                        });
                    } else {
                        tracing::debug!(
                            root = %root.display(),
                            "skipping project memory watcher reconciliation for deleted workspace"
                        );
                    }
                }
                if batch.skills_or_rules_changed {
                    let orch_bg = Arc::clone(&orch_for_watch);
                    let ws_id = batch.workspace_id.clone();
                    tokio::spawn(async move {
                        orch_bg.invalidate_workspace_rules_cache(&ws_id).await;
                    });
                }
                let _ = bcast_for_watch.send(DaemonBroadcast::WorkspaceFilesChanged {
                    workspace_id: batch.workspace_id,
                    cwd: batch.cwd,
                    changed_paths: batch.changed_paths,
                    git_changed: batch.git_changed,
                    skills_or_rules_changed: batch.skills_or_rules_changed,
                });
            },
        );
        orchestrator
            .set_workspace_watcher(Arc::clone(&workspace_watcher))
            .await;

        let initial_auth_fingerprints = tokio::task::spawn_blocking(
            orbit_providers::resolve_default_provider_auth_fingerprints,
        )
        .await
        .unwrap_or_default();
        let plugin_home = home_dir.to_owned();
        let plugins =
            tokio::task::spawn_blocking(move || plugins::PluginRuntime::open(&plugin_home))
                .await??;
        Ok(Arc::new(Self {
            exporter: Default::default(),
            rpc_count: Default::default(),
            relay_connected: Default::default(),
            plugins,
            host_info,
            keypair,
            store,
            orchestrator,
            attachments,
            home_dir: home_dir.to_path_buf(),
            pairing_secret,
            pairing_secret_cache,
            pairing_secret_watcher: AsyncMutex::new(None),
            provider_auth_watcher: AsyncMutex::new(None),
            provider_auth_watch_gen: Arc::new(std::sync::atomic::AtomicU64::new(0)),
            last_observed_auth_fingerprints: Arc::new(RwLock::new(initial_auth_fingerprints)),
            pairing_secret_rotated_tx,
            mesh_token_revoked_tx,
            mesh_token_revocation_gen: std::sync::atomic::AtomicU64::new(0),
            active_session_meshes: std::sync::RwLock::new(HashMap::new()),
            mcp_token,
            side_mcp_tokens,
            listen_port,
            listen_addr,
            orch_config,
            delivery,
            finish_subs,
            connected_hosts,
            scheduler,
            conditional_timers,
            idle_cleanup,
            keep_awake,
            goals,
            triggers,
            workflows,
            symbol_index,
            workspace_watcher,
            lsp,
            browser,
            side_sessions,
            hooks,
            im_channels,
            personal_router,
            account_slots,
            account_login,
            task_router,
            harness_installer,
            push,
            voice: voice::VoiceService::new(home_dir),
            media_preview: Arc::new(crate::media_preview::MediaPreviewService::new(home_dir)),
            available_providers: live_available_providers,
            provider_catalogs,
            provider_catalogs_auth_fingerprints: Arc::new(RwLock::new(None)),
            provider_catalogs_binaries: Arc::new(RwLock::new(None)),
            quota_cache: Arc::new(RwLock::new(None)),
            account_reset_wakeup_gen: Arc::new(std::sync::atomic::AtomicU64::new(0)),
            account_reset_wakeup_target: Arc::new(RwLock::new(None)),
            account_reset_last_fired: Arc::new(RwLock::new(None)),
            mcp_probe_cache: Arc::new(RwLock::new(HashMap::new())),
            mcp_config_lock: Arc::new(AsyncMutex::new(())),
            relay_url: Arc::new(RwLock::new(persisted_relay)),
            relay_task: AsyncMutex::new(None),
            catalog_refresh_lock: AsyncMutex::new(()),
            capabilities_refresh_lock: AsyncMutex::new(()),
            cli_discovery_watch_gen: Arc::new(std::sync::atomic::AtomicU64::new(0)),
            quota_refresh_lock: AsyncMutex::new(()),
            upgrade_lock: AsyncMutex::new(()),
            graceful_shutdown: crate::server::GracefulShutdownTrigger::default(),
        }))
    }

    pub fn register_active_session_mesh(&self, mesh_id: &str) {
        let clean = mesh_id.trim();
        if clean.is_empty() {
            return;
        }
        if let Ok(mut guard) = self.active_session_meshes.write() {
            *guard.entry(clean.to_string()).or_insert(0) += 1;
        }
    }

    pub fn unregister_active_session_mesh(&self, mesh_id: &str) {
        let clean = mesh_id.trim();
        if clean.is_empty() {
            return;
        }
        if let Ok(mut guard) = self.active_session_meshes.write()
            && let Some(count) = guard.get_mut(clean)
        {
            if *count <= 1 {
                guard.remove(clean);
            } else {
                *count -= 1;
            }
        }
    }

    pub fn snapshot_active_session_meshes(&self) -> std::collections::HashSet<String> {
        self.active_session_meshes
            .read()
            .map(|guard| guard.keys().cloned().collect())
            .unwrap_or_default()
    }

    /// Record the active bound TCP socket address and activate all background orchestration loops.
    pub async fn activate_server(self: &Arc<Self>, bound_addr: SocketAddr) {
        *self.listen_port.write().await = bound_addr.port();
        *self.listen_addr.write().await = Some(bound_addr);
        write_live_addr_files(&self.home_dir, bound_addr);

        // 0. Watch `$ORBIT_HOME/pairing-secret` via a single non-recursive OS watcher (0 polling)
        {
            let mut slot = self.pairing_secret_watcher.lock().await;
            if slot.is_none() {
                *slot = spawn_pairing_secret_watcher(Arc::clone(self));
            }
        }
        // 0b. Watch host CLI credential files (`agy`/`codex`/`claude`) non-recursively so external
        // SSH logins/logouts immediately invalidate stale quota caches and notify open clients.
        {
            let mut slot = self.provider_auth_watcher.lock().await;
            if slot.is_none() {
                *slot = spawn_provider_auth_watcher(Arc::clone(self));
            }
        }

        // 1. Reattach surviving shims now that the MCP server port is known
        self.orchestrator.activate_runtime().await;
        // 2. Establish outbound Daemon-to-Daemon mesh connections
        self.connected_hosts.start_all().await;
        // 3. Resume any persisted finish subscriptions & armed conditional timers across restarts
        self.finish_subs.start_recovery().await;
        self.conditional_timers.start_recovery().await;
        // 3b. Recover active autonomous Goals, streaming Monitor watches & interrupted Workflows
        self.goals.start_recovery().await;
        self.workflows.start_recovery().await;
        // 3c. Start event-driven GitHub PR/Issue/CI polling fallback loop
        self.triggers.spawn_background_poller().await;
        // 3d. Start Bidirectional IM Channels bridge & NAT-friendly pollers
        self.im_channels.start().await;
        // 3e. Start Native Mobile Background Push dispatcher (APNs / FCM / HarmonyOS Push Kit)
        self.push.start().await;
        // 4. Start event-driven Cron/Heartbeat scheduler, Idle Runtime Cleanup, Attachment Sweeper, LSP & Browser Reapers
        drop(self.scheduler.spawn_background());
        drop(self.idle_cleanup.spawn_background());
        drop(self.attachments.spawn_background_sweeper());
        drop(self.lsp.spawn_idle_reaper());
        drop(self.browser.spawn_idle_reaper());

        // 4a. Start OS-native debounced file watching only for workspaces currently hosting active
        // (non-archived, non-Closed) sessions; idle historical workspaces activate lazily when a
        // session starts/unarchives or a workspace is explicitly created/unarchived.
        if let Ok(active_workspaces) = crate::manager::with_store(&self.store, |s| {
            let active_agent_ws: std::collections::HashSet<String> = s
                .list_agents_filtered(None, false, true, None)
                .unwrap_or_default()
                .into_iter()
                .filter(|a| !matches!(a.status, orbit_protocol::AgentStatus::Closed))
                .map(|a| a.workspace_id)
                .collect();
            s.list_workspaces_filtered(false, true)
                .unwrap_or_default()
                .into_iter()
                .filter(|w| active_agent_ws.contains(&w.workspace_id))
                .filter_map(|w| {
                    let p = PathBuf::from(&w.cwd);
                    p.is_dir().then_some((w.workspace_id, p))
                })
                .collect::<Vec<_>>()
        })
        .await
        {
            self.workspace_watcher
                .watch_active_workspaces_async(&active_workspaces);
        }

        // 4b. Incrementally backfill legacy daemon `timeline_events` into `timeline_events_fts`
        if !self.store.is_daemon_fts_backfill_done() {
            let store_bg = Arc::clone(&self.store);
            tokio::spawn(async move {
                const BACKFILL_BATCH_SIZE: usize = 200;
                const MAX_CONSECUTIVE_ERRORS: u32 = 5;
                let mut consecutive_errors: u32 = 0;
                loop {
                    let store_step = Arc::clone(&store_bg);
                    let step = tokio::task::spawn_blocking(move || {
                        store_step.backfill_daemon_fts_batch(BACKFILL_BATCH_SIZE)
                    })
                    .await;
                    match step {
                        Ok(Ok(progress)) => {
                            consecutive_errors = 0;
                            if progress.done {
                                break;
                            }
                            tokio::time::sleep(Duration::from_millis(15)).await;
                        }
                        Ok(Err(err)) => {
                            consecutive_errors += 1;
                            warn!(
                                error = %err,
                                attempt = consecutive_errors,
                                "daemon FTS5 backfill batch failed"
                            );
                            if consecutive_errors >= MAX_CONSECUTIVE_ERRORS {
                                warn!(
                                    "aborting daemon FTS5 background backfill after repeated errors"
                                );
                                break;
                            }
                            let backoff_ms = 50u64
                                .saturating_mul(1u64 << (consecutive_errors - 1).min(4))
                                .min(1000);
                            tokio::time::sleep(Duration::from_millis(backoff_ms)).await;
                        }
                        Err(join_err) => {
                            warn!(
                                error = %join_err,
                                "daemon FTS5 backfill worker task aborted"
                            );
                            break;
                        }
                    }
                }
            });
        }

        // 5. Warm login-shell environment snapshot & TTL-cached provider model catalogs in background
        orbit_providers::set_snapshot_orbit_home(&self.home_dir);
        let rt_warm = Arc::clone(self);
        tokio::spawn(async move {
            let env_map = orbit_providers::resolve_login_shell_env().await;
            let stats = orbit_providers::shell_snapshot_stats();
            tracing::debug!(
                shell = %stats.shell,
                var_count = env_map.len(),
                hits = stats.hits,
                misses = stats.misses,
                disk_hits = stats.disk_hits,
                "Login shell environment snapshot warmed"
            );
            // Re-scan installed providers after login-shell warmup so CLIs installed via
            // nvm/volta/bun/pnpm/homebrew immediately appear without requiring a second restart.
            let _ = rt_warm.refresh_host_capabilities(false).await;
            let _ = rt_warm.get_or_probe_provider_catalogs(false).await;
            if rt_warm.account_slots.refresh_detected_accounts(false).await {
                let _ = rt_warm
                    .orchestrator
                    .broadcast_tx
                    .send(crate::manager::DaemonBroadcast::AccountSlotsUpdated);
            }
            rt_warm.schedule_next_account_reset_wakeup().await;
        });

        // 5b. Event-driven account reset wakeup watcher: whenever a quota refresh or quota-blocked
        // failover arrives, arm (or cancel) a single targeted `resets_at + 15s` probe timer so
        // exhausted accounts recover promptly without aggressive background polling.
        let rt_reset = Arc::downgrade(self);
        let mut reset_rx = self.orchestrator.broadcast_tx.subscribe();
        tokio::spawn(async move {
            loop {
                match reset_rx.recv().await {
                    Ok(
                        DaemonBroadcast::AccountSlotsUpdated
                        | DaemonBroadcast::QuotasUpdated { .. },
                    ) => {
                        let Some(rt) = rt_reset.upgrade() else {
                            break;
                        };
                        rt.schedule_next_account_reset_wakeup().await;
                    }
                    Ok(DaemonBroadcast::ConversationFailoverUpdated(state))
                        if state.status.is_quota_blocked() =>
                    {
                        let Some(rt) = rt_reset.upgrade() else {
                            break;
                        };
                        rt.schedule_next_account_reset_wakeup().await;
                    }
                    Ok(_) => {}
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                        let Some(rt) = rt_reset.upgrade() else {
                            break;
                        };
                        rt.schedule_next_account_reset_wakeup().await;
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                }
            }
        });

        // 6. Refresh installed bundled orchestration skills if previously enabled
        let installed_skills = self.orch_config.read().await.installed_skills.clone();
        if !installed_skills.is_empty() {
            tokio::task::spawn_blocking(move || {
                let user_home = resolve_user_home();
                let _ = crate::skills::sync_orchestration_skills(&user_home, &installed_skills);
            });
        }
    }

    async fn resolve_catalog_auth_fingerprints(
        &self,
        agy_slot_dir: Option<PathBuf>,
    ) -> orbit_providers::ProviderAuthFingerprints {
        tokio::task::spawn_blocking(move || {
            let mut fp = orbit_providers::resolve_default_provider_auth_fingerprints();
            if let Some(slot_dir) = agy_slot_dir {
                fp.antigravity =
                    orbit_providers::auth_fingerprint::antigravity_auth_fingerprint_in_dir(
                        &slot_dir.join(".gemini").join("antigravity-cli"),
                    );
            }
            fp
        })
        .await
        .unwrap_or_default()
    }

    pub(crate) async fn invalidate_provider_catalog_cache(&self) {
        *self.provider_catalogs.write().await = None;
        *self.provider_catalogs_auth_fingerprints.write().await = None;
        *self.provider_catalogs_binaries.write().await = None;
        let home = self.home_dir.clone();
        let _ = tokio::task::spawn_blocking(move || {
            remove_model_catalog_cache(&home);
        })
        .await;
    }

    pub async fn get_or_probe_provider_catalogs(
        &self,
        force_refresh: bool,
    ) -> Vec<ProviderModelCatalog> {
        let agy_slot_dir = self.account_slots.antigravity_model_probe_slot_dir().await;
        let current_fp = self
            .resolve_catalog_auth_fingerprints(agy_slot_dir.clone())
            .await;
        let current_bins = tokio::task::spawn_blocking(
            crate::server::catalog_cache::compute_installed_provider_fingerprints,
        )
        .await
        .unwrap_or_default();
        if !force_refresh
            && self
                .provider_catalogs_auth_fingerprints
                .read()
                .await
                .as_ref()
                == Some(&current_fp)
            && self.provider_catalogs_binaries.read().await.as_ref() == Some(&current_bins)
            && let Some(cached) = self.provider_catalogs.read().await.clone()
        {
            return cached;
        }
        let _guard = self.catalog_refresh_lock.lock().await;
        let agy_slot_dir = self.account_slots.antigravity_model_probe_slot_dir().await;
        let current_fp = self
            .resolve_catalog_auth_fingerprints(agy_slot_dir.clone())
            .await;
        let current_bins = tokio::task::spawn_blocking(
            crate::server::catalog_cache::compute_installed_provider_fingerprints,
        )
        .await
        .unwrap_or_default();
        if !force_refresh
            && self
                .provider_catalogs_auth_fingerprints
                .read()
                .await
                .as_ref()
                == Some(&current_fp)
            && self.provider_catalogs_binaries.read().await.as_ref() == Some(&current_bins)
            && let Some(cached) = self.provider_catalogs.read().await.clone()
        {
            return cached;
        }
        let had_previous_fp = self
            .provider_catalogs_auth_fingerprints
            .read()
            .await
            .is_some();
        if !force_refresh && !had_previous_fp {
            let home_for_cache = self.home_dir.clone();
            if let Ok(Some(disk_cached)) =
                tokio::task::spawn_blocking(move || load_fresh_model_catalog_cache(&home_for_cache))
                    .await
            {
                *self.provider_catalogs.write().await = Some(disk_cached.clone());
                *self.provider_catalogs_auth_fingerprints.write().await = Some(current_fp);
                *self.provider_catalogs_binaries.write().await = Some(current_bins);
                return disk_cached;
            }
        } else {
            let home_for_remove = self.home_dir.clone();
            let _ = tokio::task::spawn_blocking(move || {
                remove_model_catalog_cache(&home_for_remove);
            })
            .await;
        }
        let probed =
            probe_all_provider_models_with_overrides(force_refresh, agy_slot_dir.as_deref()).await;
        *self.provider_catalogs.write().await = Some(probed.clone());
        *self.provider_catalogs_auth_fingerprints.write().await = Some(current_fp);
        *self.provider_catalogs_binaries.write().await = Some(current_bins);
        let home_for_save = self.home_dir.clone();
        let probed_for_save = probed.clone();
        let _ = tokio::task::spawn_blocking(move || {
            save_model_catalog_cache(&home_for_save, &probed_for_save);
        })
        .await;
        if force_refresh && self.orchestrator.broadcast_tx.receiver_count() > 0 {
            let _ = self
                .orchestrator
                .broadcast_tx
                .send(DaemonBroadcast::ProviderModelsUpdated(probed.clone()));
        }
        probed
    }

    pub(crate) async fn invalidate_account_caches_for_changed_providers(
        &self,
        changed: &[ProviderKind],
    ) {
        if changed.is_empty() {
            return;
        }
        if changed.contains(&ProviderKind::ClaudeCode) {
            orbit_providers::invalidate_claude_keychain_negative_cache();
        }
        *self.quota_cache.write().await = None;
        *self.provider_catalogs.write().await = None;
        *self.provider_catalogs_auth_fingerprints.write().await = None;
        let store = Arc::clone(&self.store);
        let home = self.home_dir.clone();
        let changed_owned = changed.to_vec();
        let _ = tokio::task::spawn_blocking(move || {
            remove_model_catalog_cache(&home);
            for prov in changed_owned {
                let _ = store.clear_default_slot_quota_samples(prov.slug());
            }
        })
        .await;
    }

    pub async fn get_or_probe_provider_quotas(&self) -> (Vec<ProviderQuotaSnapshot>, bool) {
        self.refresh_provider_quotas_with_spares(false).await
    }

    pub async fn refresh_provider_quotas_with_spares(
        &self,
        force_spares: bool,
    ) -> (Vec<ProviderQuotaSnapshot>, bool) {
        let active_slot_keys = self.orchestrator.live_provider_account_slots().await;
        let (mut snapshots, freshly_probed) = get_or_probe_provider_quotas_with(
            &self.quota_cache,
            &self.quota_refresh_lock,
            || {
                self.orchestrator
                    .has_live_provider_session(ProviderKind::Antigravity)
            },
            || async {
                tokio::task::spawn_blocking(
                    orbit_providers::resolve_default_provider_auth_fingerprints,
                )
                .await
                .unwrap_or_default()
            },
            std::time::Instant::now,
            probe_provider_quotas_with_options,
        )
        .await;
        let (slot_snaps, any_slot_freshly_probed) = self
            .account_slots
            .probe_configured_slot_quotas_with_active_status(force_spares, &active_slot_keys)
            .await;
        if !slot_snaps.is_empty() {
            snapshots.extend(slot_snaps);
        }
        orbit_protocol::canonicalize_provider_quotas(&mut snapshots);
        let mut slots_updated = self.account_slots.update_cached_quotas(&snapshots).await;
        if force_spares || any_slot_freshly_probed {
            slots_updated |= self
                .account_slots
                .refresh_detected_accounts(force_spares)
                .await;
        }
        if force_spares || any_slot_freshly_probed || slots_updated {
            let _ = self
                .orchestrator
                .broadcast_tx
                .send(crate::manager::DaemonBroadcast::AccountSlotsUpdated);
        }
        for updated in self
            .account_slots
            .reconcile_active_failovers(&snapshots)
            .await
        {
            let _ = self
                .orchestrator
                .broadcast_tx
                .send(crate::manager::DaemonBroadcast::ConversationFailoverUpdated(updated));
        }
        (snapshots, freshly_probed || any_slot_freshly_probed)
    }

    /// Arm (or reschedule) a single targeted background timer firing `15s` after the earliest
    /// exhausted account slot's `resets_at` timestamp (clamped to `[5s, 24h]`), so depleted
    /// accounts re-probe promptly and auto-resume blocked sessions / paused goals once reset.
    pub async fn schedule_next_account_reset_wakeup(self: &Arc<Self>) {
        let next_reset = self.account_slots.next_exhausted_slot_reset_at().await;
        let next_key =
            next_reset.and_then(|ts| chrono::DateTime::from_timestamp(ts.timestamp(), 0));
        if let Some(nk) = next_key
            && let Some((last_ts, last_at)) = *self.account_reset_last_fired.read().await
            && (nk == last_ts
                || (nk <= chrono::Utc::now() && last_at.elapsed() < Duration::from_secs(90)))
        {
            return;
        }
        {
            let mut target = self.account_reset_wakeup_target.write().await;
            if *target == next_key {
                return;
            }
            *target = next_key;
        }
        let seq = self
            .account_reset_wakeup_gen
            .fetch_add(1, Ordering::SeqCst)
            .wrapping_add(1);
        let Some(mut reset_at) = next_reset else {
            return;
        };
        let rt_weak = Arc::downgrade(self);
        tokio::spawn(async move {
            loop {
                let target_at = reset_at + chrono::Duration::seconds(15);
                let delay_secs = (target_at - chrono::Utc::now())
                    .num_seconds()
                    .clamp(5, 24 * 60 * 60) as u64;
                tokio::time::sleep(Duration::from_secs(delay_secs)).await;
                let Some(rt) = rt_weak.upgrade() else {
                    return;
                };
                if rt.account_reset_wakeup_gen.load(Ordering::SeqCst) != seq {
                    return;
                }
                if let Some(fired_key) = chrono::DateTime::from_timestamp(reset_at.timestamp(), 0) {
                    *rt.account_reset_last_fired.write().await =
                        Some((fired_key, std::time::Instant::now()));
                }
                *rt.account_reset_wakeup_target.write().await = None;
                // Invalidate the short-TTL host quota cache so both default and isolated slots probe fresh.
                *rt.quota_cache.write().await = None;
                let (snapshots, freshly_probed) =
                    rt.refresh_and_record_provider_quotas(true, None).await;
                if !freshly_probed {
                    rt.auto_recover_quota_blocked_sessions(&snapshots).await;
                }
                if rt.account_reset_wakeup_gen.load(Ordering::SeqCst) != seq {
                    return;
                }
                let Some(following) = rt.account_slots.next_exhausted_slot_reset_at().await else {
                    return;
                };
                // Avoid tight spin-probing if an upstream clock still reports the same already-past timestamp.
                if following <= chrono::Utc::now() {
                    return;
                }
                let following_key = chrono::DateTime::from_timestamp(following.timestamp(), 0);
                *rt.account_reset_wakeup_target.write().await = following_key;
                reset_at = following;
            }
        });
    }

    /// After a fresh quota refresh (from either ordinary polling or the targeted `resets_at`
    /// wakeup), clear any self-recovered failover states and—when `AutoAfterOptIn` is confirmed—
    /// automatically resume or switch non-archived, non-running quota-blocked conversations & goals.
    async fn auto_recover_quota_blocked_sessions(&self, snapshots: &[ProviderQuotaSnapshot]) {
        let policy = self.account_slots.get_policy().await;
        let auto_enabled = policy.mode == orbit_protocol::AccountFailoverMode::AutoAfterOptIn
            && policy.opt_in_confirmed;

        // 1. Self-slot recovery (conversation's own slot reset and has confirmed > 5% headroom).
        let self_recovered = self
            .account_slots
            .clear_self_recovered_failovers(snapshots)
            .await;
        for (agent_id, state, expected_msg_id) in self_recovered {
            let _ = self
                .orchestrator
                .broadcast_tx
                .send(crate::manager::DaemonBroadcast::ConversationFailoverUpdated(state));
            if auto_enabled {
                let orch = Arc::clone(&self.orchestrator);
                tokio::spawn(async move {
                    orch.resume_self_recovered_agent(&agent_id, expected_msg_id.as_deref())
                        .await;
                });
            }
        }

        // 2. Spare-slot recovery under AutoAfterOptIn (previously AllExhausted -> OfferAvailable).
        if !auto_enabled {
            return;
        }
        let failovers = self.account_slots.list_active_failovers().await;
        for state in failovers {
            if state.status != orbit_protocol::ConversationFailoverStatus::OfferAvailable {
                continue;
            }
            let Some(best) = state.candidates.first() else {
                continue;
            };
            let aid_check = state.agent_id.clone();
            let store = Arc::clone(&self.store);
            let eligible = tokio::task::spawn_blocking(move || {
                store.get_agent(&aid_check).ok().flatten().is_some_and(|a| {
                    a.archived_at.is_none()
                        && !matches!(
                            a.status,
                            orbit_protocol::AgentStatus::Running { .. }
                                | orbit_protocol::AgentStatus::Initializing
                        )
                })
            })
            .await
            .unwrap_or(false);
            if !eligible {
                continue;
            }
            let orch = Arc::clone(&self.orchestrator);
            let agent_id = state.agent_id.clone();
            let target_slot_id = best.slot_id.clone();
            tokio::spawn(async move {
                if let Err(err) = orch
                    .switch_conversation_account_with_options(
                        &agent_id,
                        None,
                        Some(target_slot_id),
                        false,
                        false,
                        None,
                    )
                    .await
                {
                    tracing::warn!(
                        agent_id = %agent_id,
                        error = %err,
                        "auto account recovery switch after quota reset failed"
                    );
                }
            });
        }
    }

    /// Invalidate caches, refresh detected default CLI logins, and propagate a host-wide default
    /// credential change (`agy login`, `codex login`, `claude auth login`) to existing same-provider
    /// sessions — including headless sessions with no UI client connected.
    pub(crate) async fn handle_external_default_auth_change(&self, changed: &[ProviderKind]) {
        if changed.is_empty() {
            return;
        }
        self.invalidate_account_caches_for_changed_providers(changed)
            .await;
        self.account_slots.refresh_detected_accounts(true).await;
        let _ = self
            .orchestrator
            .broadcast_tx
            .send(crate::manager::DaemonBroadcast::AccountSlotsUpdated);
        for prov in changed {
            if self
                .account_slots
                .default_slot_for(*prov)
                .await
                .as_deref()
                .is_none_or(|s| s == orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID)
            {
                self.orchestrator
                    .propagate_global_account_switch(
                        *prov,
                        Some(orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID.to_string()),
                        orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID,
                        orbit_protocol::AccountSwitchMigrationScope::All,
                    )
                    .await;
            }
        }
    }

    /// Reconcile host credential switches, refresh quotas (respecting singleflight + TTLs),
    /// persist account-partitioned `quota_samples`, and broadcast updates to open clients.
    pub async fn refresh_and_record_provider_quotas(
        &self,
        force_spares: bool,
        origin_session_id: Option<Uuid>,
    ) -> (Vec<ProviderQuotaSnapshot>, bool) {
        let pre_fp = tokio::task::spawn_blocking(
            orbit_providers::resolve_default_provider_auth_fingerprints,
        )
        .await
        .unwrap_or_default();
        let changed = {
            let mut guard = self.last_observed_auth_fingerprints.write().await;
            let diff = guard.changed_providers(&pre_fp);
            if !diff.is_empty() {
                *guard = pre_fp.clone();
            }
            diff
        };
        if !changed.is_empty() {
            self.handle_external_default_auth_change(&changed).await;
        }

        let (snapshots, freshly_probed) =
            self.refresh_provider_quotas_with_spares(force_spares).await;
        if freshly_probed {
            let effective_fp = self
                .quota_cache
                .read()
                .await
                .as_ref()
                .map(|c| c.auth_fingerprints.clone())
                .unwrap_or(pre_fp);
            let slot_fps = self.account_slots.slot_auth_fingerprints().await;
            let samples = crate::usage::quota_snapshots_to_samples_with_slot_fingerprints(
                &snapshots,
                &effective_fp,
                &slot_fps,
            );
            if !samples.is_empty() {
                let store = Arc::clone(&self.store);
                let _ =
                    tokio::task::spawn_blocking(move || store.record_quota_samples(&samples)).await;
            }
            let _ = self
                .orchestrator
                .broadcast_tx
                .send(DaemonBroadcast::QuotasUpdated {
                    origin_session_id,
                    snapshots: snapshots.clone(),
                });
            self.auto_recover_quota_blocked_sessions(&snapshots).await;
        }
        (snapshots, freshly_probed)
    }

    async fn probe_enriched_provider_readiness(
        &self,
    ) -> Vec<orbit_providers::ProviderReadinessInfo> {
        let mut readiness =
            tokio::task::spawn_blocking(orbit_providers::probe_local_provider_readiness)
                .await
                .unwrap_or_default();
        let ready_isolated = self.account_slots.ready_isolated_providers().await;
        if !ready_isolated.is_empty() {
            for info in &mut readiness {
                if info.installed
                    && info.auth_status != orbit_providers::ProviderAuthStatus::Authenticated
                    && ready_isolated.contains(&info.kind)
                {
                    info.auth_status = orbit_providers::ProviderAuthStatus::Authenticated;
                }
            }
        }
        readiness
    }

    pub async fn build_task_routing_snapshot(&self, request_id: Uuid) -> WireMessage {
        let policy = self.task_router.get_policy().await;
        let readiness = self.probe_enriched_provider_readiness().await;
        let catalogs = self
            .provider_catalogs
            .read()
            .await
            .clone()
            .unwrap_or_default();
        let quotas = self
            .quota_cache
            .read()
            .await
            .as_ref()
            .map(|c| c.snapshots.clone())
            .unwrap_or_default();
        let slot_avail = self.account_slots.routing_slot_availability(&quotas).await;
        let (effective_routes, ready_provider_count, distinct_family_count) = self
            .task_router
            .effective_route_table(&readiness, &catalogs, &quotas, &slot_avail, None)
            .await;
        let recommended_source = self.task_router.recommended_source_info().await;
        WireMessage::TaskRoutingPolicySnapshot {
            request_id,
            policy: Box::new(policy),
            effective_routes,
            ready_provider_count,
            distinct_family_count,
            recommended_source: Some(Box::new(recommended_source)),
        }
    }

    /// Re-scan installed coding CLIs, login-shell PATH, readiness, and ACP availability without
    /// restarting the daemon. Whenever the installed provider set or binary fingerprints change
    /// (or when `force` is `true`), broadcasts `HostCapabilitiesUpdated`, refreshes model catalogs,
    /// ACP availability, and detected accounts, and re-attaches credential watchers for newly
    /// created config directories.
    pub async fn refresh_host_capabilities(
        self: &Arc<Self>,
        force: bool,
    ) -> (
        Vec<ProviderKind>,
        Vec<orbit_protocol::ProviderReadinessInfo>,
        u32,
    ) {
        let _guard = self.capabilities_refresh_lock.lock().await;
        if force {
            orbit_providers::invalidate_windows_fresh_path_cache();
            orbit_providers::invalidate_shell_snapshot();
            let _ = orbit_providers::resolve_login_shell_env().await;
        }

        let home_for_probe = self.home_dir.clone();
        let (next_providers, acp_agents, acp_installed_count, next_bins) =
            tokio::task::spawn_blocking(move || {
                let discovered = discover_installed_providers();
                let mut providers: Vec<ProviderKind> =
                    discovered.into_iter().map(|d| d.kind).collect();
                let acp_list = orbit_providers::list_acp_agents(&home_for_probe);
                let acp_count = acp_list.iter().filter(|a| a.installed).count() as u32;
                if acp_count > 0 {
                    providers.push(ProviderKind::Acp);
                }
                let bins = crate::server::catalog_cache::compute_installed_provider_fingerprints();
                (providers, acp_list, acp_count, bins)
            })
            .await
            .unwrap_or_default();

        let readiness = self.probe_enriched_provider_readiness().await;

        let providers_changed = {
            let mut guard = self.available_providers.write().await;
            if *guard != next_providers {
                *guard = next_providers.clone();
                true
            } else {
                false
            }
        };
        let binaries_changed = self
            .provider_catalogs_binaries
            .read()
            .await
            .as_ref()
            .is_some_and(|prev| prev != &next_bins);

        if providers_changed || binaries_changed || force {
            tracing::info!(
                providers = ?next_providers,
                acp_installed_count,
                providers_changed,
                binaries_changed,
                force,
                "Refreshed live host CLI capabilities"
            );
            if providers_changed || binaries_changed {
                self.invalidate_provider_catalog_cache().await;
            }
            let _ = self
                .orchestrator
                .broadcast_tx
                .send(DaemonBroadcast::HostCapabilitiesUpdated {
                    available_providers: next_providers.clone(),
                    readiness: readiness.clone(),
                    acp_installed_count,
                });

            if providers_changed || binaries_changed {
                let rt_bg = Arc::clone(self);
                tokio::spawn(async move {
                    let _ = rt_bg.get_or_probe_provider_catalogs(false).await;
                });
            }
            if providers_changed || force {
                let _ = self
                    .orchestrator
                    .broadcast_tx
                    .send(DaemonBroadcast::AcpAgentsUpdated(acp_agents));
            }
            if self
                .account_slots
                .refresh_detected_accounts(providers_changed || force)
                .await
            {
                let _ = self
                    .orchestrator
                    .broadcast_tx
                    .send(DaemonBroadcast::AccountSlotsUpdated);
            }
            // Re-attach unified auth + CLI watcher so newly created `~/.claude`/`~/.codex`/`~/.gemini`
            // or `~/.local/bin` directories are watched immediately after first CLI installation.
            if providers_changed || force {
                let mut slot = self.provider_auth_watcher.lock().await;
                *slot = spawn_provider_auth_watcher(Arc::clone(self));
            }
        }

        (next_providers, readiness, acp_installed_count)
    }

    pub async fn list_cli_harnesses(
        self: &Arc<Self>,
        include_acp: bool,
    ) -> Vec<orbit_protocol::CliHarnessStatus> {
        let harnesses = orbit_providers::inspect_cli_harnesses(&self.home_dir, include_acp).await;
        // Opportunistically reconcile live `available_providers` whenever harness inspection
        // detects newly installed or removed binaries.
        let mut live_providers: Vec<ProviderKind> = harnesses
            .iter()
            .filter_map(|h| {
                (h.installed && h.provider.is_some())
                    .then_some(h.provider)
                    .flatten()
            })
            .collect();
        let home_clone = self.home_dir.clone();
        let has_acp = tokio::task::spawn_blocking(move || {
            orbit_providers::has_any_installed_acp_agent(&home_clone)
        })
        .await
        .unwrap_or(false);
        if has_acp {
            live_providers.push(ProviderKind::Acp);
        }
        let changed = {
            let guard = self.available_providers.read().await;
            *guard != live_providers
        };
        if changed {
            let rt = Arc::clone(self);
            tokio::spawn(async move {
                let _ = rt.refresh_host_capabilities(false).await;
            });
        }
        harnesses
    }

    pub async fn update_cli_harnesses(
        self: &Arc<Self>,
        harness_ids: Vec<String>,
        include_acp: bool,
        refresh_models: bool,
    ) -> orbit_protocol::CliHarnessUpdateReport {
        let mut report =
            orbit_providers::update_cli_harnesses(&self.home_dir, &harness_ids, include_acp).await;
        let _ = self.refresh_host_capabilities(false).await;

        if refresh_models {
            // Only re-probe all native CLI model catalogs when native harnesses were included in
            // this run; single-ACP updates (e.g. Hermes) only refresh that ACP agent + credentials.
            let should_refresh_native =
                harness_ids.is_empty() || report.results.iter().any(|item| item.provider.is_some());
            if should_refresh_native {
                *self.provider_catalogs.write().await = None;
                *self.provider_catalogs_auth_fingerprints.write().await = None;
                let _ = self.get_or_probe_provider_catalogs(true).await;
            }

            // Refresh live ACP agent models for any ACP registry agent updated in this run.
            for item in &report.results {
                if let Some(acp_id) = item.acp_agent_id.as_deref()
                    && matches!(
                        item.status,
                        orbit_protocol::CliUpdateOutcomeStatus::Upgraded
                            | orbit_protocol::CliUpdateOutcomeStatus::AlreadyUpToDate
                    )
                {
                    if acp_id == "hermes"
                        && item.status == orbit_protocol::CliUpdateOutcomeStatus::Upgraded
                    {
                        // Retire idle pre-upgrade Hermes shims so subsequent model switches and
                        // prompts boot cleanly on the updated Python checkout (never interrupting
                        // active turns or awaiting-permission sessions).
                        let idle_hermes_ids: Vec<String> = tokio::task::spawn_blocking({
                            let store = Arc::clone(&self.store);
                            move || {
                                store
                                    .list_agents_filtered(None, false, true, None)
                                    .unwrap_or_default()
                                    .into_iter()
                                    .filter(|a| {
                                        a.provider == ProviderKind::Acp
                                            && a.acp_agent_id.as_deref() == Some("hermes")
                                            && matches!(a.status, orbit_protocol::AgentStatus::Idle)
                                    })
                                    .map(|a| a.agent_id)
                                    .collect()
                            }
                        })
                        .await
                        .unwrap_or_default();
                        for aid in idle_hermes_ids {
                            let _ = self.orchestrator.close_idle_runtime(&aid).await;
                        }
                    }
                    crate::personal_router::refresh_acp_models(
                        self.home_dir.clone(),
                        acp_id.to_string(),
                        &self.orchestrator.broadcast_tx,
                    )
                    .await;
                    if acp_id == "hermes" && self.account_slots.refresh_hermes_credentials().await {
                        let _ = self
                            .orchestrator
                            .broadcast_tx
                            .send(crate::manager::DaemonBroadcast::AccountSlotsUpdated);
                    }
                }
            }
            report.models_refreshed = true;
        }
        report
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn resolve_task_route_for_runtime(
        &self,
        prompt: &str,
        explicit_role: Option<orbit_protocol::TaskRole>,
        workspace_cwd: Option<&str>,
        explicit_provider: Option<ProviderKind>,
        explicit_model: Option<&str>,
        explicit_effort: Option<orbit_protocol::ReasoningEffort>,
        explicit_mode: Option<orbit_protocol::SessionMode>,
        parent_provider: Option<ProviderKind>,
        parent_model: Option<&str>,
        parent_slot_id: Option<&str>,
    ) -> orbit_protocol::TaskRouteDecision {
        let readiness = self.probe_enriched_provider_readiness().await;
        let catalogs = self
            .provider_catalogs
            .read()
            .await
            .clone()
            .unwrap_or_default();
        let quotas = self
            .quota_cache
            .read()
            .await
            .as_ref()
            .map(|c| c.snapshots.clone())
            .unwrap_or_default();
        let slot_avail = self.account_slots.routing_slot_availability(&quotas).await;
        self.task_router
            .resolve_route(&crate::task_router::RoutingResolutionInput {
                prompt,
                explicit_role,
                workspace_cwd,
                explicit_provider,
                explicit_model,
                explicit_effort,
                explicit_mode,
                parent_provider,
                parent_model,
                parent_slot_id,
                readiness: &readiness,
                catalogs: &catalogs,
                quotas: &quotas,
                account_slots: &slot_avail,
            })
            .await
    }

    /// Build an `AccountSlotsSnapshot` directly from in-memory cached state without spawning
    /// external CLI probes (safe for WebSocket broadcast loops and latency-sensitive paths).
    pub async fn build_account_slots_snapshot_cached(
        &self,
        request_id: Option<Uuid>,
    ) -> WireMessage {
        WireMessage::AccountSlotsSnapshot {
            request_id,
            slots: self.account_slots.list_effective_slots().await,
            capabilities: self.account_slots.capabilities(),
            policy: self.account_slots.get_policy().await,
            active_failovers: self.account_slots.list_active_failovers().await,
        }
    }

    pub async fn build_account_slots_snapshot(&self, request_id: Option<Uuid>) -> WireMessage {
        let snapshot = self.build_account_slots_snapshot_cached(request_id).await;
        if self.account_slots.is_detected_accounts_stale().await {
            let slots_mgr = Arc::clone(&self.account_slots);
            let broadcast_tx = self.orchestrator.broadcast_tx.clone();
            tokio::spawn(async move {
                if slots_mgr.refresh_detected_accounts(false).await {
                    let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
                }
            });
        }
        snapshot
    }

    /// Return the currently active persisted pairing secret using stat-validated in-memory cache.
    /// Fails closed (`None`) if the file is missing, unreadable, or malformed.
    pub fn active_pairing_secret(&self) -> Option<String> {
        let (secret, changed) = self.pairing_secret_cache.refresh_if_disk_changed();
        if changed {
            let _ = self.pairing_secret_rotated_tx.send(());
        }
        secret
    }

    /// Notify active scoped mesh sessions of a token revocation event (zero polling).
    pub(crate) fn notify_mesh_token_revoked(&self, event: MeshTokenRevocationEvent) {
        self.mesh_token_revocation_gen
            .fetch_add(1, Ordering::AcqRel);
        let _ = self.mesh_token_revoked_tx.send(event);
        let _ = self.pairing_secret_rotated_tx.send(());
    }

    /// Atomically rotate `$ORBIT_HOME/pairing-secret`, update the in-memory cache, revoke all
    /// active Scoped Mesh Tokens, and immediately notify active client sessions to terminate.
    pub fn rotate_pairing_secret(&self) -> anyhow::Result<String> {
        let rotated = rotate_pairing_secret(&self.home_dir)?;
        self.pairing_secret_cache.set_rotated(rotated.clone());
        let _ = self.store.revoke_all_mesh_tokens(chrono::Utc::now());
        self.notify_mesh_token_revoked(MeshTokenRevocationEvent::All);
        self.store.append_audit_event(
            "pairing",
            "rotate",
            "host",
            None,
            "success",
            &serde_json::Value::Null,
        )?;
        Ok(rotated)
    }

    pub fn build_pairing_offer(
        &self,
        direct_endpoints: Vec<String>,
        relay_url: Option<String>,
    ) -> anyhow::Result<PairingOffer> {
        let pairing_secret = read_pairing_secret_strict(&self.home_dir)?;
        Ok(PairingOffer {
            host_id: self.host_info.host_id.clone(),
            hostname: self.host_info.hostname.clone(),
            label: None,
            daemon_pubkey_b64: self.keypair.public_key_b64.clone(),
            direct_endpoints,
            relay_url,
            pairing_secret,
        })
    }

    pub async fn effective_host_info(&self) -> HostInfo {
        let mut info = self.host_info.clone();
        info.available_providers = self.available_providers.read().await.clone();
        info.relay_url = self.relay_url.read().await.clone();
        if let Some(bound) = *self.listen_addr.read().await
            && bound.port() > 0
        {
            info.direct_endpoints = advertised_direct_endpoints_for_listen(bound);
        } else {
            let live_port = *self.listen_port.read().await;
            if live_port > 0 {
                info.direct_endpoints = advertised_direct_endpoints_for_listen(SocketAddr::from((
                    [127, 0, 0, 1],
                    live_port,
                )));
            }
        }
        info
    }

    /// Atomically configure or clear the daemon's outbound E2EE Relay registration,
    /// restarting the background `outbound_relay_loop` without disrupting active agents or clients.
    pub fn set_outbound_relay<'a>(
        self: &'a Arc<Self>,
        raw_relay_url: Option<String>,
        persist: bool,
    ) -> std::pin::Pin<Box<dyn Future<Output = anyhow::Result<Option<String>>> + Send + 'a>> {
        self.change_outbound_relay(raw_relay_url, persist, None)
    }

    pub fn is_relay_connected(&self) -> bool {
        self.relay_connected.load(Ordering::Relaxed)
    }

    /// Ignore a stale discovery if a concurrent user change won either on
    /// disk or in this runtime while the network probes were in flight.
    pub async fn replace_outbound_relay_if_current(
        self: &Arc<Self>,
        expected: &str,
        next: String,
    ) -> anyhow::Result<()> {
        self.change_outbound_relay(Some(next), true, Some(expected))
            .await?;
        Ok(())
    }

    fn change_outbound_relay<'a>(
        self: &'a Arc<Self>,
        raw_relay_url: Option<String>,
        persist: bool,
        expected: Option<&'a str>,
    ) -> std::pin::Pin<Box<dyn Future<Output = anyhow::Result<Option<String>>> + Send + 'a>> {
        Box::pin(async move {
            let normalized = match raw_relay_url
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                Some(raw) => Some(normalize_relay_url(raw)?),
                None => None,
            };

            let mut task_guard = self.relay_task.lock().await;
            let current = self.relay_url.read().await.clone();
            if expected.is_some() && current.as_deref() != expected {
                return Ok(current);
            }
            if persist {
                let mut changed = false;
                DaemonPersistedConfig::update(&self.home_dir, |cfg| {
                    if expected.is_none() || cfg.relay_url.as_deref() == expected {
                        cfg.relay_url = normalized.clone();
                        changed = true;
                    }
                })?;
                if !changed {
                    return Ok(current);
                }
            }
            write_live_relay_file(&self.home_dir, normalized.as_deref());

            if current == normalized
                && task_guard
                    .as_ref()
                    .is_some_and(|handle| !handle.is_finished())
            {
                return Ok(normalized);
            }

            if let Some(prev) = task_guard.take() {
                prev.abort();
                self.relay_connected.store(false, Ordering::Relaxed);
            }
            *self.relay_url.write().await = normalized.clone();

            if let Some(ref relay_url) = normalized {
                let rt_relay = Arc::clone(self);
                let relay_owned = relay_url.clone();
                *task_guard = Some(tokio::spawn(async move {
                    outbound_relay_loop(rt_relay, relay_owned).await;
                }));
            }

            Ok(normalized)
        })
    }

    pub(crate) async fn shutdown_outbound_relay(&self) {
        if let Some(handle) = self.relay_task.lock().await.take() {
            handle.abort();
        }
        write_live_relay_file(&self.home_dir, None);
    }
}

fn collect_cli_discovery_watch_dirs(orbit_home: &Path) -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = Vec::new();
    let user_home = resolve_user_home();
    if user_home.is_dir() {
        dirs.push(user_home.clone());
    }
    let managed_bin = orbit_providers::orbit_managed_tools_root(Some(orbit_home)).join("bin");
    if managed_bin.is_dir() {
        dirs.push(managed_bin);
    }
    #[cfg(unix)]
    {
        for rel in [
            ".local/bin",
            ".npm-global/bin",
            ".cargo/bin",
            ".bun/bin",
            ".volta/bin",
            ".opencode/bin",
            ".hermes/bin",
        ] {
            let p = user_home.join(rel);
            if p.is_dir() {
                dirs.push(p);
            }
        }
        for sys in ["/opt/homebrew/bin", "/usr/local/bin"] {
            let p = PathBuf::from(sys);
            if p.is_dir() {
                dirs.push(p);
            }
        }
    }
    #[cfg(windows)]
    {
        for rel in [
            ".local\\bin",
            ".npm-global\\bin",
            ".cargo\\bin",
            ".volta\\bin",
            ".bun\\bin",
        ] {
            let p = user_home.join(rel);
            if p.is_dir() {
                dirs.push(p);
            }
        }
        if let Ok(appdata) = std::env::var("APPDATA") {
            let p = PathBuf::from(appdata).join("npm");
            if p.is_dir() {
                dirs.push(p);
            }
        }
        if let Ok(local_appdata) = std::env::var("LOCALAPPDATA") {
            for sub in ["pnpm", "Microsoft\\WinGet\\Links"] {
                let p = PathBuf::from(&local_appdata).join(sub);
                if p.is_dir() {
                    dirs.push(p);
                }
            }
        }
    }
    dirs
}

fn spawn_provider_auth_watcher(runtime: Arc<DaemonRuntime>) -> Option<notify::RecommendedWatcher> {
    use std::collections::HashSet;

    use notify::{Event, EventKind, RecursiveMode, Watcher};

    let targets = orbit_providers::default_provider_auth_watch_targets();
    let watched_names: HashSet<&'static str> = targets.iter().map(|t| t.file_name).collect();
    let auth_dirs: HashSet<PathBuf> = targets
        .into_iter()
        .map(|t| t.dir)
        .filter(|d| d.is_dir())
        .collect();
    let cli_dirs: HashSet<PathBuf> = collect_cli_discovery_watch_dirs(&runtime.home_dir)
        .into_iter()
        .collect();
    let user_home = resolve_user_home();
    let watched_dirs: HashSet<PathBuf> = auth_dirs
        .iter()
        .cloned()
        .chain(cli_dirs.iter().cloned())
        .collect();
    if watched_dirs.is_empty() {
        return None;
    }

    let home_trigger_names: HashSet<&'static str> = [
        ".zshrc",
        ".zprofile",
        ".zshenv",
        ".zlogin",
        ".bashrc",
        ".bash_profile",
        ".bash_login",
        ".profile",
        ".claude",
        ".codex",
        ".gemini",
        ".hermes",
        ".local",
    ]
    .into_iter()
    .collect();

    let tokio_handle = tokio::runtime::Handle::current();
    let rt_weak = Arc::downgrade(&runtime);
    let auth_dirs_for_cb = auth_dirs.clone();
    let cli_dirs_for_cb = cli_dirs.clone();
    let user_home_for_cb = user_home.clone();

    let mut watcher = notify::recommended_watcher(move |res: notify::Result<Event>| {
        let Ok(ev) = res else {
            return;
        };
        if matches!(ev.kind, EventKind::Access(_)) {
            return;
        }
        let touches_cred = ev.paths.is_empty()
            || ev.paths.iter().any(|p| {
                let Some(parent) = p.parent() else {
                    return false;
                };
                if parent == user_home_for_cb
                    && p.file_name().and_then(|n| n.to_str()) == Some(".claude.json")
                {
                    return true;
                }
                let in_auth_dir = auth_dirs_for_cb.contains(parent);
                in_auth_dir
                    && p.file_name()
                        .and_then(|n| n.to_str())
                        .is_some_and(|name| watched_names.contains(name))
            });

        let touches_cli_or_home_rc = ev.paths.iter().any(|p| {
            let Some(parent) = p.parent() else {
                return false;
            };
            if parent == user_home_for_cb {
                return p
                    .file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|name| home_trigger_names.contains(name));
            }
            cli_dirs_for_cb.contains(parent)
        });

        if !touches_cred && !touches_cli_or_home_rc {
            return;
        }
        let Some(rt) = rt_weak.upgrade() else {
            return;
        };

        if touches_cli_or_home_rc {
            let cli_seq = rt
                .cli_discovery_watch_gen
                .fetch_add(1, Ordering::SeqCst)
                .wrapping_add(1);
            let rt_cli = Arc::clone(&rt);
            tokio_handle.spawn(async move {
                tokio::time::sleep(Duration::from_millis(1000)).await;
                if rt_cli.cli_discovery_watch_gen.load(Ordering::SeqCst) != cli_seq {
                    return;
                }
                let _ = rt_cli.refresh_host_capabilities(false).await;
            });
        }

        if !touches_cred {
            return;
        }
        let seq = rt
            .provider_auth_watch_gen
            .fetch_add(1, Ordering::SeqCst)
            .wrapping_add(1);
        tokio_handle.spawn(async move {
            tokio::time::sleep(Duration::from_millis(800)).await;
            if rt.provider_auth_watch_gen.load(Ordering::SeqCst) != seq {
                return;
            }
            let current_fp = tokio::task::spawn_blocking(
                orbit_providers::resolve_default_provider_auth_fingerprints,
            )
            .await
            .unwrap_or_default();
            let changed = {
                let mut guard = rt.last_observed_auth_fingerprints.write().await;
                let diff = guard.changed_providers(&current_fp);
                if !diff.is_empty() {
                    *guard = current_fp.clone();
                }
                diff
            };
            if changed.is_empty() {
                return;
            }
            tracing::info!(
                providers = ?changed.iter().map(|p| p.slug()).collect::<Vec<_>>(),
                "Detected external provider credential change; invalidating caches & propagating to active sessions"
            );
            rt.handle_external_default_auth_change(&changed).await;
            if rt.orchestrator.broadcast_tx.receiver_count() > 0 {
                let _ = rt.refresh_and_record_provider_quotas(true, None).await;
                let _ = rt.get_or_probe_provider_catalogs(true).await;
            }
        });
    })
    .ok()?;

    let mut attached_any = false;
    for dir in watched_dirs {
        match watcher.watch(&dir, RecursiveMode::NonRecursive) {
            Ok(()) => attached_any = true,
            Err(err) => {
                tracing::debug!(
                    dir = %dir.display(),
                    error = %err,
                    "Failed to attach non-recursive watcher for provider credentials"
                );
            }
        }
    }
    attached_any.then_some(watcher)
}

pub(crate) fn is_quota_cache_fresh(
    entry: &CachedQuotaSnapshots,
    now: std::time::Instant,
    current_auth_fp: &orbit_providers::ProviderAuthFingerprints,
) -> bool {
    if &entry.auth_fingerprints != current_auth_fp {
        return false;
    }
    let ttl = if entry.has_error {
        QUOTA_ERROR_CACHE_TTL
    } else {
        QUOTA_CACHE_TTL
    };
    now.saturating_duration_since(entry.fetched_at) < ttl
}

pub(crate) async fn get_or_probe_provider_quotas_with<F, Fut, L, LFut, A, AFut>(
    cache: &RwLock<Option<CachedQuotaSnapshots>>,
    refresh_lock: &AsyncMutex<()>,
    has_live_agy_fn: L,
    auth_fp_fn: A,
    now: impl Fn() -> std::time::Instant,
    probe_fn: F,
) -> (Vec<ProviderQuotaSnapshot>, bool)
where
    L: FnOnce() -> LFut,
    LFut: Future<Output = bool>,
    A: Fn() -> AFut,
    AFut: Future<Output = orbit_providers::ProviderAuthFingerprints>,
    F: FnOnce(bool) -> Fut,
    Fut: Future<Output = Vec<ProviderQuotaSnapshot>>,
{
    let initial_auth_fp = auth_fp_fn().await;
    if let Some(cached) = cache.read().await.as_ref()
        && is_quota_cache_fresh(cached, now(), &initial_auth_fp)
    {
        return (cached.snapshots.clone(), false);
    }
    let _guard = refresh_lock.lock().await;
    let current_auth_fp = auth_fp_fn().await;
    if let Some(cached) = cache.read().await.as_ref()
        && is_quota_cache_fresh(cached, now(), &current_auth_fp)
    {
        return (cached.snapshots.clone(), false);
    }

    let current_now = now();
    let live_agy = has_live_agy_fn().await;
    let preserved_agy = if live_agy {
        cache.read().await.as_ref().and_then(|cached| {
            if cached.auth_fingerprints.antigravity != current_auth_fp.antigravity {
                return None;
            }
            let agy_fetched_at = cached.antigravity_fetched_at?;
            if current_now.saturating_duration_since(agy_fetched_at)
                >= ANTIGRAVITY_ACTIVE_AGENT_QUOTA_TTL
            {
                return None;
            }
            let snap = cached.snapshots.iter().find(|s| {
                s.provider == ProviderKind::Antigravity
                    && s.error.is_none()
                    && !s.windows.is_empty()
            })?;
            Some((snap.clone(), agy_fetched_at))
        })
    } else {
        None
    };
    let skip_antigravity = preserved_agy.is_some();

    let mut snapshots = probe_fn(skip_antigravity).await;
    let finish_now = now();
    let antigravity_fetched_at = if let Some((agy_snap, old_agy_ts)) = preserved_agy {
        snapshots.retain(|s| s.provider != ProviderKind::Antigravity);
        snapshots.insert(0, agy_snap);
        Some(old_agy_ts)
    } else if snapshots
        .iter()
        .any(|s| s.provider == ProviderKind::Antigravity)
    {
        Some(finish_now)
    } else {
        None
    };
    let has_error = snapshots
        .iter()
        .any(|s| s.effective_status() == orbit_protocol::QuotaProbeStatus::Error);
    *cache.write().await = Some(CachedQuotaSnapshots {
        snapshots: snapshots.clone(),
        fetched_at: finish_now,
        antigravity_fetched_at,
        has_error,
        auth_fingerprints: current_auth_fp,
    });
    (snapshots, true)
}

#[cfg(test)]
mod concurrent_bootstrap_tests {
    use super::*;

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn concurrent_bootstrap_converges_on_single_host_id() {
        // 1. High-contention direct credential initialization on a completely empty home.
        let empty_dir = tempfile::tempdir().expect("empty tempdir");
        let empty_home = empty_dir.path().to_path_buf();
        let cred_barrier = Arc::new(tokio::sync::Barrier::new(8));
        let mut cred_tasks = Vec::new();
        for _ in 0..8 {
            let h = empty_home.clone();
            let b = Arc::clone(&cred_barrier);
            cred_tasks.push(tokio::spawn(async move {
                b.wait().await;
                let kp = load_or_create_host_keypair_with_hardened(&h, false)
                    .expect("concurrent keypair");
                let sec = load_or_create_pairing_secret_with_hardened(&h, false, false)
                    .expect("concurrent pairing secret");
                let mcp = crate::mcp::load_or_create_mcp_token_with_hardened(&h, false, false)
                    .expect("concurrent mcp token");
                (kp.host_id().expect("host_id"), sec, mcp)
            }));
        }
        let mut cred_results = Vec::new();
        for t in cred_tasks {
            cred_results.push(t.await.expect("join cred task"));
        }
        let persisted_empty_kp: HostIdentityKeypair = serde_json::from_str(
            &std::fs::read_to_string(empty_home.join("host-keypair.json"))
                .expect("read empty-home keypair"),
        )
        .expect("parse empty-home keypair");
        let expected_empty_id = persisted_empty_kp.host_id().expect("empty-home host_id");
        let expected_empty_sec =
            read_pairing_secret_strict(&empty_home).expect("read empty-home pairing secret");
        let expected_empty_mcp = std::fs::read_to_string(empty_home.join("mcp-token"))
            .expect("read empty-home mcp token")
            .trim()
            .to_string();
        for (hid, sec, mcp) in cred_results {
            assert_eq!(hid, expected_empty_id);
            assert_eq!(sec, expected_empty_sec);
            assert_eq!(mcp, expected_empty_mcp);
        }

        // 2. Full concurrent `DaemonRuntime::bootstrap` with missing identity files
        //    (pre-create schema-migrated `orbit.db` so SQLite's non-transactional column
        //    migration does not obscure identity convergence testing).
        let dir = tempfile::tempdir().expect("tempdir");
        let home = dir.path().to_path_buf();
        drop(OrbitStore::open(home.join("orbit.db")).expect("init schema"));
        let barrier = Arc::new(tokio::sync::Barrier::new(4));
        let mut tasks = Vec::new();
        for _ in 0..4 {
            let h = home.clone();
            let b = Arc::clone(&barrier);
            tasks.push(tokio::spawn(async move {
                b.wait().await;
                let rt = DaemonRuntime::bootstrap(&h)
                    .await
                    .expect("concurrent bootstrap");
                (
                    rt.host_info.host_id.clone(),
                    rt.active_pairing_secret(),
                    rt.mcp_token.clone(),
                )
            }));
        }
        let mut results = Vec::new();
        for t in tasks {
            results.push(t.await.expect("join bootstrap task"));
        }
        let persisted_raw = std::fs::read_to_string(home.join("host-keypair.json"))
            .expect("read persisted keypair");
        let persisted_kp: HostIdentityKeypair =
            serde_json::from_str(&persisted_raw).expect("parse persisted keypair");
        let persisted_host_id = persisted_kp.host_id().expect("persisted host_id");
        let persisted_secret =
            read_pairing_secret_strict(&home).expect("read persisted pairing secret");
        let persisted_mcp = std::fs::read_to_string(home.join("mcp-token"))
            .expect("read persisted mcp token")
            .trim()
            .to_string();
        for (host_id, secret, mcp_token) in results {
            assert_eq!(
                host_id, persisted_host_id,
                "all concurrent bootstrap callers must converge on the persisted host_id"
            );
            assert_eq!(
                secret.as_deref(),
                Some(persisted_secret.as_str()),
                "all concurrent bootstrap callers must converge on the persisted pairing secret"
            );
            assert_eq!(
                mcp_token, persisted_mcp,
                "all concurrent bootstrap callers must converge on the persisted mcp token"
            );
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn unix_bootstrap_protects_nested_dirs_and_early_failure_under_permissive_umask() {
        use std::os::unix::fs::{PermissionsExt, symlink};
        const STAGE_ENV: &str = "ORBIT_TEST_UNIX_BOOTSTRAP_UMASK_STAGE";
        const ROOT_ENV: &str = "ORBIT_TEST_UNIX_BOOTSTRAP_UMASK_ROOT";

        if std::env::var(STAGE_ENV).as_deref() == Ok("child") {
            let root = PathBuf::from(std::env::var_os(ROOT_ENV).expect("missing test root"));

            // 1. Recursively created intermediate + private directories must all be 0700 under umask 0000.
            let intermediate = root.join("nested_parent");
            let nested_home = intermediate.join("orbit_home");
            let rt = DaemonRuntime::bootstrap(&nested_home)
                .await
                .expect("nested bootstrap");
            drop(rt);
            for dir in [
                intermediate.as_path(),
                nested_home.as_path(),
                nested_home.join("shims").as_path(),
                nested_home.join("runtime").as_path(),
            ] {
                let mode = std::fs::symlink_metadata(dir)
                    .expect("stat dir")
                    .permissions()
                    .mode()
                    & 0o777;
                assert_eq!(
                    mode,
                    0o700,
                    "expected 0700 on {} under umask 0000, got {:o}",
                    dir.display(),
                    mode
                );
            }

            // 2. Premature credential validation failure (symlink at pairing-secret) must leave
            //    every created/existing private directory at 0700 under umask 0000.
            let fail_home = root.join("fail_home");
            std::fs::create_dir(&fail_home).expect("create fail_home");
            symlink("/dev/null", fail_home.join(PAIRING_SECRET_FILENAME))
                .expect("plant pairing-secret symlink");
            let err = DaemonRuntime::bootstrap(&fail_home)
                .await
                .err()
                .expect("symlinked pairing-secret must fail bootstrap");
            assert!(
                err.to_string().to_ascii_lowercase().contains("symlink")
                    || err.to_string().to_ascii_lowercase().contains("reparse"),
                "unexpected bootstrap error: {err}"
            );
            for dir in [
                fail_home.as_path(),
                fail_home.join("shims").as_path(),
                fail_home.join("runtime").as_path(),
            ] {
                let mode = std::fs::symlink_metadata(dir)
                    .expect("stat fail_home dir")
                    .permissions()
                    .mode()
                    & 0o777;
                assert_eq!(
                    mode,
                    0o700,
                    "expected 0700 on {} after early bootstrap failure, got {:o}",
                    dir.display(),
                    mode
                );
            }
            return;
        }

        let dir = tempfile::tempdir().expect("tempdir");
        let exe = std::env::current_exe().expect("current_exe");
        let out = std::process::Command::new("/bin/sh")
            .args([
                "-c",
                "umask 0000 && exec \"$1\" --exact server::runtime::concurrent_bootstrap_tests::unix_bootstrap_protects_nested_dirs_and_early_failure_under_permissive_umask",
                "sh",
            ])
            .arg(&exe)
            .env(STAGE_ENV, "child")
            .env(ROOT_ENV, dir.path())
            .output()
            .expect("spawn umask 0000 child test");
        let stdout = String::from_utf8_lossy(&out.stdout);
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(
            out.status.success() && stdout.contains("1 passed"),
            "umask 0000 child test failed:\nstdout: {stdout}\nstderr: {stderr}"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn daemon_bootstrap_hardens_identity_and_serves_healthz_promptly() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let home = tmp.path().to_path_buf();
        let keypair = HostIdentityKeypair::generate().expect("generate keypair");
        let expected_host_id = keypair.host_id().expect("host_id");
        std::fs::write(
            home.join("host-keypair.json"),
            serde_json::to_string_pretty(&keypair).expect("serialize keypair"),
        )
        .expect("write keypair");
        std::fs::write(
            home.join(PAIRING_SECRET_FILENAME),
            orbit_crypto::generate_pairing_secret(),
        )
        .expect("write pairing secret");
        std::fs::write(
            home.join("mcp-token"),
            format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple()),
        )
        .expect("write mcp token");

        #[cfg(windows)]
        {
            let root = std::env::var_os("SystemRoot")
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
                .unwrap_or_else(|| PathBuf::from(r"C:\Windows"));
            let icacls = root.join(r"System32\icacls.exe");
            for name in ["host-keypair.json", "pairing-secret", "mcp-token"] {
                let grant = std::process::Command::new(&icacls)
                    .arg(home.join(name))
                    .args(["/grant", "*S-1-1-0:F"])
                    .output()
                    .expect("run icacls");
                assert!(grant.status.success(), "icacls grant failed for {name}");
            }
        }

        // First bootstrap (mirrors `orbit daemon up` pre-flight).
        let pre = DaemonRuntime::bootstrap(&home)
            .await
            .expect("bootstrap pre-flight");
        assert_eq!(pre.host_info.host_id, expected_host_id);
        drop(pre);

        // Start daemon on ephemeral loopback port and verify `/healthz` responds promptly
        // without blocking on redundant post-bind ACL work.
        let startup_started = std::time::Instant::now();
        let (shutdown_tx, shutdown_rx) = tokio::sync::oneshot::channel::<()>();
        let home_for_server = home.clone();
        let server_task = tokio::spawn(async move {
            crate::server::run_daemon_until_with_web(
                crate::server::DaemonConfig {
                    home_dir: home_for_server,
                    listen_addr: SocketAddr::from(([127, 0, 0, 1], 0)),
                    relay_url: None,
                    explicit_listen: false,
                },
                None,
                None,
                async move {
                    let _ = shutdown_rx.await;
                },
            )
            .await
        });

        let startup_budget = Duration::from_secs(15);
        let bound_addr = loop {
            if server_task.is_finished() {
                let res = server_task.await.expect("join exited daemon task");
                panic!("daemon exited before publishing live listen address: {res:?}");
            }
            assert!(
                startup_started.elapsed() < startup_budget,
                "daemon did not publish live listen address within {:?}",
                startup_budget
            );
            if let Some(addr) = crate::server::read_live_daemon_addr(&home) {
                break addr;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        };

        let client = reqwest::Client::builder()
            .no_proxy()
            .timeout(Duration::from_millis(500))
            .build()
            .expect("build loopback http client");
        let healthz_url = format!("http://{bound_addr}/healthz");
        let post_bind_budget = Duration::from_secs(5);
        let post_bind_started = std::time::Instant::now();
        let mut verified = false;
        while post_bind_started.elapsed() < post_bind_budget {
            if let Ok(resp) = client.get(&healthz_url).send().await
                && resp.status().is_success()
                && let Ok(body) = resp.text().await
                && let Ok(json) = serde_json::from_str::<serde_json::Value>(&body)
                && json.get("host_id").and_then(|v| v.as_str()) == Some(expected_host_id.as_str())
            {
                verified = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(
            verified && post_bind_started.elapsed() < post_bind_budget,
            "daemon /healthz did not pass identity check on {bound_addr} within post-bind budget {:?} (elapsed {:?})",
            post_bind_budget,
            post_bind_started.elapsed()
        );
        assert!(
            startup_started.elapsed() < startup_budget,
            "daemon boot + /healthz exceeded startup budget {:?}: {:?}",
            startup_budget,
            startup_started.elapsed()
        );

        #[cfg(windows)]
        {
            let root = std::env::var_os("SystemRoot")
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
                .unwrap_or_else(|| PathBuf::from(r"C:\Windows"));
            let ps_exe = root.join(r"System32\WindowsPowerShell\v1.0\powershell.exe");
            let ps_mods = orbit_shim::windows_powershell5_modules_dir(&root);
            for rel in [
                "",
                "shims",
                "runtime",
                "host-keypair.json",
                "pairing-secret",
                "mcp-token",
                "orbit.db",
            ] {
                let target = if rel.is_empty() {
                    home.clone()
                } else {
                    home.join(rel)
                };
                let check = std::process::Command::new(&ps_exe)
                    .env("PSModulePath", &ps_mods)
                    .env("ORBIT_TEST_PATH", &target)
                    .args([
                        "-NoProfile",
                        "-NonInteractive",
                        "-Command",
                        "$ErrorActionPreference='Stop'; $a = Get-Acl -LiteralPath $env:ORBIT_TEST_PATH; if (!$a.AreAccessRulesProtected -or $a.Sddl.Contains(';;;WD)')) { exit 1 }",
                    ])
                    .output()
                    .expect("run Get-Acl check");
                assert!(
                    check.status.success(),
                    "expected protected ACL without Everyone on {}: {}",
                    target.display(),
                    String::from_utf8_lossy(&check.stderr)
                );
            }
        }

        let _ = shutdown_tx.send(());
        server_task
            .await
            .expect("join daemon task")
            .expect("daemon clean shutdown");
    }

    #[tokio::test]
    async fn handle_external_default_auth_change_clears_paused_partial_turn_headless() {
        let dir = tempfile::tempdir().expect("tempdir");
        let rt = DaemonRuntime::bootstrap(dir.path())
            .await
            .expect("bootstrap runtime");

        // Create a workspace + unpinned Codex agent paused in `PausedPartialTurn` on `"default"`.
        let now = chrono::Utc::now();
        let cwd_str = dir.path().to_string_lossy().to_string();
        rt.store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_ext_relogin".into(),
                title: "External Relogin Test".into(),
                cwd: cwd_str.clone(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert workspace");
        let ag = orbit_protocol::AgentSummary {
            agent_id: "ag_ext_relogin".into(),
            workspace_id: "ws_ext_relogin".into(),
            cwd: cwd_str,
            title: "Paused Session".into(),
            provider: ProviderKind::Codex,
            model: None,
            effort: None,
            fast_mode: false,
            mode: orbit_protocol::SessionMode::FullAccess,
            status: orbit_protocol::AgentStatus::Idle,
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
            labels: HashMap::new(),
            attention: orbit_protocol::AttentionState::None,
            last_activity_at: None,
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
        rt.store.upsert_agent(&ag, None).expect("upsert agent");

        let exhausted = orbit_protocol::QuotaSignal {
            kind: orbit_protocol::QuotaSignalKind::EntitlementExhausted,
            status_code: Some(429),
            retry_after_secs: None,
            resets_at: Some(chrono::Utc::now() + chrono::Duration::hours(12)),
            message: "usage_limit_reached".into(),
        };
        let (_, paused_state) = rt
            .account_slots
            .on_quota_signal(
                &ag.agent_id,
                ProviderKind::Codex,
                Some(orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID),
                &exhausted,
                true,
                Some("m_partial"),
                &[],
            )
            .await;
        assert_eq!(
            paused_state.status,
            orbit_protocol::ConversationFailoverStatus::PausedPartialTurn
        );

        // An external default CLI credential change must propagate directly (even without
        // waiting for a client-triggered quota refresh) and clear the paused failover state.
        rt.handle_external_default_auth_change(&[ProviderKind::Codex])
            .await;

        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        loop {
            let st = rt.account_slots.get_failover_state(&ag.agent_id).await;
            if st
                .as_ref()
                .is_some_and(|s| s.status == orbit_protocol::ConversationFailoverStatus::Idle)
            {
                break;
            }
            assert!(
                std::time::Instant::now() < deadline,
                "expected PausedPartialTurn to clear to Idle after external default auth change, got: {st:?}"
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }

        let updated = rt
            .store
            .get_agent(&ag.agent_id)
            .expect("get agent")
            .expect("agent exists");
        assert_eq!(
            updated.account_slot_id(),
            Some(orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID)
        );
        assert!(
            updated.account_generation() >= 1,
            "expected account generation bump on default credential reload"
        );
    }

    #[tokio::test]
    async fn switch_conversation_account_defers_when_busy_cancels_and_interrupt_settles_cleanly() {
        let dir = tempfile::tempdir().expect("tempdir");
        let rt = DaemonRuntime::bootstrap(dir.path())
            .await
            .expect("bootstrap runtime");

        let (slot_1, _, _) = rt
            .account_slots
            .create_slot(
                ProviderKind::Codex,
                "Work".into(),
                Some(orbit_protocol::AccountIsolationKind::EnvDir),
            )
            .await
            .expect("create slot_1");
        let (slot_2, _, _) = rt
            .account_slots
            .create_slot(
                ProviderKind::Codex,
                "Backup".into(),
                Some(orbit_protocol::AccountIsolationKind::EnvDir),
            )
            .await
            .expect("create slot_2");
        rt.account_slots
            .update_slot_identity(
                ProviderKind::Codex,
                &slot_1.slot_id,
                Some("work@example.com".into()),
                Some("hash_work".into()),
                orbit_protocol::AccountSlotAuthState::Ready,
                false,
            )
            .await;
        rt.account_slots
            .update_slot_identity(
                ProviderKind::Codex,
                &slot_2.slot_id,
                Some("backup@example.com".into()),
                Some("hash_backup".into()),
                orbit_protocol::AccountSlotAuthState::Ready,
                false,
            )
            .await;

        let now = chrono::Utc::now();
        let cwd_str = dir.path().to_string_lossy().to_string();
        rt.store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_busy_switch".into(),
                title: "Busy Switch Test".into(),
                cwd: cwd_str.clone(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert workspace");
        let mut labels = HashMap::new();
        labels.insert(
            orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
            slot_1.slot_id.clone(),
        );
        let ag = orbit_protocol::AgentSummary {
            agent_id: "ag_busy_switch".into(),
            workspace_id: "ws_busy_switch".into(),
            cwd: cwd_str,
            title: "Busy Session".into(),
            provider: ProviderKind::Codex,
            model: None,
            effort: None,
            fast_mode: false,
            mode: orbit_protocol::SessionMode::FullAccess,
            status: orbit_protocol::AgentStatus::Running {
                turn_id: "turn_busy_1".into(),
            },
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
            labels,
            attention: orbit_protocol::AttentionState::Permission,
            last_activity_at: None,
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
        rt.store.upsert_agent(&ag, None).expect("upsert agent");
        rt.store
            .append_timeline_event(
                &ag.agent_id,
                1,
                Some("turn_busy_1"),
                orbit_protocol::TimelinePayload::UserPrompt {
                    message_id: "u_1".into(),
                    text: "Run tests".into(),
                    badges: Vec::new(),
                },
            )
            .expect("user prompt");
        rt.store
            .append_timeline_event(
                &ag.agent_id,
                1,
                Some("turn_busy_1"),
                orbit_protocol::TimelinePayload::AssistantMessage {
                    item_id: "a_stream_1".into(),
                    text: "Working on it...".into(),
                    streaming: true,
                },
            )
            .expect("streaming assistant");

        // 1. DeferIfBusy queues without interrupting or switching slot yet.
        let (_, to_slot, _, tier, deferred, st_deferred) = rt
            .orchestrator
            .switch_conversation_account_with_timing(
                &ag.agent_id,
                Some(slot_2.slot_id.clone()),
                false,
                orbit_protocol::AccountSwitchTiming::DeferIfBusy,
            )
            .await
            .expect("defer switch");
        assert!(deferred);
        assert_eq!(tier, "deferred");
        assert_eq!(to_slot, slot_2.slot_id);
        assert_eq!(
            st_deferred.pending_switch_slot_id.as_deref(),
            Some(slot_2.slot_id.as_str())
        );
        let still_busy = rt.store.get_agent(&ag.agent_id).expect("get").expect("ag");
        assert_eq!(still_busy.account_slot_id(), Some(slot_1.slot_id.as_str()));
        assert!(still_busy.status.is_foreground_busy());

        // 2. CancelPending clears the queued deferred switch cleanly.
        let (_, _, _, cancel_tier, cancel_deferred, st_cancelled) = rt
            .orchestrator
            .switch_conversation_account_with_timing(
                &ag.agent_id,
                None,
                false,
                orbit_protocol::AccountSwitchTiming::CancelPending,
            )
            .await
            .expect("cancel pending");
        assert!(!cancel_deferred);
        assert_eq!(cancel_tier, "cancelled_pending");
        assert_eq!(st_cancelled.pending_switch_slot_id, None);

        // 2b. Repeating CancelPending with nothing queued returns "no_pending_switch".
        let (_, _, _, repeat_tier, repeat_deferred, _) = rt
            .orchestrator
            .switch_conversation_account_with_timing(
                &ag.agent_id,
                None,
                false,
                orbit_protocol::AccountSwitchTiming::CancelPending,
            )
            .await
            .expect("repeat cancel pending");
        assert!(!repeat_deferred);
        assert_eq!(repeat_tier, "no_pending_switch");

        // 3. InterruptNow settles Running -> Idle, clears permission attention, finalizes streaming
        //    assistant message, switches slot, pins it, and emits honest notice.
        let (_, to_now, gen_now, _now_tier, now_deferred, st_now) = rt
            .orchestrator
            .switch_conversation_account_with_timing(
                &ag.agent_id,
                Some(slot_2.slot_id.clone()),
                false,
                orbit_protocol::AccountSwitchTiming::InterruptNow,
            )
            .await
            .expect("interrupt now");
        assert!(!now_deferred);
        assert_eq!(to_now, slot_2.slot_id);
        assert_eq!(gen_now, 1);
        assert_eq!(st_now.pending_switch_slot_id, None);

        let settled = rt.store.get_agent(&ag.agent_id).expect("get").expect("ag");
        assert_eq!(settled.status, orbit_protocol::AgentStatus::Idle);
        assert_eq!(settled.attention, orbit_protocol::AttentionState::None);
        assert_eq!(settled.account_slot_id(), Some(slot_2.slot_id.as_str()));
        assert!(settled.is_account_slot_pinned());

        let (events, _) = rt
            .store
            .fetch_timeline_since(&ag.agent_id, 0, 50)
            .expect("timeline");
        let assistant_finalized = events.iter().any(|e| {
            matches!(
                &e.payload,
                orbit_protocol::TimelinePayload::AssistantMessage { item_id, streaming: false, .. }
                    if item_id == "a_stream_1"
            )
        });
        assert!(
            assistant_finalized,
            "streaming assistant message must be finalized on InterruptNow"
        );
        let notice_interrupted = events.iter().any(|e| {
            matches!(
                &e.payload,
                orbit_protocol::TimelinePayload::Notice { message, .. }
                    if message.contains("Interrupted current turn and switched")
            )
        });
        assert!(
            notice_interrupted,
            "timeline notice must explain mid-turn interruption"
        );
    }
}
