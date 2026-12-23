//! Pi shim launch, startup handshake, and MCP config lifecycle.

use std::collections::HashSet;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::time::Duration;

use orbit_shim::{ShimClient, ShimFrame, ShimMode, ShimSpawnSpec, spawn_detached_shim};
use serde_json::{Value, json};
use tokio::sync::mpsc;
use uuid::Uuid;

use super::{pi_thinking_level, run_pi_actor_with_readiness};
use crate::driver::{
    DriverCommand, DriverEvent, OrbitMcpLaunchSpec, ProviderSessionHandle, SessionLaunchConfig,
};

const BOOT_GET_STATE_TIMEOUT: Duration = Duration::from_secs(15);
const SHIM_KILL_WAIT_TIMEOUT: Duration = Duration::from_secs(2);
const PI_MCP_FILE_PREFIX: &str = "mcp-pi-";
const PI_MCP_FILE_SUFFIX: &str = ".json";

/// RAII guard for a per-spawn private Pi MCP config file (`0600` on Unix).
/// Automatically unlinks the file if shim launch fails before ownership transfers
/// to `orbit-shim` (`ShimSpawnSpec::cleanup_paths`).
pub(super) struct PiMcpConfigGuard {
    path: Option<PathBuf>,
}

impl PiMcpConfigGuard {
    fn new(path: PathBuf) -> Self {
        Self { path: Some(path) }
    }

    pub(super) fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    /// Disarm automatic cleanup once `orbit-shim` owns `cleanup_paths` for the child's lifetime.
    pub(super) fn disarm(&mut self) {
        self.path = None;
    }
}

impl Drop for PiMcpConfigGuard {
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

fn sanitize_pi_mcp_agent_id(agent_id: &str) -> String {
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

fn extract_pi_mcp_config_agent_id(file_name: &str) -> Option<&str> {
    let stem = file_name
        .strip_prefix(PI_MCP_FILE_PREFIX)?
        .strip_suffix(PI_MCP_FILE_SUFFIX)?;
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

/// Write a private MCP config JSON file under `<runtime_dir>/mcp-pi-<agent_id>-<uuid>.json`
/// so the Orbit MCP Bearer token is never exposed on `pi`'s process `argv`.
///
/// - On Unix, `<runtime_dir>` is created/verified as a real, current-UID-owned `0700` directory
///   and the file is opened directly via `create_new(true)` with mode `0600` before writing.
/// - Always returns an absolute path so relative `--home` flags work regardless of `pi`'s `cwd`.
pub(super) fn write_pi_mcp_config_file(
    runtime_dir: &Path,
    agent_id: &str,
    mcp: &OrbitMcpLaunchSpec,
) -> Result<PiMcpConfigGuard, String> {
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

    let safe_id = sanitize_pi_mcp_agent_id(agent_id);
    let uuid = Uuid::new_v4();
    let final_path = abs_runtime_dir.join(format!(
        "{PI_MCP_FILE_PREFIX}{safe_id}-{uuid}{PI_MCP_FILE_SUFFIX}"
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
        .map_err(|e| format!("failed to create private pi MCP config file: {e}"))?;
    let guard = PiMcpConfigGuard::new(final_path);

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        file.set_permissions(std::fs::Permissions::from_mode(0o600))
            .map_err(|e| format!("failed to enforce 0600 on pi MCP config file: {e}"))?;
    }
    file.write_all(mcp_json.as_bytes())
        .map_err(|e| format!("failed to write private pi MCP config file: {e}"))?;
    drop(file);

    Ok(guard)
}

/// Snapshot existing `mcp-pi-<agent_id>-<uuid>.json` files inside `runtime_dir` BEFORE startup
/// recovery spawns any new agent tasks.
pub fn snapshot_pi_mcp_config_files(runtime_dir: &Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(runtime_dir) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        if let Some(name_str) = name.to_str()
            && extract_pi_mcp_config_agent_id(name_str).is_some()
        {
            out.push(entry.path());
        }
    }
    out
}

/// Remove ONLY pre-snapshotted `mcp-pi-<agent_id>-<uuid>.json` candidate files whose agent did
/// not survive daemon restart (never touching fresh files written by newly launching agents).
pub fn reap_snapshotted_pi_mcp_configs(
    candidates: &[PathBuf],
    surviving_agent_ids: &HashSet<String>,
) -> usize {
    let surviving_sanitized: HashSet<String> = surviving_agent_ids
        .iter()
        .map(|id| sanitize_pi_mcp_agent_id(id))
        .collect();
    let mut removed = 0usize;
    for path in candidates {
        let Some(name_str) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if let Some(file_agent_id) = extract_pi_mcp_config_agent_id(name_str)
            && !surviving_sanitized.contains(file_agent_id)
            && std::fs::remove_file(path).is_ok()
        {
            removed += 1;
        }
    }
    removed
}

pub(super) fn try_build_pi_spawn_spec(
    cfg: &SessionLaunchConfig,
    include_resume: bool,
    mcp_config_path: Option<&Path>,
) -> Result<ShimSpawnSpec, String> {
    let mut args = vec!["--mode".to_string(), "rpc".to_string()];

    if include_resume
        && let Some(sid) = cfg
            .resume_session_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
    {
        args.push("--session".to_string());
        args.push(sid.to_string());
    }

    if let Some(model) = cfg
        .model
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("default"))
    {
        args.push("--model".to_string());
        args.push(model.to_string());
    }

    if let Some(eff) = cfg.effort {
        args.push("--thinking".to_string());
        args.push(pi_thinking_level(eff).to_string());
    }

    if let Some(append) = cfg
        .system_prompt_append
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        args.push("--append-system-prompt".to_string());
        args.push(append.to_string());
    }

    let mut env = cfg.extra_env.clone();
    if let Some(session_dir) = env
        .remove("ORBIT_PI_SESSION_DIR")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
    {
        args.push("--session-dir".to_string());
        args.push(session_dir);
    }
    env.insert("NO_COLOR".into(), "1".into());
    crate::shell_snapshot::merge_cached_shell_env_into_map(&mut env);

    let mut cleanup_paths = Vec::new();
    if let Some(path) = mcp_config_path {
        let path_str = path.to_string_lossy().to_string();
        // Expose only the private 0600 file path via environment (never pass secrets in argv
        // and never inject unverified CLI flags into `pi --mode rpc`).
        env.insert("ORBIT_MCP_CONFIG".into(), path_str.clone());
        env.insert("PI_MCP_CONFIG".into(), path_str);
        cleanup_paths.push(path.to_path_buf());
    }

    let launch = crate::resolve_executable_for_launch(&cfg.executable);
    let final_args = launch.build_checked_args(&args)?;

    Ok(ShimSpawnSpec {
        sandbox: cfg.sandbox.clone(),
        egress_proxy_url: None,
        shim_id: format!("pi_{}", cfg.agent_id),
        mode: ShimMode::Stdio,
        program: launch.program.to_string_lossy().to_string(),
        args: final_args,
        cwd: cfg.cwd.clone(),
        env,
        cleanup_paths,
    })
}

#[cfg(test)]
pub(super) fn build_pi_spawn_spec(
    cfg: &SessionLaunchConfig,
    include_resume: bool,
    mcp_config_path: Option<&Path>,
) -> ShimSpawnSpec {
    try_build_pi_spawn_spec(cfg, include_resume, mcp_config_path).expect("valid pi spawn spec")
}

pub async fn spawn_pi_session(cfg: SessionLaunchConfig) -> Result<ProviderSessionHandle, String> {
    if cfg.native_fork_only {
        return Err(
            "pi does not support native session fork; deferring to handoff on first prompt".into(),
        );
    }
    let reattached = crate::driver::try_reattach_surviving_shim(&cfg).await?;

    let (shim, is_reattached) = if let Some(existing) = reattached {
        (existing, true)
    } else {
        let mut mcp_guard = match cfg.mcp_spec {
            Some(ref mcp) => Some(write_pi_mcp_config_file(
                &cfg.runtime_dir,
                &cfg.agent_id,
                mcp,
            )?),
            None => None,
        };
        let mut spec =
            try_build_pi_spawn_spec(&cfg, true, mcp_guard.as_ref().and_then(|g| g.path()))?;
        crate::shell_snapshot::merge_login_shell_env_into_map_async(&mut spec.env).await;
        let fresh = spawn_detached_shim(&cfg.orbit_exe, &cfg.shim_socket, &spec)
            .await
            .map_err(|e| format!("failed to spawn pi shim: {e}"))?;
        if let Some(ref mut guard) = mcp_guard {
            guard.disarm();
        }
        (fresh, false)
    };

    let (cmd_tx, cmd_rx) = mpsc::channel::<DriverCommand>(64);
    let (evt_tx, evt_rx) = mpsc::channel::<DriverEvent>(256);
    let (ready_tx, ready_rx) = tokio::sync::watch::channel(crate::driver::DriverReadiness::Booting);
    let evt_tx_handle = evt_tx.downgrade();
    let shim_instance_id = shim.shim_instance_id().map(ToOwned::to_owned);
    let exit_ledger_path = shim.exit_ledger_path().map(ToOwned::to_owned);

    tokio::spawn(Box::pin(run_pi_actor_with_readiness(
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
/// so respawning on the same `shim_socket` never races with the old shim's socket unlink guard.
pub(super) async fn kill_and_wait_shim(shim: &mut ShimClient) {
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

pub(super) struct PiBootState {
    pub(super) persistence_ref: String,
    pub(super) model: Option<String>,
    pub(super) active_provider: Option<String>,
}

fn extract_pi_state_from_data(data: &Value) -> (Option<String>, Option<String>, Option<String>) {
    let session_ref = data
        .get("sessionFile")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            data.get("sessionId")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
        })
        .map(ToOwned::to_owned);

    let mut active_provider: Option<String> = None;
    let model = data.get("model").and_then(|m| {
        if let Some(s) = m.as_str().map(str::trim).filter(|s| !s.is_empty()) {
            if let Some((prov, _)) = s.split_once('/') {
                active_provider = Some(prov.trim().to_string());
            }
            return Some(s.to_string());
        }
        let id = m.get("id").and_then(Value::as_str)?.trim();
        if id.is_empty() {
            return None;
        }
        if let Some(prov) = m
            .get("provider")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            active_provider = Some(prov.to_string());
            if id.contains('/') {
                Some(id.to_string())
            } else {
                Some(format!("{prov}/{id}"))
            }
        } else {
            if let Some((prov, _)) = id.split_once('/') {
                active_provider = Some(prov.trim().to_string());
            }
            Some(id.to_string())
        }
    });

    (session_ref, model, active_provider)
}

pub(super) async fn boot_pi_get_state(
    cfg: &SessionLaunchConfig,
    shim: &mut ShimClient,
    next_cmd_id: &mut u64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
) -> Result<PiBootState, String> {
    let mut next_i64 = (*next_cmd_id).max(1) as i64;
    let alloc_id = rpc_registry
        .reserve_rpc_id(&mut next_i64)
        .await
        .map_err(|e| format!("failed to reserve Pi get_state RPC ID: {e}"))?;
    *next_cmd_id = next_i64.max(1) as u64;
    let req_id = format!("pi_cmd_{alloc_id}");

    let cmd = json!({
        "id": req_id,
        "type": "get_state"
    })
    .to_string();
    shim.write_stdin_line(cmd)
        .await
        .map_err(|e| format!("failed to send Pi get_state: {e}"))?;

    let deadline = tokio::time::Instant::now() + BOOT_GET_STATE_TIMEOUT;
    let mut stderr_tail = String::new();

    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err("Pi RPC get_state timed out".to_string());
        }
        match tokio::time::timeout(remaining, shim.rx.recv()).await {
            Ok(Some(frame)) => {
                if let Some(seq) = frame.seq() {
                    cfg.shim_seq_tracker.fetch_max(seq, Ordering::Relaxed);
                }
                match frame {
                    ShimFrame::StdoutLine { line, .. } => {
                        let Ok(val) = serde_json::from_str::<Value>(&line) else {
                            continue;
                        };
                        if val.get("type").and_then(Value::as_str) == Some("response")
                            && (val.get("id").and_then(Value::as_str) == Some(req_id.as_str())
                                || val.get("command").and_then(Value::as_str) == Some("get_state"))
                        {
                            let ok = val.get("success").and_then(Value::as_bool).unwrap_or(true);
                            if !ok {
                                let err_msg = val
                                    .get("error")
                                    .and_then(Value::as_str)
                                    .unwrap_or("Pi get_state failed");
                                return Err(err_msg.to_string());
                            }
                            let data = val.get("data").unwrap_or(&Value::Null);
                            let (session_ref, model, active_provider) =
                                extract_pi_state_from_data(data);
                            let persistence_ref = session_ref
                                .or_else(|| cfg.resume_session_id.clone())
                                .unwrap_or_else(|| format!("pi_{}", cfg.agent_id));
                            let inferred_provider = active_provider.or_else(|| {
                                cfg.model
                                    .as_deref()
                                    .and_then(|m| m.split_once('/'))
                                    .map(|(p, _)| p.trim().to_string())
                                    .filter(|p| !p.is_empty())
                            });
                            return Ok(PiBootState {
                                persistence_ref,
                                model: model.or_else(|| cfg.model.clone()),
                                active_provider: inferred_provider,
                            });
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
                        return Err(if stderr_tail.is_empty() {
                            format!("Pi exited early during boot (code: {code:?})")
                        } else {
                            format!("Pi exited early during boot (code: {code:?}): {stderr_tail}")
                        });
                    }
                    _ => {}
                }
            }
            Ok(None) => return Err("Pi shim channel closed during boot".to_string()),
            Err(_) => return Err("Pi RPC get_state timed out".to_string()),
        }
    }
}
