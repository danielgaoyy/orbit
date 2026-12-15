//! Claude stream-json worker for warm side sessions.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};

use base64::Engine as _;
use orbit_protocol::{
    ProviderKind, SideQuestionContextStrategy, SideQuestionStepRecord, SideQuestionStepStatus,
    SideQuestionUsage, SideQuestionWriteBlockNotice,
};
use serde_json::{Value, json};
use tokio::io::BufReader;
use tokio::process::ChildStdin;
use tokio::sync::{Notify, mpsc};
use tracing::warn;
use uuid::Uuid;

use super::clock::SideTurnClock;
use super::process::{
    SideStdoutLineAction, SpawnedSideChild, build_wrapped_side_command, parse_side_stdout_next,
    write_ndjson_line,
};
use super::{
    HANDSHAKE_TIMEOUT, MAX_INLINE_IMAGE_BYTES, SideReadOnlyPolicy, SideTurnEvent, SideTurnOutcome,
    SideTurnTimeouts, WarmSideLaunchConfig, WarmSideMetadata, WarmSideSessionHandle, WorkerCommand,
    classify_side_step, detect_image_mime, effort_cli_slug, fallback_side_strategy,
};
use crate::side_question::validate_cli_model_name;

fn build_claude_content_blocks(prompt: &str, attachment_paths: &[PathBuf]) -> Vec<Value> {
    let mut blocks = Vec::new();
    let mut non_image_refs = Vec::new();
    for path in attachment_paths {
        if let Some(mime) = detect_image_mime(path)
            && let Ok(meta) = std::fs::metadata(path)
            && meta.len() as usize <= MAX_INLINE_IMAGE_BYTES
            && let Ok(bytes) = std::fs::read(path)
        {
            let b64 = base64::engine::general_purpose::STANDARD.encode(bytes);
            blocks.push(json!({
                "type": "image",
                "source": {
                    "type": "base64",
                    "media_type": mime,
                    "data": b64
                }
            }));
        } else {
            non_image_refs.push(path.to_string_lossy().to_string());
        }
    }
    let mut text = prompt.to_string();
    if !non_image_refs.is_empty() {
        text.push_str("\n\n<ATTACHED_FILES>\n");
        for p in non_image_refs {
            text.push_str("- ");
            text.push_str(&p);
            text.push('\n');
        }
        text.push_str("</ATTACHED_FILES>");
    }
    blocks.push(json!({
        "type": "text",
        "text": text
    }));
    blocks
}

/// Build CLI args for a warm Claude `/btw` side worker.
///
/// Intentionally keeps the parent's tool definitions, `--mcp-config`, `--model`, `--add-dir`,
/// and system prompt untouched (no `--tools ""`, no `--append-system-prompt`) so Anthropic's
/// Prompt Cache prefix `[Tools + System + Messages 1..N]` hits directly on Turn 1.
pub fn build_claude_side_worker_args(
    cfg: &WarmSideLaunchConfig,
    use_native_fork: bool,
) -> Result<Vec<String>, String> {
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
        "default".to_string(),
        "--no-session-persistence".to_string(),
    ];

    if use_native_fork
        && let Some(ref sid) = cfg
            .fork_from_session_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
    {
        args.push(format!("--resume={sid}"));
        args.push("--fork-session".to_string());
    }

    if let Some(ref m) = cfg.model
        && !m.trim().is_empty()
    {
        let validated = validate_cli_model_name(m)?;
        args.push("--model".to_string());
        args.push(validated);
    }

    if let Some(effort) = cfg.effort {
        args.push("--effort".to_string());
        args.push(effort_cli_slug(effort).to_string());
    }

    for extra in &cfg.extra_dirs {
        args.push("--add-dir".to_string());
        args.push(extra.to_string_lossy().to_string());
    }

    if let Some(ref mcp_path) = cfg.claude_mcp_config_path {
        args.push("--mcp-config".to_string());
        args.push(mcp_path.to_string_lossy().to_string());
    }

    Ok(args)
}

/// Build an error `control_response` for non-`can_use_tool` Claude `control_request` subtypes
/// so Claude Code CLI never blocks waiting for an unanswered control RPC.
pub fn build_claude_side_unsupported_control_response(req_id: &str, subtype: &str) -> Value {
    json!({
        "type": "control_response",
        "response": {
            "subtype": "error",
            "request_id": req_id,
            "error": format!("Control request `{subtype}` is not supported in /btw side session")
        }
    })
}

fn build_claude_side_worker_args_with_mcp(
    cfg: &WarmSideLaunchConfig,
    use_native_fork: bool,
    mcp_path_override: Option<&Path>,
) -> Result<Vec<String>, String> {
    let mut args = build_claude_side_worker_args(cfg, use_native_fork)?;
    if let Some(override_path) = mcp_path_override
        && let Some(pos) = args.iter().position(|a| a == "--mcp-config")
        && pos + 1 < args.len()
    {
        args[pos + 1] = override_path.to_string_lossy().to_string();
    }
    Ok(args)
}

struct SpawnedClaudeProcess {
    proc: SpawnedSideChild,
    session_id: String,
    model_id: Option<String>,
    sandbox_guard: Option<orbit_shim::sandbox::SideSandboxGuard>,
}

async fn boot_claude_side_process(
    cfg: &WarmSideLaunchConfig,
    use_native_fork: bool,
) -> Result<SpawnedClaudeProcess, String> {
    let target_tier = cfg.side_sandbox.as_ref().map(|_| cfg.side_sandbox_tier);
    let mcp_override: Option<PathBuf> = if cfg!(target_os = "linux")
        && target_tier.is_some_and(|t| t.is_kernel_enforced())
        && let Some(ref host_mcp) = cfg.claude_mcp_config_path
        && let Some(ref spec) = cfg.side_sandbox
    {
        spec.ro_expose_files
            .iter()
            .find(|(h, _)| h == host_mcp)
            .map(|(_, guest)| guest.clone())
    } else {
        None
    };

    let args =
        build_claude_side_worker_args_with_mcp(cfg, use_native_fork, mcp_override.as_deref())?;
    let (cmd, sandbox_guard) = build_wrapped_side_command(
        &cfg.executable,
        &args,
        &cfg.cwd,
        &cfg.env,
        cfg.side_sandbox.as_ref(),
        target_tier,
    )?;
    let mut proc = SpawnedSideChild::spawn(cmd, "Claude")?;

    let init_req = json!({
        "request_id": "side_init_1",
        "type": "control_request",
        "request": { "subtype": "initialize" }
    })
    .to_string();
    write_ndjson_line(&mut proc.stdin, &init_req).await?;

    let mut session_id = String::new();
    let mut model_id = cfg.model.clone();
    let boot_res = tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
        while let Some(line) = proc
            .stdout_lines
            .next_line()
            .await
            .map_err(|e| format!("Claude side init read failed: {e}"))?
        {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let Ok(v) = serde_json::from_str::<Value>(trimmed) else {
                continue;
            };
            let kind = v.get("type").and_then(Value::as_str).unwrap_or("");
            if kind == "system" && v.get("subtype").and_then(Value::as_str) == Some("init") {
                if let Some(sid) = v.get("session_id").and_then(Value::as_str) {
                    session_id = sid.to_string();
                }
                if let Some(m) = v.get("model").and_then(Value::as_str)
                    && !m.trim().is_empty()
                {
                    model_id = Some(m.to_string());
                }
                return Ok::<(), String>(());
            }
            if kind == "control_response"
                && v.pointer("/response/request_id").and_then(Value::as_str) == Some("side_init_1")
            {
                if v.pointer("/response/subtype").and_then(Value::as_str) == Some("error") {
                    let msg = v
                        .pointer("/response/error")
                        .and_then(Value::as_str)
                        .unwrap_or("Claude initialize failed");
                    return Err(msg.to_string());
                }
                if let Some(sid) = v
                    .pointer("/response/response/session_id")
                    .and_then(Value::as_str)
                {
                    session_id = sid.to_string();
                }
                return Ok(());
            }
        }
        Err("Claude side worker exited before init completed".to_string())
    })
    .await;

    match boot_res {
        Ok(Ok(())) => {
            if use_native_fork
                && let Some(ref parent_sid) = cfg.fork_from_session_id
                && (session_id.trim().is_empty() || session_id == *parent_sid)
            {
                let _ =
                    orbit_shim::process::terminate_child_process_group(&mut proc.child, None).await;
                let reason = if session_id.trim().is_empty() {
                    "Claude --fork-session did not emit a forked session_id; falling back"
                } else {
                    "Claude --fork-session returned parent session_id; aborted to protect parent"
                };
                return Err(reason.to_string());
            }
            Ok(SpawnedClaudeProcess {
                proc,
                session_id,
                model_id,
                sandbox_guard,
            })
        }
        other => {
            let _ = orbit_shim::process::terminate_child_process_group(&mut proc.child, None).await;
            let err_out = proc.stderr_task.await.unwrap_or_default();
            let base = match other {
                Ok(Err(e)) => e,
                Err(_) => "Claude side worker handshake timed out".to_string(),
                Ok(Ok(())) => unreachable!(),
            };
            if err_out.is_empty() {
                Err(base)
            } else {
                Err(format!("{base}: {err_out}"))
            }
        }
    }
}

pub(super) async fn spawn_claude_warm_side_session(
    cfg: WarmSideLaunchConfig,
) -> Result<WarmSideSessionHandle, String> {
    let want_fork = cfg
        .fork_from_session_id
        .as_deref()
        .is_some_and(|s| !s.trim().is_empty());

    let forked = if want_fork {
        match boot_claude_side_process(&cfg, true).await {
            Ok(p) => Some(p),
            Err(err) => {
                warn!(
                    error = %err,
                    "Claude native /btw fork unavailable; falling back to warm context snapshot"
                );
                None
            }
        }
    } else {
        None
    };
    let (spawned, strategy, cache_eligible) = match forked {
        Some(p) => (p, SideQuestionContextStrategy::NativeFork, true),
        None => (
            boot_claude_side_process(&cfg, false).await?,
            fallback_side_strategy(cfg.has_parent_agent),
            false,
        ),
    };

    let meta = WarmSideMetadata {
        strategy,
        cache_eligible,
        effective_provider: ProviderKind::ClaudeCode,
        effective_acp_agent_id: None,
        effective_model: spawned.model_id.clone().or_else(|| cfg.model.clone()),
    };

    let (cmd_tx, mut cmd_rx) = mpsc::channel::<WorkerCommand>(4);
    let cancel_notify = Arc::new(Notify::new());
    let alive = Arc::new(AtomicBool::new(true));
    let live_pgid = Arc::new(AtomicU32::new(
        spawned.proc.pgid.filter(|&p| p > 1).unwrap_or(0),
    ));
    let live_pgid_bg = Arc::clone(&live_pgid);
    let cancel_bg = Arc::clone(&cancel_notify);
    let alive_bg = Arc::clone(&alive);
    let cwd_bg = cfg.cwd.clone();
    let policy_bg = Arc::clone(&cfg.read_only_policy);
    let mut proc = spawned.proc;
    let mut session_id = spawned.session_id;
    let sandbox_guard = spawned.sandbox_guard;

    tokio::spawn(async move {
        let mut ctrl_seq = 1u64;
        while let Some(cmd) = cmd_rx.recv().await {
            match cmd {
                WorkerCommand::Shutdown => break,
                WorkerCommand::RunTurn {
                    req,
                    event_tx,
                    reply_tx,
                } => {
                    let blocks = build_claude_content_blocks(&req.prompt, &req.attachment_paths);
                    let mut user_obj = serde_json::Map::new();
                    user_obj.insert("type".into(), Value::String("user".into()));
                    if !session_id.is_empty() {
                        user_obj.insert("session_id".into(), Value::String(session_id.clone()));
                    }
                    user_obj.insert("parent_tool_use_id".into(), Value::Null);
                    user_obj.insert("uuid".into(), Value::String(Uuid::new_v4().to_string()));
                    user_obj.insert(
                        "message".into(),
                        json!({ "role": "user", "content": blocks }),
                    );
                    let frame = Value::Object(user_obj).to_string();
                    if let Err(err) = write_ndjson_line(&mut proc.stdin, &frame).await {
                        alive_bg.store(false, Ordering::Release);
                        let _ = reply_tx.send(Err(err));
                        break;
                    }

                    let outcome = run_claude_single_turn(
                        &mut proc.stdin,
                        &mut proc.stdout_lines,
                        &mut session_id,
                        &mut ctrl_seq,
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
        proc.teardown(&alive_bg, &live_pgid_bg, sandbox_guard).await;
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

fn record_claude_tool(
    block: &Value,
    streaming_start: bool,
    active_steps: &mut HashMap<String, SideQuestionStepRecord>,
    event_tx: &mpsc::UnboundedSender<SideTurnEvent>,
) {
    let step_id = block.get("id").and_then(Value::as_str).unwrap_or("tool");
    let name = block.get("name").and_then(Value::as_str).unwrap_or("Tool");
    let input = block.get("input").unwrap_or(&Value::Null);
    let step = classify_side_step(
        name,
        input,
        step_id.to_owned(),
        SideQuestionStepStatus::Running,
    );
    // Claude needs the original record when a later result or denial contains only the ID.
    let previous = active_steps.insert(step_id.to_owned(), step.clone());
    let event = if streaming_start || previous.is_none() {
        SideTurnEvent::StepStarted(step)
    } else {
        SideTurnEvent::StepUpdated(step)
    };
    let _ = event_tx.send(event);
}

async fn send_claude_interrupt(stdin: &mut ChildStdin, ctrl_seq: &mut u64) {
    *ctrl_seq = ctrl_seq.saturating_add(1);
    let interrupt_req = json!({
        "request_id": format!("side_int_{ctrl_seq}"),
        "type": "control_request",
        "request": { "subtype": "interrupt", "cancel_queued": false }
    })
    .to_string();
    let _ = write_ndjson_line(stdin, &interrupt_req).await;
}

#[allow(clippy::too_many_arguments)]
async fn run_claude_single_turn(
    stdin: &mut ChildStdin,
    stdout_lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    session_id: &mut String,
    ctrl_seq: &mut u64,
    cwd: &Path,
    policy: &Arc<dyn SideReadOnlyPolicy>,
    cancel_notify: &Arc<Notify>,
    event_tx: &mpsc::UnboundedSender<SideTurnEvent>,
    timeouts: SideTurnTimeouts,
) -> Result<SideTurnOutcome, String> {
    let mut accumulated = String::new();
    let mut streamed_any = false;
    let mut fallback_final: Option<String> = None;
    let mut usage: Option<SideQuestionUsage> = None;
    let mut active_steps: HashMap<String, SideQuestionStepRecord> = HashMap::new();
    let mut clock = SideTurnClock::start(timeouts);

    loop {
        let (dl, deadline_reason) = clock.next_deadline();
        let sleep_fut = tokio::time::sleep_until(dl);
        tokio::pin!(sleep_fut);

        tokio::select! {
            biased;
            _ = cancel_notify.notified(), if !clock.cancel_requested() => {
                send_claude_interrupt(stdin, ctrl_seq).await;
                clock.start_cancel_grace();
            }
            _ = &mut sleep_fut => {
                if clock.cancel_requested() {
                    return Ok(SideTurnOutcome { full_text: accumulated, cancelled: true, usage });
                }
                send_claude_interrupt(stdin, ctrl_seq).await;
                return Err(clock.format_timeout_error("Side question", deadline_reason, active_steps.len()));
            }
            next = stdout_lines.next_line() => {
                let v = match parse_side_stdout_next(next, clock.cancel_requested(), &accumulated, usage.clone(), "Claude") {
                    SideStdoutLineAction::Json(v) => v,
                    SideStdoutLineAction::Skip => continue,
                    SideStdoutLineAction::Finish(res) => return res,
                };
                if let Some(sid) = v.get("session_id").and_then(Value::as_str)
                    && !sid.trim().is_empty()
                    && session_id.is_empty()
                {
                    *session_id = sid.to_string();
                }

                let kind = v.get("type").and_then(Value::as_str).unwrap_or("");
                match kind {
                    "stream_event" => {
                        if let Some(ev) = v.get("event") {
                            let ev_type = ev.get("type").and_then(Value::as_str).unwrap_or("");
                            if ev_type != "ping" {
                                clock.note_activity();
                            }
                            if ev_type == "content_block_delta"
                                && let Some(delta) = ev.get("delta")
                            {
                                let d_type =
                                    delta.get("type").and_then(Value::as_str).unwrap_or("");
                                if d_type == "text_delta"
                                    && let Some(text) = delta.get("text").and_then(Value::as_str)
                                    && !text.is_empty()
                                {
                                    streamed_any = true;
                                    accumulated.push_str(text);
                                    let _ = event_tx
                                        .send(SideTurnEvent::TextDelta(text.to_string()));
                                } else if d_type == "thinking_delta"
                                    && let Some(thinking) =
                                        delta.get("thinking").and_then(Value::as_str)
                                    && !thinking.is_empty()
                                {
                                    let _ = event_tx
                                        .send(SideTurnEvent::ThinkingDelta(thinking.to_string()));
                                }
                            } else if ev_type == "content_block_start"
                                && let Some(block) = ev.get("content_block")
                                && block.get("type").and_then(Value::as_str) == Some("tool_use")
                            {
                                record_claude_tool(block, true, &mut active_steps, event_tx);
                            }
                        }
                    }
                    "assistant" => {
                        clock.note_activity();
                        if let Some(blocks) = v
                            .pointer("/message/content")
                            .and_then(Value::as_array)
                        {
                            let mut combined = String::new();
                            for block in blocks {
                                let btype = block.get("type").and_then(Value::as_str).unwrap_or("");
                                if btype == "text"
                                    && let Some(t) = block.get("text").and_then(Value::as_str)
                                {
                                    combined.push_str(t);
                                } else if btype == "tool_use" {
                                    record_claude_tool(block, false, &mut active_steps, event_tx);
                                }
                            }
                            if !combined.is_empty() {
                                fallback_final = Some(combined);
                            }
                        }
                    }
                    "user" => {
                        clock.note_activity();
                        if let Some(blocks) = v
                            .pointer("/message/content")
                            .and_then(Value::as_array)
                        {
                            for block in blocks {
                                if block.get("type").and_then(Value::as_str) == Some("tool_result")
                                    && let Some(tid) =
                                        block.get("tool_use_id").and_then(Value::as_str)
                                    && let Some(step) = active_steps.get_mut(tid)
                                    && step.status != SideQuestionStepStatus::Blocked
                                {
                                    let is_err = block
                                        .get("is_error")
                                        .and_then(Value::as_bool)
                                        .unwrap_or(false);
                                    step.status = if is_err {
                                        SideQuestionStepStatus::Failed
                                    } else {
                                        SideQuestionStepStatus::Completed
                                    };
                                    let _ = event_tx.send(SideTurnEvent::StepUpdated(step.clone()));
                                }
                            }
                        }
                    }
                    "system" => {
                        let subtype = v.get("subtype").and_then(Value::as_str).unwrap_or("");
                        if matches!(
                            subtype,
                            "task_started"
                                | "task_progress"
                                | "task_notification"
                                | "api_retry"
                                | "compact_boundary"
                                | "status"
                        ) {
                            clock.note_activity();
                        }
                    }
                    "control_request" => {
                        clock.note_activity();
                        let req_id = v.get("request_id").and_then(Value::as_str).unwrap_or("");
                        let subtype = v
                            .pointer("/request/subtype")
                            .and_then(Value::as_str)
                            .unwrap_or("");
                        if !req_id.is_empty() && subtype == "can_use_tool" {
                            let tool_name = v
                                .pointer("/request/tool_name")
                                .and_then(Value::as_str)
                                .unwrap_or("Tool");
                            let tool_use_id = v
                                .pointer("/request/tool_use_id")
                                .and_then(Value::as_str)
                                .unwrap_or("");
                            let input = v
                                .pointer("/request/input")
                                .cloned()
                                .unwrap_or_else(|| json!({}));

                            match policy.check_tool(tool_name, &input, cwd) {
                                Ok(()) => {
                                    let allow = json!({
                                        "type": "control_response",
                                        "response": {
                                            "subtype": "success",
                                            "request_id": req_id,
                                            "response": {
                                                "behavior": "allow",
                                                "updatedInput": input,
                                                "updatedPermissions": json!([]),
                                                "toolUseID": tool_use_id,
                                                "decisionClassification": "user_temporary"
                                            }
                                        }
                                    })
                                    .to_string();
                                    let _ = write_ndjson_line(stdin, &allow).await;
                                }
                                Err(reason) => {
                                    let deny = json!({
                                        "type": "control_response",
                                        "response": {
                                            "subtype": "success",
                                            "request_id": req_id,
                                            "response": {
                                                "behavior": "deny",
                                                "message": reason,
                                                "toolUseID": tool_use_id
                                            }
                                        }
                                    })
                                    .to_string();
                                    let _ = write_ndjson_line(stdin, &deny).await;
                                    let _ = event_tx.send(SideTurnEvent::WriteBlocked(
                                        SideQuestionWriteBlockNotice {
                                            tool_name: tool_name.to_string(),
                                            reason: reason.clone(),
                                        },
                                    ));
                                    if !tool_use_id.is_empty()
                                        && let Some(step) = active_steps.get_mut(tool_use_id)
                                    {
                                        step.status = SideQuestionStepStatus::Blocked;
                                        step.detail = Some(reason);
                                        let _ =
                                            event_tx.send(SideTurnEvent::StepUpdated(step.clone()));
                                    }
                                }
                            }
                        } else if !req_id.is_empty() {
                            let err_resp =
                                build_claude_side_unsupported_control_response(req_id, subtype)
                                    .to_string();
                            let _ = write_ndjson_line(stdin, &err_resp).await;
                        }
                    }
                    "result" => {
                        usage = parse_claude_usage(&v);
                        if v.get("is_error").and_then(Value::as_bool) == Some(true) && !clock.cancel_requested() {
                            let msg = v
                                .get("result")
                                .and_then(Value::as_str)
                                .unwrap_or("Claude side question returned an error")
                                .to_string();
                            return Err(msg);
                        }
                        if !streamed_any {
                            let final_text = v
                                .get("result")
                                .and_then(Value::as_str)
                                .filter(|s| !s.is_empty())
                                .map(ToOwned::to_owned)
                                .or(fallback_final);
                            if let Some(txt) = final_text {
                                accumulated = txt.clone();
                                let _ = event_tx.send(SideTurnEvent::TextDelta(txt));
                            }
                        }
                        return Ok(SideTurnOutcome {
                            full_text: accumulated,
                            cancelled: clock.cancel_requested(),
                            usage,
                        });
                    }
                    _ => {}
                }
            }
        }
    }
}

fn parse_claude_usage(v: &Value) -> Option<SideQuestionUsage> {
    let u = v.get("usage")?;
    let parsed = SideQuestionUsage {
        input_tokens: u.get("input_tokens").and_then(Value::as_u64),
        output_tokens: u.get("output_tokens").and_then(Value::as_u64),
        cache_read_tokens: u.get("cache_read_input_tokens").and_then(Value::as_u64),
        cache_creation_tokens: u.get("cache_creation_input_tokens").and_then(Value::as_u64),
    };
    if parsed.input_tokens.is_some()
        || parsed.output_tokens.is_some()
        || parsed.cache_read_tokens.is_some()
        || parsed.cache_creation_tokens.is_some()
    {
        Some(parsed)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    #[cfg(unix)]
    use super::super::spawn_warm_side_session;
    use super::super::tests::sample_cfg;
    use super::*;
    #[cfg(unix)]
    use {super::super::WarmSideTurnRequest, std::time::Duration};

    #[test]
    fn claude_tool_summary_updates_streamed_step_but_starts_unseen_step() {
        let (tx, mut rx) = mpsc::unbounded_channel();
        let mut active = HashMap::new();
        let mut tool = json!({"id": "s1", "name": "Read"});
        record_claude_tool(&tool, true, &mut active, &tx);
        assert!(
            matches!(rx.try_recv(), Ok(SideTurnEvent::StepStarted(step)) if step.step_id == "s1")
        );
        tool["input"] = json!({"path": "lib.rs"});
        record_claude_tool(&tool, false, &mut active, &tx);
        assert!(
            matches!(rx.try_recv(), Ok(SideTurnEvent::StepUpdated(step)) if step.path.as_deref() == Some("lib.rs") && active.get("s1") == Some(&step))
        );
        tool["id"] = json!("s2");
        record_claude_tool(&tool, false, &mut active, &tx);
        assert!(
            matches!(rx.try_recv(), Ok(SideTurnEvent::StepStarted(step)) if step.step_id == "s2")
        );
        assert_eq!(active.len(), 2);
    }

    #[test]
    fn claude_side_args_preserve_prompt_cache_prefix_and_no_session_persistence() {
        let cfg = sample_cfg(Some("sess_parent_123"));
        let args = build_claude_side_worker_args(&cfg, true).expect("build args");
        assert!(args.contains(&"--resume=sess_parent_123".to_string()));
        assert!(args.contains(&"--fork-session".to_string()));
        assert!(args.contains(&"--no-session-persistence".to_string()));
        assert!(args.contains(&"--permission-prompt-tool".to_string()));
        assert!(args.contains(&"--mcp-config".to_string()));
        assert!(
            !args.contains(&"--tools".to_string()),
            "Must NOT pass --tools \"\" which invalidates Anthropic Prompt Cache tool prefix"
        );
        assert!(
            !args.contains(&"--append-system-prompt".to_string()),
            "Must NOT mutate system prompt which invalidates Anthropic Prompt Cache prefix"
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn claude_side_unsupported_control_request_and_active_progress_do_not_timeout() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!(
            "orbit_side_claude_progress_{}",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let log_path = dir.join("stdin.log");
        let script_path = dir.join("mock_claude_side.sh");
        let script = format!(
            concat!(
                "#!/bin/sh\n",
                "log=\"{}\"\n",
                "while IFS= read -r line; do\n",
                "  printf '%s\\n' \"$line\" >> \"$log\"\n",
                "  case \"$line\" in\n",
                "    *'\"side_init_1\"'*)\n",
                "      echo '{{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess_fork_99\",\"model\":\"claude-opus-4-6\"}}'\n",
                "      break\n",
                "      ;;\n",
                "  esac\n",
                "done\n",
                "while IFS= read -r line; do\n",
                "  printf '%s\\n' \"$line\" >> \"$log\"\n",
                "  case \"$line\" in\n",
                "    *'\"type\":\"user\"'*)\n",
                "      echo '{{\"type\":\"control_request\",\"request_id\":\"hook_req_1\",\"request\":{{\"subtype\":\"hook_callback\",\"callback_id\":\"cb_1\"}}}}'\n",
                "      while IFS= read -r reply; do\n",
                "        printf '%s\\n' \"$reply\" >> \"$log\"\n",
                "        case \"$reply\" in\n",
                "          *'\"hook_req_1\"'*) break ;;\n",
                "        esac\n",
                "      done\n",
                "      sleep 0.12\n",
                "      echo '{{\"type\":\"stream_event\",\"event\":{{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"Read\",\"input\":{{\"file_path\":\"src/lib.rs\"}}}}}}}}'\n",
                "      sleep 0.12\n",
                "      echo '{{\"type\":\"user\",\"message\":{{\"role\":\"user\",\"content\":[{{\"type\":\"tool_result\",\"tool_use_id\":\"tu_1\",\"is_error\":false}}]}}}}'\n",
                "      sleep 0.12\n",
                "      echo '{{\"type\":\"stream_event\",\"event\":{{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"text_delta\",\"text\":\"Done after multi-step check\"}}}}}}'\n",
                "      echo '{{\"type\":\"result\",\"is_error\":false,\"result\":\"Done after multi-step check\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":5}}}}'\n",
                "      ;;\n",
                "  esac\n",
                "done\n",
            ),
            log_path.display()
        );
        std::fs::write(&script_path, script).expect("write mock");
        std::fs::set_permissions(&script_path, std::fs::Permissions::from_mode(0o755))
            .expect("chmod");

        let mut cfg = sample_cfg(Some("sess_parent_1"));
        cfg.executable = script_path;
        cfg.cwd = dir.clone();
        cfg.extra_dirs = Vec::new();
        cfg.claude_mcp_config_path = None;

        let handle = spawn_warm_side_session(cfg, None)
            .await
            .expect("spawn mock claude side");
        let (ev_tx, _ev_rx) = mpsc::unbounded_channel();
        let res = handle
            .run_turn(
                WarmSideTurnRequest {
                    prompt: "check progress".into(),
                    attachment_paths: Vec::new(),
                    model: None,
                    effort: None,
                    timeouts: SideTurnTimeouts::new(
                        Duration::from_millis(240),
                        Duration::from_secs(5),
                    ),
                },
                ev_tx,
            )
            .await
            .expect("active multi-step turn must succeed across idle boundaries");

        assert_eq!(res.full_text, "Done after multi-step check");
        assert!(handle.is_alive());
        let logged = std::fs::read_to_string(&log_path).expect("read log");
        assert!(logged.contains("\"request_id\":\"hook_req_1\""));
        assert!(logged.contains("\"subtype\":\"error\""));

        handle.shutdown().await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn claude_side_idle_stall_interrupts_and_marks_handle_dead_before_returning_err() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!(
            "orbit_side_claude_stall_{}",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let log_path = dir.join("stdin.log");
        let script_path = dir.join("mock_claude_stall.sh");
        let script = format!(
            concat!(
                "#!/bin/sh\n",
                "log=\"{}\"\n",
                "while IFS= read -r line; do\n",
                "  printf '%s\\n' \"$line\" >> \"$log\"\n",
                "  case \"$line\" in\n",
                "    *'\"side_init_1\"'*)\n",
                "      echo '{{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess_fork_stall\",\"model\":\"claude-opus-4-6\"}}'\n",
                "      break\n",
                "      ;;\n",
                "  esac\n",
                "done\n",
                "while IFS= read -r line; do\n",
                "  printf '%s\\n' \"$line\" >> \"$log\"\n",
                "  case \"$line\" in\n",
                "    *'\"type\":\"user\"'*)\n",
                "      echo '{{\"type\":\"stream_event\",\"event\":{{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_stall\",\"name\":\"Read\",\"input\":{{\"file_path\":\"src/lib.rs\"}}}}}}}}'\n",
                "      ;;\n",
                "  esac\n",
                "done\n",
            ),
            log_path.display()
        );
        std::fs::write(&script_path, script).expect("write mock");
        std::fs::set_permissions(&script_path, std::fs::Permissions::from_mode(0o755))
            .expect("chmod");

        let mut cfg = sample_cfg(Some("sess_parent_2"));
        cfg.executable = script_path;
        cfg.cwd = dir.clone();
        cfg.extra_dirs = Vec::new();
        cfg.claude_mcp_config_path = None;

        let handle = spawn_warm_side_session(cfg, None)
            .await
            .expect("spawn mock claude stall");
        let (ev_tx, _ev_rx) = mpsc::unbounded_channel();
        let err = handle
            .run_turn(
                WarmSideTurnRequest {
                    prompt: "stall".into(),
                    attachment_paths: Vec::new(),
                    model: None,
                    effort: None,
                    timeouts: SideTurnTimeouts::new(
                        Duration::from_millis(120),
                        Duration::from_secs(5),
                    ),
                },
                ev_tx,
            )
            .await
            .expect_err("silent stall must time out");

        assert!(err.contains("without activity"), "err={err}");
        assert!(err.contains("(after 1 step)"), "err={err}");
        assert!(
            !handle.is_alive(),
            "handle must be marked dead synchronously before Err is returned"
        );

        let mut saw_interrupt = false;
        for _ in 0..40 {
            if let Ok(raw) = std::fs::read_to_string(&log_path)
                && raw.contains("\"subtype\":\"interrupt\"")
            {
                saw_interrupt = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(
            saw_interrupt,
            "expected interrupt control_request on timeout"
        );

        handle.shutdown().await;
        let _ = std::fs::remove_dir_all(&dir);
    }
}
