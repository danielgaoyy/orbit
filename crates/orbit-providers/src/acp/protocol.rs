//! Unified ACP dialect configuration, session/boot RPCs, segment state, and error classifiers.

use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::Ordering;
use std::time::Duration;

use orbit_protocol::{
    AcpAgentSpec, AgentStatus, ProviderKind, QuestionItem, QuotaSignalKind, ReasoningEffort,
    SessionMode,
};
use orbit_shim::{ShimClient, ShimFrame};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};

use crate::attachments::{AcpPromptMediaCaps, build_acp_prompt_blocks_async};
use crate::driver::{
    DriverEvent, PromptDeliveryReceipt, RpcId, SessionLaunchConfig, SessionRpcRegistry,
    emit_turn_activated,
};

pub(crate) const ACP_BOOT_TIMEOUT: Duration = Duration::from_secs(30);
pub(crate) const SHIM_KILL_WAIT_TIMEOUT: Duration = Duration::from_secs(2);

/// Parameterizes the unified ACP engine for either Generic ACP (`acp_generic`) or one of the 9
/// built-in native ACP providers (`acp_providers`).
#[derive(Debug, Clone)]
pub(crate) enum AcpDialect {
    Generic(Box<AcpAgentSpec>),
    Builtin(ProviderKind),
}

impl AcpDialect {
    pub(crate) fn display_name(&self) -> &str {
        match self {
            Self::Generic(spec) => spec.name.as_str(),
            Self::Builtin(kind) => kind.display_name(),
        }
    }

    pub(crate) fn slug(&self) -> &str {
        match self {
            Self::Generic(_) => "acp",
            Self::Builtin(kind) => kind.slug(),
        }
    }

    pub(crate) fn log_id(&self) -> &str {
        match self {
            Self::Generic(spec) => spec.id.as_str(),
            Self::Builtin(kind) => kind.slug(),
        }
    }

    pub(crate) fn provider_kind(&self) -> ProviderKind {
        match self {
            Self::Generic(_) => ProviderKind::Acp,
            Self::Builtin(kind) => *kind,
        }
    }

    pub(crate) fn is_generic_acp(&self) -> bool {
        matches!(self, Self::Generic(_))
    }

    pub(crate) fn perm_id_prefix(&self) -> &'static str {
        match self {
            Self::Generic(_) => "perm_",
            Self::Builtin(_) => "acp_perm_",
        }
    }

    pub(crate) fn control_provider_label(&self) -> &str {
        match self {
            Self::Generic(_) => "ACP",
            Self::Builtin(kind) => kind.display_name(),
        }
    }

    pub(crate) fn default_session_id(&self) -> &'static str {
        match self {
            Self::Generic(_) => "acp_session",
            Self::Builtin(_) => "unknown",
        }
    }

    /// Built-in ACP providers pass `system_prompt_append` via `_meta.systemPrompt.append` on
    /// `session/new`/`session/load`; Generic ACP prepends `[System Instructions]` on first prompt.
    pub(crate) fn system_prompt_via_session_meta(&self) -> bool {
        matches!(self, Self::Builtin(_))
    }

    /// Built-in ACP skips `"default"`/`"auto"` and matching boot models; Generic ACP sends
    /// `session/set_model` for any non-empty requested model.
    pub(crate) fn skip_default_auto_model(&self) -> bool {
        matches!(self, Self::Builtin(_))
    }

    /// Generic ACP falls back to `configId = "reasoning_effort"` on runtime effort changes even
    /// when not explicitly advertised; built-in ACP only sends `session/set_config_option` when
    /// an effort option is advertised.
    pub(crate) fn fallback_effort_config_id(&self) -> bool {
        matches!(self, Self::Generic(_))
    }

    pub(crate) async fn spawn_fresh_shim(
        &self,
        cfg: &SessionLaunchConfig,
        override_args: Option<Vec<String>>,
    ) -> Result<ShimClient, String> {
        match self {
            Self::Generic(spec) => crate::acp_generic::spawn_fresh_acp_shim(cfg, spec).await,
            Self::Builtin(_) => {
                crate::acp_providers::spawn_fresh_builtin_acp_shim(cfg, override_args).await
            }
        }
    }
}

pub(crate) struct PendingAcpPerm {
    pub(crate) rpc_id: Value,
    pub(crate) perm_options: crate::AcpPermissionOptions,
    pub(crate) is_question: bool,
    pub(crate) raw_questions: Vec<QuestionItem>,
    pub(crate) source_shim_seq: u64,
}

pub(crate) struct PendingAcpPlanModeSwitch {
    pub(crate) request_id: String,
    pub(crate) target_mode: SessionMode,
    pub(crate) previous_mode: SessionMode,
    pub(crate) deferred_perm: Option<(PendingAcpPerm, Value)>,
    pub(crate) delivery_receipt: Option<crate::driver::PermissionDeliveryReceipt>,
}

#[derive(Default)]
pub(crate) struct AcpStreamSegmentState {
    pub(crate) turn_tag: String,
    pub(crate) step_seq: u64,
    pub(crate) active_msg_id: Option<String>,
    pub(crate) active_thought_id: Option<String>,
    pub(crate) msg_accum: HashMap<String, String>,
    pub(crate) thought_accum: HashMap<String, String>,
    pub(crate) reattach_guard: crate::driver::ReattachSegmentGuard,
    pub(crate) deferred_open_segments: crate::driver::DeferredOpenSegments,
    pub(crate) current_frame_seq: Option<u64>,
}

impl AcpStreamSegmentState {
    pub(crate) fn reset_for_turn(&mut self, turn_id: &str) {
        self.reset_for_turn_with_step(turn_id, 0);
    }

    pub(crate) fn reset_for_turn_with_step(&mut self, turn_id: &str, step_seq: u64) {
        self.turn_tag = turn_id.to_string();
        self.step_seq = step_seq;
        self.active_msg_id = None;
        self.active_thought_id = None;
        self.msg_accum.clear();
        self.thought_accum.clear();
        self.reattach_guard.clear();
        self.deferred_open_segments.clear();
    }

    pub(crate) fn clear_active_thought(&mut self) {
        if let Some(tid) = self.active_thought_id.take() {
            self.thought_accum.remove(&tid);
        }
    }

    pub(crate) async fn finalize_active_message(&mut self, evt_tx: &mpsc::Sender<DriverEvent>) {
        if let Some(prev_mid) = self.active_msg_id.take() {
            let (effective_mid, is_reconcile) =
                self.reattach_guard.resolve_replay_item_id(&prev_mid);
            if let Some(prev_text) = self.msg_accum.remove(&effective_mid) {
                let _ = evt_tx
                    .send(DriverEvent::AssistantText {
                        item_id: effective_mid,
                        text: prev_text,
                        streaming: is_reconcile,
                    })
                    .await;
            }
        }
    }

    pub(crate) async fn finalize_all_messages(&mut self, evt_tx: &mpsc::Sender<DriverEvent>) {
        self.active_msg_id = None;
        self.active_thought_id = None;
        self.thought_accum.clear();
        self.deferred_open_segments.clear();
        for (mid, text) in self.msg_accum.drain() {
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

    /// Restores open (`streaming == true`) assistant message accumulators & segment provenance for
    /// a turn entered during cold-reattach replay (R21-01 / R22-02).
    pub(crate) fn hydrate_turn_open_segments(
        &mut self,
        provider_slug: &str,
        turn_id: &str,
        boot_seq: u64,
        historical_open_segments: &mut HashMap<String, Vec<crate::driver::PersistedOpenSegment>>,
    ) {
        let Some(open_segs) = historical_open_segments.remove(turn_id) else {
            return;
        };
        let implicit_prefix = format!("{provider_slug}_msg_{turn_id}_");
        for seg in open_segs {
            if seg.item_id.is_empty() {
                continue;
            }
            if seg.covered_through_shim_seq > 0 {
                self.reattach_guard.insert_provenance(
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
                self.deferred_open_segments.insert(seg.item_id, seg.text);
                continue;
            }
            self.msg_accum.insert(seg.item_id.clone(), seg.text);
            if let Some(suffix) = seg.item_id.strip_prefix(&implicit_prefix)
                && let Ok(n) = suffix.parse::<u64>()
            {
                self.step_seq = self.step_seq.max(n);
                self.active_msg_id = Some(seg.item_id.clone());
            }
        }
    }
}

/// Accumulates optional per-turn ACP usage updates & context window metadata when an ACP
/// server emits `usage_update` notifications or `session/prompt` result usage objects.
#[derive(Debug, Default, Clone, PartialEq)]
pub(crate) struct AcpTurnUsageAccumulator {
    pub(crate) input_tokens: u64,
    pub(crate) output_tokens: u64,
    pub(crate) cache_read_tokens: u64,
    pub(crate) cache_write_tokens: u64,
    pub(crate) last_call_prompt_tokens: Option<u64>,
    pub(crate) context_window_tokens: Option<u64>,
    pub(crate) reported_cost_usd: Option<f64>,
    pub(crate) model: Option<String>,
}

/// Preserves an actively running foreground turn and its live streaming accumulators while
/// cold-reattach replays unconfirmed frames from an earlier settled historical turn (R20-04).
pub(crate) struct SuspendedAcpLiveTurn {
    pub(crate) turn_id: String,
    pub(crate) message_ids: Vec<String>,
    pub(crate) reattached_turn_in_flight: bool,
    pub(crate) active_prompt_rpc_key: Option<String>,
    pub(crate) seg_state: AcpStreamSegmentState,
    pub(crate) turn_usage: AcpTurnUsageAccumulator,
}

#[derive(Debug, Clone)]
pub(crate) struct AcpConfigOptionMeta {
    pub(crate) id: String,
    pub(crate) category: Option<String>,
    pub(crate) option_values: Vec<String>,
}

pub(crate) struct OpenedAcpSession {
    pub(crate) session_id: String,
    pub(crate) current_model: Option<String>,
    pub(crate) available_modes: Vec<String>,
    pub(crate) config_options: Vec<AcpConfigOptionMeta>,
    pub(crate) available_models: Vec<orbit_protocol::ProviderModelSpec>,
}

#[derive(Debug, Clone)]
pub(crate) enum BootRpcError {
    Rpc { message: String, code: Option<i64> },
    ShimExited(String),
    Timeout(String),
    PersistFailed(String),
}

impl BootRpcError {
    pub(crate) fn from_rpc_value(err: Value) -> Self {
        let code = err.get("code").and_then(Value::as_i64);
        let message = err
            .get("message")
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| err.to_string());
        Self::Rpc { message, code }
    }

    pub(crate) fn is_shim_dead(&self) -> bool {
        matches!(self, Self::ShimExited(_))
    }

    pub(crate) fn is_persist_failed(&self) -> bool {
        matches!(self, Self::PersistFailed(_))
    }

    pub(crate) fn rpc_code(&self) -> Option<i64> {
        match self {
            Self::Rpc { code, .. } => *code,
            _ => None,
        }
    }

    pub(crate) fn message(&self) -> &str {
        match self {
            Self::Rpc { message, .. }
            | Self::ShimExited(message)
            | Self::Timeout(message)
            | Self::PersistFailed(message) => message.as_str(),
        }
    }
}

impl std::fmt::Display for BootRpcError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.message())
    }
}

pub(crate) fn build_acp_mcp_servers_http(cfg: &SessionLaunchConfig) -> Value {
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

pub(crate) fn build_acp_mcp_servers_stdio(cfg: &SessionLaunchConfig) -> Value {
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

pub(crate) fn prepend_handoff_context(ctx: Option<String>, prompt: &str) -> String {
    let Some(ctx) = ctx.filter(|c| !c.trim().is_empty()) else {
        return prompt.to_string();
    };
    if prompt.contains("[Prior Conversation Context in this Workspace]") {
        return prompt.to_string();
    }
    format!("{ctx}\n\n{prompt}")
}

/// Parse ACP session-discovered models from `result.models.availableModels` (used by Hermes ACP
/// and standard ACP servers) with fallback to `result.configOptions` entries carrying
/// `category == "model"`.
pub(crate) fn parse_available_models(
    val: &Value,
    current_model: Option<&str>,
) -> Vec<orbit_protocol::ProviderModelSpec> {
    let mut out: Vec<orbit_protocol::ProviderModelSpec> = Vec::new();
    let mut seen: std::collections::HashSet<String> = std::collections::HashSet::new();

    if let Some(arr) = val
        .pointer("/models/availableModels")
        .and_then(Value::as_array)
    {
        for item in arr {
            let Some(id) = item
                .get("modelId")
                .or_else(|| item.get("id"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            if !seen.insert(id.to_string()) {
                continue;
            }
            let label = item
                .get("name")
                .or_else(|| item.get("label"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(id)
                .to_string();
            let description = item
                .get("description")
                .and_then(Value::as_str)
                .map(str::trim)
                .unwrap_or("")
                .to_string();
            out.push(orbit_protocol::ProviderModelSpec {
                id: id.to_string(),
                label,
                description,
                is_default: current_model.is_some_and(|cur| cur == id),
                default_effort: None,
                thinking_options: Vec::new(),
                supports_fast_mode: false,
            });
        }
    }

    if out.is_empty()
        && let Some(arr) = val.get("configOptions").and_then(Value::as_array)
    {
        for item in arr {
            let is_model_opt = item
                .get("category")
                .and_then(Value::as_str)
                .is_some_and(|c| c.eq_ignore_ascii_case("model"))
                || item
                    .get("id")
                    .and_then(Value::as_str)
                    .is_some_and(|id| id.eq_ignore_ascii_case("model"));
            if !is_model_opt {
                continue;
            }
            if let Some(opts) = item.get("options").and_then(Value::as_array) {
                for opt in opts {
                    let Some(id) = opt
                        .get("value")
                        .or_else(|| opt.get("id"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    else {
                        continue;
                    };
                    if !seen.insert(id.to_string()) {
                        continue;
                    }
                    let label = opt
                        .get("name")
                        .or_else(|| opt.get("label"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or(id)
                        .to_string();
                    let description = opt
                        .get("description")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .unwrap_or("")
                        .to_string();
                    out.push(orbit_protocol::ProviderModelSpec {
                        id: id.to_string(),
                        label,
                        description,
                        is_default: current_model.is_some_and(|cur| cur == id),
                        default_effort: None,
                        thinking_options: Vec::new(),
                        supports_fast_mode: false,
                    });
                }
            }
        }
    }

    out
}

pub(crate) fn parse_config_options(val: &Value) -> Vec<AcpConfigOptionMeta> {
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

pub(crate) fn effort_wire_slug(effort: ReasoningEffort) -> &'static str {
    match effort {
        ReasoningEffort::Off => "off",
        ReasoningEffort::Low => "low",
        ReasoningEffort::Medium => "medium",
        ReasoningEffort::High => "high",
        ReasoningEffort::Xhigh => "xhigh",
        ReasoningEffort::Max | ReasoningEffort::Ultra => "max",
    }
}

pub(crate) fn find_effort_config_option(
    config_options: &[AcpConfigOptionMeta],
    effort: ReasoningEffort,
) -> Option<(String, String)> {
    let target = config_options.iter().find(|opt| {
        opt.category
            .as_deref()
            .is_some_and(|c| c.eq_ignore_ascii_case("thought_level"))
            || matches!(
                opt.id.to_ascii_lowercase().as_str(),
                "reasoning_effort" | "reasoning-effort" | "thought_level" | "thinking" | "effort"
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

/// Shared auth/HTTP error classifier powered by `classify_provider_quota_signal` so BOTH Generic
/// ACP and all 9 built-in ACP providers never confuse rate limits/quota exhaustion with auth
/// errors or missing sessions.
pub(crate) fn is_auth_or_http_error(provider: ProviderKind, msg: &str) -> bool {
    let signal = crate::driver::classify_provider_quota_signal(provider, None, msg, None, None);
    if matches!(
        signal.kind,
        QuotaSignalKind::BurstBackoff | QuotaSignalKind::EntitlementExhausted
    ) {
        return false;
    }
    let lower = msg.to_ascii_lowercase();
    signal.kind == QuotaSignalKind::AuthRequired
        || lower.contains("forbidden")
        || lower.contains("cookie")
}

/// Strictly match missing/evicted session errors while rejecting auth/HTTP errors and generic tool
/// errors like `"file not found"`, `"model not found"`, or `"method not found"`.
pub(crate) fn is_missing_session_error(provider: ProviderKind, msg: &str) -> bool {
    if is_auth_or_http_error(provider, msg) {
        return false;
    }
    let lower = msg.to_ascii_lowercase();
    let has_session_noun = lower.contains("session")
        || lower.contains("trajectory")
        || lower.contains("conversation")
        || lower.contains("thread");
    let has_missing_indicator = lower.contains("not found")
        || lower.contains("not_found")
        || lower.contains("does not exist")
        || lower.contains("unknown")
        || lower.contains("invalid")
        || lower.contains("expired")
        || lower.contains("no such");
    has_session_noun && has_missing_indicator
}

pub(crate) fn should_retry_mcp_fallback(
    provider: ProviderKind,
    is_resume: bool,
    err: &BootRpcError,
) -> bool {
    match err {
        BootRpcError::Rpc { message, code } => {
            if is_resume && *code == Some(-32601) {
                return false;
            }
            !is_missing_session_error(provider, message)
                && !is_auth_or_http_error(provider, message)
        }
        BootRpcError::ShimExited(_) | BootRpcError::Timeout(_) | BootRpcError::PersistFailed(_) => {
            false
        }
    }
}

pub(crate) fn should_retry_gemini_acp_flag(provider: ProviderKind, err: &str) -> bool {
    if provider != ProviderKind::GeminiCli {
        return false;
    }
    let lower = err.to_ascii_lowercase();
    lower.contains("experimental-acp")
        || lower.contains("unknown option")
        || lower.contains("unknown argument")
        || lower.contains("unrecognized option")
}

pub(crate) async fn reply_method_not_found(shim: &ShimClient, id_val: &Value, method: &str) {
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

/// Kill the active shim process and wait (up to 2s) for it to exit and release its socket
/// before respawning or returning on boot error.
pub(crate) async fn kill_and_wait_shim(shim: &mut ShimClient) {
    let _ = shim.kill().await;
    let deadline = tokio::time::Instant::now() + SHIM_KILL_WAIT_TIMEOUT;
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            break;
        }
        match tokio::time::timeout(remaining, shim.rx.recv()).await {
            Ok(Some(ShimFrame::Exited { .. })) | Ok(None) | Err(_) => break,
            Ok(Some(_)) => {}
        }
    }
}

pub(crate) async fn send_acp_req(
    shim: &ShimClient,
    next_id: &mut i64,
    rpc_registry: &mut SessionRpcRegistry,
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
/// `session/set_mode`, `session/set_config_option`) (`R35-01` / `R35-02`).
pub(crate) async fn send_acp_control_req(
    shim: &ShimClient,
    next_id: &mut i64,
    rpc_registry: &mut SessionRpcRegistry,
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
pub(crate) async fn send_runtime_acp_control_rpc(
    shim: &ShimClient,
    next_id: &mut i64,
    rpc_registry: &mut SessionRpcRegistry,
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

pub(crate) async fn wait_rpc_during_boot(
    provider_name: &str,
    shim: &mut ShimClient,
    rpc_registry: &mut SessionRpcRegistry,
    pending_rpcs: &mut HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    mut target_rx: oneshot::Receiver<Result<Value, Value>>,
    shim_seq_tracker: &std::sync::atomic::AtomicU64,
) -> Result<Value, BootRpcError> {
    let deadline = tokio::time::Instant::now() + ACP_BOOT_TIMEOUT;
    let mut stderr_tail = String::new();
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(BootRpcError::Timeout(format!(
                "{provider_name} ACP initialization timed out"
            )));
        }
        tokio::select! {
            res = &mut target_rx => {
                return match res {
                    Ok(Ok(v)) => Ok(v),
                    Ok(Err(e)) => Err(BootRpcError::from_rpc_value(e)),
                    Err(_) => Err(BootRpcError::ShimExited("ACP rpc channel dropped".into())),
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
                                    let has_id = val.get("id").filter(|v| !v.is_null()).is_some();
                                    let method = val.get("method").and_then(Value::as_str);
                                    if has_id && let Some(req_method) = method {
                                        if let Some(id_val) = val.get("id").filter(|v| !v.is_null()) {
                                            reply_method_not_found(shim, id_val, req_method).await;
                                        }
                                    } else if has_id && method.is_none()
                                        && let Ok(rid) = serde_json::from_value::<RpcId>(val["id"].clone())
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
                            ShimFrame::StderrLine { line, .. } => {
                                if !line.trim().is_empty() && stderr_tail.len() < 1024 {
                                    if !stderr_tail.is_empty() {
                                        stderr_tail.push('\n');
                                    }
                                    stderr_tail.push_str(line.trim());
                                }
                            }
                            ShimFrame::Exited { code } => {
                                return Err(BootRpcError::ShimExited(if stderr_tail.is_empty() {
                                    format!("{provider_name} exited early with code {code:?}")
                                } else {
                                    format!("{provider_name} exited early (code {code:?}): {stderr_tail}")
                                }));
                            }
                            _ => {}
                        }
                    }
                    Ok(None) => return Err(BootRpcError::ShimExited(format!("{provider_name} shim closed"))),
                    Err(_) => return Err(BootRpcError::Timeout(format!("{provider_name} ACP initialization timed out"))),
                }
            }
        }
    }
}

pub(crate) async fn send_acp_initialize(
    dialect: &AcpDialect,
    shim: &mut ShimClient,
    next_rpc_id: &mut i64,
    rpc_registry: &mut SessionRpcRegistry,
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

    wait_rpc_during_boot(
        dialect.display_name(),
        shim,
        rpc_registry,
        pending_rpcs,
        init_rx,
        shim_seq_tracker,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn open_acp_session(
    dialect: &AcpDialect,
    cfg: &SessionLaunchConfig,
    shim: &mut ShimClient,
    next_rpc_id: &mut i64,
    rpc_registry: &mut SessionRpcRegistry,
    pending_rpcs: &mut HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    resume_id: Option<&str>,
    requested_model: Option<&str>,
    requested_effort: Option<ReasoningEffort>,
    mode: &SessionMode,
) -> Result<OpenedAcpSession, BootRpcError> {
    let is_resume = resume_id.is_some();
    let provider_name = dialect.display_name();
    let provider_kind = dialect.provider_kind();
    let method = if is_resume {
        "session/load"
    } else {
        "session/new"
    };

    let make_params = |mcp_val: Value| {
        let mut params = if let Some(sid) = resume_id {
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
        };
        if dialect.system_prompt_via_session_meta()
            && let Some(append) = cfg
                .system_prompt_append
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
        {
            params["_meta"] = json!({
                "systemPrompt": { "append": append }
            });
        }
        params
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
        provider_name,
        shim,
        rpc_registry,
        pending_rpcs,
        sess_rx,
        &cfg.shim_seq_tracker,
    )
    .await
    {
        Ok(v) => v,
        Err(first_err)
            if cfg.mcp_spec.is_some()
                && should_retry_mcp_fallback(provider_kind, is_resume, &first_err) =>
        {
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
                provider_name,
                shim,
                rpc_registry,
                pending_rpcs,
                fb_rx,
                &cfg.shim_seq_tracker,
            )
            .await
            {
                Ok(v) => v,
                Err(stdio_err)
                    if should_retry_mcp_fallback(provider_kind, is_resume, &stdio_err) =>
                {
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
                        provider_name,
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
                            BootRpcError::Rpc {
                                message: combined,
                                code: empty_err.rpc_code(),
                            }
                        }
                    })?
                }
                Err(stdio_err) => return Err(stdio_err),
            }
        }
        Err(e) => return Err(e),
    };

    // Drain replay notifications on `session/load` until 50ms of quiet (max 3s).
    // Reply `-32601` to any unexpected server->client request and abort immediately on shim exit.
    if is_resume {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            match tokio::time::timeout(Duration::from_millis(50), shim.rx.recv()).await {
                Ok(Some(ShimFrame::Exited { code })) => {
                    return Err(BootRpcError::ShimExited(format!(
                        "{provider_name} exited during session/load replay (code {code:?})"
                    )));
                }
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
                Ok(None) => {
                    return Err(BootRpcError::ShimExited(format!(
                        "{provider_name} shim closed during session/load replay"
                    )));
                }
                Err(_) => break,
            }
        }
    }

    let session_id = sess_val
        .get("sessionId")
        .and_then(Value::as_str)
        .or(resume_id)
        .unwrap_or(dialect.default_session_id())
        .to_string();

    let available_modes: Vec<String> = sess_val
        .pointer("/modes/availableModes")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|m| {
                    m.get("id")
                        .or_else(|| m.get("modeId"))
                        .and_then(Value::as_str)
                        .map(ToOwned::to_owned)
                })
                .collect()
        })
        .unwrap_or_default();

    let config_options = parse_config_options(&sess_val);

    let server_current_model = sess_val
        .pointer("/models/currentModelId")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .map(ToOwned::to_owned);
    let mut current_model = server_current_model
        .clone()
        .or_else(|| requested_model.map(ToOwned::to_owned));

    let available_models = parse_available_models(&sess_val, current_model.as_deref());

    // Apply requested model if supplied (R35-02: MUST reserve + persist `shim_rpc_bindings` BEFORE
    // writing to shim stdin; propagate persistence/transport failures immediately!)
    // Skip redundant `session/set_model` ONLY when the server explicitly reported `currentModelId`
    // matching `requested_model` (avoids Hermes cold network re-validation while preserving startup
    // `session/set_model` for ACP peers that omit `models.currentModelId` from `session/new`).
    let boot_req_model = requested_model.map(str::trim).filter(|s| {
        !s.is_empty()
            && server_current_model.as_deref() != Some(*s)
            && (!dialect.skip_default_auto_model()
                || (!s.eq_ignore_ascii_case("default") && !s.eq_ignore_ascii_case("auto")))
    });
    if let Some(req_model) = boot_req_model {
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
        match wait_rpc_during_boot(
            provider_name,
            shim,
            rpc_registry,
            pending_rpcs,
            rx,
            &cfg.shim_seq_tracker,
        )
        .await
        {
            Ok(v) => {
                current_model = v
                    .pointer("/models/currentModelId")
                    .or_else(|| v.get("modelId"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty())
                    .map(ToOwned::to_owned)
                    .or_else(|| Some(req_model.to_string()));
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
        if let Err(e) = wait_rpc_during_boot(
            provider_name,
            shim,
            rpc_registry,
            pending_rpcs,
            rx,
            &cfg.shim_seq_tracker,
        )
        .await
            && e.is_shim_dead()
        {
            return Err(e);
        }
    }

    // Apply initial mode when non-default
    if !matches!(mode, SessionMode::Default)
        && let Some(wire_mode) = crate::resolve_acp_wire_mode_id(mode, &available_modes)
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
        if let Err(e) = wait_rpc_during_boot(
            provider_name,
            shim,
            rpc_registry,
            pending_rpcs,
            rx,
            &cfg.shim_seq_tracker,
        )
        .await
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
        available_models,
    })
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn dispatch_acp_prompt(
    shim: &ShimClient,
    session_id: &str,
    attachments_dir: Option<&Path>,
    prompt_media_caps: AcpPromptMediaCaps,
    next_rpc_id: &mut i64,
    rpc_registry: &mut SessionRpcRegistry,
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
pub(crate) async fn dispatch_acp_prompt_inner(
    shim: &ShimClient,
    session_id: &str,
    attachments_dir: Option<&Path>,
    prompt_media_caps: AcpPromptMediaCaps,
    next_rpc_id: &mut i64,
    rpc_registry: &mut SessionRpcRegistry,
    active_turn_id: &mut Option<String>,
    active_prompt_rpc_key: &mut Option<String>,
    seg_state: &mut AcpStreamSegmentState,
    evt_tx: &mpsc::Sender<DriverEvent>,
    turn_id: String,
    prompt: String,
    shim_idempotency_key: Option<String>,
    emit_turn_activated_message_id: Option<Option<String>>,
    delivery_receipt: Option<&PromptDeliveryReceipt>,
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
    seg_state.reset_for_turn(&turn_id);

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
