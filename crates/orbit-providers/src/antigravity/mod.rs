//! Native Rust driver for Google Antigravity (`agy acp --stdio` + `transcript_full.jsonl` monitor + `/usage`).

mod actor;
mod maintenance;
mod probes;
mod subagents;
#[cfg(test)]
mod tests;
mod transcript;

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::Path;
use std::sync::atomic::Ordering;
use std::time::Duration;

use orbit_protocol::{
    AgentStatus, BackgroundTaskInfo, QuestionItem, ReasoningEffort, SessionMode, ToolCallDetail,
    ToolCallStatus,
};
use orbit_shim::{ShimFrame, ShimMode, ShimSpawnSpec, spawn_detached_shim};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};
use tracing::warn;

use crate::acp::handlers::parse_acp_question_items as parse_raw_question_items;
use crate::acp::protocol::{
    build_acp_mcp_servers_http as build_agy_mcp_servers_http,
    build_acp_mcp_servers_stdio as build_agy_mcp_servers_stdio, prepend_handoff_context,
    send_runtime_acp_control_rpc as send_runtime_agy_control_rpc,
};
use crate::attachments::{AcpPromptMediaCaps, build_acp_prompt_blocks_async, is_path_within_dir};
use crate::driver::{
    DriverCommand, DriverEvent, ProviderSessionHandle, QueuedDriverPrompt, RpcId,
    SessionLaunchConfig, emit_shim_frame_begin, emit_turn_activated,
};

pub use probes::{
    antigravity_model_supports_fast_mode, fallback_antigravity_models, probe_antigravity_models,
    probe_antigravity_quota, resolve_agy_data_dir, set_agy_data_dir_override,
};

#[cfg(test)]
use actor::run_agy_actor;
use actor::run_agy_actor_with_readiness;
use maintenance::*;
#[allow(unused_imports)]
use probes::{
    AGY_CREDITS_PROBE_TIMEOUT, AGY_PROBE_LOCK_FILENAME, AGY_PROBE_LOCK_WAIT_TIMEOUT,
    AGY_USAGE_PROBE_TIMEOUT, AgyProbeGuard, acquire_agy_probe_file_lock, acquire_agy_probe_guard,
    agy_effort_slug, agy_model_has_effort_variants, agy_probe_mutex,
    build_agy_model_config_requests, default_agy_probe_lock_path, is_agy_effortless_model_id,
    normalize_agy_base_model_id, parse_agy_config_option_value,
    probe_antigravity_models_with_config, probe_antigravity_quota_with_config,
    resolve_agy_data_dir_with_extra_env, resolve_agy_wire_model_id,
    resolve_agy_wire_model_id_with_default, strip_trailing_effort_suffix, sync_agy_config_options,
    truncate_preview,
};
use subagents::*;
use transcript::*;

fn build_agy_launch_env(cfg: &SessionLaunchConfig) -> HashMap<String, String> {
    let mut env = cfg.extra_env.clone();
    env.insert("NO_COLOR".into(), "1".into());
    if let Some(eff) = cfg.effort {
        let eff_str = match eff {
            ReasoningEffort::Off => None,
            ReasoningEffort::Low => Some("low"),
            ReasoningEffort::Medium => Some("medium"),
            ReasoningEffort::High => Some("high"),
            ReasoningEffort::Xhigh => Some("xhigh"),
            ReasoningEffort::Max | ReasoningEffort::Ultra => Some("max"),
        };
        if let Some(s) = eff_str {
            env.insert("AGY_EFFORT".into(), s.into());
        }
    }
    if cfg.fast_mode {
        env.insert("AGY_FAST_MODE".into(), "1".into());
    }
    crate::shell_snapshot::merge_cached_shell_env_into_map(&mut env);
    env
}

pub async fn spawn_antigravity_session(
    cfg: SessionLaunchConfig,
) -> Result<ProviderSessionHandle, String> {
    let reattached = crate::driver::try_reattach_surviving_shim(&cfg).await?;

    let (shim, is_reattached) = if let Some(existing) = reattached {
        (existing, true)
    } else {
        let skip_perms = matches!(cfg.mode, SessionMode::FullAccess);
        let mut args = vec!["acp".to_string(), "--stdio".to_string()];
        if skip_perms {
            args.push("--dangerously-skip-permissions".to_string());
        }
        args.push("--add-dir".to_string());
        args.push(cfg.cwd.to_string_lossy().to_string());
        for extra in &cfg.extra_dirs {
            args.push("--add-dir".to_string());
            args.push(extra.to_string_lossy().to_string());
        }

        let env = build_agy_launch_env(&cfg);

        let spec = ShimSpawnSpec {
            sandbox: cfg.sandbox.clone(),
            egress_proxy_url: None,
            shim_id: format!("agy_{}", cfg.agent_id),
            mode: ShimMode::Stdio,
            program: cfg.executable.to_string_lossy().to_string(),
            args,
            cwd: cfg.cwd.clone(),
            env,
            cleanup_paths: Vec::new(),
        };

        let fresh = spawn_detached_shim(&cfg.orbit_exe, &cfg.shim_socket, &spec)
            .await
            .map_err(|e| format!("failed to spawn agy shim: {e}"))?;
        (fresh, false)
    };

    let (cmd_tx, cmd_rx) = mpsc::channel::<DriverCommand>(64);
    let (evt_tx, evt_rx) = mpsc::channel::<DriverEvent>(256);
    let (ready_tx, ready_rx) = tokio::sync::watch::channel(crate::driver::DriverReadiness::Booting);
    let evt_tx_handle = evt_tx.downgrade();
    let shim_instance_id = shim.shim_instance_id().map(ToOwned::to_owned);
    let exit_ledger_path = shim.exit_ledger_path().map(ToOwned::to_owned);

    tokio::spawn(Box::pin(run_agy_actor_with_readiness(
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

struct PendingPerm {
    rpc_id: Value,
    perm_options: crate::AcpPermissionOptions,
    is_question: bool,
    raw_questions: Vec<QuestionItem>,
    source_shim_seq: u64,
}

/// Preserves an actively running foreground turn and its live streaming accumulators while
/// cold-reattach replays unconfirmed frames from an earlier settled historical turn (R20-04).
struct SuspendedAgyLiveTurn {
    turn_id: String,
    message_ids: Vec<String>,
    reattached_turn_in_flight: bool,
    active_prompt_rpc_key: Option<String>,
    seg_state: AgyStreamSegmentState,
}

struct PendingAgyPlanModeSwitch {
    request_id: String,
    target_mode: SessionMode,
    previous_mode: SessionMode,
    deferred_perm: Option<(PendingPerm, Value)>,
    delivery_receipt: Option<crate::driver::PermissionDeliveryReceipt>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ElicitationOptionMapping {
    label: String,
    wire_value: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ElicitationFieldMeta {
    key: String,
    is_multi: bool,
    options: Vec<ElicitationOptionMapping>,
    other_option_value: Option<String>,
    other_field_key: Option<String>,
}

struct PendingElicitation {
    rpc_id: Value,
    fields: Vec<ElicitationFieldMeta>,
}

/// An in-flight `session/prompt` RPC superseded by a native non-destructive mid-turn steer
/// (`session/prompt` without `session/cancel`). `agy acp` completes the prior RPC immediately
/// with `stopReason: "end_turn"` while keeping running tools, subagents, and background tasks alive.
struct SupersededAgyPrompt {
    rpc_key: String,
    turn_id: Option<String>,
    message_ids: Vec<String>,
    dispatched_prompt: Option<QueuedDriverPrompt>,
}

#[derive(Default)]
struct AgyStreamSegmentState {
    turn_tag: String,
    step_seq: u64,
    active_msg_id: Option<String>,
    active_thought_id: Option<String>,
    msg_accum: HashMap<String, String>,
    /// Chronological insertion order of keys in `msg_accum` so end-of-turn finalization
    /// emits `streaming: false` deterministically instead of `HashMap` iteration order.
    msg_order: Vec<String>,
    thought_accum: HashMap<String, String>,
    latest_msg_text: Option<String>,
    reattach_guard: crate::driver::ReattachSegmentGuard,
    deferred_open_segments: crate::driver::DeferredOpenSegments,
    current_frame_seq: Option<u64>,
}

async fn finalize_active_agy_message(
    seg_state: &mut AgyStreamSegmentState,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    if let Some(prev_mid) = seg_state.active_msg_id.take() {
        seg_state.msg_order.retain(|id| id != &prev_mid);
        if let Some(prev_text) = seg_state.msg_accum.remove(&prev_mid)
            && !prev_text.trim().is_empty()
        {
            let _ = evt_tx
                .send(DriverEvent::AssistantText {
                    item_id: prev_mid,
                    text: prev_text,
                    streaming: false,
                })
                .await;
        }
    }
}

async fn emit_acp_message_text_to_stream(
    explicit_id: Option<&str>,
    text: &str,
    seg_state: &mut AgyStreamSegmentState,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    if text.is_empty() {
        return;
    }
    let turn_tag = if seg_state.turn_tag.is_empty() {
        "init".to_string()
    } else {
        seg_state.turn_tag.clone()
    };
    seg_state.active_thought_id = None;
    let mid = if let Some(explicit) = explicit_id.filter(|s| !s.is_empty()) {
        let next_mid = crate::driver::format_acp_explicit_message_id(&turn_tag, explicit);
        if seg_state.active_msg_id.as_deref() != Some(next_mid.as_str()) {
            finalize_active_agy_message(seg_state, evt_tx).await;
            seg_state.active_msg_id = Some(next_mid.clone());
        }
        next_mid
    } else if let Some(ref cur) = seg_state.active_msg_id {
        cur.clone()
    } else {
        seg_state.step_seq += 1;
        let id =
            crate::driver::format_acp_implicit_message_id("agy", &turn_tag, seg_state.step_seq);
        seg_state.active_msg_id = Some(id.clone());
        id
    };
    let (effective_mid, _) = seg_state.reattach_guard.resolve_replay_item_id(&mid);
    let deferred_preload = seg_state.deferred_open_segments.take(&effective_mid);
    let entry = seg_state
        .msg_accum
        .entry(effective_mid.clone())
        .or_insert_with(|| {
            seg_state.msg_order.push(effective_mid.clone());
            String::new()
        });
    if let Some(preloaded_text) = deferred_preload
        && preloaded_text.len() > entry.len()
    {
        *entry = preloaded_text;
    }
    if !seg_state
        .reattach_guard
        .apply_chunk(&mid, entry, text, seg_state.current_frame_seq)
    {
        return;
    }
    if entry.trim().is_empty() {
        return;
    }
    seg_state.latest_msg_text = Some(entry.clone());
    let _ = evt_tx
        .send(DriverEvent::AssistantText {
            item_id: effective_mid,
            text: entry.clone(),
            streaming: true,
        })
        .await;
}

async fn emit_acp_thought_text_to_stream(
    explicit_id: Option<&str>,
    text: &str,
    seg_state: &mut AgyStreamSegmentState,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    if text.is_empty() {
        return;
    }
    let turn_tag = if seg_state.turn_tag.is_empty() {
        "init".to_string()
    } else {
        seg_state.turn_tag.clone()
    };
    finalize_active_agy_message(seg_state, evt_tx).await;
    let tid = if let Some(explicit) = explicit_id.filter(|s| !s.is_empty()) {
        let next_tid = format!("{turn_tag}_th_{explicit}");
        seg_state.active_thought_id = Some(next_tid.clone());
        next_tid
    } else if let Some(ref cur) = seg_state.active_thought_id {
        cur.clone()
    } else {
        seg_state.step_seq += 1;
        let id = format!("agy_th_{turn_tag}_{}", seg_state.step_seq);
        seg_state.active_thought_id = Some(id.clone());
        id
    };
    let entry = seg_state.thought_accum.entry(tid.clone()).or_default();
    entry.push_str(text);
    let _ = evt_tx
        .send(DriverEvent::ThinkingText {
            item_id: tid,
            text: entry.clone(),
        })
        .await;
}

async fn flush_replay_buffers_to_stream(
    replay_filter: &mut PostWakeupAcpReplayFilter,
    seg_state: &mut AgyStreamSegmentState,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    if let Some((th_id, th_text)) = replay_filter.take_pending_thought() {
        emit_acp_thought_text_to_stream(th_id.as_deref(), &th_text, seg_state, evt_tx).await;
    }
    if let Some((msg_id, msg_text)) = replay_filter.take_pending_message() {
        emit_acp_message_text_to_stream(msg_id.as_deref(), &msg_text, seg_state, evt_tx).await;
    }
}

fn build_agy_session_meta(cfg: &SessionLaunchConfig) -> Option<Value> {
    let mut agy_meta = serde_json::Map::new();
    if let Some(append) = cfg
        .system_prompt_append
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        agy_meta.insert(
            "systemPrompt".to_string(),
            json!({
                "append": append
            }),
        );
    }
    if cfg.fast_mode {
        agy_meta.insert("fastMode".to_string(), Value::Bool(true));
    }
    if agy_meta.is_empty() {
        None
    } else {
        Some(json!({
            "antigravity": Value::Object(agy_meta)
        }))
    }
}

fn build_agy_set_fast_mode_request(rpc_id: i64, session_id: &str, enabled: bool) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": rpc_id,
        "method": "session/set_config_option",
        "params": {
            "sessionId": session_id,
            "configId": "fast_mode",
            "value": if enabled { "on" } else { "off" }
        }
    })
}

fn parse_agy_fast_mode_config_value(sess_val: &Value) -> Option<bool> {
    let opt = sess_val
        .get("configOptions")
        .and_then(|v| v.as_array())?
        .iter()
        .find(|opt| opt.get("id").and_then(|x| x.as_str()) == Some("fast_mode"))?;
    let current = opt.get("currentValue").or_else(|| opt.get("value"))?;
    if let Some(b) = current.as_bool() {
        return Some(b);
    }
    match current.as_str()?.trim().to_ascii_lowercase().as_str() {
        "on" | "true" | "1" | "enabled" => Some(true),
        "off" | "false" | "0" | "disabled" => Some(false),
        _ => None,
    }
}

struct OpenedAgySession {
    session_id: String,
    available_model_ids: HashSet<String>,
    canonical_base_ids: HashSet<String>,
    current_base_model: Option<String>,
    effective_effort: Option<ReasoningEffort>,
    /// `true` if any non-RPC-response frame (such as an unhandled `session/update` notification)
    /// arrived on `shim.rx` while waiting for `open_agy_session` RPCs. Callers MUST NOT advance
    /// the confirmed `ShimFrameBoundary` cursor across unhandled business frames.
    saw_unhandled_frame: bool,
}

fn is_agy_missing_trajectory_error(msg: &str) -> bool {
    let lower = msg.to_ascii_lowercase();
    lower.contains("trajectory not found")
        || (lower.contains("not_found") && lower.contains("trajectory"))
        || (lower.contains("trajectory") && lower.contains("does not exist"))
        || lower.contains("session not found")
}

fn format_agy_clean_turns_handoff(turns: &[(String, String)]) -> Option<String> {
    if turns.is_empty() {
        return None;
    }
    let mut sections = vec![
        "[Prior Conversation Context in this Workspace]".to_string(),
        "Continue smoothly from these completed turns (any aborted turn was discarded):"
            .to_string(),
    ];
    for (u, a) in turns.iter().rev().take(8).rev() {
        let u_trim = u.trim();
        let a_trim = a.trim();
        if !u_trim.is_empty() {
            sections.push(format!("User: {}", truncate_preview(u_trim, 1200)));
        }
        if !a_trim.is_empty() {
            sections.push(format!("Assistant: {}", truncate_preview(a_trim, 1200)));
        }
    }
    Some(sections.join("\n\n"))
}

fn prepend_interrupted_reply_handoff(handoff: Option<String>, prompt: &str) -> String {
    let Some(ctx) = handoff.filter(|c| !c.trim().is_empty()) else {
        return prompt.to_string();
    };
    if prompt.contains("[Interrupted Prior Turn Context]") {
        return prompt.to_string();
    }
    format!("{ctx}\n\n{prompt}")
}

fn snapshot_active_partial_reply(seg_state: &AgyStreamSegmentState) -> Option<String> {
    if let Some(ref mid) = seg_state.active_msg_id
        && let Some(text) = seg_state.msg_accum.get(mid)
    {
        let trimmed = text.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }
    seg_state
        .latest_msg_text
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

fn format_interrupted_reply_handoff(partial: &str) -> String {
    let clipped = truncate_preview(partial.trim(), 1200);
    format!(
        "[Interrupted Prior Turn Context]\n\
         In the previous turn you streamed the following partial reply to the user before being interrupted, and that uncommitted turn was rolled back from your history:\n\
         \"\"\"\n\
         {clipped}\n\
         \"\"\"\n\
         Do not repeat the above verbatim; continue directly from where you left off or address the user's new request below."
    )
}

fn planner_texts_committed_reply(committed: &[String], partial: &str) -> bool {
    let norm_partial = partial.split_whitespace().collect::<Vec<_>>().join(" ");
    if norm_partial.is_empty() {
        return true;
    }
    let char_count = norm_partial.chars().count();
    let needle: String = if char_count <= 24 {
        norm_partial
    } else {
        norm_partial.chars().take(80).collect()
    };
    committed.iter().any(|text| {
        let norm_committed = text.split_whitespace().collect::<Vec<_>>().join(" ");
        norm_committed.contains(&needle)
    })
}

fn classify_agy_stderr_notice(line: &str) -> Option<(&'static str, String)> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.contains("no space left on device")
        || lower.contains("disk is full")
        || lower.contains("database or disk is full")
        || lower.contains("enospc")
    {
        return Some((
            "disk_full",
            format!(
                "Antigravity disk space error: {}",
                truncate_preview(trimmed, 300)
            ),
        ));
    }
    if lower.contains("read-only file system") {
        return Some((
            "readonly_fs",
            format!(
                "Antigravity filesystem error: {}",
                truncate_preview(trimmed, 300)
            ),
        ));
    }
    if lower.contains("cannot allocate memory") || lower.contains("out of memory") {
        return Some((
            "oom",
            format!(
                "Antigravity memory error: {}",
                truncate_preview(trimmed, 300)
            ),
        ));
    }
    None
}

#[derive(Debug, Clone, Copy)]
enum AgySessionOpenMode<'a> {
    New,
    Load(&'a str),
    Fork(&'a str),
}

fn agy_supports_session_fork(init_val: &Value) -> bool {
    for ptr in [
        "/agentCapabilities/sessionCapabilities/fork",
        "/agentCapabilities/session/fork",
        "/capabilities/session/fork",
    ] {
        if let Some(v) = init_val.pointer(ptr)
            && (v.is_object() || v.as_bool() == Some(true))
        {
            return true;
        }
    }
    false
}

#[allow(clippy::too_many_arguments)]
fn open_agy_session<'a>(
    cfg: &'a SessionLaunchConfig,
    shim: &'a mut orbit_shim::ShimClient,
    next_rpc_id: &'a mut i64,
    rpc_registry: &'a mut crate::driver::SessionRpcRegistry,
    pending_rpcs: &'a mut HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    open_mode: AgySessionOpenMode<'a>,
    requested_model: Option<&'a str>,
    requested_effort: Option<ReasoningEffort>,
    mode: &'a SessionMode,
    mut deferred_frames: Option<&'a mut std::collections::VecDeque<ShimFrame>>,
) -> std::pin::Pin<
    Box<dyn std::future::Future<Output = Result<OpenedAgySession, String>> + Send + 'a>,
> {
    Box::pin(async move {
        let drains_replay = matches!(
            open_mode,
            AgySessionOpenMode::Load(_) | AgySessionOpenMode::Fork(_)
        );
        let open_session_with = |mcp_val: Value| {
            let (method, mut params) = match open_mode {
                AgySessionOpenMode::Fork(sid) => (
                    "session/fork",
                    json!({
                        "sessionId": sid,
                        "cwd": cfg.cwd.to_string_lossy(),
                        "mcpServers": mcp_val
                    }),
                ),
                AgySessionOpenMode::Load(sid) => (
                    "session/load",
                    json!({
                        "sessionId": sid,
                        "cwd": cfg.cwd.to_string_lossy(),
                        "mcpServers": mcp_val
                    }),
                ),
                AgySessionOpenMode::New => (
                    "session/new",
                    json!({
                        "cwd": cfg.cwd.to_string_lossy(),
                        "mcpServers": mcp_val
                    }),
                ),
            };
            if let Some(meta) = build_agy_session_meta(cfg) {
                params["_meta"] = meta;
            }
            (method, params)
        };

        let (method, params) = open_session_with(build_agy_mcp_servers_http(cfg));
        let sess_rx = send_acp_req(
            shim,
            next_rpc_id,
            rpc_registry,
            pending_rpcs,
            method,
            params,
        )
        .await?;

        let mut saw_unhandled_frame = false;
        let sess_val = match wait_rpc_during_boot_tracking(
            shim,
            rpc_registry,
            pending_rpcs,
            sess_rx,
            &cfg.shim_seq_tracker,
            Some(&mut saw_unhandled_frame),
            deferred_frames.as_deref_mut(),
        )
        .await
        {
            Ok(v) => v,
            Err(first_err) if cfg.mcp_spec.is_some() => {
                // Fallback to stdio `orbit mcp` if ACP binary rejects HTTP MCP descriptor
                let (fb_method, fb_params) = open_session_with(build_agy_mcp_servers_stdio(cfg));
                let fb_rx = send_acp_req(
                    shim,
                    next_rpc_id,
                    rpc_registry,
                    pending_rpcs,
                    fb_method,
                    fb_params,
                )
                .await?;
                wait_rpc_during_boot_tracking(
                    shim,
                    rpc_registry,
                    pending_rpcs,
                    fb_rx,
                    &cfg.shim_seq_tracker,
                    Some(&mut saw_unhandled_frame),
                    deferred_frames.as_deref_mut(),
                )
                .await
                .map_err(|e| format!("{first_err} (stdio fallback: {e})"))?
            }
            Err(e) => return Err(e),
        };

        // Real `agy` emits all historical replay `session/update` notifications *before* answering the
        // `session/load` / `session/fork` JSON-RPC request. Drain anything already queued in `shim.rx`
        // non-blockingly (`0ms` wait) only during cold boot replay-draining opens (`deferred_frames.is_none()`).
        if drains_replay && deferred_frames.is_none() {
            while let Ok(frame) = shim.rx.try_recv() {
                if let ShimFrame::Exited { code } = frame {
                    return Err(format!("agy exited early with code {code:?}"));
                }
                if let Some(seq) = frame.seq() {
                    cfg.shim_seq_tracker.fetch_max(seq, Ordering::Relaxed);
                }
            }
        }

        let fallback_sid = match open_mode {
            AgySessionOpenMode::Load(sid) => Some(sid),
            AgySessionOpenMode::Fork(_) | AgySessionOpenMode::New => None,
        };
        let session_id = sess_val
            .get("sessionId")
            .and_then(|v| v.as_str())
            .or(fallback_sid)
            .unwrap_or("unknown")
            .to_string();

        let available_model_ids: HashSet<String> = sess_val
            .pointer("/models/availableModels")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|item| item.get("modelId").and_then(|s| s.as_str()))
                    .map(ToOwned::to_owned)
                    .collect()
            })
            .unwrap_or_default();

        let mut canonical_base_ids: HashSet<String> = sess_val
            .get("configOptions")
            .and_then(|v| v.as_array())
            .and_then(|arr| {
                arr.iter()
                    .find(|opt| opt.get("id").and_then(|x| x.as_str()) == Some("model"))
            })
            .and_then(|opt| opt.get("options"))
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|item| item.get("value").and_then(|s| s.as_str()))
                    .map(ToOwned::to_owned)
                    .collect()
            })
            .unwrap_or_default();

        let raw_initial_model = sess_val
            .pointer("/models/currentModelId")
            .and_then(|v| v.as_str())
            .map(ToOwned::to_owned)
            .or_else(|| requested_model.map(ToOwned::to_owned));

        let initial_server_base = sess_val
            .pointer("/models/currentModelId")
            .and_then(|v| v.as_str())
            .map(|m| normalize_agy_base_model_id(m, &canonical_base_ids))
            .or_else(|| parse_agy_config_option_value(&sess_val, "model"));

        let session_default_effort = parse_agy_config_option_value(&sess_val, "thought_level")
            .and_then(|s| ReasoningEffort::from_slug(&s))
            .or_else(|| {
                raw_initial_model
                    .as_deref()
                    .and_then(|m| strip_trailing_effort_suffix(m).1)
            });

        let mut current_base_model = raw_initial_model
            .as_deref()
            .map(|m| normalize_agy_base_model_id(m, &canonical_base_ids))
            .or_else(|| parse_agy_config_option_value(&sess_val, "model"))
            .or_else(|| requested_model.map(ToOwned::to_owned));

        let requested_suffix_effort = requested_model
            .filter(|m| !canonical_base_ids.contains(*m))
            .and_then(|m| strip_trailing_effort_suffix(m).1);
        let effective_requested_effort = requested_effort.or(requested_suffix_effort);
        let requested_base =
            requested_model.map(|m| normalize_agy_base_model_id(m, &canonical_base_ids));

        let mut effective_effort = if current_base_model
            .as_deref()
            .is_some_and(is_agy_effortless_model_id)
        {
            None
        } else {
            effective_requested_effort.or(session_default_effort)
        };

        // Only skip `session/set_model` when no explicit effort was requested and the server
        // already initialized on the exact requested base model (preserving its default effort, e.g. High).
        let skip_set_model = effective_requested_effort.is_none()
            && requested_base.is_some()
            && initial_server_base.as_deref() == requested_base.as_deref();

        // Optional `session/set_model` when explicit model or effort was requested
        if !skip_set_model
            && (requested_model.is_some() || effective_requested_effort.is_some())
            && let Some(base_m) = requested_model
                .map(ToOwned::to_owned)
                .or_else(|| current_base_model.clone())
        {
            let wire_model_id = resolve_agy_wire_model_id_with_default(
                &base_m,
                effective_requested_effort,
                session_default_effort,
                &available_model_ids,
                &canonical_base_ids,
            );
            let rx = send_acp_control_req(
                shim,
                next_rpc_id,
                rpc_registry,
                pending_rpcs,
                "session/set_model",
                json!({
                    "sessionId": session_id,
                    "modelId": wire_model_id
                }),
            )
            .await?;
            if let Ok(v) = wait_rpc_during_boot_tracking(
                shim,
                rpc_registry,
                pending_rpcs,
                rx,
                &cfg.shim_seq_tracker,
                Some(&mut saw_unhandled_frame),
                deferred_frames.as_deref_mut(),
            )
            .await
            {
                if let Some(m) = v
                    .pointer("/models/currentModelId")
                    .or_else(|| v.get("modelId"))
                    .and_then(|x| x.as_str())
                {
                    let norm = normalize_agy_base_model_id(m, &canonical_base_ids);
                    let inferred_eff = if !canonical_base_ids.contains(m) {
                        strip_trailing_effort_suffix(m).1
                    } else {
                        None
                    };
                    effective_effort = if is_agy_effortless_model_id(&norm)
                        || (!available_model_ids.is_empty()
                            && !agy_model_has_effort_variants(&norm, &available_model_ids))
                    {
                        None
                    } else {
                        inferred_eff.or(effective_requested_effort)
                    };
                    current_base_model = Some(norm);
                } else if let Some(opts) = v.get("configOptions").and_then(|x| x.as_array()) {
                    sync_agy_config_options(
                        opts,
                        &mut canonical_base_ids,
                        &mut current_base_model,
                        &mut effective_effort,
                    );
                } else {
                    // Standard ACP `session/set_model` returns `{}` on success while streaming
                    // `config_option_update` asynchronously; retain the requested wire model.
                    let norm = normalize_agy_base_model_id(&wire_model_id, &canonical_base_ids);
                    let inferred_eff = if !canonical_base_ids.contains(&wire_model_id) {
                        strip_trailing_effort_suffix(&wire_model_id).1
                    } else {
                        None
                    };
                    effective_effort = if is_agy_effortless_model_id(&norm)
                        || (!available_model_ids.is_empty()
                            && !agy_model_has_effort_variants(&norm, &available_model_ids))
                    {
                        None
                    } else {
                        inferred_eff.or(effective_requested_effort)
                    };
                    current_base_model = Some(norm);
                }
            }
        }

        // Send `session/set_mode` for `accept-edits` or `plan`.
        // For `Plan`, fail closed if the peer rejects or times out so we never report Plan ready
        // while native mode is unconfirmed; for `AcceptEdits`, tolerate `-32601` unsupported.
        if matches!(mode, SessionMode::AcceptEdits | SessionMode::Plan) {
            let boot_mode_id = match mode {
                SessionMode::Plan => "plan",
                _ => "accept-edits",
            };
            let rx = send_acp_control_req(
                shim,
                next_rpc_id,
                rpc_registry,
                pending_rpcs,
                "session/set_mode",
                json!({
                    "sessionId": session_id,
                    "modeId": boot_mode_id
                }),
            )
            .await?;
            let boot_mode_res = wait_rpc_during_boot_tracking(
                shim,
                rpc_registry,
                pending_rpcs,
                rx,
                &cfg.shim_seq_tracker,
                Some(&mut saw_unhandled_frame),
                deferred_frames.as_deref_mut(),
            )
            .await;
            if matches!(mode, SessionMode::Plan)
                && let Err(err) = boot_mode_res
            {
                return Err(format!(
                    "Antigravity rejected `session/set_mode(\"plan\")` during startup: {err}"
                ));
            }
        }

        // Reconcile `fast_mode` when ACP advertises a differing `configOptions` value (e.g. cold `session/load`)
        if let Some(advertised_fast) = parse_agy_fast_mode_config_value(&sess_val)
            && advertised_fast != cfg.fast_mode
        {
            let rx = send_acp_control_req(
                shim,
                next_rpc_id,
                rpc_registry,
                pending_rpcs,
                "session/set_config_option",
                json!({
                    "sessionId": session_id,
                    "configId": "fast_mode",
                    "value": if cfg.fast_mode { "on" } else { "off" }
                }),
            )
            .await?;
            let _ = wait_rpc_during_boot_tracking(
                shim,
                rpc_registry,
                pending_rpcs,
                rx,
                &cfg.shim_seq_tracker,
                Some(&mut saw_unhandled_frame),
                deferred_frames.as_deref_mut(),
            )
            .await;
        }

        Ok(OpenedAgySession {
            session_id,
            available_model_ids,
            canonical_base_ids,
            current_base_model,
            effective_effort,
            saw_unhandled_frame,
        })
    })
}

async fn finalize_agy_stream_segments(
    seg_state: &mut AgyStreamSegmentState,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    seg_state.active_msg_id = None;
    seg_state.active_thought_id = None;
    let ordered_ids = std::mem::take(&mut seg_state.msg_order);
    for mid in ordered_ids {
        if let Some(text) = seg_state.msg_accum.remove(&mid)
            && !text.trim().is_empty()
        {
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
    if !seg_state.msg_accum.is_empty() {
        let mut remaining: Vec<(String, String)> = seg_state.msg_accum.drain().collect();
        remaining.sort_by(|a, b| a.0.cmp(&b.0));
        for (mid, text) in remaining {
            if !text.trim().is_empty() {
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
    }
}

fn hydrate_agy_turn_open_segments(
    seg_state: &mut AgyStreamSegmentState,
    turn_id: &str,
    boot_seq: u64,
    historical_open_segments: &mut HashMap<String, Vec<crate::driver::PersistedOpenSegment>>,
) {
    let Some(open_segs) = historical_open_segments.remove(turn_id) else {
        return;
    };
    let implicit_prefix = format!("agy_msg_{turn_id}_");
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
        if !seg_state.msg_accum.contains_key(&seg.item_id) {
            seg_state.msg_order.push(seg.item_id.clone());
        }
        seg_state.latest_msg_text = Some(seg.text.clone());
        seg_state.msg_accum.insert(seg.item_id.clone(), seg.text);
        if let Some(suffix) = seg.item_id.strip_prefix(&implicit_prefix)
            && let Ok(n) = suffix.parse::<u64>()
        {
            seg_state.step_seq = seg_state.step_seq.max(n);
            seg_state.active_msg_id = Some(seg.item_id.clone());
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn dispatch_queued_agy_prompt(
    next_q: QueuedDriverPrompt,
    apply_session_handoff: bool,
    emit_exited_on_fatal: bool,
    shim: &orbit_shim::ShimClient,
    session_id: &str,
    attachments_dir: Option<&Path>,
    prompt_media_caps: AcpPromptMediaCaps,
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    active_turn_id: &mut Option<String>,
    active_prompt_rpc_key: &mut Option<String>,
    autonomous_turn_id: &mut Option<String>,
    autonomous_waiting_source: &mut Option<String>,
    transcript_monitor: &mut AgyTranscriptMonitor,
    replay_filter: &mut PostWakeupAcpReplayFilter,
    seg_state: &mut AgyStreamSegmentState,
    last_ask_question_raw: &mut Option<Vec<QuestionItem>>,
    wakeup_tools: &mut WakeupToolRegistry,
    busy_retry_counts: &HashMap<String, u32>,
    inject_handoff_on_next_prompt: &mut bool,
    pending_handoff_context: &mut Option<String>,
    pending_interrupted_reply_handoff: &mut Option<String>,
    active_turn_message_ids: &mut Vec<String>,
    last_dispatched_prompt: &mut Option<QueuedDriverPrompt>,
    pending_interrupt_replacement: &mut Option<QueuedDriverPrompt>,
    pending_human_steers: &mut VecDeque<QueuedDriverPrompt>,
    pending_prompts: &mut VecDeque<QueuedDriverPrompt>,
    uncertain_prompts: Option<&mut crate::driver::UncertainPromptTracker>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) -> Result<(), ()> {
    let with_handoff = if apply_session_handoff && *inject_handoff_on_next_prompt {
        *inject_handoff_on_next_prompt = false;
        prepend_handoff_context(pending_handoff_context.take(), &next_q.prompt)
    } else {
        next_q.prompt.clone()
    };
    let next_prompt =
        prepend_interrupted_reply_handoff(pending_interrupted_reply_handoff.take(), &with_handoff);
    let (drain_shim_key, emit_activated_msg) =
        derive_queued_drain_shim_key(&next_q, busy_retry_counts);
    let mut attempted_rpc_id: Option<i64> = None;
    *active_turn_message_ids = next_q.message_ids.clone();
    *last_dispatched_prompt = Some(QueuedDriverPrompt {
        turn_id: next_q.turn_id.clone(),
        prompt: next_prompt.clone(),
        message_ids: next_q.message_ids,
        message_id: next_q.message_id.clone(),
    });
    wakeup_tools.begin_turn();
    if let Err(err) = dispatch_agy_prompt_inner(
        shim,
        session_id,
        attachments_dir,
        prompt_media_caps,
        next_rpc_id,
        rpc_registry,
        active_turn_id,
        active_prompt_rpc_key,
        autonomous_turn_id,
        autonomous_waiting_source,
        transcript_monitor,
        replay_filter,
        seg_state,
        last_ask_question_raw,
        evt_tx,
        next_q.turn_id.clone(),
        next_prompt.clone(),
        drain_shim_key.clone(),
        emit_activated_msg,
        None,
        None,
        Some(&mut attempted_rpc_id),
    )
    .await
    {
        let dropped = std::mem::take(active_turn_message_ids);
        *last_dispatched_prompt = None;
        if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
            if let Some(uncertain) = uncertain_prompts {
                record_uncertain_queued_dispatch(
                    uncertain,
                    next_q.turn_id,
                    drain_shim_key,
                    next_prompt,
                    dropped,
                    attempted_rpc_id,
                );
            }
            return Ok(());
        }
        crate::driver::emit_prompt_delivery(
            evt_tx,
            &next_q.turn_id,
            &dropped,
            orbit_protocol::AgentMessageDeliveryStatus::Dropped,
            None,
        )
        .await;
        crate::driver::emit_dropped_queued_prompts(evt_tx, None, pending_human_steers).await;
        crate::driver::emit_dropped_queued_prompts(
            evt_tx,
            pending_interrupt_replacement.take(),
            pending_prompts,
        )
        .await;
        if emit_exited_on_fatal {
            let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
        }
        return Err(());
    }
    crate::driver::emit_prompt_delivery(
        evt_tx,
        &next_q.turn_id,
        active_turn_message_ids,
        orbit_protocol::AgentMessageDeliveryStatus::Dispatched,
        None,
    )
    .await;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn dispatch_agy_prompt(
    shim: &orbit_shim::ShimClient,
    session_id: &str,
    attachments_dir: Option<&Path>,
    prompt_media_caps: AcpPromptMediaCaps,
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    active_turn_id: &mut Option<String>,
    active_prompt_rpc_key: &mut Option<String>,
    autonomous_turn_id: &mut Option<String>,
    autonomous_waiting_source: &mut Option<String>,
    transcript_monitor: &mut AgyTranscriptMonitor,
    replay_filter: &mut PostWakeupAcpReplayFilter,
    seg_state: &mut AgyStreamSegmentState,
    last_ask_question_raw: &mut Option<Vec<QuestionItem>>,
    evt_tx: &mpsc::Sender<DriverEvent>,
    turn_id: String,
    prompt: String,
    shim_idempotency_key: Option<String>,
    emit_turn_activated_message_id: Option<Option<String>>,
) -> Result<(), orbit_shim::ShimError> {
    dispatch_agy_prompt_inner(
        shim,
        session_id,
        attachments_dir,
        prompt_media_caps,
        next_rpc_id,
        rpc_registry,
        active_turn_id,
        active_prompt_rpc_key,
        autonomous_turn_id,
        autonomous_waiting_source,
        transcript_monitor,
        replay_filter,
        seg_state,
        last_ask_question_raw,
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
async fn dispatch_agy_prompt_inner(
    shim: &orbit_shim::ShimClient,
    session_id: &str,
    attachments_dir: Option<&Path>,
    prompt_media_caps: AcpPromptMediaCaps,
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    active_turn_id: &mut Option<String>,
    active_prompt_rpc_key: &mut Option<String>,
    autonomous_turn_id: &mut Option<String>,
    autonomous_waiting_source: &mut Option<String>,
    transcript_monitor: &mut AgyTranscriptMonitor,
    replay_filter: &mut PostWakeupAcpReplayFilter,
    seg_state: &mut AgyStreamSegmentState,
    last_ask_question_raw: &mut Option<Vec<QuestionItem>>,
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

    if autonomous_turn_id.take().is_some() {
        transcript_monitor.sync_silent();
    }
    *autonomous_waiting_source = None;
    transcript_monitor.clear_wakeup_idle_settled();
    transcript_monitor.clear_committed_planner_texts();
    transcript_monitor.reset_foreground_settle_state();
    replay_filter.begin_foreground_turn();
    *active_turn_id = Some(turn_id.clone());
    *active_prompt_rpc_key = Some(key);
    *seg_state = AgyStreamSegmentState {
        turn_tag: turn_id.clone(),
        ..AgyStreamSegmentState::default()
    };
    *last_ask_question_raw = None;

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
) -> Result<oneshot::Receiver<Result<Value, Value>>, String> {
    crate::acp::protocol::send_acp_req(shim, next_id, rpc_registry, pending, method, params)
        .await
        .map_err(|e| e.to_string())
}

/// Unified pre-write persistence + send path for startup Antigravity ACP control RPCs (`R35-01` / `R35-02`).
async fn send_acp_control_req(
    shim: &orbit_shim::ShimClient,
    next_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    pending: &mut HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    method: &str,
    params: Value,
) -> Result<oneshot::Receiver<Result<Value, Value>>, String> {
    crate::acp::protocol::send_acp_control_req(shim, next_id, rpc_registry, pending, method, params)
        .await
        .map_err(|e| e.to_string())
}

enum AgySettingEffect {
    Mode(SessionMode),
    ModelConfig {
        requested_model: Option<String>,
        requested_effort: Option<ReasoningEffort>,
        next_base_model: Option<String>,
        next_effort: Option<ReasoningEffort>,
    },
    FastMode(bool),
}

/// Non-blocking, pipe-confirmed, JSON-RPC response-confirmed settings update for Antigravity ACP
/// (`R36-01` / `R36-02` / `R37-01` / `R37-02`).
#[allow(clippy::too_many_arguments)]
async fn start_agy_runtime_settings(
    shim: &orbit_shim::ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    session_id: &str,
    available_model_ids: &HashSet<String>,
    canonical_base_ids: &HashSet<String>,
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    mode: &mut SessionMode,
    current_base_model: &mut Option<String>,
    active_effort: &mut Option<ReasoningEffort>,
    cfg_fast_mode: &mut bool,
    pending_fast_mode_rpcs: &mut HashMap<String, bool>,
    pending_control_batches: &mut HashMap<
        String,
        crate::driver::PendingControlBatch<AgySettingEffect>,
    >,
    new_mode: Option<SessionMode>,
    model: Option<String>,
    effort: Option<ReasoningEffort>,
    fast_mode: Option<bool>,
    ack: Option<crate::driver::ControlCommandReceipt>,
) {
    let mut planned: Vec<(String, &'static str, String, Value, AgySettingEffect)> = Vec::new();
    let mut local_only_mode: Option<SessionMode> = None;

    if let Some(md) = new_mode {
        // When transitioning into `FullAccess` from native `Plan` or `AcceptEdits`, send
        // `session/set_mode("default")` so Antigravity leaves native plan/edit-only mode while
        // Orbit's local `AgySettingEffect::Mode(FullAccess)` enables automatic permission approval.
        let needs_native_mode_rpc = !matches!(md, SessionMode::FullAccess)
            || matches!(*mode, SessionMode::Plan | SessionMode::AcceptEdits);
        if needs_native_mode_rpc {
            let mode_str = match md {
                SessionMode::AcceptEdits => "accept-edits",
                SessionMode::Plan => "plan",
                SessionMode::Auto | SessionMode::FullAccess => "default",
                _ => "default",
            };
            let tv = serde_json::to_string(&md).unwrap_or_else(|_| "\"default\"".to_string());
            planned.push((
                "session/set_mode".to_string(),
                "mode",
                tv,
                json!({
                    "sessionId": session_id,
                    "modeId": mode_str
                }),
                AgySettingEffect::Mode(md),
            ));
        } else {
            local_only_mode = Some(md);
        }
    }

    let model_or_effort_changed = model.is_some() || effort.is_some();
    let mut next_effort = *active_effort;
    let mut next_base_model = current_base_model.clone();
    let mut local_only_model_effort = false;
    if let Some(ref m) = model {
        let inferred = if effort.is_none() && !canonical_base_ids.contains(m) {
            strip_trailing_effort_suffix(m).1
        } else {
            None
        };
        if let Some(inf) = inferred {
            next_effort = Some(inf);
        }
        let norm = normalize_agy_base_model_id(m, canonical_base_ids);
        if effort.is_none()
            && (is_agy_effortless_model_id(&norm)
                || (!available_model_ids.is_empty()
                    && !agy_model_has_effort_variants(&norm, available_model_ids)))
        {
            next_effort = None;
        }
        next_base_model = Some(norm);
    }
    if effort.is_some() {
        next_effort = effort;
    }
    if model_or_effort_changed {
        if let Some(ref base_m) = next_base_model {
            let mut template_id = 0i64;
            let reqs = build_agy_model_config_requests(
                session_id,
                base_m,
                next_effort,
                available_model_ids,
                canonical_base_ids,
                &mut template_id,
            );
            if reqs.is_empty() {
                local_only_model_effort = true;
            } else {
                for (_, payload) in reqs {
                    let method_name = payload
                        .get("method")
                        .and_then(|v| v.as_str())
                        .unwrap_or("session/set_config_option")
                        .to_string();
                    let params = payload.get("params").cloned().unwrap_or_else(|| json!({}));
                    let req_model = if method_name == "session/set_model" {
                        model.clone()
                    } else {
                        None
                    };
                    let req_effort = if method_name == "session/set_config_option" {
                        effort.or(next_effort)
                    } else if model.is_some() {
                        effort
                    } else {
                        None
                    };
                    let (tf, tv) = if let Some(ref rm) = req_model {
                        ("model", rm.clone())
                    } else if let Some(re) = req_effort {
                        ("effort", serde_json::to_string(&re).unwrap_or_default())
                    } else {
                        ("", String::new())
                    };
                    planned.push((
                        method_name,
                        tf,
                        tv,
                        params,
                        AgySettingEffect::ModelConfig {
                            requested_model: req_model,
                            requested_effort: req_effort,
                            next_base_model: next_base_model.clone(),
                            next_effort,
                        },
                    ));
                }
            }
        } else {
            local_only_model_effort = true;
        }
    }

    if let Some(enabled) = fast_mode
        && enabled != *cfg_fast_mode
    {
        let fast_params = build_agy_set_fast_mode_request(0, session_id, enabled)
            .get("params")
            .cloned()
            .unwrap_or_else(|| json!({}));
        planned.push((
            "session/set_config_option".to_string(),
            "fast_mode",
            if enabled {
                "true".to_string()
            } else {
                "false".to_string()
            },
            fast_params,
            AgySettingEffect::FastMode(enabled),
        ));
    }

    if planned.is_empty() {
        if let Some(md) = local_only_mode {
            *mode = md;
        }
        if local_only_model_effort {
            *current_base_model = next_base_model;
            *active_effort = next_effort;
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
        .map(|((m, tf, tv, _, _), tmpl)| (m.as_str(), *tf, tv.as_str(), tmpl.as_str()))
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
                    message: format!("Failed to persist Antigravity control RPC batch: {err}"),
                })
                .await;
            if let Some(tx) = ack {
                tx.send(crate::driver::ControlCommandOutcome::Rejected { error: err });
            }
            return;
        }
    };

    if let Some(tx) = ack {
        let mut steps: VecDeque<crate::driver::PendingControlStep<AgySettingEffect>> =
            VecDeque::with_capacity(allocated.len());
        for (idx, ((id, key, req_line), (method, tf, _, _, effect))) in
            allocated.into_iter().zip(planned).enumerate()
        {
            steps.push_back(crate::driver::PendingControlStep {
                sub_index: idx as i64,
                rpc_id: id,
                rpc_key: key,
                method,
                target_field: tf.to_string(),
                req_line,
                effect,
            });
        }
        crate::driver::dispatch_control_batch_first_step(
            "Antigravity",
            shim,
            evt_tx,
            rpc_registry,
            pending_control_batches,
            steps,
            tx,
            local_only_mode,
            local_only_model_effort,
        )
        .await;
        return;
    }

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
                    message: format!("Failed to send Antigravity {method}: {err}"),
                })
                .await;
            return;
        }
        match effect {
            AgySettingEffect::Mode(md) => {
                *mode = md;
            }
            AgySettingEffect::ModelConfig {
                requested_model,
                requested_effort,
                next_base_model: nb,
                next_effort: ne,
            } => {
                if requested_model.is_some() {
                    *current_base_model = nb;
                }
                if requested_effort.is_some() {
                    *active_effort = ne;
                }
            }
            AgySettingEffect::FastMode(enabled) => {
                *cfg_fast_mode = enabled;
                pending_fast_mode_rpcs.insert(key.clone(), enabled);
            }
        }
    }

    if let Some(md) = local_only_mode {
        *mode = md;
    }
    if model_or_effort_changed {
        *current_base_model = next_base_model;
        *active_effort = next_effort;
    }
}

async fn sync_post_open_agy_session_frame_seq(
    cfg: &SessionLaunchConfig,
    last_seen_frame_seq: &mut u64,
    pending_frame_boundary: &mut Option<u64>,
    saw_unhandled_frame: bool,
    pending_attribution_empty: bool,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    // Only advance the confirmed cursor boundary when `open_agy_session` observed strictly
    // control RPC responses and no earlier frames remain pending attribution, so we NEVER
    // silently confirm an unprocessed business `session/update` notification.
    if saw_unhandled_frame || !pending_attribution_empty {
        return;
    }
    let tracker_seq = cfg.shim_seq_tracker.load(Ordering::Relaxed);
    if tracker_seq > *last_seen_frame_seq {
        *last_seen_frame_seq = tracker_seq;
        emit_shim_frame_begin(evt_tx, tracker_seq).await;
        *pending_frame_boundary =
            Some(pending_frame_boundary.map_or(tracker_seq, |prev| prev.max(tracker_seq)));
    }
}

async fn wait_rpc_during_boot(
    shim: &mut orbit_shim::ShimClient,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    pending_rpcs: &mut HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    target_rx: oneshot::Receiver<Result<Value, Value>>,
    shim_seq_tracker: &std::sync::atomic::AtomicU64,
) -> Result<Value, String> {
    wait_rpc_during_boot_tracking(
        shim,
        rpc_registry,
        pending_rpcs,
        target_rx,
        shim_seq_tracker,
        None,
        None,
    )
    .await
}

fn wait_rpc_during_boot_tracking<'a>(
    shim: &'a mut orbit_shim::ShimClient,
    rpc_registry: &'a mut crate::driver::SessionRpcRegistry,
    pending_rpcs: &'a mut HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    mut target_rx: oneshot::Receiver<Result<Value, Value>>,
    shim_seq_tracker: &'a std::sync::atomic::AtomicU64,
    mut saw_unhandled_frame: Option<&'a mut bool>,
    mut deferred_frames: Option<&'a mut std::collections::VecDeque<ShimFrame>>,
) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Value, String>> + Send + 'a>> {
    Box::pin(async move {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                return Err("ACP initialization timed out".into());
            }
            tokio::select! {
                biased;
                res = &mut target_rx => {
                    return match res {
                        Ok(Ok(v)) => Ok(v),
                        Ok(Err(e)) => Err(e.to_string()),
                        Err(_) => Err("rpc channel dropped".into()),
                    };
                }
                frame = tokio::time::timeout(remaining, shim.rx.recv()) => {
                    match frame {
                        Ok(Some(f)) => {
                            let frame_seq = f.seq();
                            let mut handled_rpc_response = false;
                            match &f {
                                ShimFrame::StdoutLine { line, .. } => {
                                    if let Ok(val) = serde_json::from_str::<Value>(line)
                                        && val.get("method").is_none()
                                        && let Some(id_val) = val.get("id")
                                        && let Ok(rid) = serde_json::from_value::<RpcId>(id_val.clone())
                                    {
                                        let key = rid.as_key();
                                        let _ = rpc_registry.consume_control_rpc(&key, frame_seq).await;
                                        if let Some(tx) = pending_rpcs.remove(&key) {
                                            handled_rpc_response = true;
                                            if let Some(err) = val.get("error").filter(|v| !v.is_null()) {
                                                let _ = tx.send(Err(err.clone()));
                                            } else {
                                                let _ = tx.send(Ok(val.get("result").cloned().unwrap_or(Value::Null)));
                                            }
                                        }
                                    }
                                }
                                ShimFrame::Exited { code } => {
                                    return Err(format!("agy exited early with code {code:?}"));
                                }
                                _ => {}
                            }
                            if !handled_rpc_response {
                                if let Some(buf) = deferred_frames.as_deref_mut() {
                                    buf.push_back(f);
                                }
                                if frame_seq.is_some()
                                    && let Some(flag) = saw_unhandled_frame.as_deref_mut()
                                {
                                    *flag = true;
                                }
                            }
                            let has_deferred = deferred_frames
                                .as_deref()
                                .is_some_and(|b| !b.is_empty());
                            let saw_any_unhandled = has_deferred
                                || saw_unhandled_frame.as_deref().copied().unwrap_or(false);
                            if let Some(seq) = frame_seq
                                && (saw_unhandled_frame.is_none()
                                    || (handled_rpc_response && !saw_any_unhandled))
                            {
                                shim_seq_tracker.fetch_max(seq, Ordering::Relaxed);
                            }
                        }
                        _ => return Err("agy shim closed".into()),
                    }
                }
            }
        }
    })
}

fn should_allow_acp_session_update(
    cancelling_active_turn: bool,
    has_active_turn: bool,
    has_autonomous_turn: bool,
    update_kind: &str,
) -> bool {
    if cancelling_active_turn {
        return false;
    }
    if !has_active_turn && !has_autonomous_turn {
        return update_kind == "session_info_update";
    }
    if !has_active_turn && has_autonomous_turn {
        return matches!(
            update_kind,
            "tool_call" | "tool_call_update" | "session_info_update"
        );
    }
    true
}

#[allow(clippy::too_many_arguments)]
async fn handle_acp_session_update(
    parent_agent_id: &str,
    session_id: &str,
    update: &Value,
    in_post_turn_wakeup: bool,
    wakeup_tools: &mut WakeupToolRegistry,
    replay_filter: &mut PostWakeupAcpReplayFilter,
    bg_tracker: &mut BackgroundTaskTracker,
    seg_state: &mut AgyStreamSegmentState,
    tool_cache: &mut crate::driver::ToolCallCache<ToolCallDetail>,
    subagent_monitors: &mut HashMap<String, AgySubagentMonitorEntry>,
    last_ask_question_raw: &mut Option<Vec<QuestionItem>>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) -> Option<AcpSignalCancelEvent> {
    let kind = update.get("sessionUpdate").and_then(|v| v.as_str())?;

    if kind == "user_message_chunk" {
        return None;
    }

    match kind {
        "session_info_update" => {
            let title = update
                .get("title")
                .or_else(|| update.pointer("/info/title"))
                .or_else(|| update.pointer("/sessionInfo/title"))
                .and_then(|v| v.as_str())
                .map(|raw| raw.split_whitespace().collect::<Vec<_>>().join(" "))
                .filter(|s| !s.is_empty());
            if let Some(title) = title {
                let _ = evt_tx
                    .send(DriverEvent::SessionTitleUpdated {
                        title: truncate_preview(&title, 120),
                    })
                    .await;
            }
            None
        }
        "agent_message_chunk" => {
            let chunk = update
                .pointer("/content/text")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if chunk.is_empty() {
                return None;
            }
            let (warnings, cleaned_text) = split_acp_runtime_warnings(chunk);
            for warning_msg in warnings {
                warn!(notice = %warning_msg, "Antigravity ACP stream warning");
                let _ = evt_tx
                    .send(DriverEvent::Notice {
                        level: "warning".into(),
                        message: warning_msg,
                    })
                    .await;
            }
            if cleaned_text.is_empty() {
                return None;
            }
            let explicit_id = update
                .get("messageId")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty());
            match replay_filter.handle_message_chunk(explicit_id, &cleaned_text) {
                ReplayChunkOutcome::Suppress => return None,
                ReplayChunkOutcome::FlushAndExit {
                    flushed_other,
                    flushed_same,
                    emit_incoming,
                } => {
                    wakeup_tools.clear_replay_generation();
                    if let Some((th_id, th_text)) = flushed_other {
                        emit_acp_thought_text_to_stream(
                            th_id.as_deref(),
                            &th_text,
                            seg_state,
                            evt_tx,
                        )
                        .await;
                    }
                    emit_acp_message_text_to_stream(
                        flushed_same.0.as_deref(),
                        &flushed_same.1,
                        seg_state,
                        evt_tx,
                    )
                    .await;
                    if emit_incoming {
                        emit_acp_message_text_to_stream(
                            explicit_id,
                            &cleaned_text,
                            seg_state,
                            evt_tx,
                        )
                        .await;
                    }
                }
                ReplayChunkOutcome::EmitNormal => {
                    emit_acp_message_text_to_stream(explicit_id, &cleaned_text, seg_state, evt_tx)
                        .await;
                }
            }
            None
        }
        "agent_thought_chunk" => {
            let chunk = update
                .pointer("/content/text")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if chunk.is_empty() {
                return None;
            }
            let explicit_id = update
                .get("messageId")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty());
            match replay_filter.handle_thought_chunk(explicit_id, chunk) {
                ReplayChunkOutcome::Suppress => return None,
                ReplayChunkOutcome::FlushAndExit {
                    flushed_other,
                    flushed_same,
                    emit_incoming,
                } => {
                    wakeup_tools.clear_replay_generation();
                    if let Some((msg_id, msg_text)) = flushed_other {
                        emit_acp_message_text_to_stream(
                            msg_id.as_deref(),
                            &msg_text,
                            seg_state,
                            evt_tx,
                        )
                        .await;
                    }
                    emit_acp_thought_text_to_stream(
                        flushed_same.0.as_deref(),
                        &flushed_same.1,
                        seg_state,
                        evt_tx,
                    )
                    .await;
                    if emit_incoming {
                        emit_acp_thought_text_to_stream(explicit_id, chunk, seg_state, evt_tx)
                            .await;
                    }
                }
                ReplayChunkOutcome::EmitNormal => {
                    emit_acp_thought_text_to_stream(explicit_id, chunk, seg_state, evt_tx).await;
                }
            }
            None
        }
        "tool_call" | "tool_call_update" => {
            let raw_call_id = update.get("toolCallId").and_then(|v| v.as_str())?;
            let status = match update.get("status").and_then(|v| v.as_str()) {
                Some("completed") => ToolCallStatus::Completed,
                Some("failed") => ToolCallStatus::Failed,
                _ => ToolCallStatus::Running,
            };
            let cached_prev = wakeup_tools
                .lookup_canonical_id(raw_call_id)
                .and_then(|cid| tool_cache.get(cid))
                .or_else(|| tool_cache.get(raw_call_id));
            let incoming_detail = map_agy_tool_detail(update, cached_prev);
            let raw_output_text = extract_acp_raw_output_text(update.get("rawOutput"));
            let frame_is_daemon_bg_tool = transcript_arg_bool(
                update.get("rawInput"),
                &["IsDaemon", "is_daemon", "isDaemon"],
            )
            .unwrap_or(false);
            if frame_is_daemon_bg_tool {
                wakeup_tools.mark_daemon_tool(raw_call_id);
            }
            let is_daemon_bg_tool =
                frame_is_daemon_bg_tool || wakeup_tools.is_daemon_tool(raw_call_id);
            let parsed_bg_start = if status == ToolCallStatus::Failed || is_daemon_bg_tool {
                None
            } else {
                raw_output_text
                    .as_deref()
                    .and_then(|out| parse_bg_task_started(out, session_id))
                    .filter(|(tid, _, _)| !bg_tracker.is_finished(tid))
            };
            let acp_indicates_completion = acp_output_indicates_bg_completion(
                update.get("rawOutput"),
                raw_output_text.as_deref(),
            );
            // Do not let an ACP dispatch-ack `completed` update (e.g. `Run schedule` returning
            // immediately after registering a background timer without an exit code or completion
            // notice) prematurely settle an active background task!
            // Record the exact matched canonical entry so `resolve_acp_tool_with_preserved_bg`
            // reconciles directly into that live background entry and can never emit an orphan
            // non-background `Running` entry.
            let preserved_active_bg_canon = if status == ToolCallStatus::Completed
                && parsed_bg_start.is_none()
                && !acp_indicates_completion
                && !is_daemon_bg_tool
            {
                wakeup_tools.find_active_bg_task_entry(raw_call_id, &incoming_detail, bg_tracker)
            } else {
                None
            };
            let preserve_active_bg_running = preserved_active_bg_canon.is_some();
            let claimed_unbound = if parsed_bg_start.is_none()
                && !is_daemon_bg_tool
                && status != ToolCallStatus::Failed
                && !in_post_turn_wakeup
                && !wakeup_tools.has_background_task(raw_call_id)
            {
                bg_tracker.find_matching_unbound_bg_task(
                    &incoming_detail,
                    status,
                    acp_indicates_completion,
                )
            } else {
                None
            };
            let mut effective_status = if parsed_bg_start.is_some()
                || claimed_unbound.is_some()
                || preserve_active_bg_running
            {
                ToolCallStatus::Running
            } else {
                status
            };
            let incoming_bg_info = parsed_bg_start
                .as_ref()
                .map(|(tid, desc, lp)| BackgroundTaskInfo {
                    task_id: Some(tid.clone()),
                    label: desc.clone(),
                    log_path: lp.clone(),
                })
                .or_else(|| claimed_unbound.as_ref().map(|(_, bg)| bg.clone()));

            let in_acp_replay_window = !in_post_turn_wakeup && replay_filter.is_active();
            let resolved = wakeup_tools.resolve_acp_tool_with_preserved_bg(
                raw_call_id,
                effective_status,
                incoming_detail,
                incoming_bg_info,
                in_post_turn_wakeup,
                in_acp_replay_window,
                preserved_active_bg_canon.as_deref(),
            );
            let (call_id, detail, background_task, matched_prior_replay) = match resolved {
                AcpToolResolution::SkipDuplicate => {
                    // Even if duplicate card suppressed, still bind any matched unbound task & inspect signal-cancellation telemetry
                    let canon_or_raw = wakeup_tools
                        .lookup_canonical_id(raw_call_id)
                        .unwrap_or(raw_call_id);
                    if let Some((ref tid, _)) = claimed_unbound {
                        bg_tracker.bind_unbound_task(tid, canon_or_raw.to_string(), None);
                    }
                    return detect_acp_signal_cancel(
                        canon_or_raw,
                        effective_status,
                        raw_output_text.as_deref(),
                        bg_tracker,
                    );
                }
                AcpToolResolution::Emit {
                    call_id,
                    detail,
                    background_task,
                    matched_prior_replay,
                } => {
                    if let Some((ref tid, _)) = claimed_unbound {
                        bg_tracker.bind_unbound_task(tid, call_id.clone(), background_task.clone());
                    }
                    if is_daemon_bg_tool {
                        wakeup_tools.mark_daemon_tool(&call_id);
                    }
                    (call_id, detail, background_task, matched_prior_replay)
                }
            };

            // Defensive guard: if the raw ACP update was already `Completed`, no new background
            // task was started or bound, and the resolved entry is not tied to any live background
            // task in `bg_tracker`, never leave a ghost `Running` non-background entry open.
            if effective_status == ToolCallStatus::Running
                && status == ToolCallStatus::Completed
                && parsed_bg_start.is_none()
                && claimed_unbound.is_none()
                && background_task.is_none()
                && !bg_tracker.has_active_call_id(&call_id)
            {
                effective_status = ToolCallStatus::Completed;
                let _ = wakeup_tools.finish_tool(&call_id, ToolCallStatus::Completed);
            }

            if in_acp_replay_window {
                flush_replay_buffers_to_stream(replay_filter, seg_state, evt_tx).await;
                if !matched_prior_replay {
                    replay_filter.deactivate();
                    wakeup_tools.clear_replay_generation();
                }
            }

            // Track background tasks launched / completed / signal-terminated via ACP
            let mut signal_cancel = None;
            if let Some((task_id, _desc, log_path)) = parsed_bg_start {
                bg_tracker.record_started(
                    task_id,
                    Some(call_id.clone()),
                    log_path,
                    background_task.clone(),
                );
            } else if matches!(
                effective_status,
                ToolCallStatus::Completed | ToolCallStatus::Failed
            ) {
                if let Some(ref out_str) = raw_output_text {
                    signal_cancel = detect_acp_signal_cancel(
                        &call_id,
                        effective_status,
                        Some(out_str.as_str()),
                        bg_tracker,
                    );
                    if signal_cancel.is_none() {
                        bg_tracker.remove_by_call_id(&call_id);
                    }
                } else {
                    bg_tracker.remove_by_call_id(&call_id);
                }
            }

            seg_state.active_thought_id = None;
            finalize_active_agy_message(seg_state, evt_tx).await;
            if let Some(q_arr) = update
                .pointer("/rawInput/questions")
                .and_then(|v| v.as_array())
                && !q_arr.is_empty()
            {
                *last_ask_question_raw = Some(parse_raw_question_items(q_arr));
            }
            if let ToolCallDetail::Subagent {
                child_agent_id: Some(ref child_conv_id),
                ref role,
                ref prompt_preview,
            } = detail
            {
                if effective_status == ToolCallStatus::Failed {
                    fail_agy_subagent_monitor(child_conv_id, subagent_monitors, evt_tx).await;
                } else {
                    let data_dir_opt = wakeup_tools.agy_data_dir.clone();
                    register_agy_subagent_monitor_in_dir(
                        parent_agent_id,
                        child_conv_id,
                        role,
                        prompt_preview,
                        false,
                        false,
                        data_dir_opt.as_deref(),
                        subagent_monitors,
                        evt_tx,
                    )
                    .await;
                }
            } else if let Some(recipient_id) = extract_send_message_recipient_from_detail(&detail)
                .or_else(|| {
                    let title = update.get("title").and_then(|v| v.as_str()).unwrap_or("");
                    if is_send_message_tool_name(title) {
                        transcript_arg_str(
                            update.get("rawInput"),
                            &[
                                "Recipient",
                                "recipient",
                                "conversationId",
                                "conversation_id",
                                "agent_id",
                            ],
                        )
                    } else {
                        None
                    }
                })
            {
                resume_agy_subagent_monitor(&recipient_id, subagent_monitors, evt_tx).await;
            } else if effective_status == ToolCallStatus::Completed {
                let title = update.get("title").and_then(|v| v.as_str()).unwrap_or("");
                let is_manage = is_manage_subagents_tool_name(title)
                    || matches!(
                        &detail,
                        ToolCallDetail::Generic { tool_name, .. }
                            if is_manage_subagents_tool_name(tool_name)
                    );
                if is_manage {
                    let raw_out_text = extract_acp_raw_output_text(update.get("rawOutput"));
                    let detail_args_fallback: Option<Value> = match &detail {
                        ToolCallDetail::Generic { arguments_json, .. }
                            if !arguments_json.trim().is_empty() =>
                        {
                            serde_json::from_str(arguments_json).ok()
                        }
                        _ => None,
                    };
                    if let Some(target_ids) = extract_manage_subagents_cancel(
                        update.get("rawInput"),
                        raw_out_text.as_deref(),
                    )
                    .or_else(|| {
                        detail_args_fallback.as_ref().and_then(|args| {
                            extract_manage_subagents_cancel(Some(args), raw_out_text.as_deref())
                        })
                    }) {
                        cancel_agy_subagent_monitors(
                            target_ids.as_deref(),
                            subagent_monitors,
                            evt_tx,
                        )
                        .await;
                    }
                }
            }
            if matches!(
                effective_status,
                ToolCallStatus::Completed | ToolCallStatus::Failed
            ) {
                tool_cache.complete(&call_id);
                if raw_call_id != call_id {
                    tool_cache.complete(raw_call_id);
                }
            } else {
                tool_cache.insert(call_id.clone(), detail.clone());
            }
            let _ = evt_tx
                .send(DriverEvent::ToolCall {
                    call_id,
                    status: effective_status,
                    detail,
                    background_task,
                })
                .await;
            signal_cancel
        }
        _ => None,
    }
}

fn map_agy_tool_detail(update: &Value, prev: Option<&ToolCallDetail>) -> ToolCallDetail {
    let kind = update.get("kind").and_then(|v| v.as_str()).unwrap_or("");
    let title = update
        .get("title")
        .and_then(|v| v.as_str())
        .unwrap_or("tool");
    let raw_in = update.get("rawInput");
    let raw_out = update.get("rawOutput");

    if crate::managed_dispatch::is_launch(title) {
        return crate::managed_dispatch::acp_detail(update, prev);
    }

    if matches!(prev, Some(ToolCallDetail::Subagent { .. })) {
        return agy_subagent_detail(update, prev);
    }

    let out_preview = raw_out.and_then(|o| {
        if let Some(s) = o.as_str() {
            Some(truncate_preview(s, 800))
        } else {
            o.get("output")
                .or_else(|| o.get("content"))
                .or_else(|| o.get("result"))
                .and_then(|v| v.as_str())
                .map(|s| truncate_preview(s, 800))
        }
    });

    if kind == "execute"
        || raw_in
            .and_then(|i| {
                i.get("CommandLine")
                    .or_else(|| i.get("command"))
                    .or_else(|| i.get("cmd"))
            })
            .is_some()
    {
        let cmd = raw_in
            .and_then(|i| {
                i.get("CommandLine")
                    .or_else(|| i.get("command"))
                    .or_else(|| i.get("cmd"))
            })
            .and_then(|v| v.as_str())
            .map(ToOwned::to_owned)
            .or_else(|| match prev {
                Some(ToolCallDetail::Shell { command, .. }) => Some(command.clone()),
                _ => None,
            })
            .unwrap_or_else(|| title.to_string());
        let cwd = crate::extract_acp_shell_cwd(raw_in).or_else(|| match prev {
            Some(ToolCallDetail::Shell { cwd, .. }) => cwd.clone(),
            _ => None,
        });
        let exit_code = raw_out
            .and_then(|o| o.get("exitCode"))
            .and_then(|v| v.as_i64())
            .map(|c| c as i32);
        return ToolCallDetail::Shell {
            command: cmd,
            cwd,
            exit_code,
            output_preview: out_preview,
        };
    }

    if kind == "edit" || kind == "write" {
        let path = raw_in
            .and_then(|i| i.get("Path").or_else(|| i.get("TargetFile")))
            .and_then(|v| v.as_str())
            .or_else(|| update.pointer("/locations/0/path").and_then(|v| v.as_str()))
            .map(ToOwned::to_owned)
            .or_else(|| match prev {
                Some(ToolCallDetail::FileEdit { path, .. }) => Some(path.clone()),
                _ => None,
            })
            .unwrap_or_else(|| title.to_string());

        let diff = update
            .get("content")
            .and_then(|c| c.as_array())
            .and_then(|arr| {
                arr.iter().find_map(|item| {
                    if item.get("type").and_then(|t| t.as_str()) == Some("diff") {
                        let old_t = item.get("oldText").and_then(|v| v.as_str()).unwrap_or("");
                        let new_t = item.get("newText").and_then(|v| v.as_str()).unwrap_or("");
                        crate::build_compact_unified_diff(&path, old_t, new_t)
                    } else {
                        None
                    }
                })
            });

        return ToolCallDetail::FileEdit {
            path,
            unified_diff: diff,
        };
    }

    if kind == "read" {
        let path = raw_in
            .and_then(|i| i.get("Path").or_else(|| i.get("AbsolutePath")))
            .and_then(|v| v.as_str())
            .or_else(|| update.pointer("/locations/0/path").and_then(|v| v.as_str()))
            .unwrap_or(title)
            .to_string();
        return ToolCallDetail::FileRead {
            path,
            start_line: None,
            end_line: None,
        };
    }

    if is_subagent_launch_tool(title, raw_in) {
        return agy_subagent_detail(update, prev);
    }
    if let Some(existing) = prev {
        return existing.clone();
    }

    ToolCallDetail::Generic {
        tool_name: title.to_string(),
        arguments_json: raw_in.map(|v| v.to_string()).unwrap_or_default(),
    }
}

fn extract_subagent_conversation_id_from_value(val: &Value) -> Option<String> {
    match val {
        Value::Object(map) => {
            if let Some(id) = map
                .get("conversationId")
                .or_else(|| map.get("conversation_id"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                return Some(id.to_string());
            }
            for key in [
                "content",
                "structuredContent",
                "result",
                "output",
                "stdout",
                "text",
            ] {
                if let Some(sub) = map.get(key)
                    && let Some(found) = extract_subagent_conversation_id_from_value(sub)
                {
                    return Some(found);
                }
            }
            None
        }
        Value::Array(items) => items
            .iter()
            .find_map(extract_subagent_conversation_id_from_value),
        Value::String(text) => extract_subagent_conversation_id(None, Some(text)),
        _ => None,
    }
}

fn agy_subagent_detail(update: &Value, prev: Option<&ToolCallDetail>) -> ToolCallDetail {
    let mut dispatch = crate::managed_dispatch::acp_detail(update, prev);
    let is_failed = update
        .get("status")
        .and_then(|v| v.as_str())
        .is_some_and(|s| s.eq_ignore_ascii_case("failed"));
    if let ToolCallDetail::Subagent { child_agent_id, .. } = &mut dispatch
        && child_agent_id.is_none()
        && !is_failed
    {
        *child_agent_id = extract_subagent_conversation_id(update.get("rawOutput"), None)
            .or_else(|| {
                update
                    .get("content")
                    .and_then(extract_subagent_conversation_id_from_value)
            })
            .or_else(|| {
                update
                    .get("content")
                    .and_then(|c| extract_uuids_from_text(&c.to_string()).into_iter().next())
            });
    }
    dispatch
}

#[allow(clippy::too_many_arguments)]
async fn handle_acp_permission_request(
    val: &Value,
    mode: &SessionMode,
    workspace_cwd: &Path,
    attachments_dir: Option<&Path>,
    active_turn_id: &Option<String>,
    frame_seq: Option<u64>,
    shim: &orbit_shim::ShimClient,
    pending_perms: &mut HashMap<String, PendingPerm>,
    pending_gate_order: &mut VecDeque<String>,
    resolved_perms: &crate::driver::ResolvedPermissionTracker,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let rpc_id = val["id"].clone();
    let provider_rpc_id_json =
        serde_json::to_string(&rpc_id).unwrap_or_else(|_| "null".to_string());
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

    // Check if this is `ask_question` disguised as `session/request_permission`
    let raw_questions_arr = tool_call
        .pointer("/rawInput/questions")
        .and_then(|v| v.as_array());
    if let Some(q_arr) = raw_questions_arr
        && !q_arr.is_empty()
    {
        let parsed_questions = parse_raw_question_items(q_arr);
        let req_id = format!("q_{}", uuid::Uuid::new_v4().simple());
        pending_perms.insert(
            req_id.clone(),
            PendingPerm {
                rpc_id,
                perm_options,
                is_question: true,
                raw_questions: parsed_questions.clone(),
                source_shim_seq: frame_seq.unwrap_or(0),
            },
        );
        pending_gate_order.push_back(req_id.clone());
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(
                AgentStatus::AwaitingPermission {
                    turn_id: active_turn_id.clone().unwrap_or_default(),
                    request_id: req_id.clone(),
                },
            ))
            .await;
        let _ = evt_tx
            .send(DriverEvent::QuestionRequest {
                request_id: req_id,
                questions: parsed_questions,
            })
            .await;
        return;
    }

    let plan_approval = crate::plan_approval::extract_plan_approval_from_acp_tool_call(
        tool_call,
        mode,
        workspace_cwd,
        "antigravity_plan",
    );

    // Auto-approve logic for staged attachment reads, `FullAccess`, or native file edits in `AcceptEdits`.
    // Plan approval gates always require explicit human review.
    let kind_str = tool_call.get("kind").and_then(|v| v.as_str()).unwrap_or("");
    let is_attachment_read = kind_str == "read"
        && attachments_dir.is_some_and(|dir| {
            tool_call
                .get("rawInput")
                .and_then(|i| {
                    i.get("Path")
                        .or_else(|| i.get("AbsolutePath"))
                        .or_else(|| i.get("path"))
                })
                .and_then(|v| v.as_str())
                .or_else(|| {
                    tool_call
                        .pointer("/locations/0/path")
                        .and_then(|v| v.as_str())
                })
                .is_some_and(|p| is_path_within_dir(Path::new(p), dir))
        });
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
                .and_then(|v| v.as_str())
                .unwrap_or("Approve tool execution")
                .to_string()
        });
    let authoritative = crate::acp_tool_call_has_authoritative_identity(tool_call);
    let detail = if plan_approval.is_none() && !authoritative {
        crate::acp_title_only_detail(&title, tool_call)
    } else {
        map_agy_tool_detail(tool_call, None)
    };
    let allowed_decisions = perm_options.allowed_decisions(plan_approval.is_some(), authoritative);
    let provider_routing_json =
        serde_json::to_string(&perm_options).unwrap_or_else(|_| "{}".to_string());

    pending_perms.insert(
        req_id.clone(),
        PendingPerm {
            rpc_id,
            perm_options,
            is_question: false,
            raw_questions: Vec::new(),
            source_shim_seq: frame_seq.unwrap_or(0),
        },
    );
    if !pending_gate_order.contains(&req_id) {
        pending_gate_order.push_back(req_id.clone());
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
    let _ = evt_tx
        .send(DriverEvent::StatusChanged(
            AgentStatus::AwaitingPermission {
                turn_id: active_turn_id.clone().unwrap_or_default(),
                request_id: req_id,
            },
        ))
        .await;
}

fn schema_scalar_to_string(v: &Value) -> Option<String> {
    match v {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(b.to_string()),
        _ => None,
    }
}

/// Parses MCP/ACP `oneOf` / `anyOf` option entries into `(label, wire_value)` pairs.
fn parse_schema_choice_entries(arr: &[Value]) -> Vec<ElicitationOptionMapping> {
    arr.iter()
        .filter_map(|item| {
            let wire_val = item
                .get("const")
                .and_then(schema_scalar_to_string)
                .or_else(|| {
                    item.get("enum")
                        .and_then(|v| v.as_array())
                        .and_then(|a| a.first())
                        .and_then(schema_scalar_to_string)
                })?;
            let label = item
                .get("title")
                .or_else(|| item.get("description"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| wire_val.clone());
            Some(ElicitationOptionMapping {
                label,
                wire_value: wire_val,
            })
        })
        .collect()
}

/// Parses JSON Schema `enum` + optional legacy `enumNames` arrays into option mappings.
fn parse_schema_enum_entries(
    enum_arr: &[Value],
    names_arr: Option<&[Value]>,
) -> Vec<ElicitationOptionMapping> {
    enum_arr
        .iter()
        .enumerate()
        .filter_map(|(idx, val)| {
            let wire_val = schema_scalar_to_string(val)?;
            let label = names_arr
                .and_then(|names| names.get(idx))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| wire_val.clone());
            Some(ElicitationOptionMapping {
                label,
                wire_value: wire_val,
            })
        })
        .collect()
}

/// Extracts selectable options from either multi-select (`items.anyOf` / `items.oneOf` / `items.enum`)
/// or single-select (`oneOf` / `anyOf` / `enum`) JSON Schema property definitions.
fn extract_elicitation_options(prop: &Value, is_multi: bool) -> Vec<ElicitationOptionMapping> {
    if is_multi {
        if let Some(arr) = prop
            .pointer("/items/anyOf")
            .or_else(|| prop.pointer("/items/oneOf"))
            .and_then(|v| v.as_array())
        {
            let parsed = parse_schema_choice_entries(arr);
            if !parsed.is_empty() {
                return parsed;
            }
        }
        if let Some(arr) = prop.pointer("/items/enum").and_then(|v| v.as_array()) {
            let names = prop
                .pointer("/items/enumNames")
                .and_then(|v| v.as_array())
                .map(Vec::as_slice);
            let parsed = parse_schema_enum_entries(arr, names);
            if !parsed.is_empty() {
                return parsed;
            }
        }
    }

    if let Some(arr) = prop
        .get("oneOf")
        .or_else(|| prop.get("anyOf"))
        .and_then(|v| v.as_array())
    {
        let parsed = parse_schema_choice_entries(arr);
        if !parsed.is_empty() {
            return parsed;
        }
    }

    if let Some(arr) = prop.get("enum").and_then(|v| v.as_array()) {
        let names = prop
            .get("enumNames")
            .and_then(|v| v.as_array())
            .map(Vec::as_slice);
        return parse_schema_enum_entries(arr, names);
    }

    Vec::new()
}

/// Computes a natural sort key (`q1`, `q2`, ..., `q10`) so `BTreeMap`-backed schema maps keep field order.
fn natural_field_sort_key(key: &str) -> (&str, Option<u64>, &str) {
    let digit_start = key
        .rfind(|c: char| !c.is_ascii_digit())
        .map_or(0, |i| i + 1);
    let prefix = &key[..digit_start];
    let num = (!key[digit_start..].is_empty())
        .then(|| key[digit_start..].parse::<u64>().ok())
        .flatten();
    (prefix, num, key)
}

/// Parses an ACP `elicitation/create` parameter object into Orbit `QuestionItem`s plus field metadata
/// needed to map user selections and custom answers back to the exact schema wire format.
fn parse_elicitation_request(
    params: &Value,
    fallback_questions: Option<&[QuestionItem]>,
) -> Option<(Vec<QuestionItem>, Vec<ElicitationFieldMeta>)> {
    let props = params
        .pointer("/requestedSchema/properties")
        .and_then(|v| v.as_object())?;

    let mut required_order: HashMap<&str, usize> = HashMap::new();
    if let Some(req_arr) = params
        .pointer("/requestedSchema/required")
        .and_then(|v| v.as_array())
    {
        for (idx, item) in req_arr.iter().enumerate() {
            if let Some(k) = item.as_str() {
                required_order.entry(k).or_insert(idx);
            }
        }
    }

    let mut base_keys: Vec<&str> = props
        .keys()
        .map(String::as_str)
        .filter(|k| !k.ends_with("_other"))
        .collect();
    base_keys.sort_by_key(|k| {
        (
            required_order.get(k).copied().unwrap_or(usize::MAX),
            natural_field_sort_key(k),
        )
    });

    let mut questions = Vec::with_capacity(base_keys.len());
    let mut fields = Vec::with_capacity(base_keys.len());

    for (idx, key) in base_keys.iter().enumerate() {
        let Some(prop) = props.get(*key) else {
            continue;
        };
        let is_multi = prop.get("type").and_then(|v| v.as_str()) == Some("array");
        let title = prop
            .get("title")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let desc = prop
            .get("description")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());

        let (header, q_text) = match (title, desc) {
            (Some(t), Some(d)) if t != d => (Some(t.to_string()), d.to_string()),
            _ => (None, desc.or(title).unwrap_or(key).to_string()),
        };

        let mut raw_opts = extract_elicitation_options(prop, is_multi);
        if raw_opts.is_empty()
            && let Some(fb) = fallback_questions
            && let Some(matched) = fb
                .iter()
                .find(|item| !item.question.trim().is_empty() && item.question.trim() == q_text)
                .or_else(|| (fb.len() == base_keys.len()).then(|| &fb[idx]))
        {
            raw_opts = matched
                .options
                .iter()
                .map(|opt| ElicitationOptionMapping {
                    label: opt.clone(),
                    wire_value: opt.clone(),
                })
                .collect();
        }

        let other_key = format!("{key}_other");
        let mut other_option_value = None;
        let mut other_field_key = None;
        if props.contains_key(&other_key) {
            other_field_key = Some(other_key);
            let mut filtered = Vec::with_capacity(raw_opts.len());
            for opt in raw_opts {
                let is_other_sentinel = opt.wire_value.eq_ignore_ascii_case("other")
                    || opt.wire_value == "__other__"
                    || opt.label.eq_ignore_ascii_case("other");
                if is_other_sentinel {
                    if other_option_value.is_none() {
                        other_option_value = Some(opt.wire_value);
                    }
                } else {
                    filtered.push(opt);
                }
            }
            raw_opts = filtered;
        }

        let display_options = raw_opts.iter().map(|o| o.label.clone()).collect();
        fields.push(ElicitationFieldMeta {
            key: (*key).to_string(),
            is_multi,
            options: raw_opts,
            other_option_value,
            other_field_key,
        });
        questions.push(QuestionItem {
            id: (*key).to_string(),
            header,
            question: q_text,
            options: display_options,
            is_multi_select: is_multi,
        });
    }

    (!questions.is_empty()).then_some((questions, fields))
}

/// Converts user UI answers (labels or free-text) into the wire `content` object expected by ACP
/// `elicitation/create`, routing free-text through `<key>_other` when declared in the schema.
fn build_elicitation_response_content(
    fields: &[ElicitationFieldMeta],
    answers: &[Vec<String>],
) -> serde_json::Map<String, Value> {
    let mut content = serde_json::Map::new();
    for (idx, field) in fields.iter().enumerate() {
        let raw_vals = answers.get(idx).map(Vec::as_slice).unwrap_or(&[]);
        let mut mapped_values: Vec<String> = Vec::new();
        let mut custom_texts: Vec<String> = Vec::new();

        for ans in raw_vals {
            let trimmed = ans.trim();
            if trimmed.is_empty() {
                continue;
            }
            if let Some(found) = field
                .options
                .iter()
                .find(|o| o.wire_value == trimmed || o.label == trimmed)
            {
                if !mapped_values.contains(&found.wire_value) {
                    mapped_values.push(found.wire_value.clone());
                }
            } else {
                custom_texts.push(trimmed.to_string());
            }
        }

        if !custom_texts.is_empty() {
            let joined_custom = custom_texts.join(", ");
            if let (Some(other_val), Some(other_key)) =
                (&field.other_option_value, &field.other_field_key)
            {
                if !field.is_multi {
                    mapped_values.clear();
                }
                if !mapped_values.contains(other_val) {
                    mapped_values.push(other_val.clone());
                }
                content.insert(other_key.clone(), Value::String(joined_custom));
            } else if field.is_multi {
                for c in custom_texts {
                    if !mapped_values.contains(&c) {
                        mapped_values.push(c);
                    }
                }
            } else {
                mapped_values.clear();
                mapped_values.push(joined_custom);
            }
        }

        if field.is_multi {
            content.insert(
                field.key.clone(),
                Value::Array(mapped_values.into_iter().map(Value::String).collect()),
            );
        } else {
            content.insert(
                field.key.clone(),
                Value::String(mapped_values.into_iter().next().unwrap_or_default()),
            );
        }
    }
    content
}

async fn handle_acp_elicitation_request(
    val: &Value,
    active_turn_id: &Option<String>,
    fallback_questions: Option<&[QuestionItem]>,
    pending_elicits: &mut HashMap<String, PendingElicitation>,
    pending_gate_order: &mut VecDeque<String>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let rpc_id = val["id"].clone();
    let Some((questions, fields)) = parse_elicitation_request(&val["params"], fallback_questions)
    else {
        return;
    };

    let req_id = format!("elicit_{}", uuid::Uuid::new_v4().simple());
    pending_elicits.insert(req_id.clone(), PendingElicitation { rpc_id, fields });
    pending_gate_order.push_back(req_id.clone());

    let _ = evt_tx
        .send(DriverEvent::StatusChanged(
            AgentStatus::AwaitingPermission {
                turn_id: active_turn_id.clone().unwrap_or_default(),
                request_id: req_id.clone(),
            },
        ))
        .await;
    let _ = evt_tx
        .send(DriverEvent::QuestionRequest {
            request_id: req_id,
            questions,
        })
        .await;
}

fn is_agy_session_busy_error(err_msg: &str) -> bool {
    let lower = err_msg.to_ascii_lowercase();
    lower.contains("busy")
        || lower.contains("already running")
        || lower.contains("in progress")
        || lower.contains("active turn")
        || lower.contains("concurrent")
}

fn derive_busy_retry_shim_key(base_message_id: Option<&str>, retry_attempt: u32) -> Option<String> {
    if retry_attempt == 0 {
        return base_message_id.map(ToOwned::to_owned);
    }
    base_message_id.map(|mid| {
        let root = mid.split("::retry_").next().unwrap_or(mid);
        format!("{root}::retry_{retry_attempt}")
    })
}

fn derive_queued_drain_shim_key(
    next_q: &QueuedDriverPrompt,
    busy_retry_counts: &HashMap<String, u32>,
) -> (Option<String>, Option<Option<String>>) {
    let retry_attempt = busy_retry_counts.get(&next_q.turn_id).copied().unwrap_or(0);
    let base_shim_key = next_q
        .message_id
        .as_deref()
        .or_else(|| next_q.message_ids.first().map(String::as_str));
    let shim_key = derive_busy_retry_shim_key(base_shim_key, retry_attempt);
    let emit_activated_msg = if retry_attempt > 0 {
        None
    } else {
        Some(next_q.message_id.clone())
    };
    (shim_key, emit_activated_msg)
}

fn record_uncertain_queued_dispatch(
    uncertain_prompts: &mut crate::driver::UncertainPromptTracker,
    turn_id: String,
    shim_key: Option<String>,
    prompt: String,
    message_ids: Vec<String>,
    attempted_rpc_id: Option<i64>,
) {
    uncertain_prompts.record(crate::driver::UncertainPromptDispatch {
        turn_id,
        message_id: shim_key,
        prompt,
        message_ids,
        rpc_key: attempted_rpc_id.map(|id| RpcId::Num(id).as_key()),
        rpc_u64: attempted_rpc_id.and_then(|id| u64::try_from(id).ok()),
        is_mid_turn_inject: false,
        codex_next_had_plan_collab: false,
    });
}
