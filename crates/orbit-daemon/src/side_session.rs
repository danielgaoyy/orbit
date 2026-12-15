//! Daemon-managed warm `/btw` Side Session Pool, predictive pre-warm, real cancellation,
//! SQLite persistence, and one-click Promote-to-Session orchestration.

use std::collections::{HashMap, HashSet};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use chrono::Utc;
use orbit_protocol::{
    AgentSummary, ForkTarget, ProviderKind, ReasoningEffort, SessionMode, SideQuestionAttachment,
    SideQuestionContextStrategy, SideQuestionEntryRecord, SideQuestionEntryStatus,
    SideQuestionEventPayload, SideQuestionQuote, SideQuestionStepRecord, SideQuestionStepStatus,
    SideQuestionThreadSnapshot, SideQuestionUsage, SideQuestionWriteBlockNotice, WorkspaceSummary,
    WorktreeCreateMode, canonical_side_question_scope_key_with_thread,
};
use orbit_providers::side_session::{
    DEFAULT_SIDE_TURN_IDLE_TIMEOUT, DEFAULT_SIDE_TURN_MAX_TIMEOUT, SharedCodexSideServer,
    SideReadOnlyPolicy, SideTurnEvent, SideTurnTimeouts, WarmSideLaunchConfig,
    WarmSideSessionHandle, WarmSideTurnRequest, spawn_warm_side_session,
};
use orbit_store::{OrbitStore, SIDE_QUESTION_RETENTION_MS, UpsertSideQuestionThreadInput};
use serde_json::json;
use tokio::sync::{Mutex as AsyncMutex, RwLock, mpsc};
use tracing::debug;
use uuid::Uuid;

use crate::manager::{AgentOrchestrator, CreateAgentSpec, ForkAgentSpec};
use crate::side_context::{
    build_daemon_side_context_from_store, build_live_progress_snapshot,
    build_promotion_initial_prompt, build_warm_side_turn_prompt, capture_workspace_git_brief,
};

const MAX_WARM_SIDE_SESSIONS: usize = 6;
const IDLE_PREWARMED_TTL: Duration = Duration::from_secs(120);
const IDLE_ACTIVE_TTL: Duration = Duration::from_secs(600);
const SIDE_TURN_IDLE_TIMEOUT: Duration = DEFAULT_SIDE_TURN_IDLE_TIMEOUT;
const SIDE_TURN_MAX_TIMEOUT: Duration = DEFAULT_SIDE_TURN_MAX_TIMEOUT;

/// Guardian-backed `/btw` policy injected into all daemon-spawned side workers.
///
/// Constructed with the worker's verified OS sandbox enforcement status and parent session mode
/// so OS-sandboxed workers run arbitrary inspection scripts seamlessly while unsandboxed fallback
/// hosts stay safely gated.
struct GuardianSideReadOnlyPolicy {
    os_sandbox_active: bool,
    parent_mode: SessionMode,
}

impl SideReadOnlyPolicy for GuardianSideReadOnlyPolicy {
    fn check_tool(
        &self,
        tool_name: &str,
        input: &serde_json::Value,
        cwd: &Path,
    ) -> Result<(), String> {
        crate::guardian::evaluate_side_tool(
            tool_name,
            input,
            &cwd.to_string_lossy(),
            self.os_sandbox_active,
            &self.parent_mode,
        )
    }
}

fn normalize_account_slot_id(slot_id: Option<&str>) -> Option<String> {
    slot_id
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID)
        .map(ToOwned::to_owned)
}

fn sorted_env_pairs(env: &HashMap<String, String>) -> Vec<(String, String)> {
    let mut pairs: Vec<(String, String)> =
        env.iter().map(|(k, v)| (k.clone(), v.clone())).collect();
    pairs.sort();
    pairs
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct WarmWorkerKey {
    provider: ProviderKind,
    acp_agent_id: Option<String>,
    /// Normalized active account slot ID (`None` for the default OS account, `Some(id)` for an
    /// isolated slot), guaranteeing `/btw` workers never cross-contaminate credentials.
    account_slot_id: Option<String>,
    /// Deterministic sorted snapshot of `slot_env_for` overrides for this worker.
    account_env: Vec<(String, String)>,
    model: Option<String>,
    effort: Option<ReasoningEffort>,
    fast_mode: bool,
    cwd: PathBuf,
    sandbox_tier: orbit_shim::sandbox::SideSandboxTier,
    /// Only included when `sandbox_tier == SideSandboxTier::None` so parent mode changes don't
    /// unnecessarily churn warm OS-sandboxed workers.
    fallback_parent_mode: Option<SessionMode>,
}

/// Pool key for shared Codex `/btw` app-servers: strictly isolated by `(account_slot_id, exe)`.
type CodexSidePoolKey = (Option<String>, PathBuf);

struct WarmPoolEntry {
    worker_key: WarmWorkerKey,
    handle: Arc<WarmSideSessionHandle>,
    synced_parent_seq: u64,
    turns_completed: u64,
    last_used: Instant,
    /// Per-scope serialization lock so follow-up turns on the same side thread execute in order.
    turn_lock: Arc<AsyncMutex<()>>,
}

/// Request parameters for executing a `/btw` turn through [`SideSessionManager`].
#[derive(Debug, Clone)]
pub struct DaemonAskSideQuestionParams {
    pub request_id: Uuid,
    pub agent_id: Option<String>,
    pub cwd: String,
    pub thread_key: Option<String>,
    pub provider: ProviderKind,
    pub acp_agent_id: Option<String>,
    pub model: Option<String>,
    pub effort: Option<ReasoningEffort>,
    pub fast_mode: Option<bool>,
    pub question: String,
    pub attachments: Vec<SideQuestionAttachment>,
    pub quotes: Vec<SideQuestionQuote>,
    pub force_fresh_fork: bool,
    pub entry_id: Option<String>,
}

/// Terminal outcome returned by [`SideSessionManager::ask_side_question`].
#[derive(Debug, Clone)]
pub struct SideAskOutcome {
    pub scope_key: String,
    pub side_thread_id: String,
    pub entry_id: String,
    pub full_text: String,
    pub cancelled: bool,
    pub usage: Option<SideQuestionUsage>,
}

/// Structured error returned by [`SideSessionManager::ask_side_question`] preserving entry
/// identifiers and any partial answer streamed prior to failure.
#[derive(Debug, Clone)]
pub struct SideAskFailure {
    pub scope_key: String,
    pub side_thread_id: String,
    pub entry_id: String,
    pub partial_text: String,
    pub error: String,
}

fn should_evict_idle_pool_entry(entry: &WarmPoolEntry) -> bool {
    should_evict_pool_slot(
        entry.handle.is_alive(),
        &entry.turn_lock,
        entry.turns_completed,
        entry.last_used,
    )
}

fn should_evict_pool_slot(
    is_alive: bool,
    turn_lock: &AsyncMutex<()>,
    turns_completed: u64,
    last_used: Instant,
) -> bool {
    if !is_alive {
        return true;
    }
    // Never evict an entry while a `/btw` turn is actively executing inside it.
    if turn_lock.try_lock().is_err() {
        return false;
    }
    let ttl = if turns_completed == 0 {
        IDLE_PREWARMED_TTL
    } else {
        IDLE_ACTIVE_TTL
    };
    last_used.elapsed() > ttl
}

fn settle_unfinished_side_steps(
    steps: &mut [SideQuestionStepRecord],
    target_status: SideQuestionStepStatus,
) -> Vec<SideQuestionStepRecord> {
    let mut updated = Vec::new();
    for step in steps.iter_mut() {
        if step.status == SideQuestionStepStatus::Running {
            step.status = target_status;
            updated.push(step.clone());
        }
    }
    updated
}

/// Result returned when pre-warming a `/btw` side session (0 LLM tokens consumed).
#[derive(Debug, Clone)]
pub struct WarmSideResult {
    pub scope_key: String,
    pub strategy: SideQuestionContextStrategy,
    pub synced_parent_seq: u64,
    pub warm: bool,
}

/// Daemon-wide manager for warm `/btw` side sessions, shared Codex app-server multiplexer,
/// real cancellation handles, isolated SQLite persistence, and Promote-to-Session upgrades.
pub struct SideSessionManager {
    home_dir: PathBuf,
    store: Arc<OrbitStore>,
    orchestrator: Arc<AgentOrchestrator>,
    listen_port: Arc<RwLock<u16>>,
    side_mcp_tokens: crate::mcp::SideMcpTokenRegistry,
    orch_config: Arc<RwLock<orbit_protocol::OrchestrationConfig>>,
    sessions: AsyncMutex<HashMap<String, WarmPoolEntry>>,
    spawn_locks: AsyncMutex<HashMap<String, Arc<AsyncMutex<()>>>>,
    /// Account-slot-isolated pool of warm Codex `app-server` multiplexers keyed by
    /// `(normalized_account_slot_id, executable_path)`.
    shared_codex: RwLock<HashMap<CodexSidePoolKey, Arc<SharedCodexSideServer>>>,
    shared_codex_init: AsyncMutex<()>,
    in_flight: AsyncMutex<HashMap<Uuid, Arc<WarmSideSessionHandle>>>,
}

impl SideSessionManager {
    pub fn new(
        home_dir: PathBuf,
        store: Arc<OrbitStore>,
        orchestrator: Arc<AgentOrchestrator>,
        listen_port: Arc<RwLock<u16>>,
        side_mcp_tokens: crate::mcp::SideMcpTokenRegistry,
        orch_config: Arc<RwLock<orbit_protocol::OrchestrationConfig>>,
    ) -> Arc<Self> {
        let prune_home = home_dir.clone();
        tokio::task::spawn_blocking(move || {
            orbit_shim::sandbox::prune_stale_side_scratch_dirs(
                &prune_home,
                Duration::from_secs(3600),
            );
        });
        let mgr = Arc::new(Self {
            home_dir,
            store,
            orchestrator,
            listen_port,
            side_mcp_tokens,
            orch_config,
            sessions: AsyncMutex::new(HashMap::new()),
            spawn_locks: AsyncMutex::new(HashMap::new()),
            shared_codex: RwLock::new(HashMap::new()),
            shared_codex_init: AsyncMutex::new(()),
            in_flight: AsyncMutex::new(HashMap::new()),
        });
        Self::spawn_idle_reaper(Arc::clone(&mgr));
        Self::spawn_account_invalidation_listener(Arc::clone(&mgr));
        mgr
    }

    /// Listen for account login/logout/default-switch/failover broadcasts and promptly evict
    /// affected warm `/btw` workers & pooled Codex side servers so credentials never go stale.
    fn spawn_account_invalidation_listener(mgr: Arc<Self>) {
        let mut rx = mgr.orchestrator.broadcast_tx.subscribe();
        tokio::spawn(async move {
            loop {
                match rx.recv().await {
                    Ok(crate::manager::DaemonBroadcast::AccountSlotsUpdated) => {
                        mgr.invalidate_account_workers(None, None).await;
                    }
                    Ok(crate::manager::DaemonBroadcast::ConversationFailoverUpdated(state)) => {
                        mgr.invalidate_account_workers(Some(state.provider), None)
                            .await;
                    }
                    Ok(_) => {}
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                        mgr.invalidate_account_workers(None, None).await;
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                }
            }
        });
    }

    /// Evict and cleanly shut down warm side workers and pooled Codex app-servers matching
    /// `(provider, slot_id)`. Passing `None` acts as a wildcard.
    pub async fn invalidate_account_workers(
        &self,
        provider: Option<ProviderKind>,
        slot_id: Option<&str>,
    ) {
        let norm_slot = slot_id.map(|s| normalize_account_slot_id(Some(s)));
        let mut evicted_workers: Vec<Arc<WarmSideSessionHandle>> = Vec::new();
        {
            let mut pool = self.sessions.lock().await;
            let keys: Vec<String> = pool
                .iter()
                .filter(|(_, entry)| {
                    let prov_match = provider.is_none_or(|p| entry.worker_key.provider == p);
                    let slot_match = norm_slot
                        .as_ref()
                        .is_none_or(|s| entry.worker_key.account_slot_id == *s);
                    prov_match && slot_match
                })
                .map(|(k, _)| k.clone())
                .collect();
            for k in keys {
                if let Some(entry) = pool.remove(&k) {
                    evicted_workers.push(entry.handle);
                }
            }
        }
        for handle in evicted_workers {
            handle.cancel_active();
            if let Ok(owned) = Arc::try_unwrap(handle) {
                owned.shutdown().await;
            }
        }

        if provider.is_none_or(|p| p == ProviderKind::Codex) {
            let mut evicted_codex: Vec<Arc<SharedCodexSideServer>> = Vec::new();
            {
                let mut guard = self.shared_codex.write().await;
                let keys: Vec<CodexSidePoolKey> = guard
                    .keys()
                    .filter(|(k_slot, _)| norm_slot.as_ref().is_none_or(|s| k_slot == s))
                    .cloned()
                    .collect();
                for k in keys {
                    if let Some(srv) = guard.remove(&k) {
                        evicted_codex.push(srv);
                    }
                }
            }
            for srv in evicted_codex {
                srv.shutdown_now();
            }
        }
    }

    fn spawn_idle_reaper(mgr: Arc<Self>) {
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(30));
            interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                interval.tick().await;
                mgr.reap_idle_workers().await;
            }
        });
    }

    async fn reap_idle_workers(&self) {
        let mut evicted: Vec<Arc<WarmSideSessionHandle>> = Vec::new();
        {
            let mut pool = self.sessions.lock().await;
            let keys: Vec<String> = pool
                .iter()
                .filter(|&(_, entry)| should_evict_idle_pool_entry(entry))
                .map(|(k, _)| k.clone())
                .collect();
            for k in keys {
                if let Some(entry) = pool.remove(&k) {
                    evicted.push(entry.handle);
                }
            }
        }
        for handle in evicted {
            if let Ok(owned) = Arc::try_unwrap(handle) {
                owned.shutdown().await;
            }
        }

        // Reap idle pooled Codex side app-servers per account slot when no live Codex side
        // sessions remain for that slot.
        let active_codex_slots: HashSet<Option<String>> = {
            let pool = self.sessions.lock().await;
            pool.values()
                .filter(|e| e.worker_key.provider == ProviderKind::Codex && e.handle.is_alive())
                .map(|e| e.worker_key.account_slot_id.clone())
                .collect()
        };
        let candidates: Vec<(CodexSidePoolKey, Arc<SharedCodexSideServer>)> = {
            let guard = self.shared_codex.read().await;
            guard
                .iter()
                .filter(|((slot_id, _), _)| !active_codex_slots.contains(slot_id))
                .map(|(k, v)| (k.clone(), Arc::clone(v)))
                .collect()
        };
        for (pool_key, srv) in candidates {
            if !srv.is_alive() || srv.last_used_elapsed().await > IDLE_ACTIVE_TTL {
                let mut guard = self.shared_codex.write().await;
                if guard
                    .get(&pool_key)
                    .is_some_and(|cur| Arc::ptr_eq(cur, &srv))
                {
                    guard.remove(&pool_key);
                    srv.shutdown_now();
                }
            }
        }

        // Best-effort prune of idle unreferenced per-scope spawn locks.
        let active_scopes: HashSet<String> = {
            let pool = self.sessions.lock().await;
            pool.keys().cloned().collect()
        };
        {
            let mut locks = self.spawn_locks.lock().await;
            locks.retain(|k, lock| active_scopes.contains(k) || Arc::strong_count(lock) > 1);
        }

        // Best-effort prune of expired (>7d) persisted side threads outside timeline_events.
        let cutoff = Utc::now().timestamp_millis() - SIDE_QUESTION_RETENTION_MS;
        let store = Arc::clone(&self.store);
        let _ = tokio::task::spawn_blocking(move || {
            let _ = store.prune_expired_side_question_threads(cutoff);
        })
        .await;
    }

    /// Resolve effective `(cwd, provider, acp_agent_id, model, effort, fast_mode, parent_summary, parent_persistence_ref)`
    /// for a side session, inheriting missing fields cleanly from the parent agent when present.
    #[allow(clippy::too_many_arguments)]
    async fn resolve_target_context(
        &self,
        agent_id: Option<&str>,
        requested_cwd: &str,
        thread_key: Option<&str>,
        requested_provider: ProviderKind,
        requested_acp_agent_id: Option<&str>,
        requested_model: Option<&str>,
        requested_effort: Option<ReasoningEffort>,
        requested_fast_mode: Option<bool>,
    ) -> ResolvedSideTarget {
        let store = Arc::clone(&self.store);
        let aid_owned = agent_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        let (parent, parent_pref, parent_extra_dirs) = tokio::task::spawn_blocking(move || {
            let Some(ref aid) = aid_owned else {
                return (None, None, Vec::new());
            };
            let ag = store.get_agent(aid).ok().flatten();
            let pref = store
                .get_persistence_ref(aid)
                .ok()
                .flatten()
                .filter(|s| !s.trim().is_empty());
            let extra = store.get_agent_extra_dirs(aid).unwrap_or_default();
            (ag, pref, extra)
        })
        .await
        .unwrap_or((None, None, Vec::new()));

        let effective_cwd_str = parent
            .as_ref()
            .map(|a| a.cwd.clone())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| requested_cwd.to_string());
        let resolved_cwd = crate::expand_host_path(&effective_cwd_str);

        let effective_provider = requested_provider;
        let effective_acp = requested_acp_agent_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .or_else(|| {
                parent
                    .as_ref()
                    .filter(|p| p.provider == effective_provider)
                    .and_then(|p| p.acp_agent_id.clone())
            });

        let same_provider_as_parent = parent
            .as_ref()
            .is_some_and(|p| p.provider == effective_provider && p.acp_agent_id == effective_acp);

        let effective_model = requested_model
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .or_else(|| {
                if same_provider_as_parent {
                    parent.as_ref().and_then(|p| p.model.clone())
                } else {
                    None
                }
            });

        let effective_effort = requested_effort.or_else(|| {
            if same_provider_as_parent {
                parent.as_ref().and_then(|p| p.effort)
            } else {
                None
            }
        });
        let effective_fast_mode = requested_fast_mode.unwrap_or_else(|| {
            same_provider_as_parent && parent.as_ref().is_some_and(|p| p.fast_mode)
        });

        // Native upstream session fork is eligible whenever the side session targets the SAME
        // provider/ACP-agent as the parent AND the parent holds an upstream `persistence_ref`.
        let fork_from_session_id = if same_provider_as_parent {
            parent_pref
        } else {
            None
        };

        let mut extra_dirs: Vec<PathBuf> = parent_extra_dirs
            .into_iter()
            .map(|d| crate::expand_host_path(&d))
            .collect();
        let attachments_dir = self.home_dir.join("attachments");
        if attachments_dir.is_dir() && !extra_dirs.contains(&attachments_dir) {
            extra_dirs.push(attachments_dir);
        }

        let scope_key = canonical_side_question_scope_key_with_thread(
            parent.as_ref().map(|p| p.agent_id.as_str()).or(agent_id),
            &effective_cwd_str,
            thread_key,
        );

        // Resolve active account slot ID + isolated env overrides from parent agent or provider
        // default so `/btw` side sessions inherit the exact account slot cleanly.
        let (account_slot_id, account_env) =
            if let Some(mgr) = self.orchestrator.account_slots().await {
                let inherited = if same_provider_as_parent {
                    parent
                        .as_ref()
                        .and_then(|p| p.account_slot_id())
                        .map(ToOwned::to_owned)
                } else {
                    None
                };
                let raw_slot = match inherited {
                    Some(s) => Some(s),
                    None => mgr.default_slot_for(effective_provider).await,
                };
                let norm_slot = normalize_account_slot_id(raw_slot.as_deref());
                let slot_env = if let Some(ref sid) = norm_slot {
                    mgr.slot_env_for(effective_provider, sid).await
                } else {
                    HashMap::new()
                };
                (norm_slot, slot_env)
            } else {
                (None, HashMap::new())
            };

        ResolvedSideTarget {
            scope_key,
            parent,
            cwd_str: effective_cwd_str,
            cwd_path: resolved_cwd,
            extra_dirs,
            provider: effective_provider,
            acp_agent_id: effective_acp,
            account_slot_id,
            account_env,
            model: effective_model,
            effort: effective_effort,
            fast_mode: effective_fast_mode,
            fork_from_session_id,
        }
    }

    async fn get_or_spawn_codex_server(
        &self,
        account_slot_id: Option<&str>,
        executable: &Path,
        cwd: &Path,
        _account_env: &HashMap<String, String>,
    ) -> Result<Arc<SharedCodexSideServer>, String> {
        let pool_key: CodexSidePoolKey = (
            normalize_account_slot_id(account_slot_id),
            executable.to_path_buf(),
        );
        // Fast path: concurrent readers never block on `shared_codex_init`.
        {
            let guard = self.shared_codex.read().await;
            if let Some(existing) = guard.get(&pool_key)
                && existing.is_alive()
            {
                return Ok(Arc::clone(existing));
            }
        }
        // Serialize initialization without holding `shared_codex` across child process spawn/handshake.
        let _init_guard = self.shared_codex_init.lock().await;
        {
            let guard = self.shared_codex.read().await;
            if let Some(existing) = guard.get(&pool_key)
                && existing.is_alive()
            {
                return Ok(Arc::clone(existing));
            }
        }
        // Integration hookup: once `orbit-providers::side_session::SharedCodexSideServer::spawn_with_env`
        // accepts `_account_env`, swap `spawn(executable, cwd)` -> `spawn_with_env(executable, cwd, _account_env)`.
        let fresh = Arc::new(SharedCodexSideServer::spawn(executable, cwd).await?);
        self.shared_codex
            .write()
            .await
            .insert(pool_key, Arc::clone(&fresh));
        Ok(fresh)
    }

    async fn create_claude_side_mcp_config(
        &self,
        parent_agent_id: Option<&str>,
    ) -> Option<(PathBuf, String)> {
        let orch_cfg = self.orch_config.read().await.clone();
        if !orch_cfg.mcp_inject_enabled {
            return None;
        }
        let daemon_port = *self.listen_port.read().await;
        if daemon_port == 0 {
            return None;
        }
        let runtime_dir = self.home_dir.join("runtime");
        if orbit_shim::ensure_private_dir(&runtime_dir).is_err() {
            return None;
        }
        // Issue an ephemeral per-worker read-only capability token pinned to `parent_agent_id`
        // rather than exposing the daemon's global full-access `mcp_token`.
        let scoped_token = self
            .side_mcp_tokens
            .issue(parent_agent_id.map(ToOwned::to_owned));
        let caller_qs = parent_agent_id
            .map(|aid| format!("?caller_agent_id={aid}"))
            .unwrap_or_default();
        let mcp_json = json!({
            "mcpServers": {
                "orbit": {
                    "type": "http",
                    "url": format!("http://127.0.0.1:{daemon_port}/mcp/agents{caller_qs}"),
                    "headers": {
                        "Authorization": format!("Bearer {scoped_token}")
                    }
                }
            }
        })
        .to_string();

        let abs_dir = crate::platform::canonicalize_clean(&runtime_dir)
            .unwrap_or_else(|_| crate::platform::strip_windows_verbatim_prefix(&runtime_dir));
        let path = abs_dir.join(format!("claude-side-mcp-{}.json", Uuid::new_v4().simple()));
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let Ok(mut file) = opts.open(&path) else {
            self.side_mcp_tokens.revoke(&scoped_token);
            return None;
        };
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if file
                .set_permissions(std::fs::Permissions::from_mode(0o600))
                .is_err()
            {
                drop(file);
                let _ = std::fs::remove_file(&path);
                self.side_mcp_tokens.revoke(&scoped_token);
                return None;
            }
        }
        if file.write_all(mcp_json.as_bytes()).is_err() {
            drop(file);
            let _ = std::fs::remove_file(&path);
            self.side_mcp_tokens.revoke(&scoped_token);
            return None;
        }
        drop(file);
        #[cfg(windows)]
        let _ = crate::platform::harden_private_file_logged(&path);
        Some((path, scoped_token))
    }

    async fn scope_spawn_lock(&self, scope_key: &str) -> Arc<AsyncMutex<()>> {
        let mut map = self.spawn_locks.lock().await;
        Arc::clone(
            map.entry(scope_key.to_string())
                .or_insert_with(|| Arc::new(AsyncMutex::new(()))),
        )
    }

    async fn get_or_spawn_worker(
        &self,
        target: &ResolvedSideTarget,
        force_fresh: bool,
    ) -> Result<
        (
            Arc<WarmSideSessionHandle>,
            Arc<AsyncMutex<()>>,
            u64,
            bool,
            bool,
        ),
        String,
    > {
        let parent_mode = target
            .parent
            .as_ref()
            .map(|p| p.mode.clone())
            .unwrap_or(SessionMode::Default);

        // Lightweight read-only peek of host `SandboxPolicy` (zero proxy listener spawned on warm
        // cache hit!) to determine effective sandbox tier and `WarmWorkerKey`.
        let peeked_host_policy = crate::sandbox::Boundary::peek_policy(&self.home_dir).await;
        let host_allow_network = peeked_host_policy.as_ref().is_none_or(|p| p.allow_network);
        let needs_unshare_net = peeked_host_policy.as_ref().is_some();

        // Codex enforces its own native kernel `readOnly` sandbox (never double-wrap in bwrap),
        // verified against actual host kernel-sandbox capability (cooperative/None on Windows or
        // restricted containers); all other providers probe Orbit's `SideSandboxSpec` tier once.
        let sandbox_tier = if target.provider == ProviderKind::Codex {
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            {
                if orbit_shim::probe_sandbox_support().kernel_enforced {
                    orbit_shim::sandbox::SideSandboxTier::KernelReadOnly
                } else {
                    orbit_shim::sandbox::SideSandboxTier::None
                }
            }
            #[cfg(not(any(target_os = "macos", target_os = "linux")))]
            {
                orbit_shim::sandbox::SideSandboxTier::None
            }
        } else {
            let scratch_base = self.home_dir.join("btw-scratch");
            orbit_shim::sandbox::probe_side_sandbox_support(needs_unshare_net, Some(&scratch_base))
                .tier
        };
        let os_sandbox_active = sandbox_tier.is_kernel_enforced();

        let key = WarmWorkerKey {
            provider: target.provider,
            acp_agent_id: target.acp_agent_id.clone(),
            account_slot_id: target.account_slot_id.clone(),
            account_env: sorted_env_pairs(&target.account_env),
            model: target.model.clone(),
            effort: target.effort,
            fast_mode: target.fast_mode,
            cwd: target.cwd_path.clone(),
            sandbox_tier,
            fallback_parent_mode: (!os_sandbox_active).then_some(parent_mode.clone()),
        };

        // Serialize worker lookup + spawn per scope so concurrent warm/ask requests never
        // double-spawn or leak orphaned processes.
        let spawn_mutex = self.scope_spawn_lock(&target.scope_key).await;
        let _spawn_guard = spawn_mutex.lock().await;

        // Fast path: reuse an existing live warm worker for this scope & config.
        let mut replaced_old: Option<Arc<WarmSideSessionHandle>> = None;
        {
            let mut pool = self.sessions.lock().await;
            if let Some(entry) = pool.get_mut(&target.scope_key) {
                if !force_fresh && entry.handle.is_alive() && entry.worker_key == key {
                    entry.last_used = Instant::now();
                    let is_first = entry.turns_completed == 0;
                    return Ok((
                        Arc::clone(&entry.handle),
                        Arc::clone(&entry.turn_lock),
                        entry.synced_parent_seq,
                        true,
                        is_first,
                    ));
                }
                if let Some(old) = pool.remove(&target.scope_key) {
                    replaced_old = Some(old.handle);
                }
            }
        }
        if let Some(old) = replaced_old {
            old.cancel_active();
            if let Ok(owned) = Arc::try_unwrap(old) {
                owned.shutdown().await;
            }
        }

        // Only instantiate host egress proxy / Boundary on an actual spawn (pool miss).
        let host_boundary = if peeked_host_policy.is_some() {
            match crate::sandbox::Boundary::load(
                &self.home_dir,
                target.parent.as_ref().map(|p| p.agent_id.as_str()),
            )
            .await
            {
                Ok(b) => b,
                Err(err) => {
                    debug!(error = %err, "host sandbox boundary unavailable for /btw; using default side policy");
                    crate::sandbox::Boundary::default()
                }
            }
        } else {
            crate::sandbox::Boundary::default()
        };
        let host_extra_denied = host_boundary
            .policy
            .as_ref()
            .map_or_else(Vec::new, |p| p.denied_read_paths.clone());

        // Resolve provider executable & ACP spec cleanly via existing orchestrator helper.
        let (executable, acp_spec) = self
            .orchestrator
            .resolve_launch_executable(target.provider, target.acp_agent_id.as_deref())
            .await
            .map_err(|e| e.to_string())?;

        // Mirror parent's Claude MCP config with a per-worker scoped read-only capability token
        // so Anthropic Prompt Cache tool prefix matches 100% while mutations are blocked server-side.
        let (claude_mcp_path, issued_mcp_token) = if target.provider == ProviderKind::ClaudeCode
            && target.fork_from_session_id.is_some()
        {
            match self
                .create_claude_side_mcp_config(target.parent.as_ref().map(|p| p.agent_id.as_str()))
                .await
            {
                Some((p, tok)) => (Some(p), Some(tok)),
                None => (None, None),
            }
        } else {
            (None, None)
        };
        let cleanup_paths: Vec<PathBuf> = claude_mcp_path.iter().cloned().collect();
        let cleanup_on_err = cleanup_paths.clone();

        let codex_srv = if target.provider == ProviderKind::Codex {
            match self
                .get_or_spawn_codex_server(
                    target.account_slot_id.as_deref(),
                    &executable,
                    &target.cwd_path,
                    &target.account_env,
                )
                .await
            {
                Ok(srv) => Some(srv),
                Err(err) => {
                    for p in &cleanup_on_err {
                        let _ = std::fs::remove_file(p);
                    }
                    if let Some(ref tok) = issued_mcp_token {
                        self.side_mcp_tokens.revoke(tok);
                    }
                    return Err(err);
                }
            }
        } else {
            None
        };

        let side_sandbox = if target.provider == ProviderKind::Codex {
            None
        } else {
            let mut ro_expose_files = Vec::new();
            if let Some(ref mcp_path) = claude_mcp_path {
                ro_expose_files
                    .push((mcp_path.clone(), PathBuf::from("/tmp/.orbit-side-mcp.json")));
            }
            Some(orbit_shim::sandbox::SideSandboxSpec {
                provider: target.provider,
                cwd: target.cwd_path.clone(),
                extra_dirs: target.extra_dirs.clone(),
                orbit_home: self.home_dir.clone(),
                ro_expose_files,
                allow_network: host_allow_network,
                extra_denied_read_paths: host_extra_denied,
                proxy_url: host_boundary.url(),
                bridge_socket: host_boundary.bridge_socket().map(Path::to_path_buf),
                bridge_exe: host_boundary
                    .url()
                    .map(|_| crate::manager::resolve_orbit_exe()),
            })
        };

        // Keep host egress proxy (if any) alive for the exact lifetime of the warm worker and
        // revoke the ephemeral side MCP capability token immediately upon shutdown/drop.
        let token_registry_for_cleanup = self.side_mcp_tokens.clone();
        let token_for_cleanup = issued_mcp_token.clone();
        let boundary_holder = Arc::new(std::sync::Mutex::new(Some(host_boundary)));
        let on_cleanup: Arc<dyn Fn() + Send + Sync> = Arc::new(move || {
            if let Some(ref tok) = token_for_cleanup {
                token_registry_for_cleanup.revoke(tok);
            }
            if let Ok(mut guard) = boundary_holder.lock() {
                let _ = guard.take();
            }
        });

        let parent_seq_at_fork = target.parent.as_ref().map(|p| p.latest_seq).unwrap_or(0);
        let launch_cfg = WarmSideLaunchConfig {
            provider: target.provider,
            acp_agent_id: target.acp_agent_id.clone(),
            acp_spec,
            executable,
            cwd: target.cwd_path.clone(),
            extra_dirs: target.extra_dirs.clone(),
            model: target.model.clone(),
            effort: target.effort,
            fast_mode: target.fast_mode,
            fork_from_session_id: target.fork_from_session_id.clone(),
            claude_mcp_config_path: claude_mcp_path,
            cleanup_paths,
            side_sandbox,
            side_sandbox_tier: sandbox_tier,
            on_cleanup: Some(Arc::clone(&on_cleanup)),
            has_parent_agent: target.parent.is_some(),
            read_only_policy: Arc::new(GuardianSideReadOnlyPolicy {
                os_sandbox_active,
                parent_mode,
            }),
        };

        let spawned = match spawn_warm_side_session(launch_cfg, codex_srv).await {
            Ok(h) => h,
            Err(err) => {
                for p in &cleanup_on_err {
                    let _ = std::fs::remove_file(p);
                }
                on_cleanup();
                return Err(err);
            }
        };
        let handle = Arc::new(spawned);
        let turn_lock = Arc::new(AsyncMutex::new(()));
        let synced_seq = if handle.meta.strategy == SideQuestionContextStrategy::NativeFork {
            parent_seq_at_fork
        } else {
            0
        };

        // Insert into LRU-bounded pool (prefer evicting oldest idle worker first).
        let mut evicted: Option<Arc<WarmSideSessionHandle>> = None;
        {
            let mut pool = self.sessions.lock().await;
            if pool.len() >= MAX_WARM_SIDE_SESSIONS {
                let oldest_key = pool
                    .iter()
                    .filter(|(_, e)| e.turn_lock.try_lock().is_ok())
                    .min_by_key(|(_, e)| e.last_used)
                    .or_else(|| pool.iter().min_by_key(|(_, e)| e.last_used))
                    .map(|(k, _)| k.clone());
                if let Some(k) = oldest_key
                    && let Some(old) = pool.remove(&k)
                {
                    evicted = Some(old.handle);
                }
            }
            pool.insert(
                target.scope_key.clone(),
                WarmPoolEntry {
                    worker_key: key,
                    handle: Arc::clone(&handle),
                    synced_parent_seq: synced_seq,
                    turns_completed: 0,
                    last_used: Instant::now(),
                    turn_lock: Arc::clone(&turn_lock),
                },
            );
        }
        if let Some(old) = evicted {
            old.cancel_active();
            if let Ok(owned) = Arc::try_unwrap(old) {
                owned.shutdown().await;
            }
        }

        Ok((handle, turn_lock, synced_seq, false, true))
    }

    /// Predictive zero-token pre-warm triggered when the user opens `/btw` or types `/btw `.
    #[allow(clippy::too_many_arguments)]
    pub async fn warm_session(
        &self,
        agent_id: Option<&str>,
        cwd: &str,
        thread_key: Option<&str>,
        provider: ProviderKind,
        acp_agent_id: Option<&str>,
        model: Option<&str>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
    ) -> Result<WarmSideResult, String> {
        let target = self
            .resolve_target_context(
                agent_id,
                cwd,
                thread_key,
                provider,
                acp_agent_id,
                model,
                effort,
                fast_mode,
            )
            .await;
        let (handle, _, synced_seq, _, _) = self.get_or_spawn_worker(&target, false).await?;
        Ok(WarmSideResult {
            scope_key: target.scope_key,
            strategy: handle.meta.strategy,
            synced_parent_seq: synced_seq,
            warm: handle.is_alive(),
        })
    }

    /// Real end-to-end cancellation of an active `/btw` turn (stops upstream provider immediately).
    pub async fn cancel_request(&self, target_request_id: Uuid) -> bool {
        let handle = self.in_flight.lock().await.get(&target_request_id).cloned();
        if let Some(h) = handle {
            h.cancel_active();
            true
        } else {
            false
        }
    }

    /// Load the persisted `/btw` side thread snapshot for cross-device / reload hydration.
    pub async fn get_thread(
        &self,
        agent_id: Option<&str>,
        cwd: &str,
        thread_key: Option<&str>,
    ) -> Result<Option<SideQuestionThreadSnapshot>, String> {
        let scope_key = canonical_side_question_scope_key_with_thread(agent_id, cwd, thread_key);
        let warm = {
            let pool = self.sessions.lock().await;
            pool.get(&scope_key).is_some_and(|e| e.handle.is_alive())
        };
        let store = Arc::clone(&self.store);
        let aid = agent_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        tokio::task::spawn_blocking(move || {
            let parent_latest_seq = aid
                .as_deref()
                .and_then(|id| store.get_agent(id).ok().flatten())
                .map(|a| a.latest_seq)
                .unwrap_or(0);
            store
                .get_side_question_thread_by_scope(&scope_key, parent_latest_seq, warm)
                .map_err(|e| e.to_string())
        })
        .await
        .map_err(|e| format!("Failed joining side thread load task: {e}"))?
    }

    /// Reset (re-fork fresh on next turn) and optionally clear persisted history for a `/btw` scope.
    pub async fn reset_thread(
        &self,
        agent_id: Option<&str>,
        cwd: &str,
        thread_key: Option<&str>,
        clear_history: bool,
    ) -> Result<(), String> {
        let scope_key = canonical_side_question_scope_key_with_thread(agent_id, cwd, thread_key);
        let removed = self.sessions.lock().await.remove(&scope_key);
        if let Some(entry) = removed {
            entry.handle.cancel_active();
            if let Ok(owned) = Arc::try_unwrap(entry.handle) {
                owned.shutdown().await;
            }
        }
        if clear_history {
            let mut locks = self.spawn_locks.lock().await;
            if locks
                .get(&scope_key)
                .is_some_and(|lock| Arc::strong_count(lock) == 1)
            {
                locks.remove(&scope_key);
            }
            drop(locks);
            let store = Arc::clone(&self.store);
            let sk = scope_key.clone();
            tokio::task::spawn_blocking(move || store.delete_side_question_thread_by_scope(&sk))
                .await
                .map_err(|e| format!("Failed joining side thread delete task: {e}"))?
                .map_err(|e| e.to_string())?;
        }
        Ok(())
    }

    /// Promote a `/btw` side thread into a full, read-write Orbit session (same dir or new worktree),
    /// inheriting the parent conversation's permission mode and carrying over all `/btw` findings!
    pub async fn promote_to_session(
        &self,
        agent_id: Option<&str>,
        cwd: &str,
        thread_key: Option<&str>,
        target: ForkTarget,
        title: Option<String>,
        initial_prompt: Option<String>,
    ) -> Result<(AgentSummary, Option<WorkspaceSummary>), String> {
        let thread = self.get_thread(agent_id, cwd, thread_key).await?;
        let entries = thread.as_ref().map(|t| t.entries.as_slice()).unwrap_or(&[]);
        let handoff_prompt = build_promotion_initial_prompt(entries, initial_prompt.as_deref());

        let parent_id = agent_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| thread.as_ref().and_then(|t| t.parent_agent_id.as_deref()));

        if let Some(source_aid) = parent_id {
            let outcome = self
                .orchestrator
                .fork_agent(ForkAgentSpec {
                    source_agent_id: source_aid.to_string(),
                    up_to_seq: None,
                    target,
                    title,
                    initial_prompt: Some(handoff_prompt),
                    initial_prompt_from_human: true,
                })
                .await
                .map_err(|e| e.to_string())?;
            return Ok((outcome.agent, outcome.workspace));
        }

        // Draft `/btw` thread (no parent conversation yet): create a fresh full session.
        let effective_provider = thread
            .as_ref()
            .map(|t| t.provider)
            .unwrap_or(ProviderKind::ClaudeCode);
        let effective_acp = thread.as_ref().and_then(|t| t.acp_agent_id.clone());
        let effective_model = thread.as_ref().and_then(|t| t.model.clone());
        let effective_effort = thread.as_ref().and_then(|t| t.effort);
        let default_mode = self
            .orch_config
            .read()
            .await
            .default_session_mode
            .clone()
            .filter(|m| !matches!(m, SessionMode::Plan))
            .unwrap_or(SessionMode::AcceptEdits);
        let (worktree, branch, base_ref) = match target {
            ForkTarget::SameDirectory => (false, None, None),
            ForkTarget::NewWorktree { branch, base_ref } => (true, branch, base_ref),
        };
        let created = self
            .orchestrator
            .create_and_start_agent(CreateAgentSpec {
                cwd: cwd.to_string(),
                extra_dirs: Vec::new(),
                title,
                provider: effective_provider,
                model: effective_model,
                effort: effective_effort,
                fast_mode: None,
                mode: default_mode,
                profile_mode_resolution: crate::manager::ProfileModeResolution::Exact,
                initial_prompt: handoff_prompt,
                initial_display_prompt: None,
                initial_badges: Vec::new(),
                worktree,
                workspace_id: None,
                parent_agent_id: None,
                parent_host_id: None,
                initial_prompt_source: None,
                initial_prompt_from_human: true,
                profile_id: None,
                background: false,
                auto_archive: false,
                base_ref,
                worktree_mode: WorktreeCreateMode::BranchOff,
                branch,
                pr_number: None,
                handle: None,
                auto_cluster: None,
                acp_agent_id: effective_acp,
                mesh_scope: None,
                max_duration_secs: None,
            })
            .await
            .map_err(|e| e.to_string())?;
        Ok((created, None))
    }

    /// Execute one `/btw` turn on a warm resident side worker with full SQLite context,
    /// incremental main-thread delta sync, structured event streaming, and isolated persistence.
    ///
    /// Streams non-terminal events (`SessionMeta`, `ThinkingDelta`, `StepStarted`, `StepUpdated`,
    /// `TextDelta`, `WriteBlocked`) on `event_tx` and returns the terminal [`SideAskOutcome`] so
    /// the caller emits the single authoritative terminal wire frame (`Done`).
    pub async fn ask_side_question(
        &self,
        params: DaemonAskSideQuestionParams,
        event_tx: mpsc::Sender<(String, String, String, SideQuestionEventPayload)>,
    ) -> Result<SideAskOutcome, SideAskFailure> {
        let initial_scope = canonical_side_question_scope_key_with_thread(
            params.agent_id.as_deref(),
            &params.cwd,
            params.thread_key.as_deref(),
        );
        let initial_entry_id = params
            .entry_id
            .clone()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| format!("sqe_{}", Uuid::new_v4().simple()));

        let question = params.question.trim().to_string();
        if question.is_empty() {
            return Err(SideAskFailure {
                scope_key: initial_scope,
                side_thread_id: String::new(),
                entry_id: initial_entry_id,
                partial_text: String::new(),
                error: "Side question cannot be empty".to_string(),
            });
        }

        let target = self
            .resolve_target_context(
                params.agent_id.as_deref(),
                &params.cwd,
                params.thread_key.as_deref(),
                params.provider,
                params.acp_agent_id.as_deref(),
                params.model.as_deref(),
                params.effort,
                params.fast_mode,
            )
            .await;

        let (handle, turn_lock, prev_synced_seq, warm_reused, is_first_turn_on_worker) = self
            .get_or_spawn_worker(&target, params.force_fresh_fork)
            .await
            .map_err(|err| SideAskFailure {
                scope_key: target.scope_key.clone(),
                side_thread_id: String::new(),
                entry_id: initial_entry_id.clone(),
                partial_text: String::new(),
                error: err,
            })?;

        // Serialize turns within the same scope so multi-turn stdin frames never interleave.
        let _turn_guard = turn_lock.lock().await;

        // Load prior side-thread entries (for persistence & recovery if worker respawned).
        let now_ms = Utc::now().timestamp_millis();
        let parent_latest_seq = target.parent.as_ref().map(|p| p.latest_seq).unwrap_or(0);
        let parent_busy = target
            .parent
            .as_ref()
            .is_some_and(|p| p.status.is_foreground_busy());

        let existing_thread = self
            .get_thread(
                target.parent.as_ref().map(|p| p.agent_id.as_str()),
                &target.cwd_str,
                params.thread_key.as_deref(),
            )
            .await
            .ok()
            .flatten();
        let side_thread_id = existing_thread
            .as_ref()
            .map(|t| t.side_thread_id.clone())
            .unwrap_or_else(|| format!("sqt_{}", Uuid::new_v4().simple()));
        let prior_entries = existing_thread
            .as_ref()
            .map(|t| t.entries.clone())
            .unwrap_or_default();
        let entry_id = initial_entry_id;

        // Capture host git status & authoritative SQLite context / delta in parallel.
        let git_brief = capture_workspace_git_brief(&target.cwd_path).await;
        let strategy = handle.meta.strategy;
        let store_ctx = Arc::clone(&self.store);
        let aid_ctx = target.parent.as_ref().map(|p| p.agent_id.clone());
        let cwd_ctx = target.cwd_str.clone();
        let git_for_ctx = git_brief.clone();

        let (full_context_block, delta_block, new_synced_seq) =
            tokio::task::spawn_blocking(move || {
                if strategy == SideQuestionContextStrategy::NativeFork {
                    // On native fork: pack live delta when parent moved past fork point or is busy,
                    // plus live subagent/goal/board progress whenever present.
                    let has_parent_delta =
                        prev_synced_seq > 0 && parent_latest_seq > prev_synced_seq;
                    let include_busy_window = parent_busy && is_first_turn_on_worker;
                    let (mut delta, max_s) = if has_parent_delta {
                        build_daemon_side_context_from_store(
                            &store_ctx,
                            aid_ctx.as_deref(),
                            &cwd_ctx,
                            &git_for_ctx,
                            prev_synced_seq,
                        )
                    } else if include_busy_window {
                        let after = parent_latest_seq.saturating_sub(24);
                        build_daemon_side_context_from_store(
                            &store_ctx,
                            aid_ctx.as_deref(),
                            &cwd_ctx,
                            &git_for_ctx,
                            after,
                        )
                    } else {
                        (String::new(), parent_latest_seq.max(prev_synced_seq))
                    };

                    if let Some(ref aid) = aid_ctx {
                        let include_parent_meta = has_parent_delta || include_busy_window;
                        if include_parent_meta || is_first_turn_on_worker {
                            let live =
                                build_live_progress_snapshot(&store_ctx, aid, include_parent_meta);
                            if !live.is_empty() {
                                delta = if delta.trim().is_empty() {
                                    live
                                } else {
                                    format!("{live}\n\n{delta}")
                                };
                            }
                        }
                    }

                    (String::new(), delta, max_s)
                } else if is_first_turn_on_worker {
                    let (full, max_s) = build_daemon_side_context_from_store(
                        &store_ctx,
                        aid_ctx.as_deref(),
                        &cwd_ctx,
                        &git_for_ctx,
                        0,
                    );
                    (full, String::new(), max_s)
                } else if parent_latest_seq > prev_synced_seq {
                    let (delta, max_s) = build_daemon_side_context_from_store(
                        &store_ctx,
                        aid_ctx.as_deref(),
                        &cwd_ctx,
                        &git_for_ctx,
                        prev_synced_seq,
                    );
                    (String::new(), delta, max_s)
                } else {
                    (String::new(), String::new(), prev_synced_seq)
                }
            })
            .await
            .unwrap_or_else(|_| (String::new(), String::new(), parent_latest_seq));

        let provider_label = if handle.meta.effective_provider == ProviderKind::Acp {
            handle
                .meta
                .effective_acp_agent_id
                .clone()
                .unwrap_or_else(|| handle.meta.effective_provider.display_name().to_string())
        } else {
            handle.meta.effective_provider.display_name().to_string()
        };

        // Persist thread header + initial streaming entry so reconnects see it immediately.
        let side_thread_id = {
            let store_p = Arc::clone(&self.store);
            let tid_p = side_thread_id.clone();
            let scope_p = target.scope_key.clone();
            let parent_p = target.parent.as_ref().map(|p| p.agent_id.clone());
            let cwd_p = target.cwd_str.clone();
            let eff_prov = handle.meta.effective_provider;
            let eff_acp = handle.meta.effective_acp_agent_id.clone();
            let eff_model = handle.meta.effective_model.clone();
            let eff_effort = target.effort;
            let init_entry = SideQuestionEntryRecord {
                entry_id: entry_id.clone(),
                seq: 0,
                question: question.clone(),
                attachments: params.attachments.clone(),
                quotes: params.quotes.clone(),
                answer: String::new(),
                thinking: None,
                steps: Vec::new(),
                write_blocks: Vec::new(),
                status: SideQuestionEntryStatus::Streaming,
                error: None,
                provider: eff_prov,
                acp_agent_id: eff_acp.clone(),
                provider_label: provider_label.clone(),
                model: eff_model.clone(),
                strategy,
                synced_parent_seq: new_synced_seq,
                usage: None,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
            };
            tokio::task::spawn_blocking(move || {
                match store_p.upsert_side_question_thread(UpsertSideQuestionThreadInput {
                    side_thread_id: &tid_p,
                    scope_key: &scope_p,
                    parent_agent_id: parent_p.as_deref(),
                    cwd: &cwd_p,
                    provider: eff_prov,
                    acp_agent_id: eff_acp.as_deref(),
                    model: eff_model.as_deref(),
                    effort: eff_effort,
                    strategy,
                    synced_parent_seq: new_synced_seq,
                    updated_at_ms: now_ms,
                }) {
                    Ok(actual_tid) => {
                        let _ = store_p.upsert_side_question_entry(&actual_tid, &init_entry);
                        actual_tid
                    }
                    Err(_) => tid_p,
                }
            })
            .await
            .unwrap_or(side_thread_id)
        };

        // Emit SessionMeta immediately so UI displays exact provenance (`NativeFork` / `Synced`).
        let _ = event_tx
            .send((
                target.scope_key.clone(),
                side_thread_id.clone(),
                entry_id.clone(),
                SideQuestionEventPayload::SessionMeta {
                    strategy,
                    synced_parent_seq: new_synced_seq,
                    parent_latest_seq: parent_latest_seq.max(new_synced_seq),
                    cache_eligible: handle.meta.cache_eligible,
                    effective_provider: handle.meta.effective_provider,
                    effective_acp_agent_id: handle.meta.effective_acp_agent_id.clone(),
                    effective_model: handle.meta.effective_model.clone(),
                    warm_reused,
                },
            ))
            .await;

        let prompt = build_warm_side_turn_prompt(
            &question,
            strategy,
            is_first_turn_on_worker,
            &full_context_block,
            &delta_block,
            &prior_entries,
            &params.quotes,
        );
        let attachment_paths: Vec<PathBuf> = params
            .attachments
            .iter()
            .map(|a| crate::expand_host_path(&a.path))
            .collect();

        // Register in-flight request handle so `CancelSideQuestion` can interrupt immediately.
        self.in_flight
            .lock()
            .await
            .insert(params.request_id, Arc::clone(&handle));

        struct AbortOnDrop(Option<tokio::task::AbortHandle>);
        impl Drop for AbortOnDrop {
            fn drop(&mut self) {
                if let Some(h) = self.0.take() {
                    h.abort();
                }
            }
        }

        let (turn_ev_tx, mut turn_ev_rx) = mpsc::unbounded_channel::<SideTurnEvent>();
        let forward_scope = target.scope_key.clone();
        let forward_tid = side_thread_id.clone();
        let forward_eid = entry_id.clone();
        let forward_out = event_tx.clone();

        // Forward events over the bounded channel while accumulating text/thinking/steps/write_blocks
        // for SQLite persistence and partial-output recovery. Aborted automatically if dropped.
        let collect_task = tokio::spawn(async move {
            let mut answer = String::new();
            let mut thinking = String::new();
            let mut steps: Vec<SideQuestionStepRecord> = Vec::new();
            let mut write_blocks: Vec<SideQuestionWriteBlockNotice> = Vec::new();
            while let Some(ev) = turn_ev_rx.recv().await {
                let wire_payload = match ev {
                    SideTurnEvent::ThinkingDelta(d) => {
                        thinking.push_str(&d);
                        SideQuestionEventPayload::ThinkingDelta { text_delta: d }
                    }
                    SideTurnEvent::StepStarted(step) => {
                        steps.push(step.clone());
                        SideQuestionEventPayload::StepStarted { step }
                    }
                    SideTurnEvent::StepUpdated(step) => {
                        if let Some(existing) = steps.iter_mut().find(|s| s.step_id == step.step_id)
                        {
                            *existing = step.clone();
                        } else {
                            steps.push(step.clone());
                        }
                        SideQuestionEventPayload::StepUpdated { step }
                    }
                    SideTurnEvent::TextDelta(d) => {
                        answer.push_str(&d);
                        SideQuestionEventPayload::TextDelta { text_delta: d }
                    }
                    SideTurnEvent::WriteBlocked(notice) => {
                        write_blocks.push(notice.clone());
                        SideQuestionEventPayload::WriteBlocked { notice }
                    }
                };
                if forward_out
                    .send((
                        forward_scope.clone(),
                        forward_tid.clone(),
                        forward_eid.clone(),
                        wire_payload,
                    ))
                    .await
                    .is_err()
                {
                    // Downstream session closed; continue accumulating for persistence without blocking.
                }
            }
            (answer, thinking, steps, write_blocks)
        });
        let mut collect_abort = AbortOnDrop(Some(collect_task.abort_handle()));

        let turn_res = handle
            .run_turn(
                WarmSideTurnRequest {
                    prompt,
                    attachment_paths,
                    model: target.model.clone(),
                    effort: target.effort,
                    timeouts: SideTurnTimeouts::new(SIDE_TURN_IDLE_TIMEOUT, SIDE_TURN_MAX_TIMEOUT),
                },
                turn_ev_tx,
            )
            .await;

        self.in_flight.lock().await.remove(&params.request_id);
        collect_abort.0.take();
        let (answer_acc, thinking_acc, mut steps_acc, write_blocks_acc) = collect_task
            .await
            .unwrap_or_else(|_| (String::new(), String::new(), Vec::new(), Vec::new()));

        if turn_res.is_err() {
            let settled_steps =
                settle_unfinished_side_steps(&mut steps_acc, SideQuestionStepStatus::Failed);
            for step in settled_steps {
                let _ = event_tx
                    .send((
                        target.scope_key.clone(),
                        side_thread_id.clone(),
                        entry_id.clone(),
                        SideQuestionEventPayload::StepUpdated { step },
                    ))
                    .await;
            }
        }

        // Update warm pool watermark on success; drop dead worker on error.
        {
            let mut pool = self.sessions.lock().await;
            if let Some(entry) = pool.get_mut(&target.scope_key)
                && Arc::ptr_eq(&entry.handle, &handle)
            {
                if turn_res.is_ok() && entry.handle.is_alive() {
                    entry.synced_parent_seq = entry.synced_parent_seq.max(new_synced_seq);
                    entry.turns_completed = entry.turns_completed.saturating_add(1);
                    entry.last_used = Instant::now();
                } else if !entry.handle.is_alive() {
                    pool.remove(&target.scope_key);
                }
            }
        }

        let finished_ms = Utc::now().timestamp_millis();
        let (final_text, final_status, final_err, cancelled, usage) = match &turn_res {
            Ok(outcome) => (
                if outcome.full_text.is_empty() {
                    answer_acc.clone()
                } else {
                    outcome.full_text.clone()
                },
                if outcome.cancelled {
                    SideQuestionEntryStatus::Cancelled
                } else {
                    SideQuestionEntryStatus::Done
                },
                None,
                outcome.cancelled,
                outcome.usage.clone(),
            ),
            Err(err) => (
                answer_acc.clone(),
                SideQuestionEntryStatus::Error,
                Some(err.clone()),
                false,
                None,
            ),
        };

        // Persist finalized entry into SQLite `side_question_entries`.
        {
            let store_f = Arc::clone(&self.store);
            let tid_f = side_thread_id.clone();
            let done_entry = SideQuestionEntryRecord {
                entry_id: entry_id.clone(),
                seq: 0,
                question,
                attachments: params.attachments,
                quotes: params.quotes,
                answer: final_text.clone(),
                thinking: (!thinking_acc.trim().is_empty()).then_some(thinking_acc),
                steps: steps_acc,
                write_blocks: write_blocks_acc,
                status: final_status,
                error: final_err.clone(),
                provider: handle.meta.effective_provider,
                acp_agent_id: handle.meta.effective_acp_agent_id.clone(),
                provider_label,
                model: handle.meta.effective_model.clone(),
                strategy,
                synced_parent_seq: new_synced_seq,
                usage: usage.clone(),
                created_at_ms: now_ms,
                updated_at_ms: finished_ms,
            };
            let _ = tokio::task::spawn_blocking(move || {
                let _ = store_f.upsert_side_question_entry(&tid_f, &done_entry);
            })
            .await;
        }

        match turn_res {
            Ok(_) => Ok(SideAskOutcome {
                scope_key: target.scope_key,
                side_thread_id,
                entry_id,
                full_text: final_text,
                cancelled,
                usage,
            }),
            Err(err) => {
                debug!(error = %err, "warm /btw side turn finished with error");
                Err(SideAskFailure {
                    scope_key: target.scope_key,
                    side_thread_id,
                    entry_id,
                    partial_text: final_text,
                    error: err,
                })
            }
        }
    }

    /// Cleanly terminate all warm side workers on daemon shutdown.
    pub async fn shutdown_all(&self) {
        let entries: Vec<WarmPoolEntry> =
            self.sessions.lock().await.drain().map(|(_, v)| v).collect();
        for entry in entries {
            entry.handle.cancel_active();
            if let Ok(owned) = Arc::try_unwrap(entry.handle) {
                owned.shutdown().await;
            }
        }
        for (_, srv) in self.shared_codex.write().await.drain() {
            srv.shutdown_now();
        }
    }
}

struct ResolvedSideTarget {
    scope_key: String,
    parent: Option<AgentSummary>,
    cwd_str: String,
    cwd_path: PathBuf,
    extra_dirs: Vec<PathBuf>,
    provider: ProviderKind,
    acp_agent_id: Option<String>,
    account_slot_id: Option<String>,
    account_env: HashMap<String, String>,
    model: Option<String>,
    effort: Option<ReasoningEffort>,
    fast_mode: bool,
    fork_from_session_id: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_protocol::SideQuestionStepKind;

    #[test]
    fn should_evict_pool_slot_skips_in_flight_turns_even_past_idle_ttl() {
        let turn_lock = AsyncMutex::new(());
        let stale_last_used = Instant::now() - Duration::from_secs(300);

        // Held turn_lock must prevent eviction even past IDLE_PREWARMED_TTL (120s).
        let guard = turn_lock.try_lock().expect("acquire turn lock");
        assert!(
            !should_evict_pool_slot(true, &turn_lock, 0, stale_last_used),
            "in-flight first-turn worker must not be evicted while turn_lock is held"
        );
        drop(guard);

        // Once turn finishes and releases turn_lock, stale pre-warmed worker is evicted.
        assert!(should_evict_pool_slot(true, &turn_lock, 0, stale_last_used));

        // Dead workers are always evicted regardless of lock/TTL.
        assert!(should_evict_pool_slot(false, &turn_lock, 5, Instant::now()));
    }

    #[test]
    fn settle_unfinished_side_steps_marks_only_running_steps_failed() {
        let make_step = |id: &str, status: SideQuestionStepStatus| SideQuestionStepRecord {
            step_id: id.into(),
            kind: SideQuestionStepKind::Read,
            label: format!("Read {id}"),
            path: None,
            command: None,
            detail: None,
            status,
        };
        let mut steps = vec![
            make_step("s1", SideQuestionStepStatus::Completed),
            make_step("s2", SideQuestionStepStatus::Blocked),
            make_step("s3", SideQuestionStepStatus::Running),
        ];

        let updated = settle_unfinished_side_steps(&mut steps, SideQuestionStepStatus::Failed);
        assert_eq!(updated.len(), 1);
        assert_eq!(updated[0].step_id, "s3");
        assert_eq!(updated[0].status, SideQuestionStepStatus::Failed);
        assert_eq!(steps[0].status, SideQuestionStepStatus::Completed);
        assert_eq!(steps[1].status, SideQuestionStepStatus::Blocked);
        assert_eq!(steps[2].status, SideQuestionStepStatus::Failed);
    }

    #[test]
    fn warm_worker_key_isolates_account_slots_and_env_overrides() {
        assert_eq!(normalize_account_slot_id(None), None);
        assert_eq!(normalize_account_slot_id(Some("")), None);
        assert_eq!(
            normalize_account_slot_id(Some(orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID)),
            None
        );
        assert_eq!(
            normalize_account_slot_id(Some("  slot_work  ")),
            Some("slot_work".to_string())
        );

        let mut env_a = HashMap::new();
        env_a.insert("CODEX_HOME".to_string(), "/orbit/slots/a".to_string());
        let mut env_b = HashMap::new();
        env_b.insert("CODEX_HOME".to_string(), "/orbit/slots/b".to_string());

        let base = WarmWorkerKey {
            provider: ProviderKind::Codex,
            acp_agent_id: None,
            account_slot_id: Some("slot_a".to_string()),
            account_env: sorted_env_pairs(&env_a),
            model: Some("gpt-5".to_string()),
            effort: None,
            fast_mode: false,
            cwd: PathBuf::from("/repo"),
            sandbox_tier: orbit_shim::sandbox::SideSandboxTier::None,
            fallback_parent_mode: Some(SessionMode::Default),
        };
        let mut diff_slot = base.clone();
        diff_slot.account_slot_id = Some("slot_b".to_string());
        assert_ne!(base, diff_slot);

        let mut diff_env = base.clone();
        diff_env.account_env = sorted_env_pairs(&env_b);
        assert_ne!(base, diff_env);
    }
}
