//! Codex shim launch, startup serialization, and initial JSON-RPC exchange.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex as StdMutex, OnceLock, Weak};
use std::time::Duration;

use orbit_protocol::AgentStatus;
use orbit_shim::{ShimFrame, ShimMode, ShimSpawnSpec, spawn_detached_shim};
use serde_json::{Value, json};
use tokio::sync::{Mutex as AsyncMutex, mpsc};

use super::requests::{CodexThreadOpenMode, build_codex_launch_args, build_codex_thread_open};
use super::run_codex_actor_with_readiness;
use crate::driver::{
    DriverCommand, DriverEvent, ProviderSessionHandle, SessionLaunchConfig, SessionRpcRegistry,
};

/// Resolve effective `CODEX_HOME` directory from process environment or `$HOME/.codex`.
pub(crate) fn resolve_default_codex_home() -> PathBuf {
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
///
/// Entries hold `Weak<AsyncMutex<()>>` so an active lock identity is never split while any
/// caller holds or awaits it, yet ephemeral temp/worktree `CODEX_HOME` paths reclaim
/// automatically once idle.
pub(super) fn codex_startup_mutex_for(codex_home: &Path) -> Arc<AsyncMutex<()>> {
    static LOCKS: OnceLock<StdMutex<HashMap<PathBuf, Weak<AsyncMutex<()>>>>> = OnceLock::new();
    let key = canonicalize_codex_home_key(codex_home);
    let registry = LOCKS.get_or_init(|| StdMutex::new(HashMap::new()));
    let mut guard = registry.lock().unwrap_or_else(|p| p.into_inner());
    if let Some(existing) = guard.get(&key).and_then(Weak::upgrade) {
        return existing;
    }
    if guard.len() >= 32 {
        guard.retain(|_, weak| weak.strong_count() > 0);
    }
    let mutex = Arc::new(AsyncMutex::new(()));
    guard.insert(key, Arc::downgrade(&mutex));
    mutex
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
        crate::shell_snapshot::merge_login_shell_env_into_map_async(&mut env).await;

        let launch = crate::resolve_executable_for_launch(&cfg.executable);
        let codex_args = build_codex_launch_args(cfg.fast_mode, &cfg.mode);
        let final_args = launch.build_checked_args(&codex_args)?;

        let spec = ShimSpawnSpec {
            sandbox: cfg.sandbox.clone(),
            egress_proxy_url: None,
            shim_id: format!("codex_{}", cfg.agent_id),
            mode: ShimMode::Stdio,
            program: launch.program.to_string_lossy().to_string(),
            args: final_args,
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

pub(super) struct OpenedCodexThread {
    pub(super) thread_id: String,
    pub(super) resolved_model: Option<String>,
    pub(super) inject_handoff_on_next_prompt: bool,
}

/// Open an app-server thread or recover its ID from the session's persisted configuration.
pub(super) async fn open_codex_thread(
    cfg: &SessionLaunchConfig,
    shim: &mut orbit_shim::ShimClient,
    is_reattached: bool,
    rpc_registry: &mut SessionRpcRegistry,
    next_id: &mut u64,
    evt_tx: &mpsc::Sender<DriverEvent>,
) -> Option<OpenedCodexThread> {
    let mut inject_handoff_on_next_prompt = false;

    let (thread_id, resolved_model) = if is_reattached && let Some(ref tid) = cfg.resume_session_id
    {
        (tid.clone(), cfg.model.clone())
    } else {
        let mut next_i64 = *next_id as i64;
        let thread_req_id = match rpc_registry.reserve_rpc_id(&mut next_i64).await {
            Ok(allocated) => {
                *next_id = next_i64.max(1) as u64;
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
                return None;
            }
        };

        let initial_open = if let Some(ref fork_tid) = cfg.fork_from_session_id {
            CodexThreadOpenMode::Fork(fork_tid.as_str())
        } else if let Some(ref resume_tid) = cfg.resume_session_id {
            CodexThreadOpenMode::Resume(resume_tid.as_str())
        } else {
            CodexThreadOpenMode::Start
        };

        let start_msg = build_codex_thread_open(cfg, thread_req_id, initial_open);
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
            return None;
        }

        let thread_res = match wait_codex_id_response(shim, thread_req_id, &cfg.shim_seq_tracker)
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
                    return None;
                }
                let mut next_i64 = *next_id as i64;
                let fallback_id = match rpc_registry.reserve_rpc_id(&mut next_i64).await {
                    Ok(allocated) => {
                        *next_id = next_i64.max(1) as u64;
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
                        return None;
                    }
                };
                let fallback_msg =
                    build_codex_thread_open(cfg, fallback_id, CodexThreadOpenMode::Start);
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
                    return None;
                }
                match wait_codex_id_response(shim, fallback_id, &cfg.shim_seq_tracker).await {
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
                        return None;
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
                return None;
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
    Some(OpenedCodexThread {
        thread_id,
        resolved_model,
        inject_handoff_on_next_prompt,
    })
}

#[cfg(test)]
mod launch_lock_tests {
    use super::*;

    #[test]
    fn codex_startup_mutex_shares_live_lock_and_drops_idle_weak_entries() {
        let p = PathBuf::from("/tmp/orbit-codex-weak-lock-test-shared");
        let l1 = codex_startup_mutex_for(&p);
        let l2 = codex_startup_mutex_for(&p);
        assert!(
            Arc::ptr_eq(&l1, &l2),
            "concurrent callers for the same CODEX_HOME must share one Mutex"
        );
        drop(l1);
        drop(l2);
        // Exercise prune threshold (> 32 ephemeral paths).
        for i in 0..48 {
            let _ = codex_startup_mutex_for(&PathBuf::from(format!(
                "/tmp/orbit-codex-weak-ephemeral-{i}"
            )));
        }
    }
}
