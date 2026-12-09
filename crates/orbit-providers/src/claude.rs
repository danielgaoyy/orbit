//! Native Rust driver for Anthropic Claude Code (`claude` bidirectional `stream-json` Control Protocol
//! + `~/.claude/.credentials.json` / macOS Keychain OAuth Usage).

use std::collections::{HashMap, HashSet, VecDeque};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::time::Duration;

use chrono::{DateTime, Utc};
use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus, BackgroundTaskInfo, ProviderKind,
    ProviderModelCatalog, ProviderModelSpec, ProviderQuotaSnapshot, ProviderSubagentDescriptor,
    ProviderSubagentStatus, QuestionItem, QuotaWindow, ReasoningEffort, SessionMode,
    ThinkingOptionSpec, TimelinePayload, ToolCallDetail, ToolCallStatus,
};
use orbit_shim::{ShimFrame, ShimMode, ShimSpawnSpec, spawn_detached_shim};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::mpsc;
use uuid::Uuid;

use crate::attachments::build_claude_content_blocks_async;
use crate::driver::{
    DeferredPromptPriority, DriverCommand, DriverEvent, OrbitMcpLaunchSpec, PromptOrigin,
    ProviderSessionHandle, QueuedDriverPrompt, SessionLaunchConfig, emit_dropped_queued_prompts,
    emit_prompt_delivery, emit_shim_frame_boundary, emit_turn_activated,
    hydrate_persisted_deferred_prompts_with_settlement,
};

const CLAUDE_MCP_FILE_PREFIX: &str = "claude-mcp-";
const CLAUDE_MCP_FILE_SUFFIX: &str = ".json";

struct ClaudeMcpConfigGuard {
    path: Option<PathBuf>,
}

impl ClaudeMcpConfigGuard {
    fn new(path: PathBuf) -> Self {
        Self { path: Some(path) }
    }

    fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    fn into_path(mut self) -> Option<PathBuf> {
        self.path.take()
    }
}

impl Drop for ClaudeMcpConfigGuard {
    fn drop(&mut self) {
        if let Some(path) = self.path.take() {
            let _ = std::fs::remove_file(path);
        }
    }
}

fn resolve_absolute_runtime_dir(runtime_dir: &Path) -> Result<PathBuf, String> {
    let abs = if runtime_dir.is_absolute() {
        runtime_dir.to_path_buf()
    } else {
        std::env::current_dir()
            .map_err(|e| format!("failed to resolve current working directory: {e}"))?
            .join(runtime_dir)
    };
    Ok(std::fs::canonicalize(&abs).unwrap_or(abs))
}

fn sanitize_mcp_agent_id(agent_id: &str) -> String {
    let cleaned: String = agent_id
        .trim()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .collect();
    if cleaned.is_empty() {
        "agent".to_string()
    } else {
        cleaned
    }
}

fn extract_claude_mcp_config_agent_id(file_name: &str) -> Option<&str> {
    let stem = file_name
        .strip_prefix(CLAUDE_MCP_FILE_PREFIX)?
        .strip_suffix(CLAUDE_MCP_FILE_SUFFIX)?;
    // Canonical hyphenated UUID is 36 ASCII bytes preceded by '-'.
    if stem.len() <= 37 {
        return None;
    }
    let sep_idx = stem.len() - 37;
    if stem.as_bytes().get(sep_idx) != Some(&b'-') {
        return None;
    }
    let uuid_part = &stem[sep_idx + 1..];
    Uuid::parse_str(uuid_part).ok()?;
    Some(&stem[..sep_idx])
}

/// Write a private MCP config JSON file under `<runtime_dir>/claude-mcp-<agent_id>-<uuid>.json`
/// so the Orbit MCP Bearer token is never exposed on `claude`'s process `argv`.
///
/// - On Unix, `<runtime_dir>` is created/verified as a real, current-UID-owned `0700` directory
///   and the file is opened directly via `create_new(true)` with mode `0600` before writing.
/// - On Windows (with workspace `unsafe_code = "deny"`), `<runtime_dir>` resides under the current
///   user's private Orbit profile directory (`%USERPROFILE%\.orbit\runtime`) with exclusive
///   `create_new(true)` creation.
/// - Always returns an absolute path so relative `--home` flags work regardless of `claude`'s `cwd`.
fn write_claude_mcp_config_file(
    runtime_dir: &Path,
    agent_id: &str,
    mcp: &OrbitMcpLaunchSpec,
) -> Result<ClaudeMcpConfigGuard, String> {
    orbit_shim::ensure_private_dir(runtime_dir)
        .map_err(|e| format!("failed to prepare private Orbit runtime dir: {e}"))?;
    let abs_runtime_dir = resolve_absolute_runtime_dir(runtime_dir)?;

    let mcp_json = json!({
        "mcpServers": {
            mcp.server_name.clone(): {
                "type": "http",
                "url": mcp.http_url,
                "headers": {
                    "Authorization": format!("Bearer {}", mcp.bearer_token)
                }
            }
        }
    })
    .to_string();

    let safe_id = sanitize_mcp_agent_id(agent_id);
    let uuid = Uuid::new_v4();
    let final_path = abs_runtime_dir.join(format!(
        "{CLAUDE_MCP_FILE_PREFIX}{safe_id}-{uuid}{CLAUDE_MCP_FILE_SUFFIX}"
    ));

    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }

    let mut file = opts
        .open(&final_path)
        .map_err(|e| format!("failed to create private claude MCP config file: {e}"))?;
    // Attach cleanup guard immediately so any subsequent error unlinks the newly created file.
    let guard = ClaudeMcpConfigGuard::new(final_path);

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        file.set_permissions(std::fs::Permissions::from_mode(0o600))
            .map_err(|e| format!("failed to enforce 0600 on claude MCP config file: {e}"))?;
    }
    file.write_all(mcp_json.as_bytes())
        .map_err(|e| format!("failed to write private claude MCP config file: {e}"))?;
    drop(file);

    Ok(guard)
}

/// Snapshot existing `claude-mcp-<agent_id>-<uuid>.json` files inside `runtime_dir` BEFORE startup
/// recovery spawns any new agent tasks.
pub fn snapshot_claude_mcp_config_files(runtime_dir: &Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(runtime_dir) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        if let Some(name_str) = name.to_str()
            && extract_claude_mcp_config_agent_id(name_str).is_some()
        {
            out.push(entry.path());
        }
    }
    out
}

/// Remove ONLY pre-snapshotted `claude-mcp-<agent_id>-<uuid>.json` candidate files whose agent did
/// not survive daemon restart (never touching fresh files written by newly launching agents).
pub fn reap_snapshotted_claude_mcp_configs(
    candidates: &[PathBuf],
    surviving_agent_ids: &HashSet<String>,
) -> usize {
    let surviving_sanitized: HashSet<String> = surviving_agent_ids
        .iter()
        .map(|id| sanitize_mcp_agent_id(id))
        .collect();
    let mut removed = 0usize;
    for path in candidates {
        let Some(name_str) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if let Some(file_agent_id) = extract_claude_mcp_config_agent_id(name_str)
            && !surviving_sanitized.contains(file_agent_id)
            && std::fs::remove_file(path).is_ok()
        {
            removed += 1;
        }
    }
    removed
}

enum ClaudeSessionStartMode<'a> {
    Fresh(&'a str),
    Resume(&'a str),
    ForkFrom(&'a str),
}

fn apply_claude_settings_json(args: &mut Vec<String>, key: &str, value: Value) {
    let mut idx = 0;
    while idx < args.len() {
        if args[idx] == "--settings"
            && let Some(raw) = args.get(idx + 1)
        {
            if let Some(mut obj) = serde_json::from_str::<Value>(raw)
                .ok()
                .and_then(|v| v.as_object().cloned())
            {
                obj.insert(key.to_string(), value);
                args[idx + 1] = Value::Object(obj).to_string();
                return;
            }
            // Do not clobber a file path argument such as `--settings /path/to/settings.json`.
            idx += 2;
            continue;
        }
        if let Some(raw) = args[idx].strip_prefix("--settings=")
            && let Some(mut obj) = serde_json::from_str::<Value>(raw)
                .ok()
                .and_then(|v| v.as_object().cloned())
        {
            obj.insert(key.to_string(), value);
            args[idx] = format!("--settings={}", Value::Object(obj));
            return;
        }
        idx += 1;
    }
    let mut obj = serde_json::Map::new();
    obj.insert(key.to_string(), value);
    args.push("--settings".to_string());
    args.push(Value::Object(obj).to_string());
}

fn extract_claude_control_error(val: &Value) -> Option<String> {
    let candidates = [
        val.pointer("/response/error"),
        val.pointer("/response/error/message"),
        val.get("error"),
        val.pointer("/error/message"),
    ];
    for cand in candidates.into_iter().flatten() {
        if let Some(s) = cand.as_str() {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

fn is_claude_unsupported_control_error(msg: &str) -> bool {
    let lower = msg.to_ascii_lowercase();
    lower.contains("unknown control")
        || lower.contains("unknown subtype")
        || lower.contains("unrecognized subtype")
        || lower.contains("unrecognized control")
        || lower.contains("unsupported control")
        || lower.contains("unsupported subtype")
        || lower.contains("invalid subtype")
        || lower.contains("method not found")
        || (lower.contains("apply_flag_settings")
            && (lower.contains("unknown")
                || lower.contains("unsupported")
                || lower.contains("unrecognized")
                || lower.contains("not found")
                || lower.contains("invalid")))
}

pub fn claude_model_supports_fast_mode(model_id: &str) -> bool {
    let trimmed = model_id.trim();
    if trimmed.is_empty() {
        return true;
    }
    let lower = trimmed.to_ascii_lowercase();
    if let Some(row) = CLAUDE_MANIFEST
        .iter()
        .find(|r| r.id.eq_ignore_ascii_case(&lower))
    {
        return row.supports_fast_mode;
    }
    if lower == "opus" {
        return true;
    }
    if lower.starts_with("claude-opus-") {
        return lower.starts_with("claude-opus-4-6")
            || lower.starts_with("claude-opus-4.6")
            || lower.starts_with("claude-opus-4-8")
            || lower.starts_with("claude-opus-4.8")
            || lower.starts_with("claude-opus-5")
            || lower.starts_with("claude-opus-6");
    }
    false
}

fn shell_quote_claude_hook_arg(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn build_claude_launch_args(
    cfg: &SessionLaunchConfig,
    start_mode: ClaudeSessionStartMode<'_>,
    mcp_config_path: Option<&Path>,
) -> Vec<String> {
    let perm_mode = claude_mode_flag(&cfg.mode);

    let mut args = vec![
        "--output-format".to_string(),
        "stream-json".to_string(),
        "--verbose".to_string(),
        "--input-format".to_string(),
        "stream-json".to_string(),
        "--permission-prompt-tool".to_string(),
        "stdio".to_string(),
        "--include-partial-messages".to_string(),
        "--permission-mode".to_string(),
        perm_mode.to_string(),
        "--allow-dangerously-skip-permissions".to_string(),
    ];

    match start_mode {
        ClaudeSessionStartMode::ForkFrom(source_sid) => {
            args.push(format!("--resume={source_sid}"));
            args.push("--fork-session".to_string());
        }
        ClaudeSessionStartMode::Resume(resume_id) => {
            args.push(format!("--resume={resume_id}"));
        }
        ClaudeSessionStartMode::Fresh(session_id) => {
            args.push(format!("--session-id={session_id}"));
        }
    }

    if let Some(ref m) = cfg.model {
        args.push("--model".to_string());
        args.push(m.clone());
    }
    for extra in &cfg.extra_dirs {
        args.push("--add-dir".to_string());
        args.push(extra.to_string_lossy().to_string());
    }
    if let Some(path) = mcp_config_path {
        args.push("--mcp-config".to_string());
        args.push(path.to_string_lossy().to_string());
    }
    if cfg.mcp_spec.is_some() {
        args.push("--allowedTools".to_string());
        args.push(
            "mcp__orbit__workspace_board,mcp__orbit__workspace_peers,mcp__orbit__list_hosts,mcp__orbit__list_projects,mcp__orbit__inspect_project_context,mcp__orbit__orbit_memory,mcp__orbit__orbit_plugin"
                .to_string(),
        );
    }
    if let Some(ref sys_append) = cfg.system_prompt_append
        && !sys_append.trim().is_empty()
    {
        args.push("--append-system-prompt".to_string());
        args.push(sys_append.clone());
    }
    if cfg.fast_mode {
        apply_claude_settings_json(&mut args, "fastMode", Value::Bool(true));
    }
    if cfg
        .extra_env
        .get("ORBIT_PRE_TOOL_HOOK")
        .is_some_and(|v| v == "1")
    {
        let mut cmd_parts = vec![shell_quote_claude_hook_arg(
            &cfg.orbit_exe.to_string_lossy(),
        )];
        if let Some(home_dir) = cfg.runtime_dir.parent()
            && !home_dir.as_os_str().is_empty()
        {
            cmd_parts.push("--home".to_string());
            cmd_parts.push(shell_quote_claude_hook_arg(&home_dir.to_string_lossy()));
        }
        cmd_parts.push("internal-pre-tool-use".to_string());
        cmd_parts.push("--agent-id".to_string());
        cmd_parts.push(shell_quote_claude_hook_arg(&cfg.agent_id));
        let hook_cmd = cmd_parts.join(" ");
        apply_claude_settings_json(
            &mut args,
            "hooks",
            json!({
                "PreToolUse": [
                    {
                        "matcher": "*",
                        "hooks": [
                            {
                                "type": "command",
                                "command": hook_cmd
                            }
                        ]
                    }
                ]
            }),
        );
    }
    args
}

fn build_claude_fast_mode_control_request(request_id: &str, enabled: bool) -> Value {
    json!({
        "request_id": request_id,
        "type": "control_request",
        "request": {
            "subtype": "apply_flag_settings",
            "settings": {
                "fastMode": enabled
            }
        }
    })
}

fn build_claude_effort_control_request(request_id: &str, effort: ReasoningEffort) -> Value {
    let eff_slug = match effort {
        ReasoningEffort::Off => {
            return json!({
                "request_id": request_id,
                "type": "control_request",
                "request": {
                    "subtype": "set_max_thinking_tokens",
                    "max_thinking_tokens": 0
                }
            });
        }
        ReasoningEffort::Low => "low",
        ReasoningEffort::Medium => "medium",
        ReasoningEffort::High => "high",
        ReasoningEffort::Xhigh => "xhigh",
        ReasoningEffort::Max | ReasoningEffort::Ultra => "max",
    };
    json!({
        "request_id": request_id,
        "type": "control_request",
        "request": {
            "subtype": "apply_flag_settings",
            "settings": {
                "effortLevel": eff_slug
            }
        }
    })
}

fn extract_claude_fast_mode_disabled_notice(
    cfg: &SessionLaunchConfig,
    init_val: &Value,
) -> Option<String> {
    if !cfg.fast_mode {
        return None;
    }
    let state = init_val
        .pointer("/response/response/fast_mode_state")
        .and_then(|v| v.as_str())?;
    if !state.eq_ignore_ascii_case("off") {
        return None;
    }
    let reason = init_val
        .pointer("/response/response/fast_mode_disabled_reason")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    Some(match reason {
        Some(r) => format!(
            "Fast mode is currently disabled by Claude Code ({r}); running at standard speed."
        ),
        None => {
            "Fast mode is currently disabled by Claude Code; running at standard speed.".to_string()
        }
    })
}

async fn spawn_claude_shim_and_init(
    cfg: &SessionLaunchConfig,
    start_mode: ClaudeSessionStartMode<'_>,
) -> Result<(orbit_shim::ShimClient, Option<String>), String> {
    let mcp_guard = match cfg.mcp_spec {
        Some(ref mcp) => Some(write_claude_mcp_config_file(
            &cfg.runtime_dir,
            &cfg.agent_id,
            mcp,
        )?),
        None => None,
    };
    let mcp_path_opt = mcp_guard.as_ref().and_then(ClaudeMcpConfigGuard::path);
    let args = build_claude_launch_args(cfg, start_mode, mcp_path_opt);

    let mut env = cfg.extra_env.clone();
    env.insert("CLAUDE_CODE_ENTRYPOINT".into(), "sdk-ts".into());
    env.insert(
        "CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING".into(),
        "true".into(),
    );
    env.insert("CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS".into(), "1".into());
    env.insert("NO_COLOR".into(), "1".into());
    if let Some(eff) = cfg.effort {
        match eff {
            ReasoningEffort::Off => {
                env.insert("MAX_THINKING_TOKENS".into(), "0".into());
            }
            ReasoningEffort::Low => {
                env.insert("CLAUDE_CODE_EFFORT_LEVEL".into(), "low".into());
            }
            ReasoningEffort::Medium => {
                env.insert("CLAUDE_CODE_EFFORT_LEVEL".into(), "medium".into());
            }
            ReasoningEffort::High => {
                env.insert("CLAUDE_CODE_EFFORT_LEVEL".into(), "high".into());
            }
            ReasoningEffort::Xhigh => {
                env.insert("CLAUDE_CODE_EFFORT_LEVEL".into(), "xhigh".into());
            }
            ReasoningEffort::Max | ReasoningEffort::Ultra => {
                env.insert("CLAUDE_CODE_EFFORT_LEVEL".into(), "max".into());
            }
        }
    }
    crate::shell_snapshot::merge_cached_shell_env_into_map(&mut env);

    let cleanup_paths = mcp_path_opt
        .map(|p| vec![p.to_path_buf()])
        .unwrap_or_default();
    let spec = ShimSpawnSpec {
        sandbox: cfg.sandbox.clone(),
        egress_proxy_url: None,
        shim_id: format!("claude_{}", cfg.agent_id),
        mode: ShimMode::Stdio,
        program: cfg.executable.to_string_lossy().to_string(),
        args,
        cwd: cfg.cwd.clone(),
        env,
        cleanup_paths,
    };

    let mut fresh = spawn_detached_shim(&cfg.orbit_exe, &cfg.shim_socket, &spec)
        .await
        .map_err(|e| format!("failed to spawn claude shim: {e}"))?;

    // `orbit shim` now owns the live child process and will unlink `spec.cleanup_paths`
    // immediately after the child actually exits (surviving daemon restarts/reattaches).
    if let Some(guard) = mcp_guard {
        let _ = guard.into_path();
    }

    // Send mandatory `initialize` control_request handshake
    let init_req = json!({
        "request_id": "init_1",
        "type": "control_request",
        "request": {
            "subtype": "initialize",
            "forwardSubagentText": true,
            "perTaskStopAffordance": true
        }
    })
    .to_string();

    if let Err(e) = fresh.write_stdin_line(init_req).await {
        let _ = fresh.kill().await;
        return Err(format!("failed to write claude initialize: {e}"));
    }

    let init_val = match wait_claude_init_response(&mut fresh, &cfg.shim_seq_tracker).await {
        Ok(v) => v,
        Err(e) => {
            let _ = fresh.kill().await;
            return Err(e);
        }
    };
    let fast_notice = extract_claude_fast_mode_disabled_notice(cfg, &init_val);
    Ok((fresh, fast_notice))
}

pub async fn spawn_claude_session(
    cfg: SessionLaunchConfig,
) -> Result<ProviderSessionHandle, String> {
    let mut preassigned_session_id = cfg
        .resume_session_id
        .clone()
        .unwrap_or_else(|| Uuid::new_v4().to_string());

    let reattached = crate::driver::try_reattach_surviving_shim(&cfg).await?;

    let mut forked_natively = false;
    let mut inject_handoff_on_next_prompt = false;
    let mut fork_fallback_notice: Option<String> = None;

    let (shim, is_reattached, startup_fast_notice) = if let Some(existing) = reattached {
        (existing, true, None)
    } else if let Some(ref fork_sid) = cfg.fork_from_session_id {
        match spawn_claude_shim_and_init(&cfg, ClaudeSessionStartMode::ForkFrom(fork_sid)).await {
            Ok((fresh, fast_notice)) => {
                forked_natively = true;
                // Do not leak a fabricated random session_id before Claude's `system/init`
                // confirms the newly allocated forked session ID.
                preassigned_session_id.clear();
                (fresh, false, fast_notice)
            }
            Err(first_err) if cfg.native_fork_only => {
                return Err(format!(
                    "Claude native fork failed ({first_err}); deferring fresh session until first prompt"
                ));
            }
            Err(first_err) => {
                let short_sid: String = fork_sid.chars().take(8).collect();
                let (fresh, fast_notice) = spawn_claude_shim_and_init(
                    &cfg,
                    ClaudeSessionStartMode::Fresh(&preassigned_session_id),
                )
                .await
                .map_err(|e| {
                    format!("Claude native fork failed ({first_err}); fresh session fallback also failed: {e}")
                })?;
                inject_handoff_on_next_prompt = true;
                fork_fallback_notice = Some(format!(
                    "Native Claude session fork ({short_sid}…) fell back to a fresh session with conversation context restored."
                ));
                (fresh, false, fast_notice)
            }
        }
    } else if let Some(ref resume_id) = cfg.resume_session_id {
        match spawn_claude_shim_and_init(&cfg, ClaudeSessionStartMode::Resume(resume_id)).await {
            Ok((fresh, fast_notice)) => (fresh, false, fast_notice),
            Err(first_err) if cfg.fallback_handoff_context.is_some() => {
                let short_sid: String = resume_id.chars().take(8).collect();
                let fresh_id = Uuid::new_v4().to_string();
                let (fresh, fast_notice) = spawn_claude_shim_and_init(
                    &cfg,
                    ClaudeSessionStartMode::Fresh(&fresh_id),
                )
                .await
                .map_err(|e| {
                    format!("Claude resume failed ({first_err}); fresh session fallback also failed: {e}")
                })?;
                preassigned_session_id = fresh_id;
                inject_handoff_on_next_prompt = true;
                fork_fallback_notice = Some(format!(
                    "Previous Claude session ({short_sid}…) could not be resumed; started a fresh session with recent conversation context restored."
                ));
                (fresh, false, fast_notice)
            }
            Err(e) => return Err(e),
        }
    } else {
        let (fresh, fast_notice) = spawn_claude_shim_and_init(
            &cfg,
            ClaudeSessionStartMode::Fresh(&preassigned_session_id),
        )
        .await?;
        if cfg.fallback_handoff_context.is_some() {
            inject_handoff_on_next_prompt = true;
        }
        (fresh, false, fast_notice)
    };

    let (cmd_tx, cmd_rx) = mpsc::channel::<DriverCommand>(64);
    let (evt_tx, evt_rx) = mpsc::channel::<DriverEvent>(256);
    let evt_tx_handle = evt_tx.downgrade();
    let shim_instance_id = shim.shim_instance_id().map(ToOwned::to_owned);
    let exit_ledger_path = shim.exit_ledger_path().map(ToOwned::to_owned);

    tokio::spawn(Box::pin(run_claude_actor(
        cfg,
        preassigned_session_id,
        shim,
        is_reattached,
        forked_natively,
        inject_handoff_on_next_prompt,
        fork_fallback_notice,
        startup_fast_notice,
        cmd_rx,
        evt_tx,
    )));

    Ok(ProviderSessionHandle {
        cmd_tx,
        evt_tx: evt_tx_handle,
        evt_rx,
        ready_rx: None,
        reattached_existing_shim: is_reattached,
        shim_instance_id,
        exit_ledger_path,
    })
}

struct PendingClaudePerm {
    control_request_id: String,
    tool_use_id: String,
    original_input: Value,
    permission_suggestions: Value,
    is_question: bool,
    question_texts: Vec<String>,
    original_plan_markdown: String,
    source_shim_seq: u64,
}

struct PendingClaudePlanModeSwitch {
    request_id: String,
    target_mode: SessionMode,
    previous_mode: SessionMode,
    deferred_perm: Option<(PendingClaudePerm, Value)>,
    delivery_receipt: Option<crate::driver::PermissionDeliveryReceipt>,
}

/// Preserves an actively running foreground turn while cold-reattach replays unconfirmed frames
/// from an earlier settled historical turn (R20-04).
struct SuspendedClaudeLiveTurn {
    turn_id: String,
    message_ids: Vec<String>,
    active_msg_id: String,
    streamed_blocks: HashMap<u64, (String, String)>,
    emitted_text_in_turn: bool,
    last_call_prompt_tokens: Option<u64>,
    root_turn_model: Option<String>,
    reattach_guard: crate::driver::ReattachSegmentGuard,
    deferred_open_segments: crate::driver::DeferredOpenSegments,
}

const MAX_DECLARED_CLAUDE_TASKS: usize = 256;

/// Evicts oldest terminal (non-`Running`) subagent descriptors from `declared_tasks` (and their
/// reverse mappings in `tool_use_to_task`) once the map exceeds `max_entries`, while preserving
/// every still-`Running` subagent.
fn prune_completed_declared_tasks(
    declared_tasks: &mut HashMap<String, ProviderSubagentDescriptor>,
    tool_use_to_task: &mut HashMap<String, String>,
    max_entries: usize,
) {
    if declared_tasks.len() <= max_entries {
        return;
    }
    let mut terminal: Vec<(String, chrono::DateTime<Utc>)> = declared_tasks
        .iter()
        .filter(|(_, d)| d.status != ProviderSubagentStatus::Running)
        .map(|(k, d)| (k.clone(), d.updated_at))
        .collect();
    terminal.sort_by_key(|(_, ts)| *ts);
    let to_remove = declared_tasks.len().saturating_sub(max_entries);
    let mut removed_ids: HashSet<String> = HashSet::new();
    for (tid, _) in terminal.into_iter().take(to_remove) {
        declared_tasks.remove(&tid);
        removed_ids.insert(tid);
    }
    if !removed_ids.is_empty() {
        tool_use_to_task.retain(|_, tid| !removed_ids.contains(tid));
    }
}

/// Restores open (`streaming == true`) assistant message accumulators & segment provenance for a
/// Claude turn entered during cold-reattach replay (R21-01 / R22-02), matching ACP & Pi.
#[allow(clippy::too_many_arguments)]
fn hydrate_claude_turn_open_segments(
    active_msg_id: &mut String,
    streamed_blocks: &mut HashMap<u64, (String, String)>,
    emitted_text_in_turn: &mut bool,
    reattach_guard: &mut crate::driver::ReattachSegmentGuard,
    deferred_open_segments: &mut crate::driver::DeferredOpenSegments,
    turn_id: &str,
    boot_seq: u64,
    historical_open_segments: &mut HashMap<String, Vec<crate::driver::PersistedOpenSegment>>,
) {
    streamed_blocks.clear();
    *emitted_text_in_turn = false;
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
            if let Some((base_id, _)) = seg.item_id.rsplit_once('_')
                && !base_id.is_empty()
            {
                *active_msg_id = base_id.to_string();
            }
            deferred_open_segments.insert(seg.item_id, seg.text);
            continue;
        }
        if let Some((base_id, idx_str)) = seg.item_id.rsplit_once('_')
            && let Ok(idx) = idx_str.parse::<u64>()
            && !base_id.is_empty()
        {
            *active_msg_id = base_id.to_string();
            streamed_blocks.insert(idx, ("text".into(), seg.text));
            *emitted_text_in_turn = true;
        }
    }
}

fn hydrate_reattached_claude_bg_tasks(
    persisted: &[crate::PersistedBackgroundTask],
    tool_cache: &mut crate::driver::ToolCallCache<ToolCallDetail>,
    bg_bash_tasks: &mut HashMap<String, (String, ToolCallDetail, BackgroundTaskInfo)>,
    bg_tool_use_to_task: &mut HashMap<String, String>,
    bg_tool_uses: &mut HashMap<String, BackgroundTaskInfo>,
) {
    for item in persisted {
        tool_cache.insert(item.call_id.clone(), item.detail.clone());
        let Some(ref bg_info) = item.info else {
            continue;
        };
        let task_id = bg_info
            .task_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| item.call_id.clone());
        bg_tool_use_to_task.insert(item.call_id.clone(), task_id.clone());
        bg_tool_uses.insert(item.call_id.clone(), bg_info.clone());
        bg_bash_tasks.insert(
            task_id,
            (item.call_id.clone(), item.detail.clone(), bg_info.clone()),
        );
    }
}

fn sanitize_claude_visible_text(raw: &str) -> String {
    let mut kept: Vec<&str> = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("[ede_diagnostic]")
            || trimmed.starts_with("[Request interrupted by user")
            || trimmed == "Interrupted by user"
            || trimmed == "Interrupted by user."
        {
            continue;
        }
        kept.push(line);
    }
    let out = kept.join("\n");
    out.trim_matches('\n').to_string()
}

#[allow(clippy::too_many_arguments)]
async fn handle_claude_task_notification(
    parent_agent_id: &str,
    is_reattached: bool,
    val: &Value,
    bg_bash_tasks: &mut HashMap<String, (String, ToolCallDetail, BackgroundTaskInfo)>,
    bg_tool_use_to_task: &mut HashMap<String, String>,
    bg_tool_uses: &mut HashMap<String, BackgroundTaskInfo>,
    tool_cache: &mut crate::driver::ToolCallCache<ToolCallDetail>,
    declared_tasks: &mut HashMap<String, ProviderSubagentDescriptor>,
    tool_use_to_task: &mut HashMap<String, String>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let raw_task_id = val
        .get("task_id")
        .and_then(|v| v.as_str())
        .map(ToOwned::to_owned);
    let raw_tool_use_id = val
        .get("tool_use_id")
        .and_then(|v| v.as_str())
        .map(ToOwned::to_owned);
    let bg_tid = raw_task_id
        .clone()
        .filter(|id| bg_bash_tasks.contains_key(id))
        .or_else(|| {
            raw_tool_use_id
                .as_deref()
                .and_then(|id| bg_tool_use_to_task.get(id).cloned())
        });
    if let Some(tid) = bg_tid
        && let Some((call_id, mut detail, mut bg_info)) = bg_bash_tasks.remove(&tid)
    {
        bg_tool_use_to_task.remove(&call_id);
        bg_tool_uses.remove(&call_id);
        tool_cache.complete(&call_id);
        if bg_info.log_path.is_none() {
            bg_info.log_path = val
                .get("output_file")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
        }
        let st = val
            .get("status")
            .and_then(|v| v.as_str())
            .unwrap_or("completed");
        let is_failed = matches!(
            st,
            "failed" | "error" | "stopped" | "canceled" | "cancelled"
        );
        if let Some(summary) = val
            .get("summary")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            && let ToolCallDetail::Shell {
                ref mut output_preview,
                ref mut exit_code,
                ..
            } = detail
        {
            *output_preview = Some(truncate_claude(summary, 800));
            if exit_code.is_none() {
                *exit_code = Some(if is_failed { 1 } else { 0 });
            }
        }
        let _ = evt_tx
            .send(DriverEvent::ToolCall {
                call_id,
                status: if is_failed {
                    ToolCallStatus::Failed
                } else {
                    ToolCallStatus::Completed
                },
                detail,
                background_task: Some(bg_info),
            })
            .await;
        return;
    }
    let lookup_id = raw_task_id.or_else(|| {
        raw_tool_use_id
            .as_deref()
            .and_then(|id| tool_use_to_task.get(id).cloned())
    });
    if let Some(tid) = lookup_id {
        let st = val
            .get("status")
            .and_then(|v| v.as_str())
            .unwrap_or("completed");
        let terminal_status = match st {
            "failed" | "error" => ProviderSubagentStatus::Failed,
            "stopped" | "canceled" | "cancelled" => ProviderSubagentStatus::Canceled,
            _ => ProviderSubagentStatus::Completed,
        };
        let now = Utc::now();
        let desc = if let Some(existing) = declared_tasks.get_mut(&tid) {
            existing.status = terminal_status;
            existing.updated_at = now;
            existing.clone()
        } else {
            let task_type = val.get("task_type").and_then(|v| v.as_str());
            let skip_transcript = val
                .get("skip_transcript")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            // Only synthesize an undeclared terminal subagent after a daemon hot-restart
            // (`is_reattached == true`), and never for background bash or skipped transcripts.
            if !is_reattached || task_type == Some("local_bash") || skip_transcript {
                return;
            }
            let title = val
                .get("description")
                .or_else(|| val.get("title"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(tid.as_str())
                .to_string();
            let model = val
                .get("model")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
            let synthesized = ProviderSubagentDescriptor {
                subagent_id: tid.clone(),
                parent_agent_id: parent_agent_id.to_string(),
                parent_subagent_id: None,
                title,
                subtitle: None,
                model,
                status: terminal_status,
                created_at: now,
                updated_at: now,
            };
            declared_tasks.insert(tid.clone(), synthesized.clone());
            synthesized
        };
        prune_completed_declared_tasks(declared_tasks, tool_use_to_task, MAX_DECLARED_CLAUDE_TASKS);
        let _ = evt_tx.send(DriverEvent::ProviderSubagentUpsert(desc)).await;
        if let Some(summary) = val.get("summary").and_then(|v| v.as_str())
            && !summary.trim().is_empty()
        {
            let _ = evt_tx
                .send(DriverEvent::ProviderSubagentTimeline {
                    subagent_id: tid,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: format!("task_notif_{}", Uuid::new_v4().simple()),
                        text: summary.to_string(),
                        streaming: false,
                    },
                    dedupe_key: None,
                })
                .await;
        }
    }
}

fn claude_bg_waiting_source_label(
    bg_bash_tasks: &HashMap<String, (String, ToolCallDetail, BackgroundTaskInfo)>,
) -> String {
    let count = bg_bash_tasks.len();
    let all_timers = count > 0
        && bg_bash_tasks.values().all(|(_, detail, _)| {
            matches!(
                detail,
                ToolCallDetail::Generic { tool_name, .. } if tool_name == "schedule"
            )
        });
    if all_timers {
        if count <= 1 {
            "waiting:1 timer".to_string()
        } else {
            format!("waiting:{count} timers")
        }
    } else if count <= 1 {
        "waiting:1 background task".to_string()
    } else {
        format!("waiting:{count} background tasks")
    }
}

async fn deny_pending_claude_perms(
    shim: &orbit_shim::ShimClient,
    pending_perms: &mut HashMap<String, PendingClaudePerm>,
    pending_perm_order: &mut VecDeque<String>,
    interrupt: bool,
) {
    pending_perm_order.clear();
    for (_, p) in pending_perms.drain() {
        let resp = json!({
            "type": "control_response",
            "response": {
                "subtype": "success",
                "request_id": p.control_request_id,
                "response": {
                    "behavior": "deny",
                    "message": "Turn interrupted from Orbit",
                    "interrupt": interrupt,
                    "toolUseID": p.tool_use_id,
                    "decisionClassification": "user_reject"
                }
            }
        });
        let _ = shim.write_stdin_line(resp.to_string()).await;
    }
}

async fn emit_claude_post_perm_status(
    pending_perms: &HashMap<String, PendingClaudePerm>,
    pending_perm_order: &mut VecDeque<String>,
    active_turn_id: &Option<String>,
    autonomous_wakeup_turn_id: &Option<String>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    while let Some(front) = pending_perm_order.front() {
        if pending_perms.contains_key(front) {
            break;
        }
        pending_perm_order.pop_front();
    }
    let next_req_id = pending_perm_order
        .front()
        .cloned()
        .or_else(|| pending_perms.keys().next().cloned());
    if let Some(req_id) = next_req_id {
        let turn_id = active_turn_id
            .clone()
            .or_else(|| autonomous_wakeup_turn_id.clone())
            .unwrap_or_default();
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(
                AgentStatus::AwaitingPermission {
                    turn_id,
                    request_id: req_id,
                },
            ))
            .await;
    } else if let Some(tid) = active_turn_id {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Running {
                turn_id: tid.clone(),
            }))
            .await;
    } else if let Some(wake_tid) = autonomous_wakeup_turn_id {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                turn_id: wake_tid.clone(),
                source: "background_task".into(),
            }))
            .await;
    }
}

fn build_claude_user_frame(
    session_id: &str,
    content_blocks: Vec<Value>,
    priority_next: bool,
) -> Value {
    let mut obj = serde_json::Map::new();
    obj.insert("type".into(), Value::String("user".into()));
    if !session_id.is_empty() {
        obj.insert("session_id".into(), Value::String(session_id.to_string()));
    }
    obj.insert("parent_tool_use_id".into(), Value::Null);
    obj.insert("uuid".into(), Value::String(Uuid::new_v4().to_string()));
    if priority_next {
        obj.insert("priority".into(), Value::String("next".into()));
    }
    obj.insert(
        "message".into(),
        json!({
            "role": "user",
            "content": content_blocks
        }),
    );
    Value::Object(obj)
}

#[allow(clippy::too_many_arguments)]
async fn run_claude_actor(
    cfg: SessionLaunchConfig,
    mut session_id: String,
    mut shim: orbit_shim::ShimClient,
    is_reattached: bool,
    mut forked_natively: bool,
    mut inject_handoff_on_next_prompt: bool,
    fork_fallback_notice: Option<String>,
    startup_fast_notice: Option<String>,
    mut cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
) {
    let mut emitted_session_init = false;
    let mut emitted_model_known = cfg.model.as_deref().is_some_and(|s| !s.trim().is_empty());
    let mut session_model: Option<String> = cfg
        .model
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    if !forked_natively {
        let _ = evt_tx
            .send(DriverEvent::SessionInitialized {
                persistence_ref: session_id.clone(),
                model: if is_reattached {
                    None
                } else {
                    cfg.model.clone()
                },
            })
            .await;
        emitted_session_init = true;
    }
    if let Some(notice) = fork_fallback_notice {
        let _ = evt_tx
            .send(DriverEvent::Notice {
                level: "info".into(),
                message: notice,
            })
            .await;
    }
    if let Some(notice) = startup_fast_notice {
        let _ = evt_tx
            .send(DriverEvent::Notice {
                level: "info".into(),
                message: notice,
            })
            .await;
    }
    if !is_reattached || cfg.persisted_initializing {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
    }
    let mut pending_handoff_context = cfg.fallback_handoff_context.clone();
    let mut pending_fork_first_prompt: Option<QueuedDriverPrompt> = None;

    let mut rpc_registry =
        crate::driver::SessionRpcRegistry::from_session_config(&cfg, &shim, is_reattached);
    let mut next_ctrl_id: i64 = rpc_registry.initial_next_rpc_id(is_reattached, 1000, 2);
    let mut pending_control_batches: HashMap<
        String,
        crate::driver::PendingControlBatch<ClaudeSettingEffect>,
    > = HashMap::new();
    let mut pending_plan_mode_switches: HashMap<String, PendingClaudePlanModeSwitch> =
        HashMap::new();
    let mut failed_control_settlements: Vec<crate::driver::FailedControlSettlement> = Vec::new();
    let is_offline_replay = cfg.persisted_reattach_state.offline_replay_shim.is_some();
    let mut reattach_control_reconcile =
        crate::driver::ReattachControlReconcileState::new(is_reattached);
    let mut active_turn_id: Option<String> = if is_reattached {
        cfg.persisted_active_turn_id.clone()
    } else {
        None
    };
    let mut active_msg_id: String = "claude_msg_0".into();
    let mut streamed_blocks: HashMap<u64, (String, String)> = HashMap::new(); // index -> (kind, accum)
    let mut emitted_text_in_turn = false;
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
                if let Some((base_id, idx_str)) = mid.rsplit_once('_')
                    && let Ok(idx) = idx_str.parse::<u64>()
                    && !base_id.is_empty()
                {
                    if active_msg_id == "claude_msg_0" || !is_ambig {
                        active_msg_id = base_id.to_string();
                    }
                    if !is_ambig && first_seq > reattach_boot_seq {
                        deferred_open_segments.insert(mid.clone(), text.clone());
                        continue;
                    }
                    if !is_ambig {
                        streamed_blocks.insert(idx, ("text".into(), text.clone()));
                        emitted_text_in_turn = true;
                    }
                } else if !is_ambig && first_seq > reattach_boot_seq {
                    deferred_open_segments.insert(mid.clone(), text.clone());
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
    let mut last_call_prompt_tokens: Option<u64> = None;
    let mut root_turn_model: Option<String> = None;
    let mut tool_cache: crate::driver::ToolCallCache<ToolCallDetail> =
        crate::driver::ToolCallCache::default();
    let mut managed_dispatches = HashSet::new();
    let mut pending_perms: HashMap<String, PendingClaudePerm> = HashMap::new();
    let mut pending_perm_order: VecDeque<String> = VecDeque::new();
    let mut pending_human_steers: VecDeque<QueuedDriverPrompt> = VecDeque::new();
    let mut queued_prompts: VecDeque<QueuedDriverPrompt> = VecDeque::new();
    let mut pending_interrupt_replacement: Option<QueuedDriverPrompt> = None;
    let mut active_turn_message_ids: Vec<String> = Vec::new();
    let mut autonomous_wakeup_turn_id: Option<String> = None;
    let mut bg_wait_turn_id: Option<String> = None;
    let mut user_interrupted = false;
    let mut steer_interrupt_sent_for_turn = false;
    let mut declared_tasks: HashMap<String, ProviderSubagentDescriptor> = HashMap::new();
    let mut tool_use_to_task: HashMap<String, String> = HashMap::new();
    let mut bg_bash_tasks: HashMap<String, (String, ToolCallDetail, BackgroundTaskInfo)> =
        HashMap::new();
    let mut bg_tool_use_to_task: HashMap<String, String> = HashMap::new();
    let mut bg_tool_uses: HashMap<String, BackgroundTaskInfo> = HashMap::new();
    if is_reattached {
        hydrate_reattached_claude_bg_tasks(
            &cfg.persisted_running_bg_tasks,
            &mut tool_cache,
            &mut bg_bash_tasks,
            &mut bg_tool_use_to_task,
            &mut bg_tool_uses,
        );
        if active_turn_id.is_none() {
            if !bg_bash_tasks.is_empty() {
                let wait_tid = format!("bgwait_{}", Uuid::new_v4().simple());
                if cfg.persisted_bg_wait {
                    let _ = evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                            turn_id: wait_tid.clone(),
                            source: claude_bg_waiting_source_label(&bg_bash_tasks),
                        }))
                        .await;
                }
                bg_wait_turn_id = Some(wait_tid);
            } else if cfg.persisted_bg_wait {
                let _ = evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                    .await;
            }
        }
    }
    let mut confirmed_fast_mode: bool = cfg.fast_mode;
    let mut active_fast_mode: bool = cfg.fast_mode;
    let mut pending_fast_mode_reqs: HashMap<String, bool> = HashMap::new();
    let mut current_mode: SessionMode = cfg.mode.clone();
    let mut last_plan_file_path: Option<String> = None;
    let mut last_assistant_text: Option<String> = None;
    let mut seen_prompt_ids = crate::driver::PromptMessageIdDeduper::default();
    let mut uncertain_prompts = crate::driver::UncertainPromptTracker::default();
    let mut pending_attribution_frames =
        crate::driver::PendingAttributionBuffer::for_session_config(&cfg, &shim, is_reattached);
    if is_reattached {
        for u in &cfg.persisted_reattach_state.in_flight_prompts {
            uncertain_prompts.push(u.clone());
        }
    }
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
            if let Ok(control_request_id) = serde_json::from_str::<String>(&p.provider_rpc_id_json)
                && !control_request_id.is_empty()
            {
                let route: Value =
                    serde_json::from_str(&p.provider_routing_json).unwrap_or(Value::Null);
                let tool_use_id = route
                    .get("tool_use_id")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                let original_input = route
                    .get("original_input")
                    .cloned()
                    .unwrap_or_else(|| json!({}));
                let permission_suggestions = route
                    .get("permission_suggestions")
                    .cloned()
                    .unwrap_or_else(|| json!([]));
                let original_plan_markdown = route
                    .get("original_plan_markdown")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                pending_perms.insert(
                    p.request_id.clone(),
                    PendingClaudePerm {
                        control_request_id,
                        tool_use_id,
                        original_input,
                        permission_suggestions,
                        is_question: false,
                        question_texts: Vec::new(),
                        original_plan_markdown,
                        source_shim_seq: p.source_shim_seq,
                    },
                );
                if !pending_perm_order.contains(&p.request_id) {
                    pending_perm_order.push_back(p.request_id.clone());
                }
            }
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
                "Claude persisted attribution journal failed validation at boot (fail-closed)"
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
    let mut suspended_live_turn: Option<SuspendedClaudeLiveTurn> = None;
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
        && active_turn_id.is_none()
        && autonomous_wakeup_turn_id.is_none()
        && pending_perms.is_empty()
    {
        if let Some(already) = reattach_router.pop_ready_at_boot(boot_seq) {
            bg_wait_turn_id = None;
            steer_interrupt_sent_for_turn = false;
            active_turn_id = Some(already.turn_id.clone());
            active_turn_message_ids = already.message_ids;
            hydrate_claude_turn_open_segments(
                &mut active_msg_id,
                &mut streamed_blocks,
                &mut emitted_text_in_turn,
                &mut reattach_guard,
                &mut deferred_open_segments,
                &already.turn_id,
                boot_seq,
                &mut historical_open_segments,
            );
            last_call_prompt_tokens = None;
            root_turn_model = None;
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
            let content_blocks =
                build_claude_content_blocks_async(next_q.prompt, cfg.attachments_dir.clone()).await;
            let user_frame = build_claude_user_frame(&session_id, content_blocks, false);
            if crate::driver::write_prompt_to_shim(
                &shim,
                user_frame.to_string(),
                next_q.message_id.clone(),
                Some(next_q.turn_id.clone()),
            )
            .await
            .is_err()
            {
                emit_prompt_delivery(
                    &evt_tx,
                    &next_q.turn_id,
                    &next_q.message_ids,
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
            bg_wait_turn_id = None;
            steer_interrupt_sent_for_turn = false;
            active_turn_id = Some(next_q.turn_id.clone());
            active_turn_message_ids = next_q.message_ids;
            streamed_blocks.clear();
            emitted_text_in_turn = false;
            last_call_prompt_tokens = None;
            root_turn_model = None;
            emit_turn_activated(&evt_tx, &next_q.turn_id, next_q.message_id).await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Running {
                    turn_id: next_q.turn_id.clone(),
                }))
                .await;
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

    let mut uncertain_wake_deadline = crate::driver::ActorDeadline::new(Duration::from_millis(250));
    let mut failed_settlement_deadline =
        crate::driver::ActorDeadline::new(Duration::from_millis(350));

    loop {
        crate::driver::flush_pending_frame_boundary_if_safe(
            &mut pending_frame_boundary,
            &pending_attribution_frames,
            &failed_control_settlements,
            &cfg.shim_seq_tracker,
            &evt_tx,
        )
        .await;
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
                                current_mode = md.clone();
                            }),
                            "model" if !tv.is_empty() => {
                                emitted_model_known = true;
                                session_model = Some(tv.to_string());
                                None
                            }
                            "fast_mode" => {
                                let en = tv == "true" || tv == "1";
                                active_fast_mode = en;
                                confirmed_fast_mode = en;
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
                && let Some(suspended) = suspended_live_turn.take()
            {
                active_turn_is_historical_recovery = false;
                active_turn_id = Some(suspended.turn_id.clone());
                active_turn_message_ids = suspended.message_ids;
                active_msg_id = suspended.active_msg_id;
                streamed_blocks = suspended.streamed_blocks;
                emitted_text_in_turn = suspended.emitted_text_in_turn;
                last_call_prompt_tokens = suspended.last_call_prompt_tokens;
                root_turn_model = suspended.root_turn_model;
                reattach_guard = suspended.reattach_guard;
                deferred_open_segments = suspended.deferred_open_segments;
                emit_turn_activated(&evt_tx, &suspended.turn_id, None).await;
            }
            if boot_deferred_drain_pending {
                boot_deferred_drain_pending = false;
                if active_turn_id.is_none()
                    && autonomous_wakeup_turn_id.is_none()
                    && pending_perms.is_empty()
                    && !reattach_router.has_pending_turns()
                    && let Some(next_q) = pending_interrupt_replacement
                        .take()
                        .or_else(|| pending_human_steers.pop_front())
                        .or_else(|| queued_prompts.pop_front())
                {
                    let content_blocks = build_claude_content_blocks_async(
                        next_q.prompt,
                        cfg.attachments_dir.clone(),
                    )
                    .await;
                    let user_frame = build_claude_user_frame(&session_id, content_blocks, false);
                    if crate::driver::write_prompt_to_shim(
                        &shim,
                        user_frame.to_string(),
                        next_q.message_id.clone(),
                        Some(next_q.turn_id.clone()),
                    )
                    .await
                    .is_err()
                    {
                        emit_prompt_delivery(
                            &evt_tx,
                            &next_q.turn_id,
                            &next_q.message_ids,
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
                    bg_wait_turn_id = None;
                    steer_interrupt_sent_for_turn = false;
                    active_turn_id = Some(next_q.turn_id.clone());
                    active_turn_message_ids = next_q.message_ids;
                    streamed_blocks.clear();
                    emitted_text_in_turn = false;
                    last_call_prompt_tokens = None;
                    root_turn_model = None;
                    emit_turn_activated(&evt_tx, &next_q.turn_id, next_q.message_id).await;
                    let _ = evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Running {
                            turn_id: next_q.turn_id.clone(),
                        }))
                        .await;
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
            "Claude",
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
        let reattach_retry_at = reattach_control_reconcile.retry_deadline();
        let uncertain_wake_needed = active_turn_id.is_none()
            && autonomous_wakeup_turn_id.is_none()
            && ready_replay_frames.is_empty()
            && uncertain_prompts.has_new_turn()
            && (crate::driver::has_any_queued_prompt(
                &pending_interrupt_replacement,
                &pending_human_steers,
                &queued_prompts,
            ) || !pending_attribution_frames.is_empty());
        let uncertain_wake_at = uncertain_wake_deadline.sync(uncertain_wake_needed);
        let settlement_retry_at =
            failed_settlement_deadline.sync(!failed_control_settlements.is_empty());
        tokio::select! {
            _ = crate::driver::wait_deadline(reattach_retry_at), if reattach_retry_at.is_some() => {}
            _ = crate::driver::wait_deadline(uncertain_wake_at), if uncertain_wake_at.is_some() =>
            {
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
                                bg_wait_turn_id = None;
                                steer_interrupt_sent_for_turn = false;
                                active_turn_id = Some(u.turn_id.clone());
                                active_turn_message_ids = u.message_ids;
                                streamed_blocks.clear();
                                emitted_text_in_turn = false;
                                last_call_prompt_tokens = None;
                                crate::driver::emit_turn_running_dispatched(
                                    &evt_tx,
                                    &u.turn_id,
                                    u.message_id,
                                    &active_turn_message_ids,
                                )
                                .await;
                            }
                            if !crate::driver::drain_pending_attribution_or_fail_closed(
                                "Claude",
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
                        bg_wait_turn_id = None;
                        steer_interrupt_sent_for_turn = false;
                        active_turn_id = Some(u.turn_id.clone());
                        active_turn_message_ids = u.message_ids;
                        streamed_blocks.clear();
                        emitted_text_in_turn = false;
                        last_call_prompt_tokens = None;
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
                            let content_blocks = build_claude_content_blocks_async(
                                next_q.prompt,
                                cfg.attachments_dir.clone(),
                            )
                            .await;
                            let user_frame =
                                build_claude_user_frame(&session_id, content_blocks, false);
                            if let Err(err) = crate::driver::write_prompt_to_shim(
                                &shim,
                                user_frame.to_string(),
                                next_q.message_id.clone(),
                                Some(next_q.turn_id.clone()),
                            )
                            .await
                            {
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &next_q.turn_id,
                                    &next_q.message_ids,
                                    AgentMessageDeliveryStatus::Dropped,
                                    None,
                                )
                                .await;
                                if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                                    break;
                                }
                            } else {
                                bg_wait_turn_id = None;
                                steer_interrupt_sent_for_turn = false;
                                active_turn_id = Some(next_q.turn_id.clone());
                                active_turn_message_ids = next_q.message_ids;
                                streamed_blocks.clear();
                                emitted_text_in_turn = false;
                                last_call_prompt_tokens = None;
                                emit_turn_activated(&evt_tx, &next_q.turn_id, next_q.message_id)
                                    .await;
                                let _ = evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Running {
                                        turn_id: next_q.turn_id.clone(),
                                    }))
                                    .await;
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
                let Some(cmd) = maybe_cmd else {
                    // Daemon disconnected without killing the shim (e.g. hot-restart):
                    // leave the MCP config path intact while the detached shim stays alive.
                    break;
                };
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
                        let has_active_foreground = active_turn_id.is_some();
                        let has_active_wakeup = autonomous_wakeup_turn_id.is_some();
                        let has_pending_gates = !pending_perms.is_empty();
                        // R12-01 / R22-01: Emit `TurnActivated` only when this prompt actually
                        // launches immediately on the peer, and defer `delivery_receipt`
                        // acknowledgement + `seen_prompt_ids.record` for immediate / mid-turn
                        // agent-steer writes until AFTER `write_prompt_to_shim` confirms the
                        // child stdin pipe accepted the bytes.
                        let will_dispatch_immediately = !is_dup
                            && !has_active_foreground
                            && !has_active_wakeup
                            && (!has_pending_gates
                                || matches!(behavior, ActiveTurnBehavior::Interrupt));
                        let will_agent_steer_immediately = !is_dup
                            && (has_active_foreground || has_active_wakeup)
                            && matches!(behavior, ActiveTurnBehavior::Steer)
                            && origin != PromptOrigin::Human
                            && !has_pending_gates;
                        if is_dup {
                            if let Some(ref receipt) = delivery_receipt {
                                receipt.acknowledge_without_activating(message_id.clone());
                            }
                            continue;
                        }
                        if !has_active_foreground
                            && !has_active_wakeup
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
                                    bg_wait_turn_id = None;
                                    steer_interrupt_sent_for_turn = false;
                                    active_turn_id = Some(u.turn_id.clone());
                                    active_turn_message_ids = u.message_ids;
                                    streamed_blocks.clear();
                                    emitted_text_in_turn = false;
                                    last_call_prompt_tokens = None;
                                    root_turn_model = None;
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
                        if !will_dispatch_immediately && !will_agent_steer_immediately {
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
                        user_interrupted = false;
                        if inject_handoff_on_next_prompt {
                            inject_handoff_on_next_prompt = false;
                            if let Some(ctx) = pending_handoff_context.take()
                                && !ctx.trim().is_empty()
                                && !prompt.contains("[Prior Conversation Context in this Workspace]")
                            {
                                prompt = format!("{ctx}\n\n{prompt}");
                            }
                        }
                        if has_active_foreground || has_active_wakeup || has_pending_gates {
                            let blocking_tid_opt = active_turn_id
                                .clone()
                                .or_else(|| autonomous_wakeup_turn_id.clone());
                            match behavior {
                                ActiveTurnBehavior::Queue => {
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &turn_id,
                                        &message_ids,
                                        AgentMessageDeliveryStatus::Queued,
                                        blocking_tid_opt,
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
                                    deny_pending_claude_perms(
                                        &shim,
                                        &mut pending_perms,
                                        &mut pending_perm_order,
                                        true,
                                    )
                                    .await;
                                    if has_active_foreground || has_active_wakeup {
                                        let cid = rpc_registry
                                            .reserve_rpc_id(&mut next_ctrl_id)
                                            .await
                                            .unwrap_or_else(|_| {
                                                let id = next_ctrl_id;
                                                next_ctrl_id = next_ctrl_id.saturating_add(1);
                                                id
                                            });
                                        let rid = format!("ctrl_{cid}");
                                        let req = json!({
                                            "request_id": rid,
                                            "type": "control_request",
                                            "request": {
                                                "subtype": "interrupt",
                                                "cancel_queued": false
                                            }
                                        });
                                        let _ = shim.write_stdin_line(req.to_string()).await;
                                        if let Some(prev_rep) = pending_interrupt_replacement.take()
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
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &turn_id,
                                            &message_ids,
                                            AgentMessageDeliveryStatus::Queued,
                                            blocking_tid_opt,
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
                                    // Orphaned pending permission with no active turn: fall
                                    // through to dispatch the replacement turn directly.
                                }
                                ActiveTurnBehavior::Steer => {
                                    if origin == PromptOrigin::Human {
                                        // Serialize human Claude steers: instead of injecting an
                                        // untracked `"priority":"next"` frame mid-turn (which
                                        // triggers off-by-one `"result"` correlation across rapid
                                        // chained steers), interrupt once and run the steer sequentially
                                        // under its own tracked `active_turn_id` (`BUG-002`).
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &turn_id,
                                            &message_ids,
                                            AgentMessageDeliveryStatus::Queued,
                                            blocking_tid_opt,
                                        )
                                        .await;
                                        pending_human_steers.push_back(QueuedDriverPrompt {
                                            turn_id,
                                            prompt,
                                            message_ids,
                                            message_id,
                                        });
                                        if !has_pending_gates
                                            && (has_active_foreground || has_active_wakeup)
                                            && !steer_interrupt_sent_for_turn
                                        {
                                            steer_interrupt_sent_for_turn = true;
                                            let cid = rpc_registry
                                                .reserve_rpc_id(&mut next_ctrl_id)
                                                .await
                                                .unwrap_or_else(|_| {
                                                    let id = next_ctrl_id;
                                                    next_ctrl_id = next_ctrl_id.saturating_add(1);
                                                    id
                                                });
                                            let rid = format!("ctrl_{cid}");
                                            let req = json!({
                                                "request_id": rid,
                                                "type": "control_request",
                                                "request": {
                                                    "subtype": "interrupt",
                                                    "cancel_queued": false
                                                }
                                            });
                                            let _ = shim.write_stdin_line(req.to_string()).await;
                                        }
                                        continue;
                                    }
                                    if has_pending_gates {
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &turn_id,
                                            &message_ids,
                                            AgentMessageDeliveryStatus::Queued,
                                            blocking_tid_opt,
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
                                    let blocking_tid = active_turn_id
                                        .as_deref()
                                        .unwrap_or(turn_id.as_str());
                                    let content_blocks = build_claude_content_blocks_async(
                                        prompt.clone(),
                                        cfg.attachments_dir.clone(),
                                    )
                                    .await;
                                    let user_frame = build_claude_user_frame(
                                        &session_id,
                                        content_blocks,
                                        true,
                                    );
                                    if let Err(err) = crate::driver::write_prompt_to_shim(
                                        &shim,
                                        user_frame.to_string(),
                                        message_id.clone(),
                                        Some(blocking_tid.to_string()),
                                    )
                                    .await
                                    {
                                        if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_))
                                        {
                                            uncertain_prompts.record(
                                                crate::driver::UncertainPromptDispatch {
                                                    turn_id: blocking_tid.to_string(),
                                                    message_id: message_id.clone(),
                                                    prompt: String::new(),
                                                    message_ids: message_ids.clone(),
                                                    rpc_key: None,
                                                    rpc_u64: None,
                                                    is_mid_turn_inject: true,
                                                    codex_next_had_plan_collab: false,
                                                },
                                            );
                                        }
                                        if let Some(ref receipt) = delivery_receipt {
                                            crate::driver::reject_prompt_receipt_for_shim_err(
                                                receipt, &err,
                                            );
                                        }
                                        if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                                            emit_prompt_delivery(
                                                &evt_tx,
                                                blocking_tid,
                                                &message_ids,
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
                                            let active_ids =
                                                std::mem::take(&mut active_turn_message_ids);
                                            emit_prompt_delivery(
                                                &evt_tx,
                                                blocking_tid,
                                                &active_ids,
                                                AgentMessageDeliveryStatus::Dropped,
                                                None,
                                            )
                                            .await;
                                            break;
                                        }
                                        continue;
                                    }
                                    seen_prompt_ids.record(message_id.as_deref());
                                    if let Some(ref receipt) = delivery_receipt {
                                        receipt.acknowledge_without_activating(message_id.clone());
                                    }
                                    active_turn_message_ids.extend(message_ids.iter().cloned());
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        blocking_tid,
                                        &message_ids,
                                        AgentMessageDeliveryStatus::Dispatched,
                                        None,
                                    )
                                    .await;
                                    continue;
                                }
                            }
                        }

                        if forked_natively && !emitted_session_init {
                            pending_fork_first_prompt = Some(QueuedDriverPrompt {
                                turn_id: turn_id.clone(),
                                prompt: prompt.clone(),
                                message_ids: message_ids.clone(),
                                message_id: message_id.clone(),
                            });
                        }

                        let content_blocks = build_claude_content_blocks_async(
                            prompt,
                            cfg.attachments_dir.clone(),
                        )
                        .await;
                        let user_frame =
                            build_claude_user_frame(&session_id, content_blocks, false);
                        if let Err(err) = crate::driver::write_prompt_to_shim(
                            &shim,
                            user_frame.to_string(),
                            message_id.clone(),
                            Some(turn_id.clone()),
                        )
                        .await
                        {
                            if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                                uncertain_prompts.record(crate::driver::UncertainPromptDispatch {
                                    turn_id: turn_id.clone(),
                                    message_id: message_id.clone(),
                                    prompt: String::new(),
                                    message_ids: message_ids.clone(),
                                    rpc_key: None,
                                    rpc_u64: None,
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
                                    &message_ids,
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
                        bg_wait_turn_id = None;
                        steer_interrupt_sent_for_turn = false;
                        active_turn_id = Some(turn_id.clone());
                        active_turn_message_ids = message_ids;
                        streamed_blocks.clear();
                        emitted_text_in_turn = false;
                        last_call_prompt_tokens = None;
                        root_turn_model = None;
                        if let Some(ref receipt) = delivery_receipt {
                            receipt
                                .acknowledge_on(message_id, &evt_tx, &turn_id)
                                .await;
                        }
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Running {
                                turn_id: turn_id.clone(),
                            }))
                            .await;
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
                        emit_dropped_queued_prompts(
                            &evt_tx,
                            pending_interrupt_replacement.take(),
                            &mut queued_prompts,
                        )
                        .await;
                        deny_pending_claude_perms(
                            &shim,
                            &mut pending_perms,
                            &mut pending_perm_order,
                            true,
                        )
                        .await;
                        let cid = rpc_registry
                            .reserve_rpc_id(&mut next_ctrl_id)
                            .await
                            .unwrap_or_else(|_| {
                                let id = next_ctrl_id;
                                next_ctrl_id = next_ctrl_id.saturating_add(1);
                                id
                            });
                        let rid = format!("ctrl_{cid}");
                        let req = json!({
                            "request_id": rid,
                            "type": "control_request",
                            "request": {
                                "subtype": "interrupt",
                                "cancel_queued": true
                            }
                        });
                        let _ = shim.write_stdin_line(req.to_string()).await;
                        if active_turn_id.is_none()
                            && autonomous_wakeup_turn_id.is_none()
                            && bg_wait_turn_id.take().is_some()
                        {
                            let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                .await;
                        }
                    }
                    DriverCommand::InterruptAndDrainQueue => {
                        user_interrupted = false;
                        deny_pending_claude_perms(
                            &shim,
                            &mut pending_perms,
                            &mut pending_perm_order,
                            true,
                        )
                        .await;
                        if active_turn_id.is_some() || autonomous_wakeup_turn_id.is_some() {
                            let cid = rpc_registry
                                .reserve_rpc_id(&mut next_ctrl_id)
                                .await
                                .unwrap_or_else(|_| {
                                    let id = next_ctrl_id;
                                    next_ctrl_id = next_ctrl_id.saturating_add(1);
                                    id
                                });
                            let rid = format!("ctrl_{cid}");
                            let req = json!({
                                "request_id": rid,
                                "type": "control_request",
                                "request": {
                                    "subtype": "interrupt",
                                    "cancel_queued": false
                                }
                            });
                            let _ = shim.write_stdin_line(req.to_string()).await;
                        } else if let Some(next_q) = pending_interrupt_replacement
                            .take()
                            .or_else(|| pending_human_steers.pop_front())
                            .or_else(|| queued_prompts.pop_front())
                        {
                            let content_blocks = build_claude_content_blocks_async(
                                next_q.prompt,
                                cfg.attachments_dir.clone(),
                            )
                            .await;
                            let user_frame =
                                build_claude_user_frame(&session_id, content_blocks, false);
                            if crate::driver::write_prompt_to_shim(
                                &shim,
                                user_frame.to_string(),
                                next_q.message_id.clone(),
                                Some(next_q.turn_id.clone()),
                            )
                            .await
                            .is_err()
                            {
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &next_q.turn_id,
                                    &next_q.message_ids,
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
                            bg_wait_turn_id = None;
                            steer_interrupt_sent_for_turn = false;
                            active_turn_id = Some(next_q.turn_id.clone());
                            active_turn_message_ids = next_q.message_ids;
                            streamed_blocks.clear();
                            emitted_text_in_turn = false;
                            last_call_prompt_tokens = None;
                            root_turn_model = None;
                            emit_turn_activated(&evt_tx, &next_q.turn_id, next_q.message_id).await;
                            let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Running {
                                    turn_id: next_q.turn_id.clone(),
                                }))
                                .await;
                            emit_prompt_delivery(
                                &evt_tx,
                                &next_q.turn_id,
                                &active_turn_message_ids,
                                AgentMessageDeliveryStatus::Dispatched,
                                None,
                            )
                            .await;
                        } else if bg_wait_turn_id.take().is_some() {
                            let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                .await;
                        }
                    }
                    DriverCommand::SetMode { mode, ack } => {
                        if !ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
                            continue;
                        }
                        start_claude_runtime_settings(
                            &shim,
                            &evt_tx,
                            &mut next_ctrl_id,
                            &mut rpc_registry,
                            &mut current_mode,
                            &mut emitted_model_known,
                            &mut active_fast_mode,
                            &mut pending_fast_mode_reqs,
                            &mut pending_control_batches,
                            Some(mode),
                            None,
                            None,
                            None,
                            ack,
                        )
                        .await;
                    }
                    DriverCommand::SetConfig {
                        model,
                        effort,
                        fast_mode,
                        ack,
                    } => {
                        if !ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
                            continue;
                        }
                        start_claude_runtime_settings(
                            &shim,
                            &evt_tx,
                            &mut next_ctrl_id,
                            &mut rpc_registry,
                            &mut current_mode,
                            &mut emitted_model_known,
                            &mut active_fast_mode,
                            &mut pending_fast_mode_reqs,
                            &mut pending_control_batches,
                            None,
                            model,
                            effort,
                            fast_mode,
                            ack,
                        )
                        .await;
                    }
                    DriverCommand::UpdateSettings {
                        mode,
                        model,
                        effort,
                        fast_mode,
                        ack,
                    } => {
                        if !ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
                            continue;
                        }
                        start_claude_runtime_settings(
                            &shim,
                            &evt_tx,
                            &mut next_ctrl_id,
                            &mut rpc_registry,
                            &mut current_mode,
                            &mut emitted_model_known,
                            &mut active_fast_mode,
                            &mut pending_fast_mode_reqs,
                            &mut pending_control_batches,
                            mode,
                            model,
                            effort,
                            fast_mode,
                            ack,
                        )
                        .await;
                    }
                    DriverCommand::ResolvePermission {
                        request_id,
                        decision,
                        delivery_receipt,
                    } => {
                        if let Some(p) = pending_perms.remove(&request_id) {
                            let resp = if decision == "allow" || decision == "allow_always" {
                                let (updated_perms, classification) = if decision == "allow_always" {
                                    (p.permission_suggestions.clone(), "user_permanent")
                                } else {
                                    (json!([]), "user_temporary")
                                };
                                json!({
                                    "type": "control_response",
                                    "response": {
                                        "subtype": "success",
                                        "request_id": &p.control_request_id,
                                        "response": {
                                            "behavior": "allow",
                                            "updatedInput": &p.original_input,
                                            "updatedPermissions": updated_perms,
                                            "toolUseID": &p.tool_use_id,
                                            "decisionClassification": classification
                                        }
                                    }
                                })
                            } else {
                                json!({
                                    "type": "control_response",
                                    "response": {
                                        "subtype": "success",
                                        "request_id": &p.control_request_id,
                                        "response": {
                                            "behavior": "deny",
                                            "message": "User denied permission from Orbit",
                                            "interrupt": false,
                                            "toolUseID": &p.tool_use_id,
                                            "decisionClassification": "user_reject"
                                        }
                                    }
                                })
                            };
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
                                pending_perms.insert(request_id.clone(), p);
                                if let Some(receipt) = delivery_receipt {
                                    receipt.confirm_err(format!(
                                        "failed to write Claude permission response to child stdin: {err}"
                                    ));
                                }
                            } else {
                                let rpc_id_json = serde_json::to_string(&p.control_request_id)
                                    .unwrap_or_else(|_| "null".to_string());
                                resolved_perms.record(
                                    rpc_id_json,
                                    p.source_shim_seq,
                                    request_id.clone(),
                                );
                                if let Some(receipt) = delivery_receipt {
                                    receipt.confirm_ok();
                                }
                                emit_claude_post_perm_status(
                                    &pending_perms,
                                    &mut pending_perm_order,
                                    &active_turn_id,
                                    &autonomous_wakeup_turn_id,
                                    &evt_tx,
                                )
                                .await;
                            }
                        } else if let Some(receipt) = delivery_receipt {
                            receipt.confirm_err(format!(
                                "permission request `{request_id}` not found in attached Claude driver"
                            ));
                        }
                    }
                    DriverCommand::ResolvePlanApproval {
                        request_id,
                        action,
                        edited_plan_markdown,
                        feedback,
                        target_mode,
                        delivery_receipt,
                    } => {
                        if matches!(action, orbit_protocol::PlanApprovalAction::ApproveAndBuild) {
                            let cid = rpc_registry
                                .reserve_rpc_id(&mut next_ctrl_id)
                                .await
                                .unwrap_or_else(|_| {
                                    let id = next_ctrl_id;
                                    next_ctrl_id = next_ctrl_id.saturating_add(1);
                                    id
                                });
                            let mode_rid = format!("ctrl_{cid}");
                            let mode_req = json!({
                                "request_id": mode_rid,
                                "type": "control_request",
                                "request": {
                                    "subtype": "set_permission_mode",
                                    "mode": claude_mode_flag(&target_mode)
                                }
                            });
                            if shim.write_stdin_line(mode_req.to_string()).await.is_err() {
                                if let Some(r) = delivery_receipt {
                                    r.confirm_err(
                                        "Claude shim stdin closed while sending plan-approval set_permission_mode",
                                    );
                                }
                                continue;
                            }
                            // Wait for Claude's native `control_response` acknowledging
                            // `set_permission_mode` before releasing the ExitPlanMode gate or
                            // committing `current_mode`.
                            let deferred_perm = pending_perms.remove(&request_id).map(|p| {
                                pending_perm_order.retain(|id| id != &request_id);
                                let resp =
                                    crate::plan_approval::build_claude_plan_control_response(
                                        &p.control_request_id,
                                        &p.tool_use_id,
                                        &p.original_input,
                                        &p.original_plan_markdown,
                                        claude_mode_flag(&target_mode),
                                        action,
                                        edited_plan_markdown.as_deref(),
                                        feedback.as_deref(),
                                    );
                                (p, resp)
                            });
                            pending_plan_mode_switches.insert(
                                mode_rid,
                                PendingClaudePlanModeSwitch {
                                    request_id,
                                    target_mode,
                                    previous_mode: current_mode.clone(),
                                    deferred_perm,
                                    delivery_receipt,
                                },
                            );
                            continue;
                        }

                        if let Some(p) = pending_perms.get(&request_id) {
                            let resp = crate::plan_approval::build_claude_plan_control_response(
                                &p.control_request_id,
                                &p.tool_use_id,
                                &p.original_input,
                                &p.original_plan_markdown,
                                claude_mode_flag(&target_mode),
                                action,
                                edited_plan_markdown.as_deref(),
                                feedback.as_deref(),
                            );
                            if shim.write_stdin_line(resp.to_string()).await.is_err() {
                                if let Some(r) = delivery_receipt {
                                    r.confirm_err(
                                        "Claude shim stdin closed while sending plan approval",
                                    );
                                }
                                continue;
                            }
                            pending_perms.remove(&request_id);
                            pending_perm_order.retain(|id| id != &request_id);
                            if let Some(r) = delivery_receipt {
                                r.confirm_ok();
                            }
                            emit_claude_post_perm_status(
                                &pending_perms,
                                &mut pending_perm_order,
                                &active_turn_id,
                                &autonomous_wakeup_turn_id,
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
                            let mut answers_obj = serde_json::Map::new();
                            for (idx, q_text) in p.question_texts.iter().enumerate() {
                                let ans_str = answers
                                    .get(idx)
                                    .map(|v| v.join(", "))
                                    .unwrap_or_default();
                                answers_obj.insert(q_text.clone(), Value::String(ans_str));
                            }
                            let mut updated = p.original_input.clone();
                            if let Some(obj) = updated.as_object_mut() {
                                obj.insert("answers".into(), Value::Object(answers_obj));
                            }
                            let resp = json!({
                                "type": "control_response",
                                "response": {
                                    "subtype": "success",
                                    "request_id": p.control_request_id,
                                    "response": {
                                        "behavior": "allow",
                                        "updatedInput": updated,
                                        "toolUseID": p.tool_use_id
                                    }
                                }
                            });
                            let _ = shim.write_stdin_line(resp.to_string()).await;
                            emit_claude_post_perm_status(
                                &pending_perms,
                                &mut pending_perm_order,
                                &active_turn_id,
                                &autonomous_wakeup_turn_id,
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
                                    let target_tid = active_turn_id
                                        .clone()
                                        .or_else(|| autonomous_wakeup_turn_id.clone())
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
                                    bg_wait_turn_id = None;
                                    steer_interrupt_sent_for_turn = false;
                                    active_turn_id = Some(u.turn_id.clone());
                                    active_turn_message_ids = u.message_ids;
                                    streamed_blocks.clear();
                                    emitted_text_in_turn = false;
                                    last_call_prompt_tokens = None;
                                    root_turn_model = None;
                                    crate::driver::emit_turn_running_dispatched(
                                        &evt_tx,
                                        &u.turn_id,
                                        u.message_id,
                                        &active_turn_message_ids,
                                    )
                                    .await;
                                }
                                if !crate::driver::drain_pending_attribution_or_fail_closed(
                                    "Claude",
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
                                    "Claude",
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
                    "Claude",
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
                                    bg_wait_turn_id = None;
                                    steer_interrupt_sent_for_turn = false;
                                    active_turn_id = Some(u.turn_id.clone());
                                    active_turn_message_ids = u.message_ids;
                                    streamed_blocks.clear();
                                    emitted_text_in_turn = false;
                                    last_call_prompt_tokens = None;
                                    root_turn_model = None;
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
                    crate::driver::drop_all_pending_and_active_prompts(
                        &evt_tx,
                        active_turn_id.as_deref(),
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
                                    "Claude",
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
                                bg_wait_turn_id = None;
                                steer_interrupt_sent_for_turn = false;
                                active_turn_id = Some(u.turn_id.clone());
                                active_turn_message_ids = u.message_ids;
                                streamed_blocks.clear();
                                emitted_text_in_turn = false;
                                last_call_prompt_tokens = None;
                                crate::driver::emit_turn_running_dispatched(
                                    &evt_tx,
                                    &u.turn_id,
                                    u.message_id,
                                    &active_turn_message_ids,
                                )
                                .await;
                            }
                            if !crate::driver::drain_pending_attribution_or_fail_closed(
                                "Claude",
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
                        if active_turn_id.is_none()
                            && autonomous_wakeup_turn_id.is_none()
                            && uncertain_prompts.has_new_turn()
                            && let Some(ref val_pre) = parsed_pre
                        {
                            let ev_pre = val_pre
                                .get("type")
                                .and_then(|v| v.as_str())
                                .unwrap_or("");
                            let is_root = val_pre
                                .get("parent_tool_use_id")
                                .is_none_or(Value::is_null);
                            let needs_frame_attr = matches!(ev_pre, "result")
                                || (is_root && matches!(ev_pre, "stream_event" | "assistant"));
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
                                                "Claude PendingAttributionBuffer spill failed (fail-closed)"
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
                                        bg_wait_turn_id = None;
                                        steer_interrupt_sent_for_turn = false;
                                        active_turn_id = Some(u.turn_id.clone());
                                        active_turn_message_ids = u.message_ids;
                                        streamed_blocks.clear();
                                        emitted_text_in_turn = false;
                                        last_call_prompt_tokens = None;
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
                            .take_turn_for_frame(pending_frame_boundary, active_turn_id.as_deref())
                        {
                            let already = switched.prompt;
                            if switched.historical_recovery {
                                if !active_turn_is_historical_recovery
                                    && let Some(live_tid) = active_turn_id.take()
                                {
                                    suspended_live_turn = Some(SuspendedClaudeLiveTurn {
                                        turn_id: live_tid,
                                        message_ids: std::mem::take(&mut active_turn_message_ids),
                                        active_msg_id: active_msg_id.clone(),
                                        streamed_blocks: std::mem::take(&mut streamed_blocks),
                                        emitted_text_in_turn,
                                        last_call_prompt_tokens: last_call_prompt_tokens.take(),
                                        root_turn_model: root_turn_model.take(),
                                        reattach_guard: std::mem::take(&mut reattach_guard),
                                        deferred_open_segments: std::mem::take(
                                            &mut deferred_open_segments,
                                        ),
                                    });
                                }
                                bg_wait_turn_id = None;
                                steer_interrupt_sent_for_turn = false;
                                active_turn_is_historical_recovery = true;
                                active_turn_id = Some(already.turn_id.clone());
                                active_turn_message_ids = already.message_ids;
                                hydrate_claude_turn_open_segments(
                                    &mut active_msg_id,
                                    &mut streamed_blocks,
                                    &mut emitted_text_in_turn,
                                    &mut reattach_guard,
                                    &mut deferred_open_segments,
                                    &already.turn_id,
                                    boot_seq,
                                    &mut historical_open_segments,
                                );
                                last_call_prompt_tokens = None;
                                root_turn_model = None;
                                emit_turn_activated(&evt_tx, &already.turn_id, already.message_id)
                                    .await;
                            } else {
                                bg_wait_turn_id = None;
                                steer_interrupt_sent_for_turn = false;
                                active_turn_is_historical_recovery = false;
                                if suspended_live_turn
                                    .as_ref()
                                    .is_some_and(|s| s.turn_id == already.turn_id)
                                    && let Some(suspended) = suspended_live_turn.take()
                                {
                                    active_turn_id = Some(suspended.turn_id);
                                    active_turn_message_ids = if !suspended.message_ids.is_empty() {
                                        suspended.message_ids
                                    } else {
                                        already.message_ids
                                    };
                                    active_msg_id = suspended.active_msg_id;
                                    streamed_blocks = suspended.streamed_blocks;
                                    emitted_text_in_turn = suspended.emitted_text_in_turn;
                                    last_call_prompt_tokens = suspended.last_call_prompt_tokens;
                                    root_turn_model = suspended.root_turn_model;
                                    reattach_guard = suspended.reattach_guard;
                                    deferred_open_segments = suspended.deferred_open_segments;
                                } else {
                                    active_turn_id = Some(already.turn_id.clone());
                                    active_turn_message_ids = already.message_ids;
                                    hydrate_claude_turn_open_segments(
                                        &mut active_msg_id,
                                        &mut streamed_blocks,
                                        &mut emitted_text_in_turn,
                                        &mut reattach_guard,
                                        &mut deferred_open_segments,
                                        &already.turn_id,
                                        boot_seq,
                                        &mut historical_open_segments,
                                    );
                                    last_call_prompt_tokens = None;
                                    root_turn_model = None;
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
                        let Some(frame_type) = val.get("type").and_then(|v| v.as_str()) else {
                            continue;
                        };
                        match frame_type {
                            "system" => {
                                let subtype = val.get("subtype").and_then(|v| v.as_str()).unwrap_or("");
                                match subtype {
                                    "init" => {
                                        if let Some(sid) = val.get("session_id").and_then(|v| v.as_str())
                                            && !sid.is_empty()
                                        {
                                            if forked_natively
                                                && cfg.fork_from_session_id.as_deref() == Some(sid)
                                            {
                                                tracing::warn!(
                                                    agent_id = %cfg.agent_id,
                                                    parent_session_id = %sid,
                                                    "Claude --fork-session returned parent session_id; killing shim to protect parent session"
                                                );
                                                let _ = shim.kill().await;
                                                if cfg.native_fork_only {
                                                    break;
                                                }
                                                let fresh_id = Uuid::new_v4().to_string();
                                                match spawn_claude_shim_and_init(
                                                    &cfg,
                                                    ClaudeSessionStartMode::Fresh(&fresh_id),
                                                )
                                                .await
                                                {
                                                    Ok((fresh_shim, fast_notice)) => {
                                                        shim = fresh_shim;
                                                        forked_natively = false;
                                                        session_id = fresh_id;
                                                        emitted_session_init = true;
                                                        session_model = cfg
                                                            .model
                                                            .as_deref()
                                                            .map(str::trim)
                                                            .filter(|s| !s.is_empty())
                                                            .map(ToOwned::to_owned);
                                                        inject_handoff_on_next_prompt = true;
                                                        let _ = evt_tx
                                                            .send(DriverEvent::SessionInitialized {
                                                                persistence_ref: session_id.clone(),
                                                                model: cfg.model.clone(),
                                                            })
                                                            .await;
                                                        if let Some(notice) = fast_notice {
                                                            let _ = evt_tx
                                                                .send(DriverEvent::Notice {
                                                                    level: "info".into(),
                                                                    message: notice,
                                                                })
                                                                .await;
                                                        }
                                                        let _ = evt_tx
                                                            .send(DriverEvent::Notice {
                                                                level: "info".into(),
                                                                message: "Native Claude session fork returned parent session ID; started a fresh session with conversation context restored.".into(),
                                                            })
                                                            .await;
                                                        if let Some(orig_q) =
                                                            pending_fork_first_prompt.take()
                                                        {
                                                            inject_handoff_on_next_prompt = false;
                                                            let wire_prompt = if let Some(ctx) =
                                                                pending_handoff_context.take()
                                                                && !ctx.trim().is_empty()
                                                                && !orig_q.prompt.contains(
                                                                    "[Prior Conversation Context in this Workspace]",
                                                                )
                                                            {
                                                                format!("{ctx}\n\n{}", orig_q.prompt)
                                                            } else {
                                                                orig_q.prompt
                                                            };
                                                            let blocks = build_claude_content_blocks_async(
                                                                wire_prompt,
                                                                cfg.attachments_dir.clone(),
                                                            )
                                                            .await;
                                                            let frame = build_claude_user_frame(
                                                                &session_id,
                                                                blocks,
                                                                false,
                                                            );
                                                            if shim
                                                                .write_stdin_line(frame.to_string())
                                                                .await
                                                                .is_err()
                                                            {
                                                                let dropped = std::mem::take(
                                                                    &mut active_turn_message_ids,
                                                                );
                                                                emit_prompt_delivery(
                                                                    &evt_tx,
                                                                    &orig_q.turn_id,
                                                                    &dropped,
                                                                    AgentMessageDeliveryStatus::Dropped,
                                                                    None,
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
                                                        }
                                                    }
                                                    Err(e) => {
                                                        let _ = evt_tx
                                                            .send(DriverEvent::StatusChanged(
                                                                AgentStatus::Error {
                                                                    message: format!(
                                                                        "Claude native fork returned parent session ID; fresh session fallback failed: {e}"
                                                                    ),
                                                                    recoverable: true,
                                                                },
                                                            ))
                                                            .await;
                                                        break;
                                                    }
                                                }
                                            } else if !emitted_session_init
                                                || sid != session_id
                                                || !emitted_model_known
                                            {
                                                let model = val
                                                    .get("model")
                                                    .and_then(|v| v.as_str())
                                                    .map(str::trim)
                                                    .filter(|s| !s.is_empty())
                                                    .map(ToOwned::to_owned);
                                                if !emitted_session_init
                                                    || sid != session_id
                                                    || model.is_some()
                                                {
                                                    session_id = sid.to_string();
                                                    emitted_session_init = true;
                                                    pending_fork_first_prompt = None;
                                                    if let Some(ref m) = model {
                                                        emitted_model_known = true;
                                                        session_model = Some(m.clone());
                                                    }
                                                    let _ = evt_tx
                                                        .send(DriverEvent::SessionInitialized {
                                                            persistence_ref: session_id.clone(),
                                                            model,
                                                        })
                                                        .await;
                                                }
                                            }
                                        }
                                    }
                                    "task_started" => {
                                        let task_type = val.get("task_type").and_then(|v| v.as_str()).unwrap_or("local_agent");
                                        let skip_transcript = val.get("skip_transcript").and_then(|v| v.as_bool()).unwrap_or(false);
                                        if let Some(bg_kind) = classify_claude_background_task_type(task_type) {
                                            let task_id = val
                                                .get("task_id")
                                                .or_else(|| val.get("tool_use_id"))
                                                .and_then(|v| v.as_str())
                                                .unwrap_or("")
                                                .to_string();
                                            if !task_id.is_empty() {
                                                let call_id = val
                                                    .get("tool_use_id")
                                                    .and_then(|v| v.as_str())
                                                    .filter(|s| !s.trim().is_empty())
                                                    .map(ToOwned::to_owned)
                                                    .unwrap_or_else(|| format!("claude_bg_{task_id}"));
                                                let desc = val
                                                    .get("description")
                                                    .or_else(|| val.get("summary"))
                                                    .and_then(|v| v.as_str())
                                                    .map(str::trim)
                                                    .filter(|s| !s.is_empty())
                                                    .map(ToOwned::to_owned);
                                                let log_path = val
                                                    .get("output_file")
                                                    .and_then(|v| v.as_str())
                                                    .map(str::trim)
                                                    .filter(|s| !s.is_empty())
                                                    .map(ToOwned::to_owned);
                                                let bg_info = BackgroundTaskInfo {
                                                    task_id: Some(task_id.clone()),
                                                    label: desc.clone(),
                                                    log_path,
                                                };
                                                let detail = tool_cache
                                                    .get(&call_id)
                                                    .cloned()
                                                    .unwrap_or_else(|| match bg_kind {
                                                        ClaudeBgTaskKind::Shell => ToolCallDetail::Shell {
                                                            command: desc
                                                                .clone()
                                                                .unwrap_or_else(|| "Background command".into()),
                                                            cwd: None,
                                                            exit_code: None,
                                                            output_preview: None,
                                                        },
                                                        ClaudeBgTaskKind::Timer => ToolCallDetail::Generic {
                                                            tool_name: "schedule".to_string(),
                                                            arguments_json: serde_json::json!({
                                                                "task_type": task_type,
                                                                "description": desc,
                                                            })
                                                            .to_string(),
                                                        },
                                                    });
                                                tool_cache.insert(call_id.clone(), detail.clone());
                                                bg_tool_use_to_task.insert(call_id.clone(), task_id.clone());
                                                bg_tool_uses.insert(call_id.clone(), bg_info.clone());
                                                bg_bash_tasks.insert(
                                                    task_id,
                                                    (call_id.clone(), detail.clone(), bg_info.clone()),
                                                );
                                                let _ = evt_tx
                                                    .send(DriverEvent::ToolCall {
                                                        call_id,
                                                        status: ToolCallStatus::Running,
                                                        detail,
                                                        background_task: Some(bg_info),
                                                    })
                                                    .await;
                                            }
                                        } else if !skip_transcript {
                                            let task_id = val
                                                .get("task_id")
                                                .or_else(|| val.get("tool_use_id"))
                                                .and_then(|v| v.as_str())
                                                .unwrap_or("")
                                                .to_string();
                                            if !task_id.is_empty() {
                                                if let Some(tuid) = val.get("tool_use_id").and_then(|v| v.as_str()) {
                                                    tool_use_to_task.insert(tuid.to_string(), task_id.clone());
                                                }
                                                let title = val
                                                    .get("description")
                                                    .or_else(|| val.get("summary"))
                                                    .and_then(|v| v.as_str())
                                                    .filter(|s| !s.trim().is_empty())
                                                    .unwrap_or(if task_type == "local_workflow" { "Workflow" } else { "Subagent" })
                                                    .to_string();
                                                let parent_sub = val
                                                    .get("parent_tool_use_id")
                                                    .and_then(|v| v.as_str())
                                                    .and_then(|p| tool_use_to_task.get(p).cloned());
                                                let model = val
                                                    .get("model")
                                                    .and_then(|v| v.as_str())
                                                    .map(str::trim)
                                                    .filter(|s| !s.is_empty())
                                                    .map(ToOwned::to_owned);
                                                let now = Utc::now();
                                                let desc = ProviderSubagentDescriptor {
                                                    subagent_id: task_id.clone(),
                                                    parent_agent_id: cfg.agent_id.clone(),
                                                    parent_subagent_id: parent_sub,
                                                    title,
                                                    subtitle: None,
                                                    model,
                                                    status: ProviderSubagentStatus::Running,
                                                    created_at: now,
                                                    updated_at: now,
                                                };
                                                declared_tasks.insert(task_id, desc.clone());
                                                prune_completed_declared_tasks(
                                                    &mut declared_tasks,
                                                    &mut tool_use_to_task,
                                                    MAX_DECLARED_CLAUDE_TASKS,
                                                );
                                                let _ = evt_tx.send(DriverEvent::ProviderSubagentUpsert(desc)).await;
                                            }
                                        }
                                    }
                                    "task_updated" | "task_progress" => {
                                        let lookup_id = val
                                            .get("task_id")
                                            .and_then(|v| v.as_str())
                                            .map(ToOwned::to_owned)
                                            .or_else(|| {
                                                val.get("tool_use_id")
                                                    .and_then(|v| v.as_str())
                                                    .and_then(|id| tool_use_to_task.get(id).cloned())
                                            });
                                        if let Some(tid) = lookup_id
                                            && let Some(desc) = declared_tasks.get_mut(&tid)
                                        {
                                            if let Some(title) = val
                                                .pointer("/patch/description")
                                                .or_else(|| val.get("description"))
                                                .and_then(|v| v.as_str())
                                                .filter(|s| !s.trim().is_empty())
                                            {
                                                desc.title = title.to_string();
                                            }
                                            if let Some(model) = val
                                                .pointer("/patch/model")
                                                .or_else(|| val.get("model"))
                                                .and_then(|v| v.as_str())
                                                .map(str::trim)
                                                .filter(|s| !s.is_empty())
                                            {
                                                desc.model = Some(model.to_string());
                                            }
                                            desc.updated_at = Utc::now();
                                            let _ = evt_tx
                                                .send(DriverEvent::ProviderSubagentUpsert(desc.clone()))
                                                .await;
                                        }
                                    }
                                    "task_notification" => {
                                        handle_claude_task_notification(
                                            &cfg.agent_id,
                                            is_reattached,
                                            &val,
                                            &mut bg_bash_tasks,
                                            &mut bg_tool_use_to_task,
                                            &mut bg_tool_uses,
                                            &mut tool_cache,
                                            &mut declared_tasks,
                                            &mut tool_use_to_task,
                                            &evt_tx,
                                        )
                                        .await;
                                        if active_turn_id.is_none()
                                            && autonomous_wakeup_turn_id.is_none()
                                            && bg_wait_turn_id.is_some()
                                        {
                                            if bg_bash_tasks.is_empty() {
                                                bg_wait_turn_id = None;
                                                let _ = evt_tx
                                                    .send(DriverEvent::StatusChanged(
                                                        AgentStatus::Idle,
                                                    ))
                                                    .await;
                                            } else if let Some(ref wait_tid) = bg_wait_turn_id {
                                                let _ = evt_tx
                                                    .send(DriverEvent::StatusChanged(
                                                        AgentStatus::AutonomousWakeup {
                                                            turn_id: wait_tid.clone(),
                                                            source: claude_bg_waiting_source_label(
                                                                &bg_bash_tasks,
                                                            ),
                                                        },
                                                    ))
                                                    .await;
                                            }
                                        }
                                    }
                                    "status" => {
                                        if val.get("status").and_then(|v| v.as_str())
                                            == Some("compacting")
                                        {
                                            let _ = evt_tx
                                                .send(DriverEvent::Notice {
                                                    level: "compaction_live".into(),
                                                    message: "Compacting context…".into(),
                                                })
                                                .await;
                                        }
                                    }
                                    "compact_boundary" => {
                                        let meta = val.get("compact_metadata");
                                        let is_auto = meta
                                            .and_then(|m| m.get("trigger"))
                                            .and_then(|v| v.as_str())
                                            .is_some_and(|s| s.eq_ignore_ascii_case("auto"));
                                        let pre_tokens = meta
                                            .and_then(|m| m.get("pre_tokens"))
                                            .and_then(|v| v.as_u64())
                                            .filter(|&n| n > 0);
                                        let base = if is_auto {
                                            "Context compacted automatically"
                                        } else {
                                            "Context compacted"
                                        };
                                        let message = match pre_tokens {
                                            Some(n) if n >= 1_000_000 => {
                                                format!("{base} (from {:.1}M tokens)", n as f64 / 1_000_000.0)
                                            }
                                            Some(n) if n >= 1_000 => {
                                                format!("{base} (from {}k tokens)", (n + 500) / 1_000)
                                            }
                                            Some(n) => format!("{base} (from {n} tokens)"),
                                            None => base.to_string(),
                                        };
                                        let _ = evt_tx
                                            .send(DriverEvent::Notice {
                                                level: "compaction".into(),
                                                message,
                                            })
                                            .await;
                                        last_call_prompt_tokens = None;
                                        let _ = evt_tx
                                            .send(DriverEvent::ContextTelemetry {
                                                prompt_tokens: 0,
                                                context_window_tokens: None,
                                            })
                                            .await;
                                    }
                                    _ => {}
                                }
                            }
                            "stream_event" => {
                                // Only stream foreground root events on main timeline
                                if val.get("parent_tool_use_id").is_some_and(|v| !v.is_null()) {
                                    continue;
                                }
                                if active_turn_id.is_none() && autonomous_wakeup_turn_id.is_none() {
                                    let wake_tid =
                                        format!("wakeup_{}", Uuid::new_v4().simple());
                                    bg_wait_turn_id = None;
                                    autonomous_wakeup_turn_id = Some(wake_tid.clone());
                                    streamed_blocks.clear();
                                    emitted_text_in_turn = false;
                                    last_call_prompt_tokens = None;
                                    root_turn_model = None;
                                    let _ = evt_tx
                                        .send(DriverEvent::StatusChanged(
                                            AgentStatus::AutonomousWakeup {
                                                turn_id: wake_tid,
                                                source: "background_task".into(),
                                            },
                                        ))
                                        .await;
                                }
                                let Some(ev) = val.get("event") else { continue; };
                                let ev_type = ev.get("type").and_then(|v| v.as_str()).unwrap_or("");
                                match ev_type {
                                    "message_start" => {
                                        if let Some(mid) = ev.pointer("/message/id").and_then(|v| v.as_str())
                                            && active_msg_id != mid
                                        {
                                            active_msg_id = mid.to_string();
                                            streamed_blocks.clear();
                                        }
                                    }
                                    "content_block_start" => {
                                        let idx = ev.get("index").and_then(|v| v.as_u64()).unwrap_or(0);
                                        let btype = ev
                                            .pointer("/content_block/type")
                                            .and_then(|v| v.as_str())
                                            .unwrap_or("")
                                            .to_string();
                                        let initial_text = if btype == "text" {
                                            let raw_item_id = format!("{active_msg_id}_{idx}");
                                            let (effective_mid, _) =
                                                reattach_guard.resolve_replay_item_id(&raw_item_id);
                                            deferred_open_segments
                                                .take(&effective_mid)
                                                .unwrap_or_default()
                                        } else {
                                            String::new()
                                        };
                                        streamed_blocks.insert(idx, (btype, initial_text));
                                    }
                                    "content_block_delta" => {
                                        let idx = ev.get("index").and_then(|v| v.as_u64()).unwrap_or(0);
                                        let dtype = ev.pointer("/delta/type").and_then(|v| v.as_str()).unwrap_or("");
                                        if dtype == "text_delta" {
                                            let chunk = ev.pointer("/delta/text").and_then(|v| v.as_str()).unwrap_or("");
                                            if !chunk.is_empty() {
                                                let raw_item_id = format!("{active_msg_id}_{idx}");
                                                let (effective_mid, _) =
                                                    reattach_guard.resolve_replay_item_id(&raw_item_id);
                                                let entry = streamed_blocks
                                                    .entry(idx)
                                                    .or_insert_with(|| ("text".into(), String::new()));
                                                if let Some(preloaded) =
                                                    deferred_open_segments.take(&effective_mid)
                                                    && preloaded.len() > entry.1.len()
                                                {
                                                    entry.1 = preloaded;
                                                }
                                                if !reattach_guard.apply_chunk(
                                                    &raw_item_id,
                                                    &mut entry.1,
                                                    chunk,
                                                    pending_frame_boundary,
                                                ) {
                                                    continue;
                                                }
                                                let cleaned = sanitize_claude_visible_text(&entry.1);
                                                if !cleaned.is_empty() {
                                                    emitted_text_in_turn = true;
                                                    let _ = evt_tx
                                                        .send(DriverEvent::AssistantText {
                                                            item_id: effective_mid,
                                                            text: cleaned,
                                                            streaming: true,
                                                        })
                                                        .await;
                                                }
                                            }
                                        } else if dtype == "thinking_delta" {
                                            let chunk = ev
                                                .pointer("/delta/thinking")
                                                .and_then(|v| v.as_str())
                                                .unwrap_or("");
                                            if !chunk.is_empty() {
                                                let entry = streamed_blocks
                                                    .entry(idx)
                                                    .or_insert_with(|| ("thinking".into(), String::new()));
                                                entry.1.push_str(chunk);
                                                let _ = evt_tx
                                                    .send(DriverEvent::ThinkingText {
                                                        item_id: format!("{active_msg_id}_th_{idx}"),
                                                        text: entry.1.clone(),
                                                    })
                                                    .await;
                                            }
                                        }
                                    }
                                    "content_block_stop" => {
                                        let idx = ev.get("index").and_then(|v| v.as_u64()).unwrap_or(0);
                                        if let Some((btype, full_txt)) = streamed_blocks.get(&idx)
                                            && btype == "text"
                                        {
                                            let raw_item_id = format!("{active_msg_id}_{idx}");
                                            let (effective_mid, is_reconcile) =
                                                reattach_guard.resolve_replay_item_id(&raw_item_id);
                                            let cleaned = sanitize_claude_visible_text(full_txt);
                                            if !cleaned.is_empty() {
                                                last_assistant_text = Some(cleaned.clone());
                                                let _ = evt_tx
                                                    .send(DriverEvent::AssistantText {
                                                        item_id: effective_mid,
                                                        text: cleaned,
                                                        streaming: is_reconcile,
                                                    })
                                                    .await;
                                            }
                                        }
                                    }
                                    _ => {}
                                }
                            }
                            "assistant" => {
                                if let Some(parent_tuid) = val.get("parent_tool_use_id").and_then(|v| v.as_str()) {
                                    if let Some(sub_id) = tool_use_to_task.get(parent_tuid).cloned()
                                        && let Some(blocks) = val.pointer("/message/content").and_then(|v| v.as_array())
                                    {
                                        for (i, b) in blocks.iter().enumerate() {
                                            let btype = b.get("type").and_then(|v| v.as_str()).unwrap_or("");
                                            if btype == "text"
                                                && let Some(txt) = b.get("text").and_then(|v| v.as_str())
                                                && !txt.trim().is_empty()
                                            {
                                                let _ = evt_tx
                                                    .send(DriverEvent::ProviderSubagentTimeline {
                                                        subagent_id: sub_id.clone(),
                                                        payload: TimelinePayload::AssistantMessage {
                                                            item_id: format!("sub_{i}_{}", Uuid::new_v4().simple()),
                                                            text: txt.to_string(),
                                                            streaming: false,
                                                        },
                                                        dedupe_key: None,
                                                    })
                                                    .await;
                                            } else if btype == "tool_use" {
                                                let cid = b.get("id").and_then(|v| v.as_str()).unwrap_or("sub_t").to_string();
                                                let name = b.get("name").and_then(|v| v.as_str()).unwrap_or("Tool");
                                                let detail = map_claude_tool_detail(name, &b["input"], None);
                                                let _ = evt_tx
                                                    .send(DriverEvent::ProviderSubagentTimeline {
                                                        subagent_id: sub_id.clone(),
                                                        payload: TimelinePayload::ToolCall {
                                                            call_id: cid,
                                                            status: ToolCallStatus::Completed,
                                                            detail,
                                                            background_task: None,
                                                        },
                                                        dedupe_key: None,
                                                    })
                                                    .await;
                                            }
                                        }
                                    }
                                    continue;
                                }
                                if active_turn_id.is_none() && autonomous_wakeup_turn_id.is_none() {
                                    let wake_tid =
                                        format!("wakeup_{}", Uuid::new_v4().simple());
                                    bg_wait_turn_id = None;
                                    autonomous_wakeup_turn_id = Some(wake_tid.clone());
                                    streamed_blocks.clear();
                                    emitted_text_in_turn = false;
                                    last_call_prompt_tokens = None;
                                    root_turn_model = None;
                                    let _ = evt_tx
                                        .send(DriverEvent::StatusChanged(
                                            AgentStatus::AutonomousWakeup {
                                                turn_id: wake_tid,
                                                source: "background_task".into(),
                                            },
                                        ))
                                        .await;
                                }
                                if val.get("parent_tool_use_id").is_none_or(Value::is_null)
                                    && let Some(m) = val
                                        .pointer("/message/model")
                                        .and_then(|v| v.as_str())
                                        .map(str::trim)
                                        .filter(|s| !s.is_empty())
                                {
                                    root_turn_model = Some(m.to_string());
                                }
                                if let Some(call_prompt) = extract_claude_message_prompt_tokens(&val) {
                                    last_call_prompt_tokens = Some(call_prompt);
                                    let _ = evt_tx
                                        .send(DriverEvent::ContextTelemetry {
                                            prompt_tokens: call_prompt,
                                            context_window_tokens: None,
                                        })
                                        .await;
                                }
                                let mid = val
                                    .pointer("/message/id")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("claude_msg");
                                if let Some(blocks) = val.pointer("/message/content").and_then(|v| v.as_array()) {
                                    for (i, b) in blocks.iter().enumerate() {
                                        let btype = b.get("type").and_then(|v| v.as_str()).unwrap_or("");
                                        if btype == "tool_use" {
                                            let call_id = b
                                                .get("id")
                                                .and_then(|v| v.as_str())
                                                .unwrap_or("toolu")
                                                .to_string();
                                            let name = b
                                                .get("name")
                                                .and_then(|v| v.as_str())
                                                .unwrap_or("Tool");
                                            let input = &b["input"];
                                            if crate::managed_dispatch::is_launch(name) {
                                                managed_dispatches.insert(call_id.clone());
                                            }
                                            let detail = map_claude_tool_detail(name, input, None);
                                            if matches!(name, "Write" | "Edit" | "MultiEdit")
                                                && let Some(fp) = input
                                                    .get("file_path")
                                                    .and_then(|v| v.as_str())
                                                && orbit_protocol::looks_like_plan_file_path(fp)
                                            {
                                                last_plan_file_path = Some(fp.to_string());
                                            }
                                            let bg_info = if name == "Bash"
                                                && input
                                                    .get("run_in_background")
                                                    .and_then(|v| v.as_bool())
                                                    == Some(true)
                                            {
                                                let info = BackgroundTaskInfo {
                                                    task_id: None,
                                                    label: input
                                                        .get("description")
                                                        .and_then(|v| v.as_str())
                                                        .map(str::trim)
                                                        .filter(|s| !s.is_empty())
                                                        .map(ToOwned::to_owned),
                                                    log_path: None,
                                                };
                                                bg_tool_uses.insert(call_id.clone(), info.clone());
                                                Some(info)
                                            } else {
                                                None
                                            };
                                            tool_cache.insert(call_id.clone(), detail.clone());
                                            let _ = evt_tx
                                                .send(DriverEvent::ToolCall {
                                                    call_id,
                                                    status: ToolCallStatus::Running,
                                                    detail,
                                                    background_task: bg_info,
                                                })
                                                .await;
                                        } else if btype == "text"
                                            && streamed_blocks.is_empty()
                                            && let Some(txt) = b.get("text").and_then(|v| v.as_str())
                                        {
                                            let cleaned = sanitize_claude_visible_text(txt);
                                            if !cleaned.is_empty() {
                                                let raw_item_id = format!("{mid}_{i}");
                                                let (effective_mid, is_reconcile) = reattach_guard
                                                    .resolve_replay_item_id(&raw_item_id);
                                                emitted_text_in_turn = true;
                                                last_assistant_text = Some(cleaned.clone());
                                                let _ = evt_tx
                                                    .send(DriverEvent::AssistantText {
                                                        item_id: effective_mid,
                                                        text: cleaned,
                                                        streaming: is_reconcile,
                                                    })
                                                    .await;
                                            }
                                        }
                                    }
                                }
                            }
                            "user" => {
                                if val.get("isReplay").and_then(|v| v.as_bool()) == Some(true) {
                                    continue;
                                }
                                if let Some(blocks) = val.pointer("/message/content").and_then(|v| v.as_array()) {
                                    for b in blocks {
                                        if b.get("type").and_then(|v| v.as_str()) == Some("tool_result")
                                            && let Some(call_id) = b.get("tool_use_id").and_then(|v| v.as_str())
                                        {
                                            let is_err = b
                                                .get("is_error")
                                                .and_then(|v| v.as_bool())
                                                .unwrap_or(false);
                                            let out_text = extract_claude_tool_result_text(&b["content"]);
                                            let keep_running_bg = !is_err
                                                && (bg_tool_use_to_task.contains_key(call_id)
                                                    || (bg_tool_uses.contains_key(call_id)
                                                        && looks_like_claude_bg_launch(&out_text)));
                                            let existing_bg = if keep_running_bg {
                                                bg_tool_uses.get(call_id).cloned()
                                            } else {
                                                bg_tool_uses.remove(call_id)
                                            };
                                            let cached_detail = tool_cache.get(call_id).cloned();
                                            let detail = match cached_detail {
                                                Some(ToolCallDetail::Shell { command, cwd, output_preview, .. }) => {
                                                    let merged_output = if !out_text.trim().is_empty() {
                                                        Some(out_text)
                                                    } else {
                                                        output_preview
                                                    };
                                                    ToolCallDetail::Shell {
                                                        command,
                                                        cwd,
                                                        exit_code: if keep_running_bg {
                                                            None
                                                        } else {
                                                            Some(if is_err { 1 } else { 0 })
                                                        },
                                                        output_preview: merged_output,
                                                    }
                                                }
                                                Some(detail) if managed_dispatches.remove(call_id) => {
                                                    crate::managed_dispatch::detail(&Value::Null, &b["content"], Some(&detail))
                                                }
                                                Some(other) => other,
                                                None => ToolCallDetail::Generic {
                                                    tool_name: "tool".into(),
                                                    arguments_json: if out_text.trim().is_empty() {
                                                        "{}".into()
                                                    } else {
                                                        serde_json::json!({ "output_preview": out_text }).to_string()
                                                    },
                                                },
                                            };
                                            if keep_running_bg {
                                                tool_cache.insert(call_id.to_string(), detail.clone());
                                            } else {
                                                tool_cache.complete(call_id);
                                            }
                                            let _ = evt_tx
                                                .send(DriverEvent::ToolCall {
                                                    call_id: call_id.to_string(),
                                                    status: if is_err {
                                                        ToolCallStatus::Failed
                                                    } else if keep_running_bg {
                                                        ToolCallStatus::Running
                                                    } else {
                                                        ToolCallStatus::Completed
                                                    },
                                                    detail,
                                                    background_task: existing_bg,
                                                })
                                                .await;
                                        }
                                    }
                                }
                            }
                            "control_request" => {
                                let effective_tid = active_turn_id
                                    .clone()
                                    .or_else(|| autonomous_wakeup_turn_id.clone());
                                handle_claude_control_request(
                                    &val,
                                    &current_mode,
                                    &cfg.cwd,
                                    last_plan_file_path.as_deref(),
                                    last_assistant_text.as_deref(),
                                    &effective_tid,
                                    pending_frame_boundary,
                                    &shim,
                                    &mut pending_perms,
                                    &mut pending_perm_order,
                                    &resolved_perms,
                                    &evt_tx,
                                )
                                .await;
                            }
                            "control_response" => {
                                if let Some(resp_rid) = val
                                    .pointer("/response/request_id")
                                    .and_then(|v| v.as_str())
                                {
                                    let was_err = val
                                        .pointer("/response/subtype")
                                        .and_then(|v| v.as_str())
                                        != Some("success");
                                    if let Some(pending_switch) =
                                        pending_plan_mode_switches.remove(resp_rid)
                                    {
                                        if was_err {
                                            let raw_err = extract_claude_control_error(&val)
                                                .unwrap_or_else(|| {
                                                    "Claude set_permission_mode rejected"
                                                        .to_string()
                                                });
                                            current_mode = pending_switch.previous_mode;
                                            if let Some((p, _)) = pending_switch.deferred_perm {
                                                pending_perms
                                                    .insert(pending_switch.request_id.clone(), p);
                                                pending_perm_order
                                                    .push_back(pending_switch.request_id);
                                            }
                                            let full_err = format!(
                                                "Failed to switch Claude session mode before approving plan: {raw_err}"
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
                                            current_mode = pending_switch.target_mode;
                                            if let Some((_p, resp)) = pending_switch.deferred_perm {
                                                if shim
                                                    .write_stdin_line(resp.to_string())
                                                    .await
                                                    .is_err()
                                                {
                                                    // Native mode ALREADY changed on Claude. Drop
                                                    // `delivery_receipt` (indeterminate/disconnected)
                                                    // instead of calling `confirm_err` so the daemon
                                                    // NEVER rolls back to Plan or reopens the gate.
                                                    drop(pending_switch.delivery_receipt);
                                                    let _ = evt_tx
                                                        .send(DriverEvent::Notice {
                                                            level: "error".into(),
                                                            message: "Claude applied the target permission mode, but shim stdin closed before ExitPlanMode response could be written".into(),
                                                        })
                                                        .await;
                                                    break;
                                                } else {
                                                    if let Some(r) =
                                                        pending_switch.delivery_receipt
                                                    {
                                                        r.confirm_ok();
                                                    }
                                                    emit_claude_post_perm_status(
                                                        &pending_perms,
                                                        &mut pending_perm_order,
                                                        &active_turn_id,
                                                        &autonomous_wakeup_turn_id,
                                                        &evt_tx,
                                                    )
                                                    .await;
                                                }
                                            } else if let Some(r) =
                                                pending_switch.delivery_receipt
                                            {
                                                r.confirm_ok();
                                            }
                                        }
                                    } else if let Some(batch) =
                                        pending_control_batches.remove(resp_rid)
                                    {
                                        let mut emit_rejection_notice = true;
                                        let response_error = if was_err {
                                            let raw_err = extract_claude_control_error(&val)
                                                .unwrap_or_else(|| {
                                                    "Claude control_request rejected".to_string()
                                                });
                                            if let ClaudeSettingEffect::FastMode(enabled) =
                                                batch.current.effect
                                            {
                                                let state_label = if enabled { "on" } else { "off" };
                                                if is_claude_unsupported_control_error(&raw_err) {
                                                    let _ = evt_tx
                                                        .send(DriverEvent::Notice {
                                                            level: "info".into(),
                                                            message: format!(
                                                                "Fast mode ({state_label}) saved; takes effect on next Claude session restart."
                                                            ),
                                                        })
                                                        .await;
                                                    None
                                                } else {
                                                    emit_rejection_notice = false;
                                                    let _ = evt_tx
                                                        .send(DriverEvent::Notice {
                                                            level: "error".into(),
                                                            message: format!(
                                                                "Fast mode ({state_label}) rejected by Claude: {raw_err}"
                                                            ),
                                                        })
                                                        .await;
                                                    Some(format!(
                                                        "{} rejected: {raw_err}",
                                                        batch.current.method
                                                    ))
                                                }
                                            } else {
                                                Some(format!(
                                                    "{} rejected: {raw_err}",
                                                    batch.current.method
                                                ))
                                            }
                                        } else {
                                            None
                                        };
                                        let _ = crate::driver::settle_online_control_batch(
                                            "Claude",
                                            &shim,
                                            &evt_tx,
                                            &mut rpc_registry,
                                            &mut pending_control_batches,
                                            &mut failed_control_settlements,
                                            &mut pending_frame_boundary,
                                            batch,
                                            response_error,
                                            emit_rejection_notice,
                                            |effect, applied_to_agent, applied| {
                                                if !applied_to_agent {
                                                    return None;
                                                }
                                                match effect {
                                                    ClaudeSettingEffect::Mode(md) => {
                                                        current_mode = md.clone();
                                                        applied.mode = Some(md.clone());
                                                        Some(md)
                                                    }
                                                    ClaudeSettingEffect::Model(m) => {
                                                        emitted_model_known = true;
                                                        session_model = Some(m.clone());
                                                        applied.model = Some(m);
                                                        None
                                                    }
                                                    ClaudeSettingEffect::Effort(eff) => {
                                                        applied.effort = Some(eff);
                                                        None
                                                    }
                                                    ClaudeSettingEffect::FastMode(enabled) => {
                                                        active_fast_mode = enabled;
                                                        confirmed_fast_mode = enabled;
                                                        applied.fast_mode = Some(enabled);
                                                        None
                                                    }
                                                }
                                            },
                                        )
                                        .await;
                                    } else if let Some(enabled) =
                                        pending_fast_mode_reqs.remove(resp_rid)
                                    {
                                        let _ = rpc_registry
                                            .consume_control_rpc(resp_rid, pending_frame_boundary)
                                            .await;
                                        if !was_err {
                                            confirmed_fast_mode = enabled;
                                        } else {
                                            if pending_fast_mode_reqs.is_empty() {
                                                active_fast_mode = confirmed_fast_mode;
                                            }
                                            let state_label = if enabled { "on" } else { "off" };
                                            let raw_err = extract_claude_control_error(&val);
                                            let (level, message) = match raw_err {
                                                Some(err_msg)
                                                    if !is_claude_unsupported_control_error(
                                                        &err_msg,
                                                    ) =>
                                                {
                                                    (
                                                        "error",
                                                        format!(
                                                            "Fast mode ({state_label}) rejected by Claude: {err_msg}"
                                                        ),
                                                    )
                                                }
                                                _ => (
                                                    "info",
                                                    format!(
                                                        "Fast mode ({state_label}) saved; takes effect on next Claude session restart."
                                                    ),
                                                ),
                                            };
                                            let _ = evt_tx
                                                .send(DriverEvent::Notice {
                                                    level: level.into(),
                                                    message,
                                                })
                                                .await;
                                        }
                                    } else if rpc_registry.has_control_rpc(resp_rid) {
                                        let response_error = if was_err {
                                            let raw_err = extract_claude_control_error(&val)
                                                .unwrap_or_else(|| {
                                                    "Claude control_request rejected".to_string()
                                                });
                                            if rpc_registry.control_target_field(resp_rid)
                                                == Some("fast_mode")
                                                && is_claude_unsupported_control_error(&raw_err)
                                            {
                                                None
                                            } else {
                                                Some(raw_err)
                                            }
                                        } else {
                                            None
                                        };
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
                                            resp_rid,
                                            response_error,
                                            |tf, tv| match tf {
                                                "mode" => serde_json::from_str::<SessionMode>(tv)
                                                    .ok()
                                                    .inspect(|md| {
                                                        current_mode = md.clone();
                                                    }),
                                                "model" if !tv.is_empty() => {
                                                    emitted_model_known = true;
                                                    session_model = Some(tv.to_string());
                                                    None
                                                }
                                                "fast_mode" => {
                                                    let en = tv == "true" || tv == "1";
                                                    active_fast_mode = en;
                                                    confirmed_fast_mode = en;
                                                    None
                                                }
                                                _ => None,
                                            },
                                        )
                                        .await;
                                    }
                                }
                            }
                            "result" => {
                                let finished_tid = active_turn_id.take();
                                let _finished_wakeup_tid = autonomous_wakeup_turn_id.take();
                                let turn_interrupted_for_steer =
                                    std::mem::take(&mut steer_interrupt_sent_for_turn);
                                let was_user_interrupted = user_interrupted;
                                let is_err = val
                                    .get("is_error")
                                    .and_then(|v| v.as_bool())
                                    .unwrap_or(false);
                                let subtype = val
                                    .get("subtype")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("success");
                                if !active_turn_is_historical_recovery {
                                    pending_perms.clear();
                                    pending_perm_order.clear();
                                    if was_user_interrupted || turn_interrupted_for_steer || is_err
                                    {
                                        let terminal =
                                            if was_user_interrupted || turn_interrupted_for_steer {
                                                ProviderSubagentStatus::Canceled
                                            } else {
                                                ProviderSubagentStatus::Failed
                                            };
                                        let now = Utc::now();
                                        for desc in declared_tasks.values_mut() {
                                            if desc.status == ProviderSubagentStatus::Running {
                                                desc.status = terminal;
                                                desc.updated_at = now;
                                                let _ = evt_tx
                                                    .send(DriverEvent::ProviderSubagentUpsert(
                                                        desc.clone(),
                                                    ))
                                                    .await;
                                            }
                                        }
                                        prune_completed_declared_tasks(
                                            &mut declared_tasks,
                                            &mut tool_use_to_task,
                                            MAX_DECLARED_CLAUDE_TASKS,
                                        );
                                    }
                                }
                                let settled_ids = std::mem::take(&mut active_turn_message_ids);
                                let single_call_prompt = last_call_prompt_tokens.take();
                                let turn_root_model = root_turn_model.take();
                                if !active_turn_is_historical_recovery {
                                    let preferred_root_model = turn_root_model
                                        .as_deref()
                                        .or(session_model.as_deref())
                                        .or(cfg.model.as_deref());
                                    let (primary_usage, extra_model_usages) =
                                        extract_claude_result_usages(&val, preferred_root_model);
                                    if let Some((
                                        reported_model,
                                        reported_window,
                                        input_tokens,
                                        output_tokens,
                                        cache_read_tokens,
                                        cache_write_tokens,
                                    )) = primary_usage
                                    {
                                        let _ = evt_tx
                                            .send(DriverEvent::TurnUsage {
                                                input_tokens,
                                                output_tokens,
                                                cache_read_tokens,
                                                cache_write_tokens,
                                                last_call_prompt_tokens: single_call_prompt,
                                                context_window_tokens: reported_window,
                                                model: reported_model,
                                            })
                                            .await;
                                        for (aux_model, aux_in, aux_out, aux_cr, aux_cw) in
                                            extra_model_usages
                                        {
                                            let _ = evt_tx
                                                .send(DriverEvent::SubagentTurnUsage {
                                                    subagent_id: format!("model:{aux_model}"),
                                                    input_tokens: aux_in,
                                                    output_tokens: aux_out,
                                                    cache_read_tokens: aux_cr,
                                                    cache_write_tokens: aux_cw,
                                                    last_call_prompt_tokens: None,
                                                    model: Some(aux_model),
                                                })
                                                .await;
                                        }
                                    }
                                }

                                if let Some(ref tid) = finished_tid {
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        tid,
                                        &settled_ids,
                                        AgentMessageDeliveryStatus::Settled,
                                        None,
                                    )
                                    .await;
                                }

                                if !is_err
                                    && subtype == "success"
                                    && !emitted_text_in_turn
                                    && !was_user_interrupted
                                    && !turn_interrupted_for_steer
                                    && let Some(res_txt) = val.get("result").and_then(|v| v.as_str())
                                {
                                    let cleaned = sanitize_claude_visible_text(res_txt);
                                    if !cleaned.trim().is_empty() {
                                        let _ = evt_tx
                                            .send(DriverEvent::AssistantText {
                                                item_id: format!("slash_{}", Uuid::new_v4().simple()),
                                                text: cleaned,
                                                streaming: false,
                                            })
                                            .await;
                                    }
                                }

                                // Drain interrupted-replacement, priority human steer, or accepted
                                // FIFO queued prompt immediately on turn settle.
                                reattach_guard.clear();
                                deferred_open_segments.clear();
                                let was_historical_recovery =
                                    std::mem::take(&mut active_turn_is_historical_recovery);
                                let replay_still_pending = reattach_router.has_pending_turns()
                                    || (was_historical_recovery
                                        && pending_frame_boundary
                                            .is_some_and(|s| s < reattach_router.reattach_latest_seq()));
                                if let Some(already) =
                                    reattach_router.pop_ready_on_turn_end(pending_frame_boundary)
                                {
                                    bg_wait_turn_id = None;
                                    steer_interrupt_sent_for_turn = false;
                                    active_turn_is_historical_recovery = false;
                                    if suspended_live_turn
                                        .as_ref()
                                        .is_some_and(|s| s.turn_id == already.turn_id)
                                        && let Some(suspended) = suspended_live_turn.take()
                                    {
                                        active_turn_id = Some(suspended.turn_id);
                                        active_turn_message_ids =
                                            if !suspended.message_ids.is_empty() {
                                                suspended.message_ids
                                            } else {
                                                already.message_ids
                                            };
                                        active_msg_id = suspended.active_msg_id;
                                        streamed_blocks = suspended.streamed_blocks;
                                        emitted_text_in_turn = suspended.emitted_text_in_turn;
                                        last_call_prompt_tokens = suspended.last_call_prompt_tokens;
                                        root_turn_model = suspended.root_turn_model;
                                        reattach_guard = suspended.reattach_guard;
                                        deferred_open_segments = suspended.deferred_open_segments;
                                    } else {
                                        active_turn_id = Some(already.turn_id.clone());
                                        active_turn_message_ids = already.message_ids;
                                        hydrate_claude_turn_open_segments(
                                            &mut active_msg_id,
                                            &mut streamed_blocks,
                                            &mut emitted_text_in_turn,
                                            &mut reattach_guard,
                                            &mut deferred_open_segments,
                                            &already.turn_id,
                                            boot_seq,
                                            &mut historical_open_segments,
                                        );
                                        last_call_prompt_tokens = None;
                                        root_turn_model = None;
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
                                    active_turn_id = Some(suspended.turn_id.clone());
                                    active_turn_message_ids = suspended.message_ids;
                                    active_msg_id = suspended.active_msg_id;
                                    streamed_blocks = suspended.streamed_blocks;
                                    emitted_text_in_turn = suspended.emitted_text_in_turn;
                                    last_call_prompt_tokens = suspended.last_call_prompt_tokens;
                                    root_turn_model = suspended.root_turn_model;
                                    reattach_guard = suspended.reattach_guard;
                                    deferred_open_segments = suspended.deferred_open_segments;
                                    emit_turn_activated(&evt_tx, &suspended.turn_id, None).await;
                                } else if !replay_still_pending
                                    && let Some(next_q) = pending_interrupt_replacement
                                        .take()
                                        .or_else(|| pending_human_steers.pop_front())
                                        .or_else(|| queued_prompts.pop_front())
                                {
                                    let content_blocks = build_claude_content_blocks_async(
                                        next_q.prompt,
                                        cfg.attachments_dir.clone(),
                                    )
                                    .await;
                                    let user_frame = build_claude_user_frame(
                                        &session_id,
                                        content_blocks,
                                        false,
                                    );
                                    if crate::driver::write_prompt_to_shim(
                                        &shim,
                                        user_frame.to_string(),
                                        next_q.message_id.clone(),
                                        Some(next_q.turn_id.clone()),
                                    )
                                    .await
                                    .is_err()
                                    {
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &next_q.turn_id,
                                            &next_q.message_ids,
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
                                    bg_wait_turn_id = None;
                                    steer_interrupt_sent_for_turn = false;
                                    active_turn_id = Some(next_q.turn_id.clone());
                                    active_turn_message_ids = next_q.message_ids;
                                    streamed_blocks.clear();
                                    emitted_text_in_turn = false;
                                    last_call_prompt_tokens = None;
                                    root_turn_model = None;
                                    emit_turn_activated(
                                        &evt_tx,
                                        &next_q.turn_id,
                                        next_q.message_id,
                                    )
                                    .await;
                                    let _ = evt_tx
                                        .send(DriverEvent::StatusChanged(AgentStatus::Running {
                                            turn_id: next_q.turn_id.clone(),
                                        }))
                                        .await;
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &next_q.turn_id,
                                        &active_turn_message_ids,
                                        AgentMessageDeliveryStatus::Dispatched,
                                        None,
                                    )
                                    .await;
                                } else if was_historical_recovery {
                                    // R19-01: Preserve live status after historical turn recovery.
                                } else if was_user_interrupted {
                                    bg_wait_turn_id = None;
                                    user_interrupted = false;
                                    let _ = evt_tx
                                        .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                        .await;
                                } else if is_err || subtype != "success" {
                                    bg_wait_turn_id = None;
                                    let raw_err = val
                                        .get("result")
                                        .and_then(|v| v.as_str())
                                        .map(ToOwned::to_owned)
                                        .or_else(|| {
                                            val.get("errors")
                                                .and_then(|v| v.as_array())
                                                .and_then(|a| a.first())
                                                .and_then(|x| x.as_str())
                                                .map(ToOwned::to_owned)
                                        })
                                        .unwrap_or_else(|| format!("Claude turn failed ({subtype})"));
                                    let cleaned_err = sanitize_claude_visible_text(&raw_err);
                                    let err_msg = if cleaned_err.is_empty() {
                                        format!("Claude turn failed ({subtype})")
                                    } else {
                                        cleaned_err
                                    };
                                    let _ = evt_tx
                                        .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                            message: err_msg,
                                            recoverable: true,
                                        }))
                                        .await;
                                } else if !user_interrupted && !bg_bash_tasks.is_empty() {
                                    // Keep background-waiting status aligned with Antigravity's
                                    // `waiting:*` contract so Stage keeps running Claude bg bash
                                    // tasks visible while foreground stays ready for new prompts.
                                    let wait_tid = format!("bgwait_{}", Uuid::new_v4().simple());
                                    bg_wait_turn_id = Some(wait_tid.clone());
                                    let _ = evt_tx
                                        .send(DriverEvent::StatusChanged(
                                            AgentStatus::AutonomousWakeup {
                                                turn_id: wait_tid,
                                                source: claude_bg_waiting_source_label(
                                                    &bg_bash_tasks,
                                                ),
                                            },
                                        ))
                                        .await;
                                } else {
                                    bg_wait_turn_id = None;
                                    let _ = evt_tx
                                        .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                        .await;
                                }
                            }
                            _ => {}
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
                            &mut queued_prompts,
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

            _ = crate::driver::wait_deadline(settlement_retry_at), if settlement_retry_at.is_some() => {
                failed_settlement_deadline.clear();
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
                            current_mode = md.clone();
                        }),
                        "model" if !tv.is_empty() => {
                            emitted_model_known = true;
                            session_model = Some(tv.to_string());
                            None
                        }
                        "fast_mode" => {
                            let en = tv == "true" || tv == "1";
                            active_fast_mode = en;
                            confirmed_fast_mode = en;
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

enum ClaudeSettingEffect {
    Mode(SessionMode),
    Model(String),
    Effort(ReasoningEffort),
    FastMode(bool),
}

/// Persists and dispatches Claude native `control_request` settings changes (`set_permission_mode`,
/// `set_model`, `apply_flag_settings` / `set_max_thinking_tokens`) through the unified durable
/// control-operation state machine (`R38-01` / `R38-02` / `R38-03` / `R38-04`).
#[allow(clippy::too_many_arguments)]
async fn start_claude_runtime_settings(
    shim: &orbit_shim::ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    next_ctrl_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    current_mode: &mut SessionMode,
    emitted_model_known: &mut bool,
    active_fast_mode: &mut bool,
    pending_fast_mode_reqs: &mut HashMap<String, bool>,
    pending_control_batches: &mut HashMap<
        String,
        crate::driver::PendingControlBatch<ClaudeSettingEffect>,
    >,
    new_mode: Option<SessionMode>,
    model: Option<String>,
    effort: Option<ReasoningEffort>,
    fast_mode: Option<bool>,
    ack: Option<crate::driver::ControlCommandReceipt>,
) {
    let mut planned: Vec<(
        &'static str,
        &'static str,
        String,
        Value,
        ClaudeSettingEffect,
    )> = Vec::new();

    if let Some(md) = new_mode {
        let tv = serde_json::to_string(&md).unwrap_or_else(|_| "\"default\"".to_string());
        let req = json!({
            "type": "control_request",
            "request": {
                "subtype": "set_permission_mode",
                "mode": claude_mode_flag(&md)
            }
        });
        planned.push((
            "set_permission_mode",
            "mode",
            tv,
            req,
            ClaudeSettingEffect::Mode(md),
        ));
    }

    if let Some(m) = model.filter(|s| !s.trim().is_empty()) {
        let req = json!({
            "type": "control_request",
            "request": {
                "subtype": "set_model",
                "model": m
            }
        });
        planned.push((
            "set_model",
            "model",
            m.clone(),
            req,
            ClaudeSettingEffect::Model(m),
        ));
    }

    if let Some(eff) = effort {
        let tv = serde_json::to_string(&eff).unwrap_or_default();
        let req = build_claude_effort_control_request("", eff);
        let method = if matches!(eff, ReasoningEffort::Off) {
            "set_max_thinking_tokens"
        } else {
            "apply_flag_settings"
        };
        planned.push((method, "effort", tv, req, ClaudeSettingEffect::Effort(eff)));
    }

    let has_in_flight_fast_mode = pending_control_batches.values().any(|b| {
        matches!(b.current.effect, ClaudeSettingEffect::FastMode(_))
            || b.remaining
                .iter()
                .any(|r| matches!(r.effect, ClaudeSettingEffect::FastMode(_)))
    });
    if let Some(enabled) = fast_mode
        && (enabled != *active_fast_mode || has_in_flight_fast_mode)
    {
        let req = build_claude_fast_mode_control_request("", enabled);
        planned.push((
            "apply_flag_settings",
            "fast_mode",
            if enabled {
                "true".to_string()
            } else {
                "false".to_string()
            },
            req,
            ClaudeSettingEffect::FastMode(enabled),
        ));
    }

    if planned.is_empty() {
        if let Some(tx) = ack {
            tx.send(crate::driver::ControlCommandOutcome::applied_local_only());
        }
        return;
    }

    let templates: Vec<String> = planned
        .iter()
        .map(|(_, _, _, req, _)| req.to_string())
        .collect();
    let op_items: Vec<(&str, &str, &str, &str)> = planned
        .iter()
        .zip(templates.iter())
        .map(|((m, tf, tv, _, _), tmpl)| (*m, *tf, tv.as_str(), tmpl.as_str()))
        .collect();
    let allocated = match rpc_registry
        .allocate_and_persist_control_op_batch_with_payloads(
            next_ctrl_id,
            ack.as_ref().map(|a| a.op_id()),
            crate::driver::ControlOpWireKind::Claude,
            &op_items,
        )
        .await
    {
        Ok(ids) => ids,
        Err(err) => {
            let _ = evt_tx
                .send(DriverEvent::Notice {
                    level: "warning".into(),
                    message: format!("Failed to persist Claude control RPC batch: {err}"),
                })
                .await;
            if let Some(tx) = ack {
                tx.send(crate::driver::ControlCommandOutcome::Rejected { error: err });
            }
            return;
        }
    };

    if let Some(tx) = ack {
        let mut steps: VecDeque<crate::driver::PendingControlStep<ClaudeSettingEffect>> =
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
            "Claude",
            shim,
            evt_tx,
            rpc_registry,
            pending_control_batches,
            steps,
            tx,
            None,
            false,
        )
        .await;
        return;
    }

    // Fire-and-forget path (internal unit tests with `ack: None`).
    for (idx, ((_id, key, req_line), (method, _, _, _, effect))) in
        allocated.iter().zip(planned).enumerate()
    {
        if let Err(err) = crate::driver::write_control_to_shim(shim, req_line.clone()).await {
            if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                rpc_registry.rollback_control_rpc(key).await;
            }
            for (_, unsent_key, _) in &allocated[idx + 1..] {
                rpc_registry.rollback_control_rpc(unsent_key).await;
            }
            let _ = evt_tx
                .send(DriverEvent::Notice {
                    level: "warning".into(),
                    message: format!("Failed to send Claude {method}: {err}"),
                })
                .await;
            return;
        }
        match effect {
            ClaudeSettingEffect::Mode(md) => {
                *current_mode = md;
            }
            ClaudeSettingEffect::Model(_) => {
                *emitted_model_known = true;
            }
            ClaudeSettingEffect::Effort(_) => {}
            ClaudeSettingEffect::FastMode(enabled) => {
                *active_fast_mode = enabled;
                pending_fast_mode_reqs.insert(key.clone(), enabled);
            }
        }
    }
}

/// Extract instantaneous single-call prompt token count from a top-level Claude `"assistant"` event.
fn extract_claude_message_prompt_tokens(val: &Value) -> Option<u64> {
    let usage = val.pointer("/message/usage")?;
    let input = usage
        .get("input_tokens")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    let cache_read = usage
        .get("cache_read_input_tokens")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    let cache_write = usage
        .get("cache_creation_input_tokens")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    let total = input.saturating_add(cache_read).saturating_add(cache_write);
    (total > 0).then_some(total)
}

/// Select the dominant model from Claude Code's `result.modelUsage` map by highest total token volume
/// (never alphabetical key order, so an Opus turn with a small Haiku helper is priced as Opus).
type ClaudePrimaryUsage = (Option<String>, Option<u64>, u64, u64, u64, u64);
type ClaudeAuxModelUsage = (String, u64, u64, u64, u64);

fn parse_claude_usage_quad(v: &Value) -> (u64, u64, u64, u64) {
    let inp = v
        .get("inputTokens")
        .or_else(|| v.get("input_tokens"))
        .and_then(|x| x.as_u64())
        .unwrap_or(0);
    let out = v
        .get("outputTokens")
        .or_else(|| v.get("output_tokens"))
        .and_then(|x| x.as_u64())
        .unwrap_or(0);
    let cr = v
        .get("cacheReadInputTokens")
        .or_else(|| v.get("cache_read_input_tokens"))
        .and_then(|x| x.as_u64())
        .unwrap_or(0);
    let cw = v
        .get("cacheCreationInputTokens")
        .or_else(|| v.get("cache_creation_input_tokens"))
        .and_then(|x| x.as_u64())
        .unwrap_or(0);
    (inp, out, cr, cw)
}

fn strip_claude_1m_suffix(model: &str) -> &str {
    let trimmed = model.trim();
    if trimmed.len() >= 4 && trimmed[trimmed.len() - 4..].eq_ignore_ascii_case("[1m]") {
        trimmed[..trimmed.len() - 4].trim()
    } else {
        trimmed
    }
}

/// Extract primary turn usage + any auxiliary per-model usages (e.g., Haiku/Sonnet subagents)
/// from a Claude CLI `"result"` frame so multi-model subagent work is never dropped and heavy
/// subagent runs never overwrite the parent session's root model or context window.
fn extract_claude_result_usages(
    val: &Value,
    preferred_root_model: Option<&str>,
) -> (Option<ClaudePrimaryUsage>, Vec<ClaudeAuxModelUsage>) {
    let preferred_clean = preferred_root_model
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let top_quad = val
        .get("usage")
        .map(parse_claude_usage_quad)
        .unwrap_or((0, 0, 0, 0));

    if let Some(map) = val.get("modelUsage").and_then(|v| v.as_object()) {
        let mut entries: Vec<(String, (u64, u64, u64, u64))> = map
            .iter()
            .filter(|(k, _)| !k.trim().is_empty())
            .map(|(k, v)| (k.clone(), parse_claude_usage_quad(v)))
            .filter(|(_, (i, o, cr, cw))| *i > 0 || *o > 0 || *cr > 0 || *cw > 0)
            .collect();
        if !entries.is_empty() {
            entries.sort_by(|a, b| a.0.cmp(&b.0));
            let preferred_idx = preferred_clean.and_then(|pref| {
                // 1. Exact case-insensitive match
                if let Some(idx) = entries
                    .iter()
                    .position(|(k, _)| k.trim().eq_ignore_ascii_case(pref))
                {
                    return Some(idx);
                }
                // 2. Stripped `[1m]` suffix match
                let pref_base = strip_claude_1m_suffix(pref);
                if !pref_base.is_empty() {
                    if let Some(idx) = entries.iter().position(|(k, _)| {
                        strip_claude_1m_suffix(k).eq_ignore_ascii_case(pref_base)
                    }) {
                        return Some(idx);
                    }
                    // 3. Family alias fallback (`opus`, `sonnet`, `haiku`)
                    let pref_lower = pref_base.to_ascii_lowercase();
                    if matches!(pref_lower.as_str(), "opus" | "sonnet" | "haiku")
                        && let Some(idx) = entries.iter().position(|(k, _)| {
                            strip_claude_1m_suffix(k)
                                .to_ascii_lowercase()
                                .contains(&pref_lower)
                        })
                    {
                        return Some(idx);
                    }
                }
                None
            });
            let dom_idx = preferred_idx
                .or_else(|| {
                    let dominant_model = select_dominant_claude_model(val);
                    dominant_model
                        .as_deref()
                        .and_then(|dm| entries.iter().position(|(k, _)| k == dm))
                })
                .unwrap_or(0);
            let (dom_name, mut dom_quad) = entries.remove(dom_idx);
            let reported_window = extract_claude_model_context_window(val, Some(&dom_name));
            if entries.is_empty() {
                dom_quad = (
                    dom_quad.0.max(top_quad.0),
                    dom_quad.1.max(top_quad.1),
                    dom_quad.2.max(top_quad.2),
                    dom_quad.3.max(top_quad.3),
                );
            }
            let extras = entries
                .into_iter()
                .map(|(m, (i, o, cr, cw))| (m, i, o, cr, cw))
                .collect();
            return (
                Some((
                    Some(dom_name),
                    reported_window,
                    dom_quad.0,
                    dom_quad.1,
                    dom_quad.2,
                    dom_quad.3,
                )),
                extras,
            );
        }
    }

    let fallback_model = preferred_clean
        .map(ToOwned::to_owned)
        .or_else(|| select_dominant_claude_model(val));
    let reported_window = extract_claude_model_context_window(val, fallback_model.as_deref());
    if top_quad.0 > 0 || top_quad.1 > 0 || top_quad.2 > 0 || top_quad.3 > 0 {
        return (
            Some((
                fallback_model,
                reported_window,
                top_quad.0,
                top_quad.1,
                top_quad.2,
                top_quad.3,
            )),
            Vec::new(),
        );
    }
    (None, Vec::new())
}

fn select_dominant_claude_model(val: &Value) -> Option<String> {
    if let Some(map) = val.get("modelUsage").and_then(|v| v.as_object()) {
        let best = map
            .iter()
            .filter(|(k, _)| !k.trim().is_empty())
            .max_by(|(k_a, v_a), (k_b, v_b)| {
                let total = |v: &Value| -> u64 {
                    let inp = v
                        .get("inputTokens")
                        .or_else(|| v.get("input_tokens"))
                        .and_then(|x| x.as_u64())
                        .unwrap_or(0);
                    let out = v
                        .get("outputTokens")
                        .or_else(|| v.get("output_tokens"))
                        .and_then(|x| x.as_u64())
                        .unwrap_or(0);
                    let cr = v
                        .get("cacheReadInputTokens")
                        .or_else(|| v.get("cache_read_input_tokens"))
                        .and_then(|x| x.as_u64())
                        .unwrap_or(0);
                    let cw = v
                        .get("cacheCreationInputTokens")
                        .or_else(|| v.get("cache_creation_input_tokens"))
                        .and_then(|x| x.as_u64())
                        .unwrap_or(0);
                    inp.saturating_add(out)
                        .saturating_add(cr)
                        .saturating_add(cw)
                };
                total(v_a).cmp(&total(v_b)).then_with(|| k_a.cmp(k_b))
            })
            .map(|(k, _)| k.clone());
        if best.is_some() {
            return best;
        }
    }
    val.get("model")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .map(ToOwned::to_owned)
}

fn extract_claude_model_context_window(val: &Value, dominant_model: Option<&str>) -> Option<u64> {
    let map = val.get("modelUsage").and_then(|v| v.as_object())?;
    let entry = dominant_model
        .and_then(|m| map.get(m))
        .or_else(|| map.values().next())?;
    entry
        .get("contextWindow")
        .or_else(|| entry.get("context_window"))
        .and_then(|v| v.as_u64())
        .filter(|&w| w > 0)
}

async fn wait_claude_init_response(
    shim: &mut orbit_shim::ShimClient,
    shim_seq_tracker: &std::sync::atomic::AtomicU64,
) -> Result<Value, String> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    loop {
        let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
        if rem.is_zero() {
            return Err("Claude Code control_request initialize timed out".into());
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
                        if val.get("type").and_then(|v| v.as_str()) == Some("control_response")
                            && val.pointer("/response/request_id").and_then(|v| v.as_str())
                                == Some("init_1")
                        {
                            if val.pointer("/response/subtype").and_then(|v| v.as_str())
                                == Some("error")
                            {
                                let err_msg = val
                                    .pointer("/response/error")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("Claude Code initialize rejected");
                                return Err(err_msg.to_string());
                            }
                            return Ok(val);
                        }
                    }
                    ShimFrame::Exited { code } => {
                        return Err(format!("claude exited early during init ({code:?})"));
                    }
                    _ => {}
                }
            }
            _ => return Err("claude shim closed during init".into()),
        }
    }
}

fn claude_mode_flag(mode: &SessionMode) -> &'static str {
    match mode {
        SessionMode::Default => "default",
        // Auto (Guardian) maps to Claude's approval-gating mode so Orbit's daemon receives
        // `can_use_tool` control requests and evaluates them through Guardian.
        SessionMode::Auto => "default",
        SessionMode::AcceptEdits => "acceptEdits",
        SessionMode::Plan => "plan",
        SessionMode::FullAccess => "bypassPermissions",
        SessionMode::Custom(_) => "default",
    }
}

#[allow(clippy::too_many_arguments)]
async fn handle_claude_control_request(
    val: &Value,
    current_mode: &SessionMode,
    workspace_cwd: &Path,
    last_plan_file_path: Option<&str>,
    last_assistant_text: Option<&str>,
    active_turn_id: &Option<String>,
    frame_seq: Option<u64>,
    shim: &orbit_shim::ShimClient,
    pending_perms: &mut HashMap<String, PendingClaudePerm>,
    pending_perm_order: &mut VecDeque<String>,
    resolved_perms: &crate::driver::ResolvedPermissionTracker,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let Some(ctrl_req_id) = val.get("request_id").and_then(|v| v.as_str()) else {
        return;
    };
    let provider_rpc_id_json =
        serde_json::to_string(ctrl_req_id).unwrap_or_else(|_| "null".to_string());
    if resolved_perms
        .lookup_resolved(&provider_rpc_id_json, frame_seq)
        .is_some()
    {
        return;
    }
    let req = &val["request"];
    if req.get("subtype").and_then(|v| v.as_str()) != Some("can_use_tool") {
        return;
    }

    let tool_name = req
        .get("tool_name")
        .and_then(|v| v.as_str())
        .unwrap_or("Tool");
    let tool_use_id = req
        .get("tool_use_id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let input = req.get("input").cloned().unwrap_or_else(|| json!({}));
    let suggestions = req
        .get("permission_suggestions")
        .cloned()
        .unwrap_or_else(|| json!([]));

    if tool_name == "AskUserQuestion" {
        let q_arr = input
            .get("questions")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        let mut items = Vec::new();
        let mut q_texts = Vec::new();
        for (i, q) in q_arr.iter().enumerate() {
            let qt = q
                .get("question")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let opts = q
                .get("options")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|o| {
                            o.get("label")
                                .and_then(|l| l.as_str())
                                .map(ToOwned::to_owned)
                        })
                        .collect()
                })
                .unwrap_or_default();
            q_texts.push(qt.clone());
            items.push(QuestionItem {
                id: format!("cq_{i}"),
                header: q
                    .get("header")
                    .and_then(|v| v.as_str())
                    .map(ToOwned::to_owned),
                question: qt,
                options: opts,
                is_multi_select: q
                    .get("multiSelect")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false),
            });
        }
        let req_id = format!("clq_{}", Uuid::new_v4().simple());
        pending_perms.insert(
            req_id.clone(),
            PendingClaudePerm {
                control_request_id: ctrl_req_id.to_string(),
                tool_use_id,
                original_input: input,
                permission_suggestions: suggestions,
                is_question: true,
                question_texts: q_texts,
                original_plan_markdown: String::new(),
                source_shim_seq: frame_seq.unwrap_or(0),
            },
        );
        pending_perm_order.push_back(req_id.clone());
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
                questions: items,
            })
            .await;
        return;
    }

    let existing_req_id = pending_perms
        .iter()
        .find(|(_, p)| !p.is_question && p.control_request_id == ctrl_req_id)
        .map(|(id, _)| id.clone());
    let req_id = existing_req_id.unwrap_or_else(|| format!("clp_{}", Uuid::new_v4().simple()));
    let raw_title = req
        .get("title")
        .or_else(|| req.get("description"))
        .and_then(|v| v.as_str())
        .map(ToOwned::to_owned);

    let mut plan_approval = orbit_protocol::extract_plan_approval_from_tool_input(
        tool_name,
        &input,
        raw_title.as_deref(),
        matches!(current_mode, SessionMode::Plan),
        Some("exit_plan_mode"),
    );
    if let Some(ref mut plan) = plan_approval {
        crate::plan_approval::enrich_plan_payload(
            plan,
            workspace_cwd,
            last_plan_file_path,
            last_assistant_text,
        );
    }

    // In `SessionMode::FullAccess`, auto-approve any non-plan, non-question `can_use_tool` request
    // (parity with Codex, Antigravity, Pi, and ACP drivers; Orbit PreToolUse hooks & Deny rules
    // already ran via `internal-pre-tool-use` before `can_use_tool`).
    if plan_approval.is_none() && matches!(current_mode, SessionMode::FullAccess) {
        let resp = json!({
            "type": "control_response",
            "response": {
                "subtype": "success",
                "request_id": ctrl_req_id,
                "response": {
                    "behavior": "allow",
                    "updatedInput": &input,
                    "updatedPermissions": json!([]),
                    "toolUseID": &tool_use_id,
                    "decisionClassification": "user_temporary"
                }
            }
        });
        let _ = shim.write_stdin_line(resp.to_string()).await;
        return;
    }

    let title = if let Some(ref plan) = plan_approval {
        plan.plan_title
            .clone()
            .unwrap_or_else(|| "Review implementation plan".to_string())
    } else {
        raw_title.unwrap_or_else(|| format!("Claude wants to use {tool_name}"))
    };
    let detail = map_claude_tool_detail(tool_name, &input, None);
    let allowed_decisions = if plan_approval.is_some() {
        vec!["allow".into(), "deny".into()]
    } else {
        vec!["allow".into(), "allow_always".into(), "deny".into()]
    };
    let original_plan_markdown = plan_approval
        .as_ref()
        .map(|p| p.plan_markdown.clone())
        .unwrap_or_default();
    let provider_routing_json = json!({
        "tool_use_id": tool_use_id,
        "original_input": input,
        "permission_suggestions": suggestions,
        "original_plan_markdown": original_plan_markdown,
    })
    .to_string();

    pending_perms.insert(
        req_id.clone(),
        PendingClaudePerm {
            control_request_id: ctrl_req_id.to_string(),
            tool_use_id,
            original_input: input,
            permission_suggestions: suggestions,
            is_question: false,
            question_texts: Vec::new(),
            original_plan_markdown,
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
    let _ = evt_tx
        .send(DriverEvent::StatusChanged(
            AgentStatus::AwaitingPermission {
                turn_id: active_turn_id.clone().unwrap_or_default(),
                request_id: req_id,
            },
        ))
        .await;
}

pub fn map_claude_tool_detail(
    name: &str,
    input: &Value,
    output_preview: Option<String>,
) -> ToolCallDetail {
    match name {
        "Bash" => ToolCallDetail::Shell {
            command: input
                .get("command")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            cwd: None,
            exit_code: None,
            output_preview,
        },
        "Read" => ToolCallDetail::FileRead {
            path: input
                .get("file_path")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            start_line: input
                .get("offset")
                .and_then(|v| v.as_u64())
                .map(|n| n as u32),
            end_line: input
                .get("limit")
                .and_then(|v| v.as_u64())
                .map(|n| n as u32),
        },
        "Edit" | "Write" | "MultiEdit" => {
            let path = input
                .get("file_path")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let diff = match (
                input.get("old_string").and_then(|v| v.as_str()),
                input.get("new_string").and_then(|v| v.as_str()),
            ) {
                (Some(o), Some(n)) => crate::build_compact_unified_diff(&path, o, n),
                _ => None,
            };
            ToolCallDetail::FileEdit {
                path,
                unified_diff: diff,
            }
        }
        "Grep" | "Glob" => ToolCallDetail::Search {
            query: input
                .get("pattern")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            scope: input
                .get("path")
                .and_then(|v| v.as_str())
                .map(ToOwned::to_owned),
        },
        name if crate::managed_dispatch::is_launch(name) => {
            crate::managed_dispatch::detail(input, &Value::Null, None)
        }
        "Task" | "Agent" => ToolCallDetail::Subagent {
            child_agent_id: None,
            role: input
                .get("description")
                .or_else(|| input.get("subagent_type"))
                .and_then(|v| v.as_str())
                .unwrap_or("subagent")
                .to_string(),
            prompt_preview: input
                .get("prompt")
                .and_then(|v| v.as_str())
                .map(|s| truncate_claude(s, 240))
                .unwrap_or_default(),
        },
        _ => ToolCallDetail::Generic {
            tool_name: name.to_string(),
            arguments_json: input.to_string(),
        },
    }
}

fn looks_like_claude_bg_launch(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    lower.contains("running in the background")
        || lower.contains("running in background")
        || lower.contains("background task")
        || lower.contains("background shell")
}

fn extract_claude_tool_result_text(v: &Value) -> String {
    if let Some(s) = v.as_str() {
        return truncate_claude(&sanitize_claude_visible_text(s), 800);
    }
    if let Some(arr) = v.as_array() {
        let joined: String = arr
            .iter()
            .filter_map(|b| b.get("text").and_then(|t| t.as_str()))
            .collect::<Vec<_>>()
            .join("\n");
        return truncate_claude(&sanitize_claude_visible_text(&joined), 800);
    }
    String::new()
}

// --- Claude Code OAuth Quota Probe (`~/.claude/.credentials.json` + macOS Keychain) ---

#[derive(Deserialize)]
struct ClaudeCredentialsFile {
    #[serde(rename = "claudeAiOauth")]
    claude_ai_oauth: Option<ClaudeOAuthEntry>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClaudeOAuthEntry {
    access_token: Option<String>,
    subscription_type: Option<String>,
    rate_limit_tier: Option<String>,
}

pub async fn probe_claude_quota() -> ProviderQuotaSnapshot {
    let cfg_dir = std::env::var("CLAUDE_CONFIG_DIR")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            std::env::var_os("HOME")
                .filter(|h| !h.is_empty())
                .or_else(|| std::env::var_os("USERPROFILE").filter(|h| !h.is_empty()))
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from("."))
                .join(".claude")
        });
    let allow_keychain = cfg!(target_os = "macos")
        && claude_keychain_probe_opt_in_from_value(
            std::env::var(CLAUDE_KEYCHAIN_PROBE_OPT_IN_ENV)
                .ok()
                .as_deref(),
        );
    probe_claude_quota_with_options(&cfg_dir, None, allow_keychain).await
}

/// Strictly read-only per-slot Claude quota probe reading credentials inside `config_dir`
/// without accessing the host keychain or calling OAuth refresh tokens.
pub async fn probe_claude_quota_in_dir(
    config_dir: &Path,
    slot_id: Option<&str>,
) -> ProviderQuotaSnapshot {
    probe_claude_quota_with_options(config_dir, slot_id, false).await
}

async fn probe_claude_quota_with_options(
    cfg_dir: &Path,
    slot_id: Option<&str>,
    allow_keychain: bool,
) -> ProviderQuotaSnapshot {
    let slot_opt = slot_id.map(ToOwned::to_owned);
    let raw_creds = load_claude_credentials_json_with(
        cfg_dir,
        allow_keychain,
        claude_keychain_negative_cache(),
        std::time::Instant::now(),
        || async {
            #[cfg(target_os = "macos")]
            {
                if let Ok(out) = tokio::process::Command::new("security")
                    .args([
                        "find-generic-password",
                        "-w",
                        "-s",
                        "Claude Code-credentials",
                    ])
                    .output()
                    .await
                    && out.status.success()
                {
                    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
                    if !s.is_empty() {
                        return Some(s);
                    }
                }
            }
            None
        },
    )
    .await;
    let Some(raw) = raw_creds else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("Claude OAuth credentials not found".into()),
            updated_at: Utc::now(),
        };
    };

    let Ok(parsed) = serde_json::from_str::<ClaudeCredentialsFile>(&raw) else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("invalid Claude credentials JSON".into()),
            updated_at: Utc::now(),
        };
    };

    let Some(oauth) = parsed.claude_ai_oauth else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("Claude configured via API key (no subscription window)".into()),
            updated_at: Utc::now(),
        };
    };
    let Some(token) = oauth.access_token else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("missing Claude accessToken".into()),
            updated_at: Utc::now(),
        };
    };

    let account_label = match (
        oauth.subscription_type.as_deref(),
        oauth.rate_limit_tier.as_deref(),
    ) {
        (Some(sub), Some(tier)) => {
            let suffix = tier.split('_').next_back().unwrap_or("");
            Some(
                format!("Claude {} {}", sub.to_uppercase(), suffix)
                    .trim()
                    .to_string(),
            )
        }
        (Some(sub), None) => Some(format!("Claude {}", sub.to_uppercase())),
        _ => None,
    };

    let Ok(client) = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
    else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            account_slot_id: slot_opt,
            account_label,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("http client init failed".into()),
            updated_at: Utc::now(),
        };
    };

    let resp = client
        .get("https://api.anthropic.com/api/oauth/usage")
        .header("Authorization", format!("Bearer {token}"))
        .header("Accept", "application/json")
        .header("anthropic-beta", "oauth-2025-04-20")
        .send()
        .await;

    match resp {
        Ok(r) if r.status().is_success() => {
            if let Ok(val) = r.json::<Value>().await {
                let mut windows = Vec::new();
                for (key, title) in [
                    ("five_hour", "Claude · 5-Hour Window"),
                    ("seven_day", "Claude · Weekly Window"),
                    ("seven_day_opus", "Claude · Weekly Opus"),
                ] {
                    if let Some(w) = val.get(key)
                        && let Some(util) = w.get("utilization").and_then(|v| v.as_f64())
                    {
                        let resets_at = w
                            .get("resets_at")
                            .and_then(|v| v.as_str())
                            .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                            .map(|d| d.with_timezone(&Utc));
                        windows.push(QuotaWindow {
                            label: title.to_string(),
                            used_percent: util as f32,
                            resets_at,
                            unknown: false,
                        });
                    }
                }
                ProviderQuotaSnapshot {
                    provider: ProviderKind::ClaudeCode,
                    account_slot_id: slot_opt,
                    account_label,
                    windows,
                    credits_remaining: None,
                    error: None,
                    updated_at: Utc::now(),
                }
            } else {
                ProviderQuotaSnapshot {
                    provider: ProviderKind::ClaudeCode,
                    account_slot_id: slot_opt,
                    account_label,
                    windows: Vec::new(),
                    credits_remaining: None,
                    error: Some("invalid usage JSON from Anthropic".into()),
                    updated_at: Utc::now(),
                }
            }
        }
        Ok(r) => ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            account_slot_id: slot_opt,
            account_label,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some(format!("HTTP {}", r.status())),
            updated_at: Utc::now(),
        },
        Err(e) => ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            account_slot_id: slot_opt,
            account_label,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some(e.to_string()),
            updated_at: Utc::now(),
        },
    }
}

/// Summary of a Tier-1 Claude Code JSONL session migration across `CLAUDE_CONFIG_DIR` slots.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClaudeTransferReport {
    pub session_id: String,
    pub target_jsonl_path: PathBuf,
    pub kept_records: usize,
    pub dropped_empty_envelopes: usize,
    pub reparented_links: usize,
    pub mid_tool_loop: bool,
}

pub fn encode_claude_project_dir_name(cwd: &Path) -> String {
    cwd.to_string_lossy()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect()
}

fn find_claude_session_file(
    config_dir: &Path,
    session_id: &str,
    expected_cwd: &Path,
) -> Result<PathBuf, String> {
    let projects_dir = config_dir.join("projects");
    let encoded = encode_claude_project_dir_name(expected_cwd);
    let direct = projects_dir
        .join(&encoded)
        .join(format!("{session_id}.jsonl"));
    if direct.is_file() {
        return Ok(direct);
    }
    if let Ok(entries) = std::fs::read_dir(&projects_dir) {
        for entry in entries.filter_map(Result::ok) {
            let candidate = entry.path().join(format!("{session_id}.jsonl"));
            if candidate.is_file() {
                return Ok(candidate);
            }
        }
    }
    Err(format!(
        "source Claude session `{session_id}.jsonl` not found under {}",
        projects_dir.display()
    ))
}

fn strip_claude_thinking_blocks(val: &mut Value) -> bool {
    let Some(content) = val
        .pointer_mut("/message/content")
        .and_then(|v| v.as_array_mut())
    else {
        return false;
    };
    content.retain(|block| {
        let bt = block.get("type").and_then(|v| v.as_str()).unwrap_or("");
        bt != "thinking" && bt != "redacted_thinking"
    });
    content.is_empty()
}

fn resolve_reparented_uuid(
    parent_id: &str,
    reparent_map: &HashMap<String, Option<String>>,
) -> Option<String> {
    let mut current = parent_id.to_string();
    let mut visited = HashSet::new();
    while let Some(next_opt) = reparent_map.get(&current) {
        if !visited.insert(current.clone()) {
            return None;
        }
        let next = next_opt.as_ref()?;
        current = next.clone();
    }
    Some(current)
}

/// Sanitize and transfer a Claude JSONL session from `source_config_dir` to `target_config_dir`:
/// - `C4`: Validates JSONL `cwd` fields match `expected_cwd` (prevents `a_b` vs `a-b` collision).
/// - `C1`: Strips `thinking` / `redacted_thinking` blocks.
/// - `C2`: Drops empty assistant envelopes (`content: []`) & reparents downstream `parentUuid`s.
/// - `C3`: Detects unresolved `tool_use` without matching `tool_result` (`mid_tool_loop = true`).
pub fn transfer_claude_session(
    source_config_dir: &Path,
    target_config_dir: &Path,
    session_id: &str,
    expected_cwd: &Path,
) -> Result<ClaudeTransferReport, String> {
    let src_path = find_claude_session_file(source_config_dir, session_id, expected_cwd)?;
    let raw = std::fs::read_to_string(&src_path)
        .map_err(|e| format!("failed to read source Claude JSONL: {e}"))?;

    let expected_cwd_norm =
        std::fs::canonicalize(expected_cwd).unwrap_or_else(|_| expected_cwd.to_path_buf());
    let mut parsed: Vec<Value> = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        if let Some(rec_cwd) = val
            .get("cwd")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
        {
            let rec_path = std::fs::canonicalize(Path::new(rec_cwd))
                .unwrap_or_else(|_| PathBuf::from(rec_cwd));
            if rec_path != expected_cwd_norm && Path::new(rec_cwd) != expected_cwd {
                return Err(format!(
                    "Claude path-encoding collision blocked: session cwd `{rec_cwd}` != expected `{}`",
                    expected_cwd.display()
                ));
            }
        }
        parsed.push(val);
    }

    let mut reparent_map: HashMap<String, Option<String>> = HashMap::new();
    let mut kept: Vec<Value> = Vec::with_capacity(parsed.len());
    let mut dropped_empty_envelopes = 0usize;
    let mut pending_tool_uses: HashSet<String> = HashSet::new();

    for mut rec in parsed {
        let rec_type = rec.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let msg_role = rec
            .pointer("/message/role")
            .and_then(|v| v.as_str())
            .unwrap_or(rec_type);
        if msg_role == "assistant" && strip_claude_thinking_blocks(&mut rec) {
            dropped_empty_envelopes += 1;
            if let Some(uuid) = rec.get("uuid").and_then(|v| v.as_str()) {
                let parent = rec
                    .get("parentUuid")
                    .and_then(|v| v.as_str())
                    .map(ToOwned::to_owned);
                reparent_map.insert(uuid.to_string(), parent);
            }
            continue;
        }

        if let Some(content) = rec.pointer("/message/content").and_then(|v| v.as_array()) {
            for block in content {
                match block.get("type").and_then(|v| v.as_str()).unwrap_or("") {
                    "tool_use" => {
                        if let Some(id) = block.get("id").and_then(|v| v.as_str()) {
                            pending_tool_uses.insert(id.to_string());
                        }
                    }
                    "tool_result" => {
                        if let Some(id) = block.get("tool_use_id").and_then(|v| v.as_str()) {
                            pending_tool_uses.remove(id);
                        }
                    }
                    _ => {}
                }
            }
        }
        kept.push(rec);
    }

    let mut reparented_links = 0usize;
    for rec in &mut kept {
        if let Some(parent_uuid) = rec
            .get("parentUuid")
            .and_then(|v| v.as_str())
            .map(ToOwned::to_owned)
            && reparent_map.contains_key(&parent_uuid)
        {
            match resolve_reparented_uuid(&parent_uuid, &reparent_map) {
                Some(new_parent) => rec["parentUuid"] = json!(new_parent),
                None => rec["parentUuid"] = Value::Null,
            }
            reparented_links += 1;
        }
    }

    let encoded_target_dir = encode_claude_project_dir_name(expected_cwd);
    let target_jsonl_path = target_config_dir
        .join("projects")
        .join(encoded_target_dir)
        .join(format!("{session_id}.jsonl"));
    if let Some(parent) = target_jsonl_path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create target Claude project dir: {e}"))?;
    }
    let tmp_path = target_jsonl_path.with_extension("jsonl.tmp");
    let mut serialized = String::new();
    for rec in &kept {
        let line = serde_json::to_string(rec)
            .map_err(|e| format!("failed to serialize Claude record: {e}"))?;
        serialized.push_str(&line);
        serialized.push('\n');
    }
    std::fs::write(&tmp_path, serialized.as_bytes())
        .map_err(|e| format!("failed to write target Claude tmp: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&tmp_path, std::fs::Permissions::from_mode(0o600));
    }
    std::fs::rename(&tmp_path, &target_jsonl_path)
        .map_err(|e| format!("failed to rename target Claude JSONL: {e}"))?;

    Ok(ClaudeTransferReport {
        session_id: session_id.to_string(),
        target_jsonl_path,
        kept_records: kept.len(),
        dropped_empty_envelopes,
        reparented_links,
        mid_tool_loop: !pending_tool_uses.is_empty(),
    })
}

const CLAUDE_KEYCHAIN_PROBE_OPT_IN_ENV: &str = "ORBIT_ALLOW_CLAUDE_KEYCHAIN_PROBE";
const CLAUDE_KEYCHAIN_FAILURE_BACKOFF: Duration = Duration::from_secs(600);

fn claude_keychain_probe_opt_in_from_value(value: Option<&str>) -> bool {
    value.is_some_and(|raw| {
        matches!(
            raw.trim().to_ascii_lowercase().as_str(),
            "1" | "true" | "yes" | "on"
        )
    })
}

fn claude_keychain_negative_cache() -> &'static std::sync::Mutex<Option<std::time::Instant>> {
    static CACHE: std::sync::OnceLock<std::sync::Mutex<Option<std::time::Instant>>> =
        std::sync::OnceLock::new();
    CACHE.get_or_init(|| std::sync::Mutex::new(None))
}

async fn load_claude_credentials_json_with<F, Fut>(
    cfg_dir: &Path,
    allow_keychain_fallback: bool,
    negative_cache: &std::sync::Mutex<Option<std::time::Instant>>,
    now: std::time::Instant,
    keychain_probe: F,
) -> Option<String>
where
    F: FnOnce() -> Fut,
    Fut: std::future::Future<Output = Option<String>>,
{
    if let Ok(raw) = tokio::fs::read_to_string(cfg_dir.join(".credentials.json")).await {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }

    if !allow_keychain_fallback {
        return None;
    }

    {
        let guard = match negative_cache.lock() {
            Ok(g) => g,
            Err(poisoned) => poisoned.into_inner(),
        };
        if let Some(last_failure) = *guard
            && now.saturating_duration_since(last_failure) < CLAUDE_KEYCHAIN_FAILURE_BACKOFF
        {
            return None;
        }
    }

    let result = keychain_probe()
        .await
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());

    let mut guard = match negative_cache.lock() {
        Ok(g) => g,
        Err(poisoned) => poisoned.into_inner(),
    };
    if result.is_some() {
        *guard = None;
    } else {
        *guard = Some(now);
    }

    result
}

fn truncate_claude(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        s.to_string()
    } else {
        let mut out: String = s.chars().take(max_chars).collect();
        out.push_str("...");
        out
    }
}

// --- Paseo-Aligned Claude Code First-Party Model Manifest (`model-manifest.ts`) ---

struct ClaudeManifestRow {
    id: &'static str,
    label: &'static str,
    description: &'static str,
    min_version: Option<(u32, u32, u32)>,
    default_priority: u8,
    default_effort: Option<ReasoningEffort>,
    efforts: &'static [ReasoningEffort],
    supports_fast_mode: bool,
}

const EFFORTS_XHIGH: &[ReasoningEffort] = &[
    ReasoningEffort::Low,
    ReasoningEffort::Medium,
    ReasoningEffort::High,
    ReasoningEffort::Xhigh,
    ReasoningEffort::Max,
];

const EFFORTS_STANDARD: &[ReasoningEffort] = &[
    ReasoningEffort::Low,
    ReasoningEffort::Medium,
    ReasoningEffort::High,
    ReasoningEffort::Max,
];

const CLAUDE_MANIFEST: &[ClaudeManifestRow] = &[
    ClaudeManifestRow {
        id: "claude-opus-5-5",
        label: "Opus 5.5",
        description: "Opus 5.5 · Latest release",
        min_version: Some((2, 1, 280)),
        default_priority: 3,
        default_effort: Some(ReasoningEffort::Medium),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: true,
    },
    ClaudeManifestRow {
        id: "claude-fable-5-2",
        label: "Fable 5.2",
        description: "Fable 5.2 · Most powerful model",
        min_version: Some((2, 1, 321)),
        default_priority: 0,
        default_effort: Some(ReasoningEffort::Medium),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: false,
    },
    ClaudeManifestRow {
        id: "claude-sonnet-5-5",
        label: "Sonnet 5.5",
        description: "Sonnet 5.5 · Best for everyday tasks",
        min_version: Some((2, 1, 284)),
        default_priority: 0,
        default_effort: Some(ReasoningEffort::Medium),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: false,
    },
    ClaudeManifestRow {
        id: "claude-haiku-5-5",
        label: "Haiku 5.5",
        description: "Haiku 5.5 · Fastest for quick answers",
        min_version: Some((2, 1, 293)),
        default_priority: 0,
        default_effort: Some(ReasoningEffort::Medium),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: false,
    },
    ClaudeManifestRow {
        id: "claude-opus-5",
        label: "Opus 5",
        description: "Opus 5 · Previous release",
        min_version: Some((2, 1, 219)),
        default_priority: 2,
        default_effort: Some(ReasoningEffort::High),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: true,
    },
    ClaudeManifestRow {
        id: "claude-fable-5-1",
        label: "Fable 5.1",
        description: "Fable 5.1 · Previous release",
        min_version: None,
        default_priority: 0,
        default_effort: Some(ReasoningEffort::High),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: false,
    },
    ClaudeManifestRow {
        id: "claude-sonnet-5",
        label: "Sonnet 5",
        description: "Sonnet 5 · Previous release",
        min_version: None,
        default_priority: 0,
        default_effort: Some(ReasoningEffort::High),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: false,
    },
    ClaudeManifestRow {
        id: "claude-opus-4-8",
        label: "Opus 4.8",
        description: "Opus 4.8 · Previous release",
        min_version: None,
        default_priority: 1,
        default_effort: Some(ReasoningEffort::High),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: true,
    },
    ClaudeManifestRow {
        id: "claude-opus-4-6",
        label: "Opus 4.6",
        description: "Opus 4.6 · Most capable for complex work",
        min_version: None,
        default_priority: 0,
        default_effort: Some(ReasoningEffort::High),
        efforts: EFFORTS_STANDARD,
        supports_fast_mode: true,
    },
    ClaudeManifestRow {
        id: "claude-sonnet-4-6",
        label: "Sonnet 4.6",
        description: "Sonnet 4.6 · Best for everyday tasks",
        min_version: None,
        default_priority: 0,
        default_effort: Some(ReasoningEffort::High),
        efforts: EFFORTS_STANDARD,
        supports_fast_mode: false,
    },
    ClaudeManifestRow {
        id: "claude-haiku-4-5",
        label: "Haiku 4.5",
        description: "Haiku 4.5 · Previous release",
        min_version: None,
        default_priority: 0,
        default_effort: None,
        efforts: &[],
        supports_fast_mode: false,
    },
];

fn parse_semver_prefix(raw: &str) -> Option<(u32, u32, u32)> {
    for tok in raw.split_whitespace() {
        let cleaned = tok.trim_start_matches('v');
        let mut parts = cleaned.split(['.', '-']);
        if let (Some(a), Some(b), Some(c)) = (parts.next(), parts.next(), parts.next())
            && let (Ok(maj), Ok(min), Ok(pat)) =
                (a.parse::<u32>(), b.parse::<u32>(), c.parse::<u32>())
        {
            return Some((maj, min, pat));
        }
    }
    None
}

fn build_claude_catalog_for_version(version: Option<(u32, u32, u32)>) -> ProviderModelCatalog {
    let eligible: Vec<&ClaudeManifestRow> = CLAUDE_MANIFEST
        .iter()
        .filter(|row| match (row.min_version, version) {
            (Some(min_v), Some(cur_v)) => cur_v >= min_v,
            _ => true,
        })
        .collect();

    let best_default_id = eligible
        .iter()
        .max_by_key(|row| row.default_priority)
        .map(|row| row.id);

    let models = eligible
        .into_iter()
        .map(|row| {
            let thinking_options = row
                .efforts
                .iter()
                .map(|eff| ThinkingOptionSpec {
                    effort: *eff,
                    label: eff.display_label().to_string(),
                    description: None,
                    is_default: Some(*eff) == row.default_effort,
                })
                .collect();

            ProviderModelSpec {
                id: row.id.to_string(),
                label: row.label.to_string(),
                description: row.description.to_string(),
                is_default: Some(row.id) == best_default_id,
                default_effort: row.default_effort,
                thinking_options,
                supports_fast_mode: row.supports_fast_mode,
            }
        })
        .collect();

    ProviderModelCatalog {
        provider: ProviderKind::ClaudeCode,
        models,
        configured_default_model: best_default_id.map(ToOwned::to_owned),
        configured_default_effort: Some(ReasoningEffort::Medium),
    }
}

fn format_claude_fallback_label(id: &str) -> String {
    let trimmed = id.trim();
    if let Some(row) = CLAUDE_MANIFEST
        .iter()
        .find(|r| r.id.eq_ignore_ascii_case(trimmed))
    {
        return row.label.to_string();
    }
    let without_prefix = trimmed
        .strip_prefix("claude-")
        .or_else(|| trimmed.strip_prefix("CLAUDE-"))
        .unwrap_or(trimmed);
    without_prefix
        .split('-')
        .filter(|w| !w.is_empty())
        .map(|w| {
            let mut chars = w.chars();
            match chars.next() {
                Some(first) if first.is_ascii_alphabetic() => {
                    format!("{}{}", first.to_ascii_uppercase(), chars.as_str())
                }
                _ => w.to_string(),
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

fn parse_claude_entry_to_spec(
    entry: &Value,
    id: &str,
    is_default: bool,
    force_prettify_label: bool,
) -> ProviderModelSpec {
    let manifest_row = CLAUDE_MANIFEST
        .iter()
        .find(|r| r.id.eq_ignore_ascii_case(id));

    let raw_display = entry
        .get("displayName")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let label = if force_prettify_label {
        format_claude_fallback_label(id)
    } else if let Some(disp) = raw_display {
        if disp.eq_ignore_ascii_case("default")
            || disp.to_ascii_lowercase().starts_with("default (")
        {
            format_claude_fallback_label(id)
        } else if !disp.bytes().any(|b| b.is_ascii_digit())
            && let Some(row) = manifest_row
        {
            row.label.to_string()
        } else {
            disp.to_string()
        }
    } else {
        format_claude_fallback_label(id)
    };

    let description = entry
        .get("description")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();

    let supports_effort = entry
        .get("supportsEffort")
        .and_then(|v| v.as_bool())
        .unwrap_or(true);

    let mut supported_efforts: Vec<ReasoningEffort> = Vec::new();
    if supports_effort
        && let Some(levels) = entry
            .get("supportedEffortLevels")
            .and_then(|v| v.as_array())
    {
        for lvl in levels {
            if let Some(slug) = lvl.as_str()
                && let Some(eff) = ReasoningEffort::from_slug(slug)
                && eff != ReasoningEffort::Off
                && !supported_efforts.contains(&eff)
            {
                supported_efforts.push(eff);
            }
        }
    }

    let default_effort = if supported_efforts.is_empty() {
        None
    } else if let Some(row_def) = manifest_row.and_then(|r| r.default_effort)
        && supported_efforts.contains(&row_def)
    {
        Some(row_def)
    } else if supported_efforts.contains(&ReasoningEffort::Medium) {
        Some(ReasoningEffort::Medium)
    } else if supported_efforts.contains(&ReasoningEffort::High) {
        Some(ReasoningEffort::High)
    } else {
        supported_efforts.first().copied()
    };

    let thinking_options = supported_efforts
        .into_iter()
        .map(|eff| ThinkingOptionSpec {
            effort: eff,
            label: eff.display_label().to_string(),
            description: None,
            is_default: Some(eff) == default_effort,
        })
        .collect();

    let supports_fast_mode = entry
        .get("supportsFastMode")
        .or_else(|| entry.get("supports_fast_mode"))
        .and_then(|v| v.as_bool())
        .unwrap_or(false);

    ProviderModelSpec {
        id: id.to_string(),
        label,
        description,
        is_default,
        default_effort,
        thinking_options,
        supports_fast_mode,
    }
}

pub(crate) fn parse_claude_initialize_models(init_val: &Value) -> Option<ProviderModelCatalog> {
    let entries = init_val
        .pointer("/response/response/models")
        .or_else(|| init_val.pointer("/response/models"))
        .or_else(|| init_val.get("models"))
        .and_then(|v| v.as_array())?;

    let default_entry = entries.iter().find(|item| {
        item.get("value")
            .and_then(|v| v.as_str())
            .is_some_and(|s| s.eq_ignore_ascii_case("default"))
    });
    let default_model_id = default_entry
        .and_then(|item| item.get("resolvedModel").and_then(|v| v.as_str()))
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);

    let mut models = Vec::new();
    let mut seen_ids = HashSet::new();

    for entry in entries {
        let val_slug = entry
            .get("value")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        if val_slug.eq_ignore_ascii_case("default") {
            continue;
        }
        let Some(id) = entry
            .get("resolvedModel")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| (!val_slug.is_empty()).then_some(val_slug))
        else {
            continue;
        };
        let lower_id = id.to_ascii_lowercase();
        if !seen_ids.insert(lower_id) {
            continue;
        }
        let is_default = default_model_id
            .as_deref()
            .is_some_and(|def| def.eq_ignore_ascii_case(id));
        models.push(parse_claude_entry_to_spec(entry, id, is_default, false));
    }

    if let Some(def_id) = default_model_id.as_deref()
        && !seen_ids.contains(&def_id.to_ascii_lowercase())
        && let Some(def_entry) = default_entry
    {
        models.insert(0, parse_claude_entry_to_spec(def_entry, def_id, true, true));
    }

    if models.is_empty() {
        return None;
    }

    if !models.iter().any(|m| m.is_default)
        && let Some(first) = models.first_mut()
    {
        first.is_default = true;
    }

    let active_default = models
        .iter()
        .find(|m| m.is_default)
        .or_else(|| models.first());
    let configured_default_model =
        default_model_id.or_else(|| active_default.map(|m| m.id.clone()));
    let configured_default_effort = active_default
        .and_then(|m| m.default_effort)
        .or(Some(ReasoningEffort::Medium));

    Some(ProviderModelCatalog {
        provider: ProviderKind::ClaudeCode,
        models,
        configured_default_model,
        configured_default_effort,
    })
}

async fn probe_claude_initialize_models(executable: &Path) -> Option<ProviderModelCatalog> {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let rpc_res = tokio::time::timeout(Duration::from_secs(4), async {
        let mut cmd = crate::headless_tokio_command(executable);
        cmd.args([
            "--output-format",
            "stream-json",
            "--verbose",
            "--input-format",
            "stream-json",
            "--permission-prompt-tool",
            "stdio",
            "--no-session-persistence",
        ])
        .env("NO_COLOR", "1")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
        crate::shell_snapshot::apply_cached_shell_env(&mut cmd);
        let mut child = cmd.spawn().ok()?;

        let mut stdin = child.stdin.take()?;
        let stdout = child.stdout.take()?;
        let mut lines = BufReader::new(stdout).lines();

        let init_req = json!({
            "request_id": "probe_init",
            "type": "control_request",
            "request": { "subtype": "initialize" }
        });
        stdin
            .write_all(format!("{init_req}\n").as_bytes())
            .await
            .ok()?;
        stdin.flush().await.ok()?;

        let mut init_val: Option<Value> = None;
        while let Ok(Some(line)) = lines.next_line().await {
            if let Ok(v) = serde_json::from_str::<Value>(&line)
                && v.get("type").and_then(|t| t.as_str()) == Some("control_response")
                && v.pointer("/response/request_id").and_then(|r| r.as_str()) == Some("probe_init")
            {
                init_val = Some(v);
                break;
            }
        }
        let _ = child.kill().await;
        init_val
    })
    .await
    .ok()
    .flatten()?;

    parse_claude_initialize_models(&rpc_res)
}

pub fn fallback_claude_models() -> ProviderModelCatalog {
    build_claude_catalog_for_version(None)
}

pub async fn probe_claude_models(executable: Option<&Path>) -> ProviderModelCatalog {
    let Some(exe) = executable else {
        return fallback_claude_models();
    };
    if let Some(live) = probe_claude_initialize_models(exe).await {
        return live;
    }
    let ver = tokio::time::timeout(Duration::from_secs(2), async {
        let mut cmd = crate::headless_tokio_command(exe);
        cmd.arg("--version")
            .env("NO_COLOR", "1")
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);
        crate::shell_snapshot::apply_cached_shell_env(&mut cmd);
        let child = cmd.spawn().ok()?;
        let out = child.wait_with_output().await.ok()?;
        parse_semver_prefix(&String::from_utf8_lossy(&out.stdout))
    })
    .await
    .ok()
    .flatten();

    build_claude_catalog_for_version(ver)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ClaudeBgTaskKind {
    Shell,
    Timer,
}

fn classify_claude_background_task_type(task_type: &str) -> Option<ClaudeBgTaskKind> {
    let lower = task_type.trim().to_ascii_lowercase();
    if lower == "local_bash" {
        Some(ClaudeBgTaskKind::Shell)
    } else if matches!(
        lower.as_str(),
        "local_timer" | "timer" | "cron" | "schedule" | "monitor" | "local_monitor"
    ) || lower.contains("timer")
        || lower.contains("cron")
        || lower.contains("schedule")
        || lower.contains("monitor")
    {
        Some(ClaudeBgTaskKind::Timer)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::driver::PromptOrigin;
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;

    fn test_claude_cfg(fork_sid: Option<&str>, native_fork_only: bool) -> SessionLaunchConfig {
        SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_claude_fork_test".into(),
            provider: ProviderKind::ClaudeCode,
            executable: PathBuf::from("/bin/true"),
            orbit_exe: PathBuf::from("/bin/true"),
            shim_socket: std::env::temp_dir().join("orbit_claude_unused.sock"),
            runtime_dir: std::env::temp_dir().join("orbit_claude_test_runtime"),
            cwd: std::env::temp_dir(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: Some("sonnet".into()),
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            resume_session_id: None,
            fork_from_session_id: fork_sid.map(ToOwned::to_owned),
            native_fork_only,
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
            fallback_handoff_context: Some(
                "[Prior Conversation Context in this Workspace]\nUser: hi".into(),
            ),
            persisted_running_bg_tasks: vec![],
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: None,
            acp_spec: None,
        }
    }

    fn sample_cfg(fast_mode: bool) -> SessionLaunchConfig {
        SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_claude_test".into(),
            provider: ProviderKind::ClaudeCode,
            executable: PathBuf::from("/usr/bin/claude"),
            orbit_exe: PathBuf::from("/usr/bin/orbit"),
            shim_socket: PathBuf::from("/tmp/claude.sock"),
            runtime_dir: std::env::temp_dir().join("orbit_claude_sample_runtime"),
            cwd: PathBuf::from("/repo"),
            extra_dirs: Vec::new(),
            attachments_dir: None,
            model: Some("claude-opus-4-6".into()),
            effort: Some(ReasoningEffort::High),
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
    fn build_claude_launch_args_uses_equals_resume_and_fork_session() {
        let cfg = test_claude_cfg(Some("parent-sess-123"), false);
        let args = build_claude_launch_args(
            &cfg,
            ClaudeSessionStartMode::ForkFrom("parent-sess-123"),
            None,
        );
        assert!(args.iter().any(|a| a == "--resume=parent-sess-123"));
        assert!(args.iter().any(|a| a == "--fork-session"));
        assert!(!args.iter().any(|a| a.starts_with("--session-id")));
    }

    #[test]
    fn build_claude_user_frame_omits_empty_session_id() {
        let frame_empty = build_claude_user_frame("", Vec::new(), false);
        assert!(frame_empty.get("session_id").is_none());

        let frame_set = build_claude_user_frame("forked-sess-456", Vec::new(), true);
        assert_eq!(
            frame_set.get("session_id").and_then(|v| v.as_str()),
            Some("forked-sess-456")
        );
        assert_eq!(
            frame_set.get("priority").and_then(|v| v.as_str()),
            Some("next")
        );
    }

    #[tokio::test]
    async fn claude_fork_aborts_when_init_returns_parent_session_id() {
        use orbit_shim::ShimListener;
        use tokio::io::AsyncWriteExt;

        let sock_path = std::env::temp_dir().join(format!(
            "orbit_test_claude_fork_guard_{}.sock",
            Uuid::new_v4().simple()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock claude shim");

        let server = tokio::spawn(async move {
            let mut stream = listener.accept().await.expect("accept");
            let frames = [
                ShimFrame::AttachAck {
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
                },
                ShimFrame::StdoutLine {
                    seq: Some(1),
                    line: json!({
                        "type": "system",
                        "subtype": "init",
                        "session_id": "parent-sess-999",
                        "model": "sonnet"
                    })
                    .to_string(),
                },
            ];
            for f in frames {
                let mut enc = serde_json::to_string(&f).expect("encode");
                enc.push('\n');
                let _ = stream.write_all(enc.as_bytes()).await;
            }
            let _ = stream.flush().await;
            tokio::time::sleep(Duration::from_millis(200)).await;
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect");
        let (_cmd_tx, cmd_rx) = mpsc::channel(8);
        let (evt_tx, mut evt_rx) = mpsc::channel(16);
        let mut cfg = test_claude_cfg(Some("parent-sess-999"), true);
        cfg.shim_socket = sock_path.clone();

        let actor = tokio::spawn(run_claude_actor(
            cfg,
            String::new(),
            shim,
            false,
            true,
            false,
            None,
            None,
            cmd_rx,
            evt_tx,
        ));

        let mut saw_session_init = false;
        while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await {
            if matches!(ev, DriverEvent::SessionInitialized { .. }) {
                saw_session_init = true;
            }
        }
        assert!(
            !saw_session_init,
            "Claude fork must NEVER emit SessionInitialized when init returns parent session_id"
        );
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn launch_args_include_settings_only_when_fast_mode_enabled() {
        let off_args = build_claude_launch_args(
            &sample_cfg(false),
            ClaudeSessionStartMode::Fresh("sess-1"),
            None,
        );
        assert!(!off_args.iter().any(|a| a.starts_with("--settings")));

        let on_args = build_claude_launch_args(
            &sample_cfg(true),
            ClaudeSessionStartMode::Fresh("sess-1"),
            None,
        );
        let idx = on_args
            .iter()
            .position(|a| a == "--settings")
            .expect("--settings flag");
        let parsed: Value = serde_json::from_str(&on_args[idx + 1]).expect("valid settings json");
        assert_eq!(parsed, json!({ "fastMode": true }));
    }

    #[test]
    fn apply_claude_settings_merges_existing_json_cleanly() {
        let mut args = vec![
            "--verbose".to_string(),
            "--settings".to_string(),
            r#"{"theme":"dark"}"#.to_string(),
        ];
        apply_claude_settings_json(&mut args, "fastMode", Value::Bool(true));
        let idx = args
            .iter()
            .position(|a| a == "--settings")
            .expect("settings flag");
        let merged: Value = serde_json::from_str(&args[idx + 1]).expect("merged json");
        assert_eq!(merged["theme"], json!("dark"));
        assert_eq!(merged["fastMode"], json!(true));
        assert_eq!(args.iter().filter(|a| *a == "--settings").count(), 1);

        let mut eq_args = vec![r#"--settings={"a":1}"#.to_string()];
        apply_claude_settings_json(&mut eq_args, "fastMode", Value::Bool(true));
        let raw = eq_args[0]
            .strip_prefix("--settings=")
            .expect("inline settings");
        let merged_eq: Value = serde_json::from_str(raw).expect("merged eq");
        assert_eq!(merged_eq["a"], json!(1));
        assert_eq!(merged_eq["fastMode"], json!(true));
    }

    #[test]
    fn fast_mode_control_request_and_catalog_flags() {
        let req = build_claude_fast_mode_control_request("ctrl_7", true);
        assert_eq!(req["type"], json!("control_request"));
        assert_eq!(req["request_id"], json!("ctrl_7"));
        assert_eq!(req["request"]["subtype"], json!("apply_flag_settings"));
        assert_eq!(req["request"]["settings"]["fastMode"], json!(true));

        let cat = fallback_claude_models();
        let opus = cat
            .models
            .iter()
            .find(|m| m.id == "claude-opus-4-6")
            .expect("opus 4.6");
        let haiku = cat
            .models
            .iter()
            .find(|m| m.id == "claude-haiku-4-5")
            .expect("haiku 4.5");
        assert!(opus.supports_fast_mode);
        assert!(!haiku.supports_fast_mode);
        assert!(claude_model_supports_fast_mode("opus"));
        assert!(claude_model_supports_fast_mode("claude-opus-4-6"));
        assert!(!claude_model_supports_fast_mode("claude-sonnet-4-6"));
        assert!(!claude_model_supports_fast_mode("sonnet"));
    }

    #[test]
    fn apply_claude_settings_preserves_file_path_argument() {
        let mut args = vec![
            "--verbose".to_string(),
            "--settings".to_string(),
            "/path/to/settings.json".to_string(),
        ];
        apply_claude_settings_json(&mut args, "fastMode", Value::Bool(true));
        assert_eq!(args[1], "--settings");
        assert_eq!(args[2], "/path/to/settings.json");
        assert_eq!(args[3], "--settings");
        let parsed: Value = serde_json::from_str(&args[4]).expect("appended settings json");
        assert_eq!(parsed, json!({ "fastMode": true }));

        let mut eq_file_args = vec!["--settings=/etc/claude/settings.json".to_string()];
        apply_claude_settings_json(&mut eq_file_args, "fastMode", Value::Bool(true));
        assert_eq!(eq_file_args[0], "--settings=/etc/claude/settings.json");
        assert_eq!(eq_file_args[1], "--settings");
        let parsed2: Value = serde_json::from_str(&eq_file_args[2]).expect("appended json");
        assert_eq!(parsed2, json!({ "fastMode": true }));
    }

    #[tokio::test]
    async fn claude_live_fast_mode_tracks_multiple_requests_and_surfaces_policy_errors() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let sock_path = std::env::temp_dir().join(format!(
            "orbit_test_claude_fast_ctrl_{}.sock",
            uuid::Uuid::new_v4().simple()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");
        let observed_reqs: Arc<tokio::sync::Mutex<Vec<String>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let observed_bg = Arc::clone(&observed_reqs);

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

            let mut count = 0usize;
            while let Ok(Some(raw)) = lines.next_line().await {
                let Ok(ShimFrame::WriteStdin { line, .. }) =
                    serde_json::from_str::<ShimFrame>(&raw)
                else {
                    continue;
                };
                let Ok(val) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                if val.get("type").and_then(|v| v.as_str()) == Some("control_request")
                    && val.pointer("/request/subtype").and_then(|v| v.as_str())
                        == Some("apply_flag_settings")
                {
                    let rid = val
                        .get("request_id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    observed_bg.lock().await.push(rid.clone());
                    count += 1;
                    match count {
                        1 => {
                            // Real policy error -> must emit level="error" and revert active_fast_mode
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "control_response",
                                    "response": {
                                        "subtype": "error",
                                        "request_id": rid,
                                        "error": "Fast mode is disabled by organization policy"
                                    }
                                }),
                            )
                            .await;
                        }
                        2 => {
                            // Retry after revert -> unsupported subtype -> info notice
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "control_response",
                                    "response": {
                                        "subtype": "error",
                                        "request_id": rid,
                                        "error": "Unknown control request subtype: apply_flag_settings"
                                    }
                                }),
                            )
                            .await;
                            break;
                        }
                        _ => {}
                    }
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

        let actor = tokio::spawn(run_claude_actor(
            cfg,
            "sess_ctrl_1".into(),
            shim,
            false,
            false,
            false,
            None,
            None,
            cmd_rx,
            evt_tx,
        ));
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        // First toggle ON -> rejected by org policy
        cmd_tx
            .send(DriverCommand::SetConfig {
                model: None,
                effort: None,
                fast_mode: Some(true),
                ack: None,
            })
            .await
            .expect("toggle 1");
        let notice1 = loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("notice 1 timeout")
                .expect("ev");
            if !matches!(
                ev,
                DriverEvent::ShimFrameBegin { .. } | DriverEvent::ShimFrameBoundary { .. }
            ) {
                break ev;
            }
        };
        match notice1 {
            DriverEvent::Notice { level, message } => {
                assert_eq!(level, "error");
                assert!(
                    message.contains("organization policy"),
                    "unexpected message: {message}"
                );
            }
            other => panic!("expected error Notice, got {other:?}"),
        }

        // Because active_fast_mode was reverted to false on rejection, retrying `Some(true)`
        // MUST emit a second control_request rather than being deduplicated!
        cmd_tx
            .send(DriverCommand::SetConfig {
                model: None,
                effort: None,
                fast_mode: Some(true),
                ack: None,
            })
            .await
            .expect("toggle 2");
        let notice2 = loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("notice 2 timeout")
                .expect("ev");
            if !matches!(
                ev,
                DriverEvent::ShimFrameBegin { .. } | DriverEvent::ShimFrameBoundary { .. }
            ) {
                break ev;
            }
        };
        match notice2 {
            DriverEvent::Notice { level, message } => {
                assert_eq!(level, "info");
                assert!(
                    message.contains("takes effect on next Claude session restart"),
                    "unexpected message: {message}"
                );
            }
            other => panic!("expected info Notice, got {other:?}"),
        }

        assert_eq!(observed_reqs.lock().await.len(), 2);

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[tokio::test]
    async fn claude_post_restart_hydrates_bg_bash_and_settles_undeclared_subagent() {
        let mut tool_cache = crate::driver::ToolCallCache::default();
        let mut bg_bash_tasks = HashMap::new();
        let mut bg_tool_use_to_task = HashMap::new();
        let mut bg_tool_uses = HashMap::new();
        let mut declared_tasks = HashMap::new();
        let mut tool_use_to_task = HashMap::new();
        let (evt_tx, mut evt_rx) = mpsc::channel(16);

        // 1. Hydrate a persisted running background bash task after daemon hot-restart
        let persisted = vec![crate::PersistedBackgroundTask {
            call_id: "toolu_bg_1".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test --workspace".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            info: Some(BackgroundTaskInfo {
                task_id: Some("bash_task_42".into()),
                label: Some("Run workspace tests".into()),
                log_path: Some("/tmp/bash_42.log".into()),
            }),
        }];
        hydrate_reattached_claude_bg_tasks(
            &persisted,
            &mut tool_cache,
            &mut bg_bash_tasks,
            &mut bg_tool_use_to_task,
            &mut bg_tool_uses,
        );

        let bg_notif = json!({
            "type": "system",
            "subtype": "task_notification",
            "task_id": "bash_task_42",
            "status": "completed",
            "summary": "All 500 tests passed"
        });
        handle_claude_task_notification(
            "ag_claude_parent",
            true,
            &bg_notif,
            &mut bg_bash_tasks,
            &mut bg_tool_use_to_task,
            &mut bg_tool_uses,
            &mut tool_cache,
            &mut declared_tasks,
            &mut tool_use_to_task,
            &evt_tx,
        )
        .await;

        let ev1 = evt_rx.try_recv().expect("bg tool call settlement");
        match ev1 {
            DriverEvent::ToolCall {
                call_id,
                status,
                detail:
                    ToolCallDetail::Shell {
                        exit_code,
                        output_preview,
                        ..
                    },
                ..
            } => {
                assert_eq!(call_id, "toolu_bg_1");
                assert_eq!(status, ToolCallStatus::Completed);
                assert_eq!(exit_code, Some(0));
                assert!(
                    output_preview
                        .as_deref()
                        .unwrap_or("")
                        .contains("All 500 tests passed")
                );
            }
            other => panic!("expected settled Shell ToolCall, got {other:?}"),
        }

        // 2. Fresh session (`is_reattached = false`) MUST NOT synthesize undeclared subagents,
        // and `local_bash` / `skip_transcript` MUST NOT synthesize fake subagents even on reattach.
        for (reattached, payload) in [
            (
                false,
                json!({
                    "type": "system",
                    "subtype": "task_notification",
                    "task_id": "sub_fresh_ignored",
                    "status": "completed"
                }),
            ),
            (
                true,
                json!({
                    "type": "system",
                    "subtype": "task_notification",
                    "task_id": "bash_untracked",
                    "task_type": "local_bash",
                    "status": "completed"
                }),
            ),
            (
                true,
                json!({
                    "type": "system",
                    "subtype": "task_notification",
                    "task_id": "internal_hook_task",
                    "skip_transcript": true,
                    "status": "completed"
                }),
            ),
        ] {
            handle_claude_task_notification(
                "ag_claude_parent",
                reattached,
                &payload,
                &mut bg_bash_tasks,
                &mut bg_tool_use_to_task,
                &mut bg_tool_uses,
                &mut tool_cache,
                &mut declared_tasks,
                &mut tool_use_to_task,
                &evt_tx,
            )
            .await;
            assert!(
                evt_rx.try_recv().is_err(),
                "must not synthesize fake subagent for {payload}"
            );
        }

        // 3. Post-restart (`is_reattached = true`) `task_notification` for an undeclared pre-restart subagent MUST emit terminal upsert
        let sub_notif = json!({
            "type": "system",
            "subtype": "task_notification",
            "task_id": "sub_pre_restart_99",
            "description": "Code Reviewer Subagent",
            "model": "claude-sonnet-4-6",
            "status": "completed",
            "summary": "Review complete with 0 issues."
        });
        handle_claude_task_notification(
            "ag_claude_parent",
            true,
            &sub_notif,
            &mut bg_bash_tasks,
            &mut bg_tool_use_to_task,
            &mut bg_tool_uses,
            &mut tool_cache,
            &mut declared_tasks,
            &mut tool_use_to_task,
            &evt_tx,
        )
        .await;

        let ev2 = evt_rx.try_recv().expect("subagent upsert");
        match ev2 {
            DriverEvent::ProviderSubagentUpsert(desc) => {
                assert_eq!(desc.subagent_id, "sub_pre_restart_99");
                assert_eq!(desc.parent_agent_id, "ag_claude_parent");
                assert_eq!(desc.title, "Code Reviewer Subagent");
                assert_eq!(desc.model.as_deref(), Some("claude-sonnet-4-6"));
                assert_eq!(desc.subtitle, None);
                assert_eq!(desc.status, ProviderSubagentStatus::Completed);
            }
            other => panic!("expected ProviderSubagentUpsert, got {other:?}"),
        }
        let ev3 = evt_rx.try_recv().expect("subagent summary message");
        assert!(matches!(
            ev3,
            DriverEvent::ProviderSubagentTimeline {
                subagent_id,
                payload: TimelinePayload::AssistantMessage { text, .. },
                ..
            } if subagent_id == "sub_pre_restart_99" && text.contains("Review complete")
        ));
    }

    #[test]
    fn select_dominant_claude_model_picks_highest_token_volume_not_alphabetical() {
        // "claude-haiku-4-5" sorts alphabetically before "claude-opus-4-6",
        // but Opus dominates token volume and must be chosen for pricing.
        let result_val = json!({
            "type": "result",
            "modelUsage": {
                "claude-haiku-4-5": {
                    "inputTokens": 400,
                    "outputTokens": 120,
                    "cacheReadInputTokens": 0,
                    "cacheCreationInputTokens": 0
                },
                "claude-opus-4-6": {
                    "inputTokens": 12000,
                    "outputTokens": 3500,
                    "cacheReadInputTokens": 45000,
                    "cacheCreationInputTokens": 2000
                }
            }
        });
        assert_eq!(
            select_dominant_claude_model(&result_val).as_deref(),
            Some("claude-opus-4-6")
        );

        let assistant_ev = json!({
            "type": "assistant",
            "message": {
                "usage": {
                    "input_tokens": 1200,
                    "cache_read_input_tokens": 38000,
                    "cache_creation_input_tokens": 800
                }
            }
        });
        assert_eq!(
            extract_claude_message_prompt_tokens(&assistant_ev),
            Some(40_000)
        );
    }

    #[test]
    fn claude_mcp_config_writes_0600_file_passes_absolute_path_not_bearer_token_and_cleans_up() {
        let home_dir = std::env::temp_dir().join(format!(
            "orbit_claude_mcp_cfg_test_{}",
            Uuid::new_v4().simple()
        ));
        let _ = std::fs::remove_dir_all(&home_dir);
        let runtime_dir = home_dir.join("runtime");

        let secret_token = "mcp-secret-bearer-token-9a8b7c6d5e4f";
        let mcp = OrbitMcpLaunchSpec {
            server_name: "orbit".into(),
            http_url: "http://127.0.0.1:6868/mcp/agents?caller_agent_id=ag_test_1".into(),
            bearer_token: secret_token.into(),
            stdio_command: PathBuf::from("/usr/local/bin/orbit"),
            stdio_args: vec!["mcp".into()],
        };

        let guard = write_claude_mcp_config_file(&runtime_dir, "ag_test_1", &mcp)
            .expect("write private mcp config");
        let cfg_path = guard.path().expect("guard path").to_path_buf();
        assert!(cfg_path.is_file(), "mcp config file must exist on disk");
        assert!(
            cfg_path.is_absolute(),
            "mcp config path passed to claude must be absolute: {}",
            cfg_path.display()
        );
        let canonical_runtime = std::fs::canonicalize(&runtime_dir).unwrap_or(runtime_dir.clone());
        assert_eq!(
            cfg_path.parent(),
            Some(canonical_runtime.as_path()),
            "mcp config must be created inside runtime_dir"
        );
        let file_name = cfg_path
            .file_name()
            .and_then(|n| n.to_str())
            .expect("utf8 filename");
        assert!(file_name.starts_with("claude-mcp-ag_test_1-"));
        assert!(file_name.ends_with(".json"));

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let runtime_mode = std::fs::metadata(&runtime_dir)
                .expect("runtime meta")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(
                runtime_mode, 0o700,
                "runtime dir must be 0700, got {:o}",
                runtime_mode
            );
            let file_mode = std::fs::metadata(&cfg_path)
                .expect("file meta")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(
                file_mode, 0o600,
                "claude MCP config file must be 0600, got {:o}",
                file_mode
            );
        }

        let raw = std::fs::read_to_string(&cfg_path).expect("read mcp config");
        let parsed: Value = serde_json::from_str(&raw).expect("valid mcp json");
        assert_eq!(
            parsed.pointer("/mcpServers/orbit/headers/Authorization"),
            Some(&json!(format!("Bearer {secret_token}")))
        );
        assert_eq!(
            parsed.pointer("/mcpServers/orbit/url"),
            Some(&json!(mcp.http_url))
        );

        let mut cfg = sample_cfg(false);
        cfg.mcp_spec = Some(mcp.clone());
        let args = build_claude_launch_args(
            &cfg,
            ClaudeSessionStartMode::Fresh("sess-mcp-1"),
            guard.path(),
        );
        let flag_idx = args
            .iter()
            .position(|a| a == "--mcp-config")
            .expect("--mcp-config flag");
        assert_eq!(args[flag_idx + 1], cfg_path.to_string_lossy());
        assert!(
            !args.iter().any(|a| a.contains(secret_token)),
            "claude argv must NEVER contain the MCP bearer token: {args:?}"
        );
        assert!(
            !args.iter().any(|a| a.contains("Authorization")),
            "claude argv must NEVER contain inline Authorization header: {args:?}"
        );

        drop(guard);
        assert!(
            !cfg_path.exists(),
            "dropping ClaudeMcpConfigGuard must delete the private MCP config file"
        );

        // Verify relative runtime_dir still resolves to an absolute path for --mcp-config.
        let rel_dir = PathBuf::from(format!("target/.tmp-rel-rt-{}", Uuid::new_v4().simple()));
        let rel_guard = write_claude_mcp_config_file(&rel_dir, "ag_rel", &mcp)
            .expect("write relative runtime_dir mcp config");
        assert!(
            rel_guard.path().expect("rel path").is_absolute(),
            "relative runtime_dir must resolve to an absolute --mcp-config path"
        );
        drop(rel_guard);
        let _ = std::fs::remove_dir_all(&rel_dir);
        let _ = std::fs::remove_dir_all(&home_dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn shim_owns_mcp_config_cleanup_across_reconnect_and_snapshot_reaper_avoids_races() {
        let short_id: String = Uuid::new_v4()
            .simple()
            .to_string()
            .chars()
            .take(8)
            .collect();
        let home_dir = std::env::temp_dir().join(format!("oc_mc_{short_id}"));
        let _ = std::fs::remove_dir_all(&home_dir);
        let shims_dir = home_dir.join("shims");
        let runtime_dir = home_dir.join("runtime");
        std::fs::create_dir_all(&shims_dir).expect("mkdir shims");
        let sock_path = shims_dir.join("e.sock");

        let mcp = OrbitMcpLaunchSpec {
            server_name: "orbit".into(),
            http_url: "http://127.0.0.1:6868/mcp/agents?caller_agent_id=ag-exit-1".into(),
            bearer_token: "exit-cleanup-secret-token".into(),
            stdio_command: PathBuf::from("/usr/local/bin/orbit"),
            stdio_args: vec!["mcp".into()],
        };
        let live_cfg_path = write_claude_mcp_config_file(&runtime_dir, "ag-exit-1", &mcp)
            .expect("write mcp config")
            .into_path()
            .expect("path");
        // Sibling generation file for the same agent_id MUST NOT be deleted by this shim.
        let sibling_gen_path = write_claude_mcp_config_file(&runtime_dir, "ag-exit-1", &mcp)
            .expect("write sibling gen config")
            .into_path()
            .expect("sibling path");
        assert!(live_cfg_path.exists());
        assert!(sibling_gen_path.exists());

        // Run a real in-process `orbit_shim::run_shim` hosting `/bin/cat` with `cleanup_paths`.
        let shim_spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "claude_ag-exit-1".into(),
            mode: ShimMode::Stdio,
            program: "/bin/cat".into(),
            args: vec![],
            cwd: home_dir.clone(),
            env: HashMap::new(),
            cleanup_paths: vec![live_cfg_path.clone()],
        };
        let sock_bg = sock_path.clone();
        let shim_task = tokio::spawn(async move {
            orbit_shim::run_shim(&sock_bg, shim_spec)
                .await
                .expect("run shim");
        });
        for _ in 0..50 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }

        // 1. Connect, disconnect (simulating daemon hot-restart), verify file stays intact.
        {
            let client1 = orbit_shim::ShimClient::connect(&sock_path)
                .await
                .expect("connect 1");
            drop(client1);
        }
        tokio::time::sleep(Duration::from_millis(30)).await;
        assert!(
            live_cfg_path.exists(),
            "MCP config file must survive daemon disconnect/reattach while shim child is alive"
        );

        // 2. Reattach via `run_claude_actor` (is_reattached = true), send Shutdown -> shim kills
        //    child and unlinks ONLY `live_cfg_path` after the child exits!
        let reattached = orbit_shim::connect_existing_shim_after(&sock_path, Some(0))
            .await
            .expect("reattach");
        let (cmd_tx, cmd_rx) = mpsc::channel(8);
        let (evt_tx, mut evt_rx) = mpsc::channel(16);
        let mut cfg = sample_cfg(false);
        cfg.agent_id = "ag-exit-1".into();
        cfg.shim_socket = sock_path.clone();
        cfg.runtime_dir = runtime_dir.clone();

        let actor = tokio::spawn(run_claude_actor(
            cfg,
            "sess-exit-1".into(),
            reattached,
            true,
            false,
            false,
            None,
            None,
            cmd_rx,
            evt_tx,
        ));
        cmd_tx
            .send(DriverCommand::Shutdown)
            .await
            .expect("shutdown");
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        while evt_rx.try_recv().is_ok() {}

        assert!(
            !live_cfg_path.exists(),
            "shim must unlink its exact MCP config file after child exits (even after reattach)"
        );
        assert!(
            sibling_gen_path.exists(),
            "exit of one shim generation must NEVER delete another generation's MCP config file"
        );
        let _ = std::fs::remove_file(&sibling_gen_path);

        // 3. Verify snapshot-based startup reaper:
        //    - Keeps files for surviving/protected agents (including hyphenated UUID IDs)
        //    - Reaps pre-snapshotted stale files
        //    - NEVER deletes fresh files created AFTER the snapshot by newly launching recovery tasks!
        let keep_path = write_claude_mcp_config_file(
            &runtime_dir,
            "550e8400-e29b-41d4-a716-446655440000",
            &mcp,
        )
        .expect("write surviving config")
        .into_path()
        .expect("keep path");
        let stale_path = write_claude_mcp_config_file(&runtime_dir, "ag_dead_99", &mcp)
            .expect("write stale")
            .into_path()
            .expect("stale path");

        let candidates = snapshot_claude_mcp_config_files(&runtime_dir);

        // Simulate a recovery task launching a brand-new session for `ag_dead_99` AFTER snapshot!
        let fresh_after_snapshot = write_claude_mcp_config_file(&runtime_dir, "ag_dead_99", &mcp)
            .expect("write fresh post-snapshot config")
            .into_path()
            .expect("fresh path");

        let mut surviving = HashSet::new();
        surviving.insert("550e8400-e29b-41d4-a716-446655440000".to_string());
        let reaped = reap_snapshotted_claude_mcp_configs(&candidates, &surviving);
        assert_eq!(reaped, 1);
        assert!(
            keep_path.exists(),
            "surviving agent MCP config must survive"
        );
        assert!(
            !stale_path.exists(),
            "pre-snapshotted stale MCP config must be reaped"
        );
        assert!(
            fresh_after_snapshot.exists(),
            "fresh config created after startup snapshot must NEVER be deleted by reaper"
        );

        let _ = std::fs::remove_dir_all(&home_dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn claude_queue_steer_and_interrupt_and_drain_queue_delivery_lifecycle() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let sock_path = std::env::temp_dir().join(format!(
            "o_cld_deliv_{}.sock",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        type SeenPrompts = Arc<tokio::sync::Mutex<Vec<(String, Option<String>)>>>;
        let prompts_seen: SeenPrompts = Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let prompts_bg = Arc::clone(&prompts_seen);
        let interrupt_cancel_queued: Arc<tokio::sync::Mutex<Vec<Option<bool>>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let int_bg = Arc::clone(&interrupt_cancel_queued);
        let (release_t1_tx, mut release_t1_rx) = mpsc::channel::<()>(2);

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

            let mut holding_slow = false;
            loop {
                tokio::select! {
                    _ = release_t1_rx.recv() => {
                        if holding_slow {
                            holding_slow = false;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "result",
                                    "subtype": "success",
                                    "is_error": false,
                                    "result": "slow finished"
                                }),
                            )
                            .await;
                        }
                    }
                    maybe_line = lines.next_line() => {
                        let Ok(Some(raw)) = maybe_line else { break; };
                        let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw) else {
                            continue;
                        };
                        let Ok(val) = serde_json::from_str::<Value>(&line) else { continue; };
                        let ty = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
                        match ty {
                            "user" => {
                                let text = val
                                    .pointer("/message/content/0/text")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("")
                                    .to_string();
                                let priority = val
                                    .get("priority")
                                    .and_then(|v| v.as_str())
                                    .map(ToOwned::to_owned);
                                prompts_bg.lock().await.push((text.clone(), priority.clone()));
                                if priority.as_deref() == Some("next") {
                                    // Native mid-turn steer doesn't terminate active turn by itself
                                } else if text.starts_with("SLOW_") {
                                    holding_slow = true;
                                } else {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "type": "result",
                                            "subtype": "success",
                                            "is_error": false,
                                            "result": format!("ok:{text}")
                                        }),
                                    )
                                    .await;
                                }
                            }
                            "control_request"
                                if val.pointer("/request/subtype").and_then(|v| v.as_str())
                                    == Some("interrupt") =>
                            {
                                let cq = val
                                    .pointer("/request/cancel_queued")
                                    .and_then(|v| v.as_bool());
                                int_bg.lock().await.push(cq);
                                let rid = val["request_id"].clone();
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "control_response",
                                        "response": { "subtype": "success", "request_id": rid }
                                    }),
                                )
                                .await;
                                if holding_slow {
                                    holding_slow = false;
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "type": "result",
                                            "subtype": "success",
                                            "is_error": false,
                                            "result": "interrupted"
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
        cfg.agent_id = "ag_cld_deliv".into();
        cfg.shim_socket = sock_path.clone();
        let actor = tokio::spawn(run_claude_actor(
            cfg,
            "sess_cld_deliv".into(),
            shim,
            false,
            false,
            false,
            None,
            None,
            cmd_rx,
            evt_tx,
        ));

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

        // 1. Slow turn -> Queue (0 interrupts) + native Steer (`priority: "next"`, 0 interrupts)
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
            .expect("q1");
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_s1".into(),
                prompt: "STEER_1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Agent,
                message_ids: vec!["msg_s1".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("s1");
        tokio::time::sleep(Duration::from_millis(60)).await;
        assert!(interrupt_cancel_queued.lock().await.is_empty());

        release_t1_tx.send(()).await.expect("release");

        let mut q1_states = Vec::new();
        let mut s1_states = Vec::new();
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
                } => {
                    if message_ids == vec!["msg_q1".to_string()] {
                        q1_states.push(status);
                    } else if message_ids == vec!["msg_s1".to_string()] {
                        s1_states.push(status);
                    }
                }
                DriverEvent::StatusChanged(AgentStatus::Idle)
                    if q1_states.contains(&AgentMessageDeliveryStatus::Settled) =>
                {
                    break;
                }
                _ => {}
            }
        }
        assert_eq!(
            s1_states,
            vec![
                AgentMessageDeliveryStatus::Dispatched,
                AgentMessageDeliveryStatus::Settled,
            ]
        );
        assert_eq!(
            q1_states,
            vec![
                AgentMessageDeliveryStatus::Queued,
                AgentMessageDeliveryStatus::Dispatched,
                AgentMessageDeliveryStatus::Settled,
            ]
        );

        // 2. InterruptAndDrainQueue sends cancel_queued=false and preserves FIFO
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
        tokio::time::sleep(Duration::from_millis(40)).await;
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
                .expect("idle 2")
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
        assert_eq!(*interrupt_cancel_queued.lock().await, vec![Some(false)]);
        assert_eq!(
            *prompts_seen.lock().await,
            vec![
                ("SLOW_1".into(), None),
                ("STEER_1".into(), Some("next".into())),
                ("Q1".into(), None),
                ("SLOW_2".into(), None),
                ("Q2".into(), None),
                ("Q3".into(), None),
            ]
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[tokio::test]
    async fn claude_human_chained_steer_x3_serializes_without_dropping_final_turn() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let sock_path = std::env::temp_dir().join(format!(
            "o_cld_steer3_{}.sock",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        type SeenPrompts = Arc<tokio::sync::Mutex<Vec<(String, Option<String>)>>>;
        let prompts_seen: SeenPrompts = Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let prompts_bg = Arc::clone(&prompts_seen);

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

            let mut holding_slow = false;
            while let Ok(Some(raw)) = lines.next_line().await {
                let Ok(ShimFrame::WriteStdin { line, .. }) =
                    serde_json::from_str::<ShimFrame>(&raw)
                else {
                    continue;
                };
                let Ok(val) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let ty = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
                match ty {
                    "user" => {
                        let text = val
                            .pointer("/message/content/0/text")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string();
                        let priority = val
                            .get("priority")
                            .and_then(|v| v.as_str())
                            .map(ToOwned::to_owned);
                        prompts_bg.lock().await.push((text.clone(), priority));
                        if text.starts_with("SLOW_") {
                            holding_slow = true;
                        } else {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "result",
                                    "subtype": "success",
                                    "is_error": false,
                                    "result": format!("ok:{text}")
                                }),
                            )
                            .await;
                        }
                    }
                    "control_request"
                        if val.pointer("/request/subtype").and_then(|v| v.as_str())
                            == Some("interrupt") =>
                    {
                        let rid = val["request_id"].clone();
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "type": "control_response",
                                "response": { "subtype": "success", "request_id": rid }
                            }),
                        )
                        .await;
                        if holding_slow {
                            holding_slow = false;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "result",
                                    "subtype": "success",
                                    "is_error": false,
                                    "result": "interrupted"
                                }),
                            )
                            .await;
                        }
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
        cfg.agent_id = "ag_cld_steer3".into();
        cfg.shim_socket = sock_path.clone();
        let actor = tokio::spawn(run_claude_actor(
            cfg,
            "sess_cld_steer3".into(),
            shim,
            false,
            false,
            false,
            None,
            None,
            cmd_rx,
            evt_tx,
        ));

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
                turn_id: "t_base".into(),
                prompt: "SLOW_BASE".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec!["msg_base".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("base");
        for (idx, (tid, prompt, mid)) in [
            ("t_sa", "STEER_A", "msg_sa"),
            ("t_sb", "STEER_B", "msg_sb"),
            ("t_sc", "STEER_C_FINAL", "msg_sc"),
        ]
        .into_iter()
        .enumerate()
        {
            if idx == 0 {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            cmd_tx
                .send(DriverCommand::SendPrompt {
                    turn_id: tid.into(),
                    prompt: prompt.into(),
                    behavior: ActiveTurnBehavior::Steer,
                    origin: PromptOrigin::Human,
                    message_ids: vec![mid.into()],
                    message_id: None,
                    delivery_receipt: None,
                })
                .await
                .expect("steer");
        }

        let mut sc_states = Vec::new();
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
                } if message_ids == vec!["msg_sc".to_string()] => {
                    sc_states.push(status);
                }
                DriverEvent::StatusChanged(AgentStatus::Idle)
                    if sc_states.contains(&AgentMessageDeliveryStatus::Settled) =>
                {
                    break;
                }
                _ => {}
            }
        }
        assert_eq!(
            sc_states,
            vec![
                AgentMessageDeliveryStatus::Queued,
                AgentMessageDeliveryStatus::Dispatched,
                AgentMessageDeliveryStatus::Settled,
            ]
        );
        assert_eq!(
            *prompts_seen.lock().await,
            vec![
                ("SLOW_BASE".into(), None),
                ("STEER_A".into(), None),
                ("STEER_B".into(), None),
                ("STEER_C_FINAL".into(), None),
            ]
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn classify_claude_background_task_types_separates_timers_and_monitors_from_subagents() {
        assert_eq!(
            classify_claude_background_task_type("local_bash"),
            Some(ClaudeBgTaskKind::Shell)
        );
        for timer_type in [
            "local_timer",
            "timer",
            "cron",
            "schedule",
            "monitor",
            "local_monitor",
        ] {
            assert_eq!(
                classify_claude_background_task_type(timer_type),
                Some(ClaudeBgTaskKind::Timer),
                "{timer_type} must not be classified as a running subagent"
            );
        }
        assert_eq!(classify_claude_background_task_type("local_agent"), None);
        assert_eq!(classify_claude_background_task_type("local_workflow"), None);
    }

    #[test]
    fn parse_claude_initialize_models_deduplicates_default_and_maps_efforts_and_fast_mode() {
        let init_val = json!({
            "type": "control_response",
            "response": {
                "subtype": "success",
                "request_id": "probe_init",
                "response": {
                    "models": [
                        {
                            "value": "default",
                            "resolvedModel": "claude-opus-5-5",
                            "displayName": "Default (recommended)",
                            "description": "Use the default model",
                            "supportsEffort": true,
                            "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"],
                            "supportsFastMode": true
                        },
                        {
                            "value": "opus",
                            "resolvedModel": "claude-opus-5-5",
                            "displayName": "Opus 5.5",
                            "description": "Custom Opus model (claude-opus-5-5)",
                            "supportsEffort": true,
                            "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"],
                            "supportsFastMode": true
                        },
                        {
                            "value": "fable",
                            "resolvedModel": "claude-fable-5-1",
                            "displayName": "Fable",
                            "description": "Fable 5.1 · Most capable",
                            "supportsEffort": true,
                            "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]
                        },
                        {
                            "value": "sonnet",
                            "resolvedModel": "claude-sonnet-4-6",
                            "displayName": "Sonnet 4.6",
                            "description": "Custom Sonnet model",
                            "supportsEffort": true,
                            "supportedEffortLevels": ["off", "low", "medium", "high", "max"]
                        },
                        {
                            "value": "haiku",
                            "resolvedModel": "claude-haiku-4-5",
                            "displayName": "Haiku 4.5",
                            "description": "Custom Haiku model"
                        }
                    ]
                }
            }
        });

        let cat = parse_claude_initialize_models(&init_val).expect("parsed catalog");
        assert_eq!(cat.provider, ProviderKind::ClaudeCode);
        assert_eq!(
            cat.configured_default_model.as_deref(),
            Some("claude-opus-5-5")
        );
        assert_eq!(cat.models.len(), 4);
        assert!(cat.models[0].is_default);
        assert_eq!(cat.models[0].id, "claude-opus-5-5");
        assert!(cat.models[0].supports_fast_mode);

        let fable = cat
            .models
            .iter()
            .find(|m| m.id == "claude-fable-5-1")
            .expect("fable");
        assert_eq!(fable.label, "Fable 5.1");
        assert!(!fable.supports_fast_mode);

        let sonnet = cat
            .models
            .iter()
            .find(|m| m.id == "claude-sonnet-4-6")
            .expect("sonnet");
        assert!(
            !sonnet
                .thinking_options
                .iter()
                .any(|o| o.effort == ReasoningEffort::Off),
            "unsupported Off effort must be filtered out"
        );

        let haiku = cat
            .models
            .iter()
            .find(|m| m.id == "claude-haiku-4-5")
            .expect("haiku");
        assert!(haiku.thinking_options.is_empty());
        assert_eq!(haiku.default_effort, None);
    }

    #[test]
    fn build_claude_effort_control_request_uses_apply_flag_settings_for_levels_and_zero_tokens_for_off()
     {
        let high = build_claude_effort_control_request("ctrl_1", ReasoningEffort::High);
        assert_eq!(high["request"]["subtype"], json!("apply_flag_settings"));
        assert_eq!(high["request"]["settings"]["effortLevel"], json!("high"));

        let off = build_claude_effort_control_request("ctrl_2", ReasoningEffort::Off);
        assert_eq!(off["request"]["subtype"], json!("set_max_thinking_tokens"));
        assert_eq!(off["request"]["max_thinking_tokens"], json!(0));
    }

    #[tokio::test]
    async fn claude_system_init_backfills_default_model_and_live_set_effort_sends_effort_level() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let sock_path = std::env::temp_dir().join(format!(
            "orbit_test_claude_model_effort_{}.sock",
            uuid::Uuid::new_v4().simple()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");
        let observed_reqs: Arc<tokio::sync::Mutex<Vec<Value>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let observed_bg = Arc::clone(&observed_reqs);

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
                let Ok(req) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let typ = req.get("type").and_then(|v| v.as_str()).unwrap_or("");
                if typ == "control_request" {
                    observed_bg.lock().await.push(req.clone());
                    let rid = req.get("request_id").and_then(|v| v.as_str()).unwrap_or("");
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "type": "control_response",
                            "response": { "subtype": "success", "request_id": rid }
                        }),
                    )
                    .await;
                } else if typ == "user" {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "type": "system",
                            "subtype": "init",
                            "session_id": "sess_claude_default_1",
                            "model": "claude-opus-5-5"
                        }),
                    )
                    .await;
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "type": "result",
                            "subtype": "success",
                            "is_error": false
                        }),
                    )
                    .await;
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
        cfg.model = None;
        cfg.effort = None;

        let actor = tokio::spawn(run_claude_actor(
            cfg,
            "sess_claude_default_1".into(),
            shim,
            false,
            false,
            false,
            None,
            None,
            cmd_rx,
            evt_tx,
        ));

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
                turn_id: "turn_cl_1".into(),
                prompt: "hi".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        let mut backfilled_model: Option<String> = None;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("turn timeout")
                .expect("ev");
            match ev {
                DriverEvent::SessionInitialized { model, .. } if model.is_some() => {
                    backfilled_model = model;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }
        assert_eq!(backfilled_model.as_deref(), Some("claude-opus-5-5"));

        cmd_tx
            .send(DriverCommand::SetConfig {
                model: None,
                effort: Some(ReasoningEffort::High),
                fast_mode: None,
                ack: None,
            })
            .await
            .expect("send SetConfig effort");
        // Wait briefly for the driver loop to write the control_request
        tokio::time::sleep(Duration::from_millis(120)).await;

        let reqs = observed_reqs.lock().await;
        assert!(
            reqs.iter().any(|r| {
                r.pointer("/request/subtype").and_then(|v| v.as_str())
                    == Some("apply_flag_settings")
                    && r.pointer("/request/settings/effortLevel")
                        .and_then(|v| v.as_str())
                        == Some("high")
            }),
            "expected apply_flag_settings with effortLevel=high, got: {reqs:?}"
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn claude_steer_during_pending_perms_queues_ahead_multi_perm_status_and_interrupt_denies_gates()
     {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let sock_path = std::env::temp_dir().join(format!(
            "o_cld_opt_a_{}.sock",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        type PromptLog = Arc<tokio::sync::Mutex<Vec<(String, Option<String>)>>>;
        type ControlLog = Arc<tokio::sync::Mutex<Vec<(String, String, Option<bool>)>>>;

        let prompts_seen: PromptLog = Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let prompts_bg = Arc::clone(&prompts_seen);
        let ctrl_responses: ControlLog = Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let ctrl_bg = Arc::clone(&ctrl_responses);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;
            let mut allowed_in_t1 = 0usize;
            let mut holding_t2 = false;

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
                match val.get("type").and_then(|v| v.as_str()).unwrap_or("") {
                    "user" => {
                        let text = val
                            .pointer("/message/content/0/text")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string();
                        let prio = val
                            .get("priority")
                            .and_then(|v| v.as_str())
                            .map(ToOwned::to_owned);
                        prompts_bg.lock().await.push((text.clone(), prio));
                        if text == "TWO_PERMS" {
                            for (rid, tuid, cmd) in
                                [("creq_1", "tu_1", "echo p1"), ("creq_2", "tu_2", "echo p2")]
                            {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "control_request",
                                        "request_id": rid,
                                        "request": {
                                            "subtype": "can_use_tool",
                                            "tool_name": "Bash",
                                            "tool_use_id": tuid,
                                            "input": { "command": cmd }
                                        }
                                    }),
                                )
                                .await;
                            }
                        } else if text == "PERM_THEN_INTERRUPT" {
                            holding_t2 = true;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "control_request",
                                    "request_id": "creq_int",
                                    "request": {
                                        "subtype": "can_use_tool",
                                        "tool_name": "Bash",
                                        "tool_use_id": "tu_int",
                                        "input": { "command": "rm -rf /tmp/x" }
                                    }
                                }),
                            )
                            .await;
                        } else {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "result",
                                    "subtype": "success",
                                    "is_error": false,
                                    "result": format!("ok:{text}")
                                }),
                            )
                            .await;
                        }
                    }
                    "control_response" => {
                        let rid = val
                            .pointer("/response/request_id")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string();
                        let behavior = val
                            .pointer("/response/response/behavior")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string();
                        let intr = val
                            .pointer("/response/response/interrupt")
                            .and_then(|v| v.as_bool());
                        ctrl_bg.lock().await.push((rid.clone(), behavior, intr));
                        if rid == "creq_1" || rid == "creq_2" {
                            allowed_in_t1 += 1;
                            if allowed_in_t1 == 2 {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "result",
                                        "subtype": "success",
                                        "is_error": false,
                                        "result": "t1_done"
                                    }),
                                )
                                .await;
                            }
                        }
                    }
                    "control_request"
                        if val.pointer("/request/subtype").and_then(|v| v.as_str())
                            == Some("interrupt")
                            && holding_t2 =>
                    {
                        holding_t2 = false;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "type": "result",
                                "subtype": "success",
                                "is_error": false,
                                "result": "interrupted"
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
        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let mut cfg = sample_cfg(false);
        cfg.agent_id = "ag_cld_opt_a".into();
        cfg.shim_socket = sock_path.clone();
        let actor = tokio::spawn(run_claude_actor(
            cfg,
            "sess_cld_opt_a".into(),
            shim,
            false,
            false,
            false,
            None,
            None,
            cmd_rx,
            evt_tx,
        ));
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
                prompt: "TWO_PERMS".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec![],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("t1");
        let mut perm_ids = Vec::new();
        while perm_ids.len() < 2 {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("two perms")
                .expect("ev");
            if let DriverEvent::PermissionRequest { request_id, .. } = ev {
                perm_ids.push(request_id);
            }
        }

        // Queue an Agent prompt and send a Human Steer while permissions are open.
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_ag".into(),
                prompt: "AGENT_Q".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Agent,
                message_ids: vec!["m_ag".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("agent q");
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_hu".into(),
                prompt: "HUMAN_STEER_GATED".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec!["m_hu".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("human steer");

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("human steer queued")
                .expect("ev");
            if let DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status,
                ..
            } = ev
                && message_ids == vec!["m_hu".to_string()]
            {
                assert_eq!(
                    status,
                    AgentMessageDeliveryStatus::Queued,
                    "Claude Steer during pending permission MUST queue non-destructively"
                );
                break;
            }
        }
        assert_eq!(
            *prompts_seen.lock().await,
            vec![("TWO_PERMS".to_string(), None)],
            "Claude MUST NOT write priority:next user frame while permissions are pending"
        );

        // Resolving perm 1 must keep status AwaitingPermission(perm_ids[1]).
        cmd_tx
            .send(DriverCommand::ResolvePermission {
                request_id: perm_ids[0].clone(),
                decision: "allow".into(),
                delivery_receipt: None,
            })
            .await
            .expect("resolve p1");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("post p1 status")
                .expect("ev");
            match ev {
                DriverEvent::StatusChanged(AgentStatus::Running { .. }) => {
                    panic!("Claude must NOT emit Running while second permission is still pending");
                }
                DriverEvent::StatusChanged(AgentStatus::AwaitingPermission {
                    request_id, ..
                }) if request_id == perm_ids[1] => break,
                _ => {}
            }
        }

        // Resolving perm 2 restores Running, finishes t1, drains HUMAN_STEER_GATED ahead of AGENT_Q.
        cmd_tx
            .send(DriverCommand::ResolvePermission {
                request_id: perm_ids[1].clone(),
                decision: "allow".into(),
                delivery_receipt: None,
            })
            .await
            .expect("resolve p2");
        let mut saw_running_after_p2 = false;
        let mut saw_ag_settled = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("drain settle")
                .expect("ev");
            match ev {
                DriverEvent::StatusChanged(AgentStatus::Running { turn_id }) if turn_id == "t1" => {
                    saw_running_after_p2 = true;
                }
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status: AgentMessageDeliveryStatus::Settled,
                    ..
                } if message_ids == vec!["m_ag".to_string()] => {
                    saw_ag_settled = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) if saw_ag_settled => break,
                _ => {}
            }
        }
        assert!(saw_running_after_p2);

        // Phase 2: Interrupt while a control_request is pending MUST send deny+interrupt response!
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t2".into(),
                prompt: "PERM_THEN_INTERRUPT".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec![],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("t2");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("t2 perm")
                    .expect("ev"),
                DriverEvent::PermissionRequest { .. }
            ) {
                break;
            }
        }
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_rep".into(),
                prompt: "REPLACEMENT_AFTER_INT".into(),
                behavior: ActiveTurnBehavior::Interrupt,
                origin: PromptOrigin::Human,
                message_ids: vec!["m_rep".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("interrupt rep");
        let mut saw_rep_settled = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("rep settle")
                .expect("ev");
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status: AgentMessageDeliveryStatus::Settled,
                    ..
                } if message_ids == vec!["m_rep".to_string()] => {
                    saw_rep_settled = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) if saw_rep_settled => break,
                _ => {}
            }
        }
        assert!(
            ctrl_responses
                .lock()
                .await
                .iter()
                .any(|(rid, beh, intr)| rid == "creq_int" && beh == "deny" && *intr == Some(true)),
            "Interrupt MUST deny pending control_request with interrupt=true to prevent CLI deadlock"
        );
        assert_eq!(
            *prompts_seen.lock().await,
            vec![
                ("TWO_PERMS".to_string(), None),
                ("HUMAN_STEER_GATED".to_string(), None),
                ("AGENT_Q".to_string(), None),
                ("PERM_THEN_INTERRUPT".to_string(), None),
                ("REPLACEMENT_AFTER_INT".to_string(), None),
            ]
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn claude_bg_waiting_status_and_post_turn_wakeup_prevent_off_by_one() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let sock_path = std::env::temp_dir().join(format!(
            "o_cld_bgwait_{}.sock",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        let prompts_seen: Arc<tokio::sync::Mutex<Vec<String>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let prompts_bg = Arc::clone(&prompts_seen);
        let (ctl_tx, mut ctl_rx) = mpsc::channel::<&'static str>(8);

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

            loop {
                tokio::select! {
                    Some(action) = ctl_rx.recv() => {
                        match action {
                            "bg1_done_silent" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "system",
                                        "subtype": "task_notification",
                                        "task_id": "bg_t1",
                                        "status": "completed",
                                        "summary": "bg1 finished"
                                    }),
                                )
                                .await;
                            }
                            "start_wakeup" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "system",
                                        "subtype": "task_notification",
                                        "task_id": "bg_t2",
                                        "status": "completed",
                                        "summary": "bg2 finished"
                                    }),
                                )
                                .await;
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "stream_event",
                                        "event": { "type": "message_start", "message": { "id": "wake_m1" } }
                                    }),
                                )
                                .await;
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "stream_event",
                                        "event": { "type": "content_block_start", "index": 0, "content_block": { "type": "text" } }
                                    }),
                                )
                                .await;
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "stream_event",
                                        "event": { "type": "content_block_delta", "index": 0, "delta": { "type": "text_delta", "text": "WAKE_SUMMARY" } }
                                    }),
                                )
                                .await;
                            }
                            "finish_wakeup" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "result",
                                        "subtype": "success",
                                        "is_error": false,
                                        "result": "WAKE_SUMMARY"
                                    }),
                                )
                                .await;
                            }
                            _ => {}
                        }
                    }
                    maybe_line = lines.next_line() => {
                        let Ok(Some(raw)) = maybe_line else { break; };
                        let Ok(ShimFrame::WriteStdin { line, .. }) =
                            serde_json::from_str::<ShimFrame>(&raw)
                        else {
                            continue;
                        };
                        let Ok(val) = serde_json::from_str::<Value>(&line) else {
                            continue;
                        };
                        if val.get("type").and_then(|v| v.as_str()) == Some("user") {
                            let text = val
                                .pointer("/message/content/0/text")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string();
                            prompts_bg.lock().await.push(text.clone());
                            if text == "LAUNCH_BG1" {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "system",
                                        "subtype": "task_started",
                                        "task_id": "bg_t1",
                                        "tool_use_id": "tu_bg1",
                                        "task_type": "local_bash",
                                        "description": "sleep 60"
                                    }),
                                )
                                .await;
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "result",
                                        "subtype": "success",
                                        "is_error": false,
                                        "result": "launched bg1"
                                    }),
                                )
                                .await;
                            } else if text == "LAUNCH_BG2" {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "system",
                                        "subtype": "task_started",
                                        "task_id": "bg_t2",
                                        "tool_use_id": "tu_bg2",
                                        "task_type": "local_bash",
                                        "description": "cargo check"
                                    }),
                                )
                                .await;
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "result",
                                        "subtype": "success",
                                        "is_error": false,
                                        "result": "launched bg2"
                                    }),
                                )
                                .await;
                            } else {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "result",
                                        "subtype": "success",
                                        "is_error": false,
                                        "result": format!("reply:{text}")
                                    }),
                                )
                                .await;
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
        let mut cfg = sample_cfg(false);
        cfg.agent_id = "ag_cld_bgwait".into();
        cfg.shim_socket = sock_path.clone();
        let actor = tokio::spawn(run_claude_actor(
            cfg,
            "sess_cld_bgwait".into(),
            shim,
            false,
            false,
            false,
            None,
            None,
            cmd_rx,
            evt_tx,
        ));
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

        // 1. Foreground turn finishes while bg_t1 is still running -> MUST enter bgwait_* (NOT Idle).
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_bg1".into(),
                prompt: "LAUNCH_BG1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec![],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("launch bg1");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("bgwait status")
                .expect("ev");
            match ev {
                DriverEvent::StatusChanged(AgentStatus::Idle) => {
                    panic!(
                        "Claude must enter waiting:* bgwait status while bg_bash_tasks is non-empty"
                    );
                }
                DriverEvent::StatusChanged(
                    ref st @ AgentStatus::AutonomousWakeup { ref turn_id, .. },
                ) if st.is_background_waiting() && !st.is_foreground_busy() => {
                    assert!(turn_id.starts_with("bgwait_"));
                    break;
                }
                _ => {}
            }
        }

        // When last bg_bash_task settles via task_notification with no foreground turn -> Idle!
        ctl_tx.send("bg1_done_silent").await.expect("bg1 done");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("idle after last bg")
                    .expect("ev"),
                DriverEvent::StatusChanged(AgentStatus::Idle)
            ) {
                break;
            }
        }

        // 2. Launch bg_t2, enter bgwait_*, then trigger post-turn autonomous wakeup and send a human
        //    Steer mid-wakeup -> MUST queue until wakeup's result arrives (zero off-by-one!).
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_bg2".into(),
                prompt: "LAUNCH_BG2".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec![],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("launch bg2");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("bgwait 2")
                .expect("ev");
            if let DriverEvent::StatusChanged(ref st) = ev
                && st.is_background_waiting()
            {
                break;
            }
        }

        ctl_tx.send("start_wakeup").await.expect("start wakeup");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("active wakeup")
                .expect("ev");
            if let DriverEvent::StatusChanged(
                ref st @ AgentStatus::AutonomousWakeup { ref turn_id, .. },
            ) = ev
                && st.is_foreground_busy()
                && turn_id.starts_with("wakeup_")
            {
                break;
            }
        }

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_mid_wake".into(),
                prompt: "USER_MID_WAKEUP".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec!["m_mid_wake".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send mid wakeup");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("mid wake queued")
                .expect("ev");
            if let DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status,
                ..
            } = ev
                && message_ids == vec!["m_mid_wake".to_string()]
            {
                assert_eq!(status, AgentMessageDeliveryStatus::Queued);
                break;
            }
        }
        assert_eq!(
            *prompts_seen.lock().await,
            vec!["LAUNCH_BG1".to_string(), "LAUNCH_BG2".to_string()],
            "USER_MID_WAKEUP must wait for wakeup result before writing to stdin"
        );

        // Now wakeup emits its `"result"` -> USER_MID_WAKEUP dispatches as its own turn and receives
        // its own reply (`reply:USER_MID_WAKEUP`), proving zero off-by-one!
        ctl_tx.send("finish_wakeup").await.expect("finish wakeup");
        let mut saw_mid_reply = false;
        let mut saw_mid_settled = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("mid wake reply")
                .expect("ev");
            match ev {
                DriverEvent::AssistantText { text, .. } if text == "reply:USER_MID_WAKEUP" => {
                    saw_mid_reply = true;
                }
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status: AgentMessageDeliveryStatus::Settled,
                    ..
                } if message_ids == vec!["m_mid_wake".to_string()] => {
                    saw_mid_settled = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) if saw_mid_settled => break,
                _ => {}
            }
        }
        assert!(saw_mid_reply);

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[tokio::test]
    async fn claude_credentials_prefers_local_file_and_gates_keychain_with_backoff() {
        use std::sync::atomic::AtomicUsize;

        assert!(claude_keychain_probe_opt_in_from_value(Some("1")));
        assert!(claude_keychain_probe_opt_in_from_value(Some("true")));
        assert!(claude_keychain_probe_opt_in_from_value(Some(" YES ")));
        assert!(claude_keychain_probe_opt_in_from_value(Some("On")));
        assert!(!claude_keychain_probe_opt_in_from_value(Some("0")));
        assert!(!claude_keychain_probe_opt_in_from_value(Some("false")));
        assert!(!claude_keychain_probe_opt_in_from_value(Some("")));
        assert!(!claude_keychain_probe_opt_in_from_value(None));

        let tmp = std::env::temp_dir().join(format!(
            "orbit_claude_creds_test_{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");

        let neg_cache = std::sync::Mutex::new(None);
        let probe_calls = std::sync::Arc::new(AtomicUsize::new(0));
        let t0 = std::time::Instant::now();

        // 1. Default (opt-in disabled): missing local file must NOT invoke Keychain probe.
        let calls = probe_calls.clone();
        let got =
            load_claude_credentials_json_with(&tmp, false, &neg_cache, t0, move || async move {
                calls.fetch_add(1, Ordering::SeqCst);
                Some(r#"{"claudeAiOauth":{"accessToken":"from-keychain"}}"#.to_string())
            })
            .await;
        assert_eq!(got, None);
        assert_eq!(probe_calls.load(Ordering::SeqCst), 0);

        // 2. Opt-in enabled + failure -> caches negative result and suppresses repeat probe within backoff.
        let calls = probe_calls.clone();
        let got =
            load_claude_credentials_json_with(&tmp, true, &neg_cache, t0, move || async move {
                calls.fetch_add(1, Ordering::SeqCst);
                None
            })
            .await;
        assert_eq!(got, None);
        assert_eq!(probe_calls.load(Ordering::SeqCst), 1);

        let calls = probe_calls.clone();
        let within_backoff = t0 + Duration::from_secs(30);
        let got = load_claude_credentials_json_with(
            &tmp,
            true,
            &neg_cache,
            within_backoff,
            move || async move {
                calls.fetch_add(1, Ordering::SeqCst);
                Some(r#"{"claudeAiOauth":{"accessToken":"should-not-run"}}"#.to_string())
            },
        )
        .await;
        assert_eq!(got, None);
        assert_eq!(
            probe_calls.load(Ordering::SeqCst),
            1,
            "negative cache must suppress repeated keychain probe during backoff"
        );

        // 3. After backoff expires -> retries and clears negative cache on success.
        let calls = probe_calls.clone();
        let after_backoff = t0 + CLAUDE_KEYCHAIN_FAILURE_BACKOFF + Duration::from_secs(1);
        let got = load_claude_credentials_json_with(
            &tmp,
            true,
            &neg_cache,
            after_backoff,
            move || async move {
                calls.fetch_add(1, Ordering::SeqCst);
                Some(r#"{"claudeAiOauth":{"accessToken":"from-keychain"}}"#.to_string())
            },
        )
        .await;
        assert_eq!(
            got.as_deref(),
            Some(r#"{"claudeAiOauth":{"accessToken":"from-keychain"}}"#)
        );
        assert_eq!(probe_calls.load(Ordering::SeqCst), 2);
        assert!(neg_cache.lock().expect("lock").is_none());

        // 4. Local `.credentials.json` takes priority and never calls Keychain even when opted in.
        std::fs::write(
            tmp.join(".credentials.json"),
            r#"{"claudeAiOauth":{"accessToken":"from-file"}}"#,
        )
        .expect("write local creds");
        let calls = probe_calls.clone();
        let got = load_claude_credentials_json_with(
            &tmp,
            true,
            &neg_cache,
            after_backoff,
            move || async move {
                calls.fetch_add(1, Ordering::SeqCst);
                Some(r#"{"claudeAiOauth":{"accessToken":"from-keychain"}}"#.to_string())
            },
        )
        .await;
        assert_eq!(
            got.as_deref(),
            Some(r#"{"claudeAiOauth":{"accessToken":"from-file"}}"#)
        );
        assert_eq!(
            probe_calls.load(Ordering::SeqCst),
            2,
            "local .credentials.json must bypass keychain probe"
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn claude_full_access_auto_approves_tool_but_preserves_questions_and_plans() {
        use orbit_shim::ShimListener;
        use tokio::io::{AsyncBufReadExt, BufReader};

        let sock_path = std::env::temp_dir().join(format!(
            "o_cld_full_acc_{}.sock",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, _wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut captured = Vec::new();
            while let Ok(Some(raw)) = lines.next_line().await {
                if let Ok(ShimFrame::WriteStdin { line, .. }) =
                    serde_json::from_str::<ShimFrame>(&raw)
                {
                    captured.push(line);
                    break;
                }
            }
            captured
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect shim");
        let (evt_tx, mut evt_rx) = mpsc::channel(16);
        let mut pending_perms = HashMap::new();
        let mut pending_order = VecDeque::new();
        let resolved_perms = crate::driver::ResolvedPermissionTracker::default();
        let turn_id = Some("t1".to_string());
        let cwd = std::env::temp_dir();

        // 1. Regular Bash tool request under FullAccess MUST auto-approve with zero human prompt.
        let bash_req = json!({
            "type": "control_request",
            "request_id": "creq_full_1",
            "request": {
                "subtype": "can_use_tool",
                "tool_name": "Bash",
                "tool_use_id": "tu_full_1",
                "input": { "command": "cargo test" }
            }
        });
        handle_claude_control_request(
            &bash_req,
            &SessionMode::FullAccess,
            &cwd,
            None,
            None,
            &turn_id,
            Some(1),
            &shim,
            &mut pending_perms,
            &mut pending_order,
            &resolved_perms,
            &evt_tx,
        )
        .await;
        assert!(
            pending_perms.is_empty(),
            "FullAccess Bash request must not enqueue pending human permission"
        );
        assert!(
            evt_rx.try_recv().is_err(),
            "FullAccess Bash request must not emit PermissionRequest"
        );

        let captured = tokio::time::timeout(Duration::from_secs(2), server)
            .await
            .expect("server finish")
            .expect("server join");
        assert_eq!(captured.len(), 1);
        let resp: Value = serde_json::from_str(&captured[0]).expect("parse control_response");
        assert_eq!(
            resp.pointer("/response/request_id").and_then(Value::as_str),
            Some("creq_full_1")
        );
        assert_eq!(
            resp.pointer("/response/response/behavior")
                .and_then(Value::as_str),
            Some("allow")
        );

        // 2. AskUserQuestion MUST still prompt the human even under FullAccess.
        let question_req = json!({
            "type": "control_request",
            "request_id": "creq_q_1",
            "request": {
                "subtype": "can_use_tool",
                "tool_name": "AskUserQuestion",
                "tool_use_id": "tu_q_1",
                "input": { "questions": [{ "question": "Proceed?" }] }
            }
        });
        handle_claude_control_request(
            &question_req,
            &SessionMode::FullAccess,
            &cwd,
            None,
            None,
            &turn_id,
            Some(2),
            &shim,
            &mut pending_perms,
            &mut pending_order,
            &resolved_perms,
            &evt_tx,
        )
        .await;
        assert_eq!(pending_perms.len(), 1);
        let mut saw_question = false;
        while let Ok(ev) = evt_rx.try_recv() {
            if matches!(ev, DriverEvent::QuestionRequest { .. }) {
                saw_question = true;
            }
        }
        assert!(
            saw_question,
            "AskUserQuestion must still emit QuestionRequest"
        );

        // 3. ExitPlanMode MUST still prompt the human even under FullAccess.
        let plan_req = json!({
            "type": "control_request",
            "request_id": "creq_plan_1",
            "request": {
                "subtype": "can_use_tool",
                "tool_name": "ExitPlanMode",
                "tool_use_id": "tu_plan_1",
                "input": { "plan": "# Plan\n1. Do work" }
            }
        });
        handle_claude_control_request(
            &plan_req,
            &SessionMode::FullAccess,
            &cwd,
            None,
            None,
            &turn_id,
            Some(3),
            &shim,
            &mut pending_perms,
            &mut pending_order,
            &resolved_perms,
            &evt_tx,
        )
        .await;
        assert_eq!(pending_perms.len(), 2);
        let mut saw_plan_perm = false;
        while let Ok(ev) = evt_rx.try_recv() {
            if matches!(
                ev,
                DriverEvent::PermissionRequest {
                    plan_approval: Some(_),
                    ..
                }
            ) {
                saw_plan_perm = true;
            }
        }
        assert!(
            saw_plan_perm,
            "ExitPlanMode must still emit PermissionRequest with plan_approval"
        );

        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn extract_claude_result_usages_splits_multi_model_subagent_tokens() {
        let result_frame = json!({
            "type": "result",
            "usage": {
                "input_tokens": 3000,
                "output_tokens": 900,
                "cache_read_input_tokens": 95000,
                "cache_creation_input_tokens": 12000
            },
            "modelUsage": {
                "claude-opus-4-6": {
                    "inputTokens": 3000,
                    "outputTokens": 900,
                    "cacheReadInputTokens": 95000,
                    "cacheCreationInputTokens": 12000,
                    "contextWindow": 200000
                },
                "claude-haiku-4-5-20251001": {
                    "inputTokens": 4500,
                    "outputTokens": 1100,
                    "cacheReadInputTokens": 42000,
                    "cacheCreationInputTokens": 6000,
                    "contextWindow": 200000
                }
            }
        });

        let (primary, extras) = extract_claude_result_usages(&result_frame, None);
        let (dom_model, reported_win, inp, out, cr, cw) = primary.expect("primary usage");
        assert_eq!(dom_model.as_deref(), Some("claude-opus-4-6"));
        assert_eq!(reported_win, Some(200_000));
        assert_eq!((inp, out, cr, cw), (3_000, 900, 95_000, 12_000));

        assert_eq!(extras.len(), 1);
        assert_eq!(
            extras[0],
            (
                "claude-haiku-4-5-20251001".to_string(),
                4_500,
                1_100,
                42_000,
                6_000
            )
        );
    }

    #[test]
    fn extract_claude_result_usages_prefers_1m_opus_root_over_heavier_haiku_subagents() {
        let result_frame = json!({
            "type": "result",
            "usage": {
                "input_tokens": 2_200,
                "output_tokens": 600,
                "cache_read_input_tokens": 45_000,
                "cache_creation_input_tokens": 4_000
            },
            "modelUsage": {
                "claude-opus-4-6[1m]": {
                    "inputTokens": 2_200,
                    "outputTokens": 600,
                    "cacheReadInputTokens": 45_000,
                    "cacheCreationInputTokens": 4_000,
                    "contextWindow": 1_000_000
                },
                "claude-haiku-4-5-20251001": {
                    "inputTokens": 18_000,
                    "outputTokens": 5_400,
                    "cacheReadInputTokens": 320_000,
                    "cacheCreationInputTokens": 28_000,
                    "contextWindow": 200_000
                }
            }
        });

        // Root `/message/model` often omits `[1m]`; stripped `[1m]` matching must still select
        // `claude-opus-4-6[1m]` (1M window) as primary and emit Haiku as `SubagentTurnUsage`.
        let (primary, extras) =
            extract_claude_result_usages(&result_frame, Some("claude-opus-4-6"));
        let (root_model, reported_win, inp, out, cr, cw) = primary.expect("primary usage");
        assert_eq!(root_model.as_deref(), Some("claude-opus-4-6[1m]"));
        assert_eq!(reported_win, Some(1_000_000));
        assert_eq!((inp, out, cr, cw), (2_200, 600, 45_000, 4_000));
        assert_eq!(
            extras,
            vec![(
                "claude-haiku-4-5-20251001".to_string(),
                18_000,
                5_400,
                320_000,
                28_000
            )]
        );
    }

    #[tokio::test]
    async fn claude_transfer_strips_thinking_drops_empty_envelopes_detects_mid_tool_loop_and_blocks_cwd_collision()
     {
        let root =
            std::env::temp_dir().join(format!("orbit_claude_transfer_{}", Uuid::new_v4().simple()));
        let src_dir = root.join("src_slot");
        let dst_dir = root.join("dst_slot");
        let real_cwd = root.join("work").join("a_b");
        let fake_cwd = root.join("work").join("a-b");
        std::fs::create_dir_all(&real_cwd).expect("mkdir cwd");
        let proj_dir = src_dir
            .join("projects")
            .join(encode_claude_project_dir_name(&real_cwd));
        std::fs::create_dir_all(&proj_dir).expect("mkdir proj");

        let lines = [
            serde_json::json!({
                "uuid": "u1",
                "parentUuid": null,
                "cwd": real_cwd.to_string_lossy(),
                "type": "user",
                "message": {"role": "user", "content": [{"type": "text", "text": "fix bug"}]}
            }),
            serde_json::json!({
                "uuid": "u2_thinking_only",
                "parentUuid": "u1",
                "cwd": real_cwd.to_string_lossy(),
                "type": "assistant",
                "message": {"role": "assistant", "content": [{"type": "thinking", "thinking": "secret"}]}
            }),
            serde_json::json!({
                "uuid": "u3_tool_use",
                "parentUuid": "u2_thinking_only",
                "cwd": real_cwd.to_string_lossy(),
                "type": "assistant",
                "message": {"role": "assistant", "content": [
                    {"type": "redacted_thinking", "data": "xyz"},
                    {"type": "tool_use", "id": "tool_1", "name": "Bash", "input": {"command": "ls"}}
                ]}
            }),
        ];
        std::fs::write(
            proj_dir.join("sess_1.jsonl"),
            lines
                .iter()
                .map(|v| serde_json::to_string(v).expect("json"))
                .collect::<Vec<_>>()
                .join("\n"),
        )
        .expect("write jsonl");

        // C4: colliding encoded dir (`a_b` vs `a-b`) MUST be blocked by stored `cwd` check!
        let collision = transfer_claude_session(&src_dir, &dst_dir, "sess_1", &fake_cwd);
        assert!(
            collision.is_err(),
            "colliding cwd encoding must be rejected"
        );

        // C1-C3: empty thinking-only envelope dropped, child reparented to u1, mid_tool_loop = true.
        let report =
            transfer_claude_session(&src_dir, &dst_dir, "sess_1", &real_cwd).expect("transfer");
        assert_eq!(report.dropped_empty_envelopes, 1);
        assert_eq!(report.reparented_links, 1);
        assert!(report.mid_tool_loop);

        let out_raw = std::fs::read_to_string(&report.target_jsonl_path).expect("read out");
        assert!(!out_raw.contains("u2_thinking_only") || out_raw.contains("\"parentUuid\":\"u1\""));
        assert!(!out_raw.contains("\"type\":\"thinking\""));
        assert!(!out_raw.contains("redacted_thinking"));
        let out_lines: Vec<Value> = out_raw
            .lines()
            .map(|l| serde_json::from_str(l).expect("parse"))
            .collect();
        assert_eq!(out_lines.len(), 2);
        assert_eq!(out_lines[1]["parentUuid"], json!("u1"));

        // Read-only quota probe reports missing file cleanly without writing anything.
        let empty_probe = probe_claude_quota_in_dir(&dst_dir, Some("slot_2")).await;
        assert_eq!(empty_probe.account_slot_id.as_deref(), Some("slot_2"));
        assert!(empty_probe.error.is_some());

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn claude_prune_completed_declared_tasks_bounds_map_and_preserves_running_tasks() {
        let mut declared_tasks: HashMap<String, ProviderSubagentDescriptor> = HashMap::new();
        let mut tool_use_to_task: HashMap<String, String> = HashMap::new();
        let base = Utc::now();

        for i in 0..300usize {
            let tid = format!("done_{i:03}");
            let ts = base + chrono::Duration::seconds(i as i64);
            declared_tasks.insert(
                tid.clone(),
                ProviderSubagentDescriptor {
                    subagent_id: tid.clone(),
                    parent_agent_id: "ag_p".into(),
                    parent_subagent_id: None,
                    title: format!("Completed {i}"),
                    subtitle: None,
                    model: None,
                    status: ProviderSubagentStatus::Completed,
                    created_at: ts,
                    updated_at: ts,
                },
            );
            tool_use_to_task.insert(format!("tu_done_{i:03}"), tid);
        }
        for i in 0..5usize {
            let tid = format!("run_{i}");
            let ts = base - chrono::Duration::seconds(1000 + i as i64);
            declared_tasks.insert(
                tid.clone(),
                ProviderSubagentDescriptor {
                    subagent_id: tid.clone(),
                    parent_agent_id: "ag_p".into(),
                    parent_subagent_id: None,
                    title: format!("Running {i}"),
                    subtitle: None,
                    model: None,
                    status: ProviderSubagentStatus::Running,
                    created_at: ts,
                    updated_at: ts,
                },
            );
            tool_use_to_task.insert(format!("tu_run_{i}"), tid);
        }

        prune_completed_declared_tasks(
            &mut declared_tasks,
            &mut tool_use_to_task,
            MAX_DECLARED_CLAUDE_TASKS,
        );
        assert_eq!(declared_tasks.len(), MAX_DECLARED_CLAUDE_TASKS);
        // All 5 still-Running tasks survive even though their timestamps are older.
        for i in 0..5usize {
            assert!(declared_tasks.contains_key(&format!("run_{i}")));
            assert!(tool_use_to_task.contains_key(&format!("tu_run_{i}")));
        }
        // Oldest completed tasks were evicted from both maps; newest remain.
        assert!(!declared_tasks.contains_key("done_000"));
        assert!(!tool_use_to_task.contains_key("tu_done_000"));
        assert!(declared_tasks.contains_key("done_299"));
        assert!(tool_use_to_task.contains_key("tu_done_299"));
    }

    #[tokio::test]
    async fn claude_reattach_segment_guard_dedups_covered_seq_isolates_ambiguous_legacy_and_hydrates_historical()
     {
        // 1. Unit check for historical open-segment hydration helper.
        let mut active_msg_id = String::new();
        let mut streamed_blocks = HashMap::new();
        let mut emitted = false;
        let mut guard = crate::driver::ReattachSegmentGuard::default();
        let mut deferred = crate::driver::DeferredOpenSegments::default();
        let mut historical = HashMap::from([(
            "turn_h".to_string(),
            vec![
                crate::driver::PersistedOpenSegment {
                    item_id: "msg_h_0".into(),
                    text: "Persisted ".into(),
                    covered_through_shim_seq: 7,
                    first_source_shim_seq: 5,
                },
                crate::driver::PersistedOpenSegment {
                    item_id: "msg_h_1".into(),
                    text: "Deferred ".into(),
                    covered_through_shim_seq: 12,
                    first_source_shim_seq: 9,
                },
            ],
        )]);
        hydrate_claude_turn_open_segments(
            &mut active_msg_id,
            &mut streamed_blocks,
            &mut emitted,
            &mut guard,
            &mut deferred,
            "turn_h",
            7,
            &mut historical,
        );
        assert_eq!(active_msg_id, "msg_h");
        assert!(emitted);
        assert_eq!(
            streamed_blocks.get(&0).map(|(_, t)| t.as_str()),
            Some("Persisted ")
        );
        assert!(!streamed_blocks.contains_key(&1));
        assert_eq!(deferred.take("msg_h_1").as_deref(), Some("Deferred "));

        // 2. End-to-end offline reattach replay covering:
        //    (a) covered_through_shim_seq dedup on msg_live_0
        //    (b) ambiguous_ring_evicted_legacy isolation on msg_live_1 -> msg_live_1__reconcile_replay
        let (shim, frame_tx) = orbit_shim::ShimClient::from_offline_replay_stream(
            1,
            25,
            Vec::new(),
            Vec::new(),
            Some("shim_claude_guard".to_string()),
        );
        let mut cfg = test_claude_cfg(None, false);
        cfg.agent_id = "ag_claude_guard".into();
        cfg.reattach_existing_shim = true;
        cfg.shim_after_seq = Some(10);
        cfg.shim_seq_tracker = std::sync::Arc::new(std::sync::atomic::AtomicU64::new(10));
        cfg.persisted_active_turn_id = Some("turn_live".into());
        cfg.persisted_open_assistant_segments = vec![
            ("msg_live_0".into(), "Hello ".into()),
            ("msg_live_1".into(), "OldLegacy ".into()),
        ];
        cfg.persisted_reattach_state.open_segment_provenance = HashMap::from([
            (
                "msg_live_0".into(),
                crate::driver::OpenSegmentReattachProvenance {
                    covered_through_shim_seq: 12,
                    first_source_shim_seq: 8,
                    has_legacy_unsequenced: false,
                    ambiguous_ring_evicted_legacy: false,
                },
            ),
            (
                "msg_live_1".into(),
                crate::driver::OpenSegmentReattachProvenance {
                    covered_through_shim_seq: 0,
                    first_source_shim_seq: 0,
                    has_legacy_unsequenced: true,
                    ambiguous_ring_evicted_legacy: true,
                },
            ),
        ]);

        let (_cmd_tx, cmd_rx) = mpsc::channel(8);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let actor = tokio::spawn(Box::pin(run_claude_actor(
            cfg,
            "sess_guard".into(),
            shim,
            true,
            false,
            false,
            None,
            None,
            cmd_rx,
            evt_tx,
        )));

        // Seq 11 <= 12 (covered): MUST NOT double-append "Hello ".
        let _ = frame_tx
            .send(orbit_shim::ShimFrame::StdoutLine {
                seq: Some(11),
                line: json!({
                    "type": "stream_event",
                    "event": { "type": "content_block_delta", "index": 0, "delta": { "type": "text_delta", "text": "Hello " } }
                })
                .to_string(),
            })
            .await;
        // Seq 13 > 12: MUST append "World" onto preloaded "Hello ".
        let _ = frame_tx
            .send(orbit_shim::ShimFrame::StdoutLine {
                seq: Some(13),
                line: json!({
                    "type": "stream_event",
                    "event": { "type": "content_block_delta", "index": 0, "delta": { "type": "text_delta", "text": "World" } }
                })
                .to_string(),
            })
            .await;
        // Seq 14: ambiguous legacy block index 1 MUST isolate to msg_live_1__reconcile_replay.
        let _ = frame_tx
            .send(orbit_shim::ShimFrame::StdoutLine {
                seq: Some(14),
                line: json!({
                    "type": "stream_event",
                    "event": { "type": "content_block_delta", "index": 1, "delta": { "type": "text_delta", "text": "AfterGap" } }
                })
                .to_string(),
            })
            .await;
        let _ = frame_tx
            .send(orbit_shim::ShimFrame::StdoutLine {
                seq: Some(15),
                line: json!({
                    "type": "stream_event",
                    "event": { "type": "content_block_stop", "index": 1 }
                })
                .to_string(),
            })
            .await;
        let _ = frame_tx
            .send(orbit_shim::ShimFrame::Exited { code: Some(0) })
            .await;

        let mut texts: Vec<(String, String, bool)> = Vec::new();
        while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv()).await {
            if let DriverEvent::AssistantText {
                item_id,
                text,
                streaming,
            } = ev
            {
                texts.push((item_id, text, streaming));
            } else if matches!(ev, DriverEvent::Exited { .. }) {
                break;
            }
        }
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;

        assert_eq!(
            texts,
            vec![
                ("msg_live_0".to_string(), "Hello World".to_string(), true),
                (
                    "msg_live_1__reconcile_replay".to_string(),
                    "AfterGap".to_string(),
                    true
                ),
                (
                    "msg_live_1__reconcile_replay".to_string(),
                    "AfterGap".to_string(),
                    true
                ),
            ]
        );
    }
}
