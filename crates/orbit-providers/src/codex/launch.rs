//! Codex shim launch, startup serialization, and initial JSON-RPC exchange.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex as StdMutex, OnceLock};
use std::time::Duration;

use orbit_shim::{ShimFrame, ShimMode, ShimSpawnSpec, spawn_detached_shim};
use serde_json::{Value, json};
use tokio::sync::{Mutex as AsyncMutex, mpsc};

use super::requests::build_codex_launch_args;
use super::run_codex_actor_with_readiness;
use crate::driver::{DriverCommand, DriverEvent, ProviderSessionHandle, SessionLaunchConfig};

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
pub(super) fn codex_startup_mutex_for(codex_home: &Path) -> Arc<AsyncMutex<()>> {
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

pub(super) async fn wait_codex_id_response(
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
