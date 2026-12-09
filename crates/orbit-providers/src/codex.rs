//! Native Rust driver for OpenAI Codex (`codex app-server` JSON-RPC 2.0 + `~/.codex/auth.json` Wham Usage).

use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex as StdMutex, OnceLock};
use std::time::Duration;

use chrono::{TimeZone, Utc};
use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus, ProviderKind,
    ProviderModelCatalog, ProviderModelSpec, ProviderQuotaSnapshot, ProviderSubagentDescriptor,
    ProviderSubagentStatus, QuestionItem, QuotaWindow, ReasoningEffort, SessionMode,
    ThinkingOptionSpec, TimelinePayload, ToolCallDetail, ToolCallStatus,
};
use orbit_shim::{ShimFrame, ShimMode, ShimSpawnSpec, spawn_detached_shim};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{Mutex as AsyncMutex, mpsc};

use crate::attachments::build_codex_input_items_async;
use crate::driver::{
    DeferredPromptPriority, DriverCommand, DriverEvent, PromptOrigin, ProviderSessionHandle,
    QueuedDriverPrompt, SessionLaunchConfig, emit_dropped_queued_prompts, emit_prompt_delivery,
    emit_shim_frame_boundary, emit_turn_activated,
    hydrate_persisted_deferred_prompts_with_settlement,
};

/// Resolve effective `CODEX_HOME` directory from process environment or `$HOME/.codex`.
fn resolve_default_codex_home() -> PathBuf {
    std::env::var_os("CODEX_HOME")
        .filter(|h| !h.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            std::env::var_os("HOME")
                .filter(|h| !h.is_empty())
                .or_else(|| std::env::var_os("USERPROFILE").filter(|h| !h.is_empty()))
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from("."))
                .join(".codex")
        })
}

/// Canonicalize existing ancestors of `path` and replay remaining normal components so
/// `CODEX_HOME` locks map to the exact same mutex before and after first directory creation.
fn canonicalize_codex_home_key(path: &Path) -> PathBuf {
    use std::path::Component;
    if let Ok(real) = std::fs::canonicalize(path) {
        return real;
    }
    let abs = if path.is_absolute() {
        path.to_path_buf()
    } else if let Ok(cwd) = std::env::current_dir() {
        cwd.join(path)
    } else {
        path.to_path_buf()
    };
    let mut normalized = Vec::<std::ffi::OsString>::new();
    let mut root_prefix = Vec::<Component<'_>>::new();
    for comp in abs.components() {
        match comp {
            Component::Prefix(_) | Component::RootDir => root_prefix.push(comp),
            Component::CurDir => {}
            Component::ParentDir => {
                normalized.pop();
            }
            Component::Normal(s) => normalized.push(s.to_os_string()),
        }
    }
    let mut clean = PathBuf::new();
    for c in root_prefix {
        clean.push(c.as_os_str());
    }
    for s in &normalized {
        clean.push(s);
    }

    let mut cur = clean.as_path();
    let mut tail = Vec::new();
    while !cur.as_os_str().is_empty() {
        if let Ok(mut real_ancestor) = std::fs::canonicalize(cur) {
            for seg in tail.into_iter().rev() {
                real_ancestor.push(seg);
            }
            return real_ancestor;
        }
        if let Some(name) = cur.file_name() {
            tail.push(name.to_os_string());
        }
        cur = match cur.parent() {
            Some(p) if p != cur => p,
            _ => break,
        };
    }
    clean
}

/// Bucket `codex app-server` startup locks by canonical `CODEX_HOME` directory so
/// separate account slots (`slot_1`, `slot_2`, `slot_3`) never block each other.
fn codex_startup_mutex_for(codex_home: &Path) -> Arc<AsyncMutex<()>> {
    static LOCKS: OnceLock<StdMutex<HashMap<PathBuf, Arc<AsyncMutex<()>>>>> = OnceLock::new();
    let key = canonicalize_codex_home_key(codex_home);
    let registry = LOCKS.get_or_init(|| StdMutex::new(HashMap::new()));
    let mut guard = registry.lock().unwrap_or_else(|p| p.into_inner());
    Arc::clone(
        guard
            .entry(key)
            .or_insert_with(|| Arc::new(AsyncMutex::new(()))),
    )
}

fn build_codex_launch_args(fast_mode: bool, mode: &SessionMode) -> Vec<String> {
    let mut args = vec!["app-server".to_string()];
    if fast_mode {
        args.push("-c".to_string());
        args.push("service_tier=\"fast\"".to_string());
    }
    if matches!(mode, SessionMode::FullAccess) {
        args.push("-c".to_string());
        args.push("approval_policy=\"never\"".to_string());
        args.push("-c".to_string());
        args.push("sandbox_mode=\"danger-full-access\"".to_string());
    }
    args
}

fn build_codex_thread_start_params(
    cfg: &SessionLaunchConfig,
    approval_policy: &str,
    start_sandbox: &str,
    inner_config: &serde_json::Map<String, Value>,
) -> Value {
    let mut params = json!({
        "cwd": cfg.cwd.to_string_lossy(),
        "approvalPolicy": approval_policy,
        "sandbox": start_sandbox,
        "approvalsReviewer": "user",
        "ephemeral": false
    });
    if let Some(ref m) = cfg.model {
        params["model"] = Value::String(m.clone());
    }
    if cfg.fast_mode {
        params["serviceTier"] = Value::String("fast".to_string());
    }
    if !inner_config.is_empty() {
        params["config"] = Value::Object(inner_config.clone());
    }
    params
}

fn build_codex_thread_resume_params(
    tid: &str,
    model: Option<&str>,
    fast_mode: bool,
    approval_policy: &str,
    start_sandbox: &str,
    inner_config: &serde_json::Map<String, Value>,
) -> Value {
    let mut params = json!({
        "threadId": tid,
        "excludeTurns": true,
        "approvalPolicy": approval_policy,
        "sandbox": start_sandbox,
        "approvalsReviewer": "user"
    });
    if let Some(m) = model.map(str::trim).filter(|s| !s.is_empty()) {
        params["model"] = Value::String(m.to_string());
    }
    if fast_mode {
        params["serviceTier"] = Value::String("fast".to_string());
    }
    if !inner_config.is_empty() {
        params["config"] = Value::Object(inner_config.clone());
    }
    params
}

#[allow(clippy::too_many_arguments)]
fn build_codex_turn_start_params(
    cfg: &SessionLaunchConfig,
    thread_id: &str,
    mode: &SessionMode,
    explicit_default_collaboration_mode: bool,
    resolved_model: &Option<String>,
    current_effort: Option<ReasoningEffort>,
    fast_mode: bool,
    service_tier_explicitly_controlled: bool,
    input_items: Value,
) -> Value {
    let strict_tool_gating = cfg
        .extra_env
        .get("ORBIT_STRICT_TOOL_GATING")
        .is_some_and(|v| v == "1");
    let (pol, sandbox_policy) = codex_turn_policies(mode, &cfg.extra_dirs, strict_tool_gating);
    let mut params = json!({
        "threadId": thread_id,
        "input": input_items,
        "cwd": cfg.cwd.to_string_lossy(),
        "approvalPolicy": pol,
        "approvalsReviewer": "user",
        "sandboxPolicy": sandbox_policy
    });
    let clean_model = resolved_model
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let eff_str = current_effort.map(|eff| match eff {
        ReasoningEffort::Off => "none",
        ReasoningEffort::Low => "low",
        ReasoningEffort::Medium => "medium",
        ReasoningEffort::High => "high",
        ReasoningEffort::Xhigh => "xhigh",
        ReasoningEffort::Max => "max",
        ReasoningEffort::Ultra => "ultra",
    });
    if let Some(m) = clean_model {
        params["model"] = Value::String(m.to_string());
    }
    if let Some(s) = eff_str {
        params["effort"] = Value::String(s.to_string());
    }
    if fast_mode {
        params["serviceTier"] = Value::String("fast".to_string());
    } else if service_tier_explicitly_controlled {
        // Codex app-server uses three-state `Option<Option<ServiceTier>>`:
        // explicit `null` clears `-c service_tier="fast"` / thread / user config.
        params["serviceTier"] = Value::Null;
    }
    // Codex app-server schema requires `CollaborationMode.settings.model` to be a non-empty string.
    // In Plan mode, emit `collaborationMode: "plan"`. When exiting Plan mode into Default/build,
    // explicitly emit `collaborationMode: "default"` so Codex does not inherit Plan mode from the
    // previous turn on the thread.
    if let Some(m) = clean_model
        && (matches!(mode, SessionMode::Plan) || explicit_default_collaboration_mode)
    {
        let mut settings = serde_json::Map::new();
        settings.insert("model".to_string(), Value::String(m.to_string()));
        if let Some(s) = eff_str {
            settings.insert("reasoning_effort".to_string(), Value::String(s.to_string()));
        }
        let collab_mode = if matches!(mode, SessionMode::Plan) {
            "plan"
        } else {
            "default"
        };
        params["collaborationMode"] = json!({
            "mode": collab_mode,
            "settings": Value::Object(settings)
        });
    }
    params
}

pub async fn spawn_codex_session(
    cfg: SessionLaunchConfig,
) -> Result<ProviderSessionHandle, String> {
    let reattached = crate::driver::try_reattach_surviving_shim(&cfg).await?;

    let (shim, is_reattached) = if let Some(existing) = reattached {
        (existing, true)
    } else {
        let effective_codex_home = cfg
            .extra_env
            .get("CODEX_HOME")
            .filter(|s| !s.trim().is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(resolve_default_codex_home);
        let startup_mutex = codex_startup_mutex_for(&effective_codex_home);
        let startup_guard = startup_mutex.lock().await;

        let mut env = cfg.extra_env.clone();
        env.insert("NO_COLOR".into(), "1".into());
        crate::shell_snapshot::merge_cached_shell_env_into_map(&mut env);

        let spec = ShimSpawnSpec {
            sandbox: cfg.sandbox.clone(),
            egress_proxy_url: None,
            shim_id: format!("codex_{}", cfg.agent_id),
            mode: ShimMode::Stdio,
            program: cfg.executable.to_string_lossy().to_string(),
            args: build_codex_launch_args(cfg.fast_mode, &cfg.mode),
            cwd: cfg.cwd.clone(),
            env,
            cleanup_paths: Vec::new(),
        };

        let mut fresh = spawn_detached_shim(&cfg.orbit_exe, &cfg.shim_socket, &spec)
            .await
            .map_err(|e| format!("failed to spawn codex shim: {e}"))?;

        // 1. Handshake: `initialize` -> `initialized` while holding startup lock.
        // N37-02: Reserve `initialize` (id=1 -> watermark=2) in `shim_rpc_id_watermarks` BEFORE
        // writing any bytes to `shim.stdin` so ALL outbound client JSON-RPC IDs are zero-exception
        // watermark-gated.
        let mut init_rpc_registry =
            crate::driver::SessionRpcRegistry::from_session_config(&cfg, &fresh, false);
        let mut init_next_id = 1_i64;
        let init_req_id = match init_rpc_registry.reserve_rpc_id(&mut init_next_id).await {
            Ok(allocated) => allocated.max(1) as u64,
            Err(err) => {
                let _ = fresh.kill().await;
                return Err(format!("Codex initialize failed to reserve RPC ID: {err}"));
            }
        };
        let init_req = json!({
            "id": init_req_id,
            "method": "initialize",
            "params": {
                "clientInfo": {
                    "name": "codex_app_server_daemon",
                    "title": "Orbit Codex Driver",
                    "version": env!("CARGO_PKG_VERSION")
                },
                "capabilities": {
                    "experimentalApi": true,
                    "mcpServerOpenaiFormElicitation": true
                }
            }
        })
        .to_string();

        if let Err(e) = fresh.write_stdin_line(init_req).await {
            let _ = fresh.kill().await;
            return Err(format!("codex write initialize failed: {e}"));
        }

        if let Err(e) = wait_codex_id_response(&mut fresh, init_req_id, &cfg.shim_seq_tracker).await
        {
            let _ = fresh.kill().await;
            return Err(e);
        }

        let initialized_notif = json!({
            "method": "initialized",
            "params": {}
        })
        .to_string();
        if let Err(e) = fresh.write_stdin_line(initialized_notif).await {
            let _ = fresh.kill().await;
            return Err(format!("codex write initialized failed: {e}"));
        }

        drop(startup_guard);
        (fresh, false)
    };

    let (cmd_tx, cmd_rx) = mpsc::channel::<DriverCommand>(64);
    let (evt_tx, evt_rx) = mpsc::channel::<DriverEvent>(256);
    let (ready_tx, ready_rx) = tokio::sync::watch::channel(crate::driver::DriverReadiness::Booting);
    let evt_tx_handle = evt_tx.downgrade();
    let shim_instance_id = shim.shim_instance_id().map(ToOwned::to_owned);
    let exit_ledger_path = shim.exit_ledger_path().map(ToOwned::to_owned);

    tokio::spawn(Box::pin(run_codex_actor_with_readiness(
        cfg,
        shim,
        is_reattached,
        cmd_rx,
        evt_tx,
        Some(ready_tx),
    )));

    Ok(ProviderSessionHandle {
        cmd_tx,
        evt_tx: evt_tx_handle,
        evt_rx,
        ready_rx: Some(ready_rx),
        reattached_existing_shim: is_reattached,
        shim_instance_id,
        exit_ledger_path,
    })
}

#[derive(Debug, Clone)]
enum PendingCodexApprovalKind {
    Standard,
    PermissionsGrant { permissions: Value },
    LegacyReview,
}

impl PendingCodexApprovalKind {
    fn from_routing(route: &Value) -> Self {
        match route.get("kind").and_then(Value::as_str) {
            Some("permissions_grant") => Self::PermissionsGrant {
                permissions: route
                    .get("permissions")
                    .cloned()
                    .unwrap_or_else(|| json!({})),
            },
            Some("legacy_review") => Self::LegacyReview,
            _ => Self::Standard,
        }
    }

    fn response_result(&self, decision: &str) -> Value {
        match self {
            Self::Standard => {
                let wire_dec = match decision {
                    "allow" | "allow_always" => "accept",
                    _ => "decline",
                };
                json!({ "decision": wire_dec })
            }
            Self::PermissionsGrant { permissions } => match decision {
                "allow_always" => json!({ "permissions": permissions, "scope": "session" }),
                "allow" => json!({ "permissions": permissions, "scope": "turn" }),
                _ => json!({ "permissions": {}, "scope": "turn" }),
            },
            Self::LegacyReview => {
                let wire_dec = match decision {
                    "allow_always" => "approved_for_session",
                    "allow" => "approved",
                    _ => "abort",
                };
                json!({ "decision": wire_dec })
            }
        }
    }
}

struct PendingCodexApproval {
    rpc_id: Value,
    source_shim_seq: u64,
    kind: PendingCodexApprovalKind,
}

struct PendingCodexQuestion {
    rpc_id: Value,
    question_ids: Vec<String>,
}

#[derive(Debug, Clone)]
enum PendingCodexFallbackSettlement {
    Idle,
    Error(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CodexNotificationOutcome {
    Continue,
    TurnCompleted,
    ThreadClosed,
}

#[derive(Debug, Default)]
struct CodexCollabSubagentTracker {
    item_to_subagents: HashMap<String, Vec<String>>,
    running_subagents: HashMap<String, ProviderSubagentDescriptor>,
}

impl CodexCollabSubagentTracker {
    fn record_upsert(&mut self, item_id: &str, desc: &ProviderSubagentDescriptor) {
        let entry = self
            .item_to_subagents
            .entry(item_id.to_string())
            .or_default();
        if !entry.iter().any(|id| id == &desc.subagent_id) {
            entry.push(desc.subagent_id.clone());
        }
        if desc.status == ProviderSubagentStatus::Running {
            self.running_subagents
                .insert(desc.subagent_id.clone(), desc.clone());
        } else {
            self.running_subagents.remove(&desc.subagent_id);
        }
    }

    async fn settle_orphaned_placeholders(
        &mut self,
        item_id: &str,
        resolved_ids: &[String],
        terminal: ProviderSubagentStatus,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) {
        let Some(prev_ids) = self.item_to_subagents.remove(item_id) else {
            return;
        };
        let now = Utc::now();
        for prev_id in prev_ids {
            if resolved_ids.iter().any(|id| id == &prev_id) {
                continue;
            }
            if let Some(mut desc) = self.running_subagents.remove(&prev_id) {
                desc.status = terminal;
                desc.updated_at = now;
                let _ = evt_tx.send(DriverEvent::ProviderSubagentUpsert(desc)).await;
            }
        }
    }

    async fn settle_all_running(
        &mut self,
        terminal: ProviderSubagentStatus,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) {
        self.item_to_subagents.clear();
        if self.running_subagents.is_empty() {
            return;
        }
        let now = Utc::now();
        let drained: Vec<ProviderSubagentDescriptor> =
            self.running_subagents.drain().map(|(_, v)| v).collect();
        for mut desc in drained {
            desc.status = terminal;
            desc.updated_at = now;
            let _ = evt_tx.send(DriverEvent::ProviderSubagentUpsert(desc)).await;
        }
    }
}

fn codex_fallback_settlement_grace() -> Duration {
    #[cfg(test)]
    {
        Duration::from_millis(80)
    }
    #[cfg(not(test))]
    {
        Duration::from_secs(2)
    }
}

fn codex_rpc_id_key(rpc_id: &Value) -> String {
    if let Some(s) = rpc_id.as_str() {
        s.to_string()
    } else if let Some(u) = rpc_id.as_u64() {
        u.to_string()
    } else if let Some(i) = rpc_id.as_i64() {
        i.to_string()
    } else {
        rpc_id.to_string()
    }
}

fn codex_notification_matches_thread(params: &Value, expected_thread_id: &str) -> bool {
    if expected_thread_id.is_empty() || expected_thread_id == "unknown" {
        return true;
    }
    let Some(notif_tid) = params
        .get("threadId")
        .or_else(|| params.get("thread_id"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    else {
        return true;
    };
    notif_tid == expected_thread_id
}

fn map_codex_collab_agent_status(raw: &str) -> ProviderSubagentStatus {
    match raw {
        "pendingInit" | "running" => ProviderSubagentStatus::Running,
        "completed" => ProviderSubagentStatus::Completed,
        "errored" | "failed" => ProviderSubagentStatus::Failed,
        "interrupted" | "shutdown" | "notFound" | "canceled" | "cancelled" => {
            ProviderSubagentStatus::Canceled
        }
        _ => ProviderSubagentStatus::Completed,
    }
}

/// Preserves an actively running foreground turn while cold-reattach replays unconfirmed frames
/// from an earlier settled historical turn (R20-04).
struct SuspendedCodexLiveTurn {
    client_turn_id: String,
    native_turn_id: Option<String>,
    message_ids: Vec<String>,
    msg_accum: HashMap<String, String>,
    thought_accum: HashMap<String, String>,
    reattach_guard: crate::driver::ReattachSegmentGuard,
    deferred_open_segments: crate::driver::DeferredOpenSegments,
}

/// Restores open (`streaming == true`) assistant message accumulators & segment provenance for a
/// Codex turn entered during cold-reattach replay (R21-01 / R22-02), matching ACP & Pi.
fn hydrate_codex_turn_open_segments(
    msg_accum: &mut HashMap<String, String>,
    reattach_guard: &mut crate::driver::ReattachSegmentGuard,
    deferred_open_segments: &mut crate::driver::DeferredOpenSegments,
    turn_id: &str,
    boot_seq: u64,
    historical_open_segments: &mut HashMap<String, Vec<crate::driver::PersistedOpenSegment>>,
) {
    msg_accum.clear();
    reattach_guard.clear();
    deferred_open_segments.clear();
    let Some(open_segs) = historical_open_segments.remove(turn_id) else {
        return;
    };
    for seg in open_segs {
        if seg.item_id.is_empty() {
            continue;
        }
        if seg.covered_through_shim_seq > 0 {
            reattach_guard.insert_provenance(
                seg.item_id.clone(),
                crate::driver::OpenSegmentReattachProvenance {
                    covered_through_shim_seq: seg.covered_through_shim_seq,
                    first_source_shim_seq: seg.effective_first_seq(),
                    has_legacy_unsequenced: false,
                    ambiguous_ring_evicted_legacy: false,
                },
            );
        }
        if seg.effective_first_seq() > boot_seq {
            deferred_open_segments.insert(seg.item_id, seg.text);
            continue;
        }
        msg_accum.insert(seg.item_id, seg.text);
    }
}

#[cfg(test)]
async fn run_codex_actor(
    cfg: SessionLaunchConfig,
    shim: orbit_shim::ShimClient,
    is_reattached: bool,
    cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
) {
    Box::pin(run_codex_actor_with_readiness(
        cfg,
        shim,
        is_reattached,
        cmd_rx,
        evt_tx,
        None,
    ))
    .await;
}

async fn run_codex_actor_with_readiness(
    mut cfg: SessionLaunchConfig,
    mut shim: orbit_shim::ShimClient,
    is_reattached: bool,
    mut cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
    ready_tx: Option<tokio::sync::watch::Sender<crate::driver::DriverReadiness>>,
) {
    let mut rpc_registry =
        crate::driver::SessionRpcRegistry::from_session_config(&cfg, &shim, is_reattached);
    let (eff_sgen, _) = crate::driver::effective_shim_identity(&cfg, &shim, is_reattached);
    cfg.persisted_reattach_state.shim_generation_id = eff_sgen;
    let mut next_id: u64 = rpc_registry
        .initial_next_rpc_id(is_reattached, 1000, 2)
        .max(2) as u64;
    let mut mode = cfg.mode.clone();

    let mut inject_handoff_on_next_prompt = false;
    let mut pending_handoff_context = cfg.fallback_handoff_context.clone();

    let strict_tool_gating = cfg
        .extra_env
        .get("ORBIT_STRICT_TOOL_GATING")
        .is_some_and(|v| v == "1");

    let (thread_id, mut resolved_model) = if is_reattached
        && let Some(ref tid) = cfg.resume_session_id
    {
        (tid.clone(), cfg.model.clone())
    } else {
        // Start or resume thread (injecting Orbit MCP server into `config.mcp_servers`)
        let (approval_policy, start_sandbox) = codex_thread_mode_strings(&mode, strict_tool_gating);
        let mut next_i64 = next_id as i64;
        let thread_req_id = match rpc_registry.reserve_rpc_id(&mut next_i64).await {
            Ok(allocated) => {
                next_id = next_i64.max(1) as u64;
                allocated.max(1) as u64
            }
            Err(err) => {
                let _ = evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                        message: format!("Codex thread start failed to reserve RPC ID: {err}"),
                        recoverable: false,
                    }))
                    .await;
                if !is_reattached {
                    let _ = shim.kill().await;
                }
                return;
            }
        };

        let mut inner_config = serde_json::Map::new();
        if let Some(ref mcp) = cfg.mcp_spec {
            inner_config.insert(
                "mcp_servers".into(),
                json!({
                    mcp.server_name.clone(): {
                        "url": mcp.http_url,
                        "http_headers": {
                            "Authorization": format!("Bearer {}", mcp.bearer_token)
                        },
                        "tool_timeout_sec": 120
                    }
                }),
            );
        }
        if let Some(ref sys_append) = cfg.system_prompt_append
            && !sys_append.trim().is_empty()
        {
            inner_config.insert(
                "developer_instructions".into(),
                Value::String(sys_append.clone()),
            );
        }

        enum CodexThreadOpenMode<'a> {
            Start,
            Resume(&'a str),
            Fork(&'a str),
        }

        let build_open_msg = |req_id: u64, open_mode: CodexThreadOpenMode<'_>| match open_mode {
            CodexThreadOpenMode::Fork(tid) => {
                let mut params = json!({
                    "threadId": tid,
                    "cwd": cfg.cwd.to_string_lossy(),
                    "approvalPolicy": approval_policy,
                    "sandbox": start_sandbox,
                    "approvalsReviewer": "user",
                    "ephemeral": false
                });
                if let Some(ref m) = cfg.model {
                    params["model"] = Value::String(m.clone());
                }
                if cfg.fast_mode {
                    params["serviceTier"] = Value::String("fast".to_string());
                }
                if !inner_config.is_empty() {
                    params["config"] = Value::Object(inner_config.clone());
                }
                json!({
                    "id": req_id,
                    "method": "thread/fork",
                    "params": params
                })
            }
            CodexThreadOpenMode::Resume(tid) => {
                let params = build_codex_thread_resume_params(
                    tid,
                    cfg.model.as_deref(),
                    cfg.fast_mode,
                    approval_policy,
                    start_sandbox,
                    &inner_config,
                );
                json!({
                    "id": req_id,
                    "method": "thread/resume",
                    "params": params
                })
            }
            CodexThreadOpenMode::Start => {
                let params = build_codex_thread_start_params(
                    &cfg,
                    approval_policy,
                    start_sandbox,
                    &inner_config,
                );
                json!({
                    "id": req_id,
                    "method": "thread/start",
                    "params": params
                })
            }
        };

        let initial_open = if let Some(ref fork_tid) = cfg.fork_from_session_id {
            CodexThreadOpenMode::Fork(fork_tid.as_str())
        } else if let Some(ref resume_tid) = cfg.resume_session_id {
            CodexThreadOpenMode::Resume(resume_tid.as_str())
        } else {
            CodexThreadOpenMode::Start
        };

        let start_msg = build_open_msg(thread_req_id, initial_open);
        if let Err(err) = shim.write_stdin_line(start_msg.to_string()).await {
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Error {
                    message: format!("Codex thread start failed to write stdin: {err}"),
                    recoverable: false,
                }))
                .await;
            if !is_reattached {
                let _ = shim.kill().await;
            }
            return;
        }

        let thread_res = match wait_codex_id_response(
            &mut shim,
            thread_req_id,
            &cfg.shim_seq_tracker,
        )
        .await
        {
            Ok(v)
                if cfg.fork_from_session_id.is_none()
                    || v.pointer("/thread/id")
                        .and_then(|x| x.as_str())
                        .is_some_and(|tid| {
                            !tid.is_empty() && cfg.fork_from_session_id.as_deref() != Some(tid)
                        }) =>
            {
                if cfg.fork_from_session_id.is_none()
                    && cfg.resume_session_id.is_none()
                    && cfg.fallback_handoff_context.is_some()
                {
                    inject_handoff_on_next_prompt = true;
                }
                v
            }
            first_outcome
                if cfg.fork_from_session_id.is_some() || cfg.resume_session_id.is_some() =>
            {
                let first_err = match first_outcome {
                    Err(e) => e,
                    Ok(_) => "upstream thread/fork did not return a distinct thread id".to_string(),
                };
                let is_fork = cfg.fork_from_session_id.is_some();
                if is_fork && cfg.native_fork_only {
                    tracing::warn!(
                        agent_id = %cfg.agent_id,
                        error = %first_err,
                        "Codex native thread/fork unavailable during eager fork; deferring fresh session until first prompt"
                    );
                    let _ = shim.kill().await;
                    return;
                }
                let mut next_i64 = next_id as i64;
                let fallback_id = match rpc_registry.reserve_rpc_id(&mut next_i64).await {
                    Ok(allocated) => {
                        next_id = next_i64.max(1) as u64;
                        allocated.max(1) as u64
                    }
                    Err(err) => {
                        let op_label = if is_fork { "fork" } else { "resume" };
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                message: format!(
                                    "Codex thread {op_label} failed ({first_err}); fallback thread start failed to reserve RPC ID: {err}"
                                ),
                                recoverable: false,
                            }))
                            .await;
                        if !is_reattached {
                            let _ = shim.kill().await;
                        }
                        return;
                    }
                };
                let fallback_msg = build_open_msg(fallback_id, CodexThreadOpenMode::Start);
                if let Err(err) = shim.write_stdin_line(fallback_msg.to_string()).await {
                    let op_label = if is_fork { "fork" } else { "resume" };
                    let _ = evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Error {
                            message: format!(
                                "Codex thread {op_label} failed ({first_err}); fallback thread start failed to write stdin: {err}"
                            ),
                            recoverable: false,
                        }))
                        .await;
                    if !is_reattached {
                        let _ = shim.kill().await;
                    }
                    return;
                }
                match wait_codex_id_response(&mut shim, fallback_id, &cfg.shim_seq_tracker).await {
                    Ok(v) => {
                        inject_handoff_on_next_prompt = true;
                        let old_short: String = cfg
                            .fork_from_session_id
                            .as_deref()
                            .or(cfg.resume_session_id.as_deref())
                            .unwrap_or_default()
                            .chars()
                            .take(8)
                            .collect();
                        let notice_msg = if is_fork {
                            format!(
                                "Native Codex thread fork ({old_short}…) fell back to a fresh session with conversation context restored."
                            )
                        } else {
                            format!(
                                "Previous Codex session ({old_short}…) could not be resumed ({first_err}); started a fresh session with recent conversation context restored."
                            )
                        };
                        let _ = evt_tx
                            .send(DriverEvent::Notice {
                                level: "info".into(),
                                message: notice_msg,
                            })
                            .await;
                        v
                    }
                    Err(e) => {
                        let op_label = if is_fork { "fork" } else { "resume" };
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                message: format!(
                                    "Codex thread {op_label} failed ({first_err}); fresh thread start also failed: {e}"
                                ),
                                recoverable: false,
                            }))
                            .await;
                        if !is_reattached {
                            let _ = shim.kill().await;
                        }
                        return;
                    }
                }
            }
            Err(e) => {
                let _ = evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                        message: format!("Codex thread start failed: {e}"),
                        recoverable: false,
                    }))
                    .await;
                if !is_reattached {
                    let _ = shim.kill().await;
                }
                return;
            }
            Ok(v) => v,
        };

        let tid = thread_res
            .pointer("/thread/id")
            .and_then(|v| v.as_str())
            .or(
                if inject_handoff_on_next_prompt || cfg.fork_from_session_id.is_some() {
                    None
                } else {
                    cfg.resume_session_id.as_deref()
                },
            )
            .unwrap_or("unknown")
            .to_string();
        let requested_model = cfg
            .model
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        let model = requested_model.or_else(|| {
            thread_res
                .get("model")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
        });
        (tid, model)
    };
    let mut current_effort = cfg.effort;
    let mut current_fast_mode = cfg.fast_mode;
    let mut service_tier_explicitly_controlled = cfg.fast_mode;

    let _ = evt_tx
        .send(DriverEvent::SessionInitialized {
            persistence_ref: thread_id.clone(),
            model: if is_reattached {
                None
            } else {
                resolved_model.clone()
            },
        })
        .await;
    if !is_reattached || cfg.persisted_initializing {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
    }

    let mut native_turn_id: Option<String> = None;
    let mut client_turn_id: Option<String> = if is_reattached {
        cfg.persisted_active_turn_id.clone()
    } else {
        None
    };
    let mut msg_accum: HashMap<String, String> = HashMap::new();
    let mut thought_accum: HashMap<String, String> = HashMap::new();
    let mut reattach_guard = crate::driver::ReattachSegmentGuard::default();
    let mut deferred_open_segments = crate::driver::DeferredOpenSegments::default();
    if is_reattached {
        let reattach_boot_seq = crate::driver::resolve_reattach_replay_bounds(
            is_reattached,
            cfg.shim_after_seq,
            cfg.shim_seq_tracker.load(Ordering::Relaxed),
            shim.attach_ack_seq().unwrap_or(0),
        )
        .0;
        for (mid, text) in &cfg.persisted_open_assistant_segments {
            if !mid.is_empty() {
                let prov = cfg
                    .persisted_reattach_state
                    .open_segment_provenance
                    .get(mid);
                let is_ambig = prov.is_some_and(|p| p.ambiguous_ring_evicted_legacy);
                let first_seq = prov.map(|p| p.effective_first_seq()).unwrap_or(0);
                if !is_ambig && first_seq > reattach_boot_seq {
                    deferred_open_segments.insert(mid.clone(), text.clone());
                    continue;
                }
                if !is_ambig {
                    msg_accum.insert(mid.clone(), text.clone());
                }
            }
        }
        reattach_guard = crate::driver::ReattachSegmentGuard::new(
            &cfg.persisted_reattach_state.open_segment_provenance,
        );
    }
    let mut historical_open_segments: HashMap<String, Vec<crate::driver::PersistedOpenSegment>> =
        cfg.persisted_reattach_state
            .persisted_historical_open_segments
            .clone();
    let mut tool_detail_cache: crate::driver::ToolCallCache<ToolCallDetail> =
        crate::driver::ToolCallCache::default();
    let mut pending_proposed_plan: Option<String> = None;
    let mut pending_synthetic_plan_gate: Option<String> = None;
    let mut had_plan_collaboration_mode = matches!(mode, SessionMode::Plan);
    let mut pending_approvals: HashMap<String, PendingCodexApproval> = HashMap::new();
    let mut pending_questions: HashMap<String, PendingCodexQuestion> = HashMap::new();
    let mut pending_gate_order: VecDeque<String> = VecDeque::new();
    let mut resolved_perms = crate::driver::ResolvedPermissionTracker::default();
    if is_reattached {
        for p in &cfg.persisted_reattach_state.persisted_pending_permissions {
            if p.resolved {
                resolved_perms.record(
                    p.provider_rpc_id_json.clone(),
                    p.source_shim_seq,
                    p.request_id.clone(),
                );
                continue;
            }
            let route: Value =
                serde_json::from_str(&p.provider_routing_json).unwrap_or(Value::Null);
            if route
                .get("synthetic_plan")
                .and_then(Value::as_bool)
                .unwrap_or(false)
            {
                pending_synthetic_plan_gate = Some(p.request_id.clone());
                if !pending_gate_order.contains(&p.request_id) {
                    pending_gate_order.push_back(p.request_id.clone());
                }
            } else if let Ok(rpc_id) = serde_json::from_str::<Value>(&p.provider_rpc_id_json)
                && (rpc_id.is_number() || rpc_id.is_string())
            {
                pending_approvals.insert(
                    p.request_id.clone(),
                    PendingCodexApproval {
                        rpc_id,
                        source_shim_seq: p.source_shim_seq,
                        kind: PendingCodexApprovalKind::from_routing(&route),
                    },
                );
                if !pending_gate_order.contains(&p.request_id) {
                    pending_gate_order.push_back(p.request_id.clone());
                }
            }
        }
    }
    let mut pending_human_steers: VecDeque<QueuedDriverPrompt> = VecDeque::new();
    let mut queued_prompts: VecDeque<QueuedDriverPrompt> = VecDeque::new();
    let mut pending_interrupt_replacement: Option<QueuedDriverPrompt> = None;
    let mut active_turn_message_ids: Vec<String> = Vec::new();
    let mut pending_turn_start_rpc_id: Option<u64> = if is_reattached {
        client_turn_id
            .as_deref()
            .and_then(|tid| rpc_registry.prompt_rpc_for_turn(tid))
            .and_then(|k| k.strip_prefix("n:")?.parse::<u64>().ok())
    } else {
        None
    };
    let mut pending_interrupt_on_turn_started = false;
    let mut thread_observed_active_for_turn = is_reattached && client_turn_id.is_some();
    let mut pending_fallback_settlement: Option<(
        tokio::time::Instant,
        PendingCodexFallbackSettlement,
    )> = None;
    let mut collab_subagents = CodexCollabSubagentTracker::default();
    let mut usage_tracker = CodexTurnUsageTracker::default();
    let mut seen_prompt_ids = crate::driver::PromptMessageIdDeduper::default();
    let mut uncertain_prompts = crate::driver::UncertainPromptTracker::default();
    let mut pending_attribution_frames =
        crate::driver::PendingAttributionBuffer::for_session_config(&cfg, &shim, is_reattached);
    if is_reattached {
        for u in &cfg.persisted_reattach_state.in_flight_prompts {
            uncertain_prompts.push(u.clone());
        }
    }
    let ack_latest_seq = if is_reattached {
        shim.attach_ack_seq().unwrap_or(0).max(
            cfg.persisted_reattach_state
                .persisted_attribution_dedup_through_seq,
        )
    } else {
        0
    };
    let (boot_seq, _) = crate::driver::resolve_reattach_replay_bounds(
        is_reattached,
        cfg.shim_after_seq,
        cfg.shim_seq_tracker.load(Ordering::Relaxed),
        ack_latest_seq,
    );
    let mut ready_replay_frames = crate::driver::ReplaySpillQueue::default();
    let mut reattach_merger = match crate::driver::ReattachJournalRingMerger::from_reattach_state(
        is_reattached,
        &cfg.persisted_reattach_state.persisted_attribution_journals,
        boot_seq,
        shim.earliest_buffered_seq(),
        shim.attach_ack_seq().unwrap_or(0),
    ) {
        Ok(m) => m.with_required_frame_digests(
            cfg.persisted_reattach_state.required_frame_digests.clone(),
        ),
        Err(err) => {
            tracing::warn!(
                agent_id = %cfg.agent_id,
                error = %err,
                "Codex persisted attribution journal failed validation at boot (fail-closed)"
            );
            crate::driver::emit_reattach_merge_failure(
                &evt_tx,
                &err,
                &cfg.persisted_reattach_state.shim_generation_id,
                shim.shim_instance_id(),
                boot_seq.saturating_add(1),
            )
            .await;
            let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
            return;
        }
    };
    let mut last_seen_frame_seq = boot_seq;
    let mut active_turn_is_historical_recovery = false;
    let mut suspended_live_turn: Option<SuspendedCodexLiveTurn> = None;
    let effective_earliest_seq = crate::driver::effective_reattach_earliest_seq(
        shim.earliest_buffered_seq(),
        cfg.persisted_reattach_state
            .persisted_attribution_earliest_seq,
    );
    let mut reattach_router = if is_reattached {
        hydrate_persisted_deferred_prompts_with_settlement(
            &cfg.persisted_deferred_prompts,
            shim.dispatched_prompts(),
            &cfg.persisted_reattach_state.extra_dispatched_prompts,
            &cfg.persisted_settled_turn_ids,
            &cfg.persisted_reattach_state.settled_within_confirmed_cursor,
            client_turn_id.as_deref(),
            boot_seq,
            effective_earliest_seq,
            ack_latest_seq,
            cfg.persisted_reattach_state
                .persisted_status_settled_at_boot,
            cfg.persisted_reattach_state.max_settled_shim_seq,
            &cfg.persisted_reattach_state
                .active_pending_dispatch_turn_ids,
            &mut seen_prompt_ids,
            &mut pending_interrupt_replacement,
            &mut pending_human_steers,
            &mut queued_prompts,
        )
    } else {
        crate::driver::ReattachReplayRouter::default()
    };
    let mut boot_deferred_drain_pending =
        is_reattached && reattach_router.is_replaying(last_seen_frame_seq);
    emit_shim_frame_boundary(&evt_tx, boot_seq).await;
    let mut pending_frame_boundary: Option<u64> = None;

    // R15-01 / R16-01 / R17-01 / R20-01: Resume any already-dispatched follow-up turn ready at
    // `boot_seq` WITHOUT writing to stdin, or once replay finishes dispatch the highest-priority
    // persisted deferred prompt.
    if is_reattached
        && native_turn_id.is_none()
        && client_turn_id.is_none()
        && pending_approvals.is_empty()
        && pending_questions.is_empty()
        && pending_synthetic_plan_gate.is_none()
    {
        if let Some(already) = reattach_router.pop_ready_at_boot(boot_seq) {
            pending_interrupt_on_turn_started = false;
            active_turn_message_ids = already.message_ids;
            client_turn_id = Some(already.turn_id.clone());
            hydrate_codex_turn_open_segments(
                &mut msg_accum,
                &mut reattach_guard,
                &mut deferred_open_segments,
                &already.turn_id,
                boot_seq,
                &mut historical_open_segments,
            );
            thought_accum.clear();
            emit_turn_activated(&evt_tx, &already.turn_id, already.message_id).await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Running {
                    turn_id: already.turn_id.clone(),
                }))
                .await;
            emit_prompt_delivery(
                &evt_tx,
                &already.turn_id,
                &active_turn_message_ids,
                AgentMessageDeliveryStatus::Dispatched,
                None,
            )
            .await;
        } else if !reattach_router.is_replaying(last_seen_frame_seq)
            && !uncertain_prompts.has_new_turn()
            && let Some(next_q) = pending_interrupt_replacement
                .take()
                .or_else(|| pending_human_steers.pop_front())
                .or_else(|| queued_prompts.pop_front())
        {
            pending_interrupt_on_turn_started = false;
            active_turn_message_ids = next_q.message_ids;
            if dispatch_codex_turn(
                &cfg,
                &thread_id,
                &mode,
                &mut had_plan_collaboration_mode,
                &resolved_model,
                current_effort,
                current_fast_mode,
                service_tier_explicitly_controlled,
                &next_q.turn_id,
                &next_q.prompt,
                &mut next_id,
                &mut rpc_registry,
                &mut pending_turn_start_rpc_id,
                &mut client_turn_id,
                &mut msg_accum,
                &mut thought_accum,
                &shim,
                &evt_tx,
                next_q.message_id.clone(),
                Some(next_q.message_id),
            )
            .await
            .is_err()
            {
                let dropped = std::mem::take(&mut active_turn_message_ids);
                emit_prompt_delivery(
                    &evt_tx,
                    &next_q.turn_id,
                    &dropped,
                    AgentMessageDeliveryStatus::Dropped,
                    None,
                )
                .await;
                emit_dropped_queued_prompts(&evt_tx, None, &mut pending_human_steers).await;
                emit_dropped_queued_prompts(
                    &evt_tx,
                    pending_interrupt_replacement.take(),
                    &mut queued_prompts,
                )
                .await;
                return;
            }
            emit_prompt_delivery(
                &evt_tx,
                &next_q.turn_id,
                &active_turn_message_ids,
                AgentMessageDeliveryStatus::Dispatched,
                None,
            )
            .await;
        }
    }

    if let Some(ref tx) = ready_tx {
        let _ = tx.send(crate::driver::DriverReadiness::Ready);
    }

    let mut uncertain_wake_deadline = crate::driver::ActorDeadline::new(Duration::from_millis(250));

    loop {
        if let Some(seq) = pending_frame_boundary.take()
            && pending_attribution_frames
                .oldest_seq()
                .is_none_or(|min_seq| seq < min_seq)
        {
            cfg.shim_seq_tracker.fetch_max(seq, Ordering::Relaxed);
            emit_shim_frame_boundary(&evt_tx, seq).await;
        }
        if !reattach_router.is_replaying(last_seen_frame_seq) {
            if suspended_live_turn.is_some()
                && (client_turn_id.is_none() || active_turn_is_historical_recovery)
                && let Some(suspended) = suspended_live_turn.take()
            {
                active_turn_is_historical_recovery = false;
                client_turn_id = Some(suspended.client_turn_id.clone());
                native_turn_id = suspended.native_turn_id;
                active_turn_message_ids = suspended.message_ids;
                msg_accum = suspended.msg_accum;
                thought_accum = suspended.thought_accum;
                reattach_guard = suspended.reattach_guard;
                deferred_open_segments = suspended.deferred_open_segments;
                emit_turn_activated(&evt_tx, &suspended.client_turn_id, None).await;
            }
            if boot_deferred_drain_pending {
                boot_deferred_drain_pending = false;
                if native_turn_id.is_none()
                    && client_turn_id.is_none()
                    && pending_approvals.is_empty()
                    && pending_questions.is_empty()
                    && pending_synthetic_plan_gate.is_none()
                    && !reattach_router.has_pending_turns()
                    && let Some(next_q) = pending_interrupt_replacement
                        .take()
                        .or_else(|| pending_human_steers.pop_front())
                        .or_else(|| queued_prompts.pop_front())
                {
                    pending_interrupt_on_turn_started = false;
                    active_turn_message_ids = next_q.message_ids;
                    if dispatch_codex_turn(
                        &cfg,
                        &thread_id,
                        &mode,
                        &mut had_plan_collaboration_mode,
                        &resolved_model,
                        current_effort,
                        current_fast_mode,
                        service_tier_explicitly_controlled,
                        &next_q.turn_id,
                        &next_q.prompt,
                        &mut next_id,
                        &mut rpc_registry,
                        &mut pending_turn_start_rpc_id,
                        &mut client_turn_id,
                        &mut msg_accum,
                        &mut thought_accum,
                        &shim,
                        &evt_tx,
                        next_q.message_id.clone(),
                        Some(next_q.message_id),
                    )
                    .await
                    .is_err()
                    {
                        let dropped = std::mem::take(&mut active_turn_message_ids);
                        emit_prompt_delivery(
                            &evt_tx,
                            &next_q.turn_id,
                            &dropped,
                            AgentMessageDeliveryStatus::Dropped,
                            None,
                        )
                        .await;
                        emit_dropped_queued_prompts(&evt_tx, None, &mut pending_human_steers).await;
                        emit_dropped_queued_prompts(
                            &evt_tx,
                            pending_interrupt_replacement.take(),
                            &mut queued_prompts,
                        )
                        .await;
                        break;
                    }
                    emit_prompt_delivery(
                        &evt_tx,
                        &next_q.turn_id,
                        &active_turn_message_ids,
                        AgentMessageDeliveryStatus::Dispatched,
                        None,
                    )
                    .await;
                }
            }
        }
        let Some(reattach_ready_before_rx) = crate::driver::check_reattach_ready_before_rx(
            "Codex",
            &cfg.agent_id,
            &cfg.persisted_reattach_state.shim_generation_id,
            shim.shim_instance_id(),
            last_seen_frame_seq,
            &mut pending_attribution_frames,
            &mut ready_replay_frames,
            &mut reattach_merger,
            &evt_tx,
        )
        .await
        else {
            break;
        };
        let uncertain_wake_active = client_turn_id.is_none()
            && native_turn_id.is_none()
            && ready_replay_frames.is_empty()
            && uncertain_prompts.has_new_turn()
            && (crate::driver::has_any_queued_prompt(
                &pending_interrupt_replacement,
                &pending_human_steers,
                &queued_prompts,
            ) || !pending_attribution_frames.is_empty());
        let uncertain_wake_at = uncertain_wake_deadline.sync(uncertain_wake_active);

        tokio::select! {
            _ = async {
                if let Some((deadline, _)) = pending_fallback_settlement {
                    tokio::time::sleep_until(deadline).await;
                }
            }, if pending_fallback_settlement.is_some()
                && ready_replay_frames.is_empty()
                && !reattach_router.is_replaying(last_seen_frame_seq) =>
            {
                if let Some((_, settlement)) = pending_fallback_settlement.take()
                    && (client_turn_id.is_some() || native_turn_id.is_some())
                {
                    let has_open_gates = !pending_approvals.is_empty()
                        || !pending_questions.is_empty()
                        || pending_synthetic_plan_gate.is_some();
                    match settlement {
                        PendingCodexFallbackSettlement::Idle if has_open_gates => {}
                        PendingCodexFallbackSettlement::Idle => {
                            if let Some(ref tid) =
                                client_turn_id.clone().or_else(|| native_turn_id.clone())
                            {
                                let settled_ids = std::mem::take(&mut active_turn_message_ids);
                                emit_prompt_delivery(
                                    &evt_tx,
                                    tid,
                                    &settled_ids,
                                    AgentMessageDeliveryStatus::Settled,
                                    None,
                                )
                                .await;
                            }
                            native_turn_id = None;
                            client_turn_id = None;
                            pending_turn_start_rpc_id = None;
                            pending_interrupt_on_turn_started = false;
                            thread_observed_active_for_turn = false;
                            collab_subagents
                                .settle_all_running(ProviderSubagentStatus::Completed, &evt_tx)
                                .await;
                            if !active_turn_is_historical_recovery
                                && let Some(usage_evt) = usage_tracker.finalize_turn(&Value::Null)
                            {
                                let _ = evt_tx.send(usage_evt).await;
                            }
                            let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                .await;
                            if pending_synthetic_plan_gate.is_none()
                                && !reattach_router.has_pending_turns()
                                && let Some(next_q) = pending_interrupt_replacement
                                    .take()
                                    .or_else(|| pending_human_steers.pop_front())
                                    .or_else(|| queued_prompts.pop_front())
                            {
                                active_turn_message_ids = next_q.message_ids;
                                if dispatch_codex_turn(
                                    &cfg,
                                    &thread_id,
                                    &mode,
                                    &mut had_plan_collaboration_mode,
                                    &resolved_model,
                                    current_effort,
                                    current_fast_mode,
                                    service_tier_explicitly_controlled,
                                    &next_q.turn_id,
                                    &next_q.prompt,
                                    &mut next_id,
                                    &mut rpc_registry,
                                    &mut pending_turn_start_rpc_id,
                                    &mut client_turn_id,
                                    &mut msg_accum,
                                    &mut thought_accum,
                                    &shim,
                                    &evt_tx,
                                    next_q.message_id.clone(),
                                    Some(next_q.message_id),
                                )
                                .await
                                .is_err()
                                {
                                    let dropped = std::mem::take(&mut active_turn_message_ids);
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &next_q.turn_id,
                                        &dropped,
                                        AgentMessageDeliveryStatus::Dropped,
                                        None,
                                    )
                                    .await;
                                    emit_dropped_queued_prompts(
                                        &evt_tx,
                                        None,
                                        &mut pending_human_steers,
                                    )
                                    .await;
                                    emit_dropped_queued_prompts(
                                        &evt_tx,
                                        pending_interrupt_replacement.take(),
                                        &mut queued_prompts,
                                    )
                                    .await;
                                    break;
                                }
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &next_q.turn_id,
                                    &active_turn_message_ids,
                                    AgentMessageDeliveryStatus::Dispatched,
                                    None,
                                )
                                .await;
                            }
                        }
                        PendingCodexFallbackSettlement::Error(err_msg) => {
                            cancel_pending_codex_approvals_and_questions(
                                &shim,
                                &mut pending_approvals,
                                &mut pending_questions,
                                &mut pending_gate_order,
                            )
                            .await;
                            if let Some(ref tid) =
                                client_turn_id.clone().or_else(|| native_turn_id.clone())
                            {
                                let settled_ids = std::mem::take(&mut active_turn_message_ids);
                                emit_prompt_delivery(
                                    &evt_tx,
                                    tid,
                                    &settled_ids,
                                    AgentMessageDeliveryStatus::Settled,
                                    None,
                                )
                                .await;
                            }
                            native_turn_id = None;
                            client_turn_id = None;
                            pending_turn_start_rpc_id = None;
                            pending_interrupt_on_turn_started = false;
                            thread_observed_active_for_turn = false;
                            collab_subagents
                                .settle_all_running(ProviderSubagentStatus::Failed, &evt_tx)
                                .await;
                            let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                    message: err_msg,
                                    recoverable: true,
                                }))
                                .await;
                        }
                    }
                }
            }
            _ = crate::driver::wait_deadline(uncertain_wake_at), if uncertain_wake_at.is_some() => {
                uncertain_wake_deadline.clear();
                if !pending_attribution_frames.is_empty() {
                    match crate::driver::check_pending_attribution_buffer(
                        &mut uncertain_prompts,
                        &cfg.shim_socket,
                        &shim,
                    )
                    .await
                    {
                        crate::driver::PendingBufferCheck::StillUnknownDefer => continue,
                        crate::driver::PendingBufferCheck::FlushAndReplay {
                            promote_without_seq,
                        } => {
                            if let Some(u) = promote_without_seq {
                                seen_prompt_ids.record(u.message_id.as_deref());
                                had_plan_collaboration_mode = u.codex_next_had_plan_collab;
                                pending_turn_start_rpc_id = u.rpc_u64;
                                client_turn_id = Some(u.turn_id.clone());
                                active_turn_message_ids = u.message_ids;
                                msg_accum.clear();
                                thought_accum.clear();
                                crate::driver::emit_turn_running_dispatched(
                                    &evt_tx,
                                    &u.turn_id,
                                    u.message_id,
                                    &active_turn_message_ids,
                                )
                                .await;
                            }
                            if !crate::driver::drain_pending_attribution_or_fail_closed(
                                "Codex",
                                &cfg.agent_id,
                                "wake",
                                &mut pending_attribution_frames,
                                &mut ready_replay_frames,
                                None,
                                None,
                                &evt_tx,
                            )
                            .await
                            {
                                break;
                            }
                            continue;
                        }
                    }
                }
                match crate::driver::resolve_uncertain_prompt_for_new_send(
                    &mut uncertain_prompts,
                    &cfg.shim_socket,
                    &shim,
                    last_seen_frame_seq,
                )
                .await
                {
                    crate::driver::UncertainPreSendResolution::PromoteDeliveredAndQueue(u) => {
                        seen_prompt_ids.record(u.message_id.as_deref());
                        had_plan_collaboration_mode = u.codex_next_had_plan_collab;
                        pending_turn_start_rpc_id = u.rpc_u64;
                        client_turn_id = Some(u.turn_id.clone());
                        active_turn_message_ids = u.message_ids;
                        msg_accum.clear();
                        thought_accum.clear();
                        emit_turn_activated(&evt_tx, &u.turn_id, u.message_id).await;
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Running {
                                turn_id: u.turn_id.clone(),
                            }))
                            .await;
                        emit_prompt_delivery(
                            &evt_tx,
                            &u.turn_id,
                            &active_turn_message_ids,
                            AgentMessageDeliveryStatus::Dispatched,
                            None,
                        )
                        .await;
                    }
                    crate::driver::UncertainPreSendResolution::Clear => {
                        if let Some(next_q) = pending_interrupt_replacement
                            .take()
                            .or_else(|| pending_human_steers.pop_front())
                            .or_else(|| queued_prompts.pop_front())
                        {
                            active_turn_message_ids = next_q.message_ids;
                            if dispatch_codex_turn(
                                &cfg,
                                &thread_id,
                                &mode,
                                &mut had_plan_collaboration_mode,
                                &resolved_model,
                                current_effort,
                                current_fast_mode,
                                service_tier_explicitly_controlled,
                                &next_q.turn_id,
                                &next_q.prompt,
                                &mut next_id,
                                &mut rpc_registry,
                                &mut pending_turn_start_rpc_id,
                                &mut client_turn_id,
                                &mut msg_accum,
                                &mut thought_accum,
                                &shim,
                                &evt_tx,
                                next_q.message_id.clone(),
                                Some(next_q.message_id),
                            )
                            .await
                            .is_err()
                            {
                                let dropped = std::mem::take(&mut active_turn_message_ids);
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &next_q.turn_id,
                                    &dropped,
                                    AgentMessageDeliveryStatus::Dropped,
                                    None,
                                )
                                .await;
                            } else {
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &next_q.turn_id,
                                    &active_turn_message_ids,
                                    AgentMessageDeliveryStatus::Dispatched,
                                    None,
                                )
                                .await;
                            }
                        }
                    }
                    crate::driver::UncertainPreSendResolution::StillInFlightQueueBehind { .. } => {}
                }
            }
            maybe_cmd = cmd_rx.recv(), if !reattach_router.is_replaying(last_seen_frame_seq) && ready_replay_frames.is_empty() => {
                let Some(cmd) = maybe_cmd else { break; };
                match cmd {
                    DriverCommand::SendPrompt {
                        turn_id,
                        mut prompt,
                        behavior,
                        origin,
                        message_ids,
                        message_id,
                        delivery_receipt,
                    } => {
                        if delivery_receipt
                            .as_ref()
                            .is_some_and(|r| !r.try_begin_dispatch())
                        {
                            continue;
                        }
                        let is_dup = seen_prompt_ids.contains(message_id.as_deref());
                        let has_pending_gates = !pending_approvals.is_empty()
                            || !pending_questions.is_empty()
                            || pending_synthetic_plan_gate.is_some();
                        // R12-01 / R22-01: Emit `TurnActivated` only when this prompt actually
                        // launches immediately on the peer, and defer `delivery_receipt`
                        // acknowledgement + `seen_prompt_ids.record` for immediate / mid-turn
                        // steer writes until AFTER `write_prompt_to_shim` confirms the child
                        // stdin pipe accepted the bytes.
                        let will_dispatch_immediately = !is_dup
                            && native_turn_id.is_none()
                            && client_turn_id.is_none()
                            && (!has_pending_gates
                                || matches!(behavior, ActiveTurnBehavior::Interrupt));
                        let will_steer_immediately = !is_dup
                            && native_turn_id.is_some()
                            && matches!(behavior, ActiveTurnBehavior::Steer)
                            && !has_pending_gates;
                        if is_dup {
                            if let Some(ref receipt) = delivery_receipt {
                                receipt.acknowledge_without_activating(message_id.clone());
                            }
                            continue;
                        }
                        if native_turn_id.is_none()
                            && client_turn_id.is_none()
                            && uncertain_prompts.has_new_turn()
                            && !uncertain_prompts.contains_message_id(message_id.as_deref())
                        {
                            let mut queue_blocking_tid: Option<String> = None;
                            match crate::driver::resolve_uncertain_prompt_for_new_send(
                                &mut uncertain_prompts,
                                &cfg.shim_socket,
                                &shim,
                                last_seen_frame_seq,
                            )
                            .await
                            {
                                crate::driver::UncertainPreSendResolution::Clear => {}
                                crate::driver::UncertainPreSendResolution::PromoteDeliveredAndQueue(
                                    u,
                                ) => {
                                    seen_prompt_ids.record(u.message_id.as_deref());
                                    had_plan_collaboration_mode = u.codex_next_had_plan_collab;
                                    pending_turn_start_rpc_id = u.rpc_u64;
                                    client_turn_id = Some(u.turn_id.clone());
                                    active_turn_message_ids = u.message_ids;
                                    msg_accum.clear();
                                    thought_accum.clear();
                                    emit_turn_activated(&evt_tx, &u.turn_id, u.message_id).await;
                                    let _ = evt_tx
                                        .send(DriverEvent::StatusChanged(AgentStatus::Running {
                                            turn_id: u.turn_id.clone(),
                                        }))
                                        .await;
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &u.turn_id,
                                        &active_turn_message_ids,
                                        AgentMessageDeliveryStatus::Dispatched,
                                        None,
                                    )
                                    .await;
                                    queue_blocking_tid = Some(u.turn_id);
                                }
                                crate::driver::UncertainPreSendResolution::StillInFlightQueueBehind {
                                    blocking_turn_id,
                                } => {
                                    queue_blocking_tid = Some(blocking_turn_id);
                                }
                            }
                            if let Some(blocking_tid) = queue_blocking_tid {
                                seen_prompt_ids.record(message_id.as_deref());
                                let priority = if matches!(behavior, ActiveTurnBehavior::Interrupt)
                                {
                                    DeferredPromptPriority::InterruptReplacement
                                } else if origin == PromptOrigin::Human
                                    && matches!(behavior, ActiveTurnBehavior::Steer)
                                {
                                    DeferredPromptPriority::HumanSteer
                                } else {
                                    DeferredPromptPriority::Queue
                                };
                                if let Some(ref receipt) = delivery_receipt {
                                    receipt.acknowledge_deferred_in_queue(
                                        message_id.clone(),
                                        priority,
                                    );
                                }
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &turn_id,
                                    &message_ids,
                                    AgentMessageDeliveryStatus::Queued,
                                    Some(blocking_tid),
                                )
                                .await;
                                let queued = QueuedDriverPrompt {
                                    turn_id,
                                    prompt,
                                    message_ids,
                                    message_id,
                                };
                                match priority {
                                    DeferredPromptPriority::InterruptReplacement => {
                                        if let Some(prev_rep) =
                                            pending_interrupt_replacement.replace(queued)
                                        {
                                            emit_prompt_delivery(
                                                &evt_tx,
                                                &prev_rep.turn_id,
                                                &prev_rep.message_ids,
                                                AgentMessageDeliveryStatus::Dropped,
                                                None,
                                            )
                                            .await;
                                        }
                                    }
                                    DeferredPromptPriority::HumanSteer => {
                                        pending_human_steers.push_back(queued);
                                    }
                                    DeferredPromptPriority::Queue => {
                                        queued_prompts.push_back(queued);
                                    }
                                }
                                continue;
                            }
                        }
                        if !will_dispatch_immediately && !will_steer_immediately {
                            seen_prompt_ids.record(message_id.as_deref());
                            if let Some(ref receipt) = delivery_receipt {
                                let priority = if matches!(behavior, ActiveTurnBehavior::Interrupt)
                                {
                                    DeferredPromptPriority::InterruptReplacement
                                } else if origin == PromptOrigin::Human
                                    && matches!(behavior, ActiveTurnBehavior::Steer)
                                {
                                    DeferredPromptPriority::HumanSteer
                                } else {
                                    DeferredPromptPriority::Queue
                                };
                                receipt.acknowledge_deferred_in_queue(message_id.clone(), priority);
                            }
                        }
                        if inject_handoff_on_next_prompt {
                            inject_handoff_on_next_prompt = false;
                            if let Some(ctx) = pending_handoff_context.take()
                                && !ctx.trim().is_empty()
                                && !prompt.contains("[Prior Conversation Context in this Workspace]")
                            {
                                prompt = format!("{ctx}\n\n{prompt}");
                            }
                        }
                        if let Some(ref active_nat_tid) = native_turn_id {
                            let blocking_tid = client_turn_id
                                .clone()
                                .or_else(|| Some(active_nat_tid.clone()));
                            match behavior {
                                ActiveTurnBehavior::Steer => {
                                    // Option A: while any approval, question, or synthetic plan
                                    // gate is pending, queue non-destructively instead of sending
                                    // `turn/steer` mid-gate.
                                    if has_pending_gates {
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &turn_id,
                                            &message_ids,
                                            AgentMessageDeliveryStatus::Queued,
                                            blocking_tid,
                                        )
                                        .await;
                                        let queued = QueuedDriverPrompt {
                                            turn_id,
                                            prompt,
                                            message_ids,
                                            message_id,
                                        };
                                        if origin == PromptOrigin::Human {
                                            pending_human_steers.push_back(queued);
                                        } else {
                                            queued_prompts.push_back(queued);
                                        }
                                        continue;
                                    }
                                    let input_items = build_codex_input_items_async(
                                        prompt,
                                        cfg.attachments_dir.clone(),
                                    )
                                    .await;
                                    let reused_req_id = message_id
                                        .as_deref()
                                        .and_then(|mid| uncertain_prompts.take_by_message_id(mid))
                                        .and_then(|u| u.rpc_u64);
                                    let mut next_i64 = next_id.max(1) as i64;
                                    let (alloc_id, steer_rpc_key) = match rpc_registry
                                        .allocate_or_reuse_control_rpc(
                                            &mut next_i64,
                                            reused_req_id.map(|id| id as i64),
                                            "turn/steer",
                                        )
                                        .await
                                    {
                                        Ok(pair) => pair,
                                        Err(err) => {
                                            let msg = format!(
                                                "failed to persist Codex turn/steer RPC binding: {err}"
                                            );
                                            if let Some(ref receipt) = delivery_receipt {
                                                receipt.reject_confirmed_unsent(msg.clone());
                                            }
                                            let _ = evt_tx
                                                .send(DriverEvent::Notice {
                                                    level: "error".into(),
                                                    message: msg,
                                                })
                                                .await;
                                            emit_prompt_delivery(
                                                &evt_tx,
                                                client_turn_id
                                                    .as_deref()
                                                    .unwrap_or(active_nat_tid),
                                                &message_ids,
                                                AgentMessageDeliveryStatus::Dropped,
                                                None,
                                            )
                                            .await;
                                            continue;
                                        }
                                    };
                                    next_id = next_i64.max(1) as u64;
                                    let req_id = alloc_id.max(1) as u64;
                                    let steer = json!({
                                        "id": req_id,
                                        "method": "turn/steer",
                                        "params": {
                                            "threadId": thread_id,
                                            "expectedTurnId": active_nat_tid,
                                            "input": input_items
                                        }
                                    });
                                    if let Err(err) = crate::driver::write_prompt_to_shim(
                                        &shim,
                                        steer.to_string(),
                                        message_id.clone(),
                                        Some(
                                            client_turn_id
                                                .as_deref()
                                                .unwrap_or(active_nat_tid)
                                                .to_string(),
                                        ),
                                    )
                                    .await
                                    {
                                        if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_))
                                        {
                                            rpc_registry.rollback_control_rpc(&steer_rpc_key).await;
                                        }
                                        if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_))
                                        {
                                            uncertain_prompts.record(
                                                crate::driver::UncertainPromptDispatch {
                                                    turn_id: client_turn_id
                                                        .as_deref()
                                                        .unwrap_or(active_nat_tid)
                                                        .to_string(),
                                                    message_id: message_id.clone(),
                                                    prompt: String::new(),
                                                    message_ids: message_ids.clone(),
                                                    rpc_key: None,
                                                    rpc_u64: Some(req_id),
                                                    is_mid_turn_inject: true,
                                                    codex_next_had_plan_collab:
                                                        had_plan_collaboration_mode,
                                                },
                                            );
                                        }
                                        if let Some(ref receipt) = delivery_receipt {
                                            crate::driver::reject_prompt_receipt_for_shim_err(
                                                receipt, &err,
                                            );
                                        }
                                        if !matches!(
                                            err,
                                            orbit_shim::ShimError::WriteAckTimedOut(_)
                                        ) {
                                            emit_prompt_delivery(
                                                &evt_tx,
                                                client_turn_id
                                                    .as_deref()
                                                    .unwrap_or(active_nat_tid),
                                                &message_ids,
                                                AgentMessageDeliveryStatus::Dropped,
                                                None,
                                            )
                                            .await;
                                        }
                                    } else {
                                        seen_prompt_ids.record(message_id.as_deref());
                                        if let Some(ref receipt) = delivery_receipt {
                                            receipt.acknowledge_without_activating(
                                                message_id.clone(),
                                            );
                                        }
                                        active_turn_message_ids.extend(message_ids.iter().cloned());
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            client_turn_id.as_deref().unwrap_or(active_nat_tid),
                                            &message_ids,
                                            AgentMessageDeliveryStatus::Dispatched,
                                            None,
                                        )
                                        .await;
                                    }
                                    continue;
                                }
                                ActiveTurnBehavior::Queue => {
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &turn_id,
                                        &message_ids,
                                        AgentMessageDeliveryStatus::Queued,
                                        blocking_tid,
                                    )
                                    .await;
                                    queued_prompts.push_back(QueuedDriverPrompt {
                                        turn_id,
                                        prompt,
                                        message_ids,
                                        message_id,
                                    });
                                    continue;
                                }
                                ActiveTurnBehavior::Interrupt => {
                                    pending_synthetic_plan_gate = None;
                                    cancel_pending_codex_approvals_and_questions(
                                        &shim,
                                        &mut pending_approvals,
                                        &mut pending_questions,
                                        &mut pending_gate_order,
                                    )
                                    .await;
                                    let _ = send_codex_control_rpc(
                                        &shim,
                                        &mut next_id,
                                        &mut rpc_registry,
                                        &evt_tx,
                                        "turn/interrupt",
                                        json!({
                                            "threadId": thread_id,
                                            "turnId": active_nat_tid
                                        }),
                                    )
                                    .await;
                                    if let Some(prev_rep) = pending_interrupt_replacement.take() {
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &prev_rep.turn_id,
                                            &prev_rep.message_ids,
                                            AgentMessageDeliveryStatus::Dropped,
                                            None,
                                        )
                                        .await;
                                    }
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &turn_id,
                                        &message_ids,
                                        AgentMessageDeliveryStatus::Queued,
                                        blocking_tid,
                                    )
                                    .await;
                                    pending_interrupt_replacement = Some(QueuedDriverPrompt {
                                        turn_id,
                                        prompt,
                                        message_ids,
                                        message_id,
                                    });
                                    continue;
                                }
                            }
                        } else if let Some(ref blocking_ctid) = client_turn_id {
                            let blocking_tid = Some(blocking_ctid.clone());
                            match behavior {
                                ActiveTurnBehavior::Queue => {
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &turn_id,
                                        &message_ids,
                                        AgentMessageDeliveryStatus::Queued,
                                        blocking_tid,
                                    )
                                    .await;
                                    queued_prompts.push_back(QueuedDriverPrompt {
                                        turn_id,
                                        prompt,
                                        message_ids,
                                        message_id,
                                    });
                                }
                                ActiveTurnBehavior::Steer => {
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &turn_id,
                                        &message_ids,
                                        AgentMessageDeliveryStatus::Queued,
                                        blocking_tid,
                                    )
                                    .await;
                                    let queued = QueuedDriverPrompt {
                                        turn_id,
                                        prompt,
                                        message_ids,
                                        message_id,
                                    };
                                    if origin == PromptOrigin::Human {
                                        pending_human_steers.push_back(queued);
                                    } else {
                                        queued_prompts.push_back(queued);
                                    }
                                }
                                ActiveTurnBehavior::Interrupt => {
                                    pending_synthetic_plan_gate = None;
                                    cancel_pending_codex_approvals_and_questions(
                                        &shim,
                                        &mut pending_approvals,
                                        &mut pending_questions,
                                        &mut pending_gate_order,
                                    )
                                    .await;
                                    pending_interrupt_on_turn_started = true;
                                    if let Some(prev_rep) = pending_interrupt_replacement.take() {
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &prev_rep.turn_id,
                                            &prev_rep.message_ids,
                                            AgentMessageDeliveryStatus::Dropped,
                                            None,
                                        )
                                        .await;
                                    }
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &turn_id,
                                        &message_ids,
                                        AgentMessageDeliveryStatus::Queued,
                                        blocking_tid,
                                    )
                                    .await;
                                    pending_interrupt_replacement = Some(QueuedDriverPrompt {
                                        turn_id,
                                        prompt,
                                        message_ids,
                                        message_id,
                                    });
                                }
                            }
                            continue;
                        } else if has_pending_gates {
                            match behavior {
                                ActiveTurnBehavior::Interrupt => {
                                    // Explicit Interrupt clears any synthetic turn-end plan gate
                                    // or orphaned approval/question gate and immediately falls
                                    // through to dispatch the replacement turn (`turn/start`).
                                    pending_synthetic_plan_gate = None;
                                    cancel_pending_codex_approvals_and_questions(
                                        &shim,
                                        &mut pending_approvals,
                                        &mut pending_questions,
                                        &mut pending_gate_order,
                                    )
                                    .await;
                                }
                                ActiveTurnBehavior::Steer => {
                                    // Option A: hold steer prompts behind open plan/approval gate
                                    // in priority lane until user resolves or explicitly interrupts.
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &turn_id,
                                        &message_ids,
                                        AgentMessageDeliveryStatus::Queued,
                                        None,
                                    )
                                    .await;
                                    let queued = QueuedDriverPrompt {
                                        turn_id,
                                        prompt,
                                        message_ids,
                                        message_id,
                                    };
                                    if origin == PromptOrigin::Human {
                                        pending_human_steers.push_back(queued);
                                    } else {
                                        queued_prompts.push_back(queued);
                                    }
                                    continue;
                                }
                                ActiveTurnBehavior::Queue => {
                                    // Hold queued prompts while a synthetic turn-end plan gate is
                                    // awaiting explicit user review so queued work never executes
                                    // before plan approval.
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &turn_id,
                                        &message_ids,
                                        AgentMessageDeliveryStatus::Queued,
                                        None,
                                    )
                                    .await;
                                    queued_prompts.push_back(QueuedDriverPrompt {
                                        turn_id,
                                        prompt,
                                        message_ids,
                                        message_id,
                                    });
                                    continue;
                                }
                            }
                        }

                        let reused_rpc_id = message_id
                            .as_deref()
                            .and_then(|mid| uncertain_prompts.take_by_message_id(mid))
                            .and_then(|u| u.rpc_u64);
                        let mut attempted_rpc_id: Option<u64> = None;
                        let mut attempted_plan_collab = had_plan_collaboration_mode;
                        pending_interrupt_on_turn_started = false;
                        thread_observed_active_for_turn = false;
                        pending_fallback_settlement = None;
                        active_turn_message_ids = message_ids;
                        if let Err(err) = dispatch_codex_turn_inner(
                            &cfg,
                            &thread_id,
                            &mode,
                            &mut had_plan_collaboration_mode,
                            &resolved_model,
                            current_effort,
                            current_fast_mode,
                            service_tier_explicitly_controlled,
                            &turn_id,
                            &prompt,
                            &mut next_id,
                            &mut rpc_registry,
                            &mut pending_turn_start_rpc_id,
                            &mut client_turn_id,
                            &mut msg_accum,
                            &mut thought_accum,
                            &shim,
                            &evt_tx,
                            message_id.clone(),
                            None,
                            delivery_receipt.as_ref(),
                            reused_rpc_id,
                            Some(&mut attempted_rpc_id),
                            Some(&mut attempted_plan_collab),
                        )
                        .await
                        {
                            let dropped = std::mem::take(&mut active_turn_message_ids);
                            if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                                uncertain_prompts.record(crate::driver::UncertainPromptDispatch {
                                    turn_id: turn_id.clone(),
                                    message_id: message_id.clone(),
                                    prompt,
                                    message_ids: dropped.clone(),
                                    rpc_key: None,
                                    rpc_u64: attempted_rpc_id,
                                    is_mid_turn_inject: false,
                                    codex_next_had_plan_collab: attempted_plan_collab,
                                });
                            }
                            if let Some(ref receipt) = delivery_receipt {
                                crate::driver::reject_prompt_receipt_for_shim_err(receipt, &err);
                            }
                            if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &turn_id,
                                    &dropped,
                                    AgentMessageDeliveryStatus::Dropped,
                                    None,
                                )
                                .await;
                                emit_dropped_queued_prompts(
                                    &evt_tx,
                                    None,
                                    &mut pending_human_steers,
                                )
                                .await;
                                emit_dropped_queued_prompts(
                                    &evt_tx,
                                    pending_interrupt_replacement.take(),
                                    &mut queued_prompts,
                                )
                                .await;
                                break;
                            }
                            continue;
                        }
                        seen_prompt_ids.record(message_id.as_deref());
                        emit_prompt_delivery(
                            &evt_tx,
                            &turn_id,
                            &active_turn_message_ids,
                            AgentMessageDeliveryStatus::Dispatched,
                            None,
                        )
                        .await;
                    }
                    DriverCommand::Interrupt => {
                        uncertain_prompts.clear();
                        emit_dropped_queued_prompts(&evt_tx, None, &mut pending_human_steers)
                            .await;
                        emit_dropped_queued_prompts(
                            &evt_tx,
                            pending_interrupt_replacement.take(),
                            &mut queued_prompts,
                        )
                        .await;
                        let had_rpc_gates =
                            !pending_approvals.is_empty() || !pending_questions.is_empty();
                        cancel_pending_codex_approvals_and_questions(
                            &shim,
                            &mut pending_approvals,
                            &mut pending_questions,
                            &mut pending_gate_order,
                        )
                        .await;
                        let had_synthetic_gate = pending_synthetic_plan_gate.take().is_some();
                        if let Some(ref nat_tid) = native_turn_id {
                            pending_interrupt_on_turn_started = false;
                            let _ = send_codex_control_rpc(
                                &shim,
                                &mut next_id,
                                &mut rpc_registry,
                                &evt_tx,
                                "turn/interrupt",
                                json!({
                                    "threadId": thread_id,
                                    "turnId": nat_tid
                                }),
                            )
                            .await;
                        } else if client_turn_id.is_some() {
                            pending_interrupt_on_turn_started = true;
                        } else if had_synthetic_gate || had_rpc_gates {
                            let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                .await;
                        }
                    }
                    DriverCommand::InterruptAndDrainQueue => {
                        let had_rpc_gates =
                            !pending_approvals.is_empty() || !pending_questions.is_empty();
                        cancel_pending_codex_approvals_and_questions(
                            &shim,
                            &mut pending_approvals,
                            &mut pending_questions,
                            &mut pending_gate_order,
                        )
                        .await;
                        let had_synthetic_gate = pending_synthetic_plan_gate.take().is_some();
                        if let Some(ref nat_tid) = native_turn_id {
                            pending_interrupt_on_turn_started = false;
                            let _ = send_codex_control_rpc(
                                &shim,
                                &mut next_id,
                                &mut rpc_registry,
                                &evt_tx,
                                "turn/interrupt",
                                json!({
                                    "threadId": thread_id,
                                    "turnId": nat_tid
                                }),
                            )
                            .await;
                        } else if client_turn_id.is_some() {
                            pending_interrupt_on_turn_started = true;
                        } else if let Some(next_q) = pending_interrupt_replacement
                            .take()
                            .or_else(|| pending_human_steers.pop_front())
                            .or_else(|| queued_prompts.pop_front())
                        {
                            pending_interrupt_on_turn_started = false;
                            active_turn_message_ids = next_q.message_ids;
                            if dispatch_codex_turn(
                                &cfg,
                                &thread_id,
                                &mode,
                                &mut had_plan_collaboration_mode,
                                &resolved_model,
                                current_effort,
                                current_fast_mode,
                                service_tier_explicitly_controlled,
                                &next_q.turn_id,
                                &next_q.prompt,
                                &mut next_id,
                                &mut rpc_registry,
                                &mut pending_turn_start_rpc_id,
                                &mut client_turn_id,
                                &mut msg_accum,
                                &mut thought_accum,
                                &shim,
                                &evt_tx,
                                next_q.message_id.clone(),
                                Some(next_q.message_id),
                            )
                            .await
                            .is_err()
                            {
                                let dropped = std::mem::take(&mut active_turn_message_ids);
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &next_q.turn_id,
                                    &dropped,
                                    AgentMessageDeliveryStatus::Dropped,
                                    None,
                                )
                                .await;
                                emit_dropped_queued_prompts(
                                    &evt_tx,
                                    None,
                                    &mut pending_human_steers,
                                )
                                .await;
                                emit_dropped_queued_prompts(
                                    &evt_tx,
                                    pending_interrupt_replacement.take(),
                                    &mut queued_prompts,
                                )
                                .await;
                                break;
                            }
                            emit_prompt_delivery(
                                &evt_tx,
                                &next_q.turn_id,
                                &active_turn_message_ids,
                                AgentMessageDeliveryStatus::Dispatched,
                                None,
                            )
                            .await;
                        } else if had_synthetic_gate || had_rpc_gates {
                            let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                .await;
                        }
                    }
                    DriverCommand::SetMode {
                        mode: new_mode,
                        ack,
                    } => {
                        if ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
                            if matches!(mode, SessionMode::Plan)
                                || matches!(new_mode, SessionMode::Plan)
                            {
                                had_plan_collaboration_mode = true;
                            }
                            mode = new_mode;
                            if let Some(tx) = ack {
                                tx.send(crate::driver::ControlCommandOutcome::applied_local_only());
                            }
                        }
                    }
                    DriverCommand::SetConfig {
                        model,
                        effort,
                        fast_mode,
                        ack,
                    } => {
                        if ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
                            if let Some(m) = model {
                                if effort.is_none()
                                    && m.to_ascii_lowercase().contains("luna")
                                    && current_effort == Some(ReasoningEffort::Ultra)
                                {
                                    current_effort = Some(ReasoningEffort::Max);
                                }
                                resolved_model = Some(m);
                            }
                            if effort.is_some() {
                                current_effort = effort;
                            }
                            if let Some(fm) = fast_mode {
                                current_fast_mode = fm;
                                service_tier_explicitly_controlled = true;
                            }
                            if let Some(tx) = ack {
                                tx.send(crate::driver::ControlCommandOutcome::applied_local_only());
                            }
                        }
                    }
                    DriverCommand::UpdateSettings {
                        mode: new_mode,
                        model,
                        effort,
                        fast_mode,
                        ack,
                    } => {
                        if ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
                            if let Some(md) = new_mode {
                                if matches!(mode, SessionMode::Plan)
                                    || matches!(md, SessionMode::Plan)
                                {
                                    had_plan_collaboration_mode = true;
                                }
                                mode = md;
                            }
                            if let Some(m) = model {
                                if effort.is_none()
                                    && m.to_ascii_lowercase().contains("luna")
                                    && current_effort == Some(ReasoningEffort::Ultra)
                                {
                                    current_effort = Some(ReasoningEffort::Max);
                                }
                                resolved_model = Some(m);
                            }
                            if effort.is_some() {
                                current_effort = effort;
                            }
                            if let Some(fm) = fast_mode {
                                current_fast_mode = fm;
                                service_tier_explicitly_controlled = true;
                            }
                            if let Some(tx) = ack {
                                tx.send(crate::driver::ControlCommandOutcome::applied_local_only());
                            }
                        }
                    }
                    DriverCommand::ResolvePermission {
                        request_id,
                        decision,
                        delivery_receipt,
                    } => {
                        if let Some(app) = pending_approvals.remove(&request_id) {
                            let resp = json!({
                                "id": app.rpc_id,
                                "result": app.kind.response_result(decision.as_str())
                            });
                            let require_ack = delivery_receipt.is_some();
                            if let Err(err) = crate::driver::write_permission_response_to_shim(
                                &shim,
                                &request_id,
                                decision.as_str(),
                                resp.to_string(),
                                require_ack,
                            )
                            .await
                            {
                                pending_approvals.insert(request_id.clone(), app);
                                if let Some(receipt) = delivery_receipt {
                                    receipt.confirm_err(format!(
                                        "failed to write Codex permission response to child stdin: {err}"
                                    ));
                                }
                            } else {
                                resolved_perms.record(
                                    app.rpc_id.to_string(),
                                    app.source_shim_seq,
                                    request_id.clone(),
                                );
                                if let Some(receipt) = delivery_receipt {
                                    receipt.confirm_ok();
                                }
                                emit_codex_post_gate_status(
                                    &pending_approvals,
                                    &pending_questions,
                                    &pending_synthetic_plan_gate,
                                    &mut pending_gate_order,
                                    &client_turn_id,
                                    &evt_tx,
                                )
                                .await;
                            }
                        } else if pending_synthetic_plan_gate.as_deref() == Some(request_id.as_str()) {
                            pending_synthetic_plan_gate = None;
                            if let Some(receipt) = delivery_receipt {
                                receipt.confirm_ok();
                            }
                            emit_codex_post_gate_status(
                                &pending_approvals,
                                &pending_questions,
                                &pending_synthetic_plan_gate,
                                &mut pending_gate_order,
                                &client_turn_id,
                                &evt_tx,
                            )
                            .await;
                        } else if let Some(receipt) = delivery_receipt {
                            receipt.confirm_err(format!(
                                "permission request `{request_id}` not found in attached Codex driver"
                            ));
                        }
                    }
                    DriverCommand::ResolvePlanApproval {
                        request_id,
                        action,
                        edited_plan_markdown,
                        target_mode,
                        delivery_receipt,
                        ..
                    } => {
                        let has_rpc_app = pending_approvals.contains_key(&request_id);
                        let is_synthetic =
                            pending_synthetic_plan_gate.as_deref() == Some(request_id.as_str());
                        if !has_rpc_app && !is_synthetic {
                            if let Some(r) = delivery_receipt {
                                r.confirm_err(format!(
                                    "plan approval `{request_id}` not found in attached Codex driver"
                                ));
                            }
                            continue;
                        }
                        if let Some(app) = pending_approvals.get(&request_id) {
                            // Codex RPC plan approval (`accept`/`decline`) carries no inline edited
                            // plan field; when the user edited the plan, decline the stale gate so
                            // the daemon launches one clean build turn with the approved edits.
                            let has_edits = edited_plan_markdown
                                .as_deref()
                                .is_some_and(|s| !s.trim().is_empty());
                            let wire_dec = match action {
                                orbit_protocol::PlanApprovalAction::ApproveAndBuild
                                    if !has_edits =>
                                {
                                    "accept"
                                }
                                _ => "decline",
                            };
                            let resp = json!({
                                "id": app.rpc_id,
                                "result": { "decision": wire_dec }
                            });
                            if shim.write_stdin_line(resp.to_string()).await.is_err() {
                                // Retain pending approval and previous mode on write failure so a
                                // daemon retry finds the gate intact.
                                if let Some(r) = delivery_receipt {
                                    r.confirm_err(
                                        "Codex shim stdin closed while sending plan approval",
                                    );
                                }
                                continue;
                            }
                            pending_approvals.remove(&request_id);
                            if matches!(action, orbit_protocol::PlanApprovalAction::ApproveAndBuild)
                            {
                                if matches!(mode, SessionMode::Plan) {
                                    had_plan_collaboration_mode = true;
                                }
                                mode = target_mode;
                            }
                            if let Some(r) = delivery_receipt {
                                r.confirm_ok();
                            }
                            emit_codex_post_gate_status(
                                &pending_approvals,
                                &pending_questions,
                                &pending_synthetic_plan_gate,
                                &mut pending_gate_order,
                                &client_turn_id,
                                &evt_tx,
                            )
                            .await;
                        } else if is_synthetic {
                            pending_synthetic_plan_gate = None;
                            if matches!(action, orbit_protocol::PlanApprovalAction::ApproveAndBuild)
                            {
                                if matches!(mode, SessionMode::Plan) {
                                    had_plan_collaboration_mode = true;
                                }
                                mode = target_mode;
                            }
                            if let Some(r) = delivery_receipt {
                                r.confirm_ok();
                            }
                            if matches!(action, orbit_protocol::PlanApprovalAction::Dismiss) {
                                // Synthetic turn-end gate dismissed: resume any queued prompts held
                            // behind the gate when no other gates remain, or emit post-gate status.
                            if pending_approvals.is_empty()
                                && pending_questions.is_empty()
                                && let Some(next_q) = pending_interrupt_replacement
                                    .take()
                                    .or_else(|| pending_human_steers.pop_front())
                                    .or_else(|| queued_prompts.pop_front())
                            {
                                active_turn_message_ids = next_q.message_ids;
                                if dispatch_codex_turn(
                                    &cfg,
                                    &thread_id,
                                    &mode,
                                    &mut had_plan_collaboration_mode,
                                    &resolved_model,
                                    current_effort,
                                    current_fast_mode,
                                    service_tier_explicitly_controlled,
                                    &next_q.turn_id,
                                    &next_q.prompt,
                                    &mut next_id,
                                    &mut rpc_registry,
                                    &mut pending_turn_start_rpc_id,
                                    &mut client_turn_id,
                                    &mut msg_accum,
                                    &mut thought_accum,
                                    &shim,
                                    &evt_tx,
                                    next_q.message_id.clone(),
                                    Some(next_q.message_id),
                                )
                                .await
                                .is_err()
                                {
                                    let dropped = std::mem::take(&mut active_turn_message_ids);
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &next_q.turn_id,
                                        &dropped,
                                        AgentMessageDeliveryStatus::Dropped,
                                        None,
                                    )
                                    .await;
                                    emit_dropped_queued_prompts(
                                        &evt_tx,
                                        None,
                                        &mut pending_human_steers,
                                    )
                                    .await;
                                    emit_dropped_queued_prompts(
                                        &evt_tx,
                                        pending_interrupt_replacement.take(),
                                        &mut queued_prompts,
                                    )
                                    .await;
                                    break;
                                }
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &next_q.turn_id,
                                    &active_turn_message_ids,
                                    AgentMessageDeliveryStatus::Dispatched,
                                    None,
                                )
                                .await;
                            } else {
                                emit_codex_post_gate_status(
                                    &pending_approvals,
                                    &pending_questions,
                                    &pending_synthetic_plan_gate,
                                    &mut pending_gate_order,
                                    &client_turn_id,
                                    &evt_tx,
                                )
                                .await;
                            }
                            }
                        }
                    }
                    DriverCommand::AnswerQuestion { request_id, answers } => {
                        if let Some(pq) = pending_questions.remove(&request_id) {
                            let mut ans_map = serde_json::Map::new();
                            for (idx, qid) in pq.question_ids.iter().enumerate() {
                                let selected = answers.get(idx).cloned().unwrap_or_default();
                                ans_map.insert(qid.clone(), json!({ "answers": selected }));
                            }
                            let resp = json!({
                                "id": pq.rpc_id,
                                "result": { "answers": ans_map }
                            });
                            let _ = shim.write_stdin_line(resp.to_string()).await;
                            emit_codex_post_gate_status(
                                &pending_approvals,
                                &pending_questions,
                                &pending_synthetic_plan_gate,
                                &mut pending_gate_order,
                                &client_turn_id,
                                &evt_tx,
                            )
                            .await;
                        }
                    }
                    DriverCommand::ConfirmUncertainPrompt {
                        turn_id,
                        message_id,
                        dispatched_after_seq,
                        mut receipt,
                    } => {
                        let mut promoted = false;
                        match crate::driver::resolve_confirm_uncertain_prompt(
                            &mut uncertain_prompts,
                            &cfg.shim_socket,
                            &shim,
                            &turn_id,
                            &message_id,
                            dispatched_after_seq,
                            last_seen_frame_seq,
                        )
                        .await
                        {
                            crate::driver::ConfirmUncertainOutcome::PromoteNow(u) => {
                                promoted = true;
                                seen_prompt_ids.record(u.message_id.as_deref());
                                if u.is_mid_turn_inject {
                                    active_turn_message_ids.extend(u.message_ids.iter().cloned());
                                    let target_tid = client_turn_id
                                        .clone()
                                        .or_else(|| native_turn_id.clone())
                                        .unwrap_or(u.turn_id);
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &target_tid,
                                        &u.message_ids,
                                        AgentMessageDeliveryStatus::Dispatched,
                                        None,
                                    )
                                    .await;
                                } else {
                                    had_plan_collaboration_mode = u.codex_next_had_plan_collab;
                                    pending_turn_start_rpc_id = u.rpc_u64;
                                    client_turn_id = Some(u.turn_id.clone());
                                    active_turn_message_ids = u.message_ids;
                                    msg_accum.clear();
                                    thought_accum.clear();
                                    crate::driver::emit_turn_running_dispatched(
                                        &evt_tx,
                                        &u.turn_id,
                                        u.message_id,
                                        &active_turn_message_ids,
                                    )
                                    .await;
                                }
                                if !crate::driver::drain_pending_attribution_or_fail_closed(
                                    "Codex",
                                    &cfg.agent_id,
                                    "confirm",
                                    &mut pending_attribution_frames,
                                    &mut ready_replay_frames,
                                    None,
                                    Some(&mut receipt),
                                    &evt_tx,
                                )
                                .await
                                {
                                    break;
                                }
                            }
                            crate::driver::ConfirmUncertainOutcome::DeferUntilAfterSeq(_) => {
                                if !crate::driver::drain_pending_attribution_or_fail_closed(
                                    "Codex",
                                    &cfg.agent_id,
                                    "deferred",
                                    &mut pending_attribution_frames,
                                    &mut ready_replay_frames,
                                    None,
                                    Some(&mut receipt),
                                    &evt_tx,
                                )
                                .await
                                {
                                    break;
                                }
                            }
                            crate::driver::ConfirmUncertainOutcome::NotFound => {}
                        }
                        if let Some(r) = receipt {
                            r.resolve(promoted);
                        }
                    }
                    DriverCommand::QueryWriteStatus { keys, receipt } => {
                        let res = shim
                            .query_write_status_in_band(&keys, std::time::Duration::from_millis(500))
                            .await
                            .ok();
                        receipt.resolve(res);
                    }
                    DriverCommand::Shutdown => {
                        let _ = shim.kill().await;
                        break;
                    }
                }
            }

            maybe_frame = async {
                if !ready_replay_frames.is_empty() || reattach_ready_before_rx {
                    None
                } else {
                    shim.rx.recv().await
                }
            } => {
                let maybe_frame = match crate::driver::resolve_next_shim_frame(
                    "Codex",
                    &cfg.agent_id,
                    &cfg.persisted_reattach_state.shim_generation_id,
                    shim.shim_instance_id(),
                    last_seen_frame_seq,
                    reattach_ready_before_rx,
                    maybe_frame,
                    &mut pending_attribution_frames,
                    &mut ready_replay_frames,
                    &mut reattach_merger,
                    &evt_tx,
                )
                .await
                {
                    crate::driver::NextShimFrameAction::Frame(f) => Some(f),
                    crate::driver::NextShimFrameAction::Skip => continue,
                    crate::driver::NextShimFrameAction::Eof => None,
                    crate::driver::NextShimFrameAction::FatalFailClosed => break,
                };
                let Some(frame) = maybe_frame else {
                    if !pending_attribution_frames.is_empty() {
                        match crate::driver::check_pending_attribution_buffer(
                            &mut uncertain_prompts,
                            &cfg.shim_socket,
                            &shim,
                        )
                        .await
                        {
                            crate::driver::PendingBufferCheck::FlushAndReplay {
                                promote_without_seq,
                            } => {
                                if let Some(u) = promote_without_seq {
                                    seen_prompt_ids.record(u.message_id.as_deref());
                                    had_plan_collaboration_mode = u.codex_next_had_plan_collab;
                                    pending_turn_start_rpc_id = u.rpc_u64;
                                    client_turn_id = Some(u.turn_id.clone());
                                    active_turn_message_ids = u.message_ids;
                                    msg_accum.clear();
                                    thought_accum.clear();
                                    crate::driver::emit_turn_running_dispatched(
                                        &evt_tx,
                                        &u.turn_id,
                                        u.message_id,
                                        &active_turn_message_ids,
                                    )
                                    .await;
                                }
                                if pending_attribution_frames
                                    .drain_into_replay(
                                        &mut ready_replay_frames,
                                        Some(ShimFrame::Exited { code: None }),
                                    )
                                    .is_ok()
                                {
                                    continue;
                                }
                                pending_attribution_frames.preserve_on_exit(&uncertain_prompts, None);
                            }
                            crate::driver::PendingBufferCheck::StillUnknownDefer => {
                                pending_attribution_frames.preserve_on_exit(&uncertain_prompts, None);
                            }
                        }
                    }
                    ready_replay_frames.clear();
                    collab_subagents
                        .settle_all_running(ProviderSubagentStatus::Failed, &evt_tx)
                        .await;
                    let active_tid = client_turn_id.clone().or_else(|| native_turn_id.clone());
                    crate::driver::drop_all_pending_and_active_prompts(
                        &evt_tx,
                        active_tid.as_deref(),
                        &mut active_turn_message_ids,
                        &mut pending_human_steers,
                        &mut pending_interrupt_replacement,
                        &mut queued_prompts,
                    )
                    .await;
                    break;
                };
                if !pending_attribution_frames.is_empty() {
                    let check_outcome = if matches!(frame, ShimFrame::Exited { .. }) {
                        crate::driver::check_pending_attribution_buffer(
                            &mut uncertain_prompts,
                            &cfg.shim_socket,
                            &shim,
                        )
                        .await
                    } else {
                        crate::driver::check_pending_attribution_buffer_throttled(
                            &mut uncertain_prompts,
                            &mut pending_attribution_frames,
                            &cfg.shim_socket,
                            &shim,
                        )
                        .await
                    };
                    match check_outcome
                    {
                        crate::driver::PendingBufferCheck::StillUnknownDefer => {
                            if let ShimFrame::Exited { code } = frame {
                                pending_attribution_frames.preserve_on_exit(&uncertain_prompts, code);
                            } else {
                                if !crate::driver::push_pending_attribution_or_fail_closed(
                                    "Codex",
                                    &cfg.agent_id,
                                    &mut pending_attribution_frames,
                                    &mut ready_replay_frames,
                                    frame,
                                    &evt_tx,
                                )
                                .await
                                {
                                    break;
                                }
                                continue;
                            }
                        }
                        crate::driver::PendingBufferCheck::FlushAndReplay {
                            promote_without_seq,
                        } => {
                            if let Some(u) = promote_without_seq {
                                seen_prompt_ids.record(u.message_id.as_deref());
                                had_plan_collaboration_mode = u.codex_next_had_plan_collab;
                                pending_turn_start_rpc_id = u.rpc_u64;
                                client_turn_id = Some(u.turn_id.clone());
                                active_turn_message_ids = u.message_ids;
                                msg_accum.clear();
                                thought_accum.clear();
                                crate::driver::emit_turn_running_dispatched(
                                    &evt_tx,
                                    &u.turn_id,
                                    u.message_id,
                                    &active_turn_message_ids,
                                )
                                .await;
                            }
                            if !crate::driver::drain_pending_attribution_or_fail_closed(
                                "Codex",
                                &cfg.agent_id,
                                "frame",
                                &mut pending_attribution_frames,
                                &mut ready_replay_frames,
                                Some(frame),
                                None,
                                &evt_tx,
                            )
                            .await
                            {
                                break;
                            }
                            continue;
                        }
                    }
                }
                let frame_seq = frame.seq();
                if !matches!(frame, ShimFrame::StdoutLine { .. }) {
                    pending_frame_boundary = frame_seq;
                    if let Some(seq) = pending_frame_boundary {
                        last_seen_frame_seq = last_seen_frame_seq.max(seq);
                        crate::driver::emit_shim_frame_begin(&evt_tx, seq).await;
                    }
                }
                match frame {
                    ShimFrame::StdoutLine { line, .. } => {
                        let parsed_pre = serde_json::from_str::<Value>(&line).ok();
                        if client_turn_id.is_none()
                            && native_turn_id.is_none()
                            && uncertain_prompts.has_new_turn()
                            && let Some(ref val_pre) = parsed_pre
                        {
                            let rpc_id_pre = val_pre.get("id").and_then(|v| v.as_u64());
                            let method_pre = val_pre.get("method").and_then(|v| v.as_str());
                            let needs_frame_attr = (rpc_id_pre.is_some()
                                && method_pre.is_some())
                                || (rpc_id_pre.is_none()
                                    && method_pre.is_some_and(|m| {
                                        m.starts_with("turn/") || m.starts_with("item/")
                                    }));
                            if needs_frame_attr {
                                match crate::driver::resolve_uncertain_prompt_for_frame(
                                    &mut uncertain_prompts,
                                    &cfg.shim_socket,
                                    &shim,
                                    frame_seq,
                                )
                                .await
                                {
                                    crate::driver::UncertainFrameResolution::DeferAttribution => {
                                        if let Err(err) =
                                            pending_attribution_frames.push_stdout(frame_seq, line)
                                        {
                                            tracing::warn!(
                                                agent_id = %cfg.agent_id,
                                                error = %err,
                                                "Codex PendingAttributionBuffer spill failed (fail-closed)"
                                            );
                                            pending_attribution_frames.clear();
                                            ready_replay_frames.clear();
                                            let _ = evt_tx
                                                .send(DriverEvent::Notice { level: "error".into(), message: format!(
                                                    "Pending attribution spill failed (fail-closed): {err}"
                                                ) })
                                                .await;
                                            let _ = evt_tx
                                                .send(DriverEvent::Exited { code: None })
                                                .await;
                                            break;
                                        }
                                        continue;
                                    }
                                    crate::driver::UncertainFrameResolution::Promote(u) => {
                                        seen_prompt_ids.record(u.message_id.as_deref());
                                        had_plan_collaboration_mode =
                                            u.codex_next_had_plan_collab;
                                        pending_turn_start_rpc_id = u.rpc_u64;
                                        client_turn_id = Some(u.turn_id.clone());
                                        active_turn_message_ids = u.message_ids;
                                        msg_accum.clear();
                                        thought_accum.clear();
                                        emit_turn_activated(&evt_tx, &u.turn_id, u.message_id)
                                            .await;
                                        let _ = evt_tx
                                            .send(DriverEvent::StatusChanged(
                                                AgentStatus::Running {
                                                    turn_id: u.turn_id.clone(),
                                                },
                                            ))
                                            .await;
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &u.turn_id,
                                            &active_turn_message_ids,
                                            AgentMessageDeliveryStatus::Dispatched,
                                            None,
                                        )
                                        .await;
                                    }
                                    crate::driver::UncertainFrameResolution::AttributeToPriorTurn => {}
                                }
                            }
                        }
                        pending_frame_boundary = frame_seq;
                        if let Some(seq) = pending_frame_boundary {
                            last_seen_frame_seq = last_seen_frame_seq.max(seq);
                            crate::driver::emit_shim_frame_begin(&evt_tx, seq).await;
                        }
                        if let Some(switched) = reattach_router
                            .take_turn_for_frame(pending_frame_boundary, client_turn_id.as_deref())
                        {
                            let already = switched.prompt;
                            if switched.historical_recovery {
                                if !active_turn_is_historical_recovery
                                    && let Some(live_tid) = client_turn_id.take()
                                {
                                    suspended_live_turn = Some(SuspendedCodexLiveTurn {
                                        client_turn_id: live_tid,
                                        native_turn_id: native_turn_id.take(),
                                        message_ids: std::mem::take(&mut active_turn_message_ids),
                                        msg_accum: std::mem::take(&mut msg_accum),
                                        thought_accum: std::mem::take(&mut thought_accum),
                                        reattach_guard: std::mem::take(&mut reattach_guard),
                                        deferred_open_segments: std::mem::take(
                                            &mut deferred_open_segments,
                                        ),
                                    });
                                }
                                pending_interrupt_on_turn_started = false;
                                active_turn_is_historical_recovery = true;
                                active_turn_message_ids = already.message_ids;
                                client_turn_id = Some(already.turn_id.clone());
                                hydrate_codex_turn_open_segments(
                                    &mut msg_accum,
                                    &mut reattach_guard,
                                    &mut deferred_open_segments,
                                    &already.turn_id,
                                    boot_seq,
                                    &mut historical_open_segments,
                                );
                                thought_accum.clear();
                                emit_turn_activated(&evt_tx, &already.turn_id, already.message_id)
                                    .await;
                            } else {
                                pending_interrupt_on_turn_started = false;
                                active_turn_is_historical_recovery = false;
                                if suspended_live_turn
                                    .as_ref()
                                    .is_some_and(|s| s.client_turn_id == already.turn_id)
                                    && let Some(suspended) = suspended_live_turn.take()
                                {
                                    client_turn_id = Some(suspended.client_turn_id);
                                    native_turn_id = suspended.native_turn_id;
                                    active_turn_message_ids = if !suspended.message_ids.is_empty() {
                                        suspended.message_ids
                                    } else {
                                        already.message_ids
                                    };
                                    msg_accum = suspended.msg_accum;
                                    thought_accum = suspended.thought_accum;
                                    reattach_guard = suspended.reattach_guard;
                                    deferred_open_segments = suspended.deferred_open_segments;
                                } else {
                                    active_turn_message_ids = already.message_ids;
                                    client_turn_id = Some(already.turn_id.clone());
                                    hydrate_codex_turn_open_segments(
                                        &mut msg_accum,
                                        &mut reattach_guard,
                                        &mut deferred_open_segments,
                                        &already.turn_id,
                                        boot_seq,
                                        &mut historical_open_segments,
                                    );
                                    thought_accum.clear();
                                }
                                emit_turn_activated(&evt_tx, &already.turn_id, already.message_id)
                                    .await;
                                let _ = evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Running {
                                        turn_id: already.turn_id.clone(),
                                    }))
                                    .await;
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &already.turn_id,
                                    &active_turn_message_ids,
                                    AgentMessageDeliveryStatus::Dispatched,
                                    None,
                                )
                                .await;
                            }
                        }
                        let Ok(val) = serde_json::from_str::<Value>(&line) else { continue; };
                        let raw_rpc_id = val
                            .get("id")
                            .filter(|v| v.is_number() || v.is_string())
                            .cloned();
                        let rpc_id = raw_rpc_id.as_ref().and_then(Value::as_u64);
                        let method = val.get("method").and_then(|v| v.as_str());

                        if let (Some(id_val), Some(m)) = (raw_rpc_id, method) {
                            // Server -> Client interactive RPC request
                            pending_fallback_settlement = None;
                            handle_codex_server_request(
                                &id_val,
                                m,
                                &val["params"],
                                &mode,
                                &client_turn_id,
                                pending_frame_boundary,
                                &tool_detail_cache,
                                &shim,
                                &mut pending_approvals,
                                &mut pending_questions,
                                &mut pending_gate_order,
                                &resolved_perms,
                                &evt_tx,
                            )
                            .await;
                        } else if rpc_id.is_none()
                            && val.get("id").is_none_or(Value::is_null)
                            && let Some(m) = method
                        {
                            if m == "serverRequest/resolved"
                                && codex_notification_matches_thread(&val["params"], &thread_id)
                                && let Some(req_rpc_id) = val["params"]
                                    .get("requestId")
                                    .or_else(|| val["params"].get("request_id"))
                                    .filter(|v| v.is_number() || v.is_string())
                            {
                                let before_a = pending_approvals.len();
                                let before_q = pending_questions.len();
                                pending_approvals.retain(|_, app| &app.rpc_id != req_rpc_id);
                                pending_questions.retain(|_, pq| &pq.rpc_id != req_rpc_id);
                                if pending_approvals.len() != before_a
                                    || pending_questions.len() != before_q
                                {
                                    emit_codex_post_gate_status(
                                        &pending_approvals,
                                        &pending_questions,
                                        &pending_synthetic_plan_gate,
                                        &mut pending_gate_order,
                                        &client_turn_id,
                                        &evt_tx,
                                    )
                                    .await;
                                }
                                continue;
                            }
                            if m == "turn/completed"
                                && codex_notification_matches_thread(&val["params"], &thread_id)
                            {
                                if !active_turn_is_historical_recovery {
                                    cancel_pending_codex_approvals_and_questions(
                                        &shim,
                                        &mut pending_approvals,
                                        &mut pending_questions,
                                        &mut pending_gate_order,
                                    )
                                    .await;
                                }
                                if let Some(ref tid) =
                                    client_turn_id.clone().or_else(|| native_turn_id.clone())
                                {
                                    let settled_ids = std::mem::take(&mut active_turn_message_ids);
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        tid,
                                        &settled_ids,
                                        AgentMessageDeliveryStatus::Settled,
                                        None,
                                    )
                                    .await;
                                }
                            }
                            let has_open_gates = !pending_approvals.is_empty()
                                || !pending_questions.is_empty()
                                || pending_synthetic_plan_gate.is_some();
                            let notif_outcome = handle_codex_notification(
                                &cfg.agent_id,
                                &thread_id,
                                m,
                                &val["params"],
                                &mode,
                                active_turn_is_historical_recovery,
                                has_open_gates,
                                pending_frame_boundary,
                                &mut native_turn_id,
                                &mut client_turn_id,
                                &mut thread_observed_active_for_turn,
                                &mut pending_fallback_settlement,
                                &mut collab_subagents,
                                &mut msg_accum,
                                &mut thought_accum,
                                &mut reattach_guard,
                                &mut deferred_open_segments,
                                &mut tool_detail_cache,
                                &mut pending_proposed_plan,
                                &mut pending_synthetic_plan_gate,
                                &mut pending_gate_order,
                                &mut usage_tracker,
                                &evt_tx,
                            )
                            .await;
                            if m == "turn/started"
                                && codex_notification_matches_thread(&val["params"], &thread_id)
                                && pending_interrupt_on_turn_started
                                && let Some(ref nat_tid) = native_turn_id
                            {
                                pending_interrupt_on_turn_started = false;
                                let _ = send_codex_control_rpc(
                                    &shim,
                                    &mut next_id,
                                    &mut rpc_registry,
                                    &evt_tx,
                                    "turn/interrupt",
                                    json!({
                                        "threadId": thread_id,
                                        "turnId": nat_tid
                                    }),
                                )
                                .await;
                            }
                            if notif_outcome == CodexNotificationOutcome::ThreadClosed {
                                if !active_turn_is_historical_recovery {
                                    cancel_pending_codex_approvals_and_questions(
                                        &shim,
                                        &mut pending_approvals,
                                        &mut pending_questions,
                                        &mut pending_gate_order,
                                    )
                                    .await;
                                }
                                if let Some(ref tid) =
                                    client_turn_id.clone().or_else(|| native_turn_id.clone())
                                {
                                    let settled_ids = std::mem::take(&mut active_turn_message_ids);
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        tid,
                                        &settled_ids,
                                        AgentMessageDeliveryStatus::Settled,
                                        None,
                                    )
                                    .await;
                                }
                                native_turn_id = None;
                                client_turn_id = None;
                                pending_turn_start_rpc_id = None;
                                pending_interrupt_on_turn_started = false;
                                thread_observed_active_for_turn = false;
                                pending_fallback_settlement = None;
                                emit_dropped_queued_prompts(
                                    &evt_tx,
                                    None,
                                    &mut pending_human_steers,
                                )
                                .await;
                                emit_dropped_queued_prompts(
                                    &evt_tx,
                                    pending_interrupt_replacement.take(),
                                    &mut queued_prompts,
                                )
                                .await;
                                let _ = evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                        message: "Codex thread closed unexpectedly".into(),
                                        recoverable: true,
                                    }))
                                    .await;
                            } else if notif_outcome == CodexNotificationOutcome::TurnCompleted {
                                let was_historical_recovery =
                                    std::mem::take(&mut active_turn_is_historical_recovery);
                                let replay_still_pending = reattach_router.has_pending_turns()
                                    || (was_historical_recovery
                                        && pending_frame_boundary
                                            .is_some_and(|s| s < reattach_router.reattach_latest_seq()));
                                pending_interrupt_on_turn_started = false;
                                pending_turn_start_rpc_id = None;
                                thread_observed_active_for_turn = false;
                                pending_fallback_settlement = None;
                                active_turn_message_ids.clear();
                                reattach_guard.clear();
                                deferred_open_segments.clear();
                                if pending_synthetic_plan_gate.is_none()
                                    && let Some(already) =
                                        reattach_router.pop_ready_on_turn_end(pending_frame_boundary)
                                {
                                    active_turn_is_historical_recovery = false;
                                    if suspended_live_turn
                                        .as_ref()
                                        .is_some_and(|s| s.client_turn_id == already.turn_id)
                                        && let Some(suspended) = suspended_live_turn.take()
                                    {
                                        client_turn_id = Some(suspended.client_turn_id);
                                        native_turn_id = suspended.native_turn_id;
                                        active_turn_message_ids =
                                            if !suspended.message_ids.is_empty() {
                                                suspended.message_ids
                                            } else {
                                                already.message_ids
                                            };
                                        msg_accum = suspended.msg_accum;
                                        thought_accum = suspended.thought_accum;
                                        reattach_guard = suspended.reattach_guard;
                                        deferred_open_segments = suspended.deferred_open_segments;
                                    } else {
                                        active_turn_message_ids = already.message_ids;
                                        client_turn_id = Some(already.turn_id.clone());
                                        hydrate_codex_turn_open_segments(
                                            &mut msg_accum,
                                            &mut reattach_guard,
                                            &mut deferred_open_segments,
                                            &already.turn_id,
                                            boot_seq,
                                            &mut historical_open_segments,
                                        );
                                        thought_accum.clear();
                                    }
                                    emit_turn_activated(
                                        &evt_tx,
                                        &already.turn_id,
                                        already.message_id,
                                    )
                                    .await;
                                    let _ = evt_tx
                                        .send(DriverEvent::StatusChanged(AgentStatus::Running {
                                            turn_id: already.turn_id.clone(),
                                        }))
                                        .await;
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &already.turn_id,
                                        &active_turn_message_ids,
                                        AgentMessageDeliveryStatus::Dispatched,
                                        None,
                                    )
                                    .await;
                                } else if was_historical_recovery
                                    && !reattach_router.has_pending_turns()
                                    && let Some(suspended) = suspended_live_turn.take()
                                {
                                    client_turn_id = Some(suspended.client_turn_id.clone());
                                    native_turn_id = suspended.native_turn_id;
                                    active_turn_message_ids = suspended.message_ids;
                                    msg_accum = suspended.msg_accum;
                                    thought_accum = suspended.thought_accum;
                                    reattach_guard = suspended.reattach_guard;
                                    deferred_open_segments = suspended.deferred_open_segments;
                                    emit_turn_activated(&evt_tx, &suspended.client_turn_id, None)
                                        .await;
                                } else if pending_synthetic_plan_gate.is_none()
                                    && !replay_still_pending
                                    && let Some(next_q) = pending_interrupt_replacement
                                        .take()
                                        .or_else(|| pending_human_steers.pop_front())
                                        .or_else(|| queued_prompts.pop_front())
                                {
                                    active_turn_message_ids = next_q.message_ids;
                                    if dispatch_codex_turn(
                                        &cfg,
                                        &thread_id,
                                        &mode,
                                        &mut had_plan_collaboration_mode,
                                        &resolved_model,
                                        current_effort,
                                        current_fast_mode,
                                        service_tier_explicitly_controlled,
                                        &next_q.turn_id,
                                        &next_q.prompt,
                                        &mut next_id,
                                        &mut rpc_registry,
                                        &mut pending_turn_start_rpc_id,
                                        &mut client_turn_id,
                                        &mut msg_accum,
                                        &mut thought_accum,
                                        &shim,
                                        &evt_tx,
                                        next_q.message_id.clone(),
                                        Some(next_q.message_id),
                                    )
                                    .await
                                    .is_err()
                                    {
                                        let dropped =
                                            std::mem::take(&mut active_turn_message_ids);
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &next_q.turn_id,
                                            &dropped,
                                            AgentMessageDeliveryStatus::Dropped,
                                            None,
                                        )
                                        .await;
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            None,
                                            &mut pending_human_steers,
                                        )
                                        .await;
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            pending_interrupt_replacement.take(),
                                            &mut queued_prompts,
                                        )
                                        .await;
                                        break;
                                    }
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &next_q.turn_id,
                                        &active_turn_message_ids,
                                        AgentMessageDeliveryStatus::Dispatched,
                                        None,
                                    )
                                    .await;
                                }
                            }
                        } else if let Some(rid) = rpc_id
                            && method.is_none()
                        {
                            let rpc_key = crate::driver::RpcId::Num(rid as i64).as_key();
                            let is_known_control_resp = rpc_registry
                                .consume_control_rpc(&rpc_key, pending_frame_boundary)
                                .await;
                            if !is_known_control_resp
                                && pending_turn_start_rpc_id.is_none()
                                && client_turn_id.is_none()
                                && let Some(u) = uncertain_prompts.take_by_rpc_u64(rid)
                            {
                                seen_prompt_ids.record(u.message_id.as_deref());
                                had_plan_collaboration_mode = u.codex_next_had_plan_collab;
                                pending_turn_start_rpc_id = u.rpc_u64;
                                client_turn_id = Some(u.turn_id.clone());
                                active_turn_message_ids = u.message_ids;
                                msg_accum.clear();
                                thought_accum.clear();
                                emit_turn_activated(&evt_tx, &u.turn_id, u.message_id).await;
                                let _ = evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Running {
                                        turn_id: u.turn_id.clone(),
                                    }))
                                    .await;
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &u.turn_id,
                                    &active_turn_message_ids,
                                    AgentMessageDeliveryStatus::Dispatched,
                                    None,
                                )
                                .await;
                            }
                            let is_turn_start_resp = !is_known_control_resp
                                && pending_turn_start_rpc_id.is_some()
                                && pending_turn_start_rpc_id == Some(rid);
                            if is_turn_start_resp {
                                pending_turn_start_rpc_id = None;
                                rpc_registry
                                    .mark_rpc_resolved(&rpc_key, pending_frame_boundary)
                                    .await;
                            }
                            if let Some(err) = val.get("error").filter(|v| !v.is_null()) {
                                let msg = err
                                    .get("message")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("Codex RPC error")
                                    .to_string();
                                if is_turn_start_resp {
                                    let failed_tid = client_turn_id.take();
                                    native_turn_id = None;
                                    pending_interrupt_on_turn_started = false;
                                    thread_observed_active_for_turn = false;
                                    pending_fallback_settlement = None;
                                    msg_accum.clear();
                                    thought_accum.clear();
                                    let dropped_ids = std::mem::take(&mut active_turn_message_ids);
                                    if let Some(ref tid) = failed_tid {
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            tid,
                                            &dropped_ids,
                                            AgentMessageDeliveryStatus::Dropped,
                                            None,
                                        )
                                        .await;
                                    }
                                    if pending_synthetic_plan_gate.is_none()
                                        && let Some(next_q) = pending_interrupt_replacement
                                            .take()
                                            .or_else(|| pending_human_steers.pop_front())
                                            .or_else(|| queued_prompts.pop_front())
                                    {
                                        active_turn_message_ids = next_q.message_ids;
                                        if dispatch_codex_turn(
                                            &cfg,
                                            &thread_id,
                                            &mode,
                                            &mut had_plan_collaboration_mode,
                                            &resolved_model,
                                            current_effort,
                                            current_fast_mode,
                                            service_tier_explicitly_controlled,
                                            &next_q.turn_id,
                                            &next_q.prompt,
                                            &mut next_id,
                                            &mut rpc_registry,
                                            &mut pending_turn_start_rpc_id,
                                            &mut client_turn_id,
                                            &mut msg_accum,
                                            &mut thought_accum,
                                            &shim,
                                            &evt_tx,
                                            next_q.message_id.clone(),
                                            Some(next_q.message_id),
                                        )
                                        .await
                                        .is_err()
                                        {
                                            let dropped =
                                                std::mem::take(&mut active_turn_message_ids);
                                            emit_prompt_delivery(
                                                &evt_tx,
                                                &next_q.turn_id,
                                                &dropped,
                                                AgentMessageDeliveryStatus::Dropped,
                                                None,
                                            )
                                            .await;
                                            emit_dropped_queued_prompts(
                                                &evt_tx,
                                                None,
                                                &mut pending_human_steers,
                                            )
                                            .await;
                                            emit_dropped_queued_prompts(
                                                &evt_tx,
                                                pending_interrupt_replacement.take(),
                                                &mut queued_prompts,
                                            )
                                            .await;
                                            break;
                                        }
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &next_q.turn_id,
                                            &active_turn_message_ids,
                                            AgentMessageDeliveryStatus::Dispatched,
                                            None,
                                        )
                                        .await;
                                    } else {
                                        let _ = evt_tx
                                            .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                                message: msg,
                                                recoverable: true,
                                            }))
                                            .await;
                                    }
                                } else if !msg.contains("no active turn") {
                                    let _ = evt_tx
                                        .send(DriverEvent::Notice {
                                            level: "error".into(),
                                            message: msg,
                                        })
                                        .await;
                                }
                            } else if is_turn_start_resp
                                && native_turn_id.is_none()
                                && let Some(tid) =
                                    val.pointer("/result/turn/id").and_then(|v| v.as_str())
                            {
                                native_turn_id = Some(tid.to_string());
                                thread_observed_active_for_turn = true;
                                pending_fallback_settlement = None;
                                if pending_interrupt_on_turn_started {
                                    pending_interrupt_on_turn_started = false;
                                    let _ = send_codex_control_rpc(
                                        &shim,
                                        &mut next_id,
                                        &mut rpc_registry,
                                        &evt_tx,
                                        "turn/interrupt",
                                        json!({
                                            "threadId": thread_id,
                                            "turnId": tid
                                        }),
                                    )
                                    .await;
                                }
                            }
                        }
                    }
                    ShimFrame::Exited { code } => {
                        let sub_term = if code.is_some_and(|c| c != 0) {
                            ProviderSubagentStatus::Failed
                        } else {
                            ProviderSubagentStatus::Completed
                        };
                        collab_subagents.settle_all_running(sub_term, &evt_tx).await;
                        emit_dropped_queued_prompts(&evt_tx, None, &mut pending_human_steers)
                            .await;
                        emit_dropped_queued_prompts(
                            &evt_tx,
                            pending_interrupt_replacement.take(),
                            &mut queued_prompts,
                        )
                        .await;
                        if let Some(ref tid) =
                            client_turn_id.clone().or_else(|| native_turn_id.clone())
                        {
                            let active_ids = std::mem::take(&mut active_turn_message_ids);
                            emit_prompt_delivery(
                                &evt_tx,
                                tid,
                                &active_ids,
                                AgentMessageDeliveryStatus::Dropped,
                                None,
                            )
                            .await;
                        }
                        let _ = evt_tx.send(DriverEvent::Exited { code }).await;
                        if let Some(seq) = pending_frame_boundary.take()
                            && pending_attribution_frames
                                .oldest_seq()
                                .is_none_or(|min_seq| seq < min_seq)
                        {
                            cfg.shim_seq_tracker.fetch_max(seq, Ordering::Relaxed);
                            emit_shim_frame_boundary(&evt_tx, seq).await;
                        }
                        break;
                    }
                    _ => {}
                }
            }
        }
    }
}

async fn wait_codex_id_response(
    shim: &mut orbit_shim::ShimClient,
    expected_id: u64,
    shim_seq_tracker: &std::sync::atomic::AtomicU64,
) -> Result<Value, String> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    loop {
        let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
        if rem.is_zero() {
            return Err(format!("Codex RPC #{expected_id} timed out"));
        }
        match tokio::time::timeout(rem, shim.rx.recv()).await {
            Ok(Some(frame)) => {
                if let Some(seq) = frame.seq() {
                    shim_seq_tracker.fetch_max(seq, Ordering::Relaxed);
                }
                match frame {
                    ShimFrame::StdoutLine { line, .. } => {
                        let Ok(val) = serde_json::from_str::<Value>(&line) else {
                            continue;
                        };
                        if val.get("method").is_none()
                            && val.get("id").and_then(|v| v.as_u64()) == Some(expected_id)
                        {
                            if let Some(err) = val.get("error").filter(|v| !v.is_null()) {
                                return Err(err.to_string());
                            }
                            return Ok(val.get("result").cloned().unwrap_or(Value::Null));
                        }
                    }
                    ShimFrame::Exited { code } => {
                        return Err(format!("codex app-server exited early ({code:?})"));
                    }
                    _ => {}
                }
            }
            _ => return Err("codex shim closed".into()),
        }
    }
}

fn codex_thread_mode_strings(
    mode: &SessionMode,
    strict_tool_gating: bool,
) -> (&'static str, &'static str) {
    match mode {
        SessionMode::FullAccess => ("never", "danger-full-access"),
        SessionMode::Plan => ("on-request", "read-only"),
        // Auto (Guardian) keeps approval policy `on-request` (or `untrusted` when Orbit Deny
        // rules / PreToolUse hooks must intercept built-in safe shell commands) so Orbit's
        // daemon classifies requests.
        SessionMode::Auto => (
            if strict_tool_gating {
                "untrusted"
            } else {
                "on-request"
            },
            "workspace-write",
        ),
        _ => (
            if strict_tool_gating {
                "untrusted"
            } else {
                "on-request"
            },
            "workspace-write",
        ),
    }
}

fn codex_turn_policies(
    mode: &SessionMode,
    extra_dirs: &[PathBuf],
    strict_tool_gating: bool,
) -> (&'static str, Value) {
    let writable_roots: Vec<String> = extra_dirs
        .iter()
        .map(|p| p.to_string_lossy().to_string())
        .collect();
    let policy_str = if strict_tool_gating {
        "untrusted"
    } else {
        "on-request"
    };
    match mode {
        SessionMode::FullAccess => ("never", json!({ "type": "dangerFullAccess" })),
        SessionMode::Plan => ("on-request", json!({ "type": "readOnly" })),
        SessionMode::Auto
        | SessionMode::Default
        | SessionMode::AcceptEdits
        | SessionMode::Custom(_) => (
            policy_str,
            json!({
                "type": "workspaceWrite",
                "networkAccess": false,
                "writableRoots": writable_roots,
                "excludeSlashTmp": false,
                "excludeTmpdirEnvVar": false
            }),
        ),
    }
}

/// Unified pre-write persistence + send path for Codex runtime control RPCs (`turn/interrupt`,
/// etc.) (`R36-03`): atomically reserves a monotonic ID in `shim_rpc_id_watermarks` and persists a
/// `Control` row in `shim_rpc_bindings` BEFORE writing any bytes to `shim.stdin`.
async fn send_codex_control_rpc(
    shim: &orbit_shim::ShimClient,
    next_id: &mut u64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    evt_tx: &mpsc::Sender<DriverEvent>,
    method: &str,
    params: Value,
) -> Result<u64, String> {
    let mut next_i64 = (*next_id).max(1) as i64;
    let (alloc_id, rpc_key) = match rpc_registry
        .allocate_and_persist_control_rpc(&mut next_i64, method)
        .await
    {
        Ok(pair) => pair,
        Err(err) => {
            let _ = evt_tx
                .send(DriverEvent::Notice {
                    level: "error".into(),
                    message: format!("Failed to persist Codex {method} RPC binding: {err}"),
                })
                .await;
            return Err(err);
        }
    };
    *next_id = next_i64.max(1) as u64;
    let req_id = alloc_id.max(1) as u64;
    let req = json!({
        "id": req_id,
        "method": method,
        "params": params,
    });
    if let Err(err) = shim.write_stdin_line(req.to_string()).await {
        if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
            rpc_registry.rollback_control_rpc(&rpc_key).await;
        }
        let msg = format!("Failed to send Codex {method} to shim stdin: {err}");
        let _ = evt_tx
            .send(DriverEvent::Notice {
                level: "error".into(),
                message: msg.clone(),
            })
            .await;
        return Err(msg);
    }
    Ok(req_id)
}

#[allow(clippy::too_many_arguments)]
async fn dispatch_codex_turn(
    cfg: &SessionLaunchConfig,
    thread_id: &str,
    mode: &SessionMode,
    had_plan_collaboration_mode: &mut bool,
    resolved_model: &Option<String>,
    current_effort: Option<ReasoningEffort>,
    fast_mode: bool,
    service_tier_explicitly_controlled: bool,
    turn_id: &str,
    prompt: &str,
    next_id: &mut u64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    pending_turn_start_rpc_id: &mut Option<u64>,
    client_turn_id: &mut Option<String>,
    msg_accum: &mut HashMap<String, String>,
    thought_accum: &mut HashMap<String, String>,
    shim: &orbit_shim::ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    shim_idempotency_key: Option<String>,
    emit_turn_activated_message_id: Option<Option<String>>,
) -> Result<(), ()> {
    dispatch_codex_turn_inner(
        cfg,
        thread_id,
        mode,
        had_plan_collaboration_mode,
        resolved_model,
        current_effort,
        fast_mode,
        service_tier_explicitly_controlled,
        turn_id,
        prompt,
        next_id,
        rpc_registry,
        pending_turn_start_rpc_id,
        client_turn_id,
        msg_accum,
        thought_accum,
        shim,
        evt_tx,
        shim_idempotency_key,
        emit_turn_activated_message_id,
        None,
        None,
        None,
        None,
    )
    .await
    .map_err(|_| ())
}

#[allow(clippy::too_many_arguments)]
async fn dispatch_codex_turn_inner(
    cfg: &SessionLaunchConfig,
    thread_id: &str,
    mode: &SessionMode,
    had_plan_collaboration_mode: &mut bool,
    resolved_model: &Option<String>,
    current_effort: Option<ReasoningEffort>,
    fast_mode: bool,
    service_tier_explicitly_controlled: bool,
    turn_id: &str,
    prompt: &str,
    next_id: &mut u64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    pending_turn_start_rpc_id: &mut Option<u64>,
    client_turn_id: &mut Option<String>,
    msg_accum: &mut HashMap<String, String>,
    thought_accum: &mut HashMap<String, String>,
    shim: &orbit_shim::ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    shim_idempotency_key: Option<String>,
    emit_turn_activated_message_id: Option<Option<String>>,
    delivery_receipt: Option<&crate::driver::PromptDeliveryReceipt>,
    reused_rpc_id: Option<u64>,
    out_rpc_id: Option<&mut Option<u64>>,
    out_next_plan_collab: Option<&mut bool>,
) -> Result<(), orbit_shim::ShimError> {
    let input_items =
        build_codex_input_items_async(prompt.to_string(), cfg.attachments_dir.clone()).await;

    let explicit_default_collab =
        *had_plan_collaboration_mode && !matches!(mode, SessionMode::Plan);
    let mut next_had_plan_collab = *had_plan_collaboration_mode;
    if matches!(mode, SessionMode::Plan) {
        next_had_plan_collab = true;
    }

    let method_str = if prompt.trim() == "/compact" {
        "thread/compact/start"
    } else {
        "turn/start"
    };
    let mut next_i64 = (*next_id).max(1) as i64;
    let (allocated_i64, req_rpc_key) = rpc_registry
        .allocate_or_reuse_prompt_rpc(
            &mut next_i64,
            reused_rpc_id.map(|id| id as i64),
            turn_id,
            method_str,
        )
        .await
        .map_err(|e| orbit_shim::ShimError::Io(std::io::Error::other(e)))?;
    *next_id = next_i64.max(1) as u64;
    let req_id: u64 = allocated_i64.max(1) as u64;
    if let Some(slot) = out_rpc_id {
        *slot = Some(req_id);
    }
    let req_line = if prompt.trim() == "/compact" {
        json!({"id":req_id,"method":"thread/compact/start","params":{"threadId":thread_id}})
            .to_string()
    } else {
        let params = build_codex_turn_start_params(
            cfg,
            thread_id,
            mode,
            explicit_default_collab,
            resolved_model,
            current_effort,
            fast_mode,
            service_tier_explicitly_controlled,
            Value::Array(input_items),
        );
        if explicit_default_collab && params.get("collaborationMode").is_some() {
            next_had_plan_collab = false;
        }
        json!({
            "id": req_id,
            "method": "turn/start",
            "params": params
        })
        .to_string()
    };
    if let Some(slot) = out_next_plan_collab {
        *slot = next_had_plan_collab;
    }

    // R15-01 / R16-01 / R22-01: Write the JSON-RPC prompt to the shim with stable
    // `idempotency_key` AND child-pipe confirmation STRICTLY BEFORE acknowledging
    // `delivery_receipt` or emitting `TurnActivated` / `StatusChanged(Running)`.
    if let Err(err) = crate::driver::write_prompt_to_shim(
        shim,
        req_line,
        shim_idempotency_key.clone(),
        Some(turn_id.to_string()),
    )
    .await
    {
        if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
            rpc_registry
                .rollback_prompt_rpc(turn_id, &req_rpc_key)
                .await;
        }
        return Err(err);
    }

    *had_plan_collaboration_mode = next_had_plan_collab;
    *pending_turn_start_rpc_id = Some(req_id);
    *client_turn_id = Some(turn_id.to_string());
    msg_accum.clear();
    thought_accum.clear();
    if let Some(receipt) = delivery_receipt {
        receipt
            .acknowledge_on(shim_idempotency_key, evt_tx, turn_id)
            .await;
    } else if let Some(msg_id_opt) = emit_turn_activated_message_id {
        emit_turn_activated(evt_tx, turn_id, msg_id_opt).await;
    }
    let _ = evt_tx
        .send(DriverEvent::StatusChanged(AgentStatus::Running {
            turn_id: turn_id.to_string(),
        }))
        .await;
    Ok(())
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
struct CodexUsageBreakdown {
    /// Total prompt/input tokens reported by Codex (includes cached input tokens).
    raw_input_tokens: u64,
    /// Output tokens reported by Codex (already includes reasoning output tokens).
    output_tokens: u64,
    /// Cached portion of `raw_input_tokens`.
    cache_read_tokens: u64,
}

impl CodexUsageBreakdown {
    fn from_value(u: &Value) -> Option<Self> {
        let raw_input_tokens = u
            .get("inputTokens")
            .or_else(|| u.get("input_tokens"))
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        let output_tokens = u
            .get("outputTokens")
            .or_else(|| u.get("output_tokens"))
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        let cache_read_tokens = u
            .get("cachedInputTokens")
            .or_else(|| u.get("cached_input_tokens"))
            .or_else(|| u.get("cache_read_tokens"))
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        if raw_input_tokens == 0 && output_tokens == 0 && cache_read_tokens == 0 {
            return None;
        }
        Some(Self {
            raw_input_tokens,
            output_tokens,
            cache_read_tokens,
        })
    }

    fn is_non_zero(self) -> bool {
        self.raw_input_tokens > 0 || self.output_tokens > 0 || self.cache_read_tokens > 0
    }

    fn saturating_add(self, rhs: Self) -> Self {
        Self {
            raw_input_tokens: self.raw_input_tokens.saturating_add(rhs.raw_input_tokens),
            output_tokens: self.output_tokens.saturating_add(rhs.output_tokens),
            cache_read_tokens: self.cache_read_tokens.saturating_add(rhs.cache_read_tokens),
        }
    }

    fn delta_since(self, prev: Self) -> Self {
        if self.raw_input_tokens < prev.raw_input_tokens || self.output_tokens < prev.output_tokens
        {
            return self;
        }
        Self {
            raw_input_tokens: self.raw_input_tokens.saturating_sub(prev.raw_input_tokens),
            output_tokens: self.output_tokens.saturating_sub(prev.output_tokens),
            cache_read_tokens: self
                .cache_read_tokens
                .saturating_sub(prev.cache_read_tokens),
        }
    }

    fn uncached_input_tokens(self) -> u64 {
        self.raw_input_tokens.saturating_sub(self.cache_read_tokens)
    }
}

/// Tracks Codex per-turn token usage across multi-step tool loops so exactly one
/// `DriverEvent::TurnUsage` is emitted per completed turn with accurate turn delta
/// and instantaneous single-call prompt occupancy.
#[derive(Debug, Default)]
struct CodexTurnUsageTracker {
    prev_total: Option<CodexUsageBreakdown>,
    latest_total: Option<CodexUsageBreakdown>,
    accum_last: CodexUsageBreakdown,
    last_call_prompt_tokens: Option<u64>,
    context_window_tokens: Option<u64>,
    model: Option<String>,
}

impl CodexTurnUsageTracker {
    fn on_token_usage_updated(&mut self, params: &Value) {
        if let Some(m) = params
            .get("model")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
        {
            self.model = Some(m.to_string());
        }
        if let Some(window) = params
            .pointer("/tokenUsage/modelContextWindow")
            .or_else(|| params.pointer("/token_usage/model_context_window"))
            .or_else(|| params.pointer("/info/model_context_window"))
            .or_else(|| params.get("modelContextWindow"))
            .or_else(|| params.get("model_context_window"))
            .and_then(|v| v.as_u64())
            .filter(|&w| w > 0)
        {
            self.context_window_tokens = Some(window);
        }
        let total = params
            .pointer("/tokenUsage/total")
            .or_else(|| params.pointer("/token_usage/total"))
            .or_else(|| params.get("total"))
            .and_then(CodexUsageBreakdown::from_value);
        let last = params
            .pointer("/tokenUsage/last")
            .or_else(|| params.pointer("/token_usage/last"))
            .or_else(|| params.get("last"))
            .and_then(CodexUsageBreakdown::from_value);

        if self.prev_total.is_none()
            && self.latest_total.is_none()
            && let (Some(t), Some(l)) = (total, last)
        {
            self.prev_total = Some(t.delta_since(l));
        }
        if let Some(l) = last {
            if l.raw_input_tokens > 0 {
                self.last_call_prompt_tokens = Some(l.raw_input_tokens);
            }
            if total.is_none() {
                self.accum_last = self.accum_last.saturating_add(l);
            }
        }
        if let Some(t) = total {
            self.latest_total = Some(t);
        }
    }

    fn finalize_turn(&mut self, params: &Value) -> Option<DriverEvent> {
        let completed_usage = params
            .pointer("/turn/usage")
            .or_else(|| params.get("usage"))
            .and_then(CodexUsageBreakdown::from_value);
        let model = params
            .pointer("/turn/model")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(ToOwned::to_owned)
            .or_else(|| self.model.take());

        let latest_total = self.latest_total.take();
        let accum_last = std::mem::take(&mut self.accum_last);
        let last_call_prompt_tokens = self.last_call_prompt_tokens.take();
        let context_window_tokens = self.context_window_tokens;

        let breakdown = if let Some(u) = completed_usage {
            if let Some(t) = latest_total {
                self.prev_total = Some(t);
            }
            Some(u)
        } else if let Some(t) = latest_total {
            let delta = match self.prev_total {
                Some(prev) => t.delta_since(prev),
                None => t,
            };
            self.prev_total = Some(t);
            delta.is_non_zero().then_some(delta)
        } else if accum_last.is_non_zero() {
            Some(accum_last)
        } else {
            None
        }?;

        Some(DriverEvent::TurnUsage {
            input_tokens: breakdown.uncached_input_tokens(),
            output_tokens: breakdown.output_tokens,
            cache_read_tokens: breakdown.cache_read_tokens,
            cache_write_tokens: 0,
            last_call_prompt_tokens,
            context_window_tokens,
            model,
        })
    }
}

async fn cancel_pending_codex_approvals_and_questions(
    shim: &orbit_shim::ShimClient,
    pending_approvals: &mut HashMap<String, PendingCodexApproval>,
    pending_questions: &mut HashMap<String, PendingCodexQuestion>,
    pending_gate_order: &mut VecDeque<String>,
) {
    pending_gate_order.clear();
    for (_, app) in pending_approvals.drain() {
        let resp = json!({
            "id": app.rpc_id,
            "result": app.kind.response_result("deny")
        });
        let _ = shim.write_stdin_line(resp.to_string()).await;
    }
    for (_, pq) in pending_questions.drain() {
        let resp = json!({
            "id": pq.rpc_id,
            "result": { "answers": {} }
        });
        let _ = shim.write_stdin_line(resp.to_string()).await;
    }
}

async fn emit_codex_post_gate_status(
    pending_approvals: &HashMap<String, PendingCodexApproval>,
    pending_questions: &HashMap<String, PendingCodexQuestion>,
    pending_synthetic_plan_gate: &Option<String>,
    pending_gate_order: &mut VecDeque<String>,
    client_turn_id: &Option<String>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    while let Some(front) = pending_gate_order.front() {
        let still_pending = pending_approvals.contains_key(front)
            || pending_questions.contains_key(front)
            || pending_synthetic_plan_gate.as_deref() == Some(front.as_str());
        if still_pending {
            break;
        }
        pending_gate_order.pop_front();
    }
    let next_req_id = pending_gate_order
        .front()
        .cloned()
        .or_else(|| pending_approvals.keys().next().cloned())
        .or_else(|| pending_questions.keys().next().cloned())
        .or_else(|| pending_synthetic_plan_gate.clone());
    if let Some(req_id) = next_req_id {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(
                AgentStatus::AwaitingPermission {
                    turn_id: client_turn_id.clone().unwrap_or_default(),
                    request_id: req_id,
                },
            ))
            .await;
    } else if let Some(tid) = client_turn_id {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Running {
                turn_id: tid.clone(),
            }))
            .await;
    } else {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
    }
}

#[allow(clippy::too_many_arguments)]
async fn handle_codex_notification(
    parent_agent_id: &str,
    expected_thread_id: &str,
    method: &str,
    params: &Value,
    mode: &SessionMode,
    is_historical_recovery: bool,
    has_open_gates: bool,
    current_frame_seq: Option<u64>,
    native_turn_id: &mut Option<String>,
    client_turn_id: &mut Option<String>,
    thread_observed_active_for_turn: &mut bool,
    pending_fallback_settlement: &mut Option<(
        tokio::time::Instant,
        PendingCodexFallbackSettlement,
    )>,
    collab_subagents: &mut CodexCollabSubagentTracker,
    msg_accum: &mut HashMap<String, String>,
    thought_accum: &mut HashMap<String, String>,
    reattach_guard: &mut crate::driver::ReattachSegmentGuard,
    deferred_open_segments: &mut crate::driver::DeferredOpenSegments,
    tool_detail_cache: &mut crate::driver::ToolCallCache<ToolCallDetail>,
    pending_proposed_plan: &mut Option<String>,
    pending_synthetic_plan_gate: &mut Option<String>,
    pending_gate_order: &mut VecDeque<String>,
    usage_tracker: &mut CodexTurnUsageTracker,
    evt_tx: &mpsc::Sender<DriverEvent>,
) -> CodexNotificationOutcome {
    if !codex_notification_matches_thread(params, expected_thread_id) {
        return CodexNotificationOutcome::Continue;
    }
    match method {
        "turn/started" => {
            *pending_proposed_plan = None;
            *thread_observed_active_for_turn = true;
            *pending_fallback_settlement = None;
            if let Some(tid) = params.pointer("/turn/id").and_then(|v| v.as_str()) {
                *native_turn_id = Some(tid.to_string());
                if client_turn_id.is_none() {
                    *client_turn_id = Some(tid.to_string());
                }
            }
        }
        "thread/status/changed" => {
            let status_type = params
                .pointer("/status/type")
                .and_then(Value::as_str)
                .or_else(|| params.get("status").and_then(Value::as_str))
                .unwrap_or("");
            let turn_active = client_turn_id.is_some() || native_turn_id.is_some();
            match status_type {
                "active" if turn_active => {
                    *thread_observed_active_for_turn = true;
                    *pending_fallback_settlement = None;
                }
                "idle"
                    if !is_historical_recovery
                        && turn_active
                        && *thread_observed_active_for_turn
                        && !has_open_gates
                        && !matches!(
                            pending_fallback_settlement,
                            Some((_, PendingCodexFallbackSettlement::Error(_)))
                        ) =>
                {
                    *pending_fallback_settlement = Some((
                        tokio::time::Instant::now() + codex_fallback_settlement_grace(),
                        PendingCodexFallbackSettlement::Idle,
                    ));
                }
                "systemError" | "notLoaded" if !is_historical_recovery && turn_active => {
                    *pending_fallback_settlement = Some((
                        tokio::time::Instant::now() + codex_fallback_settlement_grace(),
                        PendingCodexFallbackSettlement::Error(format!(
                            "Codex thread entered `{status_type}` state before turn completed"
                        )),
                    ));
                }
                _ => {}
            }
        }
        "error" => {
            let will_retry = params
                .get("willRetry")
                .or_else(|| params.get("will_retry"))
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let err_msg = params
                .pointer("/error/message")
                .and_then(Value::as_str)
                .or_else(|| params.get("message").and_then(Value::as_str))
                .unwrap_or("Codex turn failed")
                .to_string();
            if !will_retry
                && !is_historical_recovery
                && (client_turn_id.is_some() || native_turn_id.is_some())
            {
                *pending_fallback_settlement = Some((
                    tokio::time::Instant::now() + codex_fallback_settlement_grace(),
                    PendingCodexFallbackSettlement::Error(err_msg),
                ));
            }
        }
        "thread/closed" => {
            if !is_historical_recovery && (client_turn_id.is_some() || native_turn_id.is_some()) {
                collab_subagents
                    .settle_all_running(ProviderSubagentStatus::Failed, evt_tx)
                    .await;
                return CodexNotificationOutcome::ThreadClosed;
            }
        }
        "item/agentMessage/delta" => {
            if client_turn_id.is_some() || native_turn_id.is_some() {
                *thread_observed_active_for_turn = true;
                *pending_fallback_settlement = None;
            }
            let turn_scope = native_turn_id
                .as_deref()
                .or(client_turn_id.as_deref())
                .unwrap_or("turn0");
            let item_id = params
                .get("itemId")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| format!("codex_msg_{turn_scope}"));
            let delta = params.get("delta").and_then(|v| v.as_str()).unwrap_or("");
            if !delta.is_empty() {
                let (effective_mid, _) = reattach_guard.resolve_replay_item_id(&item_id);
                let deferred_preload = deferred_open_segments.take(&effective_mid);
                let buf = msg_accum.entry(effective_mid.clone()).or_default();
                if let Some(preloaded_text) = deferred_preload
                    && preloaded_text.len() > buf.len()
                {
                    *buf = preloaded_text;
                }
                if !reattach_guard.apply_chunk(&item_id, buf, delta, current_frame_seq) {
                    return CodexNotificationOutcome::Continue;
                }
                let _ = evt_tx
                    .send(DriverEvent::AssistantText {
                        item_id: effective_mid,
                        text: buf.clone(),
                        streaming: true,
                    })
                    .await;
            }
        }
        "item/reasoning/summaryTextDelta" => {
            if client_turn_id.is_some() || native_turn_id.is_some() {
                *thread_observed_active_for_turn = true;
                *pending_fallback_settlement = None;
            }
            let turn_scope = native_turn_id
                .as_deref()
                .or(client_turn_id.as_deref())
                .unwrap_or("turn0");
            let item_id = params
                .get("itemId")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| format!("codex_rsn_{turn_scope}"));
            let delta = params.get("delta").and_then(|v| v.as_str()).unwrap_or("");
            if !delta.is_empty() {
                let buf = thought_accum.entry(item_id.clone()).or_default();
                buf.push_str(delta);
                let _ = evt_tx
                    .send(DriverEvent::ThinkingText {
                        item_id,
                        text: buf.clone(),
                    })
                    .await;
            }
        }
        "item/started" | "item/completed" => {
            if client_turn_id.is_some() || native_turn_id.is_some() {
                *thread_observed_active_for_turn = true;
                *pending_fallback_settlement = None;
            }
            let is_done = method == "item/completed";
            let Some(item) = params.get("item") else {
                return CodexNotificationOutcome::Continue;
            };
            let turn_scope = native_turn_id
                .as_deref()
                .or(client_turn_id.as_deref())
                .unwrap_or("turn0");
            let item_id = item
                .get("id")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| format!("codex_msg_{turn_scope}"));
            let item_type = item.get("type").and_then(|v| v.as_str()).unwrap_or("");

            match item_type {
                "agentMessage" | "AgentMessage" => {
                    if is_done {
                        let (effective_mid, is_reconcile) =
                            reattach_guard.resolve_replay_item_id(&item_id);
                        let deferred_preload = deferred_open_segments.take(&effective_mid);
                        let accum_text = msg_accum.remove(&effective_mid).or(deferred_preload);
                        let wire_text = item
                            .get("text")
                            .and_then(|v| v.as_str())
                            .map(ToOwned::to_owned);
                        let final_text = if is_reconcile {
                            accum_text.or(wire_text).unwrap_or_default()
                        } else {
                            wire_text.or(accum_text).unwrap_or_default()
                        };
                        if !final_text.is_empty() {
                            if !is_reconcile
                                && matches!(mode, SessionMode::Plan)
                                && let Some(proposed) =
                                    orbit_protocol::extract_codex_proposed_plan(&final_text)
                            {
                                *pending_proposed_plan = Some(proposed);
                            }
                            let _ = evt_tx
                                .send(DriverEvent::AssistantText {
                                    item_id: effective_mid,
                                    text: final_text,
                                    streaming: is_reconcile,
                                })
                                .await;
                        }
                    }
                }
                "plan" | "Plan" | "proposedPlan" | "ProposedPlan" => {
                    if is_done
                        && matches!(mode, SessionMode::Plan)
                        && let Some(plan_text) = item
                            .get("text")
                            .or_else(|| item.get("plan"))
                            .or_else(|| item.get("markdown"))
                            .and_then(|v| v.as_str())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                    {
                        *pending_proposed_plan = Some(plan_text.to_string());
                    }
                }
                "commandExecution" | "CommandExecution" => {
                    let cmd_str = format_codex_cmd(&item["command"]);
                    let cwd = item
                        .get("cwd")
                        .and_then(|v| v.as_str())
                        .map(ToOwned::to_owned);
                    let exit_code = item
                        .get("exitCode")
                        .and_then(|v| v.as_i64())
                        .map(|c| c as i32);
                    let out_prev = item
                        .get("aggregatedOutput")
                        .and_then(|v| v.as_str())
                        .map(|s| truncate_str(s, 800));
                    let status =
                        map_codex_item_status(item.get("status").and_then(|v| v.as_str()), is_done);
                    let _ = evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: item_id,
                            status,
                            detail: ToolCallDetail::Shell {
                                command: cmd_str,
                                cwd,
                                exit_code,
                                output_preview: out_prev,
                            },
                            background_task: None,
                        })
                        .await;
                }
                "fileChange" | "FileChange" => {
                    let changes = item
                        .get("changes")
                        .and_then(|v| v.as_array())
                        .cloned()
                        .unwrap_or_default();
                    let detail = build_codex_file_change_detail(&changes);
                    if is_done {
                        tool_detail_cache.complete(&item_id);
                    } else {
                        tool_detail_cache.insert(item_id.clone(), detail.clone());
                    }
                    let status =
                        map_codex_item_status(item.get("status").and_then(|v| v.as_str()), is_done);
                    let _ = evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: item_id,
                            status,
                            detail,
                            background_task: None,
                        })
                        .await;
                }
                "webSearch" | "WebSearch" => {
                    let query = item
                        .get("query")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    let status =
                        map_codex_item_status(item.get("status").and_then(|v| v.as_str()), is_done);
                    let _ = evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: item_id,
                            status,
                            detail: ToolCallDetail::Search { query, scope: None },
                            background_task: None,
                        })
                        .await;
                }
                "mcpToolCall" | "McpToolCall" => {
                    let server = item.get("server").and_then(|v| v.as_str()).unwrap_or("mcp");
                    let tool = item.get("tool").and_then(|v| v.as_str()).unwrap_or("tool");
                    let previous = tool_detail_cache.complete(&item_id);
                    let detail = if matches!(previous, Some(ToolCallDetail::Subagent { .. }))
                        || ((server.eq_ignore_ascii_case("orbit")
                            || tool.starts_with("mcp_orbit_")
                            || tool.starts_with("mcp__orbit__"))
                            && crate::managed_dispatch::is_launch(tool))
                    {
                        let dispatch = crate::managed_dispatch::detail(
                            &item["arguments"],
                            &item["result"],
                            previous.as_ref(),
                        );
                        if !is_done {
                            tool_detail_cache.insert(item_id.clone(), dispatch.clone());
                        }
                        dispatch
                    } else {
                        ToolCallDetail::Generic {
                            tool_name: format!("{server}/{tool}"),
                            arguments_json: truncate_str(&item["arguments"].to_string(), 800),
                        }
                    };
                    let status =
                        map_codex_item_status(item.get("status").and_then(|v| v.as_str()), is_done);
                    let _ = evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: item_id,
                            status,
                            detail,
                            background_task: None,
                        })
                        .await;
                }
                "collabAgentToolCall" | "CollabAgentToolCall" => {
                    let mut receiver_ids: Vec<String> = item
                        .get("receiverThreadIds")
                        .and_then(Value::as_array)
                        .map(|arr| {
                            arr.iter()
                                .filter_map(Value::as_str)
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .map(ToOwned::to_owned)
                                .collect()
                        })
                        .unwrap_or_default();
                    if receiver_ids.is_empty()
                        && let Some(single) = item
                            .get("receiverThreadId")
                            .or_else(|| item.get("threadId"))
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                    {
                        receiver_ids.push(single.to_string());
                    }
                    let title = item
                        .get("prompt")
                        .or_else(|| item.get("tool"))
                        .and_then(|v| v.as_str())
                        .map(|s| truncate_str(s, 72))
                        .unwrap_or_else(|| "Codex Subagent".to_string());
                    let raw_item_status = item.get("status").and_then(|v| v.as_str());
                    let st = map_codex_item_status(raw_item_status, is_done);
                    let default_pstatus = if raw_item_status == Some("interrupted") {
                        ProviderSubagentStatus::Canceled
                    } else {
                        match st {
                            ToolCallStatus::Running => ProviderSubagentStatus::Running,
                            ToolCallStatus::Completed => ProviderSubagentStatus::Completed,
                            ToolCallStatus::Failed | ToolCallStatus::Denied => {
                                ProviderSubagentStatus::Failed
                            }
                        }
                    };
                    let model_opt = item
                        .get("model")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(ToOwned::to_owned);
                    let now = Utc::now();
                    let agents_states = item
                        .get("agentsStates")
                        .and_then(Value::as_object)
                        .filter(|m| !m.is_empty());

                    let mut resolved_ids: Vec<String> = Vec::new();
                    if let Some(states_map) = agents_states {
                        for (tid, state_val) in states_map {
                            if tid.trim().is_empty() {
                                continue;
                            }
                            resolved_ids.push(tid.clone());
                            let pstatus = state_val
                                .get("status")
                                .and_then(Value::as_str)
                                .map(map_codex_collab_agent_status)
                                .unwrap_or(default_pstatus);
                            let desc = ProviderSubagentDescriptor {
                                subagent_id: tid.clone(),
                                parent_agent_id: parent_agent_id.to_string(),
                                parent_subagent_id: None,
                                title: title.clone(),
                                subtitle: Some("Codex".into()),
                                model: model_opt.clone(),
                                status: pstatus,
                                created_at: now,
                                updated_at: now,
                            };
                            collab_subagents.record_upsert(&item_id, &desc);
                            let _ = evt_tx.send(DriverEvent::ProviderSubagentUpsert(desc)).await;
                            if let Some(msg) = state_val
                                .get("message")
                                .and_then(Value::as_str)
                                .filter(|s| !s.trim().is_empty())
                            {
                                let _ = evt_tx
                                    .send(DriverEvent::ProviderSubagentTimeline {
                                        subagent_id: tid.clone(),
                                        payload: TimelinePayload::AssistantMessage {
                                            item_id: format!("codex_sub_{item_id}_{tid}"),
                                            text: msg.to_string(),
                                            streaming: false,
                                        },
                                        dedupe_key: None,
                                    })
                                    .await;
                            }
                        }
                    } else {
                        let target_ids = if receiver_ids.is_empty() {
                            vec![item_id.clone()]
                        } else {
                            receiver_ids.clone()
                        };
                        for sub_id in &target_ids {
                            resolved_ids.push(sub_id.clone());
                            let desc = ProviderSubagentDescriptor {
                                subagent_id: sub_id.clone(),
                                parent_agent_id: parent_agent_id.to_string(),
                                parent_subagent_id: None,
                                title: title.clone(),
                                subtitle: Some("Codex".into()),
                                model: model_opt.clone(),
                                status: default_pstatus,
                                created_at: now,
                                updated_at: now,
                            };
                            collab_subagents.record_upsert(&item_id, &desc);
                            let _ = evt_tx.send(DriverEvent::ProviderSubagentUpsert(desc)).await;
                            if is_done
                                && let Some(out) = item.get("result").and_then(|v| v.as_str())
                                && !out.trim().is_empty()
                            {
                                let _ = evt_tx
                                    .send(DriverEvent::ProviderSubagentTimeline {
                                        subagent_id: sub_id.clone(),
                                        payload: TimelinePayload::AssistantMessage {
                                            item_id: format!("codex_sub_{item_id}"),
                                            text: out.to_string(),
                                            streaming: false,
                                        },
                                        dedupe_key: None,
                                    })
                                    .await;
                            }
                        }
                    }

                    if is_done {
                        let orphan_terminal = if default_pstatus == ProviderSubagentStatus::Running
                        {
                            ProviderSubagentStatus::Completed
                        } else {
                            default_pstatus
                        };
                        collab_subagents
                            .settle_orphaned_placeholders(
                                &item_id,
                                &resolved_ids,
                                orphan_terminal,
                                evt_tx,
                            )
                            .await;
                    }

                    let primary_child_id = receiver_ids
                        .first()
                        .cloned()
                        .or_else(|| resolved_ids.first().filter(|id| *id != &item_id).cloned());
                    let _ = evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: item_id,
                            status: st,
                            detail: ToolCallDetail::Subagent {
                                child_agent_id: primary_child_id,
                                role: "Codex Subagent".into(),
                                prompt_preview: title,
                            },
                            background_task: None,
                        })
                        .await;
                }
                "contextCompaction" | "ContextCompaction" => {
                    let (level, message) = if is_done {
                        ("compaction", "Context compacted")
                    } else {
                        ("compaction_live", "Compacting context…")
                    };
                    let _ = evt_tx
                        .send(DriverEvent::Notice {
                            level: level.into(),
                            message: message.into(),
                        })
                        .await;
                }
                _ => {}
            }
        }
        "thread/compacted" => {
            let _ = evt_tx
                .send(DriverEvent::Notice {
                    level: "compaction".into(),
                    message: "Context compacted".into(),
                })
                .await;
            usage_tracker.last_call_prompt_tokens = None;
            let _ = evt_tx
                .send(DriverEvent::ContextTelemetry {
                    prompt_tokens: 0,
                    context_window_tokens: usage_tracker.context_window_tokens,
                })
                .await;
        }
        "thread/tokenUsage/updated" => {
            usage_tracker.on_token_usage_updated(params);
            if let Some(prompt_tokens) = usage_tracker.last_call_prompt_tokens {
                let _ = evt_tx
                    .send(DriverEvent::ContextTelemetry {
                        prompt_tokens,
                        context_window_tokens: usage_tracker.context_window_tokens,
                    })
                    .await;
            }
        }
        "turn/completed" => {
            let completed_turn_id = client_turn_id
                .clone()
                .or_else(|| native_turn_id.clone())
                .unwrap_or_default();
            *native_turn_id = None;
            *client_turn_id = None;
            *thread_observed_active_for_turn = false;
            *pending_fallback_settlement = None;
            let proposed_plan = pending_proposed_plan.take();
            let usage_evt = usage_tracker.finalize_turn(params);
            if !is_historical_recovery && let Some(usage_evt) = usage_evt {
                let _ = evt_tx.send(usage_evt).await;
            }
            let status_str = params
                .pointer("/turn/status")
                .and_then(|v| v.as_str())
                .unwrap_or("completed");
            let subagent_terminal = match status_str {
                "failed" => ProviderSubagentStatus::Failed,
                "interrupted" => ProviderSubagentStatus::Canceled,
                _ => ProviderSubagentStatus::Completed,
            };
            collab_subagents
                .settle_all_running(subagent_terminal, evt_tx)
                .await;
            if status_str == "failed" {
                let err_msg = params
                    .pointer("/turn/error/message")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Codex turn failed")
                    .to_string();
                let _ = evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                        message: err_msg,
                        recoverable: true,
                    }))
                    .await;
            } else if status_str == "completed"
                && matches!(mode, SessionMode::Plan)
                && let Some(plan_markdown) = proposed_plan
            {
                let req_id = pending_synthetic_plan_gate
                    .clone()
                    .unwrap_or_else(|| format!("cplan_{}", uuid::Uuid::new_v4().simple()));
                *pending_synthetic_plan_gate = Some(req_id.clone());
                if !pending_gate_order.contains(&req_id) {
                    pending_gate_order.push_back(req_id.clone());
                }
                let plan_title = orbit_protocol::extract_plan_title(&plan_markdown);
                let title = plan_title
                    .clone()
                    .unwrap_or_else(|| "Review implementation plan".to_string());
                let payload = orbit_protocol::PlanApprovalPayload {
                    plan_markdown: plan_markdown.clone(),
                    plan_title,
                    plan_file_path: None,
                    summary: None,
                    plan_file_backed: false,
                    allowed_prompts: Vec::new(),
                    source: Some("codex_plan".to_string()),
                };
                let _ = evt_tx
                    .send(DriverEvent::PermissionRouteRegistered {
                        request_id: req_id.clone(),
                        provider_rpc_id_json: "null".to_string(),
                        provider_routing_json: json!({ "synthetic_plan": true }).to_string(),
                    })
                    .await;
                let _ = evt_tx
                    .send(DriverEvent::PermissionRequest {
                        request_id: req_id.clone(),
                        title,
                        detail: ToolCallDetail::Generic {
                            tool_name: "ExitPlanMode".into(),
                            arguments_json: json!({ "plan": plan_markdown }).to_string(),
                        },
                        allowed_decisions: vec!["allow".into(), "deny".into()],
                        plan_approval: Some(payload),
                    })
                    .await;
                let _ = evt_tx
                    .send(DriverEvent::StatusChanged(
                        AgentStatus::AwaitingPermission {
                            turn_id: completed_turn_id,
                            request_id: req_id,
                        },
                    ))
                    .await;
            } else {
                let _ = evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                    .await;
            }
            return CodexNotificationOutcome::TurnCompleted;
        }
        _ => {}
    }
    CodexNotificationOutcome::Continue
}

#[allow(clippy::too_many_arguments)]
async fn handle_codex_server_request(
    rpc_id: &Value,
    method: &str,
    params: &Value,
    mode: &SessionMode,
    client_turn_id: &Option<String>,
    frame_seq: Option<u64>,
    tool_detail_cache: &crate::driver::ToolCallCache<ToolCallDetail>,
    shim: &orbit_shim::ShimClient,
    pending_approvals: &mut HashMap<String, PendingCodexApproval>,
    pending_questions: &mut HashMap<String, PendingCodexQuestion>,
    pending_gate_order: &mut VecDeque<String>,
    resolved_perms: &crate::driver::ResolvedPermissionTracker,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let rpc_id_json = rpc_id.to_string();
    let rpc_id_key = codex_rpc_id_key(rpc_id);
    if matches!(
        method,
        "item/commandExecution/requestApproval"
            | "item/fileChange/requestApproval"
            | "item/permissions/requestApproval"
            | "execCommandApproval"
            | "applyPatchApproval"
            | "item/plan/requestApproval"
            | "plan/requestApproval"
    ) && resolved_perms
        .lookup_resolved(&rpc_id_json, frame_seq)
        .is_some()
    {
        return;
    }
    match method {
        "item/commandExecution/requestApproval" => {
            if matches!(mode, SessionMode::FullAccess) {
                let _ = shim
                    .write_stdin_line(
                        json!({ "id": rpc_id, "result": { "decision": "accept" } }).to_string(),
                    )
                    .await;
                return;
            }
            let req_id = format!("cperm_{rpc_id_key}");
            let cmd = format_codex_cmd(&params["command"]);
            let cwd = params
                .get("cwd")
                .and_then(|v| v.as_str())
                .map(ToOwned::to_owned);
            pending_approvals.insert(
                req_id.clone(),
                PendingCodexApproval {
                    rpc_id: rpc_id.clone(),
                    source_shim_seq: frame_seq.unwrap_or(0),
                    kind: PendingCodexApprovalKind::Standard,
                },
            );
            if !pending_gate_order.contains(&req_id) {
                pending_gate_order.push_back(req_id.clone());
            }
            let _ = evt_tx
                .send(DriverEvent::PermissionRouteRegistered {
                    request_id: req_id.clone(),
                    provider_rpc_id_json: rpc_id_json.clone(),
                    provider_routing_json: "{}".to_string(),
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::PermissionRequest {
                    request_id: req_id.clone(),
                    title: format!("Run command: {cmd}"),
                    detail: ToolCallDetail::Shell {
                        command: cmd,
                        cwd,
                        exit_code: None,
                        output_preview: None,
                    },
                    allowed_decisions: vec!["allow".into(), "allow_always".into(), "deny".into()],
                    plan_approval: None,
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
        "item/fileChange/requestApproval" => {
            if matches!(mode, SessionMode::FullAccess | SessionMode::AcceptEdits) {
                let _ = shim
                    .write_stdin_line(
                        json!({ "id": rpc_id, "result": { "decision": "accept" } }).to_string(),
                    )
                    .await;
                return;
            }
            let req_id = format!("cfile_{rpc_id_key}");
            let item_id = params.get("itemId").and_then(|v| v.as_str()).unwrap_or("");
            let cached_detail = tool_detail_cache.get(item_id).cloned();
            let allow_always_eligible = cached_detail
                .as_ref()
                .is_some_and(codex_file_change_single_concrete_path);
            let detail = cached_detail.unwrap_or_else(|| ToolCallDetail::FileEdit {
                path: "workspace files".into(),
                unified_diff: None,
            });
            let allowed_decisions = if allow_always_eligible {
                vec!["allow".into(), "allow_always".into(), "deny".into()]
            } else {
                vec!["allow".into(), "deny".into()]
            };
            pending_approvals.insert(
                req_id.clone(),
                PendingCodexApproval {
                    rpc_id: rpc_id.clone(),
                    source_shim_seq: frame_seq.unwrap_or(0),
                    kind: PendingCodexApprovalKind::Standard,
                },
            );
            if !pending_gate_order.contains(&req_id) {
                pending_gate_order.push_back(req_id.clone());
            }
            let _ = evt_tx
                .send(DriverEvent::PermissionRouteRegistered {
                    request_id: req_id.clone(),
                    provider_rpc_id_json: rpc_id_json.clone(),
                    provider_routing_json: "{}".to_string(),
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::PermissionRequest {
                    request_id: req_id.clone(),
                    title: "Approve file modifications".into(),
                    detail,
                    allowed_decisions,
                    plan_approval: None,
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
        "item/plan/requestApproval" | "plan/requestApproval" => {
            let req_id = format!("cplan_rpc_{rpc_id_key}");
            let plan_markdown = params
                .get("plan")
                .or_else(|| params.get("text"))
                .or_else(|| params.get("markdown"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .unwrap_or_default()
                .to_string();
            let plan_title = params
                .get("title")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .or_else(|| orbit_protocol::extract_plan_title(&plan_markdown));
            let title = plan_title
                .clone()
                .unwrap_or_else(|| "Review implementation plan".to_string());
            let payload = orbit_protocol::PlanApprovalPayload {
                plan_markdown: plan_markdown.clone(),
                plan_title,
                plan_file_path: orbit_protocol::extract_plan_file_path(params),
                summary: None,
                plan_file_backed: false,
                allowed_prompts: Vec::new(),
                source: Some("codex_plan_rpc".to_string()),
            };
            pending_approvals.insert(
                req_id.clone(),
                PendingCodexApproval {
                    rpc_id: rpc_id.clone(),
                    source_shim_seq: frame_seq.unwrap_or(0),
                    kind: PendingCodexApprovalKind::Standard,
                },
            );
            if !pending_gate_order.contains(&req_id) {
                pending_gate_order.push_back(req_id.clone());
            }
            let _ = evt_tx
                .send(DriverEvent::PermissionRouteRegistered {
                    request_id: req_id.clone(),
                    provider_rpc_id_json: rpc_id_json.clone(),
                    provider_routing_json: "{}".to_string(),
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::PermissionRequest {
                    request_id: req_id.clone(),
                    title,
                    detail: ToolCallDetail::Generic {
                        tool_name: "ExitPlanMode".into(),
                        arguments_json: params.to_string(),
                    },
                    allowed_decisions: vec!["allow".into(), "deny".into()],
                    plan_approval: Some(payload),
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
        "item/permissions/requestApproval" => {
            let requested_perms = params
                .get("permissions")
                .cloned()
                .unwrap_or_else(|| json!({}));
            if matches!(mode, SessionMode::FullAccess) {
                let _ = shim
                    .write_stdin_line(
                        json!({
                            "id": rpc_id,
                            "result": {
                                "permissions": requested_perms,
                                "scope": "session"
                            }
                        })
                        .to_string(),
                    )
                    .await;
                return;
            }
            let req_id = format!("cgrant_{rpc_id_key}");
            let reason = params
                .get("reason")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Grant additional sandbox permissions");
            let routing_json = json!({
                "kind": "permissions_grant",
                "permissions": &requested_perms,
            })
            .to_string();
            pending_approvals.insert(
                req_id.clone(),
                PendingCodexApproval {
                    rpc_id: rpc_id.clone(),
                    source_shim_seq: frame_seq.unwrap_or(0),
                    kind: PendingCodexApprovalKind::PermissionsGrant {
                        permissions: requested_perms.clone(),
                    },
                },
            );
            if !pending_gate_order.contains(&req_id) {
                pending_gate_order.push_back(req_id.clone());
            }
            let _ = evt_tx
                .send(DriverEvent::PermissionRouteRegistered {
                    request_id: req_id.clone(),
                    provider_rpc_id_json: rpc_id_json.clone(),
                    provider_routing_json: routing_json,
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::PermissionRequest {
                    request_id: req_id.clone(),
                    title: reason.to_string(),
                    detail: ToolCallDetail::Generic {
                        tool_name: "RequestPermissions".into(),
                        arguments_json: requested_perms.to_string(),
                    },
                    allowed_decisions: vec!["allow".into(), "allow_always".into(), "deny".into()],
                    plan_approval: None,
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
        "execCommandApproval" => {
            if matches!(mode, SessionMode::FullAccess) {
                let _ = shim
                    .write_stdin_line(
                        json!({ "id": rpc_id, "result": { "decision": "approved" } }).to_string(),
                    )
                    .await;
                return;
            }
            let req_id = format!("cexec_{rpc_id_key}");
            let cmd = format_codex_cmd(&params["command"]);
            let cwd = params
                .get("cwd")
                .and_then(|v| v.as_str())
                .map(ToOwned::to_owned);
            pending_approvals.insert(
                req_id.clone(),
                PendingCodexApproval {
                    rpc_id: rpc_id.clone(),
                    source_shim_seq: frame_seq.unwrap_or(0),
                    kind: PendingCodexApprovalKind::LegacyReview,
                },
            );
            if !pending_gate_order.contains(&req_id) {
                pending_gate_order.push_back(req_id.clone());
            }
            let _ = evt_tx
                .send(DriverEvent::PermissionRouteRegistered {
                    request_id: req_id.clone(),
                    provider_rpc_id_json: rpc_id_json.clone(),
                    provider_routing_json: json!({ "kind": "legacy_review" }).to_string(),
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::PermissionRequest {
                    request_id: req_id.clone(),
                    title: format!("Run command: {cmd}"),
                    detail: ToolCallDetail::Shell {
                        command: cmd,
                        cwd,
                        exit_code: None,
                        output_preview: None,
                    },
                    allowed_decisions: vec!["allow".into(), "allow_always".into(), "deny".into()],
                    plan_approval: None,
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
        "applyPatchApproval" => {
            if matches!(mode, SessionMode::FullAccess | SessionMode::AcceptEdits) {
                let _ = shim
                    .write_stdin_line(
                        json!({ "id": rpc_id, "result": { "decision": "approved" } }).to_string(),
                    )
                    .await;
                return;
            }
            let req_id = format!("cpatch_{rpc_id_key}");
            let path = params
                .get("fileChanges")
                .and_then(Value::as_object)
                .and_then(|m| m.keys().next())
                .cloned()
                .unwrap_or_else(|| "workspace files".into());
            pending_approvals.insert(
                req_id.clone(),
                PendingCodexApproval {
                    rpc_id: rpc_id.clone(),
                    source_shim_seq: frame_seq.unwrap_or(0),
                    kind: PendingCodexApprovalKind::LegacyReview,
                },
            );
            if !pending_gate_order.contains(&req_id) {
                pending_gate_order.push_back(req_id.clone());
            }
            let _ = evt_tx
                .send(DriverEvent::PermissionRouteRegistered {
                    request_id: req_id.clone(),
                    provider_rpc_id_json: rpc_id_json.clone(),
                    provider_routing_json: json!({ "kind": "legacy_review" }).to_string(),
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::PermissionRequest {
                    request_id: req_id.clone(),
                    title: "Approve file modifications".into(),
                    detail: ToolCallDetail::FileEdit {
                        path,
                        unified_diff: None,
                    },
                    allowed_decisions: vec!["allow".into(), "deny".into()],
                    plan_approval: None,
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
        "item/tool/requestUserInput" | "tool/requestUserInput" => {
            let Some(q_arr) = params.get("questions").and_then(|v| v.as_array()) else {
                let _ = shim
                    .write_stdin_line(
                        json!({ "id": rpc_id, "result": { "answers": {} } }).to_string(),
                    )
                    .await;
                return;
            };
            let mut items = Vec::new();
            let mut q_ids = Vec::new();
            for (idx, q) in q_arr.iter().enumerate() {
                let qid = q
                    .get("id")
                    .and_then(|v| v.as_str())
                    .map(ToOwned::to_owned)
                    .unwrap_or_else(|| format!("q{idx}"));
                let opts = q
                    .get("options")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|o| {
                                o.get("label")
                                    .and_then(|l| l.as_str())
                                    .or_else(|| o.as_str())
                                    .map(ToOwned::to_owned)
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                q_ids.push(qid.clone());
                items.push(QuestionItem {
                    id: qid,
                    header: q
                        .get("header")
                        .and_then(|v| v.as_str())
                        .map(ToOwned::to_owned),
                    question: q
                        .get("question")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string(),
                    options: opts,
                    is_multi_select: q
                        .get("multiSelect")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false),
                });
            }
            let req_id = format!("cq_{rpc_id_key}");
            pending_questions.insert(
                req_id.clone(),
                PendingCodexQuestion {
                    rpc_id: rpc_id.clone(),
                    question_ids: q_ids,
                },
            );
            pending_gate_order.push_back(req_id.clone());
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
                        request_id: req_id.clone(),
                    },
                ))
                .await;
            let _ = evt_tx
                .send(DriverEvent::QuestionRequest {
                    request_id: req_id,
                    questions: items,
                })
                .await;
        }
        "mcpServer/elicitation/request" => {
            let _ = shim
                .write_stdin_line(
                    json!({
                        "id": rpc_id,
                        "result": { "action": "decline", "content": null }
                    })
                    .to_string(),
                )
                .await;
        }
        "item/tool/call" => {
            let _ = shim
                .write_stdin_line(
                    json!({
                        "id": rpc_id,
                        "result": { "contentItems": [], "success": false }
                    })
                    .to_string(),
                )
                .await;
        }
        _ => {
            let _ = shim
                .write_stdin_line(json!({ "id": rpc_id, "result": {} }).to_string())
                .await;
        }
    }
}

fn build_codex_file_change_detail(changes: &[Value]) -> ToolCallDetail {
    let first_path = changes
        .first()
        .and_then(|c| c.get("path"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or("files")
        .to_string();

    let mut sections: Vec<String> = Vec::with_capacity(changes.len());
    for change in changes {
        let path_opt = change
            .get("path")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty());
        let diff_str = change.get("diff").and_then(Value::as_str).unwrap_or("");
        let has_header = diff_str.lines().any(|line| {
            line.starts_with("--- ")
                || line.starts_with("+++ ")
                || line.starts_with("diff --git ")
                || line.starts_with("*** Update File: ")
                || line.starts_with("*** Add File: ")
                || line.starts_with("*** Delete File: ")
        });
        if let Some(p) = path_opt {
            if has_header {
                sections.push(diff_str.to_string());
            } else if diff_str.is_empty() {
                sections.push(format!("--- a/{p}\n+++ b/{p}"));
            } else {
                sections.push(format!("--- a/{p}\n+++ b/{p}\n{diff_str}"));
            }
        } else if !diff_str.is_empty() {
            sections.push(diff_str.to_string());
        }
    }

    let combined_diff = sections.join("\n");
    ToolCallDetail::FileEdit {
        path: first_path,
        unified_diff: if combined_diff.is_empty() {
            None
        } else {
            Some(crate::compact_unified_diff(
                &combined_diff,
                crate::MAX_UNIFIED_DIFF_BYTES,
            ))
        },
    }
}

fn codex_file_change_single_concrete_path(detail: &ToolCallDetail) -> bool {
    let ToolCallDetail::FileEdit { path, unified_diff } = detail else {
        return false;
    };
    let trimmed = path.trim();
    if trimmed.is_empty()
        || matches!(
            trimmed.to_ascii_lowercase().as_str(),
            "files" | "workspace files" | "multiple files" | "workspace"
        )
    {
        return false;
    }
    let Some(diff) = unified_diff.as_deref() else {
        return true;
    };
    if diff.contains("[diff truncated")
        || diff.contains("...(truncated")
        || diff.contains("... (truncated")
    {
        return false;
    }
    let mut distinct: Vec<String> = vec![path.clone()];
    for line in diff.lines() {
        let candidate = if let Some(rest) = line.strip_prefix("+++ ") {
            let p = rest.split('\t').next().unwrap_or(rest);
            Some(p.strip_prefix("b/").unwrap_or(p))
        } else if let Some(rest) = line.strip_prefix("--- ") {
            let p = rest.split('\t').next().unwrap_or(rest);
            Some(p.strip_prefix("a/").unwrap_or(p))
        } else if let Some(rest) = line.strip_prefix("rename to ") {
            Some(rest)
        } else {
            line.strip_prefix("rename from ")
        };
        if let Some(p) = candidate
            && !p.is_empty()
            && p != "/dev/null"
            && p != "dev/null"
            && !distinct.iter().any(|existing| existing == p)
        {
            distinct.push(p.to_string());
            if distinct.len() > 1 {
                return false;
            }
        }
    }
    distinct.len() == 1
}

fn format_codex_cmd(v: &Value) -> String {
    if let Some(s) = v.as_str() {
        return s.to_string();
    }
    if let Some(arr) = v.as_array() {
        let strs: Vec<&str> = arr.iter().filter_map(|x| x.as_str()).collect();
        if strs.len() == 3
            && (strs[0].ends_with("bash") || strs[0].ends_with("sh"))
            && strs[1] == "-lc"
        {
            return strs[2].to_string();
        }
        return strs.join(" ");
    }
    String::new()
}

fn map_codex_item_status(raw: Option<&str>, is_completed_notif: bool) -> ToolCallStatus {
    match raw {
        Some("completed") => ToolCallStatus::Completed,
        Some("failed" | "interrupted") => ToolCallStatus::Failed,
        Some("declined") => ToolCallStatus::Denied,
        _ if is_completed_notif => ToolCallStatus::Completed,
        _ => ToolCallStatus::Running,
    }
}

// --- Codex Wham Usage Quota Probe (`~/.codex/auth.json`) ---

#[derive(Deserialize)]
struct CodexAuthFile {
    tokens: Option<CodexAuthTokens>,
}

#[derive(Deserialize)]
struct CodexAuthTokens {
    access_token: Option<String>,
    account_id: Option<String>,
}

pub async fn probe_codex_quota() -> ProviderQuotaSnapshot {
    let codex_home = resolve_default_codex_home();
    probe_codex_quota_in_dir(&codex_home, None).await
}

/// Strictly read-only per-slot Codex quota probe reading `$CODEX_HOME/auth.json` without ever
/// triggering OAuth token refreshes or modifying on-disk credentials.
pub async fn probe_codex_quota_in_dir(
    codex_home: &Path,
    slot_id: Option<&str>,
) -> ProviderQuotaSnapshot {
    let slot_opt = slot_id.map(ToOwned::to_owned);
    let auth_path: &Path = &codex_home.join("auth.json");
    let Ok(raw) = tokio::fs::read_to_string(auth_path).await else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("~/.codex/auth.json not found".into()),
            updated_at: Utc::now(),
        };
    };

    let Ok(parsed) = serde_json::from_str::<CodexAuthFile>(&raw) else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("invalid ~/.codex/auth.json".into()),
            updated_at: Utc::now(),
        };
    };

    let Some(tokens) = parsed.tokens else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("Codex using API key (no subscription quota)".into()),
            updated_at: Utc::now(),
        };
    };
    let Some(access_token) = tokens.access_token else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("missing access_token in ~/.codex/auth.json".into()),
            updated_at: Utc::now(),
        };
    };

    let client = match reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
    {
        Ok(c) => c,
        Err(e) => {
            return ProviderQuotaSnapshot {
                provider: ProviderKind::Codex,
                account_slot_id: slot_opt,
                account_label: None,
                windows: Vec::new(),
                credits_remaining: None,
                error: Some(e.to_string()),
                updated_at: Utc::now(),
            };
        }
    };

    let mut req = client
        .get("https://chatgpt.com/backend-api/wham/usage")
        .header("Authorization", format!("Bearer {access_token}"))
        .header("Accept", "application/json")
        .header(
            "User-Agent",
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",
        );
    if let Some(ref acc_id) = tokens.account_id {
        req = req.header("ChatGPT-Account-Id", acc_id);
    }

    match req.send().await {
        Ok(resp) if resp.status().is_success() => {
            if let Ok(val) = resp.json::<Value>().await {
                let plan = val
                    .get("plan_type")
                    .and_then(|v| v.as_str())
                    .map(|s| s.to_uppercase());
                let email = val.get("email").and_then(|v| v.as_str());
                let account_label = match (email, plan.as_deref()) {
                    (Some(e), Some(p)) => Some(format!("{e} ({p})")),
                    (Some(e), None) => Some(e.to_string()),
                    (None, Some(p)) => Some(p.to_string()),
                    _ => None,
                };

                let mut windows = Vec::new();
                for ptr in ["/rate_limit/primary_window", "/rate_limit/secondary_window"] {
                    if let Some(w) = val.pointer(ptr)
                        && let Some(used) = coerce_f64(w.get("used_percent"))
                    {
                        let secs = coerce_f64(w.get("limit_window_seconds")).unwrap_or(0.0);
                        let label = if (secs - 18_000.0).abs() < 1.0 {
                            "Codex · 5-Hour Window".to_string()
                        } else if (secs - 604_800.0).abs() < 1.0 {
                            "Codex · Weekly Window".to_string()
                        } else {
                            "Codex · Rate Window".to_string()
                        };
                        let resets_at = coerce_f64(w.get("reset_at"))
                            .and_then(|ts| Utc.timestamp_opt(ts as i64, 0).single());
                        windows.push(QuotaWindow {
                            label,
                            used_percent: used as f32,
                            resets_at,
                            unknown: false,
                        });
                    }
                }
                let credits_remaining =
                    coerce_f64(val.pointer("/credits/balance")).filter(|c| *c > 0.0);
                ProviderQuotaSnapshot {
                    provider: ProviderKind::Codex,
                    account_slot_id: slot_opt,
                    account_label,
                    windows,
                    credits_remaining,
                    error: None,
                    updated_at: Utc::now(),
                }
            } else {
                ProviderQuotaSnapshot {
                    provider: ProviderKind::Codex,
                    account_slot_id: slot_opt,
                    account_label: None,
                    windows: Vec::new(),
                    credits_remaining: None,
                    error: Some("failed to parse Codex usage JSON".into()),
                    updated_at: Utc::now(),
                }
            }
        }
        Ok(resp) => ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some(format!("HTTP {}", resp.status())),
            updated_at: Utc::now(),
        },
        Err(e) => ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some(e.to_string()),
            updated_at: Utc::now(),
        },
    }
}

/// Summary of a Tier-1 Codex JSONL rollout migration across `CODEX_HOME` account slots.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodexTransferReport {
    pub thread_id: String,
    pub target_rollout_path: PathBuf,
    pub kept_records: usize,
    pub stripped_reasoning_items: usize,
    pub synthesized_event_msgs: usize,
}

fn find_codex_rollout_file(root: &Path, thread_id: &str) -> Option<(PathBuf, PathBuf)> {
    let sessions_dir = root.join("sessions");
    let search_root = if sessions_dir.is_dir() {
        sessions_dir
    } else {
        root.to_path_buf()
    };
    let mut stack = vec![search_root.clone()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.filter_map(Result::ok) {
            let p = entry.path();
            if p.is_dir() {
                stack.push(p);
            } else if p.extension().and_then(|e| e.to_str()) == Some("jsonl") {
                let name = p.file_name().and_then(|n| n.to_str()).unwrap_or("");
                if name.contains(thread_id) {
                    let rel = p
                        .strip_prefix(&search_root)
                        .unwrap_or(p.as_path())
                        .to_path_buf();
                    return Some((p, rel));
                }
                if let Ok(raw) = std::fs::read_to_string(&p)
                    && let Some(first_line) = raw.lines().next()
                    && first_line.contains(thread_id)
                {
                    let rel = p
                        .strip_prefix(&search_root)
                        .unwrap_or(p.as_path())
                        .to_path_buf();
                    return Some((p, rel));
                }
            }
        }
    }
    None
}

fn scrub_codex_value_fields(val: &mut Value) {
    match val {
        Value::Object(map) => {
            let remove_keys: Vec<String> = map
                .keys()
                .filter(|k| *k == "encrypted_content" || k.starts_with("creator_"))
                .cloned()
                .collect();
            for k in remove_keys {
                map.remove(&k);
            }
            for v in map.values_mut() {
                scrub_codex_value_fields(v);
            }
        }
        Value::Array(items) => {
            for item in items {
                scrub_codex_value_fields(item);
            }
        }
        _ => {}
    }
}

fn extract_codex_assistant_text(val: &Value) -> Option<String> {
    let payload = val.get("payload").unwrap_or(val);
    let role = payload.get("role").and_then(|v| v.as_str()).unwrap_or("");
    if role != "assistant" {
        return None;
    }
    let mut parts = Vec::new();
    if let Some(arr) = payload.get("content").and_then(|v| v.as_array()) {
        for block in arr {
            if let Some(t) = block.get("text").and_then(|v| v.as_str()) {
                parts.push(t.to_string());
            }
        }
    }
    if parts.is_empty()
        && let Some(t) = payload.get("text").and_then(|v| v.as_str())
    {
        parts.push(t.to_string());
    }
    (!parts.is_empty()).then(|| parts.join("\n"))
}

/// Sanitize and copy a Codex rollout JSONL from `source_home` to `target_home` (`X1-X4` safe):
/// removes reasoning/`rs_*`/`encrypted_content`/`creator_*`, renumbers `ordinal` contiguously,
/// and pairs missing `event_msg` assistant items so `thread/read` surfaces full conversation turns.
pub fn transfer_codex_rollout(
    source_home: &Path,
    target_home: &Path,
    thread_id: &str,
) -> Result<CodexTransferReport, String> {
    let (src_path, rel_path) = find_codex_rollout_file(source_home, thread_id)
        .ok_or_else(|| format!("source Codex rollout not found for thread `{thread_id}`"))?;
    let raw = std::fs::read_to_string(&src_path)
        .map_err(|e| format!("failed to read source rollout: {e}"))?;

    let mut parsed_records: Vec<Value> = Vec::new();
    let mut existing_event_msgs: std::collections::HashSet<String> =
        std::collections::HashSet::new();
    let mut stripped_reasoning_items = 0usize;

    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(mut val) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let top_type = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let payload_type = val
            .pointer("/payload/type")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let payload_id = val
            .pointer("/payload/id")
            .and_then(|v| v.as_str())
            .or_else(|| val.get("id").and_then(|v| v.as_str()))
            .unwrap_or("");

        if top_type == "reasoning" || payload_type == "reasoning" || payload_id.starts_with("rs_") {
            stripped_reasoning_items += 1;
            continue;
        }

        if (top_type == "event_msg" || payload_type == "agent_message")
            && let Some(msg) = val
                .pointer("/payload/message")
                .and_then(|v| v.as_str())
                .or_else(|| val.pointer("/payload/text").and_then(|v| v.as_str()))
        {
            existing_event_msgs.insert(msg.to_string());
        }

        scrub_codex_value_fields(&mut val);
        parsed_records.push(val);
    }

    let mut final_records: Vec<Value> = Vec::with_capacity(parsed_records.len() * 2);
    let mut synthesized_event_msgs = 0usize;
    let mut next_ordinal = 0u64;

    for mut rec in parsed_records {
        let has_ordinal = rec.get("ordinal").is_some();
        if has_ordinal {
            rec["ordinal"] = json!(next_ordinal);
            next_ordinal += 1;
        }
        let assistant_text = extract_codex_assistant_text(&rec);
        let item_id = rec
            .pointer("/payload/id")
            .and_then(|v| v.as_str())
            .map(ToOwned::to_owned);
        final_records.push(rec);

        if let Some(txt) = assistant_text
            && !existing_event_msgs.contains(&txt)
        {
            existing_event_msgs.insert(txt.clone());
            let mut ev = json!({
                "type": "event_msg",
                "payload": {
                    "type": "agent_message",
                    "item_id": item_id.unwrap_or_else(|| format!("msg_{next_ordinal}")),
                    "status": "item_completed",
                    "message": txt,
                }
            });
            if has_ordinal {
                ev["ordinal"] = json!(next_ordinal);
                next_ordinal += 1;
            }
            synthesized_event_msgs += 1;
            final_records.push(ev);
        }
    }

    let target_rollout_path = target_home.join("sessions").join(rel_path);
    if let Some(parent) = target_rollout_path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create target sessions dir: {e}"))?;
    }
    let tmp_path = target_rollout_path.with_extension("jsonl.tmp");
    let mut serialized = String::new();
    for rec in &final_records {
        let line = serde_json::to_string(rec)
            .map_err(|e| format!("failed to serialize codex record: {e}"))?;
        serialized.push_str(&line);
        serialized.push('\n');
    }
    std::fs::write(&tmp_path, serialized.as_bytes())
        .map_err(|e| format!("failed to write target rollout tmp: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&tmp_path, std::fs::Permissions::from_mode(0o600));
    }
    std::fs::rename(&tmp_path, &target_rollout_path)
        .map_err(|e| format!("failed to atomically rename target rollout: {e}"))?;

    Ok(CodexTransferReport {
        thread_id: thread_id.to_string(),
        target_rollout_path,
        kept_records: final_records.len(),
        stripped_reasoning_items,
        synthesized_event_msgs,
    })
}

fn coerce_f64(v: Option<&Value>) -> Option<f64> {
    let v = v?;
    v.as_f64()
        .or_else(|| v.as_str().and_then(|s| s.parse::<f64>().ok()))
}

fn truncate_str(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        s.to_string()
    } else {
        let mut out: String = s.chars().take(max_chars).collect();
        out.push_str("...");
        out
    }
}

// --- Paseo-Aligned Dynamic Model & Thinking Catalog Probing (`codex app-server` `model/list`) ---

fn resolve_codex_home_dir() -> PathBuf {
    std::env::var("CODEX_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|_| {
            std::env::var_os("HOME")
                .filter(|h| !h.is_empty())
                .or_else(|| std::env::var_os("USERPROFILE").filter(|h| !h.is_empty()))
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from("."))
                .join(".codex")
        })
}

pub fn format_codex_display_name(raw_display: &str, raw_id: &str) -> String {
    let base = if raw_display.trim().is_empty() {
        raw_id.trim()
    } else {
        raw_display.trim()
    };
    let lower = base.to_ascii_lowercase();
    if lower.starts_with("gpt-") && !lower.starts_with("gpt-oss") {
        let rest = &base[4..];
        let cleaned_rest = rest
            .split('-')
            .filter(|seg| !seg.is_empty())
            .map(|seg| {
                let mut chars = seg.chars();
                match chars.next() {
                    Some(c) if c.is_ascii_alphabetic() => {
                        format!("{}{}", c.to_ascii_uppercase(), chars.as_str())
                    }
                    _ => seg.to_string(),
                }
            })
            .collect::<Vec<_>>()
            .join(" ");
        return format!("GPT {cleaned_rest}");
    }
    base.to_string()
}

async fn read_codex_config_toml_defaults() -> (Option<String>, Option<ReasoningEffort>) {
    let cfg_path = resolve_codex_home_dir().join("config.toml");
    let Ok(raw) = tokio::fs::read_to_string(cfg_path).await else {
        return (None, None);
    };
    let mut cfg_model = None;
    let mut cfg_effort = None;

    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with('#') || trimmed.starts_with('[') {
            if trimmed.starts_with('[') && cfg_model.is_some() {
                break;
            }
            continue;
        }
        if let Some((k, v)) = trimmed.split_once('=') {
            let key = k.trim();
            let val = v
                .split('#')
                .next()
                .unwrap_or("")
                .trim()
                .trim_matches('"')
                .trim_matches('\'');
            if key == "model" && !val.is_empty() && cfg_model.is_none() {
                cfg_model = Some(val.to_string());
            } else if (key == "model_reasoning_effort" || key == "reasoning_effort")
                && cfg_effort.is_none()
            {
                cfg_effort = ReasoningEffort::from_slug(val);
            }
        }
    }
    (cfg_model, cfg_effort)
}

fn resolve_codex_model_default_effort(
    effort_entries: &[(ReasoningEffort, Option<String>)],
    configured_effort: Option<ReasoningEffort>,
    model_def_effort: Option<ReasoningEffort>,
) -> Option<ReasoningEffort> {
    if effort_entries.is_empty() {
        return configured_effort.or(model_def_effort);
    }
    let supports = |target: ReasoningEffort| effort_entries.iter().any(|(e, _)| *e == target);
    configured_effort
        .filter(|e| supports(*e))
        .or_else(|| model_def_effort.filter(|e| supports(*e)))
        .or_else(|| effort_entries.first().map(|(e, _)| *e))
}

fn build_codex_thinking_options(
    entries: &[(ReasoningEffort, Option<String>)],
    resolved_default: Option<ReasoningEffort>,
) -> Vec<ThinkingOptionSpec> {
    let mut out = Vec::new();
    for (eff, desc) in entries {
        if out
            .iter()
            .any(|existing: &ThinkingOptionSpec| existing.effort == *eff)
        {
            continue;
        }
        out.push(ThinkingOptionSpec {
            effort: *eff,
            label: eff.display_label().to_string(),
            description: desc.clone(),
            is_default: Some(*eff) == resolved_default,
        });
    }
    if out.is_empty()
        && let Some(def) = resolved_default
    {
        out.push(ThinkingOptionSpec {
            effort: def,
            label: def.display_label().to_string(),
            description: None,
            is_default: true,
        });
    }
    out
}

fn codex_tier_entry_supports_fast(entry: &Value) -> bool {
    if let Some(s) = entry.as_str() {
        return s.eq_ignore_ascii_case("fast") || s.eq_ignore_ascii_case("priority");
    }
    if let Some(obj) = entry.as_object() {
        let id_fast = obj
            .get("id")
            .and_then(|v| v.as_str())
            .is_some_and(|s| s.eq_ignore_ascii_case("fast") || s.eq_ignore_ascii_case("priority"));
        let name_fast = obj
            .get("name")
            .and_then(|v| v.as_str())
            .is_some_and(|s| s.eq_ignore_ascii_case("fast"));
        return id_fast || name_fast;
    }
    false
}

pub fn codex_model_supports_fast_mode(model_id: &str, item: Option<&Value>) -> bool {
    if let Some(obj) = item {
        if let Some(explicit) = obj
            .get("supportsFastMode")
            .or_else(|| obj.get("supports_fast_mode"))
            .and_then(|v| v.as_bool())
        {
            return explicit;
        }
        let mut saw_tier_metadata = false;
        if let Some(speed_tiers) = obj
            .get("additionalSpeedTiers")
            .or_else(|| obj.get("additional_speed_tiers"))
            .and_then(|v| v.as_array())
        {
            saw_tier_metadata = true;
            if speed_tiers
                .iter()
                .filter_map(|v| v.as_str())
                .any(|t| t.eq_ignore_ascii_case("fast"))
            {
                return true;
            }
        }
        if let Some(tiers) = obj
            .get("supportedServiceTiers")
            .or_else(|| obj.get("supported_service_tiers"))
            .or_else(|| obj.get("serviceTiers"))
            .or_else(|| obj.get("service_tiers"))
            .and_then(|v| v.as_array())
        {
            saw_tier_metadata = true;
            if tiers.iter().any(codex_tier_entry_supports_fast) {
                return true;
            }
        }
        if saw_tier_metadata {
            return false;
        }
    }
    let lower = model_id.trim().to_ascii_lowercase();
    if lower.starts_with("gpt-oss") {
        return false;
    }
    lower.starts_with("gpt-5") || lower.starts_with("gpt-6") || lower.contains("codex")
}

pub async fn fallback_codex_models() -> ProviderModelCatalog {
    let (cfg_model, cfg_effort) = read_codex_config_toml_defaults().await;

    // 1. Try reading `~/.codex/models_cache.json` written by Codex CLI
    let cache_path = resolve_codex_home_dir().join("models_cache.json");
    if let Ok(raw) = tokio::fs::read_to_string(cache_path).await
        && let Ok(val) = serde_json::from_str::<Value>(&raw)
        && let Some(arr) = val.get("models").and_then(|v| v.as_array())
    {
        let mut parsed_models = Vec::new();
        for item in arr {
            let visibility = item
                .get("visibility")
                .and_then(|v| v.as_str())
                .unwrap_or("list");
            let hidden = item
                .get("hidden")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            if visibility == "hide" || hidden {
                continue;
            }
            let Some(id) = item
                .get("slug")
                .or_else(|| item.get("id"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
            else {
                continue;
            };
            let display_raw = item
                .get("display_name")
                .or_else(|| item.get("displayName"))
                .and_then(|v| v.as_str())
                .unwrap_or(id);
            let description = item
                .get("description")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let model_default_eff = item
                .get("default_reasoning_level")
                .or_else(|| item.get("defaultReasoningEffort"))
                .and_then(|v| v.as_str())
                .and_then(ReasoningEffort::from_slug);

            let mut effort_entries = Vec::new();
            if let Some(levels) = item
                .get("supported_reasoning_levels")
                .or_else(|| item.get("supportedReasoningEfforts"))
                .and_then(|v| v.as_array())
            {
                for lvl in levels {
                    if let Some(slug) = lvl
                        .get("effort")
                        .or_else(|| lvl.get("reasoningEffort"))
                        .and_then(|v| v.as_str())
                        && let Some(eff) = ReasoningEffort::from_slug(slug)
                    {
                        let desc = lvl
                            .get("description")
                            .and_then(|v| v.as_str())
                            .map(ToOwned::to_owned);
                        effort_entries.push((eff, desc));
                    }
                }
            }
            let resolved_eff =
                resolve_codex_model_default_effort(&effort_entries, cfg_effort, model_default_eff);

            parsed_models.push(ProviderModelSpec {
                id: id.to_string(),
                label: format_codex_display_name(display_raw, id),
                description,
                is_default: false,
                default_effort: resolved_eff,
                thinking_options: build_codex_thinking_options(&effort_entries, resolved_eff),
                supports_fast_mode: codex_model_supports_fast_mode(id, Some(item)),
            });
        }

        if !parsed_models.is_empty() {
            let has_cfg = cfg_model
                .as_deref()
                .is_some_and(|m| parsed_models.iter().any(|pm| pm.id == m));
            for (idx, pm) in parsed_models.iter_mut().enumerate() {
                pm.is_default = if has_cfg {
                    cfg_model.as_deref() == Some(pm.id.as_str())
                } else {
                    idx == 0
                };
            }
            return ProviderModelCatalog {
                provider: ProviderKind::Codex,
                models: parsed_models,
                configured_default_model: cfg_model,
                configured_default_effort: cfg_effort,
            };
        }
    }

    // 2. Built-in static catalog matching Codex 0.169+ when CLI is not installed on host
    let full_efforts = vec![
        (
            ReasoningEffort::Low,
            Some("Fast responses with lighter reasoning".to_string()),
        ),
        (
            ReasoningEffort::Medium,
            Some("Balances speed and reasoning depth".to_string()),
        ),
        (
            ReasoningEffort::High,
            Some("Greater reasoning depth for complex problems".to_string()),
        ),
        (
            ReasoningEffort::Xhigh,
            Some("Extra high reasoning depth".to_string()),
        ),
        (
            ReasoningEffort::Max,
            Some("Maximum reasoning depth for the hardest problems".to_string()),
        ),
        (
            ReasoningEffort::Ultra,
            Some("Maximum reasoning with automatic task delegation".to_string()),
        ),
    ];
    let luna_efforts: Vec<(ReasoningEffort, Option<String>)> = full_efforts
        .iter()
        .filter(|(eff, _)| *eff != ReasoningEffort::Ultra)
        .cloned()
        .collect();
    let presets = [
        (
            "gpt-6.2-sol",
            "GPT 6.2 Sol",
            "Fast, go-to model for coding and everyday work.",
            ReasoningEffort::Low,
            true,
        ),
        (
            "gpt-6.2-astra",
            "GPT 6.2 Astra",
            "Most capable model for complex coding and professional work.",
            ReasoningEffort::Low,
            false,
        ),
        (
            "gpt-6.1-terra",
            "GPT 6.1 Terra",
            "Efficient model for visual understanding and computer use.",
            ReasoningEffort::Low,
            false,
        ),
        (
            "gpt-6.1-sol",
            "GPT 6.1 Sol",
            "Previous generation model for coding and everyday work.",
            ReasoningEffort::Low,
            false,
        ),
        (
            "gpt-6-astra",
            "GPT 6 Astra",
            "Previous generation model for complex coding and professional work.",
            ReasoningEffort::Medium,
            false,
        ),
        (
            "gpt-6-sol",
            "GPT 6 Sol",
            "Legacy model for coding and everyday work.",
            ReasoningEffort::Medium,
            false,
        ),
        (
            "gpt-6-luna",
            "GPT 6 Luna",
            "Fast and affordable model for easier tasks.",
            ReasoningEffort::Medium,
            false,
        ),
    ];

    let has_cfg = cfg_model
        .as_deref()
        .is_some_and(|m| presets.iter().any(|(id, ..)| *id == m));
    let models = presets
        .into_iter()
        .map(|(id, label, desc, def_eff, is_def)| {
            let entries = if id.contains("luna") {
                &luna_efforts
            } else {
                &full_efforts
            };
            let resolved_eff =
                resolve_codex_model_default_effort(entries, cfg_effort, Some(def_eff))
                    .unwrap_or(def_eff);
            ProviderModelSpec {
                id: id.to_string(),
                label: label.to_string(),
                description: desc.to_string(),
                is_default: if has_cfg {
                    cfg_model.as_deref() == Some(id)
                } else {
                    is_def
                },
                default_effort: Some(resolved_eff),
                thinking_options: build_codex_thinking_options(entries, Some(resolved_eff)),
                supports_fast_mode: codex_model_supports_fast_mode(id, None),
            }
        })
        .collect();

    ProviderModelCatalog {
        provider: ProviderKind::Codex,
        models,
        configured_default_model: cfg_model,
        configured_default_effort: cfg_effort,
    }
}

pub async fn probe_codex_models(executable: Option<&Path>) -> ProviderModelCatalog {
    let Some(exe) = executable else {
        return fallback_codex_models().await;
    };

    let rpc_res = tokio::time::timeout(Duration::from_secs(6), async {
        let startup_mutex = codex_startup_mutex_for(&resolve_default_codex_home());
        let _startup_guard = startup_mutex.lock().await;
        let mut cmd = crate::headless_tokio_command(exe);
        cmd.arg("app-server")
            .env("NO_COLOR", "1")
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);
        crate::shell_snapshot::apply_cached_shell_env(&mut cmd);
        let mut child = cmd.spawn().map_err(|e| e.to_string())?;

        let Some(mut stdin) = child.stdin.take() else {
            return Err("codex stdin unavailable".to_string());
        };
        let Some(stdout) = child.stdout.take() else {
            return Err("codex stdout unavailable".to_string());
        };
        let mut lines = BufReader::new(stdout).lines();

        let init_req = json!({
            "id": 1u64,
            "method": "initialize",
            "params": {
                "clientInfo": {
                    "name": "orbit_model_probe",
                    "title": "Orbit Codex Catalog Probe",
                    "version": env!("CARGO_PKG_VERSION")
                },
                "capabilities": {
                    "experimentalApi": true
                }
            }
        });
        stdin
            .write_all(format!("{init_req}\n").as_bytes())
            .await
            .map_err(|e| e.to_string())?;
        stdin.flush().await.map_err(|e| e.to_string())?;

        while let Ok(Some(line)) = lines.next_line().await {
            if let Ok(v) = serde_json::from_str::<Value>(&line)
                && v.get("id").and_then(|x| x.as_u64()) == Some(1)
            {
                break;
            }
        }
        drop(_startup_guard);

        let batch = format!(
            "{}\n{}\n{}\n",
            json!({ "method": "initialized", "params": {} }),
            json!({ "id": 2u64, "method": "model/list", "params": { "includeHidden": false } }),
            json!({ "id": 3u64, "method": "config/read", "params": {} }),
        );
        stdin
            .write_all(batch.as_bytes())
            .await
            .map_err(|e| e.to_string())?;
        stdin.flush().await.map_err(|e| e.to_string())?;

        let mut model_list_res: Option<Value> = None;
        let mut config_read_res: Option<Value> = None;

        while let Ok(Some(line)) = lines.next_line().await {
            let Ok(v) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            match v.get("id").and_then(|x| x.as_u64()) {
                Some(2) => model_list_res = v.get("result").cloned(),
                Some(3) => config_read_res = v.get("result").cloned(),
                _ => {}
            }
            if model_list_res.is_some() && config_read_res.is_some() {
                break;
            }
        }

        let _ = child.kill().await;
        Ok::<(Option<Value>, Option<Value>), String>((model_list_res, config_read_res))
    })
    .await;

    let Ok(Ok((Some(list_val), cfg_val))) = rpc_res else {
        return fallback_codex_models().await;
    };

    let (toml_model, toml_effort) = read_codex_config_toml_defaults().await;
    let cfg_obj = cfg_val.as_ref().and_then(|v| v.get("config"));
    let configured_model = cfg_obj
        .and_then(|c| c.get("model"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .map(ToOwned::to_owned)
        .or(toml_model);
    let configured_effort = cfg_obj
        .and_then(|c| {
            c.get("model_reasoning_effort")
                .or_else(|| c.get("modelReasoningEffort"))
        })
        .and_then(|v| v.as_str())
        .and_then(ReasoningEffort::from_slug)
        .or(toml_effort);

    let Some(data) = list_val.get("data").and_then(|v| v.as_array()) else {
        return fallback_codex_models().await;
    };

    let has_cfg_model = configured_model.as_deref().is_some_and(|cm| {
        data.iter()
            .any(|item| item.get("id").and_then(|v| v.as_str()) == Some(cm))
    });

    let mut models = Vec::new();
    for item in data {
        if item
            .get("hidden")
            .and_then(|v| v.as_bool())
            .unwrap_or(false)
        {
            continue;
        }
        let Some(id) = item
            .get("id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
        else {
            continue;
        };
        let display_name = item
            .get("displayName")
            .and_then(|v| v.as_str())
            .unwrap_or(id);
        let description = item
            .get("description")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let item_is_default = item
            .get("isDefault")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let model_def_effort = item
            .get("defaultReasoningEffort")
            .and_then(|v| v.as_str())
            .and_then(ReasoningEffort::from_slug);

        let mut effort_entries = Vec::new();
        if let Some(arr) = item
            .get("supportedReasoningEfforts")
            .and_then(|v| v.as_array())
        {
            for entry in arr {
                if let Some(slug) = entry.get("reasoningEffort").and_then(|v| v.as_str())
                    && let Some(eff) = ReasoningEffort::from_slug(slug)
                {
                    let desc = entry
                        .get("description")
                        .and_then(|v| v.as_str())
                        .map(ToOwned::to_owned);
                    effort_entries.push((eff, desc));
                }
            }
        }
        let resolved_default_effort = resolve_codex_model_default_effort(
            &effort_entries,
            configured_effort,
            model_def_effort,
        );

        models.push(ProviderModelSpec {
            id: id.to_string(),
            label: format_codex_display_name(display_name, id),
            description,
            is_default: if has_cfg_model {
                configured_model.as_deref() == Some(id)
            } else {
                item_is_default
            },
            default_effort: resolved_default_effort,
            thinking_options: build_codex_thinking_options(
                &effort_entries,
                resolved_default_effort,
            ),
            supports_fast_mode: codex_model_supports_fast_mode(id, Some(item)),
        });
    }

    if models.is_empty() {
        return fallback_codex_models().await;
    }

    if !models.iter().any(|m| m.is_default)
        && let Some(first) = models.first_mut()
    {
        first.is_default = true;
    }

    ProviderModelCatalog {
        provider: ProviderKind::Codex,
        models,
        configured_default_model: configured_model,
        configured_default_effort: configured_effort,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::driver::PromptOrigin;
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;

    fn sample_cfg(fast_mode: bool) -> SessionLaunchConfig {
        SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_codex_test".into(),
            provider: ProviderKind::Codex,
            executable: PathBuf::from("/usr/bin/codex"),
            orbit_exe: PathBuf::from("/usr/bin/orbit"),
            shim_socket: PathBuf::from("/tmp/codex.sock"),
            runtime_dir: std::env::temp_dir(),
            cwd: PathBuf::from("/repo"),
            extra_dirs: Vec::new(),
            attachments_dir: None,
            model: Some("gpt-5.4".into()),
            effort: Some(ReasoningEffort::Medium),
            fast_mode,
            mode: SessionMode::AcceptEdits,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: Arc::new(AtomicU64::new(0)),
            persisted_active_turn_id: None,
            persisted_turn_step_seq: 0,
            persisted_open_assistant_segments: vec![],
            persisted_deferred_prompts: vec![],
            persisted_settled_turn_ids: Default::default(),
            persisted_reattach_state: Default::default(),
            fallback_handoff_context: None,
            persisted_running_bg_tasks: Vec::new(),
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: None,
            acp_spec: None,
        }
    }

    #[test]
    fn launch_args_and_rpc_params_respect_fast_mode() {
        assert_eq!(
            build_codex_launch_args(false, &SessionMode::AcceptEdits),
            vec!["app-server"]
        );
        assert_eq!(
            build_codex_launch_args(true, &SessionMode::AcceptEdits),
            vec!["app-server", "-c", "service_tier=\"fast\""]
        );
        assert_eq!(
            build_codex_launch_args(false, &SessionMode::FullAccess),
            vec![
                "app-server",
                "-c",
                "approval_policy=\"never\"",
                "-c",
                "sandbox_mode=\"danger-full-access\"",
            ]
        );

        let empty_cfg = serde_json::Map::new();
        let off_thread = build_codex_thread_start_params(
            &sample_cfg(false),
            "on-request",
            "workspace-write",
            &empty_cfg,
        );
        assert!(off_thread.get("serviceTier").is_none());
        assert!(off_thread.get("service_tier").is_none());

        let on_thread = build_codex_thread_start_params(
            &sample_cfg(true),
            "on-request",
            "workspace-write",
            &empty_cfg,
        );
        assert_eq!(on_thread["serviceTier"], json!("fast"));
        assert!(on_thread.get("service_tier").is_none());

        let resume_off = build_codex_thread_resume_params(
            "thr_old",
            None,
            false,
            "on-request",
            "workspace-write",
            &empty_cfg,
        );
        assert!(resume_off.get("model").is_none());
        assert!(resume_off.get("serviceTier").is_none());
        assert_eq!(resume_off["approvalPolicy"], json!("on-request"));
        assert_eq!(resume_off["sandbox"], json!("workspace-write"));
        let resume_on = build_codex_thread_resume_params(
            "thr_old",
            Some("gpt-6.1-terra"),
            true,
            "never",
            "danger-full-access",
            &empty_cfg,
        );
        assert_eq!(resume_on["model"], json!("gpt-6.1-terra"));
        assert_eq!(resume_on["serviceTier"], json!("fast"));
        assert_eq!(resume_on["approvalPolicy"], json!("never"));
        assert_eq!(resume_on["sandbox"], json!("danger-full-access"));

        let cfg = sample_cfg(false);
        let turn_uncontrolled_off = build_codex_turn_start_params(
            &cfg,
            "thr_1",
            &SessionMode::AcceptEdits,
            false,
            &Some("gpt-5.4".into()),
            Some(ReasoningEffort::High),
            false,
            false,
            json!([]),
        );
        assert!(turn_uncontrolled_off.get("serviceTier").is_none());

        let turn_on = build_codex_turn_start_params(
            &cfg,
            "thr_1",
            &SessionMode::AcceptEdits,
            false,
            &Some("gpt-5.4".into()),
            Some(ReasoningEffort::High),
            true,
            true,
            json!([]),
        );
        assert_eq!(turn_on["serviceTier"], json!("fast"));

        let turn_explicit_reset = build_codex_turn_start_params(
            &cfg,
            "thr_1",
            &SessionMode::AcceptEdits,
            false,
            &Some("gpt-5.4".into()),
            Some(ReasoningEffort::High),
            false,
            true,
            json!([]),
        );
        assert_eq!(
            turn_explicit_reset
                .as_object()
                .expect("object")
                .get("serviceTier"),
            Some(&Value::Null)
        );
    }

    #[test]
    fn codex_catalog_marks_gpt5_and_codex_models_as_fast_capable() {
        assert!(codex_model_supports_fast_mode("gpt-5.4", None));
        assert!(codex_model_supports_fast_mode("gpt-5.3-codex", None));
        assert!(codex_model_supports_fast_mode("gpt-6.2-sol", None));
        assert!(!codex_model_supports_fast_mode("gpt-oss-120b", None));
        assert!(!codex_model_supports_fast_mode("o3-mini", None));
        assert!(codex_model_supports_fast_mode(
            "custom-model",
            Some(&json!({ "supportedServiceTiers": ["standard", "fast"] }))
        ));
        assert!(codex_model_supports_fast_mode(
            "custom-model",
            Some(&json!({ "additionalSpeedTiers": ["fast"] }))
        ));
        assert!(codex_model_supports_fast_mode(
            "custom-model",
            Some(&json!({ "serviceTiers": [{ "id": "priority", "name": "Fast" }] }))
        ));
        assert!(!codex_model_supports_fast_mode(
            "gpt-6.1-terra",
            Some(&json!({ "additionalSpeedTiers": [], "serviceTiers": [] }))
        ));
        assert!(!codex_model_supports_fast_mode(
            "gpt-5.4",
            Some(&json!({ "supportsFastMode": false }))
        ));
    }

    #[tokio::test]
    async fn codex_live_fast_mode_toggle_updates_subsequent_turn_start() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let sock_path = std::env::temp_dir().join(format!(
            "orbit_test_codex_fast_toggle_{}.sock",
            uuid::Uuid::new_v4().simple()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");
        let observed_turns: Arc<tokio::sync::Mutex<Vec<Value>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let observed_bg = Arc::clone(&observed_turns);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;

            async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
                let frame = ShimFrame::StdoutLine {
                    seq: Some(*seq),
                    line: v.to_string(),
                };
                *seq += 1;
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
                let _ = wh.flush().await;
            }

            let mut ack = serde_json::to_string(&ShimFrame::AttachAck {
                latest_seq: 0,
                earliest_buffered_seq: 0,
                dispatched_prompts: Vec::new(),
                prompt_tracking: false,
                tracking_truncated: false,
                evicted_through_seq: None,
                write_stdin_ack_supported: false,
                write_idempotency_supported: false,
                shim_instance_id: None,
                exit_ledger_path: None,
                dispatched_control_ids: Vec::new(),
                control_tracking: false,
            })
            .expect("ack");
            ack.push('\n');
            let _ = wh.write_all(ack.as_bytes()).await;
            let _ = wh.flush().await;

            while let Ok(Some(raw)) = lines.next_line().await {
                let Ok(ShimFrame::WriteStdin { line, .. }) =
                    serde_json::from_str::<ShimFrame>(&raw)
                else {
                    continue;
                };
                let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let id = rpc.get("id").cloned().unwrap_or(Value::Null);
                let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
                match method {
                    "thread/start" => {
                        assert!(rpc["params"].get("serviceTier").is_none());
                        assert!(rpc["params"].get("service_tier").is_none());
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": id,
                                "result": {
                                    "thread": { "id": "thr_live_1" },
                                    "model": "gpt-5.4"
                                }
                            }),
                        )
                        .await;
                    }
                    "turn/start" => {
                        let turn_idx = {
                            let mut guard = observed_bg.lock().await;
                            guard.push(rpc["params"].clone());
                            guard.len()
                        };
                        let nat_tid = format!("nat_turn_{turn_idx}");
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": id,
                                "result": { "turn": { "id": nat_tid } }
                            }),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "turn/completed",
                                "params": { "turn": { "id": nat_tid, "status": "completed" } }
                            }),
                        )
                        .await;
                        if turn_idx >= 2 {
                            break;
                        }
                    }
                    _ => {}
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect mock");
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let mut cfg = sample_cfg(false);
        cfg.shim_socket = sock_path.clone();

        let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        // Toggle fast mode ON without specifying model/effort -> must preserve existing model & effort!
        cmd_tx
            .send(DriverCommand::SetConfig {
                model: None,
                effort: None,
                fast_mode: Some(true),
                ack: None,
            })
            .await
            .expect("toggle on");
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t1".into(),
                prompt: "first".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("prompt 1");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("turn 1 timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        // Toggle fast mode OFF -> next turn omits service_tier
        cmd_tx
            .send(DriverCommand::SetConfig {
                model: None,
                effort: None,
                fast_mode: Some(false),
                ack: None,
            })
            .await
            .expect("toggle off");
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t2".into(),
                prompt: "second".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("prompt 2");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("turn 2 timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        let turns = observed_turns.lock().await;
        assert_eq!(turns.len(), 2);
        assert_eq!(turns[0]["serviceTier"], json!("fast"));
        assert!(turns[0].get("service_tier").is_none());
        assert_eq!(turns[0]["model"], json!("gpt-5.4"));
        assert_eq!(turns[0]["effort"], json!("medium"));
        assert_eq!(
            turns[1].as_object().expect("turn 2 obj").get("serviceTier"),
            Some(&Value::Null)
        );
        assert_eq!(turns[1]["model"], json!("gpt-5.4"));
        assert_eq!(turns[1]["effort"], json!("medium"));

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[tokio::test]
    async fn codex_start_fast_true_then_toggle_false_sends_null_service_tier() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let sock_path = std::env::temp_dir().join(format!(
            "orbit_test_codex_fast_reset_{}.sock",
            uuid::Uuid::new_v4().simple()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");
        let observed_thread_start: Arc<tokio::sync::Mutex<Option<Value>>> =
            Arc::new(tokio::sync::Mutex::new(None));
        let observed_turns: Arc<tokio::sync::Mutex<Vec<Value>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let observed_ts_bg = Arc::clone(&observed_thread_start);
        let observed_turns_bg = Arc::clone(&observed_turns);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;

            async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
                let frame = ShimFrame::StdoutLine {
                    seq: Some(*seq),
                    line: v.to_string(),
                };
                *seq += 1;
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
                let _ = wh.flush().await;
            }

            let mut ack = serde_json::to_string(&ShimFrame::AttachAck {
                latest_seq: 0,
                earliest_buffered_seq: 0,
                dispatched_prompts: Vec::new(),
                prompt_tracking: false,
                tracking_truncated: false,
                evicted_through_seq: None,
                write_stdin_ack_supported: false,
                write_idempotency_supported: false,
                shim_instance_id: None,
                exit_ledger_path: None,
                dispatched_control_ids: Vec::new(),
                control_tracking: false,
            })
            .expect("ack");
            ack.push('\n');
            let _ = wh.write_all(ack.as_bytes()).await;
            let _ = wh.flush().await;

            while let Ok(Some(raw)) = lines.next_line().await {
                let Ok(ShimFrame::WriteStdin { line, .. }) =
                    serde_json::from_str::<ShimFrame>(&raw)
                else {
                    continue;
                };
                let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let id = rpc.get("id").cloned().unwrap_or(Value::Null);
                let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
                match method {
                    "thread/start" => {
                        *observed_ts_bg.lock().await = Some(rpc["params"].clone());
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": id,
                                "result": {
                                    "thread": { "id": "thr_fast_init" },
                                    "model": "gpt-5.4"
                                }
                            }),
                        )
                        .await;
                    }
                    "turn/start" => {
                        observed_turns_bg.lock().await.push(rpc["params"].clone());
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": id,
                                "result": { "turn": { "id": "nat_turn_reset" } }
                            }),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "turn/completed",
                                "params": { "turn": { "id": "nat_turn_reset", "status": "completed" } }
                            }),
                        )
                        .await;
                        break;
                    }
                    _ => {}
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect mock");
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let mut cfg = sample_cfg(true);
        cfg.shim_socket = sock_path.clone();

        let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        // Disable fast mode on a session that booted with `fast_mode: true`
        cmd_tx
            .send(DriverCommand::SetConfig {
                model: None,
                effort: None,
                fast_mode: Some(false),
                ack: None,
            })
            .await
            .expect("toggle off");
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_reset".into(),
                prompt: "standard tier please".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("prompt");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("turn timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        let ts = observed_thread_start
            .lock()
            .await
            .clone()
            .expect("thread/start observed");
        assert_eq!(ts["serviceTier"], json!("fast"));

        let turns = observed_turns.lock().await;
        assert_eq!(turns.len(), 1);
        assert_eq!(
            turns[0].as_object().expect("turn obj").get("serviceTier"),
            Some(&Value::Null),
            "toggling true -> false must emit explicit null serviceTier to override -c service_tier=fast"
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn codex_turn_usage_tracker_emits_once_per_turn_without_reasoning_double_count() {
        let mut tracker = CodexTurnUsageTracker::default();

        // Turn 1: 3 tool-call steps. `outputTokens` ALREADY includes `reasoningOutputTokens`.
        // `tokenUsage.total` is cumulative across the thread; `tokenUsage.last` is the single call.
        tracker.on_token_usage_updated(&json!({
            "model": "gpt-5.4",
            "tokenUsage": {
                "modelContextWindow": 272000,
                "last": { "inputTokens": 20000, "cachedInputTokens": 12000, "outputTokens": 800, "reasoningOutputTokens": 500 },
                "total": { "inputTokens": 20000, "cachedInputTokens": 12000, "outputTokens": 800, "reasoningOutputTokens": 500 }
            }
        }));
        tracker.on_token_usage_updated(&json!({
            "tokenUsage": {
                "last": { "inputTokens": 28000, "cachedInputTokens": 20000, "outputTokens": 1100, "reasoningOutputTokens": 700 },
                "total": { "inputTokens": 48000, "cachedInputTokens": 32000, "outputTokens": 1900, "reasoningOutputTokens": 1200 }
            }
        }));
        tracker.on_token_usage_updated(&json!({
            "tokenUsage": {
                "last": { "inputTokens": 35000, "cachedInputTokens": 30000, "outputTokens": 900, "reasoningOutputTokens": 400 },
                "total": { "inputTokens": 83000, "cachedInputTokens": 62000, "outputTokens": 2800, "reasoningOutputTokens": 1600 }
            }
        }));

        // Emit once on `turn/completed` (without inline turn.usage -> uses total delta)
        let ev1 = tracker
            .finalize_turn(&json!({ "turn": { "status": "completed" } }))
            .expect("turn 1 usage");
        match ev1 {
            DriverEvent::TurnUsage {
                input_tokens,
                output_tokens,
                cache_read_tokens,
                cache_write_tokens,
                last_call_prompt_tokens,
                context_window_tokens,
                model,
            } => {
                // Uncached input = 83000 - 62000 = 21000
                assert_eq!(input_tokens, 21_000);
                // Output is 2800 (NOT 2800 + 1600!)
                assert_eq!(output_tokens, 2_800);
                assert_eq!(cache_read_tokens, 62_000);
                assert_eq!(cache_write_tokens, 0);
                // Instantaneous single-call prompt occupancy is 35000 (NOT 83000!)
                assert_eq!(last_call_prompt_tokens, Some(35_000));
                assert_eq!(context_window_tokens, Some(272_000));
                assert_eq!(model.as_deref(), Some("gpt-5.4"));
            }
            other => panic!("expected TurnUsage, got {other:?}"),
        }

        // Turn 2: `total` continues growing cumulatively; tracker must emit ONLY the delta for Turn 2.
        tracker.on_token_usage_updated(&json!({
            "tokenUsage": {
                "last": { "inputTokens": 42000, "cachedInputTokens": 36000, "outputTokens": 600, "reasoningOutputTokens": 200 },
                "total": { "inputTokens": 125000, "cachedInputTokens": 98000, "outputTokens": 3400, "reasoningOutputTokens": 1800 }
            }
        }));
        let ev2 = tracker
            .finalize_turn(&json!({ "turn": { "status": "completed" } }))
            .expect("turn 2 usage");
        match ev2 {
            DriverEvent::TurnUsage {
                input_tokens,
                output_tokens,
                cache_read_tokens,
                last_call_prompt_tokens,
                ..
            } => {
                // Delta total input = 125000 - 83000 = 42000; delta cache = 98000 - 62000 = 36000; uncached = 6000
                assert_eq!(input_tokens, 6_000);
                assert_eq!(output_tokens, 600);
                assert_eq!(cache_read_tokens, 36_000);
                assert_eq!(last_call_prompt_tokens, Some(42_000));
            }
            other => panic!("expected TurnUsage, got {other:?}"),
        }
    }

    #[test]
    fn codex_plan_mode_turn_start_params_require_model_and_include_effort() {
        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_plan".into(),
            provider: ProviderKind::Codex,
            executable: PathBuf::from("/bin/true"),
            orbit_exe: PathBuf::from("/bin/true"),
            shim_socket: PathBuf::from("/tmp/plan.sock"),
            runtime_dir: std::env::temp_dir(),
            cwd: PathBuf::from("/tmp/repo"),
            extra_dirs: vec![],
            attachments_dir: None,
            model: Some("gpt-5.4".into()),
            effort: Some(ReasoningEffort::High),
            fast_mode: false,
            mode: SessionMode::Plan,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: Arc::new(AtomicU64::new(0)),
            persisted_active_turn_id: None,
            persisted_turn_step_seq: 0,
            persisted_open_assistant_segments: vec![],
            persisted_deferred_prompts: vec![],
            persisted_settled_turn_ids: Default::default(),
            persisted_reattach_state: Default::default(),
            fallback_handoff_context: None,
            persisted_running_bg_tasks: vec![],
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: None,
            acp_spec: None,
        };

        // With model + effort: collaborationMode includes required `settings.model` + `reasoning_effort`
        let with_model = build_codex_turn_start_params(
            &cfg,
            "thr_1",
            &SessionMode::Plan,
            false,
            &Some("gpt-5.4".to_string()),
            Some(ReasoningEffort::High),
            false,
            false,
            json!([]),
        );
        assert_eq!(with_model["collaborationMode"]["mode"], json!("plan"));
        assert_eq!(
            with_model["collaborationMode"]["settings"]["model"],
            json!("gpt-5.4")
        );
        assert_eq!(
            with_model["collaborationMode"]["settings"]["reasoning_effort"],
            json!("high")
        );
        assert_eq!(with_model["sandboxPolicy"]["type"], json!("readOnly"));

        // Exiting Plan mode -> Default MUST explicitly emit `collaborationMode: "default"` so
        // Codex app-server does not keep the thread stuck in Plan collaboration mode.
        let exiting_plan = build_codex_turn_start_params(
            &cfg,
            "thr_1",
            &SessionMode::Default,
            true,
            &Some("gpt-5.4".to_string()),
            Some(ReasoningEffort::High),
            false,
            false,
            json!([]),
        );
        assert_eq!(exiting_plan["collaborationMode"]["mode"], json!("default"));
        assert_eq!(
            exiting_plan["collaborationMode"]["settings"]["model"],
            json!("gpt-5.4")
        );
        assert_eq!(
            exiting_plan["collaborationMode"]["settings"]["reasoning_effort"],
            json!("high")
        );
        assert_eq!(
            exiting_plan["sandboxPolicy"]["type"],
            json!("workspaceWrite")
        );

        // With model but no effort: omits `reasoning_effort`, keeps `model`
        let with_model_no_effort = build_codex_turn_start_params(
            &cfg,
            "thr_1",
            &SessionMode::Plan,
            false,
            &Some("gpt-5.4".to_string()),
            None,
            false,
            false,
            json!([]),
        );
        assert_eq!(
            with_model_no_effort["collaborationMode"]["settings"]["model"],
            json!("gpt-5.4")
        );
        assert!(
            with_model_no_effort["collaborationMode"]["settings"]
                .get("reasoning_effort")
                .is_none()
        );

        // Without model (None or empty): omit `collaborationMode` so app-server never rejects with missing `model`
        for empty_model in [None, Some(String::new()), Some("   ".to_string())] {
            let without_model = build_codex_turn_start_params(
                &cfg,
                "thr_1",
                &SessionMode::Plan,
                false,
                &empty_model,
                Some(ReasoningEffort::Medium),
                false,
                false,
                json!([]),
            );
            assert!(
                without_model.get("collaborationMode").is_none(),
                "must omit collaborationMode when model is unset/empty"
            );
            assert_eq!(without_model["sandboxPolicy"]["type"], json!("readOnly"));
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn codex_turn_start_rpc_error_clears_running_and_startup_interrupt_fires_on_turn_started()
    {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let short_id: String = uuid::Uuid::new_v4()
            .simple()
            .to_string()
            .chars()
            .take(8)
            .collect();
        let sock_path = std::env::temp_dir().join(format!("o_cdx_err_{short_id}.sock"));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        let interrupted_turn_ids: Arc<tokio::sync::Mutex<Vec<String>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let int_bg = Arc::clone(&interrupted_turn_ids);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;

            async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
                let frame = ShimFrame::StdoutLine {
                    seq: Some(*seq),
                    line: v.to_string(),
                };
                *seq += 1;
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
            }

            let mut turn_start_count = 0u32;
            while let Ok(Some(raw_line)) = lines.next_line().await {
                let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw_line) else {
                    continue;
                };
                let ShimFrame::WriteStdin { line, .. } = frame else {
                    continue;
                };
                let Ok(req) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                match method {
                    "thread/start" => {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": req["id"],
                                "result": { "thread": { "id": "thr_err_test" } }
                            }),
                        )
                        .await;
                    }
                    "turn/start" => {
                        turn_start_count += 1;
                        if turn_start_count == 1 {
                            // Reject first turn/start with RPC error
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "id": req["id"],
                                    "error": {
                                        "code": -32602,
                                        "message": "Invalid request: missing field `model`"
                                    }
                                }),
                            )
                            .await;
                        } else if turn_start_count == 2 {
                            // Delay `turn/started` slightly so Interrupt arrives during startup window
                            tokio::time::sleep(Duration::from_millis(60)).await;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "id": req["id"],
                                    "result": {}
                                }),
                            )
                            .await;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "method": "turn/started",
                                    "params": { "turn": { "id": "nat_turn_2" } }
                                }),
                            )
                            .await;
                        }
                    }
                    "turn/interrupt" => {
                        let tid = req
                            .pointer("/params/turnId")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string();
                        int_bg.lock().await.push(tid.clone());
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "turn/completed",
                                "params": { "turn": { "id": tid, "status": "interrupted" } }
                            }),
                        )
                        .await;
                    }
                    _ => {}
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect");
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_cdx_err".into(),
            provider: ProviderKind::Codex,
            executable: PathBuf::from("/bin/true"),
            orbit_exe: PathBuf::from("/bin/true"),
            shim_socket: sock_path.clone(),
            runtime_dir: std::env::temp_dir(),
            cwd: std::env::temp_dir(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: Some("gpt-5.4".into()),
            effort: None,
            fast_mode: false,
            mode: SessionMode::Plan,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: Arc::new(AtomicU64::new(0)),
            persisted_active_turn_id: None,
            persisted_turn_step_seq: 0,
            persisted_open_assistant_segments: vec![],
            persisted_deferred_prompts: vec![],
            persisted_settled_turn_ids: Default::default(),
            persisted_reattach_state: Default::default(),
            fallback_handoff_context: None,
            persisted_running_bg_tasks: vec![],
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: None,
            acp_spec: None,
        };

        let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        // 1. First `turn/start` returns RPC error -> driver must transition out of Running to Error!
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_err_1".into(),
                prompt: "bad turn".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send 1");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("err wait")
                .expect("ev");
            if let DriverEvent::StatusChanged(AgentStatus::Error {
                message,
                recoverable,
            }) = ev
            {
                assert!(recoverable);
                assert!(message.contains("missing field"));
                break;
            }
        }

        // 2. Second `turn/start` can now dispatch cleanly (not stuck in Running!), and Interrupt
        // during the `turn/start`..`turn/started` startup window must fire once `turn/started` arrives!
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_win_2".into(),
                prompt: "slow startup".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send 2");
        // Wait for Running status (meaning `turn/start` was sent, before `turn/started` arrives)
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("running wait")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Running { .. })) {
                break;
            }
        }
        cmd_tx
            .send(DriverCommand::Interrupt)
            .await
            .expect("interrupt during startup window");

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("idle wait")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }
        assert_eq!(
            *interrupted_turn_ids.lock().await,
            vec!["nat_turn_2".to_string()],
            "startup-window Interrupt must fire turn/interrupt as soon as turn/started delivers native_turn_id"
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn codex_queue_steer_and_interrupt_and_drain_queue_delivery_lifecycle() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use std::sync::atomic::AtomicUsize;
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let short_id: String = uuid::Uuid::new_v4()
            .simple()
            .to_string()
            .chars()
            .take(8)
            .collect();
        let sock_path = std::env::temp_dir().join(format!("o_cdx_deliv_{short_id}.sock"));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        let interrupt_count = Arc::new(AtomicUsize::new(0));
        let int_bg = Arc::clone(&interrupt_count);
        let steer_count = Arc::new(AtomicUsize::new(0));
        let steer_bg = Arc::clone(&steer_count);
        let started_turns: Arc<tokio::sync::Mutex<Vec<String>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let turns_bg = Arc::clone(&started_turns);
        let (finish_t1_tx, mut finish_t1_rx) = mpsc::channel::<()>(2);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;

            async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
                let frame = ShimFrame::StdoutLine {
                    seq: Some(*seq),
                    line: v.to_string(),
                };
                *seq += 1;
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
            }

            let mut active_nat_tid: Option<String> = None;
            let mut turn_num = 0usize;
            loop {
                tokio::select! {
                    _ = finish_t1_rx.recv() => {
                        if let Some(tid) = active_nat_tid.take() {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "method": "turn/completed",
                                    "params": { "turn": { "id": tid, "status": "completed" } }
                                }),
                            )
                            .await;
                        }
                    }
                    maybe_line = lines.next_line() => {
                        let Ok(Some(raw_line)) = maybe_line else { break; };
                        let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw_line) else {
                            continue;
                        };
                        let Ok(req) = serde_json::from_str::<Value>(&line) else { continue; };
                        let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                        match method {
                            "thread/start" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "id": req["id"],
                                        "result": { "thread": { "id": "thr_deliv" } }
                                    }),
                                )
                                .await;
                            }
                            "turn/start" => {
                                turn_num += 1;
                                let nat_tid = format!("nat_{turn_num}");
                                let text = req
                                    .pointer("/params/input/0/text")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("")
                                    .to_string();
                                turns_bg.lock().await.push(text.clone());
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "id": req["id"],
                                        "result": { "turn": { "id": nat_tid } }
                                    }),
                                )
                                .await;
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "method": "turn/started",
                                        "params": { "turn": { "id": nat_tid } }
                                    }),
                                )
                                .await;
                                if text.starts_with("SLOW_") {
                                    active_nat_tid = Some(nat_tid);
                                } else {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "method": "turn/completed",
                                            "params": { "turn": { "id": nat_tid, "status": "completed" } }
                                        }),
                                    )
                                    .await;
                                }
                            }
                            "turn/steer" => {
                                steer_bg.fetch_add(1, Ordering::SeqCst);
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "id": req["id"],
                                        "result": {}
                                    }),
                                )
                                .await;
                            }
                            "turn/interrupt" => {
                                int_bg.fetch_add(1, Ordering::SeqCst);
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "id": req["id"],
                                        "result": {}
                                    }),
                                )
                                .await;
                                if let Some(tid) = active_nat_tid.take() {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "method": "turn/completed",
                                            "params": { "turn": { "id": tid, "status": "interrupted" } }
                                        }),
                                    )
                                    .await;
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect");
        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let mut cfg = sample_cfg(false);
        cfg.agent_id = "ag_cdx_deliv".into();
        cfg.shim_socket = sock_path.clone();
        let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));

        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("boot")
                    .expect("ev"),
                DriverEvent::StatusChanged(AgentStatus::Idle)
            ) {
                break;
            }
        }

        // 1. Slow turn -> Queue (0 interrupts) + native Steer (0 interrupts) -> natural settle drains Queue
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_s1".into(),
                prompt: "SLOW_1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("slow 1");
        tokio::time::sleep(Duration::from_millis(60)).await;

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_q1".into(),
                prompt: "Q1".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Agent,
                message_ids: vec!["msg_q1".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("queue");
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_steer".into(),
                prompt: "NATIVE_STEER".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Agent,
                message_ids: vec!["msg_steer".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("steer");
        tokio::time::sleep(Duration::from_millis(60)).await;
        assert_eq!(interrupt_count.load(Ordering::SeqCst), 0);
        assert_eq!(steer_count.load(Ordering::SeqCst), 1);

        finish_t1_tx.send(()).await.expect("finish t1");

        let mut q1_events = Vec::new();
        let mut steer_events = Vec::new();
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("phase 1 settle")
                .expect("ev");
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status,
                    ..
                } => {
                    if message_ids == vec!["msg_q1".to_string()] {
                        q1_events.push(status);
                    } else if message_ids == vec!["msg_steer".to_string()] {
                        steer_events.push(status);
                    }
                }
                DriverEvent::StatusChanged(AgentStatus::Idle)
                    if q1_events.contains(&AgentMessageDeliveryStatus::Settled) =>
                {
                    break;
                }
                _ => {}
            }
        }
        assert_eq!(interrupt_count.load(Ordering::SeqCst), 0);
        assert_eq!(
            steer_events,
            vec![
                AgentMessageDeliveryStatus::Dispatched,
                AgentMessageDeliveryStatus::Settled,
            ]
        );
        assert_eq!(
            q1_events,
            vec![
                AgentMessageDeliveryStatus::Queued,
                AgentMessageDeliveryStatus::Dispatched,
                AgentMessageDeliveryStatus::Settled,
            ]
        );

        // 2. InterruptAndDrainQueue interrupts active turn and preserves FIFO queue
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_s2".into(),
                prompt: "SLOW_2".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("slow 2");
        tokio::time::sleep(Duration::from_millis(60)).await;
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_q2".into(),
                prompt: "Q2".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Agent,
                message_ids: vec!["msg_q2".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("q2");
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_q3".into(),
                prompt: "Q3".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Agent,
                message_ids: vec!["msg_q3".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("q3");
        cmd_tx
            .send(DriverCommand::InterruptAndDrainQueue)
            .await
            .expect("interrupt drain");

        let mut q3_settled = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("phase 2 settle")
                .expect("ev");
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status,
                    ..
                } => {
                    assert_ne!(status, AgentMessageDeliveryStatus::Dropped);
                    if message_ids == vec!["msg_q3".to_string()]
                        && status == AgentMessageDeliveryStatus::Settled
                    {
                        q3_settled = true;
                    }
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) if q3_settled => break,
                _ => {}
            }
        }
        assert_eq!(interrupt_count.load(Ordering::SeqCst), 1);
        assert_eq!(
            *started_turns.lock().await,
            vec!["SLOW_1", "Q1", "SLOW_2", "Q2", "Q3"]
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn codex_file_change_detail_preserves_all_multi_file_paths_and_gates_allow_always() {
        // Multi-file change where raw per-file diffs omit `---`/`+++` headers
        let multi = build_codex_file_change_detail(&[
            json!({ "path": "src/main.rs", "diff": "@@ -1 +1 @@\n-old\n+new" }),
            json!({ "path": ".env", "diff": "@@ -1 +1 @@\n-SECRET=1\n+SECRET=2" }),
        ]);
        match &multi {
            ToolCallDetail::FileEdit { path, unified_diff } => {
                assert_eq!(path, "src/main.rs");
                let diff = unified_diff.as_deref().expect("diff present");
                assert!(diff.contains("+++ b/src/main.rs"), "diff:\n{diff}");
                assert!(diff.contains("+++ b/.env"), "diff:\n{diff}");
            }
            other => panic!("expected FileEdit, got {other:?}"),
        }
        assert!(
            !codex_file_change_single_concrete_path(&multi),
            "multi-file change must NOT advertise allow_always"
        );

        // Single concrete file change IS eligible for allow_always
        let single = build_codex_file_change_detail(&[
            json!({ "path": "src/main.rs", "diff": "@@ -1 +1 @@\n-old\n+new" }),
        ]);
        assert!(codex_file_change_single_concrete_path(&single));

        // Placeholder fallback on cache miss or empty changes is NOT eligible
        let placeholder = ToolCallDetail::FileEdit {
            path: "workspace files".into(),
            unified_diff: None,
        };
        assert!(!codex_file_change_single_concrete_path(&placeholder));
        let empty = build_codex_file_change_detail(&[]);
        assert!(!codex_file_change_single_concrete_path(&empty));
    }

    #[test]
    fn codex_default_effort_clamps_configured_ultra_on_luna_without_fabricating_option() {
        let luna_entries = vec![
            (ReasoningEffort::Low, None),
            (ReasoningEffort::Medium, None),
            (ReasoningEffort::High, None),
            (ReasoningEffort::Xhigh, None),
            (ReasoningEffort::Max, None),
        ];
        let resolved = resolve_codex_model_default_effort(
            &luna_entries,
            Some(ReasoningEffort::Ultra),
            Some(ReasoningEffort::Medium),
        );
        assert_eq!(resolved, Some(ReasoningEffort::Medium));
        let opts = build_codex_thinking_options(&luna_entries, resolved);
        assert!(
            !opts.iter().any(|o| o.effort == ReasoningEffort::Ultra),
            "unsupported Ultra must NOT be fabricated onto luna thinking_options"
        );
        assert!(
            opts.iter()
                .any(|o| o.effort == ReasoningEffort::Medium && o.is_default)
        );
    }

    #[tokio::test]
    async fn codex_resume_preserves_requested_model_over_stale_thread_model() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let sock_path = std::env::temp_dir().join(format!(
            "orbit_test_codex_resume_model_{}.sock",
            uuid::Uuid::new_v4().simple()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");
        let observed_resume_params: Arc<tokio::sync::Mutex<Option<Value>>> =
            Arc::new(tokio::sync::Mutex::new(None));
        let observed_turn_model: Arc<tokio::sync::Mutex<Option<String>>> =
            Arc::new(tokio::sync::Mutex::new(None));
        let resume_bg = Arc::clone(&observed_resume_params);
        let turn_bg = Arc::clone(&observed_turn_model);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;

            async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
                let frame = ShimFrame::StdoutLine {
                    seq: Some(*seq),
                    line: v.to_string(),
                };
                *seq += 1;
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
                let _ = wh.flush().await;
            }

            let mut ack = serde_json::to_string(&ShimFrame::AttachAck {
                latest_seq: 0,
                earliest_buffered_seq: 0,
                dispatched_prompts: Vec::new(),
                prompt_tracking: false,
                tracking_truncated: false,
                evicted_through_seq: None,
                write_stdin_ack_supported: false,
                write_idempotency_supported: false,
                shim_instance_id: None,
                exit_ledger_path: None,
                dispatched_control_ids: Vec::new(),
                control_tracking: false,
            })
            .expect("ack");
            ack.push('\n');
            let _ = wh.write_all(ack.as_bytes()).await;
            let _ = wh.flush().await;

            while let Ok(Some(raw)) = lines.next_line().await {
                let Ok(ShimFrame::WriteStdin { line, .. }) =
                    serde_json::from_str::<ShimFrame>(&raw)
                else {
                    continue;
                };
                let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let id = rpc.get("id").cloned().unwrap_or(Value::Null);
                let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
                match method {
                    "initialize" => {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({"id": id, "result": {"userAgent": "codex/test"}}),
                        )
                        .await;
                    }
                    "thread/resume" => {
                        *resume_bg.lock().await = rpc.get("params").cloned();
                        // Stale thread returns old model `gpt-6.1-sol` even when `gpt-6.1-terra` was requested.
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": id,
                                "result": {
                                    "thread": { "id": "thr_stale_1" },
                                    "model": "gpt-6.1-sol"
                                }
                            }),
                        )
                        .await;
                    }
                    "turn/start" => {
                        let m = rpc
                            .pointer("/params/model")
                            .and_then(|v| v.as_str())
                            .map(ToOwned::to_owned);
                        *turn_bg.lock().await = m;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({"id": id, "result": {"turn": {"id": "t_res_1"}}}),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "turn/completed",
                                "params": { "turn": { "id": "t_res_1", "status": "completed" } }
                            }),
                        )
                        .await;
                    }
                    _ => {}
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect mock");
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let mut cfg = sample_cfg(false);
        cfg.shim_socket = sock_path.clone();
        cfg.resume_session_id = Some("thr_stale_1".into());
        cfg.model = Some("gpt-6.1-terra".into());

        let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
        let mut init_model: Option<String> = None;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            match ev {
                DriverEvent::SessionInitialized { model, .. } => init_model = model,
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }
        assert_eq!(init_model.as_deref(), Some("gpt-6.1-terra"));

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_res_1".into(),
                prompt: "hello".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("turn timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        let resume_p = observed_resume_params
            .lock()
            .await
            .clone()
            .expect("thread/resume params");
        assert_eq!(resume_p["model"], json!("gpt-6.1-terra"));
        assert_eq!(
            observed_turn_model.lock().await.as_deref(),
            Some("gpt-6.1-terra")
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn codex_steer_during_gates_startup_priority_multi_gate_and_interrupt_cancels_gates() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use std::sync::Arc;
        use std::sync::atomic::AtomicUsize;
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let sock_path = std::env::temp_dir().join(format!(
            "o_cdx_gates_{}.sock",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        let started_turns: Arc<tokio::sync::Mutex<Vec<String>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let turns_bg = Arc::clone(&started_turns);
        let steer_count = Arc::new(AtomicUsize::new(0));
        let steer_bg = Arc::clone(&steer_count);
        let gate_replies: Arc<tokio::sync::Mutex<Vec<(u64, Value)>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let gate_bg = Arc::clone(&gate_replies);
        let (release_startup_tx, mut release_startup_rx) = mpsc::channel::<()>(2);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;
            let mut next_turn = 0u64;
            let mut held_startup_rpc: Option<u64> = None;
            let mut active_gated_turn: Option<String> = None;
            let mut gates_answered = 0usize;
            let mut holding_int_turn: Option<String> = None;

            async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
                let frame = ShimFrame::StdoutLine {
                    seq: Some(*seq),
                    line: v.to_string(),
                };
                *seq += 1;
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
                let _ = wh.flush().await;
            }

            loop {
                tokio::select! {
                    Some(()) = release_startup_rx.recv() => {
                        if let Some(rid) = held_startup_rpc.take() {
                            next_turn += 1;
                            let nt = format!("nt_{next_turn}");
                            send_stdout(&mut wh, &mut seq, json!({"id": rid, "result": {"turn": {"id": nt}}})).await;
                            send_stdout(&mut wh, &mut seq, json!({"method": "turn/started", "params": {"turn": {"id": nt}}})).await;
                            send_stdout(&mut wh, &mut seq, json!({"method": "turn/completed", "params": {"turn": {"id": nt, "status": "completed"}}})).await;
                        }
                    }
                    maybe_line = lines.next_line() => {
                        let Ok(Some(raw)) = maybe_line else { break; };
                        let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw) else { continue; };
                        let Ok(val) = serde_json::from_str::<Value>(&line) else { continue; };
                        let method = val.get("method").and_then(|v| v.as_str());
                        if method.is_none()
                            && let Some(rid) = val.get("id").and_then(|v| v.as_u64())
                        {
                            gate_bg.lock().await.push((rid, val["result"].clone()));
                            if rid == 501 || rid == 502 {
                                gates_answered += 1;
                                if gates_answered == 2
                                    && let Some(nt) = active_gated_turn.take()
                                {
                                    send_stdout(&mut wh, &mut seq, json!({"method": "turn/completed", "params": {"turn": {"id": nt, "status": "completed"}}})).await;
                                }
                            }
                            continue;
                        }
                        match method.unwrap_or("") {
                            "initialize" => {
                                send_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {}})).await;
                            }
                            "thread/start" => {
                                send_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {"thread": {"id": "thr_gates"}, "model": "gpt-5.4"}})).await;
                            }
                            "turn/start" => {
                                let text = val.pointer("/params/input/0/text").and_then(|v| v.as_str()).unwrap_or("").to_string();
                                turns_bg.lock().await.push(text.clone());
                                if text == "STARTUP_HOLD" {
                                    held_startup_rpc = val["id"].as_u64();
                                } else if text == "TWO_GATES" {
                                    next_turn += 1;
                                    let nt = format!("nt_{next_turn}");
                                    active_gated_turn = Some(nt.clone());
                                    send_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {"turn": {"id": nt}}})).await;
                                    send_stdout(&mut wh, &mut seq, json!({"method": "turn/started", "params": {"turn": {"id": nt}}})).await;
                                    send_stdout(&mut wh, &mut seq, json!({
                                        "id": 501,
                                        "method": "item/commandExecution/requestApproval",
                                        "params": { "command": "echo gated" }
                                    })).await;
                                    send_stdout(&mut wh, &mut seq, json!({
                                        "id": 502,
                                        "method": "item/tool/requestUserInput",
                                        "params": {
                                            "questions": [{
                                                "id": "q_env",
                                                "question": "Pick env?",
                                                "options": [{"label": "staging"}]
                                            }]
                                        }
                                    })).await;
                                } else if text == "GATE_THEN_INTERRUPT" {
                                    next_turn += 1;
                                    let nt = format!("nt_{next_turn}");
                                    holding_int_turn = Some(nt.clone());
                                    send_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {"turn": {"id": nt}}})).await;
                                    send_stdout(&mut wh, &mut seq, json!({"method": "turn/started", "params": {"turn": {"id": nt}}})).await;
                                    send_stdout(&mut wh, &mut seq, json!({
                                        "id": 601,
                                        "method": "item/commandExecution/requestApproval",
                                        "params": { "command": "echo int_cmd" }
                                    })).await;
                                    send_stdout(&mut wh, &mut seq, json!({
                                        "id": 602,
                                        "method": "item/tool/requestUserInput",
                                        "params": {
                                            "questions": [{
                                                "id": "q_int",
                                                "question": "Cancel me?",
                                                "options": [{"label": "yes"}]
                                            }]
                                        }
                                    })).await;
                                } else {
                                    next_turn += 1;
                                    let nt = format!("nt_{next_turn}");
                                    send_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {"turn": {"id": nt}}})).await;
                                    send_stdout(&mut wh, &mut seq, json!({"method": "turn/started", "params": {"turn": {"id": nt}}})).await;
                                    send_stdout(&mut wh, &mut seq, json!({"method": "turn/completed", "params": {"turn": {"id": nt, "status": "completed"}}})).await;
                                }
                            }
                            "turn/steer" => {
                                steer_bg.fetch_add(1, Ordering::SeqCst);
                                send_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {}})).await;
                            }
                            "turn/interrupt" => {
                                send_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {}})).await;
                                if let Some(nt) = holding_int_turn.take() {
                                    send_stdout(&mut wh, &mut seq, json!({"method": "turn/completed", "params": {"turn": {"id": nt, "status": "interrupted"}}})).await;
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect");
        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let mut cfg = sample_cfg(false);
        cfg.agent_id = "ag_cdx_gates".into();
        cfg.mode = SessionMode::Default;
        cfg.shim_socket = sock_path.clone();
        let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("boot")
                    .expect("ev"),
                DriverEvent::StatusChanged(AgentStatus::Idle)
            ) {
                break;
            }
        }

        // 1. Startup window: Human Steer must drain AHEAD of earlier Agent Queue!
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_s0".into(),
                prompt: "STARTUP_HOLD".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec![],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("startup hold");
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_ag0".into(),
                prompt: "AGENT_STARTUP_Q".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Agent,
                message_ids: vec!["m_ag0".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("agent q");
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_hu0".into(),
                prompt: "HUMAN_STARTUP_STEER".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec!["m_hu0".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("human steer");
        tokio::time::sleep(Duration::from_millis(40)).await;
        release_startup_tx.send(()).await.expect("release startup");
        let mut saw_ag0_settled = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("startup drain")
                .expect("ev");
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status: AgentMessageDeliveryStatus::Settled,
                    ..
                } if message_ids == vec!["m_ag0".to_string()] => {
                    saw_ag0_settled = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) if saw_ag0_settled => break,
                _ => {}
            }
        }

        // 2. Two gates (approval + question): Steer must queue (ZERO turn/steer), resolving only
        //    approval must keep AwaitingPermission(cq_502), resolving question resumes & drains!
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_two".into(),
                prompt: "TWO_GATES".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec![],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("two gates");
        let mut saw_perm = false;
        let mut saw_q = false;
        while !(saw_perm && saw_q) {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("two gates arrival")
                .expect("ev");
            match ev {
                DriverEvent::PermissionRequest { request_id, .. } if request_id == "cperm_501" => {
                    saw_perm = true;
                }
                DriverEvent::QuestionRequest { request_id, .. } if request_id == "cq_502" => {
                    saw_q = true;
                }
                _ => {}
            }
        }

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_gated_steer".into(),
                prompt: "HUMAN_STEER_BEHIND_GATES".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec!["m_gs".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("gated steer");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("gs queued")
                .expect("ev");
            if let DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status,
                ..
            } = ev
                && message_ids == vec!["m_gs".to_string()]
            {
                assert_eq!(status, AgentMessageDeliveryStatus::Queued);
                break;
            }
        }
        assert_eq!(
            steer_count.load(Ordering::SeqCst),
            0,
            "Codex must NOT send turn/steer while approvals/questions are pending"
        );

        cmd_tx
            .send(DriverCommand::ResolvePermission {
                request_id: "cperm_501".into(),
                decision: "allow".into(),
                delivery_receipt: None,
            })
            .await
            .expect("resolve 501");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("post 501 status")
                .expect("ev");
            match ev {
                DriverEvent::StatusChanged(AgentStatus::Running { .. }) => {
                    panic!("Codex must NOT emit Running while cq_502 question is still pending");
                }
                DriverEvent::StatusChanged(AgentStatus::AwaitingPermission {
                    request_id, ..
                }) if request_id == "cq_502" => break,
                _ => {}
            }
        }

        cmd_tx
            .send(DriverCommand::AnswerQuestion {
                request_id: "cq_502".into(),
                answers: vec![vec!["staging".into()]],
            })
            .await
            .expect("answer 502");
        let mut saw_running_after_502 = false;
        let mut saw_gs_settled = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("drain gs")
                .expect("ev");
            match ev {
                DriverEvent::StatusChanged(AgentStatus::Running { turn_id })
                    if turn_id == "t_two" =>
                {
                    saw_running_after_502 = true;
                }
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status: AgentMessageDeliveryStatus::Settled,
                    ..
                } if message_ids == vec!["m_gs".to_string()] => {
                    saw_gs_settled = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) if saw_gs_settled => break,
                _ => {}
            }
        }
        assert!(saw_running_after_502);
        assert_eq!(steer_count.load(Ordering::SeqCst), 0);

        // 3. Interrupt while approval + question are open MUST decline approval & answer empty to question!
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_int".into(),
                prompt: "GATE_THEN_INTERRUPT".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec![],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("gate int");
        let mut p601 = false;
        let mut q602 = false;
        while !(p601 && q602) {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("601+602")
                .expect("ev");
            match ev {
                DriverEvent::PermissionRequest { request_id, .. } if request_id == "cperm_601" => {
                    p601 = true;
                }
                DriverEvent::QuestionRequest { request_id, .. } if request_id == "cq_602" => {
                    q602 = true;
                }
                _ => {}
            }
        }
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_int_rep".into(),
                prompt: "AFTER_GATE_INTERRUPT".into(),
                behavior: ActiveTurnBehavior::Interrupt,
                origin: PromptOrigin::Human,
                message_ids: vec!["m_int_rep".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("interrupt gates");
        let mut saw_int_rep_settled = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("int rep settle")
                .expect("ev");
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status: AgentMessageDeliveryStatus::Settled,
                    ..
                } if message_ids == vec!["m_int_rep".to_string()] => {
                    saw_int_rep_settled = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) if saw_int_rep_settled => break,
                _ => {}
            }
        }
        let replies = gate_replies.lock().await;
        assert!(
            replies
                .iter()
                .any(|(id, res)| *id == 601 && res["decision"] == "decline"),
            "Interrupt must decline lingering approval 601: {replies:?}"
        );
        assert!(
            replies
                .iter()
                .any(|(id, res)| *id == 602 && res["answers"] == json!({})),
            "Interrupt must cancel lingering question 602: {replies:?}"
        );
        assert_eq!(
            *started_turns.lock().await,
            vec![
                "STARTUP_HOLD".to_string(),
                "HUMAN_STARTUP_STEER".to_string(),
                "AGENT_STARTUP_Q".to_string(),
                "TWO_GATES".to_string(),
                "HUMAN_STEER_BEHIND_GATES".to_string(),
                "GATE_THEN_INTERRUPT".to_string(),
                "AFTER_GATE_INTERRUPT".to_string(),
            ]
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn codex_synthetic_plan_gate_interrupt_and_interrupt_and_drain_queue_never_deadlock() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use std::sync::Arc;
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let sock_path = std::env::temp_dir().join(format!(
            "o_cdx_plangate_{}.sock",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        let started_turns: Arc<tokio::sync::Mutex<Vec<String>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let turns_bg = Arc::clone(&started_turns);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;
            let mut next_turn = 0u64;

            async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
                let frame = ShimFrame::StdoutLine {
                    seq: Some(*seq),
                    line: v.to_string(),
                };
                *seq += 1;
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
                let _ = wh.flush().await;
            }

            while let Ok(Some(raw)) = lines.next_line().await {
                let Ok(ShimFrame::WriteStdin { line, .. }) =
                    serde_json::from_str::<ShimFrame>(&raw)
                else {
                    continue;
                };
                let Ok(val) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                match val.get("method").and_then(|v| v.as_str()).unwrap_or("") {
                    "initialize" => {
                        send_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {}}))
                            .await;
                    }
                    "thread/start" => {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({"id": val["id"], "result": {"thread": {"id": "thr_plan"}, "model": "gpt-5.4"}}),
                        )
                        .await;
                    }
                    "turn/start" => {
                        next_turn += 1;
                        let nt = format!("nt_{next_turn}");
                        let text = val
                            .pointer("/params/input/0/text")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string();
                        turns_bg.lock().await.push(text.clone());
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({"id": val["id"], "result": {"turn": {"id": nt}}}),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({"method": "turn/started", "params": {"turn": {"id": nt}}}),
                        )
                        .await;
                        if text.starts_with("MAKE_PLAN") {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "method": "item/completed",
                                    "params": {
                                        "item": {
                                            "id": format!("plan_{next_turn}"),
                                            "type": "proposedPlan",
                                            "text": "# Plan\n\n- Step 1"
                                        }
                                    }
                                }),
                            )
                            .await;
                        }
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({"method": "turn/completed", "params": {"turn": {"id": nt, "status": "completed"}}}),
                        )
                        .await;
                    }
                    _ => {}
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect");
        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let mut cfg = sample_cfg(false);
        cfg.agent_id = "ag_cdx_plan".into();
        cfg.mode = SessionMode::Plan;
        cfg.shim_socket = sock_path.clone();
        let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("boot")
                    .expect("ev"),
                DriverEvent::StatusChanged(AgentStatus::Idle)
            ) {
                break;
            }
        }

        // Scenario 1: Open synthetic plan gate -> Steer queues (Option A), then explicit Interrupt
        // clears the synthetic plan gate and immediately dispatches `turn/start` (NO deadlock!).
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "tp1".into(),
                prompt: "MAKE_PLAN_1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec![],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("tp1");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("synthetic gate 1")
                    .expect("ev"),
                DriverEvent::StatusChanged(AgentStatus::AwaitingPermission { .. })
            ) {
                break;
            }
        }

        // Steer queues behind synthetic gate without cancelling it.
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_steer_behind".into(),
                prompt: "STEER_QUEUED_BEHIND_PLAN".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec!["m_sb".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("steer behind plan");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("sb queued")
                .expect("ev");
            if let DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status,
                ..
            } = ev
                && message_ids == vec!["m_sb".to_string()]
            {
                assert_eq!(status, AgentMessageDeliveryStatus::Queued);
                break;
            }
        }

        // Explicit Interrupt clears synthetic gate and immediately dispatches replacement prompt,
        // and once that finishes, STEER_QUEUED_BEHIND_PLAN also drains cleanly!
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_flush_now".into(),
                prompt: "FLUSH_CLEARS_PLAN_GATE".into(),
                behavior: ActiveTurnBehavior::Interrupt,
                origin: PromptOrigin::Human,
                message_ids: vec!["m_flush".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("flush interrupt");
        let mut saw_flush_dispatched = false;
        let mut saw_sb_settled = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("flush + drain settle")
                .expect("ev");
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status: AgentMessageDeliveryStatus::Dispatched,
                    ..
                } if message_ids == vec!["m_flush".to_string()] => {
                    saw_flush_dispatched = true;
                }
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status: AgentMessageDeliveryStatus::Settled,
                    ..
                } if message_ids == vec!["m_sb".to_string()] => {
                    saw_sb_settled = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) if saw_sb_settled => break,
                _ => {}
            }
        }
        assert!(saw_flush_dispatched);

        // Scenario 2: DriverCommand::Interrupt clears synthetic plan gate and emits Idle.
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "tp2".into(),
                prompt: "MAKE_PLAN_2".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec![],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("tp2");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("synthetic gate 2")
                    .expect("ev"),
                DriverEvent::StatusChanged(AgentStatus::AwaitingPermission { .. })
            ) {
                break;
            }
        }
        cmd_tx
            .send(DriverCommand::Interrupt)
            .await
            .expect("hard interrupt");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("idle after plan interrupt")
                    .expect("ev"),
                DriverEvent::StatusChanged(AgentStatus::Idle)
            ) {
                break;
            }
        }

        // Scenario 3: DriverCommand::InterruptAndDrainQueue clears synthetic plan gate and drains queued prompt!
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "tp3".into(),
                prompt: "MAKE_PLAN_3".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec![],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("tp3");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("synthetic gate 3")
                    .expect("ev"),
                DriverEvent::StatusChanged(AgentStatus::AwaitingPermission { .. })
            ) {
                break;
            }
        }
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_drain_3".into(),
                prompt: "DRAIN_BEHIND_PLAN_3".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Human,
                message_ids: vec!["m_d3".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("queue behind plan 3");
        cmd_tx
            .send(DriverCommand::InterruptAndDrainQueue)
            .await
            .expect("interrupt and drain plan 3");
        let mut saw_d3_settled = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("d3 settle")
                .expect("ev");
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status: AgentMessageDeliveryStatus::Settled,
                    ..
                } if message_ids == vec!["m_d3".to_string()] => {
                    saw_d3_settled = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) if saw_d3_settled => break,
                _ => {}
            }
        }
        assert_eq!(
            *started_turns.lock().await,
            vec![
                "MAKE_PLAN_1".to_string(),
                "FLUSH_CLEARS_PLAN_GATE".to_string(),
                "STEER_QUEUED_BEHIND_PLAN".to_string(),
                "MAKE_PLAN_2".to_string(),
                "MAKE_PLAN_3".to_string(),
                "DRAIN_BEHIND_PLAN_3".to_string(),
            ]
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    /// `R36-04`: Directly tests `run_codex_actor(..., is_reattached = false, ...)` on both fresh
    /// `thread/start` and `thread/resume`-fallback `thread/start`:
    /// 1. Normal fresh boot advances watermark from `2 -> 3` before `thread/start(2)` hits stdin.
    /// 2. Watermark rejection on initial `thread/start` writes 0 `thread/start` and emits
    ///    `AgentStatus::Error` carrying the exact persistence error.
    /// 3. Watermark rejection on `thread/resume` fallback `thread/start` writes 0 `thread/start`
    ///    and emits `AgentStatus::Error` carrying the exact persistence error.
    #[cfg(unix)]
    #[tokio::test]
    async fn r36_04_fresh_boot_and_resume_fallback_fail_closed_on_watermark_error() {
        use std::sync::atomic::{AtomicBool, AtomicI64};

        struct ToggleWatermarkStore {
            next_wm: AtomicI64,
            reject_reserve: AtomicBool,
            reject_after_first: AtomicBool,
            reserve_calls: AtomicI64,
        }

        impl crate::driver::RpcBindingStore for ToggleWatermarkStore {
            fn reserve_rpc_id(
                &self,
                _sgen: &str,
                _sinst: &str,
                min_id: i64,
            ) -> Result<i64, String> {
                let n = self.reserve_calls.fetch_add(1, Ordering::SeqCst);
                if self.reject_reserve.load(Ordering::SeqCst)
                    || (self.reject_after_first.load(Ordering::SeqCst) && n >= 1)
                {
                    return Err("SQLite trigger blocked shim_rpc_id_watermarks".to_string());
                }
                let prev = self.next_wm.load(Ordering::SeqCst);
                let allocated = min_id.max(1).max(prev);
                self.next_wm
                    .store(allocated.saturating_add(1), Ordering::SeqCst);
                Ok(allocated)
            }

            fn reserve_and_persist_rpc_binding(
                &self,
                sgen: &str,
                sinst: &str,
                min_id: i64,
                _kind: crate::driver::RpcBindingKind,
                _turn_id: &str,
                _method: &str,
            ) -> Result<i64, String> {
                self.reserve_rpc_id(sgen, sinst, min_id)
            }

            fn reserve_and_persist_rpc_bindings_batch(
                &self,
                sgen: &str,
                sinst: &str,
                min_id: i64,
                items: &[(crate::driver::RpcBindingKind, &str, &str)],
            ) -> Result<Vec<i64>, String> {
                let mut out = Vec::with_capacity(items.len());
                let mut cur = min_id;
                for _ in items {
                    let id = self.reserve_rpc_id(sgen, sinst, cur)?;
                    cur = id + 1;
                    out.push(id);
                }
                Ok(out)
            }

            fn persist_exact_rpc_binding(
                &self,
                _sgen: &str,
                _sinst: &str,
                _binding: &crate::driver::PersistedRpcBinding,
            ) -> Result<(), String> {
                Ok(())
            }

            fn delete_rpc_binding(&self, _sgen: &str, _sinst: &str, _rpc_key: &str) {}

            fn mark_rpc_binding_resolved(
                &self,
                _sgen: &str,
                _sinst: &str,
                _rpc_key: &str,
                _resolved_at_shim_seq: u64,
            ) {
            }
        }

        let run_case = |label: &str,
                        resume_tid: Option<String>,
                        reject_all: bool,
                        reject_after_first: bool| {
            let label = label.to_string();
            async move {
                let sock_path = std::env::temp_dir().join(format!(
                    "orbit-r36-04-{label}-{}.sock",
                    uuid::Uuid::new_v4().simple()
                ));
                let _ = std::fs::remove_file(&sock_path);
                let listener = tokio::net::UnixListener::bind(&sock_path).expect("bind sock");
                let observed_methods =
                    Arc::new(tokio::sync::Mutex::new(Vec::<(String, u64)>::new()));
                let obs_srv = Arc::clone(&observed_methods);
                let server = tokio::spawn(async move {
                    use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
                    let (stream, _) = listener.accept().await.expect("accept");
                    let (rh, mut wh) = stream.into_split();
                    let mut lines = tokio::io::BufReader::new(rh).lines();
                    let attach = lines.next_line().await.expect("attach").expect("eof");
                    assert!(attach.contains("attach"), "expected attach frame: {attach}");
                    let ack = serde_json::to_string(&orbit_shim::ShimFrame::AttachAck {
                        latest_seq: 0,
                        earliest_buffered_seq: 0,
                        dispatched_prompts: Vec::new(),
                        prompt_tracking: true,
                        tracking_truncated: false,
                        evicted_through_seq: Some(0),
                        write_stdin_ack_supported: true,
                        write_idempotency_supported: true,
                        shim_instance_id: Some("inst_r36_04".into()),
                        exit_ledger_path: None,
                        dispatched_control_ids: Vec::new(),
                        control_tracking: false,
                    })
                    .expect("ack");
                    wh.write_all(format!("{ack}\n").as_bytes())
                        .await
                        .expect("write ack");
                    let mut seq = 0u64;
                    while let Ok(Some(raw)) = lines.next_line().await {
                        let Ok(frame) = serde_json::from_str::<orbit_shim::ShimFrame>(&raw) else {
                            continue;
                        };
                        match frame {
                            orbit_shim::ShimFrame::WriteStdin { line, .. } => {
                                if let Ok(v) = serde_json::from_str::<Value>(&line)
                                    && let Some(m) = v.get("method").and_then(Value::as_str)
                                    && let Some(id) = v.get("id").and_then(Value::as_u64)
                                {
                                    obs_srv.lock().await.push((m.to_string(), id));
                                    seq += 1;
                                    let resp = if m == "thread/resume" {
                                        json!({"id": id, "error": {"code": -32000, "message": "resume-missing"}})
                                    } else {
                                        json!({"id": id, "result": {"thread": {"id": "thr_ok"}}})
                                    };
                                    let out =
                                        serde_json::to_string(&orbit_shim::ShimFrame::StdoutLine {
                                            seq: Some(seq),
                                            line: resp.to_string(),
                                        })
                                        .expect("ser");
                                    let _ = wh.write_all(format!("{out}\n").as_bytes()).await;
                                }
                            }
                            orbit_shim::ShimFrame::Kill => break,
                            _ => {}
                        }
                    }
                });

                let shim = orbit_shim::ShimClient::connect_with_cursor(&sock_path, Some(0), false)
                    .await
                    .expect("connect shim");
                let wm_store = Arc::new(ToggleWatermarkStore {
                    next_wm: AtomicI64::new(1),
                    reject_reserve: AtomicBool::new(reject_all),
                    reject_after_first: AtomicBool::new(reject_after_first),
                    reserve_calls: AtomicI64::new(0),
                });
                let mut cfg = sample_cfg(false);
                cfg.agent_id = format!("ag_r36_04_{label}");
                cfg.shim_socket = sock_path.clone();
                cfg.resume_session_id = resume_tid;
                cfg.persisted_reattach_state.shim_generation_id = format!("gen_{label}");
                cfg.persisted_reattach_state.rpc_binding_store =
                    Some(crate::driver::RpcBindingStoreHandle::new(
                        Arc::clone(&wm_store) as Arc<dyn crate::driver::RpcBindingStore>,
                    ));
                let (cmd_tx, cmd_rx) = mpsc::channel(16);
                let (evt_tx, mut evt_rx) = mpsc::channel(32);
                let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
                let mut err_seen: Option<String> = None;
                let mut saw_idle = false;
                let dl = tokio::time::Instant::now() + Duration::from_secs(4);
                while tokio::time::Instant::now() < dl {
                    match tokio::time::timeout(Duration::from_millis(500), evt_rx.recv()).await {
                        Ok(Some(DriverEvent::StatusChanged(AgentStatus::Error {
                            message,
                            ..
                        }))) => {
                            err_seen = Some(message);
                            break;
                        }
                        Ok(Some(DriverEvent::StatusChanged(AgentStatus::Idle))) => {
                            saw_idle = true;
                            break;
                        }
                        Ok(None) => break,
                        _ => {}
                    }
                }
                let _ = cmd_tx.send(DriverCommand::Shutdown).await;
                let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
                let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
                let _ = std::fs::remove_file(&sock_path);
                let methods = observed_methods.lock().await.clone();
                (
                    wm_store.next_wm.load(Ordering::SeqCst),
                    methods,
                    err_seen,
                    saw_idle,
                )
            }
        };

        // 1. Control: normal fresh boot -> thread/start(2) & watermark=3!
        let (wm_ok, methods_ok, err_ok, idle_ok) = run_case("ok", None, false, false).await;
        assert!(idle_ok && err_ok.is_none());
        assert_eq!(methods_ok, vec![("thread/start".to_string(), 2)]);
        assert_eq!(wm_ok, 3);

        // 2. Initial boot watermark rejection -> 0 thread/start & AgentStatus::Error!
        let (wm_rej, methods_rej, err_rej, idle_rej) =
            run_case("rej_init", None, true, false).await;
        assert!(!idle_rej);
        assert!(
            err_rej
                .as_deref()
                .is_some_and(|m| m.contains("SQLite trigger blocked shim_rpc_id_watermarks")),
            "expected watermark error, got: {err_rej:?}"
        );
        assert!(
            methods_rej.is_empty(),
            "must send 0 thread/start: {methods_rej:?}"
        );
        assert_eq!(wm_rej, 1);

        // 3. Resume fails -> fallback thread/start watermark rejection -> 0 thread/start & Error!
        let (wm_fb, methods_fb, err_fb, idle_fb) =
            run_case("rej_fb", Some("thr_old".into()), false, true).await;
        assert!(!idle_fb);
        assert!(
            err_fb
                .as_deref()
                .is_some_and(|m| m.contains("SQLite trigger blocked shim_rpc_id_watermarks")),
            "expected fallback watermark error, got: {err_fb:?}"
        );
        assert_eq!(
            methods_fb,
            vec![("thread/resume".to_string(), 2)],
            "must send 0 fallback thread/start after resume error: {methods_fb:?}"
        );
        assert_eq!(wm_fb, 3);
    }

    #[test]
    fn codex_usage_tracker_resume_and_reattach_turn_2_does_not_rebill_turn_1() {
        // Fresh Turn 1: Step 1 (`total == last`), then Step 2 (`total = step1 + step2`).
        let mut fresh_tracker = CodexTurnUsageTracker::default();
        fresh_tracker.on_token_usage_updated(&json!({
            "model": "gpt-5.4",
            "tokenUsage": {
                "modelContextWindow": 1_050_000,
                "total": { "inputTokens": 5_000, "outputTokens": 200, "cachedInputTokens": 4_000 },
                "last":  { "inputTokens": 5_000, "outputTokens": 200, "cachedInputTokens": 4_000 }
            }
        }));
        fresh_tracker.on_token_usage_updated(&json!({
            "tokenUsage": {
                "total": { "inputTokens": 11_000, "outputTokens": 500, "cachedInputTokens": 9_000 },
                "last":  { "inputTokens": 6_000,  "outputTokens": 300, "cachedInputTokens": 5_000 }
            }
        }));
        match fresh_tracker
            .finalize_turn(&json!({}))
            .expect("turn 1 usage")
        {
            DriverEvent::TurnUsage {
                input_tokens,
                output_tokens,
                cache_read_tokens,
                last_call_prompt_tokens,
                context_window_tokens,
                ..
            } => {
                assert_eq!(input_tokens, 2_000);
                assert_eq!(output_tokens, 500);
                assert_eq!(cache_read_tokens, 9_000);
                assert_eq!(last_call_prompt_tokens, Some(6_000));
                assert_eq!(context_window_tokens, Some(1_050_000));
            }
            other => panic!("unexpected event: {other:?}"),
        }

        // Simulate hot-reattach or `thread/resume` starting a brand-new `CodexTurnUsageTracker`
        // before Turn 2 while upstream `total` already carries Turn 1's cumulative (11k / 500 / 9k).
        let mut resumed_tracker = CodexTurnUsageTracker::default();
        // Turn 2 Step 1: last = (7k in, 300 out, 6k cached) -> total = (18k in, 800 out, 15k cached)
        resumed_tracker.on_token_usage_updated(&json!({
            "model": "gpt-5.4",
            "tokenUsage": {
                "modelContextWindow": 1_050_000,
                "total": { "inputTokens": 18_000, "outputTokens": 800, "cachedInputTokens": 15_000 },
                "last":  { "inputTokens": 7_000,  "outputTokens": 300, "cachedInputTokens": 6_000 }
            }
        }));
        // Turn 2 Step 2: last = (8k in, 400 out, 7k cached) -> total = (26k in, 1200 out, 22k cached)
        resumed_tracker.on_token_usage_updated(&json!({
            "tokenUsage": {
                "total": { "inputTokens": 26_000, "outputTokens": 1_200, "cachedInputTokens": 22_000 },
                "last":  { "inputTokens": 8_000,  "outputTokens": 400,   "cachedInputTokens": 7_000 }
            }
        }));
        // Turn 2 total delta must equal Step 1 + Step 2 ONLY:
        // raw_input = 15_000, cache_read = 13_000 => uncached input = 2_000, output = 700.
        match resumed_tracker
            .finalize_turn(&json!({}))
            .expect("turn 2 usage")
        {
            DriverEvent::TurnUsage {
                input_tokens,
                output_tokens,
                cache_read_tokens,
                last_call_prompt_tokens,
                context_window_tokens,
                ..
            } => {
                assert_eq!(input_tokens, 2_000, "must not re-bill Turn 1 input tokens");
                assert_eq!(output_tokens, 700, "must not re-bill Turn 1 output tokens");
                assert_eq!(
                    cache_read_tokens, 13_000,
                    "must not re-bill Turn 1 cached tokens"
                );
                assert_eq!(last_call_prompt_tokens, Some(8_000));
                assert_eq!(context_window_tokens, Some(1_050_000));
            }
            other => panic!("unexpected event: {other:?}"),
        }
    }

    #[test]
    fn codex_pending_approval_kind_serializes_exact_wire_responses() {
        let requested = json!({ "network": { "enabled": true } });
        let grant = PendingCodexApprovalKind::PermissionsGrant {
            permissions: requested.clone(),
        };
        assert_eq!(
            grant.response_result("allow"),
            json!({ "permissions": requested, "scope": "turn" })
        );
        assert_eq!(
            grant.response_result("allow_always"),
            json!({ "permissions": requested, "scope": "session" })
        );
        assert_eq!(
            grant.response_result("deny"),
            json!({ "permissions": {}, "scope": "turn" })
        );

        let routing = json!({
            "rpc_id": 77,
            "kind": "permissions_grant",
            "permissions": requested,
        });
        let hydrated = PendingCodexApprovalKind::from_routing(&routing);
        assert_eq!(
            hydrated.response_result("allow"),
            grant.response_result("allow")
        );

        let legacy = PendingCodexApprovalKind::LegacyReview;
        assert_eq!(
            legacy.response_result("allow"),
            json!({ "decision": "approved" })
        );
        assert_eq!(
            legacy.response_result("allow_always"),
            json!({ "decision": "approved_for_session" })
        );
        assert_eq!(
            legacy.response_result("deny"),
            json!({ "decision": "abort" })
        );
    }

    #[tokio::test]
    async fn codex_full_access_auto_approves_permissions_grant_and_legacy_review_requests() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let sock_path = std::env::temp_dir().join(format!(
            "orbit_test_codex_full_access_req_{}.sock",
            uuid::Uuid::new_v4().simple()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");
        let approval_replies: Arc<tokio::sync::Mutex<Vec<Value>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let replies_bg = Arc::clone(&approval_replies);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;

            async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
                let frame = ShimFrame::StdoutLine {
                    seq: Some(*seq),
                    line: v.to_string(),
                };
                *seq += 1;
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
                let _ = wh.flush().await;
            }

            let mut ack = serde_json::to_string(&ShimFrame::AttachAck {
                latest_seq: 0,
                earliest_buffered_seq: 0,
                dispatched_prompts: Vec::new(),
                prompt_tracking: false,
                tracking_truncated: false,
                evicted_through_seq: None,
                write_stdin_ack_supported: false,
                write_idempotency_supported: false,
                shim_instance_id: None,
                exit_ledger_path: None,
                dispatched_control_ids: Vec::new(),
                control_tracking: false,
            })
            .expect("ack");
            ack.push('\n');
            let _ = wh.write_all(ack.as_bytes()).await;
            let _ = wh.flush().await;

            let mut seen_replies = 0usize;
            while let Ok(Some(raw)) = lines.next_line().await {
                let Ok(ShimFrame::WriteStdin { line, .. }) =
                    serde_json::from_str::<ShimFrame>(&raw)
                else {
                    continue;
                };
                let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                if rpc.get("method").is_none() && rpc.get("result").is_some() {
                    replies_bg.lock().await.push(rpc.clone());
                    seen_replies += 1;
                    if seen_replies >= 3 {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "turn/completed",
                                "params": { "turn": { "id": "nat_fa_1", "status": "completed" } }
                            }),
                        )
                        .await;
                        break;
                    }
                    continue;
                }
                let id = rpc.get("id").cloned().unwrap_or(Value::Null);
                let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
                match method {
                    "thread/start" => {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": id,
                                "result": { "thread": { "id": "thr_fa_1" }, "model": "gpt-5.4" }
                            }),
                        )
                        .await;
                    }
                    "turn/start" => {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "id": id, "result": { "turn": { "id": "nat_fa_1" } } }),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": 901,
                                "method": "item/permissions/requestApproval",
                                "params": {
                                    "itemId": "perm_grant_1",
                                    "reason": "Need network access",
                                    "permissions": { "network": { "enabled": true } }
                                }
                            }),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": 902,
                                "method": "execCommandApproval",
                                "params": {
                                    "callId": "legacy_exec_1",
                                    "command": ["cargo", "test"],
                                    "cwd": "/repo"
                                }
                            }),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": 903,
                                "method": "applyPatchApproval",
                                "params": {
                                    "callId": "legacy_patch_1",
                                    "fileChanges": { "src/lib.rs": { "type": "update" } }
                                }
                            }),
                        )
                        .await;
                    }
                    _ => {}
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect mock");
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let mut cfg = sample_cfg(false);
        cfg.shim_socket = sock_path.clone();
        cfg.mode = SessionMode::FullAccess;

        let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_fa".into(),
                prompt: "run all".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        let mut saw_permission_prompt = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("turn timeout")
                .expect("ev");
            match ev {
                DriverEvent::PermissionRequest { .. } => saw_permission_prompt = true,
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }

        assert!(
            !saw_permission_prompt,
            "Codex FullAccess must auto-approve permissions/requestApproval, execCommandApproval, and applyPatchApproval without prompting"
        );
        let replies = approval_replies.lock().await;
        assert_eq!(replies.len(), 3);
        assert_eq!(replies[0]["id"], json!(901));
        assert_eq!(
            replies[0]["result"],
            json!({ "permissions": { "network": { "enabled": true } }, "scope": "session" })
        );
        assert_eq!(replies[1]["id"], json!(902));
        assert_eq!(replies[1]["result"], json!({ "decision": "approved" }));
        assert_eq!(replies[2]["id"], json!(903));
        assert_eq!(replies[2]["result"], json!({ "decision": "approved" }));

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn codex_startup_mutex_buckets_by_canonical_codex_home_and_rollout_transfer_sanitizes() {
        let root = std::env::temp_dir().join(format!(
            "orbit_codex_transfer_unit_{}",
            uuid::Uuid::new_v4().simple()
        ));
        let pre_create = root.join("slot_precreate").join("nested");
        let lock_pre = codex_startup_mutex_for(&pre_create);
        std::fs::create_dir_all(&pre_create).expect("mkdir pre_create");
        let lock_post = codex_startup_mutex_for(&pre_create);
        assert!(
            Arc::ptr_eq(&lock_pre, &lock_post),
            "mutex lookup before vs after first mkdir must return identical mutex"
        );

        let home_a = root.join("slot_1");
        let home_b = root.join("slot_2");
        let sess_dir = home_a.join("sessions").join("2026").join("12").join("05");
        std::fs::create_dir_all(&sess_dir).expect("mkdir");
        std::fs::create_dir_all(&home_b).expect("mkdir b");

        let lock_a = codex_startup_mutex_for(&home_a);
        let lock_a2 = codex_startup_mutex_for(&home_a.join("."));
        let lock_b = codex_startup_mutex_for(&home_b);
        assert!(
            Arc::ptr_eq(&lock_a, &lock_a2),
            "canonical alias must share lock"
        );
        assert!(
            !Arc::ptr_eq(&lock_a, &lock_b),
            "distinct CODEX_HOME slots must not share lock"
        );

        let rollout = sess_dir.join("rollout-thr_test_1.jsonl");
        let lines = [
            serde_json::json!({"ordinal": 0, "type": "session_meta", "id": "thr_test_1", "creator_user_id": "usr_1"}),
            serde_json::json!({"ordinal": 1, "type": "response_item", "payload": {"id": "rs_secret", "type": "reasoning", "encrypted_content": "opaque"}}),
            serde_json::json!({"ordinal": 5, "type": "response_item", "payload": {"id": "msg_1", "type": "message", "role": "user", "content": [{"type": "input_text", "text": "hello"}]}}),
            serde_json::json!({"ordinal": 9, "type": "response_item", "payload": {"id": "msg_2", "type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "hi back"}]}}),
        ];
        std::fs::write(
            &rollout,
            lines
                .iter()
                .map(|v| serde_json::to_string(v).expect("json"))
                .collect::<Vec<_>>()
                .join("\n"),
        )
        .expect("write rollout");

        let report =
            transfer_codex_rollout(&home_a, &home_b, "thr_test_1").expect("transfer rollout");
        assert_eq!(report.stripped_reasoning_items, 1);
        assert_eq!(report.synthesized_event_msgs, 1);

        let transferred = std::fs::read_to_string(&report.target_rollout_path).expect("read out");
        assert!(!transferred.contains("rs_secret"));
        assert!(!transferred.contains("encrypted_content"));
        assert!(!transferred.contains("creator_user_id"));
        assert!(transferred.contains("hi back"));
        assert!(transferred.contains("item_completed"));

        let out_records: Vec<Value> = transferred
            .lines()
            .map(|l| serde_json::from_str(l).expect("parse out"))
            .collect();
        for (idx, rec) in out_records.iter().enumerate() {
            assert_eq!(
                rec["ordinal"].as_u64(),
                Some(idx as u64),
                "ordinals must be contiguous"
            );
        }

        let _ = std::fs::remove_dir_all(&root);
    }

    async fn send_mock_codex_stdout(wh: &mut orbit_shim::ShimWriteHalf, seq: &mut u64, v: Value) {
        let frame = ShimFrame::StdoutLine {
            seq: Some(*seq),
            line: v.to_string(),
        };
        *seq += 1;
        let mut enc = serde_json::to_string(&frame).expect("enc");
        enc.push('\n');
        let _ = wh.write_all(enc.as_bytes()).await;
        let _ = wh.flush().await;
    }

    async fn send_mock_codex_attach_ack(wh: &mut orbit_shim::ShimWriteHalf) {
        let mut ack = serde_json::to_string(&ShimFrame::AttachAck {
            latest_seq: 0,
            earliest_buffered_seq: 0,
            dispatched_prompts: Vec::new(),
            prompt_tracking: false,
            tracking_truncated: false,
            evicted_through_seq: None,
            write_stdin_ack_supported: false,
            write_idempotency_supported: false,
            shim_instance_id: None,
            exit_ledger_path: None,
            dispatched_control_ids: Vec::new(),
            control_tracking: false,
        })
        .expect("ack");
        ack.push('\n');
        let _ = wh.write_all(ack.as_bytes()).await;
        let _ = wh.flush().await;
    }

    #[tokio::test]
    async fn codex_settles_stuck_turn_on_thread_status_idle_error_and_closed_without_turn_completed()
     {
        use orbit_shim::ShimListener;

        let sock_path = std::env::temp_dir().join(format!(
            "orbit_codex_fallback_settle_{}.sock",
            uuid::Uuid::new_v4().simple()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;
            send_mock_codex_attach_ack(&mut wh).await;

            let mut turn_num = 0u32;
            while let Ok(Some(raw)) = lines.next_line().await {
                let Ok(ShimFrame::WriteStdin { line, .. }) =
                    serde_json::from_str::<ShimFrame>(&raw)
                else {
                    continue;
                };
                let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let id = rpc.get("id").cloned().unwrap_or(Value::Null);
                let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
                match method {
                    "initialize" => {
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "id": id, "result": { "capabilities": {} } }),
                        )
                        .await;
                    }
                    "thread/start" => {
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": id,
                                "result": { "thread": { "id": "thr_stuck_1" }, "model": "gpt-5.4" }
                            }),
                        )
                        .await;
                    }
                    "turn/start" => {
                        turn_num += 1;
                        let nat_id = format!("nat_fb_{turn_num}");
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "id": id, "result": { "turn": { "id": nat_id } } }),
                        )
                        .await;
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "turn/started",
                                "params": { "threadId": "thr_stuck_1", "turn": { "id": nat_id } }
                            }),
                        )
                        .await;
                        match turn_num {
                            1 => {
                                // An unrelated child thread going idle must NOT settle the parent!
                                send_mock_codex_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "method": "thread/status/changed",
                                        "params": {
                                            "threadId": "thr_other_child",
                                            "status": { "type": "idle" }
                                        }
                                    }),
                                )
                                .await;
                                tokio::time::sleep(Duration::from_millis(120)).await;
                                // Main thread transitions to idle WITHOUT `turn/completed`.
                                send_mock_codex_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "method": "thread/status/changed",
                                        "params": {
                                            "threadId": "thr_stuck_1",
                                            "status": { "type": "idle" }
                                        }
                                    }),
                                )
                                .await;
                            }
                            2 => {
                                // Non-retriable `error` notification WITHOUT `turn/completed`.
                                send_mock_codex_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "method": "error",
                                        "params": {
                                            "threadId": "thr_stuck_1",
                                            "turnId": nat_id,
                                            "willRetry": false,
                                            "error": { "message": "upstream fatal failure" }
                                        }
                                    }),
                                )
                                .await;
                            }
                            _ => {
                                // Unexpected `thread/closed` mid-turn.
                                send_mock_codex_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "method": "thread/closed",
                                        "params": { "threadId": "thr_stuck_1" }
                                    }),
                                )
                                .await;
                            }
                        }
                    }
                    _ => {}
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect mock");
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let mut cfg = sample_cfg(false);
        cfg.shim_socket = sock_path.clone();

        let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        // Turn 1: child idle ignored; main thread idle settles cleanly without `turn/completed`.
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_fb_1".into(),
                prompt: "turn 1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send 1");
        let started_t1 = tokio::time::Instant::now();
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("t1 timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }
        assert!(
            started_t1.elapsed() >= Duration::from_millis(120),
            "child thread idle must not settle parent turn before main thread goes idle"
        );

        // Turn 2: non-retriable `error` settles to Error without `turn/completed`.
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_fb_2".into(),
                prompt: "turn 2".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send 2");
        let err_msg = loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("t2 timeout")
                .expect("ev");
            if let DriverEvent::StatusChanged(AgentStatus::Error { message, .. }) = ev {
                break message;
            }
        };
        assert!(err_msg.contains("upstream fatal failure"));

        // Turn 3: `thread/closed` settles immediately to Error.
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_fb_3".into(),
                prompt: "turn 3".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send 3");
        let closed_msg = loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("t3 timeout")
                .expect("ev");
            if let DriverEvent::StatusChanged(AgentStatus::Error { message, .. }) = ev {
                break message;
            }
        };
        assert!(closed_msg.contains("closed"));

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[tokio::test]
    async fn codex_collab_v2_subagents_settle_orphaned_placeholders_and_settle_on_turn_completed() {
        use orbit_shim::ShimListener;

        let sock_path = std::env::temp_dir().join(format!(
            "orbit_codex_collab_v2_{}.sock",
            uuid::Uuid::new_v4().simple()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;
            send_mock_codex_attach_ack(&mut wh).await;

            while let Ok(Some(raw)) = lines.next_line().await {
                let Ok(ShimFrame::WriteStdin { line, .. }) =
                    serde_json::from_str::<ShimFrame>(&raw)
                else {
                    continue;
                };
                let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let id = rpc.get("id").cloned().unwrap_or(Value::Null);
                let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
                match method {
                    "initialize" => {
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "id": id, "result": { "capabilities": {} } }),
                        )
                        .await;
                    }
                    "thread/start" => {
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": id,
                                "result": { "thread": { "id": "thr_collab_1" }, "model": "gpt-5.4" }
                            }),
                        )
                        .await;
                    }
                    "turn/start" => {
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "id": id, "result": { "turn": { "id": "nat_col_1" } } }),
                        )
                        .await;
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "item/started",
                                "params": {
                                    "threadId": "thr_collab_1",
                                    "item": {
                                        "id": "call_c1",
                                        "type": "collabAgentToolCall",
                                        "tool": "spawnAgent",
                                        "status": "inProgress",
                                        "senderThreadId": "thr_collab_1",
                                        "receiverThreadIds": [],
                                        "agentsStates": {},
                                        "prompt": "Audit dataset"
                                    }
                                }
                            }),
                        )
                        .await;
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "item/completed",
                                "params": {
                                    "threadId": "thr_collab_1",
                                    "item": {
                                        "id": "call_c1",
                                        "type": "collabAgentToolCall",
                                        "tool": "spawnAgent",
                                        "status": "completed",
                                        "senderThreadId": "thr_collab_1",
                                        "receiverThreadIds": ["thr_sub_1"],
                                        "agentsStates": {
                                            "thr_sub_1": {
                                                "status": "running",
                                                "message": "Harvesting records"
                                            }
                                        },
                                        "prompt": "Audit dataset"
                                    }
                                }
                            }),
                        )
                        .await;
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "turn/completed",
                                "params": {
                                    "threadId": "thr_collab_1",
                                    "turn": { "id": "nat_col_1", "status": "completed" }
                                }
                            }),
                        )
                        .await;
                    }
                    _ => {}
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect mock");
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let mut cfg = sample_cfg(false);
        cfg.shim_socket = sock_path.clone();

        let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_col_1".into(),
                prompt: "spawn sub".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send");

        let mut latest_status_by_sub: HashMap<String, ProviderSubagentStatus> = HashMap::new();
        let mut saw_sub_timeline = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("turn timeout")
                .expect("ev");
            match ev {
                DriverEvent::ProviderSubagentUpsert(desc) => {
                    latest_status_by_sub.insert(desc.subagent_id, desc.status);
                }
                DriverEvent::ProviderSubagentTimeline { subagent_id, .. }
                    if subagent_id == "thr_sub_1" =>
                {
                    saw_sub_timeline = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }

        assert!(saw_sub_timeline, "must forward v2 agentsStates message");
        assert_eq!(
            latest_status_by_sub.get("call_c1"),
            Some(&ProviderSubagentStatus::Completed),
            "placeholder call_c1 emitted on item/started must be settled when real receiverThreadIds arrive"
        );
        assert_eq!(
            latest_status_by_sub.get("thr_sub_1"),
            Some(&ProviderSubagentStatus::Completed),
            "running Codex collab subagent must settle on turn/completed so parent never stays stuck Working..."
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[tokio::test]
    async fn codex_string_rpc_id_server_requests_and_server_request_resolved_never_hang() {
        use orbit_shim::ShimListener;

        let sock_path = std::env::temp_dir().join(format!(
            "orbit_codex_str_rpc_{}.sock",
            uuid::Uuid::new_v4().simple()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");
        let replies: Arc<AsyncMutex<Vec<Value>>> = Arc::new(AsyncMutex::new(Vec::new()));
        let replies_bg = Arc::clone(&replies);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;
            send_mock_codex_attach_ack(&mut wh).await;

            let mut seen_replies = 0usize;
            while let Ok(Some(raw)) = lines.next_line().await {
                let Ok(ShimFrame::WriteStdin { line, .. }) =
                    serde_json::from_str::<ShimFrame>(&raw)
                else {
                    continue;
                };
                let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                if rpc.get("method").is_none() && rpc.get("result").is_some() {
                    replies_bg.lock().await.push(rpc);
                    seen_replies += 1;
                    if seen_replies >= 2 {
                        // Send a string-ID approval request, then resolve it via `serverRequest/resolved`.
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": "req_str_3",
                                "method": "item/commandExecution/requestApproval",
                                "params": { "command": ["echo", "hi"], "cwd": "/tmp" }
                            }),
                        )
                        .await;
                        tokio::time::sleep(Duration::from_millis(30)).await;
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "serverRequest/resolved",
                                "params": { "threadId": "thr_str_1", "requestId": "req_str_3" }
                            }),
                        )
                        .await;
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "turn/completed",
                                "params": { "threadId": "thr_str_1", "turn": { "id": "nat_str_1", "status": "completed" } }
                            }),
                        )
                        .await;
                        break;
                    }
                    continue;
                }
                let id = rpc.get("id").cloned().unwrap_or(Value::Null);
                let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
                match method {
                    "initialize" => {
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "id": id, "result": { "capabilities": {} } }),
                        )
                        .await;
                    }
                    "thread/start" => {
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": id,
                                "result": { "thread": { "id": "thr_str_1" }, "model": "gpt-5.4" }
                            }),
                        )
                        .await;
                    }
                    "turn/start" => {
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "id": id, "result": { "turn": { "id": "nat_str_1" } } }),
                        )
                        .await;
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": "req_str_1",
                                "method": "mcpServer/elicitation/request",
                                "params": { "serverName": "test", "message": "enter token" }
                            }),
                        )
                        .await;
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": "req_str_2",
                                "method": "item/tool/call",
                                "params": { "tool": "unknown_dynamic_tool", "arguments": {} }
                            }),
                        )
                        .await;
                    }
                    _ => {}
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect mock");
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let mut cfg = sample_cfg(false);
        cfg.shim_socket = sock_path.clone();

        let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_str_1".into(),
                prompt: "test string ids".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send");

        let mut saw_awaiting_perm = false;
        let mut saw_resumed_running = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("turn timeout")
                .expect("ev");
            match ev {
                DriverEvent::StatusChanged(AgentStatus::AwaitingPermission {
                    request_id, ..
                }) if request_id == "cperm_req_str_3" => {
                    saw_awaiting_perm = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Running { .. }) if saw_awaiting_perm => {
                    saw_resumed_running = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }

        assert!(saw_awaiting_perm, "string RPC ID approval must open gate");
        assert!(
            saw_resumed_running,
            "serverRequest/resolved must clear AwaitingPermission back to Running"
        );
        let rep = replies.lock().await;
        assert_eq!(rep.len(), 2);
        assert_eq!(rep[0]["id"], json!("req_str_1"));
        assert_eq!(
            rep[0]["result"],
            json!({ "action": "decline", "content": null })
        );
        assert_eq!(rep[1]["id"], json!("req_str_2"));
        assert_eq!(
            rep[1]["result"],
            json!({ "contentItems": [], "success": false })
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[tokio::test]
    async fn codex_reattach_segment_guard_isolates_ambiguous_legacy_dedups_covered_seq_and_hydrates_historical_open_segments()
     {
        let mut msg_accum = HashMap::new();
        let mut thought_accum = HashMap::new();
        let mut reattach_guard = crate::driver::ReattachSegmentGuard::default();
        let mut deferred_open_segments = crate::driver::DeferredOpenSegments::default();
        let mut tool_detail_cache = crate::driver::ToolCallCache::default();
        let mut collab_subagents = CodexCollabSubagentTracker::default();
        let mut usage_tracker = CodexTurnUsageTracker::default();
        let mut native_turn_id = Some("turn_hist".to_string());
        let mut client_turn_id = Some("turn_hist".to_string());
        let mut thread_observed_active = true;
        let mut pending_fallback = None;
        let mut pending_plan = None;
        let mut pending_gate = None;
        let mut pending_gate_order = VecDeque::new();
        let (evt_tx, mut evt_rx) = mpsc::channel(32);

        // 1. Historical open-segment hydration populates immediate (`<= boot_seq`) and deferred (`> boot_seq`).
        let mut historical: HashMap<String, Vec<crate::driver::PersistedOpenSegment>> =
            HashMap::from([(
                "turn_hist".to_string(),
                vec![
                    crate::driver::PersistedOpenSegment {
                        item_id: "item_covered".to_string(),
                        text: "Hello ".to_string(),
                        covered_through_shim_seq: 10,
                        first_source_shim_seq: 8,
                    },
                    crate::driver::PersistedOpenSegment {
                        item_id: "item_deferred".to_string(),
                        text: "Deferred ".to_string(),
                        covered_through_shim_seq: 15,
                        first_source_shim_seq: 12,
                    },
                ],
            )]);
        hydrate_codex_turn_open_segments(
            &mut msg_accum,
            &mut reattach_guard,
            &mut deferred_open_segments,
            "turn_hist",
            10,
            &mut historical,
        );
        assert_eq!(
            msg_accum.get("item_covered").map(String::as_str),
            Some("Hello ")
        );
        assert!(
            !msg_accum.contains_key("item_deferred"),
            "post-boot open segment must stay deferred until replay reaches it"
        );

        // 2. Replayed delta with seq <= covered_through_shim_seq MUST be skipped (no double-append).
        handle_codex_notification(
            "ag_1",
            "thr_1",
            "item/agentMessage/delta",
            &json!({ "threadId": "thr_1", "itemId": "item_covered", "delta": "Hello " }),
            &SessionMode::FullAccess,
            false,
            false,
            Some(10),
            &mut native_turn_id,
            &mut client_turn_id,
            &mut thread_observed_active,
            &mut pending_fallback,
            &mut collab_subagents,
            &mut msg_accum,
            &mut thought_accum,
            &mut reattach_guard,
            &mut deferred_open_segments,
            &mut tool_detail_cache,
            &mut pending_plan,
            &mut pending_gate,
            &mut pending_gate_order,
            &mut usage_tracker,
            &evt_tx,
        )
        .await;
        assert!(
            evt_rx.try_recv().is_err(),
            "covered delta must not re-emit or double-append"
        );
        assert_eq!(
            msg_accum.get("item_covered").map(String::as_str),
            Some("Hello ")
        );

        // 3. Post-cursor delta (`seq = 11 > 10`) appends cleanly onto preloaded text.
        handle_codex_notification(
            "ag_1",
            "thr_1",
            "item/agentMessage/delta",
            &json!({ "threadId": "thr_1", "itemId": "item_covered", "delta": "World" }),
            &SessionMode::FullAccess,
            false,
            false,
            Some(11),
            &mut native_turn_id,
            &mut client_turn_id,
            &mut thread_observed_active,
            &mut pending_fallback,
            &mut collab_subagents,
            &mut msg_accum,
            &mut thought_accum,
            &mut reattach_guard,
            &mut deferred_open_segments,
            &mut tool_detail_cache,
            &mut pending_plan,
            &mut pending_gate,
            &mut pending_gate_order,
            &mut usage_tracker,
            &evt_tx,
        )
        .await;
        match evt_rx.try_recv().expect("delta event") {
            DriverEvent::AssistantText {
                item_id,
                text,
                streaming,
            } => {
                assert_eq!(item_id, "item_covered");
                assert_eq!(text, "Hello World");
                assert!(streaming);
            }
            other => panic!("unexpected event: {other:?}"),
        }

        // 4. Deferred post-boot segment pops on first post-covered delta (`seq = 16 > 15`).
        handle_codex_notification(
            "ag_1",
            "thr_1",
            "item/agentMessage/delta",
            &json!({ "threadId": "thr_1", "itemId": "item_deferred", "delta": "Tail" }),
            &SessionMode::FullAccess,
            false,
            false,
            Some(16),
            &mut native_turn_id,
            &mut client_turn_id,
            &mut thread_observed_active,
            &mut pending_fallback,
            &mut collab_subagents,
            &mut msg_accum,
            &mut thought_accum,
            &mut reattach_guard,
            &mut deferred_open_segments,
            &mut tool_detail_cache,
            &mut pending_plan,
            &mut pending_gate,
            &mut pending_gate_order,
            &mut usage_tracker,
            &evt_tx,
        )
        .await;
        match evt_rx.try_recv().expect("deferred delta event") {
            DriverEvent::AssistantText {
                item_id,
                text,
                streaming,
            } => {
                assert_eq!(item_id, "item_deferred");
                assert_eq!(text, "Deferred Tail");
                assert!(streaming);
            }
            other => panic!("unexpected event: {other:?}"),
        }

        // 5. Ambiguous ring-evicted legacy segment isolates deltas & completed events to `__reconcile_replay`.
        reattach_guard.insert_provenance(
            "item_ambig".to_string(),
            crate::driver::OpenSegmentReattachProvenance {
                covered_through_shim_seq: 0,
                first_source_shim_seq: 0,
                has_legacy_unsequenced: true,
                ambiguous_ring_evicted_legacy: true,
            },
        );
        handle_codex_notification(
            "ag_1",
            "thr_1",
            "item/agentMessage/delta",
            &json!({ "threadId": "thr_1", "itemId": "item_ambig", "delta": "tail-only" }),
            &SessionMode::FullAccess,
            false,
            false,
            Some(20),
            &mut native_turn_id,
            &mut client_turn_id,
            &mut thread_observed_active,
            &mut pending_fallback,
            &mut collab_subagents,
            &mut msg_accum,
            &mut thought_accum,
            &mut reattach_guard,
            &mut deferred_open_segments,
            &mut tool_detail_cache,
            &mut pending_plan,
            &mut pending_gate,
            &mut pending_gate_order,
            &mut usage_tracker,
            &evt_tx,
        )
        .await;
        match evt_rx.try_recv().expect("ambig delta") {
            DriverEvent::AssistantText {
                item_id,
                text,
                streaming,
            } => {
                assert_eq!(item_id, "item_ambig__reconcile_replay");
                assert_eq!(text, "tail-only");
                assert!(streaming);
            }
            other => panic!("unexpected event: {other:?}"),
        }
        handle_codex_notification(
            "ag_1",
            "thr_1",
            "item/completed",
            &json!({
                "threadId": "thr_1",
                "item": { "type": "agentMessage", "id": "item_ambig", "text": "tail-only" }
            }),
            &SessionMode::FullAccess,
            false,
            false,
            Some(21),
            &mut native_turn_id,
            &mut client_turn_id,
            &mut thread_observed_active,
            &mut pending_fallback,
            &mut collab_subagents,
            &mut msg_accum,
            &mut thought_accum,
            &mut reattach_guard,
            &mut deferred_open_segments,
            &mut tool_detail_cache,
            &mut pending_plan,
            &mut pending_gate,
            &mut pending_gate_order,
            &mut usage_tracker,
            &evt_tx,
        )
        .await;
        match evt_rx.try_recv().expect("ambig completed") {
            DriverEvent::AssistantText {
                item_id,
                text,
                streaming,
            } => {
                assert_eq!(item_id, "item_ambig__reconcile_replay");
                assert_eq!(text, "tail-only");
                assert!(
                    streaming,
                    "reconcile replay completion must keep streaming=true"
                );
            }
            other => panic!("unexpected event: {other:?}"),
        }
    }
}
