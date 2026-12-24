//! ACP JSON-RPC worker for warm side sessions.

use std::collections::HashSet;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};

use base64::Engine as _;
use orbit_protocol::{
    ProviderKind, ReasoningEffort, SideQuestionContextStrategy, SideQuestionStepStatus,
    SideQuestionWriteBlockNotice,
};
use serde_json::{Value, json};
use tokio::io::BufReader;
use tokio::process::ChildStdin;
use tokio::sync::{Mutex, Notify, mpsc};
use tracing::{debug, warn};

use super::clock::SideTurnClock;
use super::process::{
    SideStdoutLineAction, SpawnedSideChild, build_wrapped_side_command, parse_side_stdout_next,
    write_ndjson_line,
};
use super::steps::upsert_side_step;
use super::{
    HANDSHAKE_TIMEOUT, MAX_INLINE_IMAGE_BYTES, SideReadOnlyPolicy, SideTurnEvent, SideTurnOutcome,
    SideTurnTimeouts, WarmSideLaunchConfig, WarmSideMetadata, WarmSideSessionHandle, WorkerCommand,
    classify_side_step, detect_image_mime, fallback_side_strategy,
};
use crate::acp_callbacks::{AcpCallbackHost, AcpCallbackOutcome, JSONRPC_PERMISSION_DENIED};
use crate::acp_providers::acp_spawn_args;
use crate::antigravity::{
    build_agy_model_config_requests, normalize_agy_base_model_id, parse_agy_config_option_value,
    parse_agy_fast_mode_config_value, resolve_agy_wire_model_id_with_default,
    strip_trailing_effort_suffix,
};

static AGY_SIDE_STARTUP_LOCK: std::sync::LazyLock<Mutex<()>> =
    std::sync::LazyLock::new(|| Mutex::new(()));

/// Build a JSON-RPC `-32601` error reply for unknown agent->client requests on ACP side workers
/// so the ACP agent never stalls awaiting a reply.
pub fn build_acp_side_unsupported_request_reply(req_id: &Value, method: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {
            "code": -32601,
            "message": format!("Method `{method}` is not supported in /btw side session")
        }
    })
}

fn acp_side_spawn_args(cfg: &WarmSideLaunchConfig) -> Vec<String> {
    if cfg.provider == ProviderKind::Antigravity {
        let mut args = vec!["acp".to_string(), "--stdio".to_string()];
        if let Some(gemini_dir) = cfg
            .env
            .get("ORBIT_AGY_GEMINI_DIR")
            .map(String::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            args.push("--gemini-dir".to_string());
            args.push(gemini_dir.to_string());
            args.push("--app-data-dir".to_string());
            args.push("antigravity-cli".to_string());
        }
        args
    } else if cfg.provider == ProviderKind::Acp {
        cfg.acp_spec
            .as_ref()
            .map(|s| s.args.clone())
            .unwrap_or_else(|| vec!["acp".to_string()])
    } else {
        acp_spawn_args(cfg.provider, &cfg.executable)
    }
}

fn acp_side_child_env(cfg: &WarmSideLaunchConfig) -> std::collections::HashMap<String, String> {
    let mut env = cfg.env.clone();
    if cfg.provider == ProviderKind::Antigravity {
        env.remove("ORBIT_AGY_GEMINI_DIR");
    }
    if cfg.provider == ProviderKind::Dsh {
        env.insert("DSH_PERMISSION_MODE".to_string(), "read-only".to_string());
    }
    env
}

fn acp_init_supports_fork(init_val: &Value) -> bool {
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

pub(super) async fn spawn_acp_warm_side_session(
    cfg: WarmSideLaunchConfig,
) -> Result<WarmSideSessionHandle, String> {
    // Serialize Antigravity ACP startup handshakes to avoid OAuth token refresh races.
    let _agy_guard = if cfg.provider == ProviderKind::Antigravity {
        Some(AGY_SIDE_STARTUP_LOCK.lock().await)
    } else {
        None
    };

    let spawn_args = acp_side_spawn_args(&cfg);
    let child_env = acp_side_child_env(&cfg);
    let target_tier = cfg.side_sandbox.as_ref().map(|_| cfg.side_sandbox_tier);
    let (cmd, acp_sandbox_guard) = build_wrapped_side_command(
        &cfg.executable,
        &spawn_args,
        &cfg.cwd,
        &child_env,
        cfg.side_sandbox.as_ref(),
        target_tier,
    )?;
    let mut proc = SpawnedSideChild::spawn(cmd, &format!("{} ACP", cfg.provider.display_name()))?;

    let (mut cb_host, mut cb_rx) = AcpCallbackHost::new(cfg.cwd.clone());
    if let Some(ref spec) = cfg.side_sandbox {
        cb_host.set_side_sandbox(spec.without_account_slot());
    }
    let mut next_rpc_id = 1i64;

    let init_id = next_rpc_id;
    next_rpc_id += 1;
    let init_req = json!({
        "jsonrpc": "2.0",
        "id": init_id,
        "method": "initialize",
        "params": {
            "protocolVersion": 1,
            "clientCapabilities": {
                "fs": { "readTextFile": true, "writeTextFile": false },
                "terminal": true
            },
            "clientInfo": {
                "name": "orbit-side-session",
                "version": env!("CARGO_PKG_VERSION")
            }
        }
    })
    .to_string();
    write_ndjson_line(&mut proc.stdin, &init_req).await?;

    let init_val = match wait_acp_rpc_response(&mut proc.stdout_lines, init_id).await {
        Ok(v) => v,
        Err(err) => {
            let _ = orbit_shim::process::terminate_child_process_group(&mut proc.child, None).await;
            proc.stderr_task.abort();
            return Err(format!("ACP side initialize failed: {err}"));
        }
    };

    let want_fork = cfg
        .fork_from_session_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let forked = if let Some(parent_sid) = want_fork
        && acp_init_supports_fork(&init_val)
    {
        let fork_id = next_rpc_id;
        next_rpc_id += 1;
        let fork_req = json!({
            "jsonrpc": "2.0",
            "id": fork_id,
            "method": "session/fork",
            "params": {
                "sessionId": parent_sid,
                "cwd": cfg.cwd.to_string_lossy(),
                "mcpServers": []
            }
        })
        .to_string();
        let _ = write_ndjson_line(&mut proc.stdin, &fork_req).await;
        match wait_acp_rpc_response(&mut proc.stdout_lines, fork_id).await {
            Ok(val)
                if val
                    .get("sessionId")
                    .and_then(Value::as_str)
                    .is_some_and(|sid| !sid.is_empty() && sid != parent_sid) =>
            {
                let sid = val
                    .get("sessionId")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                Some((sid, val))
            }
            other => {
                debug!(
                    ?other,
                    "ACP native session/fork unavailable; opening fresh side session"
                );
                None
            }
        }
    } else {
        None
    };

    let (session_id, sess_val, strategy, cache_eligible) = match forked {
        Some((sid, val)) => (sid, val, SideQuestionContextStrategy::NativeFork, true),
        None => {
            let (sid, val) = match open_fresh_acp_side_session(
                &mut proc.stdin,
                &mut proc.stdout_lines,
                &mut next_rpc_id,
                &cfg.cwd,
            )
            .await
            {
                Ok(res) => res,
                Err(err) => {
                    let _ =
                        orbit_shim::process::terminate_child_process_group(&mut proc.child, None)
                            .await;
                    proc.stderr_task.abort();
                    return Err(err);
                }
            };
            (
                sid,
                val,
                fallback_side_strategy(cfg.has_parent_agent),
                false,
            )
        }
    };

    let effective_model = if cfg.provider == ProviderKind::Antigravity {
        match configure_antigravity_side_session(
            &mut proc.stdin,
            &mut proc.stdout_lines,
            &mut next_rpc_id,
            &session_id,
            &sess_val,
            cfg.model.as_deref(),
            cfg.effort,
            cfg.fast_mode,
        )
        .await
        {
            Ok(model) => model,
            Err(err) => {
                let _ =
                    orbit_shim::process::terminate_child_process_group(&mut proc.child, None).await;
                proc.stderr_task.abort();
                return Err(err);
            }
        }
    } else {
        let mut config_options = crate::acp::protocol::parse_config_options(&sess_val);
        let has_native_models = sess_val.get("models").is_some_and(Value::is_object);
        let server_current_model =
            crate::acp::protocol::extract_current_model_from_session(&sess_val);
        let mut model_applied = false;

        if let Some(model) = cfg
            .model
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            && !crate::acp::protocol::model_config_matches_current(
                &config_options,
                server_current_model.as_deref(),
                model,
            )
            && !(model.eq_ignore_ascii_case("default") || model.eq_ignore_ascii_case("auto"))
        {
            let use_cfg = (!has_native_models
                && crate::acp::protocol::has_model_config_option(&config_options))
                || cfg.provider == ProviderKind::Dsh;
            if use_cfg {
                if let Some((cfg_id, cfg_val)) =
                    crate::acp::protocol::find_model_config_option(&config_options, model)
                {
                    let mid = next_rpc_id;
                    next_rpc_id += 1;
                    let set_cfg = json!({
                        "jsonrpc": "2.0",
                        "id": mid,
                        "method": "session/set_config_option",
                        "params": {
                            "sessionId": session_id,
                            "configId": cfg_id,
                            "value": cfg_val
                        }
                    })
                    .to_string();
                    match send_acp_rpc_expect_result(
                        &mut proc.stdin,
                        &mut proc.stdout_lines,
                        &set_cfg,
                        mid,
                    )
                    .await
                    {
                        Ok(resp) => {
                            model_applied = true;
                            let updated = crate::acp::protocol::parse_config_options(&resp);
                            if !updated.is_empty() {
                                config_options = updated;
                            }
                        }
                        Err(AcpRpcError::Rejected(err)) => {
                            warn!(
                                provider = %cfg.provider.slug(),
                                model,
                                error = %err,
                                "ACP side session/set_config_option(model) rejected"
                            );
                        }
                        Err(AcpRpcError::Fatal(err)) => {
                            let _ = orbit_shim::process::terminate_child_process_group(
                                &mut proc.child,
                                None,
                            )
                            .await;
                            proc.stderr_task.abort();
                            return Err(err);
                        }
                    }
                }
            } else {
                let mid = next_rpc_id;
                next_rpc_id += 1;
                let set_model = json!({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "method": "session/set_model",
                    "params": { "sessionId": session_id, "modelId": model }
                })
                .to_string();
                match send_acp_rpc_expect_result(
                    &mut proc.stdin,
                    &mut proc.stdout_lines,
                    &set_model,
                    mid,
                )
                .await
                {
                    Ok(_) => {
                        model_applied = true;
                    }
                    Err(AcpRpcError::Rejected(err)) => {
                        warn!(
                            provider = %cfg.provider.slug(),
                            model,
                            error = %err,
                            "ACP side session/set_model rejected"
                        );
                    }
                    Err(AcpRpcError::Fatal(err)) => {
                        let _ = orbit_shim::process::terminate_child_process_group(
                            &mut proc.child,
                            None,
                        )
                        .await;
                        proc.stderr_task.abort();
                        return Err(err);
                    }
                }
            }
        }

        if let Some(eff) = cfg.effort
            && let Some((opt_id, opt_val)) =
                crate::acp::protocol::find_effort_config_option(&config_options, eff)
        {
            let eid = next_rpc_id;
            next_rpc_id += 1;
            let set_effort = json!({
                "jsonrpc": "2.0",
                "id": eid,
                "method": "session/set_config_option",
                "params": {
                    "sessionId": session_id,
                    "configId": opt_id,
                    "value": opt_val
                }
            })
            .to_string();
            match send_acp_rpc_expect_result(
                &mut proc.stdin,
                &mut proc.stdout_lines,
                &set_effort,
                eid,
            )
            .await
            {
                Ok(_) => {}
                Err(AcpRpcError::Rejected(err)) => {
                    warn!(
                        provider = %cfg.provider.slug(),
                        effort = ?eff,
                        error = %err,
                        "ACP side session/set_config_option(effort) rejected"
                    );
                }
                Err(AcpRpcError::Fatal(err)) => {
                    let _ =
                        orbit_shim::process::terminate_child_process_group(&mut proc.child, None)
                            .await;
                    proc.stderr_task.abort();
                    return Err(err);
                }
            }
        }

        if model_applied {
            cfg.model.clone().or(server_current_model)
        } else {
            server_current_model.or_else(|| cfg.model.clone())
        }
    };

    if let Some(modes) = sess_val
        .pointer("/modes/availableModes")
        .and_then(Value::as_array)
        && modes
            .iter()
            .any(|m| m.get("id").and_then(Value::as_str) == Some("plan"))
    {
        let mid = next_rpc_id;
        next_rpc_id += 1;
        let set_mode = json!({
            "jsonrpc": "2.0",
            "id": mid,
            "method": "session/set_mode",
            "params": { "sessionId": session_id, "modeId": "plan" }
        })
        .to_string();
        match send_acp_rpc_expect_result(&mut proc.stdin, &mut proc.stdout_lines, &set_mode, mid)
            .await
        {
            Ok(_) => {}
            Err(AcpRpcError::Rejected(err)) => {
                warn!(
                    provider = %cfg.provider.slug(),
                    error = %err,
                    "ACP side session/set_mode(plan) rejected"
                );
            }
            Err(AcpRpcError::Fatal(err)) => {
                let _ =
                    orbit_shim::process::terminate_child_process_group(&mut proc.child, None).await;
                proc.stderr_task.abort();
                return Err(err);
            }
        }
    }

    drop(_agy_guard);

    let meta = WarmSideMetadata {
        strategy,
        cache_eligible,
        effective_provider: cfg.provider,
        effective_acp_agent_id: cfg.acp_agent_id.clone(),
        effective_model,
    };

    let (cmd_tx, mut cmd_rx) = mpsc::channel::<WorkerCommand>(4);
    let cancel_notify = Arc::new(Notify::new());
    let alive = Arc::new(AtomicBool::new(true));
    let cancel_bg = Arc::clone(&cancel_notify);
    let alive_bg = Arc::clone(&alive);
    let live_pgid = Arc::new(AtomicU32::new(proc.pgid.filter(|&p| p > 1).unwrap_or(0)));
    let live_pgid_bg = Arc::clone(&live_pgid);
    let cwd_bg = cfg.cwd.clone();
    let policy_bg = Arc::clone(&cfg.read_only_policy);

    tokio::spawn(async move {
        while let Some(cmd) = cmd_rx.recv().await {
            match cmd {
                WorkerCommand::Shutdown => break,
                WorkerCommand::RunTurn {
                    req,
                    event_tx,
                    reply_tx,
                } => {
                    let prompt_id = next_rpc_id;
                    next_rpc_id += 1;
                    let mut prompt_blocks = vec![json!({ "type": "text", "text": req.prompt })];
                    for path in &req.attachment_paths {
                        if let Some(mime) = detect_image_mime(path)
                            && let Ok(meta) = std::fs::metadata(path)
                            && meta.len() as usize <= MAX_INLINE_IMAGE_BYTES
                            && let Ok(bytes) = std::fs::read(path)
                        {
                            let b64 = base64::engine::general_purpose::STANDARD.encode(bytes);
                            prompt_blocks.push(json!({
                                "type": "image",
                                "mimeType": mime,
                                "data": b64
                            }));
                        }
                    }
                    let frame = json!({
                        "jsonrpc": "2.0",
                        "id": prompt_id,
                        "method": "session/prompt",
                        "params": { "sessionId": session_id, "prompt": prompt_blocks }
                    })
                    .to_string();
                    if let Err(err) = write_ndjson_line(&mut proc.stdin, &frame).await {
                        alive_bg.store(false, Ordering::Release);
                        let _ = reply_tx.send(Err(err));
                        break;
                    }

                    let outcome = run_acp_single_turn(
                        &mut proc.stdin,
                        &mut proc.stdout_lines,
                        &mut cb_host,
                        &mut cb_rx,
                        &session_id,
                        prompt_id,
                        &cwd_bg,
                        &policy_bg,
                        &cancel_bg,
                        &event_tx,
                        req.timeouts,
                    )
                    .await;
                    let fatal = outcome.is_err();
                    if fatal {
                        alive_bg.store(false, Ordering::Release);
                    }
                    let _ = reply_tx.send(outcome);
                    if fatal {
                        break;
                    }
                }
            }
        }
        proc.teardown(&alive_bg, &live_pgid_bg, acp_sandbox_guard)
            .await;
    });

    Ok(WarmSideSessionHandle {
        meta,
        cmd_tx,
        cancel_notify,
        alive,
        child_pgid: Some(live_pgid),
        codex_cleanup: None,
        cleanup_paths: cfg.cleanup_paths,
        on_cleanup: cfg.on_cleanup,
    })
}

async fn open_fresh_acp_side_session(
    stdin: &mut ChildStdin,
    stdout_lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    next_rpc_id: &mut i64,
    cwd: &Path,
) -> Result<(String, Value), String> {
    let new_id = *next_rpc_id;
    *next_rpc_id += 1;
    let new_req = json!({
        "jsonrpc": "2.0",
        "id": new_id,
        "method": "session/new",
        "params": {
            "cwd": cwd.to_string_lossy(),
            "mcpServers": []
        }
    })
    .to_string();
    write_ndjson_line(stdin, &new_req).await?;
    let val = wait_acp_rpc_response(stdout_lines, new_id)
        .await
        .map_err(|e| e.to_string())?;
    let sid = val
        .get("sessionId")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "ACP session/new returned empty sessionId".to_string())?
        .to_string();
    Ok((sid, val))
}

/// Apply Antigravity model, thinking effort, and fast-mode configuration on a newly opened
/// `/btw` ACP session, mirroring `antigravity::open_agy_session` so normalized base IDs like
/// `gemini-4-neon` + `xhigh` resolve to the wire ID (`gemini-4-neon-xhigh`) expected by `agy acp`.
#[allow(clippy::too_many_arguments)]
async fn configure_antigravity_side_session(
    stdin: &mut ChildStdin,
    stdout_lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    next_rpc_id: &mut i64,
    session_id: &str,
    sess_val: &Value,
    requested_model: Option<&str>,
    requested_effort: Option<ReasoningEffort>,
    fast_mode: bool,
) -> Result<Option<String>, String> {
    let available_model_ids: HashSet<String> = sess_val
        .pointer("/models/availableModels")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|item| item.get("modelId").and_then(Value::as_str))
                .map(ToOwned::to_owned)
                .collect()
        })
        .unwrap_or_default();

    let canonical_base_ids: HashSet<String> = sess_val
        .get("configOptions")
        .and_then(Value::as_array)
        .and_then(|arr| {
            arr.iter()
                .find(|opt| opt.get("id").and_then(Value::as_str) == Some("model"))
        })
        .and_then(|opt| opt.get("options"))
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|item| item.get("value").and_then(Value::as_str))
                .map(ToOwned::to_owned)
                .collect()
        })
        .unwrap_or_default();

    let raw_initial_model = sess_val
        .pointer("/models/currentModelId")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);

    let initial_server_base = raw_initial_model
        .as_deref()
        .map(|m| normalize_agy_base_model_id(m, &canonical_base_ids))
        .or_else(|| parse_agy_config_option_value(sess_val, "model"));

    let session_default_effort = parse_agy_config_option_value(sess_val, "thought_level")
        .and_then(|s| ReasoningEffort::from_slug(&s))
        .or_else(|| {
            raw_initial_model
                .as_deref()
                .and_then(|m| strip_trailing_effort_suffix(m).1)
        });

    let requested_model = requested_model.map(str::trim).filter(|s| !s.is_empty());
    let requested_suffix_effort = requested_model
        .filter(|m| !canonical_base_ids.contains(*m))
        .and_then(|m| strip_trailing_effort_suffix(m).1);
    let effective_requested_effort = requested_effort.or(requested_suffix_effort);
    let requested_base =
        requested_model.map(|m| normalize_agy_base_model_id(m, &canonical_base_ids));

    let skip_set_model = effective_requested_effort.is_none()
        && requested_base.is_some()
        && initial_server_base.as_deref() == requested_base.as_deref();

    let mut model_applied = skip_set_model;
    if !skip_set_model
        && (requested_model.is_some() || effective_requested_effort.is_some())
        && let Some(base_m) = requested_model
            .map(ToOwned::to_owned)
            .or_else(|| initial_server_base.clone())
    {
        let has_model_config_option = sess_val
            .get("configOptions")
            .and_then(Value::as_array)
            .is_some_and(|opts| {
                opts.iter()
                    .any(|o| o.get("id").and_then(Value::as_str) == Some("model"))
            });

        if !available_model_ids.is_empty() {
            let wire_model_id = resolve_agy_wire_model_id_with_default(
                &base_m,
                effective_requested_effort,
                session_default_effort,
                &available_model_ids,
                &canonical_base_ids,
            );
            let mid = *next_rpc_id;
            *next_rpc_id += 1;
            let set_model = json!({
                "jsonrpc": "2.0",
                "id": mid,
                "method": "session/set_model",
                "params": { "sessionId": session_id, "modelId": wire_model_id }
            })
            .to_string();
            match send_acp_rpc_expect_result(stdin, stdout_lines, &set_model, mid).await {
                Ok(_) => {
                    model_applied = true;
                }
                Err(AcpRpcError::Rejected(err)) => {
                    warn!(
                        model = %wire_model_id,
                        error = %err,
                        "Antigravity side session/set_model rejected"
                    );
                }
                Err(AcpRpcError::Fatal(err)) => return Err(err),
            }
        } else if has_model_config_option {
            let normalized_target = requested_base.as_deref().unwrap_or(&base_m);
            let reqs = build_agy_model_config_requests(
                session_id,
                normalized_target,
                effective_requested_effort,
                &available_model_ids,
                &canonical_base_ids,
                next_rpc_id,
            );
            for (rid, req) in reqs {
                let is_model_req =
                    req.pointer("/params/configId").and_then(Value::as_str) == Some("model");
                match send_acp_rpc_expect_result(stdin, stdout_lines, &req.to_string(), rid).await {
                    Ok(_) => {
                        if is_model_req {
                            model_applied = true;
                        }
                    }
                    Err(AcpRpcError::Rejected(err)) => {
                        warn!(
                            model = %normalized_target,
                            error = %err,
                            "Antigravity side session/set_config_option rejected"
                        );
                        if is_model_req {
                            // Do not leak the rejected model's effort onto the fallback model.
                            break;
                        }
                    }
                    Err(AcpRpcError::Fatal(err)) => return Err(err),
                }
            }
        } else if let Some(raw_model) = requested_model {
            let mid = *next_rpc_id;
            *next_rpc_id += 1;
            let set_model = json!({
                "jsonrpc": "2.0",
                "id": mid,
                "method": "session/set_model",
                "params": { "sessionId": session_id, "modelId": raw_model }
            })
            .to_string();
            match send_acp_rpc_expect_result(stdin, stdout_lines, &set_model, mid).await {
                Ok(_) => {
                    model_applied = true;
                }
                Err(AcpRpcError::Rejected(err)) => {
                    warn!(
                        model = raw_model,
                        error = %err,
                        "Antigravity side session/set_model rejected (empty model catalog)"
                    );
                }
                Err(AcpRpcError::Fatal(err)) => return Err(err),
            }
        }
    }

    if let Some(advertised_fast) = parse_agy_fast_mode_config_value(sess_val)
        && advertised_fast != fast_mode
    {
        let mid = *next_rpc_id;
        *next_rpc_id += 1;
        let set_fast = json!({
            "jsonrpc": "2.0",
            "id": mid,
            "method": "session/set_config_option",
            "params": {
                "sessionId": session_id,
                "configId": "fast_mode",
                "value": if fast_mode { "on" } else { "off" }
            }
        })
        .to_string();
        match send_acp_rpc_expect_result(stdin, stdout_lines, &set_fast, mid).await {
            Ok(_) => {}
            Err(AcpRpcError::Rejected(err)) => {
                warn!(
                    fast_mode,
                    error = %err,
                    "Antigravity side session/set_config_option(fast_mode) rejected"
                );
            }
            Err(AcpRpcError::Fatal(err)) => return Err(err),
        }
    }

    if model_applied {
        Ok(requested_base
            .or(initial_server_base)
            .or_else(|| requested_model.map(ToOwned::to_owned)))
    } else {
        Ok(initial_server_base)
    }
}

#[derive(Debug)]
enum AcpRpcError {
    Rejected(String),
    Fatal(String),
}

impl std::fmt::Display for AcpRpcError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Rejected(msg) | Self::Fatal(msg) => f.write_str(msg),
        }
    }
}

async fn send_acp_rpc_expect_result(
    stdin: &mut ChildStdin,
    stdout_lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    payload: &str,
    expected_id: i64,
) -> Result<Value, AcpRpcError> {
    write_ndjson_line(stdin, payload)
        .await
        .map_err(AcpRpcError::Fatal)?;
    wait_acp_rpc_response(stdout_lines, expected_id).await
}

async fn wait_acp_rpc_response(
    stdout_lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    expected_id: i64,
) -> Result<Value, AcpRpcError> {
    tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
        while let Some(line) = stdout_lines
            .next_line()
            .await
            .map_err(|e| AcpRpcError::Fatal(format!("ACP stdout read failed: {e}")))?
        {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let Ok(v) = serde_json::from_str::<Value>(trimmed) else {
                continue;
            };
            if v.get("id").and_then(Value::as_i64) == Some(expected_id) && v.get("method").is_none()
            {
                if let Some(err) = v.get("error") {
                    let msg = err
                        .get("message")
                        .and_then(Value::as_str)
                        .unwrap_or("ACP RPC error");
                    return Err(AcpRpcError::Rejected(msg.to_string()));
                }
                return Ok(v.get("result").cloned().unwrap_or(Value::Null));
            }
        }
        Err(AcpRpcError::Fatal(
            "ACP side worker exited during handshake".to_string(),
        ))
    })
    .await
    .map_err(|_| AcpRpcError::Fatal("ACP side handshake timed out".to_string()))?
}

async fn send_acp_side_permission_denied(
    stdin: &mut ChildStdin,
    req_id: &Value,
    tool_name: &str,
    reason: String,
    event_tx: &mpsc::UnboundedSender<SideTurnEvent>,
) {
    let err_resp = json!({
        "jsonrpc": "2.0",
        "id": req_id,
        "error": { "code": JSONRPC_PERMISSION_DENIED, "message": reason }
    })
    .to_string();
    let _ = write_ndjson_line(stdin, &err_resp).await;
    let _ = event_tx.send(SideTurnEvent::WriteBlocked(SideQuestionWriteBlockNotice {
        tool_name: tool_name.into(),
        reason,
    }));
}

async fn send_acp_cancel(stdin: &mut ChildStdin, session_id: &str) {
    let cancel_notif = json!({
        "jsonrpc": "2.0",
        "method": "session/cancel",
        "params": { "sessionId": session_id }
    })
    .to_string();
    let _ = write_ndjson_line(stdin, &cancel_notif).await;
}

#[allow(clippy::too_many_arguments)]
async fn run_acp_single_turn(
    stdin: &mut ChildStdin,
    stdout_lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    cb_host: &mut AcpCallbackHost,
    cb_rx: &mut mpsc::Receiver<String>,
    session_id: &str,
    prompt_rpc_id: i64,
    cwd: &Path,
    policy: &Arc<dyn SideReadOnlyPolicy>,
    cancel_notify: &Arc<Notify>,
    event_tx: &mpsc::UnboundedSender<SideTurnEvent>,
    timeouts: SideTurnTimeouts,
) -> Result<SideTurnOutcome, String> {
    let mut accumulated = String::new();
    let mut seen_step_ids = HashSet::new();
    let mut tool_calls_by_id: std::collections::HashMap<String, Value> =
        std::collections::HashMap::new();
    let mut clock = SideTurnClock::start(timeouts);

    loop {
        let (dl, deadline_reason) = clock.next_deadline();
        let sleep_fut = tokio::time::sleep_until(dl);
        tokio::pin!(sleep_fut);

        tokio::select! {
            biased;
            _ = cancel_notify.notified(), if !clock.cancel_requested() => {
                send_acp_cancel(stdin, session_id).await;
                clock.start_cancel_grace();
            }
            Some(cb_reply) = cb_rx.recv() => {
                clock.note_activity();
                let _ = write_ndjson_line(stdin, &cb_reply).await;
            }
            _ = &mut sleep_fut => {
                if clock.cancel_requested() {
                    return Ok(SideTurnOutcome { full_text: accumulated, cancelled: true, usage: None });
                }
                send_acp_cancel(stdin, session_id).await;
                return Err(clock.format_timeout_error("ACP side question", deadline_reason, seen_step_ids.len()));
            }
            next = stdout_lines.next_line() => {
                let v = match parse_side_stdout_next(next, clock.cancel_requested(), &accumulated, None, "ACP") {
                    SideStdoutLineAction::Json(v) => v,
                    SideStdoutLineAction::Skip => continue,
                    SideStdoutLineAction::Finish(res) => return res,
                };

                if v.get("id").and_then(Value::as_i64) == Some(prompt_rpc_id)
                    && v.get("method").is_none()
                {
                    if let Some(err) = v.get("error") && !clock.cancel_requested() {
                        let msg = err
                            .get("message")
                            .and_then(Value::as_str)
                            .unwrap_or("ACP side prompt failed")
                            .to_string();
                        return Err(msg);
                    }
                    return Ok(SideTurnOutcome {
                        full_text: accumulated,
                        cancelled: clock.cancel_requested(),
                        usage: None,
                    });
                }

                if let Some(req_id) = v.get("id")
                    && let Some(method) = v.get("method").and_then(Value::as_str)
                {
                    clock.note_activity();
                    let params = v.get("params").unwrap_or(&Value::Null);
                    match method {
                        "fs/write_text_file" => {
                            send_acp_side_permission_denied(
                                stdin,
                                req_id,
                                "Write",
                                "Workspace files are kept untouched in /btw so your main session isn't modified.".to_string(),
                                event_tx,
                            )
                            .await;
                        }
                        "fs/read_text_file" | "terminal/create" => {
                            let (policy_tool, display_tool) = if method == "fs/read_text_file" {
                                ("Read", "Read")
                            } else {
                                ("terminal/create", "Terminal")
                            };
                            if let Err(reason) = policy.check_tool(policy_tool, params, cwd) {
                                send_acp_side_permission_denied(
                                    stdin,
                                    req_id,
                                    display_tool,
                                    reason,
                                    event_tx,
                                )
                                .await;
                            } else if let AcpCallbackOutcome::Reply(reply) =
                                cb_host.handle_request(req_id, method, params).await
                            {
                                let _ = write_ndjson_line(stdin, &reply).await;
                            }
                        }
                        "session/request_permission" => {
                            handle_acp_side_permission(
                                stdin,
                                req_id,
                                params,
                                &tool_calls_by_id,
                                cwd,
                                policy,
                                event_tx,
                            )
                            .await;
                        }
                        "terminal/output"
                        | "terminal/wait_for_exit"
                        | "terminal/kill"
                        | "terminal/release" => {
                            if let AcpCallbackOutcome::Reply(reply) =
                                cb_host.handle_request(req_id, method, params).await
                            {
                                let _ = write_ndjson_line(stdin, &reply).await;
                            }
                        }
                        _ => {
                            let err_reply =
                                build_acp_side_unsupported_request_reply(req_id, method)
                                    .to_string();
                            let _ = write_ndjson_line(stdin, &err_reply).await;
                        }
                    }
                    continue;
                }

                if v.get("method").and_then(Value::as_str) == Some("session/update")
                    && let Some(update) = v.pointer("/params/update")
                {
                    let utype = update
                        .get("sessionUpdate")
                        .and_then(Value::as_str)
                        .unwrap_or("");
                    match utype {
                        "agent_message_chunk" => {
                            clock.note_activity();
                            if let Some(txt) = update
                                .pointer("/content/text")
                                .and_then(Value::as_str)
                                .filter(|s| !s.is_empty())
                            {
                                accumulated.push_str(txt);
                                let _ = event_tx.send(SideTurnEvent::TextDelta(txt.to_string()));
                            }
                        }
                        "agent_thought_chunk" => {
                            clock.note_activity();
                            if let Some(txt) = update
                                .pointer("/content/text")
                                .and_then(Value::as_str)
                                .filter(|s| !s.is_empty())
                            {
                                let _ =
                                    event_tx.send(SideTurnEvent::ThinkingDelta(txt.to_string()));
                            }
                        }
                        "tool_call" | "tool_call_update" => {
                            clock.note_activity();
                            let step_id = update
                                .get("toolCallId")
                                .and_then(Value::as_str)
                                .unwrap_or("acp_tool")
                                .to_string();
                            let status = match update
                                .get("status")
                                .and_then(Value::as_str)
                                .unwrap_or("in_progress")
                            {
                                "completed" => SideQuestionStepStatus::Completed,
                                "failed" => SideQuestionStepStatus::Failed,
                                _ => SideQuestionStepStatus::Running,
                            };
                            if matches!(status, SideQuestionStepStatus::Running) {
                                let mut merged = tool_calls_by_id
                                    .get(&step_id)
                                    .and_then(Value::as_object)
                                    .cloned()
                                    .unwrap_or_default();
                                if let Some(obj) = update.as_object() {
                                    for key in ["toolCallId", "title", "kind", "rawInput", "locations"] {
                                        if let Some(val) = obj.get(key)
                                            && !val.is_null()
                                        {
                                            merged.insert(key.to_string(), val.clone());
                                        }
                                    }
                                }
                                tool_calls_by_id.insert(step_id.clone(), Value::Object(merged));
                            } else {
                                tool_calls_by_id.remove(&step_id);
                            }
                            let cached = tool_calls_by_id.get(&step_id);
                            let title = update
                                .get("title")
                                .or_else(|| cached.and_then(|c| c.get("title")))
                                .or_else(|| update.get("kind"))
                                .and_then(Value::as_str)
                                .unwrap_or("Tool");
                            let raw_input = update
                                .get("rawInput")
                                .or_else(|| cached.and_then(|c| c.get("rawInput")))
                                .unwrap_or(&Value::Null);
                            let step =
                                classify_side_step(title, raw_input, step_id, status);
                            upsert_side_step(&mut seen_step_ids, step, false, event_tx);
                        }
                        "plan" | "current_mode_update" => {
                            clock.note_activity();
                        }
                        _ => {}
                    }
                }
            }
        }
    }
}

/// Normalize ACP `session/request_permission` parameters into a canonical tool name and input
/// object, mapping Antigravity/ACP tool names (`run_command`, `CommandLine`, `read_file`, etc.)
/// and falling back to `/toolCall/title` when `rawInput` omits an explicit command field.
pub fn map_acp_side_permission_tool(params: &Value) -> (String, Value) {
    let kind_raw = params
        .pointer("/toolCall/kind")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let title_raw = params
        .pointer("/toolCall/title")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let tool_key = kind_raw.or(title_raw).unwrap_or("tool");
    let mut raw_input = params
        .pointer("/toolCall/rawInput")
        .cloned()
        .unwrap_or_else(|| json!({}));

    let mapped_name =
        match tool_key.to_ascii_lowercase().as_str() {
            "read" | "read_file" | "file_read" | "read_image" | "view_file"
            | "view_file_outline" | "view_code_item" => "Read".to_string(),
            "search" | "grep" | "grep_search" | "glob" | "find_by_name" | "ls" | "list_dir" => {
                "Grep".to_string()
            }
            "fetch" | "webfetch" | "web_fetch" | "read_url_content" | "search_web"
            | "web_search" => "WebFetch".to_string(),
            "execute" | "shell" | "bash" | "pwsh" | "run_command" | "execute_command"
            | "terminal" => "Bash".to_string(),
            "command_status" => "command_status".to_string(),
            "edit"
            | "write"
            | "write_file"
            | "write_to_file"
            | "replace_file_content"
            | "multi_replace_file_content"
            | "str_replace_editor"
            | "delete"
            | "delete_file"
            | "move"
            | "move_file"
            | "apply_patch" => "Edit".to_string(),
            other => {
                // Check if the title itself indicates a known tool when `kind` is generic (e.g. "other").
                if let Some(t) = title_raw {
                    let tl = t.to_ascii_lowercase();
                    if matches!(
                        tl.as_str(),
                        "run_command" | "execute_command" | "bash" | "pwsh" | "shell"
                    ) {
                        "Bash".to_string()
                    } else if matches!(
                        tl.as_str(),
                        "read" | "read_file" | "read_image" | "view_file" | "view_file_outline"
                    ) {
                        "Read".to_string()
                    } else if matches!(
                        tl.as_str(),
                        "grep" | "glob" | "grep_search" | "find_by_name" | "list_dir"
                    ) {
                        "Grep".to_string()
                    } else if matches!(
                        tl.as_str(),
                        "web_search" | "web_fetch" | "webfetch" | "search_web" | "read_url_content"
                    ) {
                        "WebFetch".to_string()
                    } else if matches!(
                        tl.as_str(),
                        "edit"
                            | "write"
                            | "apply_patch"
                            | "str_replace_editor"
                            | "write_to_file"
                            | "replace_file_content"
                    ) {
                        "Edit".to_string()
                    } else {
                        other.to_string()
                    }
                } else {
                    other.to_string()
                }
            }
        };

    if mapped_name == "Bash" {
        let has_cmd = raw_input.as_object().is_some_and(|obj| {
            ["command", "CommandLine", "cmd", "script", "input"]
                .iter()
                .any(|k| obj.get(*k).is_some_and(|v| !v.is_null()))
        });
        if !has_cmd
            && let Some(title) = title_raw
            && !matches!(
                title.to_ascii_lowercase().as_str(),
                "execute" | "shell" | "bash" | "run_command" | "execute_command" | "terminal"
            )
        {
            if let Some(obj) = raw_input.as_object_mut() {
                obj.insert("command".to_string(), Value::String(title.to_string()));
            } else {
                raw_input = json!({ "command": title });
            }
        }
    }

    (mapped_name, raw_input)
}

async fn handle_acp_side_permission(
    stdin: &mut ChildStdin,
    req_id: &Value,
    params: &Value,
    tool_calls_by_id: &std::collections::HashMap<String, Value>,
    cwd: &Path,
    policy: &Arc<dyn SideReadOnlyPolicy>,
    event_tx: &mpsc::UnboundedSender<SideTurnEvent>,
) {
    let enriched_params = if let Some(call_id) = params
        .pointer("/toolCall/toolCallId")
        .and_then(Value::as_str)
        && let Some(cached) = tool_calls_by_id.get(call_id)
        && let Some(mut merged_tc) = cached.as_object().cloned()
    {
        if let Some(tc_obj) = params.get("toolCall").and_then(Value::as_object) {
            for (k, v) in tc_obj {
                if !v.is_null() {
                    merged_tc.insert(k.clone(), v.clone());
                }
            }
        }
        let mut out = params.as_object().cloned().unwrap_or_default();
        out.insert("toolCall".to_string(), Value::Object(merged_tc));
        Value::Object(out)
    } else {
        params.clone()
    };
    let (mapped_name, raw_input) = map_acp_side_permission_tool(&enriched_params);
    let mapped_name = mapped_name.as_str();

    let options = params
        .get("options")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let allow_id = options
        .iter()
        .find(|o| {
            matches!(
                o.get("kind").and_then(Value::as_str),
                Some("allow_once" | "allow_always")
            )
        })
        .and_then(|o| o.get("optionId").and_then(Value::as_str));
    let reject_id = options
        .iter()
        .find(|o| {
            matches!(
                o.get("kind").and_then(Value::as_str),
                Some("reject_once" | "reject_always")
            )
        })
        .and_then(|o| o.get("optionId").and_then(Value::as_str));

    match policy.check_tool(mapped_name, &raw_input, cwd) {
        Ok(()) if allow_id.is_some() => {
            let resp = json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "outcome": {
                        "outcome": "selected",
                        "optionId": allow_id.unwrap_or("allow_once")
                    }
                }
            })
            .to_string();
            let _ = write_ndjson_line(stdin, &resp).await;
        }
        Ok(()) => {
            let resp = json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": { "outcome": { "outcome": "cancelled" } }
            })
            .to_string();
            let _ = write_ndjson_line(stdin, &resp).await;
        }
        Err(reason) => {
            let outcome = if let Some(rid) = reject_id {
                json!({ "outcome": "selected", "optionId": rid })
            } else {
                json!({ "outcome": "cancelled" })
            };
            let resp = json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": { "outcome": outcome }
            })
            .to_string();
            let _ = write_ndjson_line(stdin, &resp).await;
            let _ = event_tx.send(SideTurnEvent::WriteBlocked(SideQuestionWriteBlockNotice {
                tool_name: mapped_name.to_string(),
                reason,
            }));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn acp_side_permission_maps_run_command_and_title_fallback() {
        let (name, input) = map_acp_side_permission_tool(&json!({
            "toolCall": {
                "kind": "execute",
                "title": "git log -n 5 --oneline",
                "rawInput": {}
            }
        }));
        assert_eq!(name, "Bash");
        assert_eq!(input["command"], "git log -n 5 --oneline");

        let (name2, input2) = map_acp_side_permission_tool(&json!({
            "toolCall": {
                "kind": "other",
                "title": "run_command",
                "rawInput": { "CommandLine": "rg foo src | head -n 10" }
            }
        }));
        assert_eq!(name2, "Bash");
        assert_eq!(input2["CommandLine"], "rg foo src | head -n 10");

        let (name3, _) = map_acp_side_permission_tool(&json!({
            "toolCall": { "kind": "other", "title": "read_file", "rawInput": { "path": "Cargo.toml" } }
        }));
        assert_eq!(name3, "Read");

        let (name4, _) = map_acp_side_permission_tool(&json!({
            "toolCall": { "kind": "write_to_file", "rawInput": { "path": "a.rs" } }
        }));
        assert_eq!(name4, "Edit");
    }

    #[test]
    fn antigravity_side_spawn_args_wire_isolated_gemini_dir_and_strip_internal_env() {
        let mut cfg = crate::side_session::tests::sample_cfg(None);
        cfg.provider = ProviderKind::Antigravity;
        assert_eq!(acp_side_spawn_args(&cfg), vec!["acp", "--stdio"]);

        cfg.env.insert(
            "ORBIT_AGY_GEMINI_DIR".into(),
            "/orbit/account_slots/antigravity/slot_2/.gemini".into(),
        );
        cfg.env.insert(
            "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
            "/orbit/account_slots/antigravity/slot_2/.gemini/antigravity-cli".into(),
        );
        cfg.env
            .insert("AGY_CLI_FORCE_FILE_TOKEN_STORAGE".into(), "1".into());
        assert_eq!(
            acp_side_spawn_args(&cfg),
            vec![
                "acp",
                "--stdio",
                "--gemini-dir",
                "/orbit/account_slots/antigravity/slot_2/.gemini",
                "--app-data-dir",
                "antigravity-cli",
            ]
        );

        let child_env = acp_side_child_env(&cfg);
        assert!(!child_env.contains_key("ORBIT_AGY_GEMINI_DIR"));
        assert_eq!(
            child_env
                .get("AGY_CLI_FORCE_FILE_TOKEN_STORAGE")
                .map(String::as_str),
            Some("1")
        );
        assert_eq!(
            child_env
                .get("ANTIGRAVITY_EXECUTABLE_DATA_DIR")
                .map(String::as_str),
            Some("/orbit/account_slots/antigravity/slot_2/.gemini/antigravity-cli")
        );
    }
}

#[cfg(all(test, unix))]
mod worker_tests {
    use std::os::unix::fs::PermissionsExt;
    use std::time::Duration;

    use super::*;
    use crate::side_session::{WarmSideTurnRequest, spawn_warm_side_session, tests::sample_cfg};

    #[tokio::test]
    async fn acp_side_reopens_after_failed_fork_and_finishes_prompt() {
        let dir = std::env::temp_dir().join(format!("orbit_side_acp_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("create fixture directory");
        let executable = dir.join("mock-acp");
        std::fs::write(
            &executable,
            r#"#!/bin/sh
fork_failed=no
while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{"sessionCapabilities":{"fork":true}}}}'
      ;;
    *'"method":"session/fork"'*'"sessionId":"parent"'*)
      fork_failed=yes
      printf '%s\n' '{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"test fork failure"}}'
      ;;
    *'"method":"session/new"'*)
      [ "$fork_failed" = yes ] || exit 1
      printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"sessionId":"fresh"}}'
      ;;
    *'"method":"session/prompt"'*'"sessionId":"fresh"'*)
      printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fresh","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"fresh response"}}}}' '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
      ;;
  esac
done
"#,
        )
        .expect("write mock ACP worker");
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755))
            .expect("mark fixture executable");

        let mut cfg = sample_cfg(Some("parent"));
        cfg.provider = ProviderKind::Acp;
        cfg.executable = executable;
        cfg.cwd = dir.clone();
        cfg.model = None;
        let handle =
            tokio::time::timeout(Duration::from_secs(5), spawn_warm_side_session(cfg, None))
                .await
                .expect("complete ACP handshake")
                .expect("spawn ACP side worker");
        assert_eq!(
            handle.meta.strategy,
            SideQuestionContextStrategy::ContextSnapshot
        );
        assert!(!handle.meta.cache_eligible);
        let (event_tx, mut events) = mpsc::unbounded_channel();
        let outcome = handle
            .run_turn(
                WarmSideTurnRequest {
                    prompt: "use fresh session".into(),
                    attachment_paths: Vec::new(),
                    model: None,
                    effort: None,
                    timeouts: SideTurnTimeouts::new(
                        Duration::from_secs(5),
                        Duration::from_secs(10),
                    ),
                },
                event_tx,
            )
            .await
            .expect("finish ACP turn after fallback");
        assert_eq!(outcome.full_text, "fresh response");
        assert!(
            matches!(events.try_recv(), Ok(SideTurnEvent::TextDelta(text)) if text == "fresh response")
        );

        handle.shutdown().await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn antigravity_side_worker_passes_gemini_dir_and_reads_isolated_slot_inside_sandbox() {
        let dir =
            std::env::temp_dir().join(format!("orbit_side_agy_slot_{}", uuid::Uuid::new_v4()));
        let ws = dir.join("ws");
        let fake_orbit = dir.join(".orbit");
        let slot_2 = fake_orbit.join("account_slots/antigravity/slot_2");
        let slot_3 = fake_orbit.join("account_slots/antigravity/slot_3");
        let slot_2_gemini = slot_2.join(".gemini");
        let slot_2_app = slot_2_gemini.join("antigravity-cli");
        std::fs::create_dir_all(&ws).expect("create ws");
        std::fs::create_dir_all(slot_2_app.join("log")).expect("create slot_2");
        std::fs::create_dir_all(slot_3.join(".gemini/antigravity-cli")).expect("create slot_3");
        std::fs::write(fake_orbit.join("mcp-token"), b"secret").expect("write secret");
        std::fs::write(slot_2_app.join("antigravity-oauth-token-unified"), b"tok2")
            .expect("write slot_2 token");
        std::fs::write(
            slot_2_app.join("antigravity-oauth-token-unified-session"),
            b"",
        )
        .expect("write slot_2 session flag");
        std::fs::write(
            slot_3.join(".gemini/antigravity-cli/antigravity-oauth-token-unified"),
            b"tok3",
        )
        .expect("write slot_3 token");

        // Keep the mock executable inside `ws` so Linux `bwrap --tmpfs /tmp` does not mask it.
        let executable = ws.join("mock-agy");
        std::fs::write(
            &executable,
            format!(
                r#"#!/bin/sh
gemini_dir=""
app_data_dir=""
while [ $# -gt 0 ]; do
  case "$1" in
    --gemini-dir) gemini_dir="$2"; shift 2 ;;
    --app-data-dir) app_data_dir="$2"; shift 2 ;;
    *) shift ;;
  esac
done
while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"agentCapabilities":{{"sessionCapabilities":{{"fork":true}}}}}}}}'
      ;;
    *'"method":"session/fork"'*)
      if [ -n "${{ORBIT_AGY_GEMINI_DIR:-}}" ]; then
        printf '%s\n' '{{"jsonrpc":"2.0","id":2,"error":{{"code":-32000,"message":"ORBIT_AGY_GEMINI_DIR leaked"}}}}'
      elif [ "$gemini_dir" != "{slot2_gemini}" ] || [ "$app_data_dir" != "antigravity-cli" ]; then
        printf '%s\n' '{{"jsonrpc":"2.0","id":2,"error":{{"code":-32000,"message":"Authentication required"}}}}'
      elif [ "${{AGY_CLI_FORCE_FILE_TOKEN_STORAGE:-}}" != "1" ]; then
        printf '%s\n' '{{"jsonrpc":"2.0","id":2,"error":{{"code":-32000,"message":"missing force file storage env"}}}}'
      elif [ ! -f "$gemini_dir/$app_data_dir/antigravity-oauth-token-unified" ] || [ ! -f "$gemini_dir/$app_data_dir/antigravity-oauth-token-unified-session" ]; then
        printf '%s\n' '{{"jsonrpc":"2.0","id":2,"error":{{"code":-32000,"message":"Authentication required"}}}}'
      elif [ -e "{slot3_tok}" ] || [ -e "{mcp_tok}" ]; then
        printf '%s\n' '{{"jsonrpc":"2.0","id":2,"error":{{"code":-32000,"message":"sandbox leaked sibling secret"}}}}'
      else
        printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"sessionId":"forked-slot2"}}}}'
      fi
      ;;
    *'"method":"session/prompt"'*'"sessionId":"forked-slot2"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"forked-slot2","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"ok from slot_2"}}}}}}}}' '{{"jsonrpc":"2.0","id":3,"result":{{"stopReason":"end_turn"}}}}'
      ;;
  esac
done
"#,
                slot2_gemini = slot_2_gemini.display(),
                slot3_tok = slot_3
                    .join(".gemini/antigravity-cli/antigravity-oauth-token-unified")
                    .display(),
                mcp_tok = fake_orbit.join("mcp-token").display(),
            ),
        )
        .expect("write mock agy");
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755))
            .expect("chmod mock agy");

        let probe = orbit_shim::sandbox::probe_side_sandbox_support_uncached(false, None);
        let mut cfg = sample_cfg(Some("parent-slot2"));
        cfg.provider = ProviderKind::Antigravity;
        cfg.executable = executable;
        cfg.cwd = ws.clone();
        cfg.model = None;
        cfg.env.insert(
            "ORBIT_AGY_GEMINI_DIR".into(),
            slot_2_gemini.to_string_lossy().to_string(),
        );
        cfg.env.insert(
            "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
            slot_2_app.to_string_lossy().to_string(),
        );
        cfg.env
            .insert("AGY_CLI_FORCE_FILE_TOKEN_STORAGE".into(), "1".into());
        if probe.kernel_enforced {
            cfg.side_sandbox = Some(orbit_shim::sandbox::SideSandboxSpec {
                provider: ProviderKind::Antigravity,
                cwd: ws.clone(),
                extra_dirs: Vec::new(),
                orbit_home: fake_orbit.clone(),
                active_account_slot_dir: Some(slot_2.clone()),
                ro_expose_files: Vec::new(),
                allow_network: true,
                extra_denied_read_paths: Vec::new(),
                proxy_url: None,
                bridge_socket: None,
                bridge_exe: None,
            });
            cfg.side_sandbox_tier = probe.tier;
        }

        let handle =
            tokio::time::timeout(Duration::from_secs(5), spawn_warm_side_session(cfg, None))
                .await
                .expect("complete Antigravity side handshake")
                .expect("spawn Antigravity side worker on isolated slot");
        assert_eq!(
            handle.meta.strategy,
            SideQuestionContextStrategy::NativeFork
        );
        let (event_tx, _events) = mpsc::unbounded_channel();
        let outcome = handle
            .run_turn(
                WarmSideTurnRequest {
                    prompt: "hi".into(),
                    attachment_paths: Vec::new(),
                    model: None,
                    effort: None,
                    timeouts: SideTurnTimeouts::new(
                        Duration::from_secs(5),
                        Duration::from_secs(10),
                    ),
                },
                event_tx,
            )
            .await
            .expect("finish Antigravity isolated-slot side turn");
        assert_eq!(outcome.full_text, "ok from slot_2");

        handle.shutdown().await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn antigravity_side_worker_resolves_wire_model_with_effort_before_plan_mode() {
        let dir =
            std::env::temp_dir().join(format!("orbit_side_agy_model_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("create fixture directory");
        let log_file = dir.join("rpc.log");
        let executable = dir.join("mock-agy-model");
        std::fs::write(
            &executable,
            format!(
                r#"#!/bin/sh
while IFS= read -r line; do
  printf '%s\n' "$line" >> "{log_file}"
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"agentCapabilities":{{}}}}}}'
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"sessionId":"s-agy","models":{{"currentModelId":"gemini-4-neon-high","availableModels":[{{"modelId":"gemini-4-neon-high"}},{{"modelId":"gemini-4-neon-xhigh"}}]}},"modes":{{"currentModeId":"default","availableModes":[{{"id":"default"}},{{"id":"plan"}}]}},"configOptions":[{{"id":"model","currentValue":"gemini-4-neon","options":[{{"value":"gemini-4-neon"}}]}},{{"id":"thought_level","currentValue":"high","options":[{{"value":"high"}},{{"value":"xhigh"}}]}}]}}}}'
      ;;
    *'"method":"session/set_model"'*'"modelId":"gemini-4-neon-xhigh"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":3,"result":{{}}}}'
      ;;
    *'"method":"session/set_model"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":3,"error":{{"code":-32602,"message":"Unknown model ID"}}}}'
      ;;
    *'"method":"session/set_mode"'*'"modeId":"plan"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":4,"result":{{}}}}'
      ;;
    *'"method":"session/prompt"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"s-agy","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"wired xhigh ok"}}}}}}}}' '{{"jsonrpc":"2.0","id":5,"result":{{"stopReason":"end_turn"}}}}'
      ;;
  esac
done
"#,
                log_file = log_file.display()
            ),
        )
        .expect("write mock agy model fixture");
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755))
            .expect("chmod fixture");

        let mut cfg = sample_cfg(None);
        cfg.provider = ProviderKind::Antigravity;
        cfg.executable = executable;
        cfg.cwd = dir.clone();
        cfg.model = Some("gemini-4-neon".into());
        cfg.effort = Some(ReasoningEffort::Xhigh);

        let handle =
            tokio::time::timeout(Duration::from_secs(5), spawn_warm_side_session(cfg, None))
                .await
                .expect("complete Antigravity side handshake")
                .expect("spawn Antigravity side worker");
        assert_eq!(
            handle.meta.effective_model.as_deref(),
            Some("gemini-4-neon")
        );

        let (event_tx, _events) = mpsc::unbounded_channel();
        let outcome = handle
            .run_turn(
                WarmSideTurnRequest {
                    prompt: "check wire model".into(),
                    attachment_paths: Vec::new(),
                    model: None,
                    effort: None,
                    timeouts: SideTurnTimeouts::new(
                        Duration::from_secs(5),
                        Duration::from_secs(10),
                    ),
                },
                event_tx,
            )
            .await
            .expect("finish Antigravity side turn");
        assert_eq!(outcome.full_text, "wired xhigh ok");

        let log = std::fs::read_to_string(&log_file).expect("read rpc log");
        let set_model_pos = log
            .find(r#""modelId":"gemini-4-neon-xhigh""#)
            .expect("expected resolved wire modelId gemini-4-neon-xhigh");
        let set_mode_pos = log
            .find(r#""modeId":"plan""#)
            .expect("expected session/set_mode plan");
        assert!(
            set_model_pos < set_mode_pos,
            "session/set_model must be sent before session/set_mode(plan)"
        );

        handle.shutdown().await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn dsh_side_worker_enriches_minimal_permission_requests_and_uses_set_config_option() {
        let dir = std::env::temp_dir().join(format!("orbit_side_dsh_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let executable = dir.join("mock-dsh-side.py");
        std::fs::write(
            &executable,
            r#"#!/usr/bin/env python3
import json, sys

MODEL = '["deepseek-spark","DeepSeek-V4.1-Flash-1214"]'
config_opts = [
    {
        "id": "model",
        "category": "model",
        "type": "select",
        "currentValue": MODEL,
        "options": [{"group": "deepseek-spark", "name": "Spark", "options": [{"value": MODEL, "name": "DSH Local"}]}]
    },
    {
        "id": "reasoning_effort",
        "category": "thought_level",
        "type": "select",
        "currentValue": "high",
        "options": [{"value": "low", "name": "Low"}, {"value": "high", "name": "High"}]
    }
]

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    rid = msg.get("id")
    method = msg.get("method")
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentCapabilities": {"sessionCapabilities": {"resume": {}}}}})
    elif method == "session/new":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": "dsh-side-1", "configOptions": config_opts}})
    elif method == "session/set_config_option":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"configOptions": config_opts}})
    elif method == "session/prompt":
        # 1) Emit DSH-style read tool_call then minimal toolCallId permission request (must be ALLOWED)
        emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "dsh-side-1", "update": {"sessionUpdate": "tool_call", "toolCallId": "tc_read", "title": "read", "kind": "other", "status": "in_progress", "rawInput": {"path": "README.md"}}}})
        emit({"jsonrpc": "2.0", "id": 9001, "method": "session/request_permission", "params": {"sessionId": "dsh-side-1", "toolCall": {"toolCallId": "tc_read"}, "options": [{"optionId": "allow-once", "kind": "allow_once"}, {"optionId": "reject-once", "kind": "reject_once"}]}})
        r1 = json.loads(sys.stdin.readline())
        read_ok = r1["result"]["outcome"].get("optionId") == "allow-once"
        # 2) Emit DSH-style edit tool_call then minimal toolCallId permission request (must be BLOCKED)
        emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "dsh-side-1", "update": {"sessionUpdate": "tool_call", "toolCallId": "tc_edit", "title": "edit", "kind": "other", "status": "in_progress", "rawInput": {"path": "README.md"}}}})
        emit({"jsonrpc": "2.0", "id": 9002, "method": "session/request_permission", "params": {"sessionId": "dsh-side-1", "toolCall": {"toolCallId": "tc_edit"}, "options": [{"optionId": "allow-once", "kind": "allow_once"}, {"optionId": "reject-once", "kind": "reject_once"}]}})
        r2 = json.loads(sys.stdin.readline())
        edit_blocked = r2["result"]["outcome"].get("optionId") == "reject-once"
        emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "dsh-side-1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"read={read_ok},edit_blocked={edit_blocked}"}}}})
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
        )
        .expect("write mock dsh side");
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755))
            .expect("chmod");

        let mut cfg = sample_cfg(None);
        cfg.provider = ProviderKind::Dsh;
        cfg.executable = executable;
        cfg.cwd = dir.clone();
        cfg.model = Some("DeepSeek-V4.1-Flash-1214".into());
        cfg.effort = Some(orbit_protocol::ReasoningEffort::Low);

        let handle =
            tokio::time::timeout(Duration::from_secs(5), spawn_warm_side_session(cfg, None))
                .await
                .expect("dsh side boot")
                .expect("spawn dsh side");
        let (event_tx, mut events) = mpsc::unbounded_channel();
        let outcome = handle
            .run_turn(
                WarmSideTurnRequest {
                    prompt: "check read and edit".into(),
                    attachment_paths: Vec::new(),
                    model: None,
                    effort: None,
                    timeouts: SideTurnTimeouts::new(
                        Duration::from_secs(5),
                        Duration::from_secs(10),
                    ),
                },
                event_tx,
            )
            .await
            .expect("finish dsh side turn");
        assert_eq!(outcome.full_text, "read=True,edit_blocked=True");
        let mut saw_write_blocked = false;
        while let Ok(ev) = events.try_recv() {
            if matches!(ev, SideTurnEvent::WriteBlocked(ref w) if w.tool_name == "Edit") {
                saw_write_blocked = true;
            }
        }
        assert!(saw_write_blocked, "expected WriteBlocked(Edit) event");

        handle.shutdown().await;
        let _ = std::fs::remove_dir_all(&dir);
    }
}
