//! Claude session startup, initialization, and shim-owned MCP configuration.

use std::collections::HashSet;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::time::Duration;

use orbit_protocol::ReasoningEffort;
use orbit_shim::{ShimFrame, ShimMode, ShimSpawnSpec, spawn_detached_shim};
use serde_json::{Value, json};
use tokio::sync::mpsc;
use uuid::Uuid;

use super::{claude_mode_flag, run_claude_actor};
use crate::driver::{
    DriverCommand, DriverEvent, OrbitMcpLaunchSpec, ProviderSessionHandle, SessionLaunchConfig,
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

pub(super) enum ClaudeSessionStartMode<'a> {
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

pub(super) async fn spawn_claude_shim_and_init(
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
    crate::shell_snapshot::merge_login_shell_env_into_map_async(&mut env).await;

    let launch = crate::resolve_executable_for_launch(&cfg.executable);
    let final_args = launch.build_checked_args(&args)?;

    let cleanup_paths = mcp_path_opt
        .map(|p| vec![p.to_path_buf()])
        .unwrap_or_default();
    let spec = ShimSpawnSpec {
        sandbox: cfg.sandbox.clone(),
        egress_proxy_url: None,
        shim_id: format!("claude_{}", cfg.agent_id),
        mode: ShimMode::Stdio,
        program: launch.program.to_string_lossy().to_string(),
        args: final_args,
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

#[cfg(test)]
mod tests;
