//! Pi RPC worker for warm side sessions.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};

use orbit_protocol::{ProviderKind, SideQuestionStepStatus};
use serde_json::{Value, json};
use tokio::io::BufReader;
use tokio::process::ChildStdin;
use tokio::sync::{Notify, mpsc};

use super::clock::SideTurnClock;
use super::process::{
    SideStdoutLineAction, SpawnedSideChild, build_wrapped_side_command, parse_side_stdout_next,
    write_ndjson_line,
};
use super::{
    SideTurnEvent, SideTurnOutcome, SideTurnTimeouts, WarmSideLaunchConfig, WarmSideMetadata,
    WarmSideSessionHandle, WorkerCommand, classify_side_step, fallback_side_strategy,
};
use crate::side_question::validate_cli_model_name;

pub(super) async fn spawn_pi_warm_side_session(
    cfg: WarmSideLaunchConfig,
) -> Result<WarmSideSessionHandle, String> {
    // Pi RPC only observes tool calls with no pre-execution gate; therefore ONLY enable `bash`
    // when the daemon-verified OS kernel sandbox (`KernelOverlay` / `KernelReadOnly`) is active.
    let effective_tier = if cfg.side_sandbox.is_some() {
        cfg.side_sandbox_tier
    } else {
        orbit_shim::sandbox::SideSandboxTier::None
    };
    let tools_list = if effective_tier.is_kernel_enforced() {
        "read,grep,find,ls,bash"
    } else {
        "read,grep,find,ls"
    };
    let mut pi_args = vec![
        "--mode".to_string(),
        "rpc".to_string(),
        "--no-session".to_string(),
        "--tools".to_string(),
        tools_list.to_string(),
    ];
    if let Some(ref m) = cfg.model
        && !m.trim().is_empty()
    {
        let validated = validate_cli_model_name(m)?;
        pi_args.push("--model".to_string());
        pi_args.push(validated);
    }
    let (cmd, pi_sandbox_guard) = build_wrapped_side_command(
        &cfg.executable,
        &pi_args,
        &cfg.cwd,
        &cfg.env,
        cfg.side_sandbox.as_ref(),
        Some(effective_tier),
    )?;
    let mut proc = SpawnedSideChild::spawn(cmd, "Pi")?;

    let meta = WarmSideMetadata {
        strategy: fallback_side_strategy(cfg.has_parent_agent),
        cache_eligible: false,
        effective_provider: ProviderKind::Pi,
        effective_acp_agent_id: None,
        effective_model: cfg.model.clone(),
    };

    let (cmd_tx, mut cmd_rx) = mpsc::channel::<WorkerCommand>(4);
    let cancel_notify = Arc::new(Notify::new());
    let alive = Arc::new(AtomicBool::new(true));
    let cancel_bg = Arc::clone(&cancel_notify);
    let alive_bg = Arc::clone(&alive);
    let live_pgid = Arc::new(AtomicU32::new(proc.pgid.filter(|&p| p > 1).unwrap_or(0)));
    let live_pgid_bg = Arc::clone(&live_pgid);

    tokio::spawn(async move {
        let mut req_seq = 1u64;
        while let Some(cmd) = cmd_rx.recv().await {
            match cmd {
                WorkerCommand::Shutdown => break,
                WorkerCommand::RunTurn {
                    req,
                    event_tx,
                    reply_tx,
                } => {
                    req_seq = req_seq.saturating_add(1);
                    let frame = json!({
                        "id": format!("side_pi_{req_seq}"),
                        "type": "prompt",
                        "message": req.prompt
                    })
                    .to_string();
                    if let Err(err) = write_ndjson_line(&mut proc.stdin, &frame).await {
                        alive_bg.store(false, Ordering::Release);
                        let _ = reply_tx.send(Err(err));
                        break;
                    }

                    let outcome = run_pi_single_turn(
                        &mut proc.stdin,
                        &mut proc.stdout_lines,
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
        proc.teardown(&alive_bg, &live_pgid_bg, pi_sandbox_guard)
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

async fn send_pi_abort(stdin: &mut ChildStdin) {
    let abort_frame = json!({ "type": "abort" }).to_string();
    let _ = write_ndjson_line(stdin, &abort_frame).await;
}

async fn run_pi_single_turn(
    stdin: &mut ChildStdin,
    stdout_lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    cancel_notify: &Arc<Notify>,
    event_tx: &mpsc::UnboundedSender<SideTurnEvent>,
    timeouts: SideTurnTimeouts,
) -> Result<SideTurnOutcome, String> {
    let mut accumulated = String::new();
    let mut step_count = 0usize;
    let mut clock = SideTurnClock::start(timeouts);

    loop {
        let (dl, deadline_reason) = clock.next_deadline();
        let sleep_fut = tokio::time::sleep_until(dl);
        tokio::pin!(sleep_fut);

        tokio::select! {
            biased;
            _ = cancel_notify.notified(), if !clock.cancel_requested() => {
                send_pi_abort(stdin).await;
                clock.start_cancel_grace();
            }
            _ = &mut sleep_fut => {
                if clock.cancel_requested() {
                    return Ok(SideTurnOutcome { full_text: accumulated, cancelled: true, usage: None });
                }
                send_pi_abort(stdin).await;
                return Err(clock.format_timeout_error("Pi side question", deadline_reason, step_count));
            }
            next = stdout_lines.next_line() => {
                let v = match parse_side_stdout_next(next, clock.cancel_requested(), &accumulated, None, "Pi") {
                    SideStdoutLineAction::Json(v) => v,
                    SideStdoutLineAction::Skip => continue,
                    SideStdoutLineAction::Finish(res) => return res,
                };
                let kind = v.get("type").and_then(Value::as_str).unwrap_or("");
                match kind {
                    "message_update" => {
                        clock.note_activity();
                        let ev_type = v
                            .pointer("/assistantMessageEvent/type")
                            .and_then(Value::as_str)
                            .unwrap_or("");
                        if ev_type == "text_delta"
                            && let Some(delta) = v
                                .pointer("/assistantMessageEvent/delta")
                                .and_then(Value::as_str)
                            && !delta.is_empty()
                        {
                            accumulated.push_str(delta);
                            let _ = event_tx.send(SideTurnEvent::TextDelta(delta.to_string()));
                        } else if ev_type == "thinking_delta"
                            && let Some(delta) = v
                                .pointer("/assistantMessageEvent/delta")
                                .and_then(Value::as_str)
                            && !delta.is_empty()
                        {
                            let _ = event_tx.send(SideTurnEvent::ThinkingDelta(delta.to_string()));
                        }
                    }
                    "tool_execution_start" => {
                        clock.note_activity();
                        step_count = step_count.saturating_add(1);
                        let step_id = v
                            .get("toolCallId")
                            .and_then(Value::as_str)
                            .unwrap_or("pi_tool")
                            .to_string();
                        let name = v.get("toolName").and_then(Value::as_str).unwrap_or("Tool");
                        let args = v.get("args").unwrap_or(&Value::Null);
                        let step = classify_side_step(
                            name,
                            args,
                            step_id,
                            SideQuestionStepStatus::Running,
                        );
                        let _ = event_tx.send(SideTurnEvent::StepStarted(step));
                    }
                    "tool_execution_end" => {
                        clock.note_activity();
                        let step_id = v
                            .get("toolCallId")
                            .and_then(Value::as_str)
                            .unwrap_or("pi_tool")
                            .to_string();
                        let name = v.get("toolName").and_then(Value::as_str).unwrap_or("Tool");
                        let is_err = v.get("isError").and_then(Value::as_bool).unwrap_or(false);
                        let status = if is_err {
                            SideQuestionStepStatus::Failed
                        } else {
                            SideQuestionStepStatus::Completed
                        };
                        let step = classify_side_step(name, &Value::Null, step_id, status);
                        let _ = event_tx.send(SideTurnEvent::StepUpdated(step));
                    }
                    "tool_execution_update"
                    | "turn_start"
                    | "turn_end"
                    | "auto_retry_start"
                    | "auto_retry_end" => {
                        clock.note_activity();
                    }
                    "agent_end" => {
                        return Ok(SideTurnOutcome {
                            full_text: accumulated,
                            cancelled: clock.cancel_requested(),
                            usage: None,
                        });
                    }
                    "response"
                        if !clock.cancel_requested()
                            && v.get("success").and_then(Value::as_bool) == Some(false) =>
                    {
                        let msg = v
                            .get("error")
                            .and_then(Value::as_str)
                            .unwrap_or("Pi side request failed")
                            .to_string();
                        return Err(msg);
                    }
                    _ => {}
                }
            }
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use std::os::unix::fs::PermissionsExt;
    use std::time::Duration;

    use super::*;
    use crate::side_session::{WarmSideTurnRequest, spawn_warm_side_session, tests::sample_cfg};

    #[tokio::test]
    async fn pi_side_abort_returns_partial_text_and_keeps_worker_available() {
        let dir = std::env::temp_dir().join(format!("orbit_side_pi_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("create fixture directory");
        let executable = dir.join("mock-pi");
        std::fs::write(
            &executable,
            r#"#!/bin/sh
while IFS= read -r line; do
  case "$line" in
    *'"message":"first"'*)
      printf '%s\n' '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"partial"}}'
      ;;
    *'"type":"abort"'*)
      printf '%s\n' '{"type":"agent_end"}'
      ;;
    *'"message":"second"'*)
      printf '%s\n' '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"done"}}' '{"type":"agent_end"}'
      ;;
  esac
done
"#,
        )
        .expect("write mock Pi worker");
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755))
            .expect("mark fixture executable");

        let mut cfg = sample_cfg(None);
        cfg.provider = ProviderKind::Pi;
        cfg.executable = executable;
        cfg.cwd = dir.clone();
        cfg.model = None;
        let handle = spawn_warm_side_session(cfg, None)
            .await
            .expect("spawn Pi side worker");
        let request = |prompt: &str| WarmSideTurnRequest {
            prompt: prompt.to_owned(),
            attachment_paths: Vec::new(),
            model: None,
            effort: None,
            timeouts: SideTurnTimeouts::new(Duration::from_secs(5), Duration::from_secs(10)),
        };

        let (event_tx, mut events) = mpsc::unbounded_channel();
        let (first, ()) = tokio::join!(handle.run_turn(request("first"), event_tx), async {
            let event = tokio::time::timeout(Duration::from_secs(5), events.recv())
                .await
                .expect("receive partial text before abort");
            assert!(matches!(event, Some(SideTurnEvent::TextDelta(text)) if text == "partial"));
            handle.cancel_active();
        });
        let first = first.expect("abort should complete the turn");
        assert!(first.cancelled);
        assert_eq!(first.full_text, "partial");
        assert!(handle.is_alive());

        let (event_tx, _events) = mpsc::unbounded_channel();
        let second = handle
            .run_turn(request("second"), event_tx)
            .await
            .expect("reuse Pi side worker");
        assert!(!second.cancelled);
        assert_eq!(second.full_text, "done");

        handle.shutdown().await;
        let _ = std::fs::remove_dir_all(&dir);
    }
}
