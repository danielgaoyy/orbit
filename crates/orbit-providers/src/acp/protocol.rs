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
    /// `session/new`/`session/load`; Generic ACP and DeepSeek Harness (`dsh`, whose ACP bridge
    /// ignores `_meta.systemPrompt`) prepend `[System Instructions]` on first prompt.
    pub(crate) fn system_prompt_via_session_meta(&self) -> bool {
        matches!(self, Self::Builtin(kind) if *kind != ProviderKind::Dsh)
    }

    /// Built-in ACP skips `"default"`/`"auto"` and matching boot models; Generic ACP sends
    /// `session/set_model` for any non-empty requested model.
    pub(crate) fn skip_default_auto_model(&self) -> bool {
        matches!(self, Self::Builtin(_))
    }

    /// Generic ACP and DeepSeek Harness (`dsh`) fall back to `configId = "reasoning_effort"` on
    /// runtime effort changes even when `config_options` has not been hydrated (e.g. after cold
    /// shim reattach); other built-in ACP providers only send it when explicitly advertised.
    pub(crate) fn fallback_effort_config_id(&self) -> bool {
        matches!(self, Self::Generic(_) | Self::Builtin(ProviderKind::Dsh))
    }

    /// DeepSeek Harness (`dsh`) configures models exclusively via `session/set_config_option`
    /// (`configId = "model"`) rather than `session/set_model`.
    pub(crate) fn prefers_model_config_option(&self) -> bool {
        matches!(self, Self::Builtin(ProviderKind::Dsh))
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

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct AcpConfigOptionValueMeta {
    pub(crate) value: String,
    pub(crate) name: String,
    pub(crate) description: String,
}

#[derive(Debug, Clone)]
pub(crate) struct AcpConfigOptionMeta {
    pub(crate) id: String,
    pub(crate) category: Option<String>,
    pub(crate) option_values: Vec<String>,
    pub(crate) options: Vec<AcpConfigOptionValueMeta>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum AcpResumeMethod {
    Load,
    Resume,
}

pub(crate) struct OpenedAcpSession {
    pub(crate) session_id: String,
    pub(crate) current_model: Option<String>,
    pub(crate) available_modes: Vec<String>,
    pub(crate) config_options: Vec<AcpConfigOptionMeta>,
    pub(crate) available_models: Vec<orbit_protocol::ProviderModelSpec>,
    pub(crate) has_native_models_object: bool,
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

fn push_flattened_select_options(opts: &[Value], out: &mut Vec<AcpConfigOptionValueMeta>) {
    for opt in opts {
        if let Some(nested) = opt.get("options").and_then(Value::as_array) {
            push_flattened_select_options(nested, out);
            continue;
        }
        let Some(value) = opt
            .get("value")
            .or_else(|| opt.get("id"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        let name = opt
            .get("name")
            .or_else(|| opt.get("label"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(value)
            .to_string();
        let description = opt
            .get("description")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        out.push(AcpConfigOptionValueMeta {
            value: value.to_string(),
            name,
            description,
        });
    }
}

fn flatten_acp_config_select_options(item: &Value) -> Vec<AcpConfigOptionValueMeta> {
    let mut out = Vec::new();
    if let Some(opts) = item.get("options").and_then(Value::as_array) {
        push_flattened_select_options(opts, &mut out);
    }
    out
}

pub(crate) fn parse_acp_effort_slug(raw: &str) -> Option<ReasoningEffort> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "off" | "none" => Some(ReasoningEffort::Off),
        "low" => Some(ReasoningEffort::Low),
        "medium" | "med" => Some(ReasoningEffort::Medium),
        "high" => Some(ReasoningEffort::High),
        "xhigh" | "very_high" => Some(ReasoningEffort::Xhigh),
        "max" => Some(ReasoningEffort::Max),
        "ultra" => Some(ReasoningEffort::Ultra),
        _ => None,
    }
}

fn is_model_config_option(category: Option<&str>, id: &str) -> bool {
    category.is_some_and(|c| c.eq_ignore_ascii_case("model")) || id.eq_ignore_ascii_case("model")
}

fn is_effort_config_option(category: Option<&str>, id: &str) -> bool {
    category.is_some_and(|c| c.eq_ignore_ascii_case("thought_level"))
        || matches!(
            id.to_ascii_lowercase().as_str(),
            "reasoning_effort" | "reasoning-effort" | "thought_level" | "thinking" | "effort"
        )
}

pub(crate) fn extract_current_model_from_session(val: &Value) -> Option<String> {
    if let Some(cur) = val
        .pointer("/models/currentModelId")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return Some(cur.to_string());
    }
    val.get("configOptions")
        .and_then(Value::as_array)
        .and_then(|arr| {
            arr.iter().find_map(|item| {
                let id = item.get("id").and_then(Value::as_str).unwrap_or("");
                let cat = item.get("category").and_then(Value::as_str);
                if !is_model_config_option(cat, id) {
                    return None;
                }
                item.get("currentValue")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned)
            })
        })
}

fn extract_config_option_thinking_options(
    val: &Value,
) -> (
    Option<ReasoningEffort>,
    Vec<orbit_protocol::ThinkingOptionSpec>,
) {
    let Some(arr) = val.get("configOptions").and_then(Value::as_array) else {
        return (None, Vec::new());
    };
    for item in arr {
        let id = item.get("id").and_then(Value::as_str).unwrap_or("");
        let cat = item.get("category").and_then(Value::as_str);
        if !is_effort_config_option(cat, id) {
            continue;
        }
        let default_effort = item
            .get("currentValue")
            .and_then(Value::as_str)
            .and_then(parse_acp_effort_slug);
        let mut thinking_options: Vec<orbit_protocol::ThinkingOptionSpec> = Vec::new();
        for opt in flatten_acp_config_select_options(item) {
            if let Some(eff) = parse_acp_effort_slug(&opt.value)
                && !thinking_options
                    .iter()
                    .any(|existing| existing.effort == eff)
            {
                let label = if opt.name.trim().is_empty() {
                    eff.display_label().to_string()
                } else {
                    opt.name
                };
                let description = (!opt.description.trim().is_empty()).then_some(opt.description);
                thinking_options.push(orbit_protocol::ThinkingOptionSpec {
                    effort: eff,
                    label,
                    description,
                    is_default: default_effort == Some(eff),
                });
            }
        }
        return (default_effort, thinking_options);
    }
    (None, Vec::new())
}

/// Parse ACP session-discovered models from `result.models.availableModels` (used by Hermes ACP
/// and standard ACP servers) with fallback to `result.configOptions` entries carrying
/// `category == "model"` (supporting both flat options and grouped `SessionConfigSelectGroup`
/// arrays such as DeepSeek Harness `dsh`).
pub(crate) fn parse_available_models(
    val: &Value,
    current_model: Option<&str>,
) -> Vec<orbit_protocol::ProviderModelSpec> {
    let mut out: Vec<orbit_protocol::ProviderModelSpec> = Vec::new();
    let mut seen: std::collections::HashSet<String> = std::collections::HashSet::new();
    let effective_current = current_model
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .or_else(|| extract_current_model_from_session(val));
    let (default_effort, thinking_options) = extract_config_option_thinking_options(val);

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
                is_default: effective_current.as_deref().is_some_and(|cur| cur == id),
                default_effort,
                thinking_options: thinking_options.clone(),
                supports_fast_mode: false,
            });
        }
    }

    if out.is_empty()
        && let Some(arr) = val.get("configOptions").and_then(Value::as_array)
    {
        for item in arr {
            let id = item.get("id").and_then(Value::as_str).unwrap_or("");
            let cat = item.get("category").and_then(Value::as_str);
            if !is_model_config_option(cat, id) {
                continue;
            }
            for opt in flatten_acp_config_select_options(item) {
                if !seen.insert(opt.value.clone()) {
                    continue;
                }
                let is_default = effective_current
                    .as_deref()
                    .is_some_and(|cur| cur == opt.value);
                let label = {
                    let candidate = opt.name.trim();
                    let raw = if candidate.is_empty() {
                        opt.value.trim()
                    } else {
                        candidate
                    };
                    if raw.starts_with('[')
                        && let Ok([_prov, model]) = serde_json::from_str::<[String; 2]>(raw)
                        && !model.trim().is_empty()
                    {
                        model.trim().to_string()
                    } else {
                        raw.to_string()
                    }
                };
                out.push(orbit_protocol::ProviderModelSpec {
                    id: opt.value,
                    label,
                    description: opt.description,
                    is_default,
                    default_effort,
                    thinking_options: thinking_options.clone(),
                    supports_fast_mode: false,
                });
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
                    let options = flatten_acp_config_select_options(item);
                    let option_values = options.iter().map(|o| o.value.clone()).collect();
                    Some(AcpConfigOptionMeta {
                        id,
                        category,
                        option_values,
                        options,
                    })
                })
                .collect()
        })
        .unwrap_or_default()
}

pub(crate) fn find_model_config_option(
    config_options: &[AcpConfigOptionMeta],
    requested: &str,
) -> Option<(String, String)> {
    let desired = requested.trim();
    if desired.is_empty() {
        return None;
    }
    let target = config_options
        .iter()
        .find(|opt| is_model_config_option(opt.category.as_deref(), &opt.id))?;
    if target.options.is_empty() {
        return Some((target.id.clone(), desired.to_string()));
    }
    if let Some(exact) = target.options.iter().find(|o| o.value == desired) {
        return Some((target.id.clone(), exact.value.clone()));
    }
    if let Some(ci) = target
        .options
        .iter()
        .find(|o| o.value.eq_ignore_ascii_case(desired))
    {
        return Some((target.id.clone(), ci.value.clone()));
    }
    // Match JSON-encoded `[provider, model]` opaque tuple selectors (used by DeepSeek Harness)
    // when callers pass either the bare model ID (`DeepSeek-V4.1-Flash-1214`) or
    // `provider/model` (`deepseek-spark/DeepSeek-V4.1-Flash-1214`).
    if let Some(tuple_hit) = target.options.iter().find(|o| {
        serde_json::from_str::<[String; 2]>(&o.value)
            .ok()
            .is_some_and(|[prov, model]| {
                model.eq_ignore_ascii_case(desired)
                    || format!("{prov}/{model}").eq_ignore_ascii_case(desired)
                    || format!("{prov}:{model}").eq_ignore_ascii_case(desired)
            })
    }) {
        return Some((target.id.clone(), tuple_hit.value.clone()));
    }
    if let Some(by_name) = target
        .options
        .iter()
        .find(|o| o.name.eq_ignore_ascii_case(desired))
    {
        return Some((target.id.clone(), by_name.value.clone()));
    }
    None
}

pub(crate) fn has_model_config_option(config_options: &[AcpConfigOptionMeta]) -> bool {
    config_options
        .iter()
        .any(|opt| is_model_config_option(opt.category.as_deref(), &opt.id))
}

pub(crate) fn model_config_matches_current(
    config_options: &[AcpConfigOptionMeta],
    current: Option<&str>,
    requested: &str,
) -> bool {
    let Some(cur) = current.map(str::trim).filter(|s| !s.is_empty()) else {
        return false;
    };
    let req = requested.trim();
    if cur == req {
        return true;
    }
    find_model_config_option(config_options, req).is_some_and(|(_, resolved)| resolved == cur)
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
    let target = config_options
        .iter()
        .find(|opt| is_effort_config_option(opt.category.as_deref(), &opt.id))?;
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
    resume_target: Option<(&str, AcpResumeMethod)>,
    requested_model: Option<&str>,
    requested_effort: Option<ReasoningEffort>,
    mode: &SessionMode,
) -> Result<OpenedAcpSession, BootRpcError> {
    let resume_id = resume_target.map(|(sid, _)| sid);
    let is_resume = resume_target.is_some();
    let is_load_resume = matches!(resume_target, Some((_, AcpResumeMethod::Load)));
    let provider_name = dialect.display_name();
    let provider_kind = dialect.provider_kind();
    let method = match resume_target {
        Some((_, AcpResumeMethod::Load)) => "session/load",
        Some((_, AcpResumeMethod::Resume)) => "session/resume",
        None => "session/new",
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
    // `session/resume` does not replay historical turns per ACP spec.
    // Reply `-32601` to any unexpected server->client request and abort immediately on shim exit.
    if is_load_resume {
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

    let mut config_options = parse_config_options(&sess_val);
    let has_native_models_object = sess_val.get("models").is_some_and(Value::is_object);

    let server_current_model = extract_current_model_from_session(&sess_val);
    let mut current_model = server_current_model
        .clone()
        .or_else(|| requested_model.map(ToOwned::to_owned));

    let available_models = parse_available_models(&sess_val, current_model.as_deref());

    // Apply requested model if supplied (R35-02: MUST reserve + persist `shim_rpc_bindings` BEFORE
    // writing to shim stdin; propagate persistence/transport failures immediately!)
    // Skip redundant model switch ONLY when the server explicitly reported a matching current
    // model (either via `/models/currentModelId` or `configOptions[category="model"].currentValue`).
    let boot_req_model = requested_model.map(str::trim).filter(|s| {
        !s.is_empty()
            && !model_config_matches_current(&config_options, server_current_model.as_deref(), s)
            && (!dialect.skip_default_auto_model()
                || (!s.eq_ignore_ascii_case("default") && !s.eq_ignore_ascii_case("auto")))
    });
    if let Some(req_model) = boot_req_model {
        let use_config_option =
            !has_native_models_object && has_model_config_option(&config_options);
        if use_config_option {
            if let Some((opt_id, opt_val)) = find_model_config_option(&config_options, req_model) {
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
                        let updated = parse_config_options(&v);
                        if !updated.is_empty() {
                            config_options = updated;
                        }
                        current_model = extract_current_model_from_session(&v).or(Some(opt_val));
                    }
                    Err(e) if e.is_shim_dead() => return Err(e),
                    Err(_) => {}
                }
            }
        } else {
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
                Err(e)
                    if e.rpc_code() == Some(-32601)
                        && let Some((opt_id, opt_val)) =
                            find_model_config_option(&config_options, req_model) =>
                {
                    let fb_rx = send_acp_control_req(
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
                        Ok(v) => {
                            let updated = parse_config_options(&v);
                            if !updated.is_empty() {
                                config_options = updated;
                            }
                            current_model =
                                extract_current_model_from_session(&v).or(Some(opt_val));
                        }
                        Err(e2) if e2.is_shim_dead() => return Err(e2),
                        Err(_) => {}
                    }
                }
                Err(_) => {}
            }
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
                let updated = parse_config_options(&v);
                if !updated.is_empty() {
                    config_options = updated;
                }
            }
            Err(e) if e.is_shim_dead() => return Err(e),
            Err(_) => {}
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
        has_native_models_object,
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
