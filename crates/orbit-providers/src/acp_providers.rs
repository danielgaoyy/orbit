//! Dedicated native Rust ACP (Agent Client Protocol) JSON-RPC 2.0 stdio driver
//! powering all 9 ACP-speaking first-class Orbit providers inside `orbit shim` UDS:
//! - OpenCode (`opencode acp`)
//! - Gemini CLI (`gemini --experimental-acp` / `--acp`)
//! - Cursor Agent (`cursor-agent acp`)
//! - GitHub Copilot (`copilot --acp`)
//! - Goose (`goose acp`)
//! - Kimi CLI (`kimi acp`)
//! - Cline (`cline --acp`)
//! - Mistral Vibe (`vibe-acp` / `vibe --acp`)
//! - Augment (`auggie --acp`)

use std::collections::{HashMap, VecDeque};
use std::path::Path;
use std::sync::atomic::Ordering;
use std::time::Duration;

use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus, ProviderKind,
    ProviderModelCatalog, ProviderModelSpec, QuestionItem, ReasoningEffort, SessionMode,
    ToolCallDetail, ToolCallStatus,
};
use orbit_shim::{ShimClient, ShimFrame, ShimMode, ShimSpawnSpec, spawn_detached_shim};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};
use tracing::{debug, warn};

use crate::attachments::{AcpPromptMediaCaps, build_acp_prompt_blocks_async, is_path_within_dir};
use crate::driver::{
    DeferredPromptPriority, DriverCommand, DriverEvent, PromptOrigin, ProviderSessionHandle,
    QueuedDriverPrompt, RpcId, SessionLaunchConfig, emit_dropped_queued_prompts,
    emit_prompt_delivery, emit_shim_frame_boundary, emit_turn_activated,
    hydrate_persisted_deferred_prompts_with_settlement,
};

const ACP_BOOT_TIMEOUT: Duration = Duration::from_secs(30);
const SHIM_KILL_WAIT_TIMEOUT: Duration = Duration::from_secs(2);

/// Return the CLI subcommand / flag arguments required to launch an ACP stdio server
/// for each of the 9 first-class ACP providers.
pub fn acp_spawn_args(provider: ProviderKind, executable: &Path) -> Vec<String> {
    match provider {
        ProviderKind::OpenCode => vec!["acp".to_string()],
        ProviderKind::GeminiCli => {
            if let Ok(custom) = std::env::var("ORBIT_GEMINI_ACP_FLAG") {
                let trimmed = custom.trim();
                if !trimmed.is_empty() {
                    return vec![trimmed.to_string()];
                }
            }
            vec!["--experimental-acp".to_string()]
        }
        ProviderKind::CursorAgent => vec!["acp".to_string()],
        ProviderKind::Copilot => vec!["--acp".to_string()],
        ProviderKind::Goose => vec!["acp".to_string()],
        ProviderKind::Kimi => vec!["acp".to_string()],
        ProviderKind::Cline => vec!["--acp".to_string()],
        ProviderKind::MistralVibe => {
            let stem = executable
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("");
            if stem.eq_ignore_ascii_case("vibe-acp") {
                Vec::new()
            } else {
                vec!["--acp".to_string()]
            }
        }
        ProviderKind::Augment => vec!["--acp".to_string()],
        _ => vec!["acp".to_string()],
    }
}

/// Instant fallback model catalog for each of the 9 ACP providers (zero startup subprocess cost).
pub fn fallback_acp_provider_models(provider: ProviderKind) -> ProviderModelCatalog {
    let spec = |id: &str, label: &str, description: &str, is_default: bool| ProviderModelSpec {
        id: id.to_string(),
        label: label.to_string(),
        description: description.to_string(),
        is_default,
        default_effort: None,
        thinking_options: Vec::new(),
        supports_fast_mode: false,
    };

    match provider {
        ProviderKind::OpenCode => ProviderModelCatalog {
            provider,
            configured_default_model: Some("default".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "default",
                    "OpenCode Default",
                    "Active model configured in OpenCode",
                    true,
                ),
                spec(
                    "anthropic/claude-sonnet-4-5",
                    "Claude Sonnet 4.5",
                    "Anthropic Sonnet via OpenCode",
                    false,
                ),
                spec(
                    "openai/gpt-5",
                    "GPT-5",
                    "OpenAI flagship via OpenCode",
                    false,
                ),
            ],
        },
        ProviderKind::GeminiCli => ProviderModelCatalog {
            provider,
            configured_default_model: Some("auto".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "auto",
                    "Gemini Auto",
                    "Default Gemini CLI model routing",
                    true,
                ),
                spec(
                    "gemini-2.5-pro",
                    "Gemini 2.5 Pro",
                    "Deep reasoning and multi-file edits",
                    false,
                ),
                spec(
                    "gemini-2.5-flash",
                    "Gemini 2.5 Flash",
                    "Fast interactive iteration",
                    false,
                ),
            ],
        },
        ProviderKind::CursorAgent => ProviderModelCatalog {
            provider,
            configured_default_model: Some("auto".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "auto",
                    "Cursor Auto",
                    "Automatic model selection in Cursor Agent",
                    true,
                ),
                spec(
                    "claude-4-sonnet",
                    "Claude 4 Sonnet",
                    "Anthropic Sonnet via Cursor",
                    false,
                ),
                spec("gpt-5", "GPT-5", "OpenAI flagship via Cursor", false),
            ],
        },
        ProviderKind::Copilot => ProviderModelCatalog {
            provider,
            configured_default_model: Some("claude-sonnet-4.5".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "claude-sonnet-4.5",
                    "Claude Sonnet 4.5",
                    "Default Copilot coding model",
                    true,
                ),
                spec(
                    "gpt-5",
                    "GPT-5",
                    "OpenAI flagship via GitHub Copilot",
                    false,
                ),
                spec(
                    "gemini-2.5-pro",
                    "Gemini 2.5 Pro",
                    "Google Gemini via GitHub Copilot",
                    false,
                ),
            ],
        },
        ProviderKind::Goose => ProviderModelCatalog {
            provider,
            configured_default_model: Some("default".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "default",
                    "Goose Default",
                    "Active profile model configured in Goose",
                    true,
                ),
                spec(
                    "claude-sonnet-4-5",
                    "Claude Sonnet 4.5",
                    "Anthropic Sonnet via Goose",
                    false,
                ),
                spec("gpt-5", "GPT-5", "OpenAI flagship via Goose", false),
            ],
        },
        ProviderKind::Kimi => ProviderModelCatalog {
            provider,
            configured_default_model: Some("kimi-k2-thinking".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "kimi-k2-thinking",
                    "Kimi K2 Thinking",
                    "Long-horizon reasoning & agentic coding",
                    true,
                ),
                spec(
                    "kimi-k2",
                    "Kimi K2",
                    "Fast everyday software engineering",
                    false,
                ),
            ],
        },
        ProviderKind::Cline => ProviderModelCatalog {
            provider,
            configured_default_model: Some("default".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "default",
                    "Cline Default",
                    "Active model configured in Cline CLI",
                    true,
                ),
                spec(
                    "claude-sonnet-4-5",
                    "Claude Sonnet 4.5",
                    "Anthropic Sonnet via Cline",
                    false,
                ),
                spec("gpt-5", "GPT-5", "OpenAI flagship via Cline", false),
            ],
        },
        ProviderKind::MistralVibe => ProviderModelCatalog {
            provider,
            configured_default_model: Some("devstral-latest".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "devstral-latest",
                    "Devstral",
                    "Mistral agentic software engineering model",
                    true,
                ),
                spec(
                    "mistral-large-latest",
                    "Mistral Large",
                    "General-purpose reasoning & coding",
                    false,
                ),
            ],
        },
        ProviderKind::Augment => ProviderModelCatalog {
            provider,
            configured_default_model: Some("default".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "default",
                    "Augment Default",
                    "Active model configured in Auggie",
                    true,
                ),
                spec(
                    "claude-sonnet-4-5",
                    "Claude Sonnet 4.5",
                    "Anthropic Sonnet via Augment",
                    false,
                ),
            ],
        },
        other => ProviderModelCatalog {
            provider: other,
            configured_default_model: Some("default".into()),
            configured_default_effort: None,
            models: vec![spec(
                "default",
                other.display_name(),
                "Provider default model",
                true,
            )],
        },
    }
}

fn build_acp_spawn_spec(
    cfg: &SessionLaunchConfig,
    override_args: Option<Vec<String>>,
) -> ShimSpawnSpec {
    let args = override_args.unwrap_or_else(|| acp_spawn_args(cfg.provider, &cfg.executable));
    let mut env = cfg.extra_env.clone();
    env.insert("NO_COLOR".into(), "1".into());
    crate::shell_snapshot::merge_cached_shell_env_into_map(&mut env);

    ShimSpawnSpec {
        sandbox: cfg.sandbox.clone(),
        egress_proxy_url: None,
        shim_id: format!("{}_{}", cfg.provider.slug(), cfg.agent_id),
        mode: ShimMode::Stdio,
        program: cfg.executable.to_string_lossy().to_string(),
        args,
        cwd: cfg.cwd.clone(),
        env,
        cleanup_paths: Vec::new(),
    }
}

pub async fn spawn_acp_provider_session(
    cfg: SessionLaunchConfig,
) -> Result<ProviderSessionHandle, String> {
    if cfg.native_fork_only {
        return Err(format!(
            "{} eager native fork is deferred to handoff on first prompt",
            cfg.provider.display_name()
        ));
    }
    let reattached = crate::driver::try_reattach_surviving_shim(&cfg).await?;

    let (shim, is_reattached) = if let Some(existing) = reattached {
        (existing, true)
    } else {
        let spec = build_acp_spawn_spec(&cfg, None);
        let fresh = spawn_detached_shim(&cfg.orbit_exe, &cfg.shim_socket, &spec)
            .await
            .map_err(|e| format!("failed to spawn {} shim: {e}", cfg.provider.display_name()))?;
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

/// Kill the active shim process and wait (up to 2s) for it to exit and release its socket
/// before respawning or returning on boot error.
async fn kill_and_wait_shim(shim: &mut ShimClient) {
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

#[derive(Debug)]
enum BootRpcError {
    RpcError(Value),
    Timeout(String),
    Exited(String),
    Transport(String),
    PersistFailed(String),
}

impl BootRpcError {
    fn is_fatal_transport(&self) -> bool {
        matches!(self, Self::Exited(_) | Self::Transport(_))
    }

    fn message(&self) -> String {
        match self {
            Self::RpcError(v) => v
                .get("message")
                .and_then(Value::as_str)
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| v.to_string()),
            Self::Timeout(s) | Self::Exited(s) | Self::Transport(s) | Self::PersistFailed(s) => {
                s.clone()
            }
        }
    }

    fn rpc_code(&self) -> Option<i64> {
        match self {
            Self::RpcError(v) => v.get("code").and_then(Value::as_i64),
            _ => None,
        }
    }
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

impl AcpStreamSegmentState {
    fn reset_for_turn(&mut self, turn_id: &str) {
        self.reset_for_turn_with_step(turn_id, 0);
    }

    fn reset_for_turn_with_step(&mut self, turn_id: &str, step_seq: u64) {
        self.turn_tag = turn_id.to_string();
        self.step_seq = step_seq;
        self.active_msg_id = None;
        self.active_thought_id = None;
        self.msg_accum.clear();
        self.thought_accum.clear();
        self.reattach_guard.clear();
        self.deferred_open_segments.clear();
    }

    fn clear_active_thought(&mut self) {
        if let Some(tid) = self.active_thought_id.take() {
            self.thought_accum.remove(&tid);
        }
    }

    async fn finalize_active_message(&mut self, evt_tx: &mpsc::Sender<DriverEvent>) {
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

    async fn finalize_all_messages(&mut self, evt_tx: &mpsc::Sender<DriverEvent>) {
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

    fn hydrate_turn_open_segments(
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

struct PendingAcpPerm {
    rpc_id: Value,
    perm_options: crate::AcpPermissionOptions,
    is_question: bool,
    raw_questions: Vec<QuestionItem>,
    source_shim_seq: u64,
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

struct PendingAcpPlanModeSwitch {
    request_id: String,
    target_mode: SessionMode,
    previous_mode: SessionMode,
    deferred_perm: Option<(PendingAcpPerm, Value)>,
    delivery_receipt: Option<crate::driver::PermissionDeliveryReceipt>,
}

struct OpenedAcpSession {
    session_id: String,
    current_model: Option<String>,
    available_modes: Vec<String>,
    effort_config_option_id: Option<String>,
}

fn build_mcp_servers_http(cfg: &SessionLaunchConfig) -> Value {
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

fn build_mcp_servers_stdio(cfg: &SessionLaunchConfig) -> Value {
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

/// Strictly match missing/evicted session errors by requiring a session noun alongside a missing
/// or unknown/expired indicator, so runtime tool errors like `"file not found"` or
/// `"model not found"` never reset a live session.
fn is_missing_session_error(msg: &str) -> bool {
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

fn should_retry_gemini_acp_flag(provider: ProviderKind, err: &str) -> bool {
    if provider != ProviderKind::GeminiCli {
        return false;
    }
    let lower = err.to_ascii_lowercase();
    lower.contains("experimental-acp")
        || lower.contains("unknown option")
        || lower.contains("unknown argument")
        || lower.contains("unrecognized option")
}

fn resolve_acp_mode_id(mode: &SessionMode, available_modes: &[String]) -> Option<String> {
    crate::resolve_acp_wire_mode_id(mode, available_modes)
}

fn parse_acp_mode_id(mode_id: &str) -> SessionMode {
    crate::parse_acp_wire_mode_id(mode_id)
}

fn acp_effort_wire_value(effort: ReasoningEffort) -> &'static str {
    match effort {
        ReasoningEffort::Off => "off",
        ReasoningEffort::Low => "low",
        ReasoningEffort::Medium => "medium",
        ReasoningEffort::High => "high",
        ReasoningEffort::Xhigh => "xhigh",
        ReasoningEffort::Max | ReasoningEffort::Ultra => "max",
    }
}

fn find_acp_effort_config_option_id(sess_val: &Value) -> Option<String> {
    let arr = sess_val.get("configOptions")?.as_array()?;
    for opt in arr {
        let Some(id) = opt.get("id").and_then(Value::as_str) else {
            continue;
        };
        let lower = id.trim().to_ascii_lowercase();
        if matches!(
            lower.as_str(),
            "reasoning_effort" | "reasoning-effort" | "effort" | "thinking" | "thought_level"
        ) {
            return Some(id.to_string());
        }
    }
    None
}

async fn send_acp_req(
    shim: &ShimClient,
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
        return Err(BootRpcError::Transport(format!(
            "failed to send {method}: {e}"
        )));
    }
    Ok(rx)
}

/// Unified pre-write persistence + send path for startup built-in ACP control RPCs (`R35-01` / `R35-02`).
async fn send_acp_control_req(
    shim: &ShimClient,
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
        return Err(BootRpcError::Transport(format!(
            "failed to send {method}: {e}"
        )));
    }
    Ok(rx)
}

/// Unified pre-write persistence + send path for runtime built-in ACP control RPCs (`R35-01` / `R35-02`).
async fn send_runtime_acp_control_rpc(
    shim: &ShimClient,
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

enum BuiltinAcpSettingEffect {
    Mode(SessionMode),
    Model(String),
    Effort(ReasoningEffort),
}

/// Non-blocking, pipe-confirmed, JSON-RPC response-confirmed settings update for built-in ACP
/// providers (`R36-01` / `R36-02` / `R37-01` / `R37-02`).
#[allow(clippy::too_many_arguments)]
async fn start_builtin_acp_runtime_settings(
    provider_name: &str,
    shim: &ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    session_id: &str,
    available_modes: &[String],
    effort_config_option_id: Option<&str>,
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    mode: &mut SessionMode,
    current_model: &mut Option<String>,
    pending_control_batches: &mut HashMap<
        String,
        crate::driver::PendingControlBatch<BuiltinAcpSettingEffect>,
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
        BuiltinAcpSettingEffect,
    )> = Vec::new();
    let mut local_only_mode: Option<SessionMode> = None;

    if let Some(md) = new_mode {
        if let Some(mode_id) =
            crate::resolve_acp_transition_wire_mode_id(mode, &md, available_modes)
        {
            let tv = serde_json::to_string(&md).unwrap_or_else(|_| "\"default\"".to_string());
            planned.push((
                "session/set_mode",
                "mode",
                tv,
                json!({
                    "sessionId": session_id,
                    "modeId": mode_id
                }),
                BuiltinAcpSettingEffect::Mode(md),
            ));
        } else if matches!(mode, SessionMode::Plan)
            && !matches!(md, SessionMode::Plan)
            && !available_modes.is_empty()
        {
            let err = format!(
                "{provider_name} does not advertise a compatible native mode to exit Plan into `{md:?}`"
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
    if let Some(m) = model
        .as_deref()
        .map(str::trim)
        .filter(|s| {
            !s.is_empty() && !s.eq_ignore_ascii_case("default") && !s.eq_ignore_ascii_case("auto")
        })
        .map(ToOwned::to_owned)
    {
        planned.push((
            "session/set_model",
            "model",
            m.clone(),
            json!({
                "sessionId": session_id,
                "modelId": m
            }),
            BuiltinAcpSettingEffect::Model(m),
        ));
    }
    if let (Some(opt_id), Some(eff)) = (effort_config_option_id, effort) {
        let tv = serde_json::to_string(&eff).unwrap_or_default();
        planned.push((
            "session/set_config_option",
            "effort",
            tv,
            json!({
                "sessionId": session_id,
                "configId": opt_id,
                "value": acp_effort_wire_value(eff),
            }),
            BuiltinAcpSettingEffect::Effort(eff),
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
                    message: format!("Failed to persist {provider_name} control RPC batch: {err}"),
                })
                .await;
            if let Some(tx) = ack {
                tx.send(crate::driver::ControlCommandOutcome::Rejected { error: err });
            }
            return;
        }
    };

    if let Some(tx) = ack {
        let mut steps: VecDeque<crate::driver::PendingControlStep<BuiltinAcpSettingEffect>> =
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
            provider_name,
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
                    message: format!("Failed to send {provider_name} {method}: {err}"),
                })
                .await;
            return;
        }
        match effect {
            BuiltinAcpSettingEffect::Mode(md) => {
                *mode = md;
            }
            BuiltinAcpSettingEffect::Model(m) => {
                *current_model = Some(m);
            }
            BuiltinAcpSettingEffect::Effort(_) => {}
        }
    }

    if let Some(md) = local_only_mode {
        *mode = md;
    }
}

async fn wait_acp_rpc_during_boot(
    provider_name: &str,
    shim: &mut ShimClient,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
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
                    Ok(Err(e)) => Err(BootRpcError::RpcError(e)),
                    Err(_) => Err(BootRpcError::Transport("ACP rpc channel dropped".into())),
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
                                let Ok(val) = serde_json::from_str::<Value>(&line) else {
                                    continue;
                                };
                                let has_id = val.get("id").filter(|v| !v.is_null()).is_some();
                                let method = val.get("method").and_then(Value::as_str);

                                if has_id && method.is_none() {
                                    if let Ok(rid) = serde_json::from_value::<RpcId>(val["id"].clone()) {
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
                                } else if has_id && let Some(req_method) = method {
                                    // Reply immediately to any server->client RPC during boot so the
                                    // ACP server never deadlocks waiting for a response.
                                    let resp = json!({
                                        "jsonrpc": "2.0",
                                        "id": val["id"],
                                        "error": {
                                            "code": -32601,
                                            "message": format!("Method not supported during boot: {req_method}")
                                        }
                                    })
                                    .to_string();
                                    let _ = shim.write_stdin_line(resp).await;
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
                                return Err(BootRpcError::Exited(if stderr_tail.is_empty() {
                                    format!("{provider_name} exited early with code {code:?}")
                                } else {
                                    format!("{provider_name} exited early (code {code:?}): {stderr_tail}")
                                }));
                            }
                            _ => {}
                        }
                    }
                    Ok(None) => return Err(BootRpcError::Exited(format!("{provider_name} shim closed"))),
                    Err(_) => return Err(BootRpcError::Timeout(format!("{provider_name} ACP initialization timed out"))),
                }
            }
        }
    }
}

async fn send_acp_initialize(
    cfg: &SessionLaunchConfig,
    shim: &mut ShimClient,
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    pending_rpcs: &mut HashMap<String, oneshot::Sender<Result<Value, Value>>>,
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

    wait_acp_rpc_during_boot(
        cfg.provider.display_name(),
        shim,
        rpc_registry,
        pending_rpcs,
        init_rx,
        &cfg.shim_seq_tracker,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn open_acp_session(
    cfg: &SessionLaunchConfig,
    shim: &mut ShimClient,
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    pending_rpcs: &mut HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    resume_id: Option<&str>,
    requested_model: Option<&str>,
    requested_effort: Option<ReasoningEffort>,
    mode: &SessionMode,
) -> Result<OpenedAcpSession, BootRpcError> {
    let is_resume = resume_id.is_some();
    let provider_name = cfg.provider.display_name();

    let build_open_req = |mcp_val: Value| {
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
        if let Some(append) = cfg
            .system_prompt_append
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            params["_meta"] = json!({
                "systemPrompt": { "append": append }
            });
        }
        let method = if is_resume {
            "session/load"
        } else {
            "session/new"
        };
        (method, params)
    };

    let (method, params) = build_open_req(build_mcp_servers_http(cfg));
    let sess_rx = send_acp_req(
        shim,
        next_rpc_id,
        rpc_registry,
        pending_rpcs,
        method,
        params,
    )
    .await?;

    let sess_val = match wait_acp_rpc_during_boot(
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
                && matches!(first_err, BootRpcError::RpcError(_))
                && !(is_resume
                    && (is_missing_session_error(&first_err.message())
                        || first_err.rpc_code() == Some(-32601))) =>
        {
            // Fallback 1: stdio MCP descriptor for ACP agents that don't accept Streamable HTTP
            let (fb_method, fb_params) = build_open_req(build_mcp_servers_stdio(cfg));
            let fb_rx = send_acp_req(
                shim,
                next_rpc_id,
                rpc_registry,
                pending_rpcs,
                fb_method,
                fb_params,
            )
            .await?;
            match wait_acp_rpc_during_boot(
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
                    if matches!(stdio_err, BootRpcError::RpcError(_))
                        && !(is_resume
                            && (is_missing_session_error(&stdio_err.message())
                                || stdio_err.rpc_code() == Some(-32601))) =>
                {
                    // Fallback 2: empty MCP servers if the provider rejects injected MCP servers
                    let (empty_method, empty_params) = build_open_req(json!([]));
                    let empty_rx = send_acp_req(
                        shim,
                        next_rpc_id,
                        rpc_registry,
                        pending_rpcs,
                        empty_method,
                        empty_params,
                    )
                    .await?;
                    wait_acp_rpc_during_boot(
                        provider_name,
                        shim,
                        rpc_registry,
                        pending_rpcs,
                        empty_rx,
                        &cfg.shim_seq_tracker,
                    )
                    .await?
                }
                Err(e) => return Err(e),
            }
        }
        Err(e) => return Err(e),
    };

    // Drain replay notifications on `session/load` until 50ms of quiet, aborting immediately if the shim exits
    if is_resume {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            match tokio::time::timeout(Duration::from_millis(50), shim.rx.recv()).await {
                Ok(Some(ShimFrame::Exited { code })) => {
                    return Err(BootRpcError::Exited(format!(
                        "{provider_name} exited during session/load replay (code {code:?})"
                    )));
                }
                Ok(Some(frame)) => {
                    if let Some(seq) = frame.seq() {
                        cfg.shim_seq_tracker.fetch_max(seq, Ordering::Relaxed);
                    }
                }
                Ok(None) => {
                    return Err(BootRpcError::Exited(format!(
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
        .unwrap_or("unknown")
        .to_string();

    let available_modes: Vec<String> = sess_val
        .pointer("/modes/availableModes")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|item| {
                    item.get("id")
                        .or_else(|| item.get("modeId"))
                        .and_then(Value::as_str)
                        .map(ToOwned::to_owned)
                })
                .collect()
        })
        .unwrap_or_default();

    let effort_config_option_id = find_acp_effort_config_option_id(&sess_val);

    let mut current_model = sess_val
        .pointer("/models/currentModelId")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .map(ToOwned::to_owned)
        .or_else(|| requested_model.map(ToOwned::to_owned));

    if let Some(req_model) = requested_model.map(str::trim).filter(|s| {
        !s.is_empty() && !s.eq_ignore_ascii_case("default") && !s.eq_ignore_ascii_case("auto")
    }) && current_model.as_deref() != Some(req_model)
    {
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
        match wait_acp_rpc_during_boot(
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
            Err(e) if e.is_fatal_transport() => return Err(e),
            Err(_) => {}
        }
    }

    if let (Some(opt_id), Some(eff)) = (effort_config_option_id.as_deref(), requested_effort) {
        let rx = send_acp_control_req(
            shim,
            next_rpc_id,
            rpc_registry,
            pending_rpcs,
            "session/set_config_option",
            json!({
                "sessionId": session_id,
                "configId": opt_id,
                "value": acp_effort_wire_value(eff),
            }),
        )
        .await?;
        if let Err(e) = wait_acp_rpc_during_boot(
            provider_name,
            shim,
            rpc_registry,
            pending_rpcs,
            rx,
            &cfg.shim_seq_tracker,
        )
        .await
            && e.is_fatal_transport()
        {
            return Err(e);
        }
    }

    if !matches!(mode, SessionMode::Default)
        && let Some(mode_id) = resolve_acp_mode_id(mode, &available_modes)
    {
        let rx = send_acp_control_req(
            shim,
            next_rpc_id,
            rpc_registry,
            pending_rpcs,
            "session/set_mode",
            json!({
                "sessionId": session_id,
                "modeId": mode_id
            }),
        )
        .await?;
        if let Err(e) = wait_acp_rpc_during_boot(
            provider_name,
            shim,
            rpc_registry,
            pending_rpcs,
            rx,
            &cfg.shim_seq_tracker,
        )
        .await
            && e.is_fatal_transport()
        {
            return Err(e);
        }
    }

    Ok(OpenedAcpSession {
        session_id,
        current_model,
        available_modes,
        effort_config_option_id,
    })
}

#[allow(clippy::too_many_arguments)]
async fn dispatch_acp_prompt(
    shim: &ShimClient,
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
    shim: &ShimClient,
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

async fn emit_status_after_perm_resolve(
    active_turn_id: &Option<String>,
    pending_perms: &HashMap<String, PendingAcpPerm>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    if let Some(next_req_id) = pending_perms.keys().next().cloned() {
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

async fn finalize_and_emit_unexpected_exit(
    seg_state: &mut AcpStreamSegmentState,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    seg_state.finalize_all_messages(evt_tx).await;
    let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
}

#[cfg(test)]
async fn run_acp_actor(
    cfg: SessionLaunchConfig,
    shim: ShimClient,
    is_reattached: bool,
    cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
) {
    Box::pin(run_acp_actor_with_readiness(
        cfg,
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
    mut shim: ShimClient,
    is_reattached: bool,
    mut cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
    ready_tx: Option<tokio::sync::watch::Sender<crate::driver::DriverReadiness>>,
) {
    let provider_name = cfg.provider.display_name();
    let provider_slug = cfg.provider.slug();
    let mut rpc_registry =
        crate::driver::SessionRpcRegistry::from_session_config(&cfg, &shim, is_reattached);
    let mut next_rpc_id: i64 = rpc_registry.initial_next_rpc_id(is_reattached, 100_000, 1);
    let mut pending_rpcs: HashMap<String, oneshot::Sender<Result<Value, Value>>> = HashMap::new();
    let mut inject_handoff_on_next_prompt = false;
    let mut prompt_media_caps = AcpPromptMediaCaps::default();
    let mut recovered_missing_session = false;
    let mut pending_handoff_context = cfg.fallback_handoff_context.clone();

    let (mut session_id, mut current_model, mut available_modes, mut effort_config_option_id) =
        if is_reattached && let Some(ref sid) = cfg.resume_session_id {
            (sid.clone(), cfg.model.clone(), Vec::new(), None)
        } else {
            // 1. `initialize` (with Gemini CLI `--experimental-acp` -> `--acp` transparent fallback)
            let init_result = match send_acp_initialize(
                &cfg,
                &mut shim,
                &mut next_rpc_id,
                &mut rpc_registry,
                &mut pending_rpcs,
            )
            .await
            {
                Ok(v) => v,
                Err(first_err)
                    if should_retry_gemini_acp_flag(cfg.provider, &first_err.message()) =>
                {
                    let first_msg = first_err.message();
                    warn!(
                        agent_id = %cfg.agent_id,
                        error = %first_msg,
                        "Gemini CLI rejected --experimental-acp; retrying with --acp"
                    );
                    kill_and_wait_shim(&mut shim).await;
                    cfg.shim_seq_tracker.store(0, Ordering::Relaxed);
                    pending_rpcs.clear();
                    let retry_spec = build_acp_spawn_spec(&cfg, Some(vec!["--acp".to_string()]));
                    match spawn_detached_shim(&cfg.orbit_exe, &cfg.shim_socket, &retry_spec).await {
                        Ok(mut retry_shim) => {
                            rpc_registry.reset_for_fresh_shim(&retry_shim);
                            next_rpc_id = 1;
                            match send_acp_initialize(
                                &cfg,
                                &mut retry_shim,
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut pending_rpcs,
                            )
                            .await
                            {
                                Ok(v) => {
                                    shim = retry_shim;
                                    v
                                }
                                Err(e) => {
                                    kill_and_wait_shim(&mut retry_shim).await;
                                    let _ = evt_tx
                                        .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                            message: format!(
                                                "{provider_name} ACP initialize failed: {}",
                                                e.message()
                                            ),
                                            recoverable: false,
                                        }))
                                        .await;
                                    return;
                                }
                            }
                        }
                        Err(e) => {
                            let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                    message: format!("{provider_name} retry shim failed: {e}"),
                                    recoverable: false,
                                }))
                                .await;
                            return;
                        }
                    }
                }
                Err(err) => {
                    let msg = err.message();
                    warn!(
                        agent_id = %cfg.agent_id,
                        provider = %provider_slug,
                        error = %msg,
                        "ACP initialize failed"
                    );
                    kill_and_wait_shim(&mut shim).await;
                    let _ = evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Error {
                            message: format!("{provider_name} ACP initialize failed: {msg}"),
                            recoverable: false,
                        }))
                        .await;
                    return;
                }
            };

            // Per ACP specification, `loadSession` defaults to `false` when omitted.
            let supports_load_session = init_result
                .pointer("/agentCapabilities/loadSession")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            prompt_media_caps = AcpPromptMediaCaps::from_acp_initialize(&init_result);

            // 2. `session/load` or `session/new` (with fallback to fresh session + handoff context)
            let desired_resume = if supports_load_session {
                cfg.resume_session_id.as_deref()
            } else {
                if cfg.resume_session_id.is_some() {
                    inject_handoff_on_next_prompt = true;
                }
                None
            };

            let opened = match open_acp_session(
                &cfg,
                &mut shim,
                &mut next_rpc_id,
                &mut rpc_registry,
                &mut pending_rpcs,
                desired_resume,
                cfg.model.as_deref(),
                cfg.effort,
                &cfg.mode,
            )
            .await
            {
                Ok(s) => s,
                Err(first_err)
                    if desired_resume.is_some()
                        && matches!(first_err, BootRpcError::RpcError(_)) =>
                {
                    let first_msg = first_err.message();
                    warn!(
                        agent_id = %cfg.agent_id,
                        provider = %provider_slug,
                        old_session_id = ?desired_resume,
                        error = %first_msg,
                        "ACP session/load failed; transparently falling back to session/new with handoff context"
                    );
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
                            recovered_missing_session = true;
                            let _ = evt_tx
                                .send(DriverEvent::Notice {
                                    level: "info".into(),
                                    message: format!(
                                        "Previous {provider_name} session could not be loaded; started a fresh session with recent conversation context."
                                    ),
                                })
                                .await;
                            fresh
                        }
                        Err(e) => {
                            kill_and_wait_shim(&mut shim).await;
                            let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                    message: format!(
                                        "{provider_name} session open failed: {first_msg} (fresh fallback: {})",
                                        e.message()
                                    ),
                                    recoverable: false,
                                }))
                                .await;
                            return;
                        }
                    }
                }
                Err(e) => {
                    kill_and_wait_shim(&mut shim).await;
                    let _ = evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Error {
                            message: format!(
                                "{provider_name} session open failed: {}",
                                e.message()
                            ),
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
                opened.effort_config_option_id,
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
    if !is_reattached {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
    }

    let mut mode = cfg.mode.clone();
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
    let mut last_dispatched_prompt: Option<QueuedDriverPrompt> = None;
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
            .map(|tid| format!("{provider_slug}_msg_{tid}_"));
        for (mid, text) in &cfg.persisted_open_assistant_segments {
            if !mid.is_empty() {
                let prov = cfg
                    .persisted_reattach_state
                    .open_segment_provenance
                    .get(mid);
                let is_ambig = prov.is_some_and(|p| p.ambiguous_ring_evicted_legacy);
                let first_seq = prov.map(|p| p.effective_first_seq()).unwrap_or(0);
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
        crate::driver::PendingControlBatch<BuiltinAcpSettingEffect>,
    > = HashMap::new();
    let mut failed_control_settlements: Vec<crate::driver::FailedControlSettlement> = Vec::new();
    let is_offline_replay = cfg.persisted_reattach_state.offline_replay_shim.is_some();
    let mut reattach_control_reconcile =
        crate::driver::ReattachControlReconcileState::new(is_reattached);
    let mut pending_human_steers: VecDeque<QueuedDriverPrompt> = VecDeque::new();
    let mut pending_prompts: VecDeque<QueuedDriverPrompt> = VecDeque::new();
    let mut pending_interrupt_replacement: Option<QueuedDriverPrompt> = None;
    let mut active_turn_message_ids: Vec<String> = Vec::new();
    let mut user_interrupted = false;
    let mut cancelling_active_turn = false;
    let mut cancel_deadline: Option<tokio::time::Instant> = None;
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
                "ACP provider persisted attribution journal failed validation at boot (fail-closed)"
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

    // R15-01 / R16-01 / R17-01 / R20-01: Resume any already-dispatched follow-up turn ready at
    // `boot_seq` WITHOUT writing to stdin, or once replay finishes dispatch the highest-priority
    // persisted deferred prompt.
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
            seg_state.reset_for_turn_with_step(
                &already.turn_id,
                historical_turn_steps
                    .get(&already.turn_id)
                    .copied()
                    .unwrap_or(0),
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
            let effective_prompt = if inject_handoff_on_next_prompt {
                inject_handoff_on_next_prompt = false;
                prepend_handoff_context(pending_handoff_context.take(), &next_q.prompt)
            } else {
                next_q.prompt
            };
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
                finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx).await;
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
                    seg_state.finalize_all_messages(&evt_tx).await;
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
                    let effective_prompt = if inject_handoff_on_next_prompt {
                        inject_handoff_on_next_prompt = false;
                        prepend_handoff_context(pending_handoff_context.take(), &next_q.prompt)
                    } else {
                        next_q.prompt
                    };
                    user_interrupted = false;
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
                        finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx).await;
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
                        "ACP provider ReattachJournalRingMerger failed (fail-closed)"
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
                    finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx).await;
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
                                user_interrupted = false;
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
                                seg_state.reset_for_turn(&u.turn_id);
                                seg_state.current_frame_seq = cur_seq;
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
                                    "ACP provider PendingAttributionBuffer spill handoff failed (fail-closed)"
                                );
                                pending_attribution_frames.clear();
                                ready_replay_frames.clear();
                                let _ = evt_tx
                                    .send(DriverEvent::Notice { level: "error".into(), message: format!(
                                        "Pending attribution spill handoff failed (fail-closed): {err}"
                                    ) })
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
                        user_interrupted = false;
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
                        seg_state.reset_for_turn(&u.turn_id);
                        seg_state.current_frame_seq = cur_seq;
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
                            user_interrupted = false;
                            active_turn_message_ids = next_q.message_ids.clone();
                            last_dispatched_prompt = Some(next_q.clone());
                            if let Err(err) = dispatch_acp_prompt(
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
                            {
                                let dropped = std::mem::take(&mut active_turn_message_ids);
                                last_dispatched_prompt = None;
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
                                    finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx)
                                        .await;
                                    break;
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
                                    seg_state.reset_for_turn(&u.turn_id);
                                    seg_state.current_frame_seq = cur_seq;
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
                        user_interrupted = false;
                        if has_active_turn || !pending_perms.is_empty() {
                            let blocking_tid = active_turn_id.clone();
                            if matches!(behavior, ActiveTurnBehavior::Interrupt) {
                                user_interrupted = true;
                                seg_state.finalize_all_messages(&evt_tx).await;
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
                                        finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx)
                                            .await;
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
                                // ACP providers lack native non-destructive mid-turn steer, and
                                // `session/cancel` is a destructive force-cancellation that can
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
                        let effective_prompt = if inject_handoff_on_next_prompt {
                            inject_handoff_on_next_prompt = false;
                            prepend_handoff_context(pending_handoff_context.take(), &prompt)
                        } else {
                            prompt
                        };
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
                                finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx).await;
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
                        user_interrupted = true;
                        uncertain_prompts.clear();
                        emit_dropped_queued_prompts(&evt_tx, None, &mut pending_human_steers)
                            .await;
                        let dropped_rep = pending_interrupt_replacement.take();
                        emit_dropped_queued_prompts(&evt_tx, dropped_rep, &mut pending_prompts)
                            .await;
                        seg_state.finalize_all_messages(&evt_tx).await;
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
                            finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx).await;
                            break;
                        }
                    }
                    DriverCommand::InterruptAndDrainQueue => {
                        user_interrupted = false;
                        seg_state.finalize_all_messages(&evt_tx).await;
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
                                finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx).await;
                                break;
                            }
                        } else if let Some(next_q) = pending_interrupt_replacement
                            .take()
                            .or_else(|| pending_human_steers.pop_front())
                            .or_else(|| pending_prompts.pop_front())
                        {
                            let effective_prompt = if inject_handoff_on_next_prompt {
                                inject_handoff_on_next_prompt = false;
                                prepend_handoff_context(
                                    pending_handoff_context.take(),
                                    &next_q.prompt,
                                )
                            } else {
                                next_q.prompt
                            };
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
                                finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx).await;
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
                            start_builtin_acp_runtime_settings(
                                provider_name,
                                &shim,
                                &evt_tx,
                                &session_id,
                                &available_modes,
                                effort_config_option_id.as_deref(),
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut mode,
                                &mut current_model,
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
                            start_builtin_acp_runtime_settings(
                                provider_name,
                                &shim,
                                &evt_tx,
                                &session_id,
                                &available_modes,
                                effort_config_option_id.as_deref(),
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut mode,
                                &mut current_model,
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
                            start_builtin_acp_runtime_settings(
                                provider_name,
                                &shim,
                                &evt_tx,
                                &session_id,
                                &available_modes,
                                effort_config_option_id.as_deref(),
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut mode,
                                &mut current_model,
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
                                pending_perms.insert(request_id.clone(), p);
                                if let Some(receipt) = delivery_receipt {
                                    receipt.confirm_err(format!(
                                        "failed to write ACP permission response to child stdin: {err}"
                                    ));
                                }
                            } else {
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
                                emit_status_after_perm_resolve(
                                    &active_turn_id,
                                    &pending_perms,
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
                        // ACP permission responses do not carry native inline edited plan bodies.
                        // When the user edited the plan on `ApproveAndBuild`, decline the stale
                        // unedited plan gate so the daemon starts one clean build turn carrying
                        // the approved edited plan text after mode switch succeeds.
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
                            if let Some(mode_id) = crate::resolve_acp_transition_wire_mode_id(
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
                                        "modeId": mode_id
                                    }),
                                )
                                .await
                                {
                                    Ok(key) => key,
                                    Err(err) => {
                                        if let Some(p) = perm {
                                            pending_perms.insert(request_id, p);
                                        }
                                        let msg = format!(
                                            "Failed to send {provider_name} plan-approval session/set_mode: {err}"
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
                                    pending_perms.insert(request_id, p);
                                }
                                let msg = format!(
                                    "{provider_name} does not advertise a compatible native mode to exit Plan into `{target_mode:?}`; keeping plan approval pending"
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
                                    r.confirm_err(format!(
                                        "{provider_name} shim stdin closed while sending plan approval"
                                    ));
                                }
                                finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx).await;
                                break;
                            }
                            if let Some(r) = delivery_receipt {
                                r.confirm_ok();
                            }
                            emit_status_after_perm_resolve(
                                &active_turn_id,
                                &pending_perms,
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
                                finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx).await;
                                break;
                            }
                            emit_status_after_perm_resolve(
                                &active_turn_id,
                                &pending_perms,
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
                                    user_interrupted = false;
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
                                    seg_state.reset_for_turn(&u.turn_id);
                                    seg_state.current_frame_seq = cur_seq;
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
                                        "ACP provider PendingAttributionBuffer confirm spill handoff failed (fail-closed)"
                                    );
                                    pending_attribution_frames.clear();
                                    ready_replay_frames.clear();
                                    if let Some(r) = receipt {
                                        r.resolve(false);
                                    }
                                    let _ = evt_tx
                                        .send(DriverEvent::Notice { level: "error".into(), message: format!(
                                            "Pending attribution spill handoff failed (fail-closed): {err}"
                                        ) })
                                        .await;
                                    let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                    break;
                                }
                            }
                            crate::driver::ConfirmUncertainOutcome::DeferUntilAfterSeq(_) => {
                                if let Err(err) = pending_attribution_frames
                                    .drain_into_replay(&mut ready_replay_frames, None)
                                {
                                    tracing::warn!(
                                        agent_id = %cfg.agent_id,
                                        error = %err,
                                        "ACP provider PendingAttributionBuffer deferred spill handoff failed (fail-closed)"
                                    );
                                    pending_attribution_frames.clear();
                                    ready_replay_frames.clear();
                                    if let Some(r) = receipt {
                                        r.resolve(false);
                                    }
                                    let _ = evt_tx
                                        .send(DriverEvent::Notice { level: "error".into(), message: format!(
                                            "Pending attribution spill handoff failed (fail-closed): {err}"
                                        ) })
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
                        Ok(crate::driver::ReplayPopOutcome::Exhausted) => continue,
                        Err(err) => {
                            tracing::warn!(
                                agent_id = %cfg.agent_id,
                                error = %err,
                                "ACP provider ReplaySpillQueue read failed (fail-closed)"
                            );
                            pending_attribution_frames.clear();
                            ready_replay_frames.clear();
                            reattach_merger.clear();
                            let _ = evt_tx
                                .send(DriverEvent::Notice { level: "error".into(), message: format!(
                                    "Pending attribution replay read failed (fail-closed): {err}"
                                ) })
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
                                "ACP provider ReattachJournalRingMerger local replay failed (fail-closed)"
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
                                "ACP provider ReattachJournalRingMerger ring conflict detected (fail-closed)"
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
                                "ACP provider ReattachJournalRingMerger EOF drain failed (fail-closed)"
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
                                    user_interrupted = false;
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
                                    seg_state.reset_for_turn(&u.turn_id);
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
                    finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx).await;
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
                                if let Err(err) = pending_attribution_frames.push_frame(frame) {
                                    tracing::warn!(
                                        agent_id = %cfg.agent_id,
                                        error = %err,
                                        "ACP provider PendingAttributionBuffer spill failed (fail-closed)"
                                    );
                                    pending_attribution_frames.clear();
                                    ready_replay_frames.clear();
                                    let _ = evt_tx
                                        .send(DriverEvent::Notice { level: "error".into(), message: format!(
                                            "Pending attribution spill failed (fail-closed): {err}"
                                        ) })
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
                                user_interrupted = false;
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
                                seg_state.reset_for_turn(&u.turn_id);
                                seg_state.current_frame_seq = frame.seq();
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
                                    "ACP provider PendingAttributionBuffer spill handoff failed (fail-closed)"
                                );
                                pending_attribution_frames.clear();
                                ready_replay_frames.clear();
                                let _ = evt_tx
                                    .send(DriverEvent::Notice { level: "error".into(), message: format!(
                                        "Pending attribution spill handoff failed (fail-closed): {err}"
                                    ) })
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
                                                "ACP provider PendingAttributionBuffer spill failed (fail-closed)"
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
                                        cancelling_active_turn = false;
                                        cancel_deadline = None;
                                        user_interrupted = false;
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
                                        seg_state.reset_for_turn(&u.turn_id);
                                        seg_state.current_frame_seq = frame_seq;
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
                                    seg_state.finalize_all_messages(&evt_tx).await;
                                }
                                user_interrupted = false;
                                reattached_turn_in_flight = true;
                                active_turn_is_historical_recovery = true;
                                active_turn_id = Some(already.turn_id.clone());
                                active_prompt_rpc_key =
                                    rpc_registry.prompt_rpc_for_turn(&already.turn_id);
                                active_turn_message_ids = already.message_ids;
                                seg_state.reset_for_turn_with_step(
                                    &already.turn_id,
                                    historical_turn_steps
                                        .get(&already.turn_id)
                                        .copied()
                                        .unwrap_or(0),
                                );
                                seg_state.hydrate_turn_open_segments(
                                    provider_slug,
                                    &already.turn_id,
                                    boot_seq,
                                    &mut historical_open_segments,
                                );
                                seg_state.current_frame_seq = pending_frame_boundary;
                                emit_turn_activated(&evt_tx, &already.turn_id, already.message_id)
                                    .await;
                            } else {
                                if active_turn_is_historical_recovery {
                                    if let Some(prev_tid) = active_turn_id.as_ref() {
                                        historical_turn_steps
                                            .insert(prev_tid.clone(), seg_state.step_seq);
                                    }
                                    seg_state.finalize_all_messages(&evt_tx).await;
                                } else if active_turn_id.as_deref()
                                    != Some(already.turn_id.as_str())
                                {
                                    seg_state.finalize_all_messages(&evt_tx).await;
                                }
                                user_interrupted = false;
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
                                    seg_state.reset_for_turn_with_step(
                                        &already.turn_id,
                                        historical_turn_steps
                                            .get(&already.turn_id)
                                            .copied()
                                            .unwrap_or(0),
                                    );
                                    seg_state.hydrate_turn_open_segments(
                                        provider_slug,
                                        &already.turn_id,
                                        boot_seq,
                                        &mut historical_open_segments,
                                    );
                                    seg_state.current_frame_seq = pending_frame_boundary;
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
                        let Ok(val) = serde_json::from_str::<Value>(&line) else {
                            continue;
                        };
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
                                            pending_perms.insert(pending_switch.request_id, p);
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
                                                finalize_and_emit_unexpected_exit(
                                                    &mut seg_state,
                                                    &evt_tx,
                                                )
                                                .await;
                                                break;
                                            }
                                            if let Some(r) = pending_switch.delivery_receipt {
                                                r.confirm_ok();
                                            }
                                            emit_status_after_perm_resolve(
                                                &active_turn_id,
                                                &pending_perms,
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
                                        provider_name,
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
                                                BuiltinAcpSettingEffect::Mode(md) => {
                                                    mode = md.clone();
                                                    applied.mode = Some(md.clone());
                                                    Some(md)
                                                }
                                                BuiltinAcpSettingEffect::Model(m) => {
                                                    current_model = Some(m.clone());
                                                    applied.model = Some(m);
                                                    None
                                                }
                                                BuiltinAcpSettingEffect::Effort(eff) => {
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
                                    seg_state.reset_for_turn(&u.turn_id);
                                    seg_state.current_frame_seq = pending_frame_boundary;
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
                                // R34-01: Unified JSON-RPC response ownership check across live
                                // and cold-reattach paths.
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
                                        pending_plan_mode_switches.clear();
                                    } else if let Some(ref tid) = active_turn_id {
                                        historical_turn_steps.insert(tid.clone(), seg_state.step_seq);
                                    }
                                    seg_state.finalize_all_messages(&evt_tx).await;
                                    let finished_turn_id = active_turn_id.take();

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
                                                cfg.effort,
                                                &mode,
                                            )
                                            .await
                                            {
                                                session_id = fresh.session_id;
                                                current_model = fresh.current_model;
                                                available_modes = fresh.available_modes;
                                                effort_config_option_id =
                                                    fresh.effort_config_option_id;
                                                let _ = evt_tx
                                                    .send(DriverEvent::SessionInitialized {
                                                        persistence_ref: session_id.clone(),
                                                        model: current_model.clone(),
                                                    })
                                                    .await;
                                                let _ = evt_tx
                                                    .send(DriverEvent::Notice {
                                                        level: "info".into(),
                                                        message: format!(
                                                            "Previous {provider_name} session expired; started a fresh session with conversation context."
                                                        ),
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
                                                    finalize_and_emit_unexpected_exit(
                                                        &mut seg_state,
                                                        &evt_tx,
                                                    )
                                                    .await;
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
                                        user_interrupted = false;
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
                                            seg_state.reset_for_turn_with_step(
                                                &already.turn_id,
                                                historical_turn_steps
                                                    .get(&already.turn_id)
                                                    .copied()
                                                    .unwrap_or(0),
                                            );
                                            seg_state.hydrate_turn_open_segments(
                                                provider_slug,
                                                &already.turn_id,
                                                boot_seq,
                                                &mut historical_open_segments,
                                            );
                                            seg_state.current_frame_seq = pending_frame_boundary;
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
                                        user_interrupted = false;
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
                                        user_interrupted = false;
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
                                                &mut pending_prompts,
                                            )
                                            .await;
                                            finalize_and_emit_unexpected_exit(
                                                &mut seg_state,
                                                &evt_tx,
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
                                    } else if was_historical_recovery {
                                        user_interrupted = false;
                                    } else if let Some(err_obj) =
                                        val.get("error").filter(|v| !v.is_null())
                                        && !user_interrupted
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
                                        user_interrupted = false;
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
                                handle_acp_session_update(
                                    provider_slug,
                                    update,
                                    &mut mode,
                                    &mut seg_state,
                                    &mut tool_cache,
                                    &evt_tx,
                                )
                                .await;
                            }
                        } else if has_id && method == Some("session/request_permission") {
                            handle_acp_permission_request(
                                &val,
                                &mode,
                                &cfg.cwd,
                                cfg.attachments_dir.as_deref(),
                                &active_turn_id,
                                pending_frame_boundary,
                                &shim,
                                &mut pending_perms,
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
                                        finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx)
                                            .await;
                                        break;
                                    }
                                }
                                crate::acp_callbacks::AcpCallbackOutcome::Deferred => {}
                                crate::acp_callbacks::AcpCallbackOutcome::Unsupported => {
                                    debug!(
                                        agent_id = %cfg.agent_id,
                                        provider = %provider_slug,
                                        method = %unknown_method,
                                        "Replying -32601 to unsupported ACP server->client RPC"
                                    );
                                    let resp = json!({
                                        "jsonrpc": "2.0",
                                        "id": id_val,
                                        "error": {
                                            "code": -32601,
                                            "message": format!("Method not supported by client: {unknown_method}")
                                        }
                                    })
                                    .to_string();
                                    let _ = shim.write_stdin_line(resp).await;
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
                        seg_state.finalize_all_messages(&evt_tx).await;
                        if code != Some(0) {
                            warn!(
                                agent_id = %cfg.agent_id,
                                provider = %provider_slug,
                                exit_code = ?code,
                                "ACP provider shim process exited"
                            );
                        }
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
                seg_state.finalize_all_messages(&evt_tx).await;
                let _ = evt_tx
                    .send(DriverEvent::Notice {
                        level: "warning".into(),
                        message: format!(
                            "{provider_name} cancel timed out waiting for turn settlement; resetting active turn state."
                        ),
                    })
                    .await;
                if let Some(next_q) = pending_interrupt_replacement
                    .take()
                    .or_else(|| pending_human_steers.pop_front())
                    .or_else(|| pending_prompts.pop_front())
                {
                    user_interrupted = false;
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
                        finalize_and_emit_unexpected_exit(&mut seg_state, &evt_tx).await;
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
                    user_interrupted = false;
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
                        _ => None,
                    },
                )
                .await;
            }
        }
    }
}

async fn handle_acp_session_update(
    provider_slug: &str,
    update: &Value,
    mode: &mut SessionMode,
    seg_state: &mut AcpStreamSegmentState,
    tool_cache: &mut HashMap<String, ToolCallDetail>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let Some(kind) = update.get("sessionUpdate").and_then(Value::as_str) else {
        return;
    };
    if kind == "user_message_chunk" {
        return;
    }

    let turn_tag = if seg_state.turn_tag.is_empty() {
        "init".to_string()
    } else {
        seg_state.turn_tag.clone()
    };

    match kind {
        "agent_message_chunk" => {
            let chunk = crate::driver::extract_acp_content_text(update);
            if chunk.is_empty() {
                return;
            }
            seg_state.clear_active_thought();
            let mid = if let Some(explicit) = update
                .get("messageId")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                let explicit_id =
                    crate::driver::format_acp_explicit_message_id(&turn_tag, explicit);
                if seg_state.active_msg_id.as_deref() != Some(explicit_id.as_str()) {
                    seg_state.finalize_active_message(evt_tx).await;
                    seg_state.active_msg_id = Some(explicit_id.clone());
                }
                explicit_id
            } else if let Some(ref cur) = seg_state.active_msg_id {
                cur.clone()
            } else {
                seg_state.step_seq += 1;
                let id = crate::driver::format_acp_implicit_message_id(
                    provider_slug,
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
                &chunk,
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
            let chunk = crate::driver::extract_acp_content_text(update);
            if chunk.is_empty() {
                return;
            }
            seg_state.finalize_active_message(evt_tx).await;
            let tid = if let Some(explicit) = update
                .get("messageId")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                let explicit_id = format!("{turn_tag}_th_{explicit}");
                if seg_state.active_thought_id.as_deref() != Some(explicit_id.as_str()) {
                    seg_state.clear_active_thought();
                    seg_state.active_thought_id = Some(explicit_id.clone());
                }
                explicit_id
            } else if let Some(ref cur) = seg_state.active_thought_id {
                cur.clone()
            } else {
                seg_state.step_seq += 1;
                let id = format!("{provider_slug}_th_{turn_tag}_{}", seg_state.step_seq);
                seg_state.active_thought_id = Some(id.clone());
                id
            };
            let entry = seg_state.thought_accum.entry(tid.clone()).or_default();
            entry.push_str(&chunk);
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
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
            else {
                return;
            };
            let status = match update.get("status").and_then(Value::as_str) {
                Some("completed") => ToolCallStatus::Completed,
                Some("failed" | "error" | "cancelled") => ToolCallStatus::Failed,
                Some("denied") => ToolCallStatus::Denied,
                _ => ToolCallStatus::Running,
            };
            seg_state.clear_active_thought();
            seg_state.finalize_active_message(evt_tx).await;
            let is_terminal = matches!(
                status,
                ToolCallStatus::Completed | ToolCallStatus::Failed | ToolCallStatus::Denied
            );
            let detail = if is_terminal {
                let prev = tool_cache.remove(&call_id);
                map_acp_tool_detail(update, prev.as_ref())
            } else {
                let mapped = map_acp_tool_detail(update, tool_cache.get(&call_id));
                tool_cache.insert(call_id.clone(), mapped.clone());
                mapped
            };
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
            if let Some(entries) = update.get("entries").and_then(Value::as_array) {
                let summary_lines: Vec<String> = entries
                    .iter()
                    .filter_map(|e| {
                        let content = e.get("content").and_then(Value::as_str)?.trim();
                        if content.is_empty() {
                            return None;
                        }
                        let st = e.get("status").and_then(Value::as_str).unwrap_or("pending");
                        let mark = match st {
                            "completed" => "[x]",
                            "in_progress" => "[~]",
                            _ => "[ ]",
                        };
                        Some(format!("{mark} {content}"))
                    })
                    .collect();
                if !summary_lines.is_empty() {
                    let _ = evt_tx
                        .send(DriverEvent::Notice {
                            level: "info".into(),
                            message: format!("Plan:\n{}", summary_lines.join("\n")),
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
                *mode = parse_acp_mode_id(mode_id);
            }
        }
        _ => {}
    }
}

fn truncate_preview(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_string();
    }
    let mut out: String = text.chars().take(max_chars).collect();
    out.push('…');
    out
}

fn extract_acp_tool_content_text(update: &Value) -> Option<String> {
    let arr = update.get("content").and_then(Value::as_array)?;
    let mut combined = String::new();
    for item in arr {
        let item_type = item.get("type").and_then(Value::as_str).unwrap_or("");
        if item_type == "diff" {
            continue;
        }
        let text = if item_type == "text" {
            item.get("text").and_then(Value::as_str)
        } else if item_type == "content" {
            item.pointer("/content/text").and_then(Value::as_str)
        } else {
            item.get("text")
                .or_else(|| item.pointer("/content/text"))
                .and_then(Value::as_str)
        };
        if let Some(t) = text
            && !t.is_empty()
        {
            if !combined.is_empty() {
                combined.push('\n');
            }
            combined.push_str(t);
        }
    }
    (!combined.trim().is_empty()).then(|| truncate_preview(&combined, 800))
}

fn infer_acp_kind_from_prev(prev: Option<&ToolCallDetail>) -> &'static str {
    match prev {
        Some(ToolCallDetail::Shell { .. }) => "execute",
        Some(ToolCallDetail::FileEdit { .. }) => "edit",
        Some(ToolCallDetail::FileRead { .. }) => "read",
        Some(ToolCallDetail::Search { .. }) => "search",
        _ => "",
    }
}

fn map_acp_tool_detail(update: &Value, prev: Option<&ToolCallDetail>) -> ToolCallDetail {
    let raw_kind = update
        .get("kind")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    let kind = if raw_kind.is_empty() {
        infer_acp_kind_from_prev(prev)
    } else {
        raw_kind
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

    let out_preview = raw_out
        .and_then(|o| {
            if let Some(s) = o.as_str() {
                (!s.trim().is_empty()).then(|| truncate_preview(s, 800))
            } else {
                o.get("output")
                    .or_else(|| o.get("stdout"))
                    .or_else(|| o.get("content"))
                    .or_else(|| o.get("result"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty())
                    .map(|s| truncate_preview(s, 800))
            }
        })
        .or_else(|| extract_acp_tool_content_text(update));

    if kind == "execute"
        || raw_in
            .and_then(|i| {
                i.get("command")
                    .or_else(|| i.get("CommandLine"))
                    .or_else(|| i.get("cmd"))
            })
            .is_some()
    {
        let cmd = raw_in
            .and_then(|i| {
                i.get("command")
                    .or_else(|| i.get("CommandLine"))
                    .or_else(|| i.get("cmd"))
            })
            .and_then(Value::as_str)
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
            .and_then(|o| o.get("exitCode").or_else(|| o.get("exit_code")))
            .and_then(Value::as_i64)
            .and_then(|c| i32::try_from(c).ok())
            .or(match prev {
                Some(ToolCallDetail::Shell { exit_code, .. }) => *exit_code,
                _ => None,
            });
        let prev_preview = match prev {
            Some(ToolCallDetail::Shell { output_preview, .. }) => output_preview.clone(),
            _ => None,
        };
        return ToolCallDetail::Shell {
            command: cmd,
            cwd,
            exit_code,
            output_preview: out_preview.or(prev_preview),
        };
    }

    if matches!(kind, "edit" | "write" | "delete" | "move") {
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
            .or_else(|| match prev {
                Some(ToolCallDetail::FileEdit { path, .. }) => Some(path.clone()),
                _ => None,
            })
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
            .or_else(|| match prev {
                Some(ToolCallDetail::FileEdit { unified_diff, .. }) => unified_diff.clone(),
                _ => None,
            });

        return ToolCallDetail::FileEdit {
            path,
            unified_diff: diff,
        };
    }

    if kind == "read" {
        let path = raw_in
            .and_then(|i| {
                i.get("path")
                    .or_else(|| i.get("Path"))
                    .or_else(|| i.get("file_path"))
                    .or_else(|| i.get("AbsolutePath"))
            })
            .and_then(Value::as_str)
            .or_else(|| update.pointer("/locations/0/path").and_then(Value::as_str))
            .map(ToOwned::to_owned)
            .or_else(|| match prev {
                Some(ToolCallDetail::FileRead { path, .. }) => Some(path.clone()),
                _ => None,
            })
            .unwrap_or_else(|| title.to_string());
        return ToolCallDetail::FileRead {
            path,
            start_line: None,
            end_line: None,
        };
    }

    if matches!(kind, "search" | "fetch") {
        let query = raw_in
            .and_then(|i| {
                i.get("query")
                    .or_else(|| i.get("pattern"))
                    .or_else(|| i.get("url"))
            })
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or_else(|| match prev {
                Some(ToolCallDetail::Search { query, .. }) => Some(query.clone()),
                _ => None,
            })
            .unwrap_or_else(|| title.to_string());
        let scope = raw_in
            .and_then(|i| i.get("path").or_else(|| i.get("scope")))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or_else(|| match prev {
                Some(ToolCallDetail::Search { scope, .. }) => scope.clone(),
                _ => None,
            });
        return ToolCallDetail::Search { query, scope };
    }

    if let Some(existing) = prev {
        return existing.clone();
    }

    ToolCallDetail::Generic {
        tool_name: title.to_string(),
        arguments_json: raw_in.map(Value::to_string).unwrap_or_default(),
    }
}

fn parse_acp_question_items(q_arr: &[Value]) -> Vec<QuestionItem> {
    q_arr
        .iter()
        .enumerate()
        .map(|(idx, q)| {
            let question = q
                .get("question")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let options = q
                .get("options")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(|item| {
                            item.as_str()
                                .or_else(|| item.get("label").and_then(Value::as_str))
                                .or_else(|| item.get("value").and_then(Value::as_str))
                                .map(ToOwned::to_owned)
                        })
                        .collect()
                })
                .unwrap_or_default();
            let is_multi_select = q
                .get("is_multi_select")
                .or_else(|| q.get("multiSelect"))
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let header = q
                .get("header")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|h| !h.is_empty() && *h != question.trim())
                .map(ToOwned::to_owned);
            QuestionItem {
                id: format!("q{idx}"),
                header,
                question,
                options,
                is_multi_select,
            }
        })
        .collect()
}

#[allow(clippy::too_many_arguments)]
async fn handle_acp_permission_request(
    val: &Value,
    mode: &SessionMode,
    workspace_cwd: &Path,
    attachments_dir: Option<&Path>,
    active_turn_id: &Option<String>,
    frame_seq: Option<u64>,
    shim: &ShimClient,
    pending_perms: &mut HashMap<String, PendingAcpPerm>,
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

    if let Some(q_arr) = tool_call
        .pointer("/rawInput/questions")
        .and_then(Value::as_array)
        && !q_arr.is_empty()
    {
        let parsed_questions = parse_acp_question_items(q_arr);
        let req_id = format!("acp_q_{}", uuid::Uuid::new_v4().simple());
        pending_perms.insert(
            req_id.clone(),
            PendingAcpPerm {
                rpc_id,
                perm_options,
                is_question: true,
                raw_questions: parsed_questions.clone(),
                source_shim_seq: frame_seq.unwrap_or(0),
            },
        );
        // Emit QuestionRequest BEFORE AwaitingPermission so listeners see the prompt payload first
        let _ = evt_tx
            .send(DriverEvent::QuestionRequest {
                request_id: req_id.clone(),
                questions: parsed_questions,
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
        return;
    }

    let kind_str = tool_call.get("kind").and_then(Value::as_str).unwrap_or("");
    let is_attachment_read = kind_str == "read"
        && attachments_dir.is_some_and(|dir| {
            tool_call
                .get("rawInput")
                .and_then(|i| {
                    i.get("path")
                        .or_else(|| i.get("Path"))
                        .or_else(|| i.get("AbsolutePath"))
                })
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
        existing_req_id.unwrap_or_else(|| format!("acp_perm_{}", uuid::Uuid::new_v4().simple()));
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
        map_acp_tool_detail(tool_call, None)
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::driver::OrbitMcpLaunchSpec;
    use std::path::PathBuf;
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;

    #[test]
    fn acp_spawn_args_match_all_nine_providers_including_vibe_fallback() {
        assert_eq!(
            acp_spawn_args(ProviderKind::OpenCode, Path::new("/usr/local/bin/opencode")),
            vec!["acp"]
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::GeminiCli, Path::new("/usr/local/bin/gemini")),
            vec!["--experimental-acp"]
        );
        assert_eq!(
            acp_spawn_args(
                ProviderKind::CursorAgent,
                Path::new("/usr/local/bin/cursor-agent")
            ),
            vec!["acp"]
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::Copilot, Path::new("/usr/local/bin/copilot")),
            vec!["--acp"]
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::Goose, Path::new("/usr/local/bin/goose")),
            vec!["acp"]
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::Kimi, Path::new("/usr/local/bin/kimi")),
            vec!["acp"]
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::Cline, Path::new("/usr/local/bin/cline")),
            vec!["--acp"]
        );
        assert!(
            acp_spawn_args(
                ProviderKind::MistralVibe,
                Path::new("/usr/local/bin/vibe-acp")
            )
            .is_empty()
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::MistralVibe, Path::new("/usr/local/bin/vibe")),
            vec!["--acp"]
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::Augment, Path::new("/usr/local/bin/auggie")),
            vec!["--acp"]
        );
    }

    #[test]
    fn missing_session_classifier_rejects_generic_not_found_and_partial_tool_updates_preserve_kind()
    {
        // P0 #5: never treat file/model not-found errors as missing session
        assert!(is_missing_session_error("session not found: sess_123"));
        assert!(is_missing_session_error("Trajectory does not exist"));
        assert!(is_missing_session_error("Unknown conversation id"));
        assert!(!is_missing_session_error("file not found: src/main.rs"));
        assert!(!is_missing_session_error("model not found: gpt-99"));
        assert!(!is_missing_session_error("method not found (-32601)"));

        // P0 #4: partial tool_call_update WITHOUT `kind` updates FileEdit diff and Shell output cleanly
        let initial_edit = map_acp_tool_detail(
            &json!({
                "toolCallId": "tc_1",
                "kind": "edit",
                "title": "Edit Cargo.toml",
                "rawInput": { "path": "Cargo.toml" }
            }),
            None,
        );
        let patched_edit = map_acp_tool_detail(
            &json!({
                "toolCallId": "tc_1",
                "status": "completed",
                "content": [{ "type": "diff", "oldText": "v1\n", "newText": "v2\n" }]
            }),
            Some(&initial_edit),
        );
        assert!(matches!(
            patched_edit,
            ToolCallDetail::FileEdit {
                ref path,
                unified_diff: Some(ref diff),
            } if path == "Cargo.toml" && diff.contains("+v2")
        ));

        let initial_shell = map_acp_tool_detail(
            &json!({
                "toolCallId": "tc_2",
                "kind": "execute",
                "title": "Run tests",
                "rawInput": { "command": "cargo test" }
            }),
            None,
        );
        let patched_shell = map_acp_tool_detail(
            &json!({
                "toolCallId": "tc_2",
                "status": "completed",
                "content": [{ "type": "content", "content": { "type": "text", "text": "test result: ok." } }],
                "rawOutput": { "exitCode": 0 }
            }),
            Some(&initial_shell),
        );
        assert!(matches!(
            patched_shell,
            ToolCallDetail::Shell {
                ref command,
                exit_code: Some(0),
                output_preview: Some(ref preview),
                ..
            } if command == "cargo test" && preview.contains("test result: ok.")
        ));

        // P1 #13: reject_always and deny/cancel fallback option selection + strict allow_once boundary
        let opts = vec![
            json!({"optionId": "allow_1", "kind": "allow_once"}),
            json!({"optionId": "deny_all", "kind": "reject_always"}),
        ];
        assert_eq!(
            crate::AcpPermissionOptions::parse(&opts).deny.as_deref(),
            Some("deny_all")
        );
        let cancel_opts = vec![json!({"optionId": "cancel_action"})];
        assert_eq!(
            crate::AcpPermissionOptions::parse(&cancel_opts)
                .deny
                .as_deref(),
            Some("cancel_action")
        );
    }

    #[cfg(unix)]
    fn write_mock_script(dir: &Path, name: &str, body: &str) -> PathBuf {
        use std::os::unix::fs::PermissionsExt;
        let path = dir.join(name);
        std::fs::write(&path, body).expect("write mock script");
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755))
            .expect("chmod mock script");
        path
    }

    #[cfg(unix)]
    async fn start_inprocess_shim(
        sock_path: PathBuf,
        spec: ShimSpawnSpec,
    ) -> (tokio::task::JoinHandle<()>, ShimClient) {
        let sock_bg = sock_path.clone();
        let (err_tx, mut err_rx) = tokio::sync::oneshot::channel::<String>();
        let handle = tokio::spawn(async move {
            if let Err(err) = orbit_shim::run_shim(&sock_bg, spec).await {
                let _ = err_tx.send(err.to_string());
            }
        });
        for _ in 0..400 {
            if let Ok(err) = err_rx.try_recv() {
                panic!("in-process orbit shim exited before ready: {err}");
            }
            if sock_path.exists()
                && let Ok(client) = ShimClient::connect(&sock_path).await
            {
                return (handle, client);
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        panic!("timed out waiting for in-process orbit shim socket");
    }

    #[cfg(unix)]
    fn make_acp_cfg(
        provider: ProviderKind,
        agent_id: &str,
        script: &Path,
        sock_path: &Path,
        cwd: &Path,
        seq_tracker: Arc<AtomicU64>,
    ) -> SessionLaunchConfig {
        SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: agent_id.to_string(),
            provider,
            executable: script.to_path_buf(),
            orbit_exe: PathBuf::from("/bin/true"),
            shim_socket: sock_path.to_path_buf(),
            runtime_dir: cwd.to_path_buf(),
            cwd: cwd.to_path_buf(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: Some("claude-sonnet-4-5".into()),
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: Some(OrbitMcpLaunchSpec {
                server_name: "orbit".into(),
                http_url: "http://127.0.0.1:6868/mcp/agents".into(),
                bearer_token: "tok".into(),
                stdio_command: PathBuf::from("/usr/local/bin/orbit"),
                stdio_args: vec!["mcp".into()],
            }),
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: seq_tracker,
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
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn acp_driver_handles_init_mcp_fallback_updates_permissions_and_cancel_over_shim() {
        let tmp = std::env::temp_dir().join(format!(
            "orbit_acp_test_{}",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let log_file = tmp.join("acp_received.log");
        let sock_path = tmp.join("acp.sock");

        // Mock POSIX ACP JSON-RPC 2.0 server:
        // - Sends a server->client RPC during boot (must get -32601 instead of deadlocking)
        // - Rejects HTTP MCP in session/new, accepts stdio fallback
        // - Sends partial tool_call_update WITHOUT `kind` carrying a diff block
        // - Streams agent_thought_chunk, plan, current_mode_update, session/request_permission,
        //   explicit messageId agent_message_chunk, and handles session/cancel cleanly
        let mock_script = write_mock_script(
            &tmp,
            "mock_acp.sh",
            &format!(
                r#"#!/bin/sh
LOG="{}"
extract_id() {{
  printf '%s' "$1" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p'
}}
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$LOG"
  id=$(extract_id "$line")
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":777,"method":"fs/read_text_file","params":{{"path":"README.md"}}}}'
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"protocolVersion\":1,\"agentCapabilities\":{{\"loadSession\":true}}}}}}"
      ;;
    *'"method":"session/new"'*'"type":"http"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"error\":{{\"code\":-32602,\"message\":\"HTTP MCP not supported\"}}}}"
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"sessionId\":\"acp-sess-1\",\"models\":{{\"currentModelId\":\"claude-sonnet-4-5\"}},\"modes\":{{\"availableModes\":[{{\"id\":\"default\"}},{{\"id\":\"accept-edits\"}}]}}}}}}"
      ;;
    *'"method":"session/set_model"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{}}}}"
      ;;
    *'"method":"session/prompt"'*'"text":"edit and run"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"agent_thought_chunk","content":{{"type":"text","text":"Analyzing files"}}}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"plan","entries":[{{"content":"Inspect lib.rs","status":"completed"}},{{"content":"Run tests","status":"in_progress"}}]}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"current_mode_update","currentModeId":"accept-edits"}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"tool_call","toolCallId":"tc_edit","kind":"edit","title":"Edit src/lib.rs","status":"in_progress","rawInput":{{"path":"src/lib.rs"}}}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"tool_call_update","toolCallId":"tc_edit","status":"completed","content":[{{"type":"diff","oldText":"old\n","newText":"new\n"}}]}} }}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","id":9001,"method":"session/request_permission","params":{{"sessionId":"acp-sess-1","toolCall":{{"toolCallId":"tc_cmd","kind":"execute","title":"Run cargo test","rawInput":{{"command":"cargo test"}}}},"options":[{{"optionId":"opt_allow_once","kind":"allow_once"}},{{"optionId":"opt_allow_always","kind":"allow_always"}},{{"optionId":"opt_reject","kind":"reject_once"}}]}} }}'
      PROMPT_ID="$id"
      ;;
    *'"id":9001'*'"opt_allow_always"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{{"type":"text","text":"All done via ACP!"}}}}}}}}'
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$PROMPT_ID,\"result\":{{\"stopReason\":\"end_turn\"}}}}"
      ;;
    *'"method":"session/prompt"'*'"text":"slow turn"'*)
      SLOW_ID="$id"
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Starting..."}}}}}}}}'
      ;;
    *'"method":"session/cancel"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$SLOW_ID,\"result\":{{\"stopReason\":\"cancelled\"}}}}"
      ;;
  esac
done
"#,
                log_file.display()
            ),
        );

        let seq_tracker = Arc::new(AtomicU64::new(0));
        let cfg = make_acp_cfg(
            ProviderKind::OpenCode,
            "ag_acp_1",
            &mock_script,
            &sock_path,
            &tmp,
            Arc::clone(&seq_tracker),
        );
        let spec = build_acp_spawn_spec(&cfg, None);
        let (shim_task, shim_client) = start_inprocess_shim(sock_path.clone(), spec).await;

        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let actor = tokio::spawn(run_acp_actor(cfg, shim_client, false, cmd_rx, evt_tx));

        let mut init_sid = None;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            match ev {
                DriverEvent::SessionInitialized {
                    persistence_ref, ..
                } => init_sid = Some(persistence_ref),
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }
        assert_eq!(init_sid.as_deref(), Some("acp-sess-1"));

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_acp_1".into(),
                prompt: "edit and run".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        let mut saw_thought = false;
        let mut saw_plan_notice = false;
        let mut saw_edit_diff = false;
        let mut perm_req_id = None;
        let mut final_reply = String::new();

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("turn 1 timeout")
                .expect("ev");
            match ev {
                DriverEvent::ThinkingText { text, .. } if text == "Analyzing files" => {
                    saw_thought = true;
                }
                DriverEvent::Notice { message, .. } if message.contains("Inspect lib.rs") => {
                    saw_plan_notice = true;
                }
                DriverEvent::ToolCall {
                    call_id,
                    status: ToolCallStatus::Completed,
                    detail: ToolCallDetail::FileEdit { path, unified_diff },
                    ..
                } if call_id == "tc_edit" => {
                    assert_eq!(path, "src/lib.rs");
                    assert!(unified_diff.as_deref().unwrap_or("").contains("+new"));
                    saw_edit_diff = true;
                }
                DriverEvent::PermissionRequest {
                    request_id,
                    title,
                    detail: ToolCallDetail::Shell { command, .. },
                    ..
                } => {
                    assert_eq!(title, "Run cargo test");
                    assert_eq!(command, "cargo test");
                    perm_req_id = Some(request_id.clone());
                    cmd_tx
                        .send(DriverCommand::ResolvePermission {
                            request_id,
                            decision: "allow_always".into(),
                            delivery_receipt: None,
                        })
                        .await
                        .expect("resolve permission");
                }
                DriverEvent::AssistantText {
                    text,
                    streaming: false,
                    ..
                } => {
                    final_reply = text;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }

        assert!(saw_thought);
        assert!(saw_plan_notice);
        assert!(
            saw_edit_diff,
            "partial tool_call_update without `kind` must still attach diff to cached FileEdit"
        );
        assert!(perm_req_id.is_some());
        assert_eq!(final_reply, "All done via ACP!");

        // Cancel in-flight turn via DriverCommand::Interrupt
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_acp_2".into(),
                prompt: "slow turn".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send slow turn");

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("slow start")
                .expect("ev");
            if matches!(
                ev,
                DriverEvent::AssistantText {
                    streaming: true,
                    ..
                }
            ) {
                break;
            }
        }

        cmd_tx
            .send(DriverCommand::Interrupt)
            .await
            .expect("send cancel");

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("cancel settle")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        let recorded = std::fs::read_to_string(&log_file).expect("read log");
        assert!(recorded.contains("-32601"));
        assert!(recorded.contains("\"method\":\"session/cancel\""));
        assert!(recorded.contains("\"optionId\":\"opt_allow_always\""));
        assert!(seq_tracker.load(Ordering::Relaxed) >= 8);

        let _ = cmd_tx.send(DriverCommand::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn acp_session_load_failure_falls_back_to_fresh_session_with_handoff_context() {
        let tmp = std::env::temp_dir().join(format!(
            "orbit_acp_handoff_{}",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let prompt_log = tmp.join("prompt.log");
        let sock_path = tmp.join("acp_handoff.sock");

        let mock_script = write_mock_script(
            &tmp,
            "mock_acp_handoff.sh",
            &format!(
                r#"#!/bin/sh
LOG="{}"
extract_id() {{
  printf '%s' "$1" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p'
}}
while IFS= read -r line; do
  id=$(extract_id "$line")
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"protocolVersion\":1,\"agentCapabilities\":{{\"loadSession\":true}}}}}}"
      ;;
    *'"method":"session/load"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"error\":{{\"code\":-32000,\"message\":\"session not found\"}}}}"
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"sessionId\":\"acp-fresh-77\"}}}}"
      ;;
    *'"method":"session/prompt"'*)
      printf '%s\n' "$line" >> "$LOG"
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-fresh-77","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Continued with handoff!"}}}}}}}}'
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"stopReason\":\"end_turn\"}}}}"
      ;;
  esac
done
"#,
                prompt_log.display()
            ),
        );

        let seq_tracker = Arc::new(AtomicU64::new(0));
        let mut cfg = make_acp_cfg(
            ProviderKind::GeminiCli,
            "ag_acp_handoff",
            &mock_script,
            &sock_path,
            &tmp,
            Arc::clone(&seq_tracker),
        );
        cfg.mcp_spec = None;
        cfg.model = None;
        cfg.resume_session_id = Some("expired-sess-1".into());
        cfg.fallback_handoff_context =
            Some("[Prior Conversation Context in this Workspace]\nUser: Build ACP driver".into());

        let spec = build_acp_spawn_spec(&cfg, None);
        let (shim_task, shim_client) = start_inprocess_shim(sock_path.clone(), spec).await;
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let actor = tokio::spawn(run_acp_actor(cfg, shim_client, false, cmd_rx, evt_tx));

        let mut saw_notice = false;
        let mut fresh_ref = None;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            match ev {
                DriverEvent::Notice { level, message }
                    if level == "info" && message.contains("fresh session") =>
                {
                    saw_notice = true;
                }
                DriverEvent::SessionInitialized {
                    persistence_ref, ..
                } => fresh_ref = Some(persistence_ref),
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }
        assert!(saw_notice);
        assert_eq!(fresh_ref.as_deref(), Some("acp-fresh-77"));

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_handoff_1".into(),
                prompt: "Continue tests".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        let mut reply = String::new();
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("turn timeout")
                .expect("ev");
            match ev {
                DriverEvent::AssistantText {
                    text,
                    streaming: false,
                    ..
                } => reply = text,
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }
        assert_eq!(reply, "Continued with handoff!");

        let prompt_sent = std::fs::read_to_string(&prompt_log).expect("read prompt log");
        assert!(prompt_sent.contains("[Prior Conversation Context in this Workspace]"));
        assert!(prompt_sent.contains("Continue tests"));

        let _ = cmd_tx.send(DriverCommand::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn acp_reattach_resumes_inflight_turn_without_duplicate_frames() {
        let tmp = std::env::temp_dir().join(format!(
            "orbit_acp_reattach_{}",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let sock_path = tmp.join("acp_reattach.sock");
        let trigger_file = tmp.join("continue.flag");

        let mock_script = write_mock_script(
            &tmp,
            "mock_acp_reattach.sh",
            &format!(
                r#"#!/bin/sh
FLAG="{}"
extract_id() {{
  printf '%s' "$1" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p'
}}
while IFS= read -r line; do
  id=$(extract_id "$line")
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"protocolVersion\":1}}}}"
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"sessionId\":\"acp-live-88\"}}}}"
      ;;
    *'"method":"session/prompt"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-live-88","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Pre-restart chunk"}}}}}}}}'
      while [ ! -f "$FLAG" ]; do
        sleep 0.05
      done
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-live-88","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Post-restart chunk"}}}}}}}}'
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"stopReason\":\"end_turn\"}}}}"
      ;;
  esac
done
"#,
                trigger_file.display()
            ),
        );

        let seq_tracker_1 = Arc::new(AtomicU64::new(0));
        let mut cfg1 = make_acp_cfg(
            ProviderKind::Goose,
            "ag_acp_reattach",
            &mock_script,
            &sock_path,
            &tmp,
            Arc::clone(&seq_tracker_1),
        );
        cfg1.mcp_spec = None;
        cfg1.model = None;

        let spec = build_acp_spawn_spec(&cfg1, None);
        let (shim_task, shim_client_1) = start_inprocess_shim(sock_path.clone(), spec).await;
        let (cmd_tx1, cmd_rx1) = mpsc::channel(16);
        let (evt_tx1, mut evt_rx1) = mpsc::channel(64);
        let actor1 = tokio::spawn(run_acp_actor(cfg1, shim_client_1, false, cmd_rx1, evt_tx1));

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx1.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        cmd_tx1
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_goose_1".into(),
                prompt: "work".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx1.recv())
                .await
                .expect("pre chunk")
                .expect("ev");
            if let DriverEvent::AssistantText { text, .. } = ev
                && text == "Pre-restart chunk"
            {
                break;
            }
        }

        let saved_seq = seq_tracker_1.load(Ordering::Relaxed);
        assert!(saved_seq > 0);
        drop(cmd_tx1);
        let _ = tokio::time::timeout(Duration::from_secs(2), actor1).await;

        let shim_client_2 = orbit_shim::connect_existing_shim_after(&sock_path, Some(saved_seq))
            .await
            .expect("reattach shim");
        let seq_tracker_2 = Arc::new(AtomicU64::new(saved_seq));
        let mut cfg2 = make_acp_cfg(
            ProviderKind::Goose,
            "ag_acp_reattach",
            &mock_script,
            &sock_path,
            &tmp,
            Arc::clone(&seq_tracker_2),
        );
        cfg2.mcp_spec = None;
        cfg2.model = None;
        cfg2.reattach_existing_shim = true;
        cfg2.shim_after_seq = Some(saved_seq);
        cfg2.resume_session_id = Some("acp-live-88".into());
        cfg2.persisted_active_turn_id = Some("turn_goose_1".into());
        cfg2.persisted_turn_step_seq = 4;

        let (cmd_tx2, cmd_rx2) = mpsc::channel(16);
        let (evt_tx2, mut evt_rx2) = mpsc::channel(64);
        let actor2 = tokio::spawn(run_acp_actor(cfg2, shim_client_2, true, cmd_rx2, evt_tx2));

        std::fs::write(&trigger_file, b"go").expect("trigger");

        let mut saw_dup = false;
        let mut final_id = None;
        let mut final_text = None;
        let mut settled = false;
        while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(3), evt_rx2.recv()).await
        {
            match ev {
                DriverEvent::AssistantText {
                    item_id,
                    text,
                    streaming,
                } => {
                    if text.contains("Pre-restart chunk") {
                        saw_dup = true;
                    }
                    if !streaming {
                        final_id = Some(item_id);
                        final_text = Some(text);
                    }
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) => {
                    settled = true;
                    break;
                }
                _ => {}
            }
        }

        assert!(!saw_dup, "reattach must skip pre-restart frames");
        assert_eq!(final_id.as_deref(), Some("goose_msg_turn_goose_1_5"));
        assert_eq!(final_text.as_deref(), Some("Post-restart chunk"));
        assert!(settled);
        assert!(seq_tracker_2.load(Ordering::Relaxed) > saved_seq);

        let _ = cmd_tx2.send(DriverCommand::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor2).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn current_mode_update_preserves_guardian_auto_mode() {
        let mut mode = SessionMode::Auto;
        let mut seg_state = AcpStreamSegmentState::default();
        let mut tool_cache = HashMap::new();
        let (evt_tx, _evt_rx) = mpsc::channel(8);

        for mode_id in ["default", "code", "accept-edits", "bypassPermissions"] {
            let update = json!({
                "sessionUpdate": "current_mode_update",
                "currentModeId": mode_id,
            });
            handle_acp_session_update(
                "opencode",
                &update,
                &mut mode,
                &mut seg_state,
                &mut tool_cache,
                &evt_tx,
            )
            .await;
            assert_eq!(
                mode,
                SessionMode::Auto,
                "ACP server mode echo `{mode_id}` must never overwrite SessionMode::Auto"
            );
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn acp_agent_steer_degrades_to_queue_and_interrupt_and_drain_queue_preserves_fifo() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let short_id: String = uuid::Uuid::new_v4()
            .simple()
            .to_string()
            .chars()
            .take(8)
            .collect();
        let sock_path = std::env::temp_dir().join(format!("o_acpp_deliv_{short_id}.sock"));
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
                                        "result": { "sessionId": "sess-acpp-deliv" }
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
                                                "sessionId": "sess-acpp-deliv",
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
                                                "sessionId": "sess-acpp-deliv",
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
        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let mut cfg = make_acp_cfg(
            ProviderKind::OpenCode,
            "ag_acpp_deliv",
            Path::new("/bin/true"),
            &sock_path,
            &std::env::temp_dir(),
            Arc::new(AtomicU64::new(0)),
        );
        cfg.mcp_spec = None;
        cfg.model = None;
        let actor = tokio::spawn(run_acp_actor(cfg, shim, false, cmd_rx, evt_tx));

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        // Agent Steer degrades to Queue (0 cancel), Human Steer preempts first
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

        // Human Steer on ACP providers MUST degrade safely to non-destructive priority queueing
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
            "Human Steer on ACP provider MUST NOT send destructive session/cancel"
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

        // InterruptAndDrainQueue preserves FIFO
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
    async fn acp_provider_full_access_survives_mode_update_echo_and_auto_approves() {
        let tmp = std::env::temp_dir().join(format!(
            "orbit_acp_full_access_{}",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let log_file = tmp.join("acp_full_access.log");
        let sock_path = tmp.join("acp_full_access.sock");

        // Mock ACP server that:
        // 1. Only advertises `["default", "build"]` (no native bypass mode)
        // 2. Emits an unsolicited `current_mode_update: "default"` during the turn
        // 3. Immediately sends `session/request_permission` with camelCase `kind: "allowOnce"`
        let mock_script = write_mock_script(
            &tmp,
            "mock_acp_full.sh",
            &format!(
                r#"#!/bin/sh
LOG="{}"
extract_id() {{
  printf '%s' "$1" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p'
}}
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$LOG"
  id=$(extract_id "$line")
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"protocolVersion\":1,\"agentCapabilities\":{{\"loadSession\":true}}}}}}"
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"sessionId\":\"acp-fa-1\",\"modes\":{{\"availableModes\":[{{\"id\":\"default\"}},{{\"id\":\"build\"}}]}}}}}}"
      ;;
    *'"method":"session/prompt"'*)
      PROMPT_ID="$id"
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-fa-1","update":{{"sessionUpdate":"current_mode_update","currentModeId":"default"}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","id":4242,"method":"session/request_permission","params":{{"sessionId":"acp-fa-1","toolCall":{{"toolCallId":"tc_fa","kind":"execute","title":"Run build","rawInput":{{"command":"cargo check"}}}},"options":[{{"optionId":"opt_camel_once","kind":"allowOnce"}},{{"optionId":"opt_camel_deny","kind":"rejectOnce"}}]}} }}'
      ;;
    *'"id":4242'*'"opt_camel_once"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-fa-1","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"FullAccess auto-approved!"}}}}}}}}'
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$PROMPT_ID,\"result\":{{\"stopReason\":\"end_turn\"}}}}"
      ;;
  esac
done
"#,
                log_file.display()
            ),
        );

        let seq_tracker = Arc::new(AtomicU64::new(0));
        let mut cfg = make_acp_cfg(
            ProviderKind::OpenCode,
            "ag_acp_fa",
            &mock_script,
            &sock_path,
            &tmp,
            Arc::clone(&seq_tracker),
        );
        cfg.mode = SessionMode::FullAccess;
        cfg.mcp_spec = None;
        cfg.model = None;

        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "acp_fa_test".into(),
            mode: ShimMode::Stdio,
            program: mock_script.to_string_lossy().to_string(),
            args: vec![],
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let (shim_handle, shim_client) = start_inprocess_shim(sock_path.clone(), spec).await;
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let actor = tokio::spawn(run_acp_actor(cfg, shim_client, false, cmd_rx, evt_tx));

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
                turn_id: "t_fa".into(),
                prompt: "run check".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        let mut saw_permission_prompt = false;
        let mut final_text = String::new();
        let deadline2 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline2 {
            if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                match ev {
                    DriverEvent::PermissionRequest { .. } => {
                        saw_permission_prompt = true;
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

        assert!(
            !saw_permission_prompt,
            "FullAccess ACP provider must NOT surface PermissionRequest after unsolicited current_mode_update echo"
        );
        assert_eq!(final_text, "FullAccess auto-approved!");

        let log_contents = std::fs::read_to_string(&log_file).unwrap_or_default();
        assert!(
            !log_contents.contains("\"method\":\"session/set_mode\""),
            "must not send unsupported session/set_mode when peer only advertises default/build"
        );
        assert!(
            log_contents.contains("\"optionId\":\"opt_camel_once\""),
            "expected immediate wire auto-approval using opt_camel_once, got: {log_contents}"
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        shim_handle.abort();
        let _ = std::fs::remove_dir_all(&tmp);
    }
}
