use std::collections::{HashMap, HashSet};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use chrono::Utc;
use orbit_protocol::{ProviderKind, ReasoningEffort, SessionMode, SideQuestionContextStrategy};
use orbit_providers::side_session::{
    SharedCodexSideServer, SideReadOnlyPolicy, WarmSideLaunchConfig, WarmSideSessionHandle,
    spawn_warm_side_session,
};
use orbit_store::SIDE_QUESTION_RETENTION_MS;
use serde_json::json;
use tokio::sync::Mutex as AsyncMutex;
use tracing::debug;
use uuid::Uuid;

use super::{
    CodexSidePoolKey, ResolvedSideTarget, SideSessionManager, WarmPoolEntry, WarmSideResult,
    WarmWorkerKey, normalize_account_slot_id, sorted_env_pairs,
};

const MAX_WARM_SIDE_SESSIONS: usize = 6;
const IDLE_PREWARMED_TTL: Duration = Duration::from_secs(120);
const IDLE_ACTIVE_TTL: Duration = Duration::from_secs(600);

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

impl SideSessionManager {
    /// Listen for account login/logout/default-switch/failover broadcasts and promptly evict
    /// affected warm `/btw` workers & pooled Codex side servers so credentials never go stale.
    pub(super) fn spawn_account_invalidation_listener(self: &Arc<Self>) {
        use crate::manager::DaemonBroadcast;
        use tokio::sync::broadcast::error::RecvError;

        let mut rx = self.orchestrator.broadcast_tx.subscribe();
        // The manager owns the broadcaster through the orchestrator. Holding an Arc
        // across recv would keep the sender alive even after the daemon shuts down.
        let manager = Arc::downgrade(self);
        tokio::spawn(async move {
            loop {
                let provider = match rx.recv().await {
                    Ok(DaemonBroadcast::AccountSlotsUpdated) | Err(RecvError::Lagged(_)) => None,
                    Ok(DaemonBroadcast::ConversationFailoverUpdated(state)) => Some(state.provider),
                    Ok(_) if manager.strong_count() != 0 => continue,
                    Ok(_) | Err(RecvError::Closed) => break,
                };
                let Some(mgr) = manager.upgrade() else {
                    break;
                };
                mgr.invalidate_account_workers(provider, None).await;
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

    pub(super) fn spawn_idle_reaper(manager: std::sync::Weak<Self>) {
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(30));
            interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            let mut tick_count = 0u64;
            loop {
                interval.tick().await;
                let Some(mgr) = manager.upgrade() else {
                    break;
                };
                // Prune expired (>7d) persisted side threads on the first sweep after boot and
                // once per hour thereafter (every 120 × 30s ticks) instead of issuing an idle
                // SQLite write transaction every 30 seconds.
                let prune_db = tick_count.is_multiple_of(120);
                tick_count = tick_count.wrapping_add(1);
                mgr.reap_idle_workers(prune_db).await;
            }
        });
    }

    async fn reap_idle_workers(&self, prune_expired_db_rows: bool) {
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

        if prune_expired_db_rows {
            // Best-effort prune of expired (>7d) persisted side threads outside timeline_events.
            let cutoff = Utc::now().timestamp_millis() - SIDE_QUESTION_RETENTION_MS;
            let store = Arc::clone(&self.store);
            let _ = tokio::task::spawn_blocking(move || {
                let _ = store.prune_expired_side_question_threads(cutoff);
            })
            .await;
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
        let fresh =
            Arc::new(SharedCodexSideServer::spawn_with_env(executable, cwd, _account_env).await?);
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

    pub(super) async fn get_or_spawn_worker(
        &self,
        target: &ResolvedSideTarget,
        force_fresh: bool,
    ) -> Result<(Arc<WarmSideSessionHandle>, Arc<AsyncMutex<()>>, u64, bool), String> {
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
                    return Ok((
                        Arc::clone(&entry.handle),
                        Arc::clone(&entry.turn_lock),
                        entry.synced_parent_seq,
                        true,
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
                active_account_slot_dir: target.account_slot_dir.clone(),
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
            env: target.account_env.clone(),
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

        Ok((handle, turn_lock, synced_seq, false))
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
        let (handle, _, synced_seq, _) = self.get_or_spawn_worker(&target, false).await?;
        Ok(WarmSideResult {
            scope_key: target.scope_key,
            strategy: handle.meta.strategy,
            synced_parent_seq: synced_seq,
            warm: handle.is_alive(),
        })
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

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn background_tasks_release_manager_when_its_owner_drops() {
        use crate::keep_awake::KeepAwakeManager;
        use crate::manager::AgentOrchestrator;
        use crate::workspace_runtime::WorkspaceScriptRegistry;
        use tokio::sync::RwLock;

        let dir = tempfile::tempdir().expect("home");
        let home = dir.path().to_path_buf();
        let store = Arc::new(orbit_store::OrbitStore::open_in_memory().expect("store"));
        let port = Arc::new(RwLock::new(0));
        let config = Arc::new(RwLock::new(orbit_protocol::OrchestrationConfig::default()));
        let orchestrator = AgentOrchestrator::new(
            home.clone(),
            "host-test".into(),
            "test".into(),
            port.clone(),
            config.clone(),
            store.clone(),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(home.clone()),
        )
        .await;
        let manager =
            SideSessionManager::new(home, store, orchestrator, port, Default::default(), config);
        let weak = Arc::downgrade(&manager);
        drop(manager);
        assert!(
            weak.upgrade().is_none(),
            "background task retained its manager"
        );
    }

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
