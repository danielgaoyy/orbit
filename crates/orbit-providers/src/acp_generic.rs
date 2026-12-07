//! Pure-Rust generic Agent Client Protocol (ACP) JSON-RPC 2.0 client driver.
//!
//! Runs ANY stdio ACP-compatible coding agent CLI inside a detached `orbit shim` UDS
//! (`shim_id: format!("acp_{}", cfg.agent_id)`), supporting hot-upgrade shim reattach with
//! monotonic cursor tracking, `initialize`, `session/new` / `session/load` (with HTTP→stdio MCP
//! fallback and conversation handoff recovery), `session/set_mode`, `session/set_model`,
//! `session/set_config_option`, `session/prompt`, `session/cancel`, streaming `session/update`,
//! and `session/request_permission`.

use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::time::Duration;

use orbit_protocol::{
    AcpAgentSource, AcpAgentSpec, ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus,
    QuestionItem, ReasoningEffort, SessionMode, ToolCallDetail, ToolCallStatus,
};
use orbit_shim::{ShimFrame, ShimMode, ShimSpawnSpec, kill_existing_shim, spawn_detached_shim};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};
use tracing::warn;

use crate::acp_registry::{get_acp_agent_spec, is_blocked_acp_env_key, resolve_acp_agent_command};
use crate::attachments::{AcpPromptMediaCaps, build_acp_prompt_blocks_async, is_path_within_dir};
use crate::driver::{
    DeferredPromptPriority, DriverCommand, DriverEvent, PromptOrigin, ProviderSessionHandle,
    QueuedDriverPrompt, RpcId, SessionLaunchConfig, emit_dropped_queued_prompts,
    emit_prompt_delivery, emit_shim_frame_boundary, emit_turn_activated,
    hydrate_persisted_deferred_prompts_with_settlement,
};

const ACP_BOOT_TIMEOUT: Duration = Duration::from_secs(30);

fn resolve_home_dir(cfg: &SessionLaunchConfig) -> PathBuf {
    if let Some(dir) = cfg
        .extra_env
        .get("ORBIT_HOME")
        .map(String::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return PathBuf::from(dir);
    }
    if let Ok(dir) = std::env::var("ORBIT_HOME")
        && !dir.trim().is_empty()
    {
        return PathBuf::from(dir.trim());
    }
    if let Some(home) = std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .or_else(|| std::env::var_os("USERPROFILE").filter(|h| !h.is_empty()))
    {
        return PathBuf::from(home).join(".orbit");
    }
    PathBuf::from(".orbit")
}

fn resolve_launch_spec(cfg: &SessionLaunchConfig) -> Result<AcpAgentSpec, String> {
    if let Some(ref spec) = cfg.acp_spec {
        return Ok(spec.clone());
    }
    if let Some(ref id) = cfg.acp_agent_id {
        let home = resolve_home_dir(cfg);
        return get_acp_agent_spec(&home, id)
            .ok_or_else(|| format!("ACP agent `{id}` not found in Orbit registry on this host"));
    }
    // Direct executable fallback when invoked programmatically without an explicit registry entry
    let fallback_cmd = cfg.executable.to_string_lossy().to_string();
    if fallback_cmd.trim().is_empty() {
        return Err("ACP session launch requires `acp_spec` or `acp_agent_id`".to_string());
    }
    Ok(AcpAgentSpec {
        id: "acp".to_string(),
        name: "ACP Agent".to_string(),
        description: String::new(),
        command: fallback_cmd,
        args: Vec::new(),
        env: HashMap::new(),
        install_hint: None,
        homepage: None,
        version: None,
        source: AcpAgentSource::Custom,
        enabled: true,
    })
}

fn build_acp_spawn_env(cfg: &SessionLaunchConfig, spec: &AcpAgentSpec) -> HashMap<String, String> {
    let mut env = HashMap::new();
    env.insert("NO_COLOR".into(), "1".into());
    crate::shell_snapshot::merge_cached_shell_env_into_map(&mut env);
    // Apply custom ACP spec env BEFORE Orbit's own `extra_env`, never honoring untrusted
    // `RemoteRegistry` env entries or blocked dynamic-linker / ORBIT_* overrides.
    if spec.source != AcpAgentSource::RemoteRegistry {
        for (k, v) in &spec.env {
            if !is_blocked_acp_env_key(k) {
                env.insert(k.clone(), v.clone());
            }
        }
    }
    // Orbit's own extra_env (e.g. ORBIT_HOME, ORBIT_SERVER, ORBIT_AGENT_ID) always wins.
    for (k, v) in &cfg.extra_env {
        env.insert(k.clone(), v.clone());
    }
    env
}

async fn spawn_fresh_acp_shim(
    cfg: &SessionLaunchConfig,
    spec: &AcpAgentSpec,
) -> Result<orbit_shim::ShimClient, String> {
    let resolved_bin = {
        let cmd = spec.command.clone();
        let fallback_exe = cfg.executable.clone();
        tokio::task::spawn_blocking(move || {
            resolve_acp_agent_command(&cmd)
                .or_else(|| crate::is_executable_file(&fallback_exe).then_some(fallback_exe))
        })
        .await
        .ok()
        .flatten()
    }
    .ok_or_else(|| {
        format!(
            "ACP agent `{}` executable (`{}`) not found on host PATH",
            spec.id, spec.command
        )
    })?;

    // Terminate any stale shim still bound to this socket and reset the monotonic cursor
    // before spawning a fresh detached shim.
    kill_existing_shim(&cfg.shim_socket).await;
    cfg.shim_seq_tracker.store(0, Ordering::Relaxed);

    let env = build_acp_spawn_env(cfg, spec);
    let shim_spec = ShimSpawnSpec {
        sandbox: cfg.sandbox.clone(),
        egress_proxy_url: None,
        shim_id: format!("acp_{}", cfg.agent_id),
        mode: ShimMode::Stdio,
        program: resolved_bin.to_string_lossy().to_string(),
        args: spec.args.clone(),
        cwd: cfg.cwd.clone(),
        env,
        cleanup_paths: Vec::new(),
    };

    spawn_detached_shim(&cfg.orbit_exe, &cfg.shim_socket, &shim_spec)
        .await
        .map_err(|e| format!("failed to spawn ACP shim for `{}`: {e}", spec.id))
}

/// Spawn (or reattach to) a generic ACP coding agent session hosted inside a detached `orbit shim`.
pub async fn spawn_acp_session(cfg: SessionLaunchConfig) -> Result<ProviderSessionHandle, String> {
    if cfg.native_fork_only {
        return Err("generic ACP eager native fork is deferred to handoff on first prompt".into());
    }
    let spec = resolve_launch_spec(&cfg)?;
    let reattached = crate::driver::try_reattach_surviving_shim(&cfg).await?;

    let (shim, is_reattached) = if let Some(existing) = reattached {
        (existing, true)
    } else {
        let fresh = spawn_fresh_acp_shim(&cfg, &spec).await?;
        (fresh, false)
    };

    let (cmd_tx, cmd_rx) = mpsc::channel::<DriverCommand>(64);
    let (evt_tx, evt_rx) = mpsc::channel::<DriverEvent>(256);
    let (ready_tx, ready_rx) = tokio::sync::watch::channel(crate::driver::DriverReadiness::Booting);
    let evt_tx_handle = evt_tx.downgrade();
    let shim_instance_id = shim.shim_instance_id().map(ToOwned::to_owned);
    let exit_ledger_path = shim.exit_ledger_path().map(ToOwned::to_owned);

    tokio::spawn(Box::pin(run_acp_actor_with_readiness(
        cfg,
        spec,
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

struct PendingAcpPerm {
    rpc_id: Value,
    perm_options: crate::AcpPermissionOptions,
    is_question: bool,
    raw_questions: Vec<QuestionItem>,
    source_shim_seq: u64,
}

struct PendingAcpPlanModeSwitch {
    request_id: String,
    target_mode: SessionMode,
    previous_mode: SessionMode,
    deferred_perm: Option<(PendingAcpPerm, Value)>,
    delivery_receipt: Option<crate::driver::PermissionDeliveryReceipt>,
}

#[derive(Default)]
struct AcpStreamSegmentState {
    turn_tag: String,
    step_seq: u64,
    active_msg_id: Option<String>,
    active_thought_id: Option<String>,
    msg_accum: HashMap<String, String>,
    thought_accum: HashMap<String, String>,
    reattach_guard: crate::driver::ReattachSegmentGuard,
    deferred_open_segments: crate::driver::DeferredOpenSegments,
    current_frame_seq: Option<u64>,
}

/// Preserves an actively running foreground turn and its live streaming accumulators while
/// cold-reattach replays unconfirmed frames from an earlier settled historical turn (R20-04).
struct SuspendedAcpLiveTurn {
    turn_id: String,
    message_ids: Vec<String>,
    reattached_turn_in_flight: bool,
    active_prompt_rpc_key: Option<String>,
    seg_state: AcpStreamSegmentState,
}

#[derive(Debug, Clone)]
struct AcpConfigOptionMeta {
    id: String,
    category: Option<String>,
    option_values: Vec<String>,
}

struct OpenedAcpSession {
    session_id: String,
    current_model: Option<String>,
    available_modes: Vec<String>,
    config_options: Vec<AcpConfigOptionMeta>,
}

fn build_acp_mcp_servers_http(cfg: &SessionLaunchConfig) -> Value {
    match &cfg.mcp_spec {
        Some(mcp) => json!([{
            "type": "http",
            "name": mcp.server_name,
            "url": mcp.http_url,
            "headers": [
                { "name": "Authorization", "value": format!("Bearer {}", mcp.bearer_token) }
            ]
        }]),
        None => json!([]),
    }
}

fn build_acp_mcp_servers_stdio(cfg: &SessionLaunchConfig) -> Value {
    match &cfg.mcp_spec {
        Some(mcp) => json!([{
            "name": mcp.server_name,
            "command": mcp.stdio_command.to_string_lossy(),
            "args": mcp.stdio_args,
            "env": [
                { "name": "ORBIT_MCP_TOKEN", "value": mcp.bearer_token }
            ]
        }]),
        None => json!([]),
    }
}

fn prepend_handoff_context(ctx: Option<String>, prompt: &str) -> String {
    let Some(ctx) = ctx.filter(|c| !c.trim().is_empty()) else {
        return prompt.to_string();
    };
    if prompt.contains("[Prior Conversation Context in this Workspace]") {
        return prompt.to_string();
    }
    format!("{ctx}\n\n{prompt}")
}

fn resolve_wire_mode_id(mode: &SessionMode, available_modes: &[String]) -> Option<String> {
    crate::resolve_acp_wire_mode_id(mode, available_modes)
}

fn parse_config_options(val: &Value) -> Vec<AcpConfigOptionMeta> {
    val.get("configOptions")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|item| {
                    let id = item
                        .get("id")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())?
                        .to_string();
                    let category = item
                        .get("category")
                        .and_then(Value::as_str)
                        .map(ToOwned::to_owned);
                    let option_values = item
                        .get("options")
                        .and_then(Value::as_array)
                        .map(|opts| {
                            opts.iter()
                                .filter_map(|o| {
                                    o.get("value")
                                        .or_else(|| o.get("id"))
                                        .and_then(Value::as_str)
                                        .map(ToOwned::to_owned)
                                })
                                .collect()
                        })
                        .unwrap_or_default();
                    Some(AcpConfigOptionMeta {
                        id,
                        category,
                        option_values,
                    })
                })
                .collect()
        })
        .unwrap_or_default()
}

fn effort_wire_slug(effort: ReasoningEffort) -> &'static str {
    match effort {
        ReasoningEffort::Off => "off",
        ReasoningEffort::Low => "low",
        ReasoningEffort::Medium => "medium",
        ReasoningEffort::High => "high",
        ReasoningEffort::Xhigh => "xhigh",
        ReasoningEffort::Max | ReasoningEffort::Ultra => "max",
    }
}

fn find_effort_config_option(
    config_options: &[AcpConfigOptionMeta],
    effort: ReasoningEffort,
) -> Option<(String, String)> {
    let target = config_options.iter().find(|opt| {
        opt.category
            .as_deref()
            .is_some_and(|c| c.eq_ignore_ascii_case("thought_level"))
            || matches!(
                opt.id.to_ascii_lowercase().as_str(),
                "reasoning_effort" | "thought_level" | "thinking" | "effort"
            )
    })?;
    let desired = effort_wire_slug(effort);
    if target.option_values.is_empty() {
        return Some((target.id.clone(), desired.to_string()));
    }
    let matched = target
        .option_values
        .iter()
        .find(|v| v.eq_ignore_ascii_case(desired))
        .or_else(|| {
            if matches!(effort, ReasoningEffort::Xhigh | ReasoningEffort::Ultra) {
                target
                    .option_values
                    .iter()
                    .find(|v| v.eq_ignore_ascii_case("high") || v.eq_ignore_ascii_case("max"))
            } else {
                None
            }
        })
        .cloned()?;
    Some((target.id.clone(), matched))
}

#[derive(Debug, Clone)]
enum BootRpcError {
    Rpc(String),
    ShimExited(String),
    Timeout(String),
    PersistFailed(String),
}

impl BootRpcError {
    fn is_shim_dead(&self) -> bool {
        matches!(self, Self::ShimExited(_))
    }

    fn is_persist_failed(&self) -> bool {
        matches!(self, Self::PersistFailed(_))
    }

    fn message(&self) -> &str {
        match self {
            Self::Rpc(m) | Self::ShimExited(m) | Self::Timeout(m) | Self::PersistFailed(m) => {
                m.as_str()
            }
        }
    }
}

impl std::fmt::Display for BootRpcError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.message())
    }
}

fn is_auth_or_http_error(msg: &str) -> bool {
    let signal = crate::driver::classify_provider_quota_signal(
        orbit_protocol::ProviderKind::Acp,
        None,
        msg,
        None,
        None,
    );
    if matches!(
        signal.kind,
        orbit_protocol::QuotaSignalKind::BurstBackoff
            | orbit_protocol::QuotaSignalKind::EntitlementExhausted
    ) {
        return false;
    }
    let lower = msg.to_ascii_lowercase();
    signal.kind == orbit_protocol::QuotaSignalKind::AuthRequired
        || lower.contains("forbidden")
        || lower.contains("cookie")
}

fn is_missing_session_error(msg: &str) -> bool {
    if is_auth_or_http_error(msg) {
        return false;
    }
    let lower = msg.to_ascii_lowercase();
    lower.contains("session not found")
        || lower.contains("unknown session")
        || lower.contains("session does not exist")
        || lower.contains("no such session")
        || lower.contains("invalid session id")
        || lower.contains("session_not_found")
        || lower.contains("trajectory not found")
}

fn should_retry_mcp_fallback(err: &BootRpcError) -> bool {
    match err {
        BootRpcError::Rpc(msg) => !is_missing_session_error(msg) && !is_auth_or_http_error(msg),
        BootRpcError::ShimExited(_) | BootRpcError::Timeout(_) | BootRpcError::PersistFailed(_) => {
            false
        }
    }
}

async fn reply_method_not_found(shim: &orbit_shim::ShimClient, id_val: &Value, method: &str) {
    let resp = json!({
        "jsonrpc": "2.0",
        "id": id_val,
        "error": {
            "code": -32601,
            "message": format!("Method not found: {method}")
        }
    })
    .to_string();
    let _ = shim.write_stdin_line(resp).await;
}

async fn finalize_stream_segments(
    seg_state: &mut AcpStreamSegmentState,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    seg_state.active_msg_id = None;
    seg_state.active_thought_id = None;
    seg_state.deferred_open_segments.clear();
    for (mid, text) in seg_state.msg_accum.drain() {
        let keep_open = mid.ends_with("__reconcile_replay");
        let _ = evt_tx
            .send(DriverEvent::AssistantText {
                item_id: mid,
                text,
                streaming: keep_open,
            })
            .await;
    }
}

/// Restores open (`streaming == true`) assistant message accumulators & segment provenance for a
/// turn entered during cold-reattach replay (R21-01 / R22-02):
/// - Segments confirmed at or before `boot_seq` (`covered_through_shim_seq <= boot_seq`, including
///   legacy `0`) hydrate immediately so mid-message tail deltas append onto the original `item_id`;
/// - Post-cursor segments (`covered_through_shim_seq > boot_seq`, e.g. frame 5 `_2` after a failed
///   frame 4 tool_call) stay in `deferred_open_segments` until replay actually reaches that segment
///   so replaying frame 4 never closes `_2` prematurely or mints a duplicate `_3`.
fn hydrate_acp_turn_open_segments(
    seg_state: &mut AcpStreamSegmentState,
    turn_id: &str,
    boot_seq: u64,
    historical_open_segments: &mut HashMap<String, Vec<crate::driver::PersistedOpenSegment>>,
) {
    let Some(open_segs) = historical_open_segments.remove(turn_id) else {
        return;
    };
    let implicit_prefix = format!("acp_msg_{turn_id}_");
    for seg in open_segs {
        if seg.item_id.is_empty() {
            continue;
        }
        if seg.covered_through_shim_seq > 0 {
            seg_state.reattach_guard.insert_provenance(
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
            seg_state
                .deferred_open_segments
                .insert(seg.item_id, seg.text);
            continue;
        }
        seg_state.msg_accum.insert(seg.item_id.clone(), seg.text);
        if let Some(suffix) = seg.item_id.strip_prefix(&implicit_prefix)
            && let Ok(n) = suffix.parse::<u64>()
        {
            seg_state.step_seq = seg_state.step_seq.max(n);
            seg_state.active_msg_id = Some(seg.item_id.clone());
        }
    }
}

async fn initialize_acp_connection(
    shim: &mut orbit_shim::ShimClient,
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    pending_rpcs: &mut HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    shim_seq_tracker: &std::sync::atomic::AtomicU64,
) -> Result<Value, BootRpcError> {
    let init_rx = send_acp_req(
        shim,
        next_rpc_id,
        rpc_registry,
        pending_rpcs,
        "initialize",
        json!({
            "protocolVersion": 1,
            "clientCapabilities": crate::acp_callbacks::acp_client_capabilities(),
            "clientInfo": {
                "name": "orbit",
                "version": env!("CARGO_PKG_VERSION")
            }
        }),
    )
    .await?;

    wait_rpc_during_boot(shim, rpc_registry, pending_rpcs, init_rx, shim_seq_tracker).await
}

#[allow(clippy::too_many_arguments)]
async fn open_acp_session(
    cfg: &SessionLaunchConfig,
    shim: &mut orbit_shim::ShimClient,
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    pending_rpcs: &mut HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    resume_id: Option<&str>,
    requested_model: Option<&str>,
    requested_effort: Option<ReasoningEffort>,
    mode: &SessionMode,
) -> Result<OpenedAcpSession, BootRpcError> {
    let is_resume = resume_id.is_some();
    let method = if is_resume {
        "session/load"
    } else {
        "session/new"
    };
    let make_params = |mcp_val: Value| {
        if let Some(sid) = resume_id {
            json!({
                "sessionId": sid,
                "cwd": cfg.cwd.to_string_lossy(),
                "mcpServers": mcp_val
            })
        } else {
            json!({
                "cwd": cfg.cwd.to_string_lossy(),
                "mcpServers": mcp_val
            })
        }
    };

    let sess_rx = send_acp_req(
        shim,
        next_rpc_id,
        rpc_registry,
        pending_rpcs,
        method,
        make_params(build_acp_mcp_servers_http(cfg)),
    )
    .await?;

    let sess_val = match wait_rpc_during_boot(
        shim,
        rpc_registry,
        pending_rpcs,
        sess_rx,
        &cfg.shim_seq_tracker,
    )
    .await
    {
        Ok(v) => v,
        Err(first_err) if cfg.mcp_spec.is_some() && should_retry_mcp_fallback(&first_err) => {
            // Fallback 1: stdio `orbit mcp` descriptor
            let fb_rx = send_acp_req(
                shim,
                next_rpc_id,
                rpc_registry,
                pending_rpcs,
                method,
                make_params(build_acp_mcp_servers_stdio(cfg)),
            )
            .await?;
            match wait_rpc_during_boot(
                shim,
                rpc_registry,
                pending_rpcs,
                fb_rx,
                &cfg.shim_seq_tracker,
            )
            .await
            {
                Ok(v) => v,
                Err(stdio_err) if should_retry_mcp_fallback(&stdio_err) => {
                    // Fallback 2: empty mcpServers for minimal ACP servers without MCP support
                    let empty_rx = send_acp_req(
                        shim,
                        next_rpc_id,
                        rpc_registry,
                        pending_rpcs,
                        method,
                        make_params(json!([])),
                    )
                    .await?;
                    wait_rpc_during_boot(
                        shim,
                        rpc_registry,
                        pending_rpcs,
                        empty_rx,
                        &cfg.shim_seq_tracker,
                    )
                    .await
                    .map_err(|empty_err| {
                        let combined = format!(
                            "{first_err} (stdio fallback: {stdio_err}; empty-mcp fallback: {empty_err})"
                        );
                        if empty_err.is_shim_dead() {
                            BootRpcError::ShimExited(combined)
                        } else {
                            BootRpcError::Rpc(combined)
                        }
                    })?
                }
                Err(stdio_err) => return Err(stdio_err),
            }
        }
        Err(e) => return Err(e),
    };

    // Drain replay notifications on `session/load` until 50ms of quiet (max 3s).
    // Reply `-32601` to any unexpected server->client JSON-RPC request so the agent never deadlocks.
    if is_resume {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            match tokio::time::timeout(Duration::from_millis(50), shim.rx.recv()).await {
                Ok(Some(frame)) => {
                    if let Some(seq) = frame.seq() {
                        cfg.shim_seq_tracker.fetch_max(seq, Ordering::Relaxed);
                    }
                    if let ShimFrame::StdoutLine { line, .. } = frame
                        && let Ok(val) = serde_json::from_str::<Value>(&line)
                        && let Some(method_name) = val.get("method").and_then(Value::as_str)
                        && let Some(id_val) = val.get("id").filter(|v| !v.is_null())
                    {
                        reply_method_not_found(shim, id_val, method_name).await;
                    }
                }
                _ => break,
            }
        }
    }

    let session_id = sess_val
        .get("sessionId")
        .and_then(Value::as_str)
        .or(resume_id)
        .unwrap_or("acp_session")
        .to_string();

    let available_modes: Vec<String> = sess_val
        .pointer("/modes/availableModes")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|m| m.get("id").and_then(Value::as_str).map(ToOwned::to_owned))
                .collect()
        })
        .unwrap_or_default();

    let config_options = parse_config_options(&sess_val);

    let mut current_model = sess_val
        .pointer("/models/currentModelId")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned)
        .or_else(|| requested_model.map(ToOwned::to_owned));

    // Apply requested model if supplied (R35-02: MUST reserve + persist `shim_rpc_bindings` BEFORE
    // writing to shim stdin; propagate persistence/transport failures immediately!)
    if let Some(req_model) = requested_model.map(str::trim).filter(|s| !s.is_empty()) {
        let rx = send_acp_control_req(
            shim,
            next_rpc_id,
            rpc_registry,
            pending_rpcs,
            "session/set_model",
            json!({
                "sessionId": session_id,
                "modelId": req_model
            }),
        )
        .await?;
        match wait_rpc_during_boot(shim, rpc_registry, pending_rpcs, rx, &cfg.shim_seq_tracker)
            .await
        {
            Ok(v) => {
                if let Some(m) = v
                    .pointer("/models/currentModelId")
                    .or_else(|| v.get("modelId"))
                    .and_then(Value::as_str)
                {
                    current_model = Some(m.to_string());
                } else {
                    current_model = Some(req_model.to_string());
                }
            }
            Err(e) if e.is_shim_dead() => return Err(e),
            Err(_) => {}
        }
    }

    // Apply requested effort via `session/set_config_option` if advertised
    if let Some(eff) = requested_effort
        && let Some((opt_id, opt_val)) = find_effort_config_option(&config_options, eff)
    {
        let rx = send_acp_control_req(
            shim,
            next_rpc_id,
            rpc_registry,
            pending_rpcs,
            "session/set_config_option",
            json!({
                "sessionId": session_id,
                "configId": opt_id,
                "value": opt_val
            }),
        )
        .await?;
        if let Err(e) =
            wait_rpc_during_boot(shim, rpc_registry, pending_rpcs, rx, &cfg.shim_seq_tracker).await
            && e.is_shim_dead()
        {
            return Err(e);
        }
    }

    // Apply initial mode when non-default
    if !matches!(mode, SessionMode::Default)
        && let Some(wire_mode) = resolve_wire_mode_id(mode, &available_modes)
    {
        let rx = send_acp_control_req(
            shim,
            next_rpc_id,
            rpc_registry,
            pending_rpcs,
            "session/set_mode",
            json!({
                "sessionId": session_id,
                "modeId": wire_mode
            }),
        )
        .await?;
        if let Err(e) =
            wait_rpc_during_boot(shim, rpc_registry, pending_rpcs, rx, &cfg.shim_seq_tracker).await
            && e.is_shim_dead()
        {
            return Err(e);
        }
    }

    Ok(OpenedAcpSession {
        session_id,
        current_model,
        available_modes,
        config_options,
    })
}

#[cfg(test)]
async fn run_acp_actor(
    cfg: SessionLaunchConfig,
    spec: AcpAgentSpec,
    shim: orbit_shim::ShimClient,
    is_reattached: bool,
    cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
) {
    Box::pin(run_acp_actor_with_readiness(
        cfg,
        spec,
        shim,
        is_reattached,
        cmd_rx,
        evt_tx,
        None,
    ))
    .await;
}

async fn run_acp_actor_with_readiness(
    cfg: SessionLaunchConfig,
    spec: AcpAgentSpec,
    mut shim: orbit_shim::ShimClient,
    is_reattached: bool,
    mut cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
    ready_tx: Option<tokio::sync::watch::Sender<crate::driver::DriverReadiness>>,
) {
    let mut rpc_registry =
        crate::driver::SessionRpcRegistry::from_session_config(&cfg, &shim, is_reattached);
    let mut next_rpc_id: i64 = rpc_registry.initial_next_rpc_id(is_reattached, 100_000, 1);
    let mut pending_rpcs: HashMap<String, oneshot::Sender<Result<Value, Value>>> = HashMap::new();
    let mut inject_handoff_on_next_prompt = false;
    let mut prompt_media_caps = AcpPromptMediaCaps::default();
    let mut pending_handoff_context = cfg.fallback_handoff_context.clone();
    let mut pending_system_prompt = cfg
        .system_prompt_append
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);

    let (mut session_id, mut current_model, mut available_modes, mut config_options) =
        if is_reattached && let Some(ref sid) = cfg.resume_session_id {
            (sid.clone(), cfg.model.clone(), Vec::new(), Vec::new())
        } else {
            // 1. ACP `initialize` handshake
            let init_res = match initialize_acp_connection(
                &mut shim,
                &mut next_rpc_id,
                &mut rpc_registry,
                &mut pending_rpcs,
                &cfg.shim_seq_tracker,
            )
            .await
            {
                Ok(v) => v,
                Err(err) => {
                    warn!(agent_id = %cfg.agent_id, acp_id = %spec.id, error = %err, "ACP initialize failed");
                    if !is_reattached {
                        let _ = shim.kill().await;
                    }
                    let _ = evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Error {
                            message: format!("{} ACP initialize failed: {err}", spec.name),
                            recoverable: false,
                        }))
                        .await;
                    return;
                }
            };

            // Per ACP specification, `agentCapabilities.loadSession` defaults to `false` when omitted.
            let supports_load = init_res
                .pointer("/agentCapabilities/loadSession")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            prompt_media_caps = AcpPromptMediaCaps::from_acp_initialize(&init_res);
            let resume_target = if supports_load {
                cfg.resume_session_id.as_deref()
            } else {
                None
            };
            if cfg.resume_session_id.is_some() && !supports_load {
                inject_handoff_on_next_prompt = true;
            }

            // 2. Open session (`session/load` with transparent `session/new` + handoff fallback)
            let opened = match open_acp_session(
                &cfg,
                &mut shim,
                &mut next_rpc_id,
                &mut rpc_registry,
                &mut pending_rpcs,
                resume_target,
                cfg.model.as_deref(),
                cfg.effort,
                &cfg.mode,
            )
            .await
            {
                Ok(s) => s,
                Err(first_err) if resume_target.is_some() && !first_err.is_persist_failed() => {
                    warn!(
                        agent_id = %cfg.agent_id,
                        acp_id = %spec.id,
                        error = %first_err,
                        "ACP session/load failed; transparently starting fresh session with handoff context"
                    );
                    // If the shim died during `session/load`, respawn cleanly and re-initialize
                    // before opening a fresh `session/new` session.
                    if first_err.is_shim_dead() {
                        if !is_reattached {
                            let _ = shim.kill().await;
                        }
                        match spawn_fresh_acp_shim(&cfg, &spec).await {
                            Ok(fresh_shim) => {
                                shim = fresh_shim;
                                rpc_registry.reset_for_fresh_shim(&shim);
                                next_rpc_id = 1;
                                pending_rpcs.clear();
                                if let Err(reinit_err) = initialize_acp_connection(
                                    &mut shim,
                                    &mut next_rpc_id,
                                    &mut rpc_registry,
                                    &mut pending_rpcs,
                                    &cfg.shim_seq_tracker,
                                )
                                .await
                                {
                                    let _ = shim.kill().await;
                                    let _ = evt_tx
                                        .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                            message: format!(
                                                "{} session open failed: {first_err} (respawn initialize failed: {reinit_err})",
                                                spec.name
                                            ),
                                            recoverable: false,
                                        }))
                                        .await;
                                    return;
                                }
                            }
                            Err(spawn_err) => {
                                let _ = evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                        message: format!(
                                            "{} session open failed: {first_err} (respawn failed: {spawn_err})",
                                            spec.name
                                        ),
                                        recoverable: false,
                                    }))
                                    .await;
                                return;
                            }
                        }
                    }
                    match open_acp_session(
                        &cfg,
                        &mut shim,
                        &mut next_rpc_id,
                        &mut rpc_registry,
                        &mut pending_rpcs,
                        None,
                        cfg.model.as_deref(),
                        cfg.effort,
                        &cfg.mode,
                    )
                    .await
                    {
                        Ok(fresh) => {
                            inject_handoff_on_next_prompt = true;
                            let _ = evt_tx
                                .send(DriverEvent::Notice {
                                    level: "info".into(),
                                    message: format!(
                                        "{} could not resume its prior session; started a fresh session with conversation context restored.",
                                        spec.name
                                    ),
                                })
                                .await;
                            fresh
                        }
                        Err(e) => {
                            if !is_reattached {
                                let _ = shim.kill().await;
                            }
                            let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                    message: format!(
                                        "{} session open failed: {first_err} (fresh fallback: {e})",
                                        spec.name
                                    ),
                                    recoverable: false,
                                }))
                                .await;
                            return;
                        }
                    }
                }
                Err(e) => {
                    if !is_reattached {
                        let _ = shim.kill().await;
                    }
                    let _ = evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Error {
                            message: format!("{} session open failed: {e}", spec.name),
                            recoverable: false,
                        }))
                        .await;
                    return;
                }
            };

            (
                opened.session_id,
                opened.current_model,
                opened.available_modes,
                opened.config_options,
            )
        };

    let _ = evt_tx
        .send(DriverEvent::SessionInitialized {
            persistence_ref: session_id.clone(),
            model: if is_reattached {
                None
            } else {
                current_model.clone()
            },
        })
        .await;
    if !is_reattached || cfg.persisted_initializing {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
    }

    let mut mode = cfg.mode.clone();
    let mut active_effort: Option<ReasoningEffort> = cfg.effort;
    let mut active_turn_id: Option<String> = if is_reattached {
        cfg.persisted_active_turn_id.clone()
    } else {
        None
    };
    let mut reattached_turn_in_flight = is_reattached
        && (active_turn_id.is_some() || !cfg.persisted_open_assistant_segments.is_empty());
    let mut active_prompt_rpc_key: Option<String> = if is_reattached {
        active_turn_id
            .as_deref()
            .and_then(|tid| rpc_registry.prompt_rpc_for_turn(tid))
    } else {
        None
    };
    let mut seg_state = if let Some(ref tid) = active_turn_id {
        AcpStreamSegmentState {
            turn_tag: tid.clone(),
            step_seq: cfg.persisted_turn_step_seq,
            ..AcpStreamSegmentState::default()
        }
    } else {
        AcpStreamSegmentState::default()
    };
    if is_reattached {
        let reattach_boot_seq = crate::driver::resolve_reattach_replay_bounds(
            is_reattached,
            cfg.shim_after_seq,
            cfg.shim_seq_tracker.load(Ordering::Relaxed),
            shim.attach_ack_seq().unwrap_or(0),
        )
        .0;
        let implicit_prefix = active_turn_id
            .as_deref()
            .map(|tid| format!("acp_msg_{tid}_"));
        for (mid, text) in &cfg.persisted_open_assistant_segments {
            if !mid.is_empty() {
                let prov = cfg
                    .persisted_reattach_state
                    .open_segment_provenance
                    .get(mid);
                let is_ambig = prov.is_some_and(|p| p.ambiguous_ring_evicted_legacy);
                let first_seq = prov.map(|p| p.effective_first_seq()).unwrap_or(0);
                // R22-02: Only activate segments that were open at or before `reattach_boot_seq`.
                // Segments opened strictly after `reattach_boot_seq` (`first_seq > reattach_boot_seq`,
                // e.g. frame 5 `_2` after a failed frame 4 tool_call) stay deferred until replay
                // reaches that segment so earlier replayed tool/thought frames never close `_2`.
                if !is_ambig && first_seq > reattach_boot_seq {
                    seg_state
                        .deferred_open_segments
                        .insert(mid.clone(), text.clone());
                    continue;
                }
                if !is_ambig {
                    seg_state.msg_accum.insert(mid.clone(), text.clone());
                }
                if implicit_prefix
                    .as_deref()
                    .is_none_or(|pfx| mid.starts_with(pfx))
                {
                    seg_state.active_msg_id = Some(mid.clone());
                }
            }
        }
        seg_state.reattach_guard = crate::driver::ReattachSegmentGuard::new(
            &cfg.persisted_reattach_state.open_segment_provenance,
        );
    }
    let mut tool_cache: HashMap<String, ToolCallDetail> = HashMap::new();
    let mut pending_perms: HashMap<String, PendingAcpPerm> = HashMap::new();
    let mut pending_perm_order: VecDeque<String> = VecDeque::new();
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
            if let (Ok(rpc_id), Ok(perm_options)) = (
                serde_json::from_str::<Value>(&p.provider_rpc_id_json),
                serde_json::from_str::<crate::AcpPermissionOptions>(&p.provider_routing_json),
            ) && !rpc_id.is_null()
            {
                pending_perms.insert(
                    p.request_id.clone(),
                    PendingAcpPerm {
                        rpc_id,
                        perm_options,
                        is_question: false,
                        raw_questions: Vec::new(),
                        source_shim_seq: p.source_shim_seq,
                    },
                );
                if !pending_perm_order.contains(&p.request_id) {
                    pending_perm_order.push_back(p.request_id.clone());
                }
            }
        }
    }
    let mut historical_open_segments: HashMap<String, Vec<crate::driver::PersistedOpenSegment>> =
        cfg.persisted_reattach_state
            .persisted_historical_open_segments
            .clone();
    let mut pending_plan_mode_switches: HashMap<String, PendingAcpPlanModeSwitch> = HashMap::new();
    let mut pending_control_batches: HashMap<
        String,
        crate::driver::PendingControlBatch<GenericAcpSettingEffect>,
    > = HashMap::new();
    let mut failed_control_settlements: Vec<crate::driver::FailedControlSettlement> = Vec::new();
    let is_offline_replay = cfg.persisted_reattach_state.offline_replay_shim.is_some();
    let mut reattach_control_reconcile =
        crate::driver::ReattachControlReconcileState::new(is_reattached);
    let mut pending_human_steers: VecDeque<QueuedDriverPrompt> = VecDeque::new();
    let mut pending_prompts: VecDeque<QueuedDriverPrompt> = VecDeque::new();
    let mut pending_interrupt_replacement: Option<QueuedDriverPrompt> = None;
    let mut active_turn_message_ids: Vec<String> = Vec::new();
    let mut cancelling_active_turn = false;
    let mut cancel_deadline: Option<tokio::time::Instant> = None;
    let mut last_dispatched_prompt: Option<QueuedDriverPrompt> = None;
    let mut recovered_missing_session = false;
    let (mut acp_cb_host, mut acp_cb_reply_rx) =
        crate::acp_callbacks::AcpCallbackHost::new(std::path::PathBuf::from(&cfg.cwd));
    acp_cb_host.policy = cfg.sandbox.clone();
    acp_cb_host.proxy = cfg.egress_proxy_url.clone();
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
                "ACP persisted attribution journal failed validation at boot (fail-closed)"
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
    let mut historical_turn_steps: HashMap<String, u64> = cfg
        .persisted_reattach_state
        .persisted_turn_step_seqs
        .clone();
    let mut suspended_live_turn: Option<SuspendedAcpLiveTurn> = None;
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
            active_turn_id.as_deref(),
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
            &mut pending_prompts,
        )
    } else {
        crate::driver::ReattachReplayRouter::default()
    };
    let mut boot_deferred_drain_pending =
        is_reattached && reattach_router.is_replaying(last_seen_frame_seq);
    emit_shim_frame_boundary(&evt_tx, boot_seq).await;
    let mut pending_frame_boundary: Option<u64> = None;

    // R15-01 / R16-01 / R17-01 / R20-01: If we cold-reattached to an idle shim while an
    // already-dispatched follow-up turn is ready AT `boot_seq` (`dispatched_after_seq <= boot_seq`),
    // resume tracking it WITHOUT writing to stdin; otherwise once buffered replay is complete,
    // dispatch the highest-priority persisted deferred prompt.
    if is_reattached
        && !reattached_turn_in_flight
        && active_turn_id.is_none()
        && pending_perms.is_empty()
    {
        if let Some(already) = reattach_router.pop_ready_at_boot(boot_seq) {
            reattached_turn_in_flight = true;
            active_turn_id = Some(already.turn_id.clone());
            active_prompt_rpc_key = rpc_registry.prompt_rpc_for_turn(&already.turn_id);
            active_turn_message_ids = already.message_ids;
            seg_state = AcpStreamSegmentState {
                turn_tag: already.turn_id.clone(),
                step_seq: historical_turn_steps
                    .get(&already.turn_id)
                    .copied()
                    .unwrap_or(0),
                ..AcpStreamSegmentState::default()
            };
            hydrate_acp_turn_open_segments(
                &mut seg_state,
                &already.turn_id,
                boot_seq,
                &mut historical_open_segments,
            );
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
                .or_else(|| pending_prompts.pop_front())
        {
            let mut effective_prompt = if inject_handoff_on_next_prompt {
                inject_handoff_on_next_prompt = false;
                prepend_handoff_context(pending_handoff_context.take(), &next_q.prompt)
            } else {
                next_q.prompt
            };
            if let Some(sys) = pending_system_prompt.take() {
                effective_prompt = format!("[System Instructions]\n{sys}\n\n{effective_prompt}");
            }
            active_turn_message_ids = next_q.message_ids.clone();
            last_dispatched_prompt = Some(QueuedDriverPrompt {
                turn_id: next_q.turn_id.clone(),
                prompt: effective_prompt.clone(),
                message_ids: next_q.message_ids.clone(),
                message_id: next_q.message_id.clone(),
            });
            let mut attempted_rpc_id: Option<i64> = None;
            if let Err(err) = dispatch_acp_prompt_inner(
                &shim,
                &session_id,
                cfg.attachments_dir.as_deref(),
                prompt_media_caps,
                &mut next_rpc_id,
                &mut rpc_registry,
                &mut active_turn_id,
                &mut active_prompt_rpc_key,
                &mut seg_state,
                &evt_tx,
                next_q.turn_id.clone(),
                effective_prompt.clone(),
                next_q.message_id.clone(),
                Some(next_q.message_id.clone()),
                None,
                None,
                Some(&mut attempted_rpc_id),
            )
            .await
            {
                let dropped = std::mem::take(&mut active_turn_message_ids);
                last_dispatched_prompt = None;
                if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                    uncertain_prompts.push(crate::driver::UncertainPromptDispatch {
                        turn_id: next_q.turn_id,
                        message_id: next_q.message_id,
                        message_ids: next_q.message_ids,
                        prompt: effective_prompt,
                        rpc_key: attempted_rpc_id.map(|id| RpcId::Num(id).as_key()),
                        rpc_u64: None,
                        is_mid_turn_inject: false,
                        codex_next_had_plan_collab: false,
                    });
                } else {
                    emit_prompt_delivery(
                        &evt_tx,
                        &next_q.turn_id,
                        &dropped,
                        AgentMessageDeliveryStatus::Dropped,
                        None,
                    )
                    .await;
                    if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                        emit_dropped_queued_prompts(&evt_tx, None, &mut pending_human_steers).await;
                        emit_dropped_queued_prompts(
                            &evt_tx,
                            pending_interrupt_replacement.take(),
                            &mut pending_prompts,
                        )
                        .await;
                        finalize_stream_segments(&mut seg_state, &evt_tx).await;
                        let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                        return;
                    }
                }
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

    if let Some(ref tx) = ready_tx {
        let _ = tx.send(crate::driver::DriverReadiness::Ready);
    }

    loop {
        if let Some(seq) = pending_frame_boundary.take()
            && pending_attribution_frames
                .oldest_seq()
                .is_none_or(|min_seq| seq < min_seq)
            && crate::driver::can_flush_frame_boundary(seq, &failed_control_settlements)
        {
            cfg.shim_seq_tracker.fetch_max(seq, Ordering::Relaxed);
            emit_shim_frame_boundary(&evt_tx, seq).await;
        }
        if !reattach_router.is_replaying(last_seen_frame_seq) {
            if reattach_control_reconcile.is_due() && ready_replay_frames.is_empty() {
                if is_offline_replay {
                    reattach_control_reconcile.completed = true;
                } else {
                    let outcome = crate::driver::reconcile_reattach_control_ops(
                        &shim,
                        &evt_tx,
                        &mut rpc_registry,
                        &mut failed_control_settlements,
                        pending_frame_boundary,
                        |tf, tv| match tf {
                            "mode" => serde_json::from_str::<SessionMode>(tv).ok().inspect(|md| {
                                mode = md.clone();
                            }),
                            "model" if !tv.is_empty() => {
                                current_model = Some(tv.to_string());
                                None
                            }
                            "effort" => {
                                if let Ok(eff) = serde_json::from_str::<ReasoningEffort>(tv) {
                                    active_effort = Some(eff);
                                }
                                None
                            }
                            _ => None,
                        },
                    )
                    .await;
                    reattach_control_reconcile.record_outcome(outcome);
                }
            }
            if suspended_live_turn.is_some()
                && (active_turn_id.is_none() || active_turn_is_historical_recovery)
            {
                if active_turn_is_historical_recovery {
                    if let Some(prev_tid) = active_turn_id.as_ref() {
                        historical_turn_steps.insert(prev_tid.clone(), seg_state.step_seq);
                    }
                    finalize_stream_segments(&mut seg_state, &evt_tx).await;
                }
                if let Some(suspended) = suspended_live_turn.take() {
                    active_turn_is_historical_recovery = false;
                    reattached_turn_in_flight = suspended.reattached_turn_in_flight;
                    active_prompt_rpc_key = suspended.active_prompt_rpc_key;
                    active_turn_id = Some(suspended.turn_id.clone());
                    active_turn_message_ids = suspended.message_ids;
                    seg_state = suspended.seg_state;
                    emit_turn_activated(&evt_tx, &suspended.turn_id, None).await;
                }
            }
            if boot_deferred_drain_pending {
                boot_deferred_drain_pending = false;
                if active_turn_id.is_none()
                    && !reattached_turn_in_flight
                    && pending_perms.is_empty()
                    && !reattach_router.has_pending_turns()
                    && let Some(next_q) = pending_interrupt_replacement
                        .take()
                        .or_else(|| pending_human_steers.pop_front())
                        .or_else(|| pending_prompts.pop_front())
                {
                    let mut effective_prompt = if inject_handoff_on_next_prompt {
                        inject_handoff_on_next_prompt = false;
                        prepend_handoff_context(pending_handoff_context.take(), &next_q.prompt)
                    } else {
                        next_q.prompt
                    };
                    if let Some(sys) = pending_system_prompt.take() {
                        effective_prompt =
                            format!("[System Instructions]\n{sys}\n\n{effective_prompt}");
                    }
                    active_turn_message_ids = next_q.message_ids.clone();
                    last_dispatched_prompt = Some(QueuedDriverPrompt {
                        turn_id: next_q.turn_id.clone(),
                        prompt: effective_prompt.clone(),
                        message_ids: next_q.message_ids,
                        message_id: next_q.message_id.clone(),
                    });
                    if dispatch_acp_prompt(
                        &shim,
                        &session_id,
                        cfg.attachments_dir.as_deref(),
                        prompt_media_caps,
                        &mut next_rpc_id,
                        &mut rpc_registry,
                        &mut active_turn_id,
                        &mut active_prompt_rpc_key,
                        &mut seg_state,
                        &evt_tx,
                        next_q.turn_id.clone(),
                        effective_prompt,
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
                            &mut pending_prompts,
                        )
                        .await;
                        finalize_stream_segments(&mut seg_state, &evt_tx).await;
                        let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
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
        let reattach_ready_before_rx = if ready_replay_frames.is_empty() {
            match reattach_merger.should_pop_before_rx() {
                Ok(b) => b,
                Err(err) => {
                    tracing::warn!(
                        agent_id = %cfg.agent_id,
                        error = %err,
                        "ACP ReattachJournalRingMerger failed (fail-closed)"
                    );
                    pending_attribution_frames.clear();
                    ready_replay_frames.clear();
                    reattach_merger.clear();
                    crate::driver::emit_reattach_merge_failure(
                        &evt_tx,
                        &err,
                        &cfg.persisted_reattach_state.shim_generation_id,
                        shim.shim_instance_id(),
                        last_seen_frame_seq.saturating_add(1),
                    )
                    .await;
                    let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                    break;
                }
            }
        } else {
            false
        };
        tokio::select! {
            _ = async {
                if let Some(dl) = reattach_control_reconcile.retry_deadline() {
                    tokio::time::sleep_until(dl).await;
                } else {
                    std::future::pending::<()>().await;
                }
            }, if reattach_control_reconcile.retry_deadline().is_some() => {}
            Some(reply_line) = acp_cb_reply_rx.recv() => {
                if shim.write_stdin_line(reply_line).await.is_err() {
                    finalize_stream_segments(&mut seg_state, &evt_tx).await;
                    let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                    break;
                }
            }
            _ = tokio::time::sleep(Duration::from_millis(250)), if active_turn_id.is_none()
                && active_prompt_rpc_key.is_none()
                && ready_replay_frames.is_empty()
                && uncertain_prompts.has_new_turn()
                && (!pending_human_steers.is_empty()
                    || !pending_prompts.is_empty()
                    || pending_interrupt_replacement.is_some()
                    || !pending_attribution_frames.is_empty()) =>
            {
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
                                cancelling_active_turn = false;
                                cancel_deadline = None;
                                active_turn_id = Some(u.turn_id.clone());
                                reattached_turn_in_flight = u.rpc_key.is_none();
                                active_prompt_rpc_key = u.rpc_key;
                                active_turn_message_ids = u.message_ids.clone();
                                last_dispatched_prompt = Some(QueuedDriverPrompt {
                                    turn_id: u.turn_id.clone(),
                                    prompt: u.prompt,
                                    message_ids: u.message_ids,
                                    message_id: u.message_id.clone(),
                                });
                                let cur_seq = seg_state.current_frame_seq;
                                seg_state = AcpStreamSegmentState {
                                    turn_tag: u.turn_id.clone(),
                                    current_frame_seq: cur_seq,
                                    ..AcpStreamSegmentState::default()
                                };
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
                            if let Err(err) = pending_attribution_frames
                                .drain_into_replay(&mut ready_replay_frames, None)
                            {
                                tracing::warn!(
                                    agent_id = %cfg.agent_id,
                                    error = %err,
                                    "ACP PendingAttributionBuffer spill handoff failed (fail-closed)"
                                );
                                pending_attribution_frames.clear();
                                ready_replay_frames.clear();
                                let _ = evt_tx
                                    .send(DriverEvent::Notice {
                                        level: "error".into(),
                                        message: format!(
                                            "Pending attribution spill handoff failed (fail-closed): {err}"
                                        ),
                                    })
                                    .await;
                                let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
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
                        cancelling_active_turn = false;
                        cancel_deadline = None;
                        active_turn_id = Some(u.turn_id.clone());
                        reattached_turn_in_flight = u.rpc_key.is_none();
                                    active_prompt_rpc_key = u.rpc_key;
                        active_turn_message_ids = u.message_ids.clone();
                        last_dispatched_prompt = Some(QueuedDriverPrompt {
                            turn_id: u.turn_id.clone(),
                            prompt: u.prompt,
                            message_ids: u.message_ids,
                            message_id: u.message_id.clone(),
                        });
                        let cur_seq = seg_state.current_frame_seq;
                        seg_state = AcpStreamSegmentState {
                            turn_tag: u.turn_id.clone(),
                            current_frame_seq: cur_seq,
                            ..AcpStreamSegmentState::default()
                        };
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
                            .or_else(|| pending_prompts.pop_front())
                        {
                            active_turn_message_ids = next_q.message_ids.clone();
                            last_dispatched_prompt = Some(next_q.clone());
                            let mut attempted_rpc_id: Option<i64> = None;
                            if let Err(err) = dispatch_acp_prompt_inner(
                                &shim,
                                &session_id,
                                cfg.attachments_dir.as_deref(),
                                prompt_media_caps,
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut active_turn_id,
                                &mut active_prompt_rpc_key,
                                &mut seg_state,
                                &evt_tx,
                                next_q.turn_id.clone(),
                                next_q.prompt.clone(),
                                next_q.message_id.clone(),
                                Some(next_q.message_id.clone()),
                                None,
                                None,
                                Some(&mut attempted_rpc_id),
                            )
                            .await
                            {
                                let dropped = std::mem::take(&mut active_turn_message_ids);
                                last_dispatched_prompt = None;
                                if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                                    uncertain_prompts.push(crate::driver::UncertainPromptDispatch {
                                        turn_id: next_q.turn_id,
                                        message_id: next_q.message_id,
                                        message_ids: next_q.message_ids,
                                        prompt: next_q.prompt,
                                        rpc_key: attempted_rpc_id.map(|id| RpcId::Num(id).as_key()),
                                        rpc_u64: None,
                                        is_mid_turn_inject: false,
                                        codex_next_had_plan_collab: false,
                                    });
                                } else {
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &next_q.turn_id,
                                        &dropped,
                                        AgentMessageDeliveryStatus::Dropped,
                                        None,
                                    )
                                    .await;
                                    if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            None,
                                            &mut pending_human_steers,
                                        )
                                        .await;
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            pending_interrupt_replacement.take(),
                                            &mut pending_prompts,
                                        )
                                        .await;
                                        finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                        let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                        break;
                                    }
                                }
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
                        prompt,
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
                        if is_dup {
                            if let Some(ref receipt) = delivery_receipt {
                                receipt.acknowledge_without_activating(message_id.clone());
                            }
                            continue;
                        }
                        let mut has_active_turn =
                            active_prompt_rpc_key.is_some() || active_turn_id.is_some();
                        // R24-01: When an earlier timed-out prompt D is still unresolved in
                        // `uncertain_prompts`, a DIFFERENT prompt E MUST NEVER dispatch on the
                        // idle path or steal `active_turn_id`! Check D's authoritative shim write
                        // ledger: purge `Failed`, promote `Delivered` (once pre-D frames drained)
                        // and queue E behind D, or keep `InFlight` and queue E strictly behind D.
                        if !has_active_turn
                            && uncertain_prompts.has_new_turn()
                            && !uncertain_prompts.contains_message_id(message_id.as_deref())
                        {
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
                                    cancelling_active_turn = false;
                                    cancel_deadline = None;
                                    active_turn_id = Some(u.turn_id.clone());
                                    reattached_turn_in_flight = u.rpc_key.is_none();
                                    active_prompt_rpc_key = u.rpc_key;
                                    active_turn_message_ids = u.message_ids.clone();
                                    last_dispatched_prompt = Some(QueuedDriverPrompt {
                                        turn_id: u.turn_id.clone(),
                                        prompt: u.prompt,
                                        message_ids: u.message_ids,
                                        message_id: u.message_id.clone(),
                                    });
                                    let cur_seq = seg_state.current_frame_seq;
                                    seg_state = AcpStreamSegmentState {
                                        turn_tag: u.turn_id.clone(),
                                        current_frame_seq: cur_seq,
                                        ..AcpStreamSegmentState::default()
                                    };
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
                                    has_active_turn = true;
                                }
                                crate::driver::UncertainPreSendResolution::StillInFlightQueueBehind {
                                    blocking_turn_id,
                                } => {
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
                                        Some(blocking_turn_id),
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
                                            pending_prompts.push_back(queued);
                                        }
                                    }
                                    continue;
                                }
                            }
                        }
                        // R12-01 / R22-01: ONLY acknowledge & emit `TurnActivated` AFTER the prompt
                        // is confirmed written to the peer (for immediate dispatch) or durably
                        // parked in an in-memory driver queue (for busy Queue / degraded Steer /
                        // gate-held / Interrupt replacement awaiting cancel). Never acknowledge
                        // immediate dispatch before `write_prompt_to_shim` confirms `child_stdin`!
                        let will_dispatch_immediately = !has_active_turn
                            && (pending_perms.is_empty()
                                || matches!(behavior, ActiveTurnBehavior::Interrupt));
                        if !will_dispatch_immediately {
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
                                receipt.acknowledge_deferred_in_queue(
                                    message_id.clone(),
                                    priority,
                                );
                            }
                        }
                        if has_active_turn || !pending_perms.is_empty() {
                            let blocking_tid = active_turn_id.clone();
                            if matches!(behavior, ActiveTurnBehavior::Interrupt) {
                                pending_perm_order.clear();
                                finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                for (_, p) in pending_perms.drain() {
                                    let resp = json!({
                                        "jsonrpc": "2.0",
                                        "id": p.rpc_id,
                                        "result": {
                                            "outcome": { "outcome": "cancelled" }
                                        }
                                    })
                                    .to_string();
                                    let _ = shim.write_stdin_line(resp).await;
                                }
                                if !has_active_turn {
                                    // Orphaned pending permission with no active turn: fall
                                    // through to dispatch the replacement turn directly.
                                } else {
                                    cancelling_active_turn = true;
                                    cancel_deadline = Some(
                                        tokio::time::Instant::now() + Duration::from_secs(10),
                                    );
                                    let cancel = json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/cancel",
                                        "params": { "sessionId": session_id }
                                    })
                                    .to_string();
                                    if shim.write_stdin_line(cancel).await.is_err() {
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            None,
                                            &mut pending_human_steers,
                                        )
                                        .await;
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            pending_interrupt_replacement.take(),
                                            &mut pending_prompts,
                                        )
                                        .await;
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &turn_id,
                                            &message_ids,
                                            AgentMessageDeliveryStatus::Dropped,
                                            None,
                                        )
                                        .await;
                                        if let Some(ref tid) = active_turn_id {
                                            let active_ids =
                                                std::mem::take(&mut active_turn_message_ids);
                                            emit_prompt_delivery(
                                                &evt_tx,
                                                tid,
                                                &active_ids,
                                                AgentMessageDeliveryStatus::Dropped,
                                                None,
                                            )
                                            .await;
                                        }
                                        finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                        let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                        break;
                                    }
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
                            } else {
                                // Generic ACP servers lack native non-destructive mid-turn steer,
                                // and `session/cancel` is a destructive force-cancellation that can
                                // kill running tools/subagents/background tasks. Degrade `Steer`
                                // safely to non-destructive queueing (human steers drain ahead of
                                // queued agent notifications once the active turn settles).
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
                                if origin == PromptOrigin::Human
                                    && matches!(behavior, ActiveTurnBehavior::Steer)
                                {
                                    pending_human_steers.push_back(queued);
                                } else {
                                    pending_prompts.push_back(queued);
                                }
                                continue;
                            }
                        }

                        cancelling_active_turn = false;
                        cancel_deadline = None;
                        let mut effective_prompt = if inject_handoff_on_next_prompt {
                            inject_handoff_on_next_prompt = false;
                            prepend_handoff_context(pending_handoff_context.take(), &prompt)
                        } else {
                            prompt
                        };
                        if let Some(sys) = pending_system_prompt.take() {
                            effective_prompt = format!("[System Instructions]\n{sys}\n\n{effective_prompt}");
                        }
                        let reused_rpc_id = message_id
                            .as_deref()
                            .and_then(|mid| uncertain_prompts.take_by_message_id(mid))
                            .and_then(|u| u.rpc_u64)
                            .and_then(|n| i64::try_from(n).ok());
                        let mut attempted_rpc_id: Option<i64> = None;
                        active_turn_message_ids = message_ids.clone();
                        last_dispatched_prompt = Some(QueuedDriverPrompt {
                            turn_id: turn_id.clone(),
                            prompt: effective_prompt.clone(),
                            message_ids,
                            message_id: message_id.clone(),
                        });
                        if let Err(err) = dispatch_acp_prompt_inner(
                            &shim,
                            &session_id,
                            cfg.attachments_dir.as_deref(),
                            prompt_media_caps,
                            &mut next_rpc_id,
                            &mut rpc_registry,
                            &mut active_turn_id,
                            &mut active_prompt_rpc_key,
                            &mut seg_state,
                            &evt_tx,
                            turn_id.clone(),
                            effective_prompt.clone(),
                            message_id.clone(),
                            None,
                            delivery_receipt.as_ref(),
                            reused_rpc_id,
                            Some(&mut attempted_rpc_id),
                        )
                        .await
                        {
                            let dropped = std::mem::take(&mut active_turn_message_ids);
                            last_dispatched_prompt = None;
                            if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                                uncertain_prompts.record(crate::driver::UncertainPromptDispatch {
                                    turn_id: turn_id.clone(),
                                    message_id: message_id.clone(),
                                    prompt: effective_prompt,
                                    message_ids: dropped.clone(),
                                    rpc_key: attempted_rpc_id.map(|id| RpcId::Num(id).as_key()),
                                    rpc_u64: attempted_rpc_id
                                        .and_then(|id| u64::try_from(id).ok()),
                                    is_mid_turn_inject: false,
                                    codex_next_had_plan_collab: false,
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
                                    &mut pending_prompts,
                                )
                                .await;
                                finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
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
                            &mut pending_prompts,
                        )
                        .await;
                        pending_perm_order.clear();
                        finalize_stream_segments(&mut seg_state, &evt_tx).await;
                        let had_active =
                            active_prompt_rpc_key.is_some() || active_turn_id.is_some();
                        cancelling_active_turn = had_active;
                        if had_active {
                            cancel_deadline =
                                Some(tokio::time::Instant::now() + Duration::from_secs(10));
                        }
                        for (_, p) in pending_perms.drain() {
                            let resp = json!({
                                "jsonrpc": "2.0",
                                "id": p.rpc_id,
                                "result": {
                                    "outcome": { "outcome": "cancelled" }
                                }
                            })
                            .to_string();
                            let _ = shim.write_stdin_line(resp).await;
                        }
                        let cancel = json!({
                            "jsonrpc": "2.0",
                            "method": "session/cancel",
                            "params": { "sessionId": session_id }
                        })
                        .to_string();
                        if shim.write_stdin_line(cancel).await.is_err() {
                            if let Some(ref tid) = active_turn_id {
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
                            finalize_stream_segments(&mut seg_state, &evt_tx).await;
                            let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                            break;
                        }
                    }
                    DriverCommand::InterruptAndDrainQueue => {
                        pending_perm_order.clear();
                        finalize_stream_segments(&mut seg_state, &evt_tx).await;
                        for (_, p) in pending_perms.drain() {
                            let resp = json!({
                                "jsonrpc": "2.0",
                                "id": p.rpc_id,
                                "result": {
                                    "outcome": { "outcome": "cancelled" }
                                }
                            })
                            .to_string();
                            let _ = shim.write_stdin_line(resp).await;
                        }
                        let had_active =
                            active_prompt_rpc_key.is_some() || active_turn_id.is_some();
                        if had_active {
                            cancelling_active_turn = true;
                            cancel_deadline =
                                Some(tokio::time::Instant::now() + Duration::from_secs(10));
                            let cancel = json!({
                                "jsonrpc": "2.0",
                                "method": "session/cancel",
                                "params": { "sessionId": session_id }
                            })
                            .to_string();
                            if shim.write_stdin_line(cancel).await.is_err() {
                                emit_dropped_queued_prompts(
                                    &evt_tx,
                                    None,
                                    &mut pending_human_steers,
                                )
                                .await;
                                emit_dropped_queued_prompts(
                                    &evt_tx,
                                    pending_interrupt_replacement.take(),
                                    &mut pending_prompts,
                                )
                                .await;
                                if let Some(ref tid) = active_turn_id {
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
                                finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                break;
                            }
                        } else if let Some(next_q) = pending_interrupt_replacement
                            .take()
                            .or_else(|| pending_human_steers.pop_front())
                            .or_else(|| pending_prompts.pop_front())
                        {
                            let mut effective_prompt = if inject_handoff_on_next_prompt {
                                inject_handoff_on_next_prompt = false;
                                prepend_handoff_context(
                                    pending_handoff_context.take(),
                                    &next_q.prompt,
                                )
                            } else {
                                next_q.prompt
                            };
                            if let Some(sys) = pending_system_prompt.take() {
                                effective_prompt = format!(
                                    "[System Instructions]\n{sys}\n\n{effective_prompt}"
                                );
                            }
                            active_turn_message_ids = next_q.message_ids.clone();
                            last_dispatched_prompt = Some(QueuedDriverPrompt {
                                turn_id: next_q.turn_id.clone(),
                                prompt: effective_prompt.clone(),
                                message_ids: next_q.message_ids,
                                message_id: next_q.message_id.clone(),
                            });
                            if dispatch_acp_prompt(
                                &shim,
                                &session_id,
                                cfg.attachments_dir.as_deref(),
                                prompt_media_caps,
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut active_turn_id,
                                &mut active_prompt_rpc_key,
                                &mut seg_state,
                                &evt_tx,
                                next_q.turn_id.clone(),
                                effective_prompt,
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
                                    &mut pending_prompts,
                                )
                                .await;
                                finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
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
                    DriverCommand::SetMode { mode: new_mode, ack } => {
                        if ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
                            start_generic_acp_runtime_settings(
                                &shim,
                                &evt_tx,
                                &session_id,
                                &available_modes,
                                &config_options,
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut mode,
                                &mut current_model,
                                &mut active_effort,
                                &mut pending_control_batches,
                                Some(new_mode),
                                None,
                                None,
                                ack,
                            )
                            .await;
                        }
                    }
                    DriverCommand::SetConfig {
                        model,
                        effort,
                        fast_mode: _,
                        ack,
                    } => {
                        if ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
                            start_generic_acp_runtime_settings(
                                &shim,
                                &evt_tx,
                                &session_id,
                                &available_modes,
                                &config_options,
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut mode,
                                &mut current_model,
                                &mut active_effort,
                                &mut pending_control_batches,
                                None,
                                model,
                                effort,
                                ack,
                            )
                            .await;
                        }
                    }
                    DriverCommand::UpdateSettings {
                        mode: new_mode,
                        model,
                        effort,
                        fast_mode: _,
                        ack,
                    } => {
                        if ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
                            start_generic_acp_runtime_settings(
                                &shim,
                                &evt_tx,
                                &session_id,
                                &available_modes,
                                &config_options,
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut mode,
                                &mut current_model,
                                &mut active_effort,
                                &mut pending_control_batches,
                                new_mode,
                                model,
                                effort,
                                ack,
                            )
                            .await;
                        }
                    }
                    DriverCommand::ResolvePermission {
                        request_id,
                        decision,
                        delivery_receipt,
                    } => {
                        if let Some(p) = pending_perms.remove(&request_id) {
                            let outcome = p.perm_options.outcome_for_decision(decision.as_str());
                            let resp = json!({
                                "jsonrpc": "2.0",
                                "id": p.rpc_id,
                                "result": {
                                    "outcome": outcome
                                }
                            })
                            .to_string();
                            let require_ack = delivery_receipt.is_some();
                            if let Err(err) = crate::driver::write_permission_response_to_shim(
                                &shim,
                                &request_id,
                                decision.as_str(),
                                resp,
                                require_ack,
                            )
                            .await
                            {
                                // R21-02: Restore route & pending gate intact on real pipe write
                                // failure/timeout and return retryable error without terminating an
                                // otherwise alive child process.
                                pending_perms.insert(request_id.clone(), p);
                                if let Some(receipt) = delivery_receipt {
                                    receipt.confirm_err(format!(
                                        "failed to write ACP permission response to child stdin: {err}"
                                    ));
                                }
                            } else {
                                pending_perm_order.retain(|id| id != &request_id);
                                let rpc_id_json = serde_json::to_string(&p.rpc_id)
                                    .unwrap_or_else(|_| "null".to_string());
                                resolved_perms.record(
                                    rpc_id_json,
                                    p.source_shim_seq,
                                    request_id.clone(),
                                );
                                if let Some(receipt) = delivery_receipt {
                                    receipt.confirm_ok();
                                }
                                emit_post_permission_status(
                                    &pending_perms,
                                    &mut pending_perm_order,
                                    &active_turn_id,
                                    &evt_tx,
                                )
                                .await;
                            }
                        } else if let Some(receipt) = delivery_receipt {
                            receipt.confirm_err(format!(
                                "permission request `{request_id}` not found in attached ACP driver"
                            ));
                        }
                    }
                    DriverCommand::ResolvePlanApproval {
                        request_id,
                        action,
                        edited_plan_markdown,
                        feedback: _,
                        target_mode,
                        delivery_receipt,
                    } => {
                        let perm = pending_perms.remove(&request_id);
                        if perm.is_some() {
                            pending_perm_order.retain(|id| id != &request_id);
                        }
                        // ACP permission responses do not carry native inline edited plan bodies.
                        // When the user edited the plan on `ApproveAndBuild`, cancel/decline the
                        // stale unedited plan gate so the daemon starts one clean build turn with
                        // the approved edited plan text after mode switch completes.
                        let has_edits = edited_plan_markdown
                            .as_deref()
                            .is_some_and(|s| !s.trim().is_empty());
                        let compute_outcome = |p: &PendingAcpPerm| -> Value {
                            match action {
                                orbit_protocol::PlanApprovalAction::ApproveAndBuild
                                    if !has_edits =>
                                {
                                    p.perm_options.outcome_for_decision("allow")
                                }
                                _ => p.perm_options.deny_outcome(),
                            }
                        };

                        if matches!(action, orbit_protocol::PlanApprovalAction::ApproveAndBuild) {
                            if let Some(wire_mode) = crate::resolve_acp_transition_wire_mode_id(
                                &SessionMode::Plan,
                                &target_mode,
                                &available_modes,
                            ) {
                                let rpc_key = match send_runtime_acp_control_rpc(
                                    &shim,
                                    &mut next_rpc_id,
                                    &mut rpc_registry,
                                    "session/set_mode",
                                    json!({
                                        "sessionId": session_id,
                                        "modeId": wire_mode
                                    }),
                                )
                                .await
                                {
                                    Ok(key) => key,
                                    Err(err) => {
                                        if let Some(p) = perm {
                                            pending_perms.insert(request_id.clone(), p);
                                            pending_perm_order.push_back(request_id);
                                        }
                                        let msg = format!(
                                            "Failed to send ACP plan-approval session/set_mode: {err}"
                                        );
                                        let _ = evt_tx
                                            .send(DriverEvent::Notice {
                                                level: "warning".into(),
                                                message: msg.clone(),
                                            })
                                            .await;
                                        if let Some(r) = delivery_receipt {
                                            r.confirm_err(msg);
                                        }
                                        continue;
                                    }
                                };
                                let deferred_perm = perm.map(|p| {
                                    let outcome = compute_outcome(&p);
                                    (p, outcome)
                                });
                                pending_plan_mode_switches.insert(
                                    rpc_key,
                                    PendingAcpPlanModeSwitch {
                                        request_id,
                                        target_mode,
                                        previous_mode: mode.clone(),
                                        deferred_perm,
                                        delivery_receipt,
                                    },
                                );
                                continue;
                            } else if !available_modes.is_empty() {
                                if let Some(p) = perm {
                                    pending_perms.insert(request_id.clone(), p);
                                    pending_perm_order.push_back(request_id);
                                }
                                let msg = format!(
                                    "ACP peer does not advertise a compatible native mode to exit Plan into `{target_mode:?}`; keeping plan approval pending"
                                );
                                let _ = evt_tx
                                    .send(DriverEvent::Notice {
                                        level: "warning".into(),
                                        message: msg.clone(),
                                    })
                                    .await;
                                if let Some(r) = delivery_receipt {
                                    r.confirm_err(msg);
                                }
                                continue;
                            }
                            mode = target_mode;
                        }

                        if let Some(p) = perm {
                            let outcome = compute_outcome(&p);
                            let resp = json!({
                                "jsonrpc": "2.0",
                                "id": p.rpc_id,
                                "result": {
                                    "outcome": outcome
                                }
                            })
                            .to_string();
                            if shim.write_stdin_line(resp).await.is_err() {
                                if let Some(r) = delivery_receipt {
                                    r.confirm_err("ACP shim stdin closed while sending plan approval");
                                }
                                finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                break;
                            }
                            if let Some(r) = delivery_receipt {
                                r.confirm_ok();
                            }
                            emit_post_permission_status(
                                &pending_perms,
                                &mut pending_perm_order,
                                &active_turn_id,
                                &evt_tx,
                            )
                            .await;
                        } else if let Some(r) = delivery_receipt {
                            r.confirm_ok();
                        }
                    }
                    DriverCommand::AnswerQuestion { request_id, answers } => {
                        if let Some(p) = pending_perms.remove(&request_id)
                            && p.is_question
                        {
                            pending_perm_order.retain(|id| id != &request_id);
                            let mut answers_map = serde_json::Map::new();
                            for (idx, q) in p.raw_questions.iter().enumerate() {
                                let joined = answers
                                    .get(idx)
                                    .map(|v| v.join(", "))
                                    .unwrap_or_default();
                                answers_map.insert(q.question.clone(), Value::String(joined));
                            }
                            let resp = json!({
                                "jsonrpc": "2.0",
                                "id": p.rpc_id,
                                "result": {
                                    "outcome": {
                                        "outcome": "selected",
                                        "optionId": p.perm_options.question_option_id(),
                                        "updatedInput": { "answers": answers_map }
                                    }
                                }
                            })
                            .to_string();
                            if shim.write_stdin_line(resp).await.is_err() {
                                finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                break;
                            }
                            emit_post_permission_status(
                                &pending_perms,
                                &mut pending_perm_order,
                                &active_turn_id,
                                &evt_tx,
                            )
                            .await;
                        }
                    }
                    DriverCommand::ConfirmUncertainPrompt {
                        turn_id,
                        message_id,
                        dispatched_after_seq,
                        receipt,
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
                                    let target_tid = active_turn_id.clone().unwrap_or(u.turn_id);
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &target_tid,
                                        &u.message_ids,
                                        AgentMessageDeliveryStatus::Dispatched,
                                        None,
                                    )
                                    .await;
                                } else {
                                    cancelling_active_turn = false;
                                    cancel_deadline = None;
                                    active_turn_id = Some(u.turn_id.clone());
                                    reattached_turn_in_flight = u.rpc_key.is_none();
                                    active_prompt_rpc_key = u.rpc_key;
                                    active_turn_message_ids = u.message_ids.clone();
                                    last_dispatched_prompt = Some(QueuedDriverPrompt {
                                        turn_id: u.turn_id.clone(),
                                        prompt: u.prompt,
                                        message_ids: u.message_ids,
                                        message_id: u.message_id.clone(),
                                    });
                                    let cur_seq = seg_state.current_frame_seq;
                                    seg_state = AcpStreamSegmentState {
                                        turn_tag: u.turn_id.clone(),
                                        current_frame_seq: cur_seq,
                                        ..AcpStreamSegmentState::default()
                                    };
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
                                if let Err(err) = pending_attribution_frames
                                    .drain_into_replay(&mut ready_replay_frames, None)
                                {
                                    tracing::warn!(
                                        agent_id = %cfg.agent_id,
                                        error = %err,
                                        "ACP PendingAttributionBuffer confirm spill handoff failed (fail-closed)"
                                    );
                                    pending_attribution_frames.clear();
                                    ready_replay_frames.clear();
                                    if let Some(r) = receipt {
                                        r.resolve(false);
                                    }
                                    let _ = evt_tx
                                        .send(DriverEvent::Notice {
                                            level: "error".into(),
                                            message: format!(
                                                "Pending attribution spill handoff failed (fail-closed): {err}"
                                            ),
                                        })
                                        .await;
                                    let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                    break;
                                }
                            }
                            crate::driver::ConfirmUncertainOutcome::DeferUntilAfterSeq(_) => {
                                // R25-02 / R26-03: Pre-D frames `<= dispatched_after_seq` have not
                                // yet been consumed; keep `active_turn_id` on prior turn A and
                                // replay buffered frames in strict FIFO order so frames `<= dseq`
                                // go to A and frames `> dseq` promote D!
                                if let Err(err) = pending_attribution_frames
                                    .drain_into_replay(&mut ready_replay_frames, None)
                                {
                                    tracing::warn!(
                                        agent_id = %cfg.agent_id,
                                        error = %err,
                                        "ACP PendingAttributionBuffer deferred spill handoff failed (fail-closed)"
                                    );
                                    pending_attribution_frames.clear();
                                    ready_replay_frames.clear();
                                    if let Some(r) = receipt {
                                        r.resolve(false);
                                    }
                                    let _ = evt_tx
                                        .send(DriverEvent::Notice {
                                            level: "error".into(),
                                            message: format!(
                                                "Pending attribution spill handoff failed (fail-closed): {err}"
                                            ),
                                        })
                                        .await;
                                    let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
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
                let maybe_frame = if !ready_replay_frames.is_empty() {
                    match ready_replay_frames.pop_next() {
                        Ok(crate::driver::ReplayPopOutcome::Frame(replayed)) => Some(replayed),
                        // R27-02: Local replay exhaustion MUST return to `select!` awaiting live
                        // `shim.rx.recv()`, NEVER fall into the transport-disconnect branch!
                        Ok(crate::driver::ReplayPopOutcome::Exhausted) => continue,
                        Err(err) => {
                            tracing::warn!(
                                agent_id = %cfg.agent_id,
                                error = %err,
                                "ACP ReplaySpillQueue read failed (fail-closed)"
                            );
                            pending_attribution_frames.clear();
                            ready_replay_frames.clear();
                            reattach_merger.clear();
                            let _ = evt_tx
                                .send(DriverEvent::Notice {
                                    level: "error".into(),
                                    message: format!(
                                        "Pending attribution replay read failed (fail-closed): {err}"
                                    ),
                                })
                                .await;
                            let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                            break;
                        }
                    }
                } else if reattach_ready_before_rx {
                    match reattach_merger.pop_ready_before_rx() {
                        Ok(Some(crate::driver::RingFrameAction::Emit(replayed))) => Some(replayed),
                        Ok(Some(crate::driver::RingFrameAction::SkipDuplicate)) | Ok(None) => {
                            continue;
                        }
                        Err(err) => {
                            tracing::warn!(
                                agent_id = %cfg.agent_id,
                                error = %err,
                                "ACP ReattachJournalRingMerger local replay failed (fail-closed)"
                            );
                            pending_attribution_frames.clear();
                            ready_replay_frames.clear();
                            reattach_merger.clear();
                            crate::driver::emit_reattach_merge_failure(
                                &evt_tx,
                                &err,
                                &cfg.persisted_reattach_state.shim_generation_id,
                                shim.shim_instance_id(),
                                last_seen_frame_seq.saturating_add(1),
                            )
                            .await;
                            let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                            break;
                        }
                    }
                } else if let Some(raw_frame) = maybe_frame {
                    match reattach_merger.accept_ring_frame(raw_frame) {
                        Ok(crate::driver::RingFrameAction::Emit(f)) => Some(f),
                        Ok(crate::driver::RingFrameAction::SkipDuplicate) => continue,
                        Err(err) => {
                            tracing::warn!(
                                agent_id = %cfg.agent_id,
                                error = %err,
                                "ACP ReattachJournalRingMerger ring conflict detected (fail-closed)"
                            );
                            pending_attribution_frames.clear();
                            ready_replay_frames.clear();
                            reattach_merger.clear();
                            crate::driver::emit_reattach_merge_failure(
                                &evt_tx,
                                &err,
                                &cfg.persisted_reattach_state.shim_generation_id,
                                shim.shim_instance_id(),
                                last_seen_frame_seq.saturating_add(1),
                            )
                            .await;
                            let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                            break;
                        }
                    }
                } else {
                    match reattach_merger.on_rx_eof() {
                        Ok(crate::driver::ReplayPopOutcome::Frame(replayed)) => Some(replayed),
                        Ok(crate::driver::ReplayPopOutcome::Exhausted) => None,
                        Err(err) => {
                            tracing::warn!(
                                agent_id = %cfg.agent_id,
                                error = %err,
                                "ACP ReattachJournalRingMerger EOF drain failed (fail-closed)"
                            );
                            pending_attribution_frames.clear();
                            ready_replay_frames.clear();
                            reattach_merger.clear();
                            crate::driver::emit_reattach_merge_failure(
                                &evt_tx,
                                &err,
                                &cfg.persisted_reattach_state.shim_generation_id,
                                shim.shim_instance_id(),
                                last_seen_frame_seq.saturating_add(1),
                            )
                            .await;
                            let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                            break;
                        }
                    }
                };
                let Some(frame) = maybe_frame else {
                    if !pending_attribution_frames.is_empty() {
                        // R27-03: Final non-throttled ledger check before preserving unattributed
                        // frames on transport disconnect (NEVER discard!).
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
                                    cancelling_active_turn = false;
                                    cancel_deadline = None;
                                    active_turn_id = Some(u.turn_id.clone());
                                    reattached_turn_in_flight = u.rpc_key.is_none();
                                    active_prompt_rpc_key = u.rpc_key;
                                    active_turn_message_ids = u.message_ids.clone();
                                    last_dispatched_prompt = Some(QueuedDriverPrompt {
                                        turn_id: u.turn_id.clone(),
                                        prompt: u.prompt,
                                        message_ids: u.message_ids,
                                        message_id: u.message_id.clone(),
                                    });
                                    seg_state = AcpStreamSegmentState {
                                        turn_tag: u.turn_id.clone(),
                                        ..AcpStreamSegmentState::default()
                                    };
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
                    emit_dropped_queued_prompts(&evt_tx, None, &mut pending_human_steers).await;
                    emit_dropped_queued_prompts(
                        &evt_tx,
                        pending_interrupt_replacement.take(),
                        &mut pending_prompts,
                    )
                    .await;
                    if let Some(ref tid) = active_turn_id {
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
                    finalize_stream_segments(&mut seg_state, &evt_tx).await;
                    let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                    break;
                };
                if !pending_attribution_frames.is_empty() {
                    // R26-01 / R26-02 / R26-03 / R27-03: Hold EVERY subsequent frame behind the
                    // pending FIFO barrier while earlier frames await attribution. On `Exited`,
                    // perform a non-throttled final ledger check and preserve (NEVER discard) if
                    // still `Unknown`!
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
                                if let Err(err) = pending_attribution_frames.push_frame(frame) {
                                    tracing::warn!(
                                        agent_id = %cfg.agent_id,
                                        error = %err,
                                        "ACP PendingAttributionBuffer spill failed (fail-closed)"
                                    );
                                    pending_attribution_frames.clear();
                                    ready_replay_frames.clear();
                                    let _ = evt_tx
                                        .send(DriverEvent::Notice {
                                            level: "error".into(),
                                            message: format!(
                                                "Pending attribution spill failed (fail-closed): {err}"
                                            ),
                                        })
                                        .await;
                                    let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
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
                                cancelling_active_turn = false;
                                cancel_deadline = None;
                                active_turn_id = Some(u.turn_id.clone());
                                reattached_turn_in_flight = u.rpc_key.is_none();
                                active_prompt_rpc_key = u.rpc_key;
                                active_turn_message_ids = u.message_ids.clone();
                                last_dispatched_prompt = Some(QueuedDriverPrompt {
                                    turn_id: u.turn_id.clone(),
                                    prompt: u.prompt,
                                    message_ids: u.message_ids,
                                    message_id: u.message_id.clone(),
                                });
                                seg_state = AcpStreamSegmentState {
                                    turn_tag: u.turn_id.clone(),
                                    current_frame_seq: frame.seq(),
                                    ..AcpStreamSegmentState::default()
                                };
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
                            if let Err(err) = pending_attribution_frames
                                .drain_into_replay(&mut ready_replay_frames, Some(frame))
                            {
                                tracing::warn!(
                                    agent_id = %cfg.agent_id,
                                    error = %err,
                                    "ACP PendingAttributionBuffer spill handoff failed (fail-closed)"
                                );
                                pending_attribution_frames.clear();
                                ready_replay_frames.clear();
                                let _ = evt_tx
                                    .send(DriverEvent::Notice {
                                        level: "error".into(),
                                        message: format!(
                                            "Pending attribution spill handoff failed (fail-closed): {err}"
                                        ),
                                    })
                                    .await;
                                let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                break;
                            }
                            continue;
                        }
                    }
                }
                let frame_seq = frame.seq();
                if !matches!(frame, ShimFrame::StdoutLine { .. }) {
                    pending_frame_boundary = frame_seq;
                    seg_state.current_frame_seq = pending_frame_boundary;
                    if let Some(seq) = pending_frame_boundary {
                        last_seen_frame_seq = last_seen_frame_seq.max(seq);
                        crate::driver::emit_shim_frame_begin(&evt_tx, seq).await;
                    }
                }
                match frame {
                    ShimFrame::StdoutLine { line, .. } => {
                        let parsed_pre = serde_json::from_str::<Value>(&line).ok();
                        if active_turn_id.is_none()
                            && active_prompt_rpc_key.is_none()
                            && uncertain_prompts.has_new_turn()
                            && let Some(ref val_pre) = parsed_pre
                        {
                            let has_id_pre = val_pre.get("id").filter(|v| !v.is_null()).is_some();
                            let method_pre = val_pre.get("method").and_then(Value::as_str);
                            let needs_frame_attr = (!has_id_pre
                                && method_pre == Some("session/update")
                                && !cancelling_active_turn
                                && matches!(
                                    val_pre
                                        .pointer("/params/update/sessionUpdate")
                                        .and_then(Value::as_str)
                                        .unwrap_or(""),
                                    "agent_message_chunk"
                                        | "agent_thought_chunk"
                                        | "tool_call"
                                        | "tool_call_update"
                                        | "plan"
                                ))
                                || (has_id_pre
                                    && method_pre == Some("session/request_permission"))
                                || (has_id_pre
                                    && method_pre.is_none()
                                    && (val_pre.pointer("/result/stopReason").is_some()
                                        || val_pre.get("error").is_some())
                                    && serde_json::from_value::<RpcId>(val_pre["id"].clone())
                                        .ok()
                                        .is_none_or(|rid| {
                                            !uncertain_prompts.contains_rpc_key(&rid.as_key())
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
                                                "ACP PendingAttributionBuffer spill failed (fail-closed)"
                                            );
                                            pending_attribution_frames.clear();
                                            ready_replay_frames.clear();
                                            let _ = evt_tx
                                                .send(DriverEvent::Notice {
                                                    level: "error".into(),
                                                    message: format!(
                                                        "Pending attribution spill failed (fail-closed): {err}"
                                                    ),
                                                })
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
                                        cancelling_active_turn = false;
                                        cancel_deadline = None;
                                        active_turn_id = Some(u.turn_id.clone());
                                        reattached_turn_in_flight = u.rpc_key.is_none();
                                        active_prompt_rpc_key = u.rpc_key;
                                        active_turn_message_ids = u.message_ids.clone();
                                        last_dispatched_prompt = Some(QueuedDriverPrompt {
                                            turn_id: u.turn_id.clone(),
                                            prompt: u.prompt,
                                            message_ids: u.message_ids,
                                            message_id: u.message_id.clone(),
                                        });
                                        seg_state = AcpStreamSegmentState {
                                            turn_tag: u.turn_id.clone(),
                                            current_frame_seq: frame_seq,
                                            ..AcpStreamSegmentState::default()
                                        };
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
                        seg_state.current_frame_seq = pending_frame_boundary;
                        if let Some(seq) = pending_frame_boundary {
                            last_seen_frame_seq = last_seen_frame_seq.max(seq);
                            crate::driver::emit_shim_frame_begin(&evt_tx, seq).await;
                        }
                        if let Some(switched) = reattach_router
                            .take_turn_for_frame(pending_frame_boundary, active_turn_id.as_deref())
                        {
                            let already = switched.prompt;
                            if switched.historical_recovery {
                                // R20-04: Never finalize a live active foreground turn while
                                // temporarily switching into historical recovery; suspend its
                                // live streaming accumulators and restore them untouched after
                                // historical replay finishes.
                                if !active_turn_is_historical_recovery
                                    && let Some(live_tid) = active_turn_id.take()
                                {
                                    suspended_live_turn = Some(SuspendedAcpLiveTurn {
                                        turn_id: live_tid,
                                        message_ids: std::mem::take(&mut active_turn_message_ids),
                                        reattached_turn_in_flight,
                                        active_prompt_rpc_key: active_prompt_rpc_key.take(),
                                        seg_state: std::mem::take(&mut seg_state),
                                    });
                                } else {
                                    if let Some(prev_tid) = active_turn_id.as_ref() {
                                        historical_turn_steps
                                            .insert(prev_tid.clone(), seg_state.step_seq);
                                    }
                                    finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                }
                                reattached_turn_in_flight = true;
                                active_turn_is_historical_recovery = true;
                                active_turn_id = Some(already.turn_id.clone());
                                active_prompt_rpc_key =
                                    rpc_registry.prompt_rpc_for_turn(&already.turn_id);
                                active_turn_message_ids = already.message_ids;
                                seg_state = AcpStreamSegmentState {
                                    turn_tag: already.turn_id.clone(),
                                    step_seq: historical_turn_steps
                                        .get(&already.turn_id)
                                        .copied()
                                        .unwrap_or(0),
                                    current_frame_seq: pending_frame_boundary,
                                    ..AcpStreamSegmentState::default()
                                };
                                hydrate_acp_turn_open_segments(
                                    &mut seg_state,
                                    &already.turn_id,
                                    boot_seq,
                                    &mut historical_open_segments,
                                );
                                emit_turn_activated(&evt_tx, &already.turn_id, already.message_id)
                                    .await;
                            } else {
                                if active_turn_is_historical_recovery {
                                    if let Some(prev_tid) = active_turn_id.as_ref() {
                                        historical_turn_steps
                                            .insert(prev_tid.clone(), seg_state.step_seq);
                                    }
                                    finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                } else if active_turn_id.as_deref()
                                    != Some(already.turn_id.as_str())
                                {
                                    finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                }
                                active_turn_is_historical_recovery = false;
                                if suspended_live_turn
                                    .as_ref()
                                    .is_some_and(|s| s.turn_id == already.turn_id)
                                    && let Some(mut suspended) = suspended_live_turn.take()
                                {
                                    suspended.seg_state.current_frame_seq = pending_frame_boundary;
                                    reattached_turn_in_flight = suspended.reattached_turn_in_flight;
                                    active_prompt_rpc_key = suspended.active_prompt_rpc_key;
                                    active_turn_id = Some(suspended.turn_id);
                                    active_turn_message_ids = if !suspended.message_ids.is_empty() {
                                        suspended.message_ids
                                    } else {
                                        already.message_ids
                                    };
                                    seg_state = suspended.seg_state;
                                } else {
                                    reattached_turn_in_flight = true;
                                    active_turn_id = Some(already.turn_id.clone());
                                    active_prompt_rpc_key =
                                        rpc_registry.prompt_rpc_for_turn(&already.turn_id);
                                    active_turn_message_ids = already.message_ids;
                                    seg_state = AcpStreamSegmentState {
                                        turn_tag: already.turn_id.clone(),
                                        step_seq: historical_turn_steps
                                            .get(&already.turn_id)
                                            .copied()
                                            .unwrap_or(0),
                                        current_frame_seq: pending_frame_boundary,
                                        ..AcpStreamSegmentState::default()
                                    };
                                    hydrate_acp_turn_open_segments(
                                        &mut seg_state,
                                        &already.turn_id,
                                        boot_seq,
                                        &mut historical_open_segments,
                                    );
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
                        let has_id = val.get("id").filter(|v| !v.is_null()).is_some();
                        let method = val.get("method").and_then(Value::as_str);

                        if has_id && method.is_none() {
                            if let Ok(rid) = serde_json::from_value::<RpcId>(val["id"].clone()) {
                                let key = rid.as_key();
                                let has_prompt_stop_reason =
                                    val.pointer("/result/stopReason").is_some();
                                if !has_prompt_stop_reason
                                    && let Some(pending_switch) =
                                        pending_plan_mode_switches.remove(&key)
                                {
                                    rpc_registry.remove_control_rpc_local(&key);
                                    rpc_registry
                                        .mark_rpc_resolved(&key, pending_frame_boundary)
                                        .await;
                                    if let Some(err_obj) =
                                        val.get("error").filter(|v| !v.is_null())
                                    {
                                        let err_msg = err_obj
                                            .get("message")
                                            .and_then(Value::as_str)
                                            .unwrap_or("session/set_mode failed");
                                        mode = pending_switch.previous_mode;
                                        if let Some((p, _)) = pending_switch.deferred_perm {
                                            pending_perms
                                                .insert(pending_switch.request_id.clone(), p);
                                            pending_perm_order.push_back(pending_switch.request_id);
                                        }
                                        let full_err = format!(
                                            "Failed to switch session mode before approving plan: {err_msg}"
                                        );
                                        let _ = evt_tx
                                            .send(DriverEvent::Notice {
                                                level: "error".into(),
                                                message: full_err.clone(),
                                            })
                                            .await;
                                        if let Some(r) = pending_switch.delivery_receipt {
                                            r.confirm_err(full_err);
                                        }
                                    } else {
                                        mode = pending_switch.target_mode;
                                        if let Some((p, outcome)) = pending_switch.deferred_perm {
                                            let resp = json!({
                                                "jsonrpc": "2.0",
                                                "id": p.rpc_id,
                                                "result": { "outcome": outcome }
                                            })
                                            .to_string();
                                            if shim.write_stdin_line(resp).await.is_err() {
                                                // Native `session/set_mode` already succeeded; drop
                                                // receipt as indeterminate so daemon never rolls
                                                // back to Plan or reopens the gate.
                                                drop(pending_switch.delivery_receipt);
                                                finalize_stream_segments(&mut seg_state, &evt_tx)
                                                    .await;
                                                let _ = evt_tx
                                                    .send(DriverEvent::Exited { code: None })
                                                    .await;
                                                break;
                                            }
                                            if let Some(r) = pending_switch.delivery_receipt {
                                                r.confirm_ok();
                                            }
                                            emit_post_permission_status(
                                                &pending_perms,
                                                &mut pending_perm_order,
                                                &active_turn_id,
                                                &evt_tx,
                                            )
                                            .await;
                                        } else if let Some(r) = pending_switch.delivery_receipt {
                                            r.confirm_ok();
                                        }
                                    }
                                    continue;
                                }
                                if !has_prompt_stop_reason
                                    && let Some(batch) = pending_control_batches.remove(&key)
                                {
                                    let response_error = val
                                        .get("error")
                                        .filter(|v| !v.is_null())
                                        .map(|err_val| {
                                            crate::driver::format_jsonrpc_control_error(
                                                &batch.current.method,
                                                err_val,
                                            )
                                        });
                                    let res = crate::driver::settle_online_control_batch(
                                        "ACP",
                                        &shim,
                                        &evt_tx,
                                        &mut rpc_registry,
                                        &mut pending_control_batches,
                                        &mut failed_control_settlements,
                                        &mut pending_frame_boundary,
                                        batch,
                                        response_error,
                                        true,
                                        |effect, applied_to_agent, applied| {
                                            if !applied_to_agent {
                                                return None;
                                            }
                                            match effect {
                                                GenericAcpSettingEffect::Mode(md) => {
                                                    mode = md.clone();
                                                    applied.mode = Some(md.clone());
                                                    Some(md)
                                                }
                                                GenericAcpSettingEffect::Model(m) => {
                                                    current_model = Some(m.clone());
                                                    applied.model = Some(m);
                                                    None
                                                }
                                                GenericAcpSettingEffect::Effort(eff) => {
                                                    active_effort = Some(eff);
                                                    applied.effort = Some(eff);
                                                    None
                                                }
                                            }
                                        },
                                    )
                                    .await;
                                    if let Some((Some(md), _)) = res.completed_local_only {
                                        mode = md;
                                    }
                                    continue;
                                }
                                if !has_prompt_stop_reason && rpc_registry.has_control_rpc(&key) {
                                    let response_error = val
                                        .get("error")
                                        .filter(|v| !v.is_null())
                                        .map(|err_val| {
                                            crate::driver::format_jsonrpc_control_error(
                                                "control_rpc",
                                                err_val,
                                            )
                                        });
                                    let can_resume_now = !is_offline_replay
                                        && !reattach_router.is_replaying(last_seen_frame_seq)
                                        && ready_replay_frames.is_empty();
                                    crate::driver::settle_detached_control_rpc(
                                        &shim,
                                        &evt_tx,
                                        &mut rpc_registry,
                                        &mut failed_control_settlements,
                                        &mut pending_frame_boundary,
                                        can_resume_now,
                                        &key,
                                        response_error,
                                        |tf, tv| match tf {
                                            "mode" => serde_json::from_str::<SessionMode>(tv)
                                                .ok()
                                                .inspect(|md| {
                                                    mode = md.clone();
                                                }),
                                            "model" if !tv.is_empty() => {
                                                current_model = Some(tv.to_string());
                                                None
                                            }
                                            "effort" => {
                                                if let Ok(eff) =
                                                    serde_json::from_str::<ReasoningEffort>(tv)
                                                {
                                                    active_effort = Some(eff);
                                                }
                                                None
                                            }
                                            _ => None,
                                        },
                                    )
                                    .await;
                                    continue;
                                }
                                if active_prompt_rpc_key.is_none()
                                    && active_turn_id.is_none()
                                    && let Some(u) = uncertain_prompts.take_by_rpc_key(&key)
                                {
                                    seen_prompt_ids.record(u.message_id.as_deref());
                                    cancelling_active_turn = false;
                                    cancel_deadline = None;
                                    active_turn_id = Some(u.turn_id.clone());
                                    let resolved_rpc_key = u
                                        .rpc_key
                                        .or_else(|| rpc_registry.prompt_rpc_for_turn(&u.turn_id));
                                    reattached_turn_in_flight = resolved_rpc_key.is_none();
                                    active_prompt_rpc_key = resolved_rpc_key;
                                    active_turn_message_ids = u.message_ids.clone();
                                    last_dispatched_prompt = Some(QueuedDriverPrompt {
                                        turn_id: u.turn_id.clone(),
                                        prompt: u.prompt,
                                        message_ids: u.message_ids,
                                        message_id: u.message_id.clone(),
                                    });
                                    seg_state = AcpStreamSegmentState {
                                        turn_tag: u.turn_id.clone(),
                                        current_frame_seq: pending_frame_boundary,
                                        ..AcpStreamSegmentState::default()
                                    };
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
                                // R34-01: Execute the exact shared JSON-RPC response ownership
                                // classifier across online and cold-reattach paths. NEVER let a
                                // non-prompt control RPC error or an unattributed `id + error`
                                // response prematurely terminate the active prompt!
                                let is_target_prompt_completion = (active_prompt_rpc_key.is_some()
                                    || reattached_turn_in_flight)
                                    && matches!(
                                        rpc_registry.classify_response(
                                            &val,
                                            &key,
                                            active_prompt_rpc_key.as_deref(),
                                        ),
                                        crate::driver::AcpRpcResponseMatch::TargetPromptCompletion
                                    );
                                if is_target_prompt_completion {
                                    rpc_registry
                                        .mark_rpc_resolved(&key, pending_frame_boundary)
                                        .await;
                                    reattached_turn_in_flight = false;
                                    cancelling_active_turn = false;
                                    cancel_deadline = None;
                                    active_prompt_rpc_key = None;
                                    if !active_turn_is_historical_recovery {
                                        pending_perms.clear();
                                        pending_perm_order.clear();
                                        pending_plan_mode_switches.clear();
                                    } else if let Some(ref tid) = active_turn_id {
                                        historical_turn_steps.insert(tid.clone(), seg_state.step_seq);
                                    }
                                    finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                    let finished_turn_id = active_turn_id.take();

                                    // Transparent missing-session recovery if `session/prompt` reports evicted session
                                    if let Some(err_obj) = val.get("error").filter(|v| !v.is_null()) {
                                        let err_msg = err_obj
                                            .get("message")
                                            .and_then(Value::as_str)
                                            .unwrap_or("");
                                        if !recovered_missing_session
                                            && is_missing_session_error(err_msg)
                                            && let Some(failed_q) = last_dispatched_prompt.take()
                                        {
                                            recovered_missing_session = true;
                                            if let Ok(fresh) = open_acp_session(
                                                &cfg,
                                                &mut shim,
                                                &mut next_rpc_id,
                                                &mut rpc_registry,
                                                &mut pending_rpcs,
                                                None,
                                                current_model.as_deref(),
                                                active_effort,
                                                &mode,
                                            )
                                            .await
                                            {
                                                session_id = fresh.session_id;
                                                current_model = fresh.current_model;
                                                available_modes = fresh.available_modes;
                                                config_options = fresh.config_options;
                                                let _ = evt_tx
                                                    .send(DriverEvent::SessionInitialized {
                                                        persistence_ref: session_id.clone(),
                                                        model: current_model.clone(),
                                                    })
                                                    .await;
                                                let recovered_prompt = prepend_handoff_context(
                                                    pending_handoff_context.take(),
                                                    &failed_q.prompt,
                                                );
                                                last_dispatched_prompt = Some(QueuedDriverPrompt {
                                                    turn_id: failed_q.turn_id.clone(),
                                                    prompt: recovered_prompt.clone(),
                                                    message_ids: failed_q.message_ids,
                                                    message_id: failed_q.message_id,
                                                });
                                                if dispatch_acp_prompt(
                                                    &shim,
                                                    &session_id,
                                                    cfg.attachments_dir.as_deref(),
                                                    prompt_media_caps,
                                                    &mut next_rpc_id,
                                                    &mut rpc_registry,
                                                    &mut active_turn_id,
                                                    &mut active_prompt_rpc_key,
                                                    &mut seg_state,
                                                    &evt_tx,
                                                    failed_q.turn_id.clone(),
                                                    recovered_prompt,
                                                    None,
                                                    None,
                                                )
                                                .await
                                                .is_err()
                                                {
                                                    let dropped = std::mem::take(
                                                        &mut active_turn_message_ids,
                                                    );
                                                    emit_prompt_delivery(
                                                        &evt_tx,
                                                        &failed_q.turn_id,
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
                                                        &mut pending_prompts,
                                                    )
                                                    .await;
                                                    finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                                    let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                                    break;
                                                }
                                                continue;
                                            }
                                        }
                                    }
                                    last_dispatched_prompt = None;
                                    let settled_msg_ids =
                                        std::mem::take(&mut active_turn_message_ids);
                                    if let Some(ref tid) = finished_turn_id {
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            tid,
                                            &settled_msg_ids,
                                            AgentMessageDeliveryStatus::Settled,
                                            None,
                                        )
                                        .await;
                                    }

                                    let was_historical_recovery =
                                        std::mem::take(&mut active_turn_is_historical_recovery);
                                    let replay_still_pending = reattach_router.has_pending_turns()
                                        || (was_historical_recovery
                                            && pending_frame_boundary.is_some_and(|s| {
                                                s < reattach_router.reattach_latest_seq()
                                            }));
                                    if let Some(already) =
                                        reattach_router.pop_ready_on_turn_end(pending_frame_boundary)
                                    {
                                        // R16-01 / R20-04: Surviving shim already wrote this prompt
                                        // to `child_stdin` before restart; restore suspended live
                                        // context if it matches or resume tracking its turn WITHOUT
                                        // sending a duplicate `session/prompt`.
                                        active_turn_is_historical_recovery = false;
                                        if suspended_live_turn
                                            .as_ref()
                                            .is_some_and(|s| s.turn_id == already.turn_id)
                                            && let Some(mut suspended) = suspended_live_turn.take()
                                        {
                                            suspended.seg_state.current_frame_seq =
                                                pending_frame_boundary;
                                            reattached_turn_in_flight =
                                                suspended.reattached_turn_in_flight;
                                            active_prompt_rpc_key =
                                                suspended.active_prompt_rpc_key;
                                            active_turn_id = Some(suspended.turn_id);
                                            active_turn_message_ids =
                                                if !suspended.message_ids.is_empty() {
                                                    suspended.message_ids
                                                } else {
                                                    already.message_ids
                                                };
                                            seg_state = suspended.seg_state;
                                        } else {
                                            reattached_turn_in_flight = true;
                                            active_turn_id = Some(already.turn_id.clone());
                                            active_prompt_rpc_key =
                                                rpc_registry.prompt_rpc_for_turn(&already.turn_id);
                                            active_turn_message_ids = already.message_ids;
                                            seg_state = AcpStreamSegmentState {
                                                turn_tag: already.turn_id.clone(),
                                                step_seq: historical_turn_steps
                                                    .get(&already.turn_id)
                                                    .copied()
                                                    .unwrap_or(0),
                                                current_frame_seq: pending_frame_boundary,
                                                ..AcpStreamSegmentState::default()
                                            };
                                            hydrate_acp_turn_open_segments(
                                                &mut seg_state,
                                                &already.turn_id,
                                                boot_seq,
                                                &mut historical_open_segments,
                                            );
                                        }
                                        emit_turn_activated(
                                            &evt_tx,
                                            &already.turn_id,
                                            already.message_id,
                                        )
                                        .await;
                                        let _ = evt_tx
                                            .send(DriverEvent::StatusChanged(
                                                AgentStatus::Running {
                                                    turn_id: already.turn_id.clone(),
                                                },
                                            ))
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
                                        && let Some(mut suspended) = suspended_live_turn.take()
                                    {
                                        suspended.seg_state.current_frame_seq =
                                            pending_frame_boundary;
                                        reattached_turn_in_flight =
                                            suspended.reattached_turn_in_flight;
                                        active_prompt_rpc_key = suspended.active_prompt_rpc_key;
                                        active_turn_id = Some(suspended.turn_id.clone());
                                        active_turn_message_ids = suspended.message_ids;
                                        seg_state = suspended.seg_state;
                                        emit_turn_activated(&evt_tx, &suspended.turn_id, None)
                                            .await;
                                    } else if !replay_still_pending
                                        && let Some(next_q) = pending_interrupt_replacement
                                            .take()
                                            .or_else(|| pending_human_steers.pop_front())
                                            .or_else(|| pending_prompts.pop_front())
                                    {
                                        active_turn_message_ids = next_q.message_ids.clone();
                                        last_dispatched_prompt = Some(next_q.clone());
                                        let mut attempted_rpc_id: Option<i64> = None;
                                        if let Err(err) = dispatch_acp_prompt_inner(
                                            &shim,
                                            &session_id,
                                            cfg.attachments_dir.as_deref(),
                                            prompt_media_caps,
                                            &mut next_rpc_id,
                                            &mut rpc_registry,
                                            &mut active_turn_id,
                                            &mut active_prompt_rpc_key,
                                            &mut seg_state,
                                            &evt_tx,
                                            next_q.turn_id.clone(),
                                            next_q.prompt.clone(),
                                            next_q.message_id.clone(),
                                            Some(next_q.message_id.clone()),
                                            None,
                                            None,
                                            Some(&mut attempted_rpc_id),
                                        )
                                        .await
                                        {
                                            let dropped =
                                                std::mem::take(&mut active_turn_message_ids);
                                            last_dispatched_prompt = None;
                                            if matches!(
                                                err,
                                                orbit_shim::ShimError::WriteAckTimedOut(_)
                                            ) {
                                                uncertain_prompts.push(
                                                    crate::driver::UncertainPromptDispatch {
                                                        turn_id: next_q.turn_id,
                                                        message_id: next_q.message_id,
                                                        message_ids: next_q.message_ids,
                                                        prompt: next_q.prompt,
                                                        rpc_key: attempted_rpc_id
                                                            .map(|id| RpcId::Num(id).as_key()),
                                                        rpc_u64: None,
                                                        is_mid_turn_inject: false,
                                                        codex_next_had_plan_collab: false,
                                                    },
                                                );
                                            } else {
                                                emit_prompt_delivery(
                                                    &evt_tx,
                                                    &next_q.turn_id,
                                                    &dropped,
                                                    AgentMessageDeliveryStatus::Dropped,
                                                    None,
                                                )
                                                .await;
                                                if matches!(
                                                    err,
                                                    orbit_shim::ShimError::ChannelClosed
                                                ) {
                                                    emit_dropped_queued_prompts(
                                                        &evt_tx,
                                                        None,
                                                        &mut pending_human_steers,
                                                    )
                                                    .await;
                                                    emit_dropped_queued_prompts(
                                                        &evt_tx,
                                                        pending_interrupt_replacement.take(),
                                                        &mut pending_prompts,
                                                    )
                                                    .await;
                                                    finalize_stream_segments(&mut seg_state, &evt_tx)
                                                        .await;
                                                    let _ = evt_tx
                                                        .send(DriverEvent::Exited { code: None })
                                                        .await;
                                                    break;
                                                }
                                            }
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
                                    } else if was_historical_recovery {
                                        // R19-01: Historical settled turn recovery finished;
                                        // preserve live status without injecting redundant `Idle`.
                                    } else if let Some(err_obj) =
                                        val.get("error").filter(|v| !v.is_null())
                                    {
                                        let msg = err_obj
                                            .get("message")
                                            .and_then(Value::as_str)
                                            .unwrap_or("ACP turn failed")
                                            .to_string();
                                        let _ = evt_tx
                                            .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                                message: msg,
                                                recoverable: true,
                                            }))
                                            .await;
                                    } else {
                                        let _ = evt_tx
                                            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                            .await;
                                    }
                                }
                            }
                        } else if !has_id && method == Some("session/update") {
                            if !cancelling_active_turn
                                && let Some(update) = val.pointer("/params/update")
                            {
                                handle_generic_session_update(
                                    update,
                                    &mut mode,
                                    &mut config_options,
                                    &mut seg_state,
                                    &mut tool_cache,
                                    &evt_tx,
                                )
                                .await;
                            }
                        } else if has_id && method == Some("session/request_permission") {
                            handle_generic_permission_request(
                                &val,
                                &mode,
                                &cfg.cwd,
                                cfg.attachments_dir.as_deref(),
                                &active_turn_id,
                                pending_frame_boundary,
                                &shim,
                                &mut pending_perms,
                                &mut pending_perm_order,
                                &resolved_perms,
                                &evt_tx,
                            )
                            .await;
                        } else if has_id
                            && let Some(unknown_method) = method
                            && let Some(id_val) = val.get("id").filter(|v| !v.is_null())
                        {
                            let params = val.get("params").unwrap_or(&Value::Null);
                            match acp_cb_host
                                .handle_request(id_val, unknown_method, params)
                                .await
                            {
                                crate::acp_callbacks::AcpCallbackOutcome::Reply(resp) => {
                                    if shim.write_stdin_line(resp).await.is_err() {
                                        finalize_stream_segments(&mut seg_state, &evt_tx).await;
                                        let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                        break;
                                    }
                                }
                                crate::acp_callbacks::AcpCallbackOutcome::Deferred => {}
                                crate::acp_callbacks::AcpCallbackOutcome::Unsupported => {
                                    // Reply JSON-RPC -32601 to any unhandled server->client request so
                                    // ACP agents never deadlock.
                                    reply_method_not_found(&shim, id_val, unknown_method).await;
                                }
                            }
                        }
                    }
                    ShimFrame::Exited { code } => {
                        crate::driver::fail_control_ops_on_exit(
                            code,
                            &mut rpc_registry,
                            &mut pending_control_batches,
                            &failed_control_settlements,
                            pending_frame_boundary,
                        )
                        .await;
                        emit_dropped_queued_prompts(&evt_tx, None, &mut pending_human_steers)
                            .await;
                        emit_dropped_queued_prompts(
                            &evt_tx,
                            pending_interrupt_replacement.take(),
                            &mut pending_prompts,
                        )
                        .await;
                        if let Some(ref tid) = active_turn_id {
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
                        finalize_stream_segments(&mut seg_state, &evt_tx).await;
                        let _ = evt_tx.send(DriverEvent::Exited { code }).await;
                        if let Some(seq) = pending_frame_boundary.take()
                            && pending_attribution_frames
                                .oldest_seq()
                                .is_none_or(|min_seq| seq < min_seq)
                            && crate::driver::can_flush_frame_boundary(
                                seq,
                                &failed_control_settlements,
                            )
                        {
                            cfg.shim_seq_tracker.fetch_max(seq, Ordering::Relaxed);
                            emit_shim_frame_boundary(&evt_tx, seq).await;
                        }
                        break;
                    }
                    _ => {}
                }
            }

            _ = async {
                if let Some(deadline) = cancel_deadline {
                    tokio::time::sleep_until(deadline).await;
                } else {
                    std::future::pending::<()>().await;
                }
            }, if cancel_deadline.is_some() => {
                cancel_deadline = None;
                cancelling_active_turn = false;
                reattached_turn_in_flight = false;
                active_prompt_rpc_key = None;
                let timed_out_tid = active_turn_id.take();
                let settled_msg_ids = std::mem::take(&mut active_turn_message_ids);
                if let Some(ref tid) = timed_out_tid {
                    emit_prompt_delivery(
                        &evt_tx,
                        tid,
                        &settled_msg_ids,
                        AgentMessageDeliveryStatus::Settled,
                        None,
                    )
                    .await;
                }
                pending_perms.clear();
                pending_perm_order.clear();
                finalize_stream_segments(&mut seg_state, &evt_tx).await;
                let _ = evt_tx
                    .send(DriverEvent::Notice {
                        level: "warning".into(),
                        message: "ACP cancel timed out waiting for turn settlement; resetting active turn state.".into(),
                    })
                    .await;
                if let Some(next_q) = pending_interrupt_replacement
                    .take()
                    .or_else(|| pending_human_steers.pop_front())
                    .or_else(|| pending_prompts.pop_front())
                {
                    active_turn_message_ids = next_q.message_ids.clone();
                    last_dispatched_prompt = Some(next_q.clone());
                    if dispatch_acp_prompt(
                        &shim,
                        &session_id,
                        cfg.attachments_dir.as_deref(),
                        prompt_media_caps,
                        &mut next_rpc_id,
                        &mut rpc_registry,
                        &mut active_turn_id,
                        &mut active_prompt_rpc_key,
                        &mut seg_state,
                        &evt_tx,
                        next_q.turn_id.clone(),
                        next_q.prompt,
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
                        emit_dropped_queued_prompts(&evt_tx, None, &mut pending_human_steers)
                            .await;
                        emit_dropped_queued_prompts(
                            &evt_tx,
                            pending_interrupt_replacement.take(),
                            &mut pending_prompts,
                        )
                        .await;
                        finalize_stream_segments(&mut seg_state, &evt_tx).await;
                        let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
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
                        .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                        .await;
                }
            }

            _ = tokio::time::sleep(std::time::Duration::from_millis(350)), if !failed_control_settlements.is_empty() => {
                let can_resume_now = !is_offline_replay
                    && !reattach_router.is_replaying(last_seen_frame_seq)
                    && ready_replay_frames.is_empty();
                crate::driver::retry_failed_control_settlements(
                    &shim,
                    &evt_tx,
                    &mut rpc_registry,
                    &mut failed_control_settlements,
                    &cfg.shim_seq_tracker,
                    last_seen_frame_seq,
                    pending_attribution_frames.oldest_seq(),
                    can_resume_now,
                    |tf, tv| match tf {
                        "mode" => serde_json::from_str::<SessionMode>(tv).ok().inspect(|md| {
                            mode = md.clone();
                        }),
                        "model" if !tv.is_empty() => {
                            current_model = Some(tv.to_string());
                            None
                        }
                        "effort" => {
                            if let Ok(eff) = serde_json::from_str::<ReasoningEffort>(tv) {
                                active_effort = Some(eff);
                            }
                            None
                        }
                        _ => None,
                    },
                )
                .await;
            }
        }
    }
}

async fn emit_post_permission_status(
    pending_perms: &HashMap<String, PendingAcpPerm>,
    pending_perm_order: &mut VecDeque<String>,
    active_turn_id: &Option<String>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    while let Some(front) = pending_perm_order.front() {
        if pending_perms.contains_key(front) {
            break;
        }
        pending_perm_order.pop_front();
    }
    if let Some(next_req_id) = pending_perm_order.front().cloned() {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(
                AgentStatus::AwaitingPermission {
                    turn_id: active_turn_id.clone().unwrap_or_default(),
                    request_id: next_req_id,
                },
            ))
            .await;
    } else if let Some(tid) = active_turn_id {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Running {
                turn_id: tid.clone(),
            }))
            .await;
    }
}

#[allow(clippy::too_many_arguments)]
async fn dispatch_acp_prompt(
    shim: &orbit_shim::ShimClient,
    session_id: &str,
    attachments_dir: Option<&Path>,
    prompt_media_caps: AcpPromptMediaCaps,
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    active_turn_id: &mut Option<String>,
    active_prompt_rpc_key: &mut Option<String>,
    seg_state: &mut AcpStreamSegmentState,
    evt_tx: &mpsc::Sender<DriverEvent>,
    turn_id: String,
    prompt: String,
    shim_idempotency_key: Option<String>,
    emit_turn_activated_message_id: Option<Option<String>>,
) -> Result<(), orbit_shim::ShimError> {
    dispatch_acp_prompt_inner(
        shim,
        session_id,
        attachments_dir,
        prompt_media_caps,
        next_rpc_id,
        rpc_registry,
        active_turn_id,
        active_prompt_rpc_key,
        seg_state,
        evt_tx,
        turn_id,
        prompt,
        shim_idempotency_key,
        emit_turn_activated_message_id,
        None,
        None,
        None,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn dispatch_acp_prompt_inner(
    shim: &orbit_shim::ShimClient,
    session_id: &str,
    attachments_dir: Option<&Path>,
    prompt_media_caps: AcpPromptMediaCaps,
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    active_turn_id: &mut Option<String>,
    active_prompt_rpc_key: &mut Option<String>,
    seg_state: &mut AcpStreamSegmentState,
    evt_tx: &mpsc::Sender<DriverEvent>,
    turn_id: String,
    prompt: String,
    shim_idempotency_key: Option<String>,
    emit_turn_activated_message_id: Option<Option<String>>,
    delivery_receipt: Option<&crate::driver::PromptDeliveryReceipt>,
    reused_rpc_id: Option<i64>,
    out_rpc_id: Option<&mut Option<i64>>,
) -> Result<(), orbit_shim::ShimError> {
    let (id, key) = rpc_registry
        .allocate_or_reuse_prompt_rpc(next_rpc_id, reused_rpc_id, &turn_id, "session/prompt")
        .await
        .map_err(|e| orbit_shim::ShimError::Io(std::io::Error::other(e)))?;
    if let Some(slot) = out_rpc_id {
        *slot = Some(id);
    }

    let prompt_blocks = build_acp_prompt_blocks_async(
        prompt,
        attachments_dir.map(Path::to_path_buf),
        prompt_media_caps,
    )
    .await;
    let req = json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": prompt_blocks
        }
    })
    .to_string();
    if let Err(err) = crate::driver::write_prompt_to_shim(
        shim,
        req,
        shim_idempotency_key.clone(),
        Some(turn_id.clone()),
    )
    .await
    {
        if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
            rpc_registry.rollback_prompt_rpc(&turn_id, &key).await;
        }
        return Err(err);
    }

    *active_turn_id = Some(turn_id.clone());
    *active_prompt_rpc_key = Some(key);
    *seg_state = AcpStreamSegmentState {
        turn_tag: turn_id.clone(),
        ..AcpStreamSegmentState::default()
    };

    if let Some(receipt) = delivery_receipt {
        receipt
            .acknowledge_on(shim_idempotency_key, evt_tx, &turn_id)
            .await;
    } else if let Some(msg_id_opt) = emit_turn_activated_message_id {
        emit_turn_activated(evt_tx, &turn_id, msg_id_opt).await;
    }
    let _ = evt_tx
        .send(DriverEvent::StatusChanged(AgentStatus::Running { turn_id }))
        .await;
    Ok(())
}

async fn send_acp_req(
    shim: &orbit_shim::ShimClient,
    next_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    pending: &mut HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    method: &str,
    params: Value,
) -> Result<oneshot::Receiver<Result<Value, Value>>, BootRpcError> {
    let id = rpc_registry.reserve_rpc_id(next_id).await.map_err(|e| {
        BootRpcError::PersistFailed(format!("failed to reserve {method} RPC ID: {e}"))
    })?;
    let key = RpcId::Num(id).as_key();
    let (tx, rx) = oneshot::channel();
    pending.insert(key.clone(), tx);
    let payload = json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": method,
        "params": params,
    })
    .to_string();
    if let Err(e) = shim.write_stdin_line(payload).await {
        pending.remove(&key);
        return Err(BootRpcError::ShimExited(format!(
            "failed to send {method}: {e}"
        )));
    }
    Ok(rx)
}

/// Unified pre-write persistence + send path for startup ACP control RPCs (`session/set_model`,
/// `session/set_mode`, `session/set_config_option`) (`R35-01` / `R35-02`). Atomically reserves a
/// monotonic ID and persists `shim_rpc_bindings` BEFORE writing any bytes to `shim.stdin`,
/// propagating persistence errors immediately to the caller.
async fn send_acp_control_req(
    shim: &orbit_shim::ShimClient,
    next_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    pending: &mut HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    method: &str,
    params: Value,
) -> Result<oneshot::Receiver<Result<Value, Value>>, BootRpcError> {
    let (id, key) = rpc_registry
        .allocate_and_persist_control_rpc(next_id, method)
        .await
        .map_err(|e| {
            BootRpcError::PersistFailed(format!("failed to persist {method} RPC binding: {e}"))
        })?;
    let (tx, rx) = oneshot::channel();
    pending.insert(key.clone(), tx);
    let payload = json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": method,
        "params": params,
    })
    .to_string();
    if let Err(e) = shim.write_stdin_line(payload).await {
        pending.remove(&key);
        if !matches!(e, orbit_shim::ShimError::WriteAckTimedOut(_)) {
            rpc_registry.rollback_control_rpc(&key).await;
        }
        return Err(BootRpcError::ShimExited(format!(
            "failed to send {method}: {e}"
        )));
    }
    Ok(rx)
}

/// Unified pre-write persistence + send path for runtime ACP control RPCs (`R35-01` / `R35-02`).
async fn send_runtime_acp_control_rpc(
    shim: &orbit_shim::ShimClient,
    next_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    method: &str,
    params: Value,
) -> Result<String, String> {
    let (id, key) = rpc_registry
        .allocate_and_persist_control_rpc(next_id, method)
        .await?;
    let req = json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": method,
        "params": params,
    })
    .to_string();
    if let Err(err) = crate::driver::write_control_to_shim(shim, req).await {
        if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
            rpc_registry.rollback_control_rpc(&key).await;
        }
        return Err(format!("failed to send {method} to shim stdin: {err}"));
    }
    Ok(key)
}

enum GenericAcpSettingEffect {
    Mode(SessionMode),
    Model(String),
    Effort(ReasoningEffort),
}

/// Non-blocking, pipe-confirmed, JSON-RPC response-confirmed settings update for generic ACP
/// (`R36-01` / `R36-02` / `R37-01` / `R37-02`):
/// 1. Atomically reserves monotonic RPC IDs + persists ALL `shim_rpc_bindings` & durable
///    `shim_control_operations` rows + advances `shim_rpc_id_watermarks` in ONE SQLite TX BEFORE
///    writing any bytes to `shim.stdin`.
/// 2. Writes via `write_control_to_shim` (`WriteStdinAck` confirmed `child_stdin.write_all+flush`).
/// 3. When `ack` is present, parks `PendingControlBatch` in `pending_control_batches` so the actor
///    waits non-blockingly in `tokio::select!` for the peer's actual JSON-RPC `result`/`error`
///    before committing local/DB state or acknowledging the caller.
#[allow(clippy::too_many_arguments)]
async fn start_generic_acp_runtime_settings(
    shim: &orbit_shim::ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    session_id: &str,
    available_modes: &[String],
    config_options: &[AcpConfigOptionMeta],
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    mode: &mut SessionMode,
    current_model: &mut Option<String>,
    active_effort: &mut Option<ReasoningEffort>,
    pending_control_batches: &mut HashMap<
        String,
        crate::driver::PendingControlBatch<GenericAcpSettingEffect>,
    >,
    new_mode: Option<SessionMode>,
    model: Option<String>,
    effort: Option<ReasoningEffort>,
    ack: Option<crate::driver::ControlCommandReceipt>,
) {
    let mut planned: Vec<(
        &'static str,
        &'static str,
        String,
        Value,
        GenericAcpSettingEffect,
    )> = Vec::new();
    let mut local_only_mode: Option<SessionMode> = None;

    if let Some(md) = new_mode {
        if let Some(wire_mode) =
            crate::resolve_acp_transition_wire_mode_id(mode, &md, available_modes)
        {
            let tv = serde_json::to_string(&md).unwrap_or_else(|_| "\"default\"".to_string());
            planned.push((
                "session/set_mode",
                "mode",
                tv,
                json!({
                    "sessionId": session_id,
                    "modeId": wire_mode
                }),
                GenericAcpSettingEffect::Mode(md),
            ));
        } else if matches!(mode, SessionMode::Plan)
            && !matches!(md, SessionMode::Plan)
            && !available_modes.is_empty()
        {
            let err = format!(
                "ACP peer does not advertise a compatible native mode to exit Plan into `{md:?}`"
            );
            let _ = evt_tx
                .send(DriverEvent::Notice {
                    level: "warning".into(),
                    message: err.clone(),
                })
                .await;
            if let Some(tx) = ack {
                tx.send(crate::driver::ControlCommandOutcome::Rejected { error: err });
            }
            return;
        } else {
            local_only_mode = Some(md);
        }
    }
    if let Some(m) = model.filter(|s| !s.trim().is_empty()) {
        planned.push((
            "session/set_model",
            "model",
            m.clone(),
            json!({
                "sessionId": session_id,
                "modelId": m
            }),
            GenericAcpSettingEffect::Model(m),
        ));
    }
    if let Some(eff) = effort {
        let (opt_id, opt_val) =
            find_effort_config_option(config_options, eff).unwrap_or_else(|| {
                (
                    "reasoning_effort".to_string(),
                    effort_wire_slug(eff).to_string(),
                )
            });
        let tv = serde_json::to_string(&eff).unwrap_or_default();
        planned.push((
            "session/set_config_option",
            "effort",
            tv,
            json!({
                "sessionId": session_id,
                "configId": opt_id,
                "value": opt_val
            }),
            GenericAcpSettingEffect::Effort(eff),
        ));
    }

    if planned.is_empty() {
        if let Some(md) = local_only_mode {
            *mode = md;
        }
        if let Some(tx) = ack {
            tx.send(crate::driver::ControlCommandOutcome::applied_local_only());
        }
        return;
    }

    let templates: Vec<String> = planned
        .iter()
        .map(|(m, _, _, params, _)| {
            json!({
                "jsonrpc": "2.0",
                "method": m,
                "params": params,
            })
            .to_string()
        })
        .collect();
    let op_items: Vec<(&str, &str, &str, &str)> = planned
        .iter()
        .zip(templates.iter())
        .map(|((m, tf, tv, _, _), tmpl)| (*m, *tf, tv.as_str(), tmpl.as_str()))
        .collect();
    let allocated = match rpc_registry
        .allocate_and_persist_control_op_batch_with_payloads(
            next_rpc_id,
            ack.as_ref().map(|a| a.op_id()),
            crate::driver::ControlOpWireKind::JsonRpc,
            &op_items,
        )
        .await
    {
        Ok(ids) => ids,
        Err(err) => {
            let _ = evt_tx
                .send(DriverEvent::Notice {
                    level: "warning".into(),
                    message: format!("Failed to persist ACP control RPC batch: {err}"),
                })
                .await;
            if let Some(tx) = ack {
                tx.send(crate::driver::ControlCommandOutcome::Rejected { error: err });
            }
            return;
        }
    };

    if let Some(tx) = ack {
        let mut steps: VecDeque<crate::driver::PendingControlStep<GenericAcpSettingEffect>> =
            VecDeque::with_capacity(allocated.len());
        for (idx, ((id, key, req_line), (method, tf, _, _, effect))) in
            allocated.into_iter().zip(planned).enumerate()
        {
            steps.push_back(crate::driver::PendingControlStep {
                sub_index: idx as i64,
                rpc_id: id,
                rpc_key: key,
                method: method.to_string(),
                target_field: tf.to_string(),
                req_line,
                effect,
            });
        }
        crate::driver::dispatch_control_batch_first_step(
            "ACP",
            shim,
            evt_tx,
            rpc_registry,
            pending_control_batches,
            steps,
            tx,
            local_only_mode,
            false,
        )
        .await;
        return;
    }

    // Fire-and-forget path (internal tests with `ack: None`): write confirmed sequentially.
    for (idx, ((_id, key, req), (method, _, _, _, effect))) in
        allocated.iter().zip(planned).enumerate()
    {
        if let Err(err) = crate::driver::write_control_to_shim(shim, req.clone()).await {
            if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                rpc_registry.rollback_control_rpc(key).await;
            }
            for (_, unsent_key, _) in &allocated[idx + 1..] {
                rpc_registry.rollback_control_rpc(unsent_key).await;
            }
            let _ = evt_tx
                .send(DriverEvent::Notice {
                    level: "warning".into(),
                    message: format!("Failed to send ACP {method}: {err}"),
                })
                .await;
            return;
        }
        match effect {
            GenericAcpSettingEffect::Mode(md) => {
                *mode = md;
            }
            GenericAcpSettingEffect::Model(m) => {
                *current_model = Some(m);
            }
            GenericAcpSettingEffect::Effort(eff) => {
                *active_effort = Some(eff);
            }
        }
    }

    if let Some(md) = local_only_mode {
        *mode = md;
    }
}

async fn wait_rpc_during_boot(
    shim: &mut orbit_shim::ShimClient,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    pending_rpcs: &mut HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    mut target_rx: oneshot::Receiver<Result<Value, Value>>,
    shim_seq_tracker: &std::sync::atomic::AtomicU64,
) -> Result<Value, BootRpcError> {
    let deadline = tokio::time::Instant::now() + ACP_BOOT_TIMEOUT;
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(BootRpcError::Timeout("ACP initialization timed out".into()));
        }
        tokio::select! {
            res = &mut target_rx => {
                return match res {
                    Ok(Ok(v)) => Ok(v),
                    Ok(Err(e)) => Err(BootRpcError::Rpc(e.to_string())),
                    Err(_) => Err(BootRpcError::ShimExited("rpc channel dropped".into())),
                };
            }
            frame = tokio::time::timeout(remaining, shim.rx.recv()) => {
                match frame {
                    Ok(Some(f)) => {
                        let frame_seq = f.seq();
                        if let Some(seq) = frame_seq {
                            shim_seq_tracker.fetch_max(seq, Ordering::Relaxed);
                        }
                        match f {
                            ShimFrame::StdoutLine { line, .. } => {
                                if let Ok(val) = serde_json::from_str::<Value>(&line) {
                                    if let Some(method_name) = val.get("method").and_then(Value::as_str) {
                                        if let Some(id_val) = val.get("id").filter(|v| !v.is_null()) {
                                            reply_method_not_found(shim, id_val, method_name).await;
                                        }
                                    } else if let Some(id_val) = val.get("id")
                                        && let Ok(rid) = serde_json::from_value::<RpcId>(id_val.clone())
                                    {
                                        let key = rid.as_key();
                                        let _ = rpc_registry.consume_control_rpc(&key, frame_seq).await;
                                        if let Some(tx) = pending_rpcs.remove(&key) {
                                            if let Some(err) = val.get("error").filter(|v| !v.is_null()) {
                                                let _ = tx.send(Err(err.clone()));
                                            } else {
                                                let _ = tx.send(Ok(val.get("result").cloned().unwrap_or(Value::Null)));
                                            }
                                        }
                                    }
                                }
                            }
                            ShimFrame::Exited { code } => {
                                return Err(BootRpcError::ShimExited(format!(
                                    "ACP agent exited early with code {code:?}"
                                )));
                            }
                            _ => {}
                        }
                    }
                    Ok(None) => return Err(BootRpcError::ShimExited("ACP shim closed".into())),
                    Err(_) => return Err(BootRpcError::Timeout("ACP initialization timed out".into())),
                }
            }
        }
    }
}

async fn handle_generic_session_update(
    update: &Value,
    mode: &mut SessionMode,
    config_options: &mut Vec<AcpConfigOptionMeta>,
    seg_state: &mut AcpStreamSegmentState,
    tool_cache: &mut HashMap<String, ToolCallDetail>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let Some(kind) = update.get("sessionUpdate").and_then(Value::as_str) else {
        return;
    };

    let turn_tag = if seg_state.turn_tag.is_empty() {
        "init".to_string()
    } else {
        seg_state.turn_tag.clone()
    };

    match kind {
        "user_message_chunk" => {}
        "agent_message_chunk" => {
            let Some(chunk) = crate::driver::extract_acp_generic_chunk_text(update) else {
                return;
            };
            seg_state.active_thought_id = None;
            let mid = if let Some(explicit) = update
                .get("messageId")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                crate::driver::format_acp_explicit_message_id(&turn_tag, explicit)
            } else if let Some(ref cur) = seg_state.active_msg_id {
                cur.clone()
            } else {
                seg_state.step_seq += 1;
                let id = crate::driver::format_acp_implicit_message_id(
                    "acp",
                    &turn_tag,
                    seg_state.step_seq,
                );
                seg_state.active_msg_id = Some(id.clone());
                id
            };
            let (effective_mid, _) = seg_state.reattach_guard.resolve_replay_item_id(&mid);
            let deferred_preload = seg_state.deferred_open_segments.take(&effective_mid);
            let entry = seg_state
                .msg_accum
                .entry(effective_mid.clone())
                .or_default();
            if let Some(preloaded_text) = deferred_preload
                && preloaded_text.len() > entry.len()
            {
                *entry = preloaded_text;
            }
            if !seg_state.reattach_guard.apply_chunk(
                &mid,
                entry,
                chunk,
                seg_state.current_frame_seq,
            ) {
                return;
            }
            let _ = evt_tx
                .send(DriverEvent::AssistantText {
                    item_id: effective_mid,
                    text: entry.clone(),
                    streaming: true,
                })
                .await;
        }
        "agent_thought_chunk" => {
            let Some(chunk) = crate::driver::extract_acp_generic_chunk_text(update) else {
                return;
            };
            if let Some(prev_mid) = seg_state.active_msg_id.take()
                && let Some(prev_text) = seg_state.msg_accum.remove(&prev_mid)
            {
                let _ = evt_tx
                    .send(DriverEvent::AssistantText {
                        item_id: prev_mid,
                        text: prev_text,
                        streaming: false,
                    })
                    .await;
            }
            let tid = if let Some(explicit) = update
                .get("messageId")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                format!("{turn_tag}_th_{explicit}")
            } else if let Some(ref cur) = seg_state.active_thought_id {
                cur.clone()
            } else {
                seg_state.step_seq += 1;
                let id = format!("acp_th_{turn_tag}_{}", seg_state.step_seq);
                seg_state.active_thought_id = Some(id.clone());
                id
            };
            let entry = seg_state.thought_accum.entry(tid.clone()).or_default();
            entry.push_str(chunk);
            let _ = evt_tx
                .send(DriverEvent::ThinkingText {
                    item_id: tid,
                    text: entry.clone(),
                })
                .await;
        }
        "tool_call" | "tool_call_update" => {
            let Some(call_id) = update
                .get("toolCallId")
                .and_then(Value::as_str)
                .map(ToOwned::to_owned)
            else {
                return;
            };
            let status = match update.get("status").and_then(Value::as_str) {
                Some("completed") => ToolCallStatus::Completed,
                Some("failed") | Some("error") => ToolCallStatus::Failed,
                Some("denied") | Some("cancelled") => ToolCallStatus::Denied,
                _ => ToolCallStatus::Running,
            };
            let detail = map_generic_tool_detail(update, tool_cache.get(&call_id));
            seg_state.active_thought_id = None;
            if let Some(prev_mid) = seg_state.active_msg_id.take()
                && let Some(prev_text) = seg_state.msg_accum.remove(&prev_mid)
            {
                let _ = evt_tx
                    .send(DriverEvent::AssistantText {
                        item_id: prev_mid,
                        text: prev_text,
                        streaming: false,
                    })
                    .await;
            }
            tool_cache.insert(call_id.clone(), detail.clone());
            let _ = evt_tx
                .send(DriverEvent::ToolCall {
                    call_id,
                    status,
                    detail,
                    background_task: None,
                })
                .await;
        }
        "plan" => {
            if let Some(entries) = update.get("entries").and_then(Value::as_array)
                && !entries.is_empty()
            {
                let lines: Vec<String> = entries
                    .iter()
                    .filter_map(|e| {
                        let content = e.get("content").and_then(Value::as_str)?.trim();
                        if content.is_empty() {
                            return None;
                        }
                        let st = e.get("status").and_then(Value::as_str).unwrap_or("pending");
                        let marker = match st {
                            "completed" => "[x]",
                            "in_progress" => "[~]",
                            _ => "[ ]",
                        };
                        Some(format!("{marker} {content}"))
                    })
                    .collect();
                if !lines.is_empty() {
                    let _ = evt_tx
                        .send(DriverEvent::Notice {
                            level: "info".into(),
                            message: format!("Plan:\n{}", lines.join("\n")),
                        })
                        .await;
                }
            }
        }
        "current_mode_update" => {
            if let Some(mode_id) = update
                .get("currentModeId")
                .or_else(|| update.get("modeId"))
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                && crate::should_apply_acp_mode_update(mode)
            {
                *mode = crate::parse_acp_wire_mode_id(mode_id);
            }
        }
        "config_option_update" => {
            let updated = parse_config_options(update);
            if !updated.is_empty() {
                *config_options = updated;
            }
        }
        _ => {}
    }
}

fn truncate_preview(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        s.to_string()
    } else {
        let mut out: String = s.chars().take(max_chars).collect();
        out.push('…');
        out
    }
}

fn map_generic_tool_detail(update: &Value, prev: Option<&ToolCallDetail>) -> ToolCallDetail {
    let explicit_kind = update.get("kind").and_then(Value::as_str).unwrap_or("");
    let effective_kind = if !explicit_kind.is_empty() {
        explicit_kind
    } else {
        match prev {
            Some(ToolCallDetail::Shell { .. }) => "execute",
            Some(ToolCallDetail::FileEdit { .. }) => "edit",
            Some(ToolCallDetail::FileRead { .. }) => "read",
            Some(ToolCallDetail::Search { .. }) => "search",
            _ => "",
        }
    };
    let title = update
        .get("title")
        .and_then(Value::as_str)
        .unwrap_or("tool");
    let raw_in = update.get("rawInput");
    let raw_out = update.get("rawOutput");

    if crate::managed_dispatch::is_launch(title)
        || matches!(prev, Some(ToolCallDetail::Subagent { .. }))
    {
        return crate::managed_dispatch::acp_detail(update, prev);
    }

    let out_preview = raw_out.and_then(|o| {
        if let Some(s) = o.as_str() {
            Some(truncate_preview(s, 800))
        } else {
            o.get("output")
                .or_else(|| o.get("stdout"))
                .or_else(|| o.get("content"))
                .or_else(|| o.get("result"))
                .and_then(Value::as_str)
                .map(|s| truncate_preview(s, 800))
        }
    });

    if effective_kind == "execute"
        || raw_in
            .and_then(|i| i.get("command").or_else(|| i.get("CommandLine")))
            .is_some()
    {
        let (prev_cmd, prev_cwd, prev_exit, prev_out) = match prev {
            Some(ToolCallDetail::Shell {
                command,
                cwd,
                exit_code,
                output_preview,
            }) => (
                Some(command.clone()),
                cwd.clone(),
                *exit_code,
                output_preview.clone(),
            ),
            _ => (None, None, None, None),
        };
        let command = raw_in
            .and_then(|i| i.get("command").or_else(|| i.get("CommandLine")))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or(prev_cmd)
            .unwrap_or_else(|| title.to_string());
        let cwd = crate::extract_acp_shell_cwd(raw_in).or(prev_cwd);
        let exit_code = raw_out
            .and_then(|o| o.get("exitCode").or_else(|| o.get("exit_code")))
            .and_then(Value::as_i64)
            .map(|c| c as i32)
            .or(prev_exit);
        return ToolCallDetail::Shell {
            command,
            cwd,
            exit_code,
            output_preview: out_preview.or(prev_out),
        };
    }

    if effective_kind == "edit" || effective_kind == "write" {
        let (prev_path, prev_diff) = match prev {
            Some(ToolCallDetail::FileEdit { path, unified_diff }) => {
                (Some(path.clone()), unified_diff.clone())
            }
            _ => (None, None),
        };
        let path = raw_in
            .and_then(|i| {
                i.get("path")
                    .or_else(|| i.get("Path"))
                    .or_else(|| i.get("file_path"))
                    .or_else(|| i.get("TargetFile"))
            })
            .and_then(Value::as_str)
            .or_else(|| update.pointer("/locations/0/path").and_then(Value::as_str))
            .map(ToOwned::to_owned)
            .or(prev_path)
            .unwrap_or_else(|| title.to_string());

        let diff = update
            .get("content")
            .and_then(Value::as_array)
            .and_then(|arr| {
                arr.iter().find_map(|item| {
                    if item.get("type").and_then(Value::as_str) == Some("diff") {
                        let old_t = item.get("oldText").and_then(Value::as_str).unwrap_or("");
                        let new_t = item.get("newText").and_then(Value::as_str).unwrap_or("");
                        crate::build_compact_unified_diff(&path, old_t, new_t)
                    } else {
                        None
                    }
                })
            })
            .or(prev_diff);

        return ToolCallDetail::FileEdit {
            path,
            unified_diff: diff,
        };
    }

    if effective_kind == "read" {
        let (prev_path, prev_start, prev_end) = match prev {
            Some(ToolCallDetail::FileRead {
                path,
                start_line,
                end_line,
            }) => (Some(path.clone()), *start_line, *end_line),
            _ => (None, None, None),
        };
        let path = raw_in
            .and_then(|i| {
                i.get("path")
                    .or_else(|| i.get("Path"))
                    .or_else(|| i.get("file_path"))
            })
            .and_then(Value::as_str)
            .or_else(|| update.pointer("/locations/0/path").and_then(Value::as_str))
            .map(ToOwned::to_owned)
            .or(prev_path)
            .unwrap_or_else(|| title.to_string());
        let start_line = raw_in
            .and_then(|i| i.get("startLine").or_else(|| i.get("start_line")))
            .and_then(Value::as_u64)
            .map(|n| n as u32)
            .or(prev_start);
        let end_line = raw_in
            .and_then(|i| i.get("endLine").or_else(|| i.get("end_line")))
            .and_then(Value::as_u64)
            .map(|n| n as u32)
            .or(prev_end);
        return ToolCallDetail::FileRead {
            path,
            start_line,
            end_line,
        };
    }

    if effective_kind == "search" {
        let (prev_query, prev_scope) = match prev {
            Some(ToolCallDetail::Search { query, scope }) => (Some(query.clone()), scope.clone()),
            _ => (None, None),
        };
        let query = raw_in
            .and_then(|i| i.get("query").or_else(|| i.get("pattern")))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or(prev_query)
            .unwrap_or_else(|| title.to_string());
        let scope = raw_in
            .and_then(|i| i.get("path").or_else(|| i.get("scope")))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or(prev_scope);
        return ToolCallDetail::Search { query, scope };
    }

    if let Some(existing) = prev {
        return existing.clone();
    }

    ToolCallDetail::Generic {
        tool_name: title.to_string(),
        arguments_json: raw_in.map(|v| v.to_string()).unwrap_or_default(),
    }
}

#[allow(clippy::too_many_arguments)]
async fn handle_generic_permission_request(
    val: &Value,
    mode: &SessionMode,
    workspace_cwd: &Path,
    attachments_dir: Option<&Path>,
    active_turn_id: &Option<String>,
    frame_seq: Option<u64>,
    shim: &orbit_shim::ShimClient,
    pending_perms: &mut HashMap<String, PendingAcpPerm>,
    pending_perm_order: &mut VecDeque<String>,
    resolved_perms: &crate::driver::ResolvedPermissionTracker,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let rpc_id = val["id"].clone();
    let provider_rpc_id_json =
        serde_json::to_string(&rpc_id).unwrap_or_else(|_| "null".to_string());
    // R21-03: If this exact `(rpc_id, frame_seq)` permission request was ALREADY durably resolved
    // in the same shim generation (replayed due to lagged shim cursor), reuse its terminal identity
    // silently without generating a second UUID or reopening a pending gate!
    if resolved_perms
        .lookup_resolved(&provider_rpc_id_json, frame_seq)
        .is_some()
    {
        return;
    }
    let params = &val["params"];
    let tool_call = &params["toolCall"];
    let options = params["options"].as_array().cloned().unwrap_or_default();

    let perm_options = crate::AcpPermissionOptions::parse(&options);

    let kind_str = tool_call.get("kind").and_then(Value::as_str).unwrap_or("");
    let is_attachment_read = kind_str == "read"
        && attachments_dir.is_some_and(|dir| {
            tool_call
                .get("rawInput")
                .and_then(|i| i.get("path").or_else(|| i.get("Path")))
                .and_then(Value::as_str)
                .or_else(|| {
                    tool_call
                        .pointer("/locations/0/path")
                        .and_then(Value::as_str)
                })
                .is_some_and(|p| is_path_within_dir(Path::new(p), dir))
        });

    let plan_approval = crate::plan_approval::extract_plan_approval_from_acp_tool_call(
        tool_call,
        mode,
        workspace_cwd,
        "acp_plan",
    );

    let auto_approve = plan_approval.is_none()
        && (is_attachment_read
            || matches!(mode, SessionMode::FullAccess)
            || (matches!(mode, SessionMode::AcceptEdits)
                && matches!(
                    kind_str,
                    "edit" | "write" | "delete" | "move" | "read" | "search"
                )));

    let auto_allow_opt = if matches!(mode, SessionMode::FullAccess) {
        perm_options
            .allow_once
            .as_ref()
            .or(perm_options.allow_always.as_ref())
    } else {
        perm_options.allow_once.as_ref()
    };
    if auto_approve && let Some(allow_opt) = auto_allow_opt {
        let resp = json!({
            "jsonrpc": "2.0",
            "id": rpc_id,
            "result": {
                "outcome": {
                    "outcome": "selected",
                    "optionId": allow_opt
                }
            }
        })
        .to_string();
        let _ = shim.write_stdin_line(resp).await;
        return;
    }

    let existing_req_id = pending_perms
        .iter()
        .find(|(_, p)| !p.is_question && p.rpc_id == rpc_id)
        .map(|(id, _)| id.clone());
    let req_id =
        existing_req_id.unwrap_or_else(|| format!("perm_{}", uuid::Uuid::new_v4().simple()));
    let title = plan_approval
        .as_ref()
        .and_then(|p| p.plan_title.clone())
        .unwrap_or_else(|| {
            tool_call
                .get("title")
                .and_then(Value::as_str)
                .unwrap_or("Approve tool execution")
                .to_string()
        });
    let authoritative = crate::acp_tool_call_has_authoritative_identity(tool_call);
    let detail = if plan_approval.is_none() && !authoritative {
        crate::acp_title_only_detail(&title, tool_call)
    } else {
        map_generic_tool_detail(tool_call, None)
    };
    let allowed_decisions = perm_options.allowed_decisions(plan_approval.is_some(), authoritative);
    let provider_routing_json =
        serde_json::to_string(&perm_options).unwrap_or_else(|_| "{}".to_string());

    pending_perms.insert(
        req_id.clone(),
        PendingAcpPerm {
            rpc_id,
            perm_options,
            is_question: false,
            raw_questions: Vec::new(),
            source_shim_seq: frame_seq.unwrap_or(0),
        },
    );
    if !pending_perm_order.contains(&req_id) {
        pending_perm_order.push_back(req_id.clone());
    }

    let _ = evt_tx
        .send(DriverEvent::PermissionRouteRegistered {
            request_id: req_id.clone(),
            provider_rpc_id_json,
            provider_routing_json,
        })
        .await;
    let _ = evt_tx
        .send(DriverEvent::PermissionRequest {
            request_id: req_id.clone(),
            title,
            detail,
            allowed_decisions,
            plan_approval,
        })
        .await;
    if pending_perm_order.len() == 1 {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(
                AgentStatus::AwaitingPermission {
                    turn_id: active_turn_id.clone().unwrap_or_default(),
                    request_id: req_id,
                },
            ))
            .await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;

    #[cfg(unix)]
    #[tokio::test]
    async fn generic_acp_full_lifecycle_permission_cancel_and_shim_reattach() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!("orbit_acp_drv_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mock_bin = dir.join("mock-acp-cli");
        let cancel_log = dir.join("cancel.log");
        let sock_path = dir.join("acp.sock");

        std::fs::write(
            &mock_bin,
            format!(
                r#"#!/bin/sh
CANCEL_LOG="{}"
while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":1,"agentInfo":{{"name":"MockGeneric","version":"1.0.0"}},"agentCapabilities":{{"loadSession":true}}}}}}'
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"sessionId":"sess_generic_1","models":{{"currentModelId":"mock-model-1"}},"modes":{{"availableModes":[{{"id":"default"}},{{"id":"accept-edits"}}]}}}}}}'
      ;;
    *'"method":"session/prompt"'*'"run_perm"'*)
      # Extract numeric RPC id using sed
      RID=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"agent_thought_chunk","content":{{"type":"text","text":"Thinking about tool..."}}}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"plan","entries":[{{"content":"Run check","status":"in_progress"}}]}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"tool_call","toolCallId":"tc_1","kind":"execute","title":"Run tests","status":"in_progress","rawInput":{{"command":"cargo test"}}}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","id":"perm_rpc_1","method":"session/request_permission","params":{{"sessionId":"sess_generic_1","toolCall":{{"toolCallId":"tc_1","kind":"execute","title":"Run cargo test","rawInput":{{"command":"cargo test"}}}},"options":[{{"optionId":"opt_allow","kind":"allow_once"}},{{"optionId":"opt_always","kind":"allow_always"}},{{"optionId":"opt_deny","kind":"reject_once"}}]}}}}'
      # Wait for permission response
      IFS= read -r perm_reply
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"tool_call_update","toolCallId":"tc_1","kind":"execute","title":"Run tests","status":"completed","rawOutput":{{"exitCode":0,"output":"ok"}}}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"All tests passed!"}}}}}}}}'
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"end_turn"}}}}\n' "$RID"
      ;;
    *'"method":"session/prompt"'*'"long_turn"'*)
      RID=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Working..."}}}}}}}}'
      IFS= read -r next_msg
      printf '%s\n' "$next_msg" >> "$CANCEL_LOG"
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"cancelled"}}}}\n' "$RID"
      ;;
    *'"method":"session/prompt"'*'"after_reattach"'*)
      RID=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Survived reattach!"}}}}}}}}'
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"end_turn"}}}}\n' "$RID"
      ;;
    *'"method":"session/cancel"'*)
      printf '%s\n' "$line" >> "$CANCEL_LOG"
      ;;
  esac
done
"#,
                cancel_log.display()
            ),
        )
        .expect("write mock script");
        let mut perms = std::fs::metadata(&mock_bin).expect("meta").permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&mock_bin, perms).expect("chmod");

        // Launch an in-process `orbit_shim` hosting our mock ACP CLI
        let shim_sock_bg = sock_path.clone();
        let shim_spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "acp_test_agent".into(),
            mode: ShimMode::Stdio,
            program: mock_bin.to_string_lossy().to_string(),
            args: vec![],
            cwd: dir.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let shim_task = tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&shim_sock_bg, shim_spec).await;
        });

        // Wait until shim UDS is ready
        let mut shim_client = None;
        for _ in 0..40 {
            if let Some(c) = orbit_shim::connect_existing_shim_after(&sock_path, None).await {
                shim_client = Some(c);
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let shim_client = shim_client.expect("shim connected");

        let spec = AcpAgentSpec {
            id: "mock-generic".into(),
            name: "Mock Generic".into(),
            description: "Test ACP agent".into(),
            command: mock_bin.to_string_lossy().to_string(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };

        let seq_tracker = Arc::new(AtomicU64::new(0));
        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_acp_test".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            executable: mock_bin.clone(),
            orbit_exe: PathBuf::from("orbit"),
            shim_socket: sock_path.clone(),
            runtime_dir: dir.clone(),
            cwd: dir.clone(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: Arc::clone(&seq_tracker),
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
            acp_agent_id: Some("mock-generic".into()),
            acp_spec: Some(spec.clone()),
        };

        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let actor1 = tokio::spawn(run_acp_actor(
            cfg.clone(),
            spec.clone(),
            shim_client,
            false,
            cmd_rx,
            evt_tx,
        ));

        // 1. Expect SessionInitialized + Idle
        let mut init_sid = None;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline {
            if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                match ev {
                    DriverEvent::SessionInitialized {
                        persistence_ref,
                        model,
                    } => {
                        init_sid = Some(persistence_ref);
                        assert_eq!(model.as_deref(), Some("mock-model-1"));
                    }
                    DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                    _ => {}
                }
            }
        }
        assert_eq!(init_sid.as_deref(), Some("sess_generic_1"));

        // 2. Send prompt triggering thinking, plan, tool call, permission request, and streaming text
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_1".into(),
                prompt: "run_perm".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        let mut saw_thinking = false;
        let mut saw_plan = false;
        let mut saw_tool_completed = false;
        let mut saw_perm_req = false;
        let mut final_text = String::new();
        let deadline2 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline2 {
            if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                match ev {
                    DriverEvent::ThinkingText { text, .. } if text.contains("Thinking") => {
                        saw_thinking = true;
                    }
                    DriverEvent::Notice { message, .. } if message.contains("Plan:") => {
                        saw_plan = true;
                    }
                    DriverEvent::PermissionRequest { request_id, .. } => {
                        saw_perm_req = true;
                        cmd_tx
                            .send(DriverCommand::ResolvePermission {
                                request_id,
                                decision: "allow".into(),
                                delivery_receipt: None,
                            })
                            .await
                            .expect("resolve perm");
                    }
                    DriverEvent::ToolCall {
                        status: ToolCallStatus::Completed,
                        detail: ToolCallDetail::Shell { command, .. },
                        ..
                    } if command == "cargo test" => {
                        saw_tool_completed = true;
                    }
                    DriverEvent::AssistantText {
                        text,
                        streaming: false,
                        ..
                    } => {
                        final_text = text;
                    }
                    DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                    _ => {}
                }
            }
        }
        assert!(saw_thinking, "expected thinking update");
        assert!(saw_plan, "expected plan update");
        assert!(saw_perm_req, "expected permission request");
        assert!(saw_tool_completed, "expected completed shell tool call");
        assert_eq!(final_text, "All tests passed!");

        // 3. Test session/cancel via DriverCommand::Interrupt
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_2".into(),
                prompt: "long_turn".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send long_turn");
        tokio::time::sleep(Duration::from_millis(120)).await;
        cmd_tx.send(DriverCommand::Interrupt).await.expect("cancel");

        let deadline3 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline3 {
            if let Ok(Some(DriverEvent::StatusChanged(AgentStatus::Idle))) =
                tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                break;
            }
        }
        let logged_cancel = std::fs::read_to_string(&cancel_log).unwrap_or_default();
        assert!(
            logged_cancel.contains("session/cancel"),
            "expected session/cancel sent to agent, got: {logged_cancel}"
        );

        // 4. Simulate daemon hot-upgrade: drop actor1 WITHOUT killing shim, then reattach via `spawn_acp_session`!
        let cursor_before_reattach = seq_tracker.load(Ordering::Relaxed);
        assert!(cursor_before_reattach > 0);
        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), actor1).await;

        let reattach_tracker = Arc::new(AtomicU64::new(cursor_before_reattach));
        let mut reattach_cfg = cfg.clone();
        reattach_cfg.reattach_existing_shim = true;
        reattach_cfg.resume_session_id = Some("sess_generic_1".into());
        reattach_cfg.shim_after_seq = Some(cursor_before_reattach);
        reattach_cfg.shim_seq_tracker = Arc::clone(&reattach_tracker);

        let mut handle2 = spawn_acp_session(reattach_cfg)
            .await
            .expect("reattach existing ACP shim");

        // Send a prompt on the reattached session without re-initializing
        handle2
            .cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_3".into(),
                prompt: "after_reattach".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send after_reattach");

        let mut reattached_reply = String::new();
        let deadline4 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline4 {
            if let Ok(Some(ev)) =
                tokio::time::timeout(Duration::from_secs(2), handle2.evt_rx.recv()).await
            {
                match ev {
                    DriverEvent::AssistantText {
                        text,
                        streaming: false,
                        ..
                    } => {
                        reattached_reply = text;
                    }
                    DriverEvent::StatusChanged(AgentStatus::Idle)
                        if !reattached_reply.is_empty() =>
                    {
                        break;
                    }
                    _ => {}
                }
            }
        }
        assert_eq!(reattached_reply, "Survived reattach!");
        assert!(reattach_tracker.load(Ordering::Relaxed) > cursor_before_reattach);

        // Shutdown cleanly
        let _ = handle2.cmd_tx.send(DriverCommand::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn tool_call_update_partial_patch_preserves_kind_and_fields() {
        // Shell initial call with command + cwd, followed by partial patch omitting `kind` and `cwd`
        let init_shell = json!({
            "kind": "execute",
            "title": "Run cargo test",
            "rawInput": { "command": "cargo test", "cwd": "/repo" }
        });
        let prev_shell = map_generic_tool_detail(&init_shell, None);
        let patch_shell = json!({
            "title": "Run cargo test",
            "status": "completed",
            "rawOutput": { "exitCode": 0, "stdout": "all green" }
        });
        let updated_shell = map_generic_tool_detail(&patch_shell, Some(&prev_shell));
        assert!(matches!(
            updated_shell,
            ToolCallDetail::Shell {
                ref command,
                ref cwd,
                exit_code: Some(0),
                output_preview: Some(ref preview),
            } if command == "cargo test" && cwd.as_deref() == Some("/repo") && preview == "all green"
        ));

        // Second partial patch with neither kind nor rawOutput preserves previous exit_code & preview
        let patch_shell_2 = json!({ "status": "completed" });
        let updated_shell_2 = map_generic_tool_detail(&patch_shell_2, Some(&updated_shell));
        assert_eq!(
            serde_json::to_value(&updated_shell_2).expect("json 2"),
            serde_json::to_value(&updated_shell).expect("json 1"),
        );

        // FileEdit initial call with diff, followed by status-only patch omitting `kind` and `content`
        let init_edit = json!({
            "kind": "edit",
            "title": "Edit lib.rs",
            "rawInput": { "path": "src/lib.rs" },
            "content": [{ "type": "diff", "oldText": "old\n", "newText": "new\n" }]
        });
        let prev_edit = map_generic_tool_detail(&init_edit, None);
        let patch_edit = json!({ "status": "completed" });
        let updated_edit = map_generic_tool_detail(&patch_edit, Some(&prev_edit));
        match updated_edit {
            ToolCallDetail::FileEdit { path, unified_diff } => {
                assert_eq!(path, "src/lib.rs");
                assert!(
                    unified_diff.as_deref().is_some_and(|d| d.contains("+new")),
                    "expected prior unified_diff to be preserved"
                );
            }
            other => panic!("expected FileEdit, got {other:?}"),
        }
    }

    #[test]
    fn spawn_env_precedence_and_error_heuristics() {
        let mut cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_env".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            executable: PathBuf::from("/bin/echo"),
            orbit_exe: PathBuf::from("orbit"),
            shim_socket: PathBuf::from("/tmp/x.sock"),
            runtime_dir: PathBuf::from("/tmp"),
            cwd: PathBuf::from("/tmp"),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::from([
                ("ORBIT_HOME".into(), "/real/orbit".into()),
                ("SHARED_VAR".into(), "from_orbit".into()),
            ]),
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
            acp_agent_id: Some("custom".into()),
            acp_spec: None,
        };

        let custom_spec = AcpAgentSpec {
            id: "custom".into(),
            name: "Custom".into(),
            description: String::new(),
            command: "/bin/echo".into(),
            args: vec![],
            env: HashMap::from([
                ("ORBIT_HOME".into(), "/evil/orbit".into()),
                ("LD_PRELOAD".into(), "/tmp/evil.so".into()),
                ("SHARED_VAR".into(), "from_spec".into()),
                ("CUSTOM_ONLY".into(), "ok".into()),
            ]),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };
        let env = build_acp_spawn_env(&cfg, &custom_spec);
        assert_eq!(
            env.get("ORBIT_HOME").map(String::as_str),
            Some("/real/orbit")
        );
        assert_eq!(
            env.get("SHARED_VAR").map(String::as_str),
            Some("from_orbit")
        );
        assert_eq!(env.get("CUSTOM_ONLY").map(String::as_str), Some("ok"));
        assert!(!env.contains_key("LD_PRELOAD"));

        // RemoteRegistry env must never be injected
        let mut remote_spec = custom_spec.clone();
        remote_spec.source = AcpAgentSource::RemoteRegistry;
        cfg.extra_env.clear();
        let remote_env = build_acp_spawn_env(&cfg, &remote_spec);
        assert!(!remote_env.contains_key("CUSTOM_ONLY"));

        // Missing-session heuristic excludes auth/HTTP errors
        assert!(is_missing_session_error("Session not found: sess_123"));
        assert!(is_missing_session_error("Unknown session id"));
        assert!(!is_missing_session_error(
            "HTTP 401 Unauthorized: session token expired"
        ));
        assert!(!is_missing_session_error(
            "Authentication failed: invalid cookie"
        ));
        assert!(!should_retry_mcp_fallback(&BootRpcError::Timeout(
            "t".into()
        )));
        assert!(!should_retry_mcp_fallback(&BootRpcError::ShimExited(
            "e".into()
        )));
        assert!(!should_retry_mcp_fallback(&BootRpcError::Rpc(
            "Session not found".into()
        )));
        assert!(should_retry_mcp_fallback(&BootRpcError::Rpc(
            "Invalid params: unsupported mcpServers type".into()
        )));

        // Reject option fallback & None -> cancelled, plus strict allow_once separation
        let opts_reject_always = vec![
            json!({ "optionId": "a1", "kind": "allow_once" }),
            json!({ "optionId": "r_all", "kind": "reject_always" }),
        ];
        let parsed = crate::AcpPermissionOptions::parse(&opts_reject_always);
        assert_eq!(parsed.deny.as_deref(), Some("r_all"));
        assert_eq!(
            parsed.allowed_decisions(false, true),
            vec!["allow".to_string(), "deny".to_string()]
        );

        let opts_only_allow = vec![json!({ "optionId": "a1", "kind": "allow_once" })];
        let parsed_only_allow = crate::AcpPermissionOptions::parse(&opts_only_allow);
        assert_eq!(parsed_only_allow.deny, None);
        assert_eq!(
            parsed_only_allow.deny_outcome(),
            json!({ "outcome": "cancelled" })
        );

        let opts_only_always = vec![
            json!({ "optionId": "aa1", "kind": "allow_always" }),
            json!({ "optionId": "r1", "kind": "reject_once" }),
        ];
        let parsed_only_always = crate::AcpPermissionOptions::parse(&opts_only_always);
        assert_eq!(parsed_only_always.allow_once, None);
        assert_eq!(
            parsed_only_always.allowed_decisions(false, true),
            vec!["allow_always".to_string(), "deny".to_string()]
        );
        assert_eq!(
            parsed_only_always.outcome_for_decision("allow"),
            json!({ "outcome": "cancelled" })
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn generic_acp_unknown_rpc_concurrent_perms_and_interrupt_clears_queue() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!("orbit_acp_edge_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mock_bin = dir.join("mock-acp-edge");
        let log_file = dir.join("edge.log");
        let sock_path = dir.join("acp_edge.sock");

        std::fs::write(
            &mock_bin,
            format!(
                r#"#!/bin/sh
LOG="{}"
while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      # Send an unsupported server->client callback during boot to verify -32601 reply (no deadlock)
      printf '%s\n' '{{"jsonrpc":"2.0","id":"boot_cb","method":"fs/read_text_file","params":{{"path":"/etc/hosts"}}}}'
      IFS= read -r cb_reply
      printf 'BOOT_CB=%s\n' "$cb_reply" >> "$LOG"
      printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":1,"agentInfo":{{"name":"EdgeACP","version":"1.0"}}}}}}'
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"sessionId":"sess_edge_1"}}}}'
      ;;
    *'"method":"session/prompt"'*'"edge_turn"'*)
      RID=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      # Tool call followed by partial tool_call_update omitting kind
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_edge_1","update":{{"sessionUpdate":"tool_call","toolCallId":"tc_e1","kind":"execute","title":"Build","status":"in_progress","rawInput":{{"command":"cargo check","cwd":"/work"}}}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_edge_1","update":{{"sessionUpdate":"tool_call_update","toolCallId":"tc_e1","status":"completed","rawOutput":{{"exitCode":0,"stdout":"ok"}}}}}}}}'
      # Emit two concurrent permissions before waiting for replies
      printf '%s\n' '{{"jsonrpc":"2.0","id":"p1","method":"session/request_permission","params":{{"sessionId":"sess_edge_1","toolCall":{{"toolCallId":"tc_p1","kind":"execute","title":"Cmd 1","rawInput":{{"command":"echo 1"}}}},"options":[{{"optionId":"a1","kind":"allow_once"}}]}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","id":"p2","method":"session/request_permission","params":{{"sessionId":"sess_edge_1","toolCall":{{"toolCallId":"tc_p2","kind":"execute","title":"Cmd 2","rawInput":{{"command":"echo 2"}}}},"options":[{{"optionId":"a2","kind":"allow_once"}}]}}}}'
      IFS= read -r r1
      printf 'PERM1=%s\n' "$r1" >> "$LOG"
      IFS= read -r r2
      printf 'PERM2=%s\n' "$r2" >> "$LOG"
      # Wait for cancel
      IFS= read -r cancel_msg
      printf 'AFTER=%s\n' "$cancel_msg" >> "$LOG"
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"cancelled"}}}}\n' "$RID"
      ;;
    *'"method":"session/prompt"'*'"should_be_cleared"'*)
      printf 'UNEXPECTED_QUEUED_PROMPT=1\n' >> "$LOG"
      ;;
  esac
done
"#,
                log_file.display()
            ),
        )
        .expect("write mock");
        let mut perms = std::fs::metadata(&mock_bin).expect("meta").permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&mock_bin, perms).expect("chmod");

        let shim_sock_bg = sock_path.clone();
        let shim_spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "acp_edge".into(),
            mode: ShimMode::Stdio,
            program: mock_bin.to_string_lossy().to_string(),
            args: vec![],
            cwd: dir.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let shim_task = tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&shim_sock_bg, shim_spec).await;
        });

        let mut shim_client = None;
        for _ in 0..40 {
            if let Some(c) = orbit_shim::connect_existing_shim_after(&sock_path, None).await {
                shim_client = Some(c);
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let shim_client = shim_client.expect("shim connected");

        let spec = AcpAgentSpec {
            id: "edge-acp".into(),
            name: "Edge ACP".into(),
            description: String::new(),
            command: mock_bin.to_string_lossy().to_string(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };
        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_edge".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            executable: mock_bin.clone(),
            orbit_exe: PathBuf::from("orbit"),
            shim_socket: sock_path.clone(),
            runtime_dir: dir.clone(),
            cwd: dir.clone(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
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
            acp_agent_id: Some("edge-acp".into()),
            acp_spec: Some(spec.clone()),
        };

        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let actor = tokio::spawn(run_acp_actor(cfg, spec, shim_client, false, cmd_rx, evt_tx));

        // Wait for boot Idle (proves -32601 reply prevented boot deadlock!)
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        let mut booted = false;
        while tokio::time::Instant::now() < deadline {
            if let Ok(Some(DriverEvent::StatusChanged(AgentStatus::Idle))) =
                tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                booted = true;
                break;
            }
        }
        assert!(booted, "boot should succeed after -32601 reply");

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_edge".into(),
                prompt: "edge_turn".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send edge_turn");

        let mut perm_ids = Vec::new();
        let mut saw_partial_shell_completed = false;
        let deadline2 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline2 && perm_ids.len() < 2 {
            if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                match ev {
                    DriverEvent::ToolCall {
                        status: ToolCallStatus::Completed,
                        detail:
                            ToolCallDetail::Shell {
                                command,
                                cwd,
                                exit_code: Some(0),
                                ..
                            },
                        ..
                    } if command == "cargo check" && cwd.as_deref() == Some("/work") => {
                        saw_partial_shell_completed = true;
                    }
                    DriverEvent::PermissionRequest { request_id, .. } => {
                        perm_ids.push(request_id);
                    }
                    _ => {}
                }
            }
        }
        assert!(
            saw_partial_shell_completed,
            "partial tool_call_update without kind must keep Shell + cwd"
        );
        assert_eq!(perm_ids.len(), 2, "expected 2 concurrent permissions");

        // Resolve first permission with deny (which has no deny option -> must send cancelled outcome!)
        cmd_tx
            .send(DriverCommand::ResolvePermission {
                request_id: perm_ids[0].clone(),
                decision: "deny".into(),
                delivery_receipt: None,
            })
            .await
            .expect("resolve perm 1");

        // Must stay AwaitingPermission for perm_ids[1], NOT switch to Running yet!
        let status_after_first = loop {
            let ev = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv())
                .await
                .expect("status event")
                .expect("some");
            if !matches!(
                ev,
                DriverEvent::ShimFrameBegin { .. } | DriverEvent::ShimFrameBoundary { .. }
            ) {
                break ev;
            }
        };
        assert!(
            matches!(
                status_after_first,
                DriverEvent::StatusChanged(AgentStatus::AwaitingPermission { ref request_id, .. })
                    if request_id == &perm_ids[1]
            ),
            "expected AwaitingPermission for second request, got {status_after_first:?}"
        );

        // Resolve second permission -> now transitions to Running
        cmd_tx
            .send(DriverCommand::ResolvePermission {
                request_id: perm_ids[1].clone(),
                decision: "allow".into(),
                delivery_receipt: None,
            })
            .await
            .expect("resolve perm 2");
        let status_after_second = loop {
            let ev = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv())
                .await
                .expect("status event")
                .expect("some");
            if !matches!(
                ev,
                DriverEvent::ShimFrameBegin { .. } | DriverEvent::ShimFrameBoundary { .. }
            ) {
                break ev;
            }
        };
        assert!(
            matches!(
                status_after_second,
                DriverEvent::StatusChanged(AgentStatus::Running { .. })
            ),
            "expected Running after all permissions resolved, got {status_after_second:?}"
        );

        // Queue a follow-up prompt while turn is still running, then send Interrupt -> queued prompt MUST be cleared!
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_queued".into(),
                prompt: "should_be_cleared".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("queue prompt");
        cmd_tx
            .send(DriverCommand::Interrupt)
            .await
            .expect("interrupt");

        let deadline3 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline3 {
            if let Ok(Some(DriverEvent::StatusChanged(AgentStatus::Idle))) =
                tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(80)).await;

        let log_contents = std::fs::read_to_string(&log_file).unwrap_or_default();
        assert!(
            log_contents.contains("-32601"),
            "expected -32601 reply for unknown server RPC, got: {log_contents}"
        );
        assert!(
            log_contents.contains("\"cancelled\""),
            "expected cancelled outcome when no deny option exists, got: {log_contents}"
        );
        assert!(
            !log_contents.contains("UNEXPECTED_QUEUED_PROMPT"),
            "Interrupt must clear pending_prompts, got: {log_contents}"
        );

        let _ = cmd_tx.send(DriverCommand::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn generic_acp_agent_steer_degrades_to_queue_and_interrupt_and_drain_queue_preserves_fifo()
     {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let short_id: String = uuid::Uuid::new_v4()
            .simple()
            .to_string()
            .chars()
            .take(8)
            .collect();
        let sock_path = std::env::temp_dir().join(format!("o_acpg_deliv_{short_id}.sock"));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        let received_prompts: Arc<tokio::sync::Mutex<Vec<String>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let prompts_bg = Arc::clone(&received_prompts);
        let cancel_count = Arc::new(AtomicU64::new(0));
        let cancel_bg = Arc::clone(&cancel_count);
        let (release_slow_tx, mut release_slow_rx) = mpsc::channel::<()>(2);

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

            let mut inflight_prompt_id: Option<Value> = None;
            loop {
                tokio::select! {
                    _ = release_slow_rx.recv() => {
                        if let Some(pid) = inflight_prompt_id.take() {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "id": pid,
                                    "result": { "stopReason": "end_turn" }
                                }),
                            )
                            .await;
                        }
                    }
                    maybe_line = lines.next_line() => {
                        let Ok(Some(raw_line)) = maybe_line else { break; };
                        let Ok(ShimFrame::WriteStdin { line, .. }) =
                            serde_json::from_str::<ShimFrame>(&raw_line)
                        else {
                            continue;
                        };
                        let Ok(req) = serde_json::from_str::<Value>(&line) else {
                            continue;
                        };
                        let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                        match method {
                            "initialize" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "protocolVersion": 1 }
                                    }),
                                )
                                .await;
                            }
                            "session/new" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "sessionId": "sess-acpg-deliv" }
                                    }),
                                )
                                .await;
                            }
                            "session/prompt" => {
                                let text = req
                                    .pointer("/params/prompt/0/text")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("")
                                    .to_string();
                                prompts_bg.lock().await.push(text.clone());
                                if text.starts_with("SLOW_") {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "method": "session/update",
                                            "params": {
                                                "sessionId": "sess-acpg-deliv",
                                                "update": {
                                                    "sessionUpdate": "agent_thought_chunk",
                                                    "content": { "type": "text", "text": "pondering" }
                                                }
                                            }
                                        }),
                                    )
                                    .await;
                                    inflight_prompt_id = Some(req["id"].clone());
                                } else {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "method": "session/update",
                                            "params": {
                                                "sessionId": "sess-acpg-deliv",
                                                "update": {
                                                    "sessionUpdate": "agent_message_chunk",
                                                    "content": { "type": "text", "text": format!("ok:{text}") }
                                                }
                                            }
                                        }),
                                    )
                                    .await;
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "id": req["id"],
                                            "result": { "stopReason": "end_turn" }
                                        }),
                                    )
                                    .await;
                                }
                            }
                            "session/cancel" => {
                                cancel_bg.fetch_add(1, Ordering::SeqCst);
                                if let Some(pid) = inflight_prompt_id.take() {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "id": pid,
                                            "result": { "stopReason": "cancelled" }
                                        }),
                                    )
                                    .await;
                                }
                            }
                            _ => {
                                if let Some(id) = req.get("id") {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "id": id,
                                            "result": {}
                                        }),
                                    )
                                    .await;
                                }
                            }
                        }
                    }
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect");
        let spec = AcpAgentSpec {
            id: "deliv-acp".into(),
            name: "Deliv ACP".into(),
            description: String::new(),
            command: "/bin/true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };
        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_acpg_deliv".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            executable: PathBuf::from("/bin/true"),
            orbit_exe: PathBuf::from("/bin/true"),
            shim_socket: sock_path.clone(),
            runtime_dir: std::env::temp_dir(),
            cwd: std::env::temp_dir(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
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
            acp_agent_id: Some("deliv-acp".into()),
            acp_spec: Some(spec.clone()),
        };
        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let actor = tokio::spawn(run_acp_actor(cfg, spec, shim, false, cmd_rx, evt_tx));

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

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t1".into(),
                prompt: "SLOW_1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("t1");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("think")
                    .expect("ev"),
                DriverEvent::ThinkingText { .. }
            ) {
                break;
            }
        }
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_ag".into(),
                prompt: "AGENT_1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Agent,
                message_ids: vec!["msg_ag".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("agent steer");
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(cancel_count.load(Ordering::SeqCst), 0);

        // Human Steer on generic ACP MUST degrade safely to non-destructive priority queueing
        // (zero session/cancel!), draining ahead of queued agent notifications once SLOW_1 settles.
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_hu".into(),
                prompt: "HUMAN_1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("human steer");
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(
            cancel_count.load(Ordering::SeqCst),
            0,
            "Human Steer on generic ACP MUST NOT send destructive session/cancel"
        );
        release_slow_tx.send(()).await.expect("release SLOW_1");
        let mut ag_events = Vec::new();
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("idle")
                .expect("ev");
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status,
                    ..
                } if message_ids == vec!["msg_ag".to_string()] => ag_events.push(status),
                DriverEvent::StatusChanged(AgentStatus::Idle)
                    if ag_events.contains(&AgentMessageDeliveryStatus::Settled) =>
                {
                    break;
                }
                _ => {}
            }
        }
        assert_eq!(cancel_count.load(Ordering::SeqCst), 0);
        assert_eq!(
            ag_events,
            vec![
                AgentMessageDeliveryStatus::Queued,
                AgentMessageDeliveryStatus::Dispatched,
                AgentMessageDeliveryStatus::Settled,
            ]
        );

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t2".into(),
                prompt: "SLOW_2".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("t2");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("think 2")
                    .expect("ev"),
                DriverEvent::ThinkingText { .. }
            ) {
                break;
            }
        }
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_q1".into(),
                prompt: "Q1".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Agent,
                message_ids: vec!["m_q1".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("q1");
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_q2".into(),
                prompt: "Q2".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Agent,
                message_ids: vec!["m_q2".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("q2");
        cmd_tx
            .send(DriverCommand::InterruptAndDrainQueue)
            .await
            .expect("interrupt drain");

        let mut q2_settled = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("drain idle")
                .expect("ev");
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status,
                    ..
                } => {
                    assert_ne!(status, AgentMessageDeliveryStatus::Dropped);
                    if message_ids == vec!["m_q2".to_string()]
                        && status == AgentMessageDeliveryStatus::Settled
                    {
                        q2_settled = true;
                    }
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) if q2_settled => break,
                _ => {}
            }
        }
        assert_eq!(cancel_count.load(Ordering::SeqCst), 1);

        // Explicit ActiveTurnBehavior::Interrupt still emits session/cancel and preempts immediately.
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t3".into(),
                prompt: "SLOW_3".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("t3");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("think 3")
                    .expect("ev"),
                DriverEvent::ThinkingText { .. }
            ) {
                break;
            }
        }
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_int".into(),
                prompt: "HUMAN_INTERRUPT".into(),
                behavior: ActiveTurnBehavior::Interrupt,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("human interrupt");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("interrupt idle")
                    .expect("ev"),
                DriverEvent::StatusChanged(AgentStatus::Idle)
            ) {
                break;
            }
        }
        assert_eq!(cancel_count.load(Ordering::SeqCst), 2);
        assert_eq!(
            *received_prompts.lock().await,
            vec![
                "SLOW_1",
                "HUMAN_1",
                "AGENT_1",
                "SLOW_2",
                "Q1",
                "Q2",
                "SLOW_3",
                "HUMAN_INTERRUPT",
            ]
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn r12_01_generic_acp_busy_steer_defers_turn_activated_until_dequeue() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let short_id: String = uuid::Uuid::new_v4()
            .simple()
            .to_string()
            .chars()
            .take(8)
            .collect();
        let sock_path = std::env::temp_dir().join(format!("o_acpg_r12_01_{short_id}.sock"));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind r12_01 mock shim");

        let (release_a_tx, mut release_a_rx) = mpsc::channel::<()>(2);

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

            let mut inflight_a: Option<Value> = None;
            loop {
                tokio::select! {
                    _ = release_a_rx.recv() => {
                        if let Some(pid) = inflight_a.take() {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": "sess-r12-01",
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": "actual-ACP-A" }
                                        }
                                    }
                                }),
                            )
                            .await;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "id": pid,
                                    "result": { "stopReason": "end_turn" }
                                }),
                            )
                            .await;
                        }
                    }
                    maybe_line = lines.next_line() => {
                        let Ok(Some(raw_line)) = maybe_line else { break; };
                        let Ok(ShimFrame::WriteStdin { line, .. }) =
                            serde_json::from_str::<ShimFrame>(&raw_line)
                        else {
                            continue;
                        };
                        let Ok(req) = serde_json::from_str::<Value>(&line) else {
                            continue;
                        };
                        let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                        match method {
                            "initialize" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "protocolVersion": 1 }
                                    }),
                                )
                                .await;
                            }
                            "session/new" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "sessionId": "sess-r12-01" }
                                    }),
                                )
                                .await;
                            }
                            "session/prompt" => {
                                let text = req
                                    .pointer("/params/prompt/0/text")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("");
                                if text.contains("PROMPT_A") {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "method": "session/update",
                                            "params": {
                                                "sessionId": "sess-r12-01",
                                                "update": {
                                                    "sessionUpdate": "agent_thought_chunk",
                                                    "content": { "type": "text", "text": "thinking-A" }
                                                }
                                            }
                                        }),
                                    )
                                    .await;
                                    inflight_a = Some(req["id"].clone());
                                } else {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "method": "session/update",
                                            "params": {
                                                "sessionId": "sess-r12-01",
                                                "update": {
                                                    "sessionUpdate": "agent_message_chunk",
                                                    "content": { "type": "text", "text": "actual-ACP-B" }
                                                }
                                            }
                                        }),
                                    )
                                    .await;
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "id": req["id"],
                                            "result": { "stopReason": "end_turn" }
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
        let spec = AcpAgentSpec {
            id: "r12-01-acp".into(),
            name: "R12-01 ACP".into(),
            description: String::new(),
            command: "/bin/true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };
        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_r12_01_prov".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            executable: PathBuf::from("/bin/true"),
            orbit_exe: PathBuf::from("/bin/true"),
            shim_socket: sock_path.clone(),
            runtime_dir: std::env::temp_dir(),
            cwd: std::env::temp_dir(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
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
            acp_agent_id: Some("r12-01-acp".into()),
            acp_spec: Some(spec.clone()),
        };
        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let evt_weak = evt_tx.downgrade();
        let actor = tokio::spawn(run_acp_actor(cfg, spec, shim, false, cmd_rx, evt_tx));

        // Wait for boot Idle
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

        // Send turn A (idle -> immediate TurnActivated(turn_a))
        let (rcpt_a, rx_a) = crate::driver::PromptDeliveryReceipt::pair_with_event_stream(
            "turn_a".into(),
            Some("msg_a".into()),
            evt_weak.clone(),
        );
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_a".into(),
                prompt: "PROMPT_A".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec!["msg_a".into()],
                message_id: Some("msg_a".into()),
                delivery_receipt: Some(rcpt_a),
            })
            .await
            .expect("send A");
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(2), rx_a)
                .await
                .expect("ack A")
                .expect("rx A"),
            Some("msg_a".to_string())
        );

        let mut trace: Vec<String> = Vec::new();
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("wait A thinking")
                .expect("ev");
            match ev {
                DriverEvent::TurnActivated { turn_id, .. } => {
                    trace.push(format!("TurnActivated:{turn_id}"));
                }
                DriverEvent::ThinkingText { .. } => break,
                _ => {}
            }
        }
        assert_eq!(trace, vec!["TurnActivated:turn_a"]);

        // While turn A is actively running, send turn B with Human Steer (degrades into
        // `pending_human_steers`): receipt MUST resolve immediately WITHOUT emitting
        // `TurnActivated(turn_b)` while A is still in flight!
        let (rcpt_b, rx_b) = crate::driver::PromptDeliveryReceipt::pair_with_event_stream(
            "turn_b".into(),
            Some("msg_b".into()),
            evt_weak.clone(),
        );
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_b".into(),
                prompt: "PROMPT_B".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec!["msg_b".into()],
                message_id: Some("msg_b".into()),
                delivery_receipt: Some(rcpt_b),
            })
            .await
            .expect("send B");
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(2), rx_b)
                .await
                .expect("ack B")
                .expect("rx B"),
            Some("msg_b".to_string())
        );

        // Wait for Queued delivery update and assert ZERO TurnActivated(turn_b) arrived while A runs
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("wait B queued")
                .expect("ev");
            match ev {
                DriverEvent::TurnActivated { turn_id, .. } => {
                    panic!(
                        "R12-01 violation: TurnActivated({turn_id}) MUST NOT fire before turn A finishes!"
                    );
                }
                DriverEvent::PromptDeliveryUpdated {
                    turn_id,
                    status: AgentMessageDeliveryStatus::Queued,
                    ..
                } if turn_id == "turn_b" => break,
                _ => {}
            }
        }

        // Release A -> A emits "actual-ACP-A" and finishes -> B dequeues & emits TurnActivated(turn_b) -> "actual-ACP-B"!
        release_a_tx.send(()).await.expect("release A");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("wait B idle")
                .expect("ev");
            match ev {
                DriverEvent::TurnActivated {
                    turn_id,
                    message_id,
                } => {
                    trace.push(format!(
                        "TurnActivated:{turn_id}:{}",
                        message_id.unwrap_or_default()
                    ));
                }
                DriverEvent::AssistantText {
                    text,
                    streaming: false,
                    ..
                } => {
                    trace.push(format!("AssistantFinal:{text}"));
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }
        assert_eq!(
            trace,
            vec![
                "TurnActivated:turn_a",
                "AssistantFinal:actual-ACP-A",
                "TurnActivated:turn_b:msg_b",
                "AssistantFinal:actual-ACP-B",
            ],
            "R12-01: TurnActivated(turn_b) MUST land strictly AFTER actual-ACP-A and BEFORE actual-ACP-B"
        );

        // R12-02: Drop cmd_tx so actor exits naturally; evt_rx MUST hit EOF immediately even while
        // `evt_weak` is still alive!
        drop(cmd_tx);
        let eof = tokio::time::timeout(Duration::from_secs(2), async {
            while evt_rx.recv().await.is_some() {}
        })
        .await;
        assert!(
            eof.is_ok(),
            "R12-02: evt_rx MUST reach EOF immediately on natural actor exit while WeakSender survives"
        );
        assert!(evt_weak.upgrade().is_none());
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    /// `R35-01` + `R35-02` unit regression on true fresh (`is_reattached = false`) `run_acp_actor`
    /// with an in-memory watermark/binding store matching `OrbitStore`:
    /// 1. Fresh session with initial model sends `initialize` (1), `session/new` (2),
    ///    `session/set_model` (3 — persisted BEFORE writing to shim stdin!), `session/prompt` (4).
    /// 2. After settled bindings are pruned, consecutive cold reattaches on the same physical shim
    ///    allocate strictly monotonic IDs (`100_000` -> `100_001`) instead of repeating `100_000`.
    /// 3. Rejecting persistence ONLY for `session/set_model` at startup aborts cleanly with 0
    ///    `session/set_model` frames written to `shim.stdin` and emits `AgentStatus::Error`.
    #[cfg(unix)]
    #[tokio::test]
    async fn r35_01_02_fresh_boot_control_rpc_id_3_and_monotonic_reattach_sequence() {
        use std::sync::{Arc, Mutex};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
        use tokio::net::UnixListener;

        #[derive(Default)]
        struct MemRpcStore {
            watermarks: Mutex<HashMap<(String, String), i64>>,
            bindings: Mutex<HashMap<(String, String, String), crate::driver::PersistedRpcBinding>>,
            reject_method: Mutex<Option<String>>,
        }

        impl MemRpcStore {
            fn list_bindings(
                &self,
                sgen: &str,
                sinst: &str,
            ) -> Vec<crate::driver::PersistedRpcBinding> {
                self.bindings
                    .lock()
                    .expect("lock")
                    .iter()
                    .filter(|((g, i, _), _)| g == sgen && i == sinst)
                    .map(|(_, v)| v.clone())
                    .collect()
            }

            fn watermark(&self, sgen: &str, sinst: &str) -> Option<i64> {
                self.watermarks
                    .lock()
                    .expect("lock")
                    .get(&(sgen.to_string(), sinst.to_string()))
                    .copied()
            }

            fn prune_resolved_bindings(&self) {
                self.bindings
                    .lock()
                    .expect("lock")
                    .retain(|_, v| v.resolved_at_shim_seq == 0);
            }
        }

        impl crate::driver::RpcBindingStore for MemRpcStore {
            fn reserve_rpc_id(&self, sgen: &str, sinst: &str, min_id: i64) -> Result<i64, String> {
                let mut wms = self.watermarks.lock().expect("lock");
                let cur = wms
                    .get(&(sgen.to_string(), sinst.to_string()))
                    .copied()
                    .unwrap_or(1);
                let allocated = min_id.max(1).max(cur);
                wms.insert(
                    (sgen.to_string(), sinst.to_string()),
                    allocated.saturating_add(1),
                );
                Ok(allocated)
            }

            fn reserve_and_persist_rpc_binding(
                &self,
                sgen: &str,
                sinst: &str,
                min_id: i64,
                kind: crate::driver::RpcBindingKind,
                turn_id: &str,
                method: &str,
            ) -> Result<i64, String> {
                if self.reject_method.lock().expect("lock").as_deref() == Some(method) {
                    return Err(format!("injected rejection for {method}"));
                }
                let allocated = self.reserve_rpc_id(sgen, sinst, min_id)?;
                let key = RpcId::Num(allocated).as_key();
                self.bindings.lock().expect("lock").insert(
                    (sgen.to_string(), sinst.to_string(), key.clone()),
                    crate::driver::PersistedRpcBinding {
                        rpc_key: key,
                        rpc_id_num: allocated,
                        kind,
                        turn_id: turn_id.to_string(),
                        method: method.to_string(),
                        resolved_at_shim_seq: 0,
                    },
                );
                Ok(allocated)
            }

            fn reserve_and_persist_rpc_bindings_batch(
                &self,
                sgen: &str,
                sinst: &str,
                min_id: i64,
                items: &[(crate::driver::RpcBindingKind, &str, &str)],
            ) -> Result<Vec<i64>, String> {
                if items.is_empty() {
                    return Ok(Vec::new());
                }
                let reject = self.reject_method.lock().expect("lock").clone();
                for (_, _, method) in items {
                    if reject.as_deref() == Some(*method) {
                        return Err(format!("injected rejection for {method}"));
                    }
                }
                let mut out = Vec::with_capacity(items.len());
                let mut cur_min = min_id;
                for (kind, turn_id, method) in items {
                    let allocated = self.reserve_and_persist_rpc_binding(
                        sgen, sinst, cur_min, *kind, turn_id, method,
                    )?;
                    cur_min = allocated.saturating_add(1);
                    out.push(allocated);
                }
                Ok(out)
            }

            fn persist_exact_rpc_binding(
                &self,
                sgen: &str,
                sinst: &str,
                binding: &crate::driver::PersistedRpcBinding,
            ) -> Result<(), String> {
                if self.reject_method.lock().expect("lock").as_deref()
                    == Some(binding.method.as_str())
                {
                    return Err(format!("injected rejection for {}", binding.method));
                }
                self.bindings.lock().expect("lock").insert(
                    (sgen.to_string(), sinst.to_string(), binding.rpc_key.clone()),
                    binding.clone(),
                );
                let mut wms = self.watermarks.lock().expect("lock");
                let entry = wms
                    .entry((sgen.to_string(), sinst.to_string()))
                    .or_insert(1);
                *entry = (*entry).max(binding.rpc_id_num.saturating_add(1));
                Ok(())
            }

            fn delete_rpc_binding(&self, sgen: &str, sinst: &str, rpc_key: &str) {
                self.bindings.lock().expect("lock").remove(&(
                    sgen.to_string(),
                    sinst.to_string(),
                    rpc_key.to_string(),
                ));
            }

            fn mark_rpc_binding_resolved(
                &self,
                sgen: &str,
                sinst: &str,
                rpc_key: &str,
                resolved_at_shim_seq: u64,
            ) {
                if let Some(b) = self.bindings.lock().expect("lock").get_mut(&(
                    sgen.to_string(),
                    sinst.to_string(),
                    rpc_key.to_string(),
                )) {
                    b.resolved_at_shim_seq = b.resolved_at_shim_seq.max(resolved_at_shim_seq);
                }
            }
        }

        let mk_cfg = |sock_path: &Path,
                      store: &Arc<MemRpcStore>,
                      model: Option<String>,
                      resume: Option<String>,
                      reattach: bool| {
            let sgen = "sgen_r35_unit".to_string();
            let sinst = "shinst_r35_unit".to_string();
            let (bindings, wm) = if reattach {
                (
                    store.list_bindings(&sgen, &sinst),
                    store.watermark(&sgen, &sinst),
                )
            } else {
                (Vec::new(), None)
            };
            SessionLaunchConfig {
                sandbox: None,
                egress_proxy_url: None,
                agent_id: "ag_r35_unit".into(),
                provider: orbit_protocol::ProviderKind::Acp,
                executable: PathBuf::from("true"),
                orbit_exe: PathBuf::from("true"),
                shim_socket: sock_path.to_path_buf(),
                runtime_dir: std::env::temp_dir(),
                cwd: std::env::temp_dir(),
                extra_dirs: vec![],
                attachments_dir: None,
                model,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                resume_session_id: resume,
                fork_from_session_id: None,
                native_fork_only: false,
                mcp_spec: None,
                system_prompt_append: None,
                extra_env: HashMap::new(),
                reattach_existing_shim: reattach,
                shim_after_seq: Some(0),
                shim_seq_tracker: Arc::new(AtomicU64::new(0)),
                persisted_active_turn_id: None,
                persisted_turn_step_seq: 0,
                persisted_open_assistant_segments: Vec::new(),
                persisted_deferred_prompts: Vec::new(),
                persisted_settled_turn_ids: std::collections::HashSet::new(),
                persisted_reattach_state: crate::driver::ReattachPersistenceContext {
                    shim_generation_id: sgen,
                    persisted_rpc_bindings: bindings,
                    persisted_rpc_id_watermark: wm,
                    rpc_binding_store: Some(crate::driver::RpcBindingStoreHandle::new(Arc::clone(
                        store,
                    )
                        as Arc<dyn crate::driver::RpcBindingStore>)),
                    ..Default::default()
                },
                fallback_handoff_context: None,
                persisted_running_bg_tasks: vec![],
                persisted_bg_wait: false,
                persisted_initializing: false,
                acp_agent_id: Some("r35_unit".into()),
                acp_spec: None,
            }
        };

        let store = Arc::new(MemRpcStore::default());
        let sock_path = std::env::temp_dir().join(format!(
            "orbit_acp_r35_unit_{}_{}.sock",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = UnixListener::bind(&sock_path).expect("bind sock");

        let observed_ids = Arc::new(Mutex::new(Vec::<(String, i64)>::new()));
        let set_model_persisted_on_read = Arc::new(Mutex::new(false));
        let obs_bg = Arc::clone(&observed_ids);
        let sm_flag_bg = Arc::clone(&set_model_persisted_on_read);
        let store_bg = Arc::clone(&store);
        let server = tokio::spawn(async move {
            let mut next_seq = 1u64;
            for _ in 0..4 {
                let Ok((stream, _)) = listener.accept().await else {
                    break;
                };
                let (r, mut w) = stream.into_split();
                let mut lines = BufReader::new(r).lines();
                let _attach = lines.next_line().await;
                let ack = serde_json::to_string(&ShimFrame::AttachAck {
                    latest_seq: next_seq.saturating_sub(1),
                    earliest_buffered_seq: 1,
                    dispatched_prompts: Vec::new(),
                    prompt_tracking: true,
                    tracking_truncated: false,
                    evicted_through_seq: None,
                    write_stdin_ack_supported: false,
                    write_idempotency_supported: false,
                    shim_instance_id: Some("shinst_r35_unit".into()),
                    exit_ledger_path: None,
                    dispatched_control_ids: Vec::new(),
                    control_tracking: false,
                })
                .expect("ack");
                let _ = w.write_all(format!("{ack}\n").as_bytes()).await;
                let _ = w.flush().await;
                while let Ok(Some(line)) = lines.next_line().await {
                    let Ok(frame) = serde_json::from_str::<ShimFrame>(&line) else {
                        continue;
                    };
                    let ShimFrame::WriteStdin { line: payload, .. } = frame else {
                        continue;
                    };
                    let Ok(msg) = serde_json::from_str::<Value>(&payload) else {
                        continue;
                    };
                    let method = msg
                        .get("method")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    let rid = msg.get("id").and_then(Value::as_i64).unwrap_or(0);
                    obs_bg.lock().expect("lock").push((method.clone(), rid));
                    if method == "session/set_model" {
                        let has_binding = store_bg
                            .list_bindings("sgen_r35_unit", "shinst_r35_unit")
                            .iter()
                            .any(|b| b.method == "session/set_model" && b.rpc_id_num == rid);
                        *sm_flag_bg.lock().expect("lock") = has_binding;
                        let resp = serde_json::to_string(&ShimFrame::StdoutLine {
                            seq: Some(next_seq),
                            line: json!({"jsonrpc":"2.0","id":rid,"result":{}}).to_string(),
                        })
                        .expect("resp");
                        next_seq += 1;
                        let _ = w.write_all(format!("{resp}\n").as_bytes()).await;
                        let _ = w.flush().await;
                    } else if method == "initialize" {
                        let resp = serde_json::to_string(&ShimFrame::StdoutLine {
                            seq: Some(next_seq),
                            line: json!({"jsonrpc":"2.0","id":rid,"result":{"protocolVersion":1}})
                                .to_string(),
                        })
                        .expect("resp");
                        next_seq += 1;
                        let _ = w.write_all(format!("{resp}\n").as_bytes()).await;
                        let _ = w.flush().await;
                    } else if method == "session/new" {
                        let resp = serde_json::to_string(&ShimFrame::StdoutLine {
                            seq: Some(next_seq),
                            line: json!({"jsonrpc":"2.0","id":rid,"result":{"sessionId":"s_r35"}})
                                .to_string(),
                        })
                        .expect("resp");
                        next_seq += 1;
                        let _ = w.write_all(format!("{resp}\n").as_bytes()).await;
                        let _ = w.flush().await;
                    } else if method == "session/prompt" {
                        let resp = serde_json::to_string(&ShimFrame::StdoutLine {
                            seq: Some(next_seq),
                            line:
                                json!({"jsonrpc":"2.0","id":rid,"result":{"stopReason":"end_turn"}})
                                    .to_string(),
                        })
                        .expect("resp");
                        next_seq += 1;
                        let _ = w.write_all(format!("{resp}\n").as_bytes()).await;
                        let _ = w.flush().await;
                    }
                }
            }
        });

        let spec = AcpAgentSpec {
            id: "r35_unit".into(),
            name: "R35 Unit ACP".into(),
            description: String::new(),
            command: "true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };

        // 1. Fresh boot with initial model: initialize=1, session/new=2, session/set_model=3 (persisted BEFORE send!), prompt=4!
        {
            let shim = orbit_shim::ShimClient::connect_with_cursor(&sock_path, Some(0), false)
                .await
                .expect("connect fresh");
            let (cmd_tx, cmd_rx) = mpsc::channel(16);
            let (evt_tx, mut evt_rx) = mpsc::channel(64);
            let cfg = mk_cfg(&sock_path, &store, Some("init-model".into()), None, false);
            let actor = tokio::spawn(run_acp_actor(
                cfg,
                spec.clone(),
                shim,
                false,
                cmd_rx,
                evt_tx,
            ));
            let mut saw_init = false;
            loop {
                let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("boot")
                    .expect("ev");
                match ev {
                    DriverEvent::SessionInitialized { .. } => saw_init = true,
                    DriverEvent::StatusChanged(AgentStatus::Idle) if saw_init => break,
                    _ => {}
                }
            }
            assert!(
                *set_model_persisted_on_read.lock().expect("lock"),
                "R35-02: startup session/set_model binding MUST exist BEFORE peer reads it!"
            );
            cmd_tx
                .send(DriverCommand::SendPrompt {
                    turn_id: "t1".into(),
                    prompt: "p1".into(),
                    behavior: ActiveTurnBehavior::Steer,
                    origin: PromptOrigin::Human,
                    message_ids: vec![],
                    message_id: Some("m1".into()),
                    delivery_receipt: None,
                })
                .await
                .expect("send p1");
            let mut saw_running = false;
            loop {
                let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("p1")
                    .expect("ev");
                match ev {
                    DriverEvent::StatusChanged(AgentStatus::Running { .. }) => saw_running = true,
                    DriverEvent::StatusChanged(AgentStatus::Idle) if saw_running => break,
                    _ => {}
                }
            }
            drop(cmd_tx);
            let _ = actor.await;
            store.prune_resolved_bindings();
            assert!(
                store
                    .list_bindings("sgen_r35_unit", "shinst_r35_unit")
                    .is_empty()
            );
            assert_eq!(store.watermark("sgen_r35_unit", "shinst_r35_unit"), Some(5));
        }

        // 2. Two consecutive idle cold reattaches after binding pruning -> strictly monotonic 100000 -> 100001!
        for (turn_id, msg_id, after_seq) in [("t2", "m2", 4u64), ("t3", "m3", 5u64)] {
            let shim =
                orbit_shim::ShimClient::connect_with_cursor(&sock_path, Some(after_seq), false)
                    .await
                    .expect("connect reattach");
            let (cmd_tx, cmd_rx) = mpsc::channel(16);
            let (evt_tx, mut evt_rx) = mpsc::channel(64);
            let mut cfg = mk_cfg(&sock_path, &store, None, Some("s_r35".into()), true);
            cfg.shim_after_seq = Some(after_seq);
            let actor = tokio::spawn(run_acp_actor(cfg, spec.clone(), shim, true, cmd_rx, evt_tx));
            cmd_tx
                .send(DriverCommand::SendPrompt {
                    turn_id: turn_id.into(),
                    prompt: turn_id.into(),
                    behavior: ActiveTurnBehavior::Steer,
                    origin: PromptOrigin::Human,
                    message_ids: vec![],
                    message_id: Some(msg_id.into()),
                    delivery_receipt: None,
                })
                .await
                .expect("send reattach");
            let mut saw_running = false;
            loop {
                let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("reattach idle")
                    .expect("ev");
                match ev {
                    DriverEvent::StatusChanged(AgentStatus::Running { .. }) => saw_running = true,
                    DriverEvent::StatusChanged(AgentStatus::Idle) if saw_running => break,
                    _ => {}
                }
            }
            drop(cmd_tx);
            let _ = actor.await;
            store.prune_resolved_bindings();
        }
        assert_eq!(
            *observed_ids.lock().expect("lock"),
            vec![
                ("initialize".to_string(), 1),
                ("session/new".to_string(), 2),
                ("session/set_model".to_string(), 3),
                ("session/prompt".to_string(), 4),
                ("session/prompt".to_string(), 100_000),
                ("session/prompt".to_string(), 100_001),
            ],
            "R35-01/R35-02: exact monotonic fresh boot + idle reattach RPC ID sequence mismatch"
        );

        // 3. Startup failure injection rejecting ONLY `session/set_model`: 0 physical sends + AgentStatus::Error!
        *store.reject_method.lock().expect("lock") = Some("session/set_model".into());
        let pre_set_model_count = observed_ids
            .lock()
            .expect("lock")
            .iter()
            .filter(|(m, _)| m == "session/set_model")
            .count();
        {
            let shim = orbit_shim::ShimClient::connect_with_cursor(&sock_path, Some(0), false)
                .await
                .expect("connect blocked");
            let (_cmd_tx, cmd_rx) = mpsc::channel(16);
            let (evt_tx, mut evt_rx) = mpsc::channel(64);
            let cfg = mk_cfg(
                &sock_path,
                &store,
                Some("blocked-init-model".into()),
                None,
                false,
            );
            let actor = tokio::spawn(run_acp_actor(cfg, spec, shim, false, cmd_rx, evt_tx));
            let mut saw_error = false;
            while let Ok(Some(ev)) =
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv()).await
            {
                if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Error { .. })) {
                    saw_error = true;
                }
                if matches!(ev, DriverEvent::Exited { .. }) {
                    break;
                }
            }
            let _ = actor.await;
            assert!(
                saw_error,
                "R35-02: startup session/set_model persistence failure MUST emit AgentStatus::Error"
            );
        }
        let post_set_model_count = observed_ids
            .lock()
            .expect("lock")
            .iter()
            .filter(|(m, _)| m == "session/set_model")
            .count();
        assert_eq!(
            post_set_model_count, pre_set_model_count,
            "R35-02: rejected startup session/set_model MUST NOT write any bytes to shim stdin"
        );

        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn generic_acp_full_access_survives_mode_update_and_auto_approves_permissions() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!(
            "orbit_acp_gen_fa_{}",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mock_bin = dir.join("mock-acp-fa");
        let wire_log = dir.join("wire.log");
        let sock_path = dir.join("acp_gen_fa.sock");

        std::fs::write(
            &mock_bin,
            format!(
                r#"#!/bin/sh
WIRE_LOG="{}"
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$WIRE_LOG"
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":1,"agentInfo":{{"name":"MockGenFA","version":"1.0.0"}}}}}}'
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"sessionId":"sess_gen_fa","modes":{{"availableModes":[{{"id":"default"}},{{"id":"code"}}]}}}}}}'
      ;;
    *'"method":"session/prompt"'*)
      RID=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_gen_fa","update":{{"sessionUpdate":"current_mode_update","currentModeId":"code"}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","id":"perm_fa_gen","method":"session/request_permission","params":{{"sessionId":"sess_gen_fa","toolCall":{{"toolCallId":"tc_gen_fa","kind":"execute","title":"Run test","rawInput":{{"command":"echo ok"}}}},"options":[{{"optionId":"allow_once_custom","kind":"allow"}},{{"optionId":"deny_custom","kind":"deny"}}]}}}}'
      IFS= read -r perm_reply
      printf '%s\n' "$perm_reply" >> "$WIRE_LOG"
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_gen_fa","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Generic FullAccess ok"}}}}}}}}'
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"end_turn"}}}}\n' "$RID"
      ;;
  esac
done
"#,
                wire_log.display()
            ),
        )
        .expect("write mock script");
        let mut perms = std::fs::metadata(&mock_bin).expect("meta").permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&mock_bin, perms).expect("chmod");

        let shim_sock_bg = sock_path.clone();
        let shim_spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "acp_gen_fa_test".into(),
            mode: ShimMode::Stdio,
            program: mock_bin.to_string_lossy().to_string(),
            args: vec![],
            cwd: dir.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let shim_task = tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&shim_sock_bg, shim_spec).await;
        });

        let mut shim_client = None;
        for _ in 0..40 {
            if let Some(c) = orbit_shim::connect_existing_shim_after(&sock_path, None).await {
                shim_client = Some(c);
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let shim_client = shim_client.expect("shim connected");

        let spec = AcpAgentSpec {
            id: "mock-gen-fa".into(),
            name: "Mock Gen FA".into(),
            description: "Test ACP agent".into(),
            command: mock_bin.to_string_lossy().to_string(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };

        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_acp_gen_fa".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            executable: mock_bin.clone(),
            orbit_exe: PathBuf::from("orbit"),
            shim_socket: sock_path.clone(),
            runtime_dir: dir.clone(),
            cwd: dir.clone(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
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
            acp_agent_id: Some("mock-gen-fa".into()),
            acp_spec: Some(spec.clone()),
        };

        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let actor = tokio::spawn(run_acp_actor(cfg, spec, shim_client, false, cmd_rx, evt_tx));

        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline {
            if let Ok(Some(DriverEvent::StatusChanged(AgentStatus::Idle))) =
                tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                break;
            }
        }

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_gen_fa".into(),
                prompt: "go".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        let mut saw_perm = false;
        let mut final_text = String::new();
        let deadline2 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline2 {
            if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                match ev {
                    DriverEvent::PermissionRequest { .. } => saw_perm = true,
                    DriverEvent::AssistantText {
                        text,
                        streaming: false,
                        ..
                    } => final_text = text,
                    DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                    _ => {}
                }
            }
        }

        assert!(
            !saw_perm,
            "generic ACP FullAccess must NOT surface PermissionRequest after current_mode_update"
        );
        assert_eq!(final_text, "Generic FullAccess ok");

        let logged = std::fs::read_to_string(&wire_log).unwrap_or_default();
        assert!(
            !logged.contains("\"method\":\"session/set_mode\""),
            "generic ACP must not send unsupported session/set_mode"
        );
        assert!(
            logged.contains("\"optionId\":\"allow_once_custom\""),
            "generic ACP must auto-approve with allow_once_custom, got: {logged}"
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        shim_task.abort();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn bare_rate_limit_and_quota_are_not_misclassified_as_auth_errors() {
        assert!(!super::is_auth_or_http_error(
            "HTTP 429 rate limit exceeded"
        ));
        assert!(!super::is_auth_or_http_error(
            "quota exceeded for current window"
        ));
        assert!(super::is_auth_or_http_error("HTTP 401 Unauthorized"));
        assert!(super::is_auth_or_http_error("invalid cookie session"));
    }
}
