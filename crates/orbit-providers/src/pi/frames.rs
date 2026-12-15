//! Shim frame attribution, historical replay and Pi RPC events.

use orbit_protocol::{AgentMessageDeliveryStatus, AgentStatus};
use orbit_shim::ShimFrame;
use serde_json::Value;
use tracing::{debug, warn};

use crate::driver::{
    DriverEvent, EofAttributionStep, FrameAttributionStep, FrameUncertainStep, NextShimFrameAction,
    emit_prompt_delivery, emit_turn_activated,
};

use super::{PiActorState, PiTurnUsageAccumulator, SuspendedPiLiveTurn};

impl PiActorState {
    async fn emit_compaction(&self, message: String) {
        let _ = self
            .evt_tx
            .send(DriverEvent::Notice {
                level: "compaction".into(),
                message,
            })
            .await;
        let _ = self
            .evt_tx
            .send(DriverEvent::ContextTelemetry {
                prompt_tokens: 0,
                context_window_tokens: None,
            })
            .await;
    }
}

pub(super) async fn handle_pi_shim_step(
    state: &mut PiActorState,
    raw_maybe_frame: Option<ShimFrame>,
    reattach_ready_before_rx: bool,
) -> bool {
    let maybe_frame = match state
        .core
        .resolve_next_shim_frame(
            &state.shim,
            reattach_ready_before_rx,
            raw_maybe_frame,
            &state.evt_tx,
        )
        .await
    {
        NextShimFrameAction::Frame(f) => Some(f),
        NextShimFrameAction::Skip => return true,
        NextShimFrameAction::Eof => None,
        NextShimFrameAction::FatalFailClosed => return false,
    };
    let Some(frame) = maybe_frame else {
        match state.core.step_eof_pending_attribution(&state.shim).await {
            EofAttributionStep::ContinueReplay { promote } => {
                if let Some(u) = promote {
                    state.promote_uncertain_prompt(u, None).await;
                }
                return true;
            }
            EofAttributionStep::ProceedExit {
                promote_before_drop,
            } => {
                if let Some(u) = promote_before_drop {
                    state.promote_uncertain_prompt(u, None).await;
                }
                state
                    .core
                    .drop_all_pending_and_active_prompts(
                        state.active_turn_id.as_deref(),
                        &state.evt_tx,
                    )
                    .await;
                state.finalize_and_unexpected_exit().await;
                return false;
            }
        }
    };
    let frame = match state
        .core
        .step_frame_pending_attribution(&state.shim, frame, &state.evt_tx)
        .await
    {
        FrameAttributionStep::Proceed(f) => f,
        FrameAttributionStep::HandledContinue => return true,
        FrameAttributionStep::FatalExit => return false,
        FrameAttributionStep::PromoteAndDrain { dispatch, frame } => {
            let fseq = frame.seq();
            state.promote_uncertain_prompt(dispatch, fseq).await;
            return state
                .core
                .drain_pending_attribution("frame", Some(frame), None, &state.evt_tx)
                .await;
        }
    };
    let frame_seq = frame.seq();
    if !matches!(frame, ShimFrame::StdoutLine { .. }) {
        state.seg_state.current_frame_seq = frame_seq;
        state
            .core
            .begin_frame_boundary(frame_seq, &state.evt_tx)
            .await;
    }
    match frame {
        ShimFrame::StdoutLine { line, .. } => handle_pi_stdout_line(state, line, frame_seq).await,
        ShimFrame::Exited { code } => {
            crate::driver::fail_control_ops_on_exit(
                code,
                &mut state.core.rpc_registry,
                &mut state.pending_control_batches,
                &state.core.failed_control_settlements,
                state.core.pending_frame_boundary,
            )
            .await;
            state
                .core
                .drop_all_pending_and_active_prompts(state.active_turn_id.as_deref(), &state.evt_tx)
                .await;
            state.seg_state.finalize_all_messages(&state.evt_tx).await;
            if code != Some(0) {
                warn!(
                    agent_id = %state.cfg.agent_id,
                    exit_code = ?code,
                    "Pi shim process exited"
                );
            }
            let _ = state.evt_tx.send(DriverEvent::Exited { code }).await;
            state.core.flush_frame_boundary_if_safe(&state.evt_tx).await;
            false
        }
        _ => true,
    }
}

async fn handle_pi_stdout_line(
    state: &mut PiActorState,
    line: String,
    frame_seq: Option<u64>,
) -> bool {
    let parsed_pre = serde_json::from_str::<Value>(&line).ok();
    if state.active_turn_id.is_none()
        && state.core.uncertain_prompts.has_new_turn()
        && let Some(ref val_pre) = parsed_pre
    {
        let ev_pre = val_pre.get("type").and_then(Value::as_str).unwrap_or("");
        if matches!(
            ev_pre,
            "agent_start"
                | "turn_start"
                | "message_start"
                | "message_update"
                | "message_end"
                | "tool_execution_start"
                | "agent_end"
                | "extension_ui_request"
        ) {
            match state
                .core
                .resolve_frame_uncertain_prompt(&state.shim, &state.evt_tx, frame_seq, line)
                .await
            {
                FrameUncertainStep::DeferredContinue => return true,
                FrameUncertainStep::FatalExit => return false,
                FrameUncertainStep::Promote { dispatch, .. } => {
                    state.promote_uncertain_prompt(dispatch, frame_seq).await;
                }
                FrameUncertainStep::Proceed(_) => {}
            }
        }
    }
    state.seg_state.current_frame_seq = frame_seq;
    state
        .core
        .begin_frame_boundary(frame_seq, &state.evt_tx)
        .await;
    if let Some(switched) = state.core.reattach_router.take_turn_for_frame(
        state.core.pending_frame_boundary,
        state.active_turn_id.as_deref(),
    ) {
        let already = switched.prompt;
        if switched.historical_recovery {
            if !state.core.active_turn_is_historical_recovery
                && let Some(live_tid) = state.active_turn_id.take()
            {
                state.suspended_live_turn = Some(SuspendedPiLiveTurn {
                    turn_id: live_tid,
                    message_ids: std::mem::take(&mut state.core.active_turn_message_ids),
                    seg_state: std::mem::take(&mut state.seg_state),
                    turn_usage: std::mem::take(&mut state.turn_usage),
                });
            } else {
                if let Some(prev_tid) = state.active_turn_id.as_ref() {
                    state
                        .core
                        .historical_turn_steps
                        .insert(prev_tid.clone(), state.seg_state.step_seq);
                }
                state.seg_state.finalize_all_messages(&state.evt_tx).await;
            }
            state.core.active_turn_is_historical_recovery = true;
            state.active_turn_id = Some(already.turn_id.clone());
            state.core.active_turn_message_ids = already.message_ids;
            let step_seq = state
                .core
                .historical_turn_steps
                .get(&already.turn_id)
                .copied()
                .unwrap_or(0);
            state
                .seg_state
                .reset_for_turn_with_step(&already.turn_id, step_seq);
            state.seg_state.hydrate_turn_open_segments(
                &already.turn_id,
                state.core.boot_seq,
                &mut state.core.historical_open_segments,
            );
            state.seg_state.current_frame_seq = state.core.pending_frame_boundary;
            emit_turn_activated(&state.evt_tx, &already.turn_id, already.message_id).await;
        } else {
            if state.core.active_turn_is_historical_recovery {
                if let Some(prev_tid) = state.active_turn_id.as_ref() {
                    state
                        .core
                        .historical_turn_steps
                        .insert(prev_tid.clone(), state.seg_state.step_seq);
                }
                state.seg_state.finalize_all_messages(&state.evt_tx).await;
            } else if state.active_turn_id.as_deref() != Some(already.turn_id.as_str()) {
                state.seg_state.finalize_all_messages(&state.evt_tx).await;
            }
            state
                .activate_already_dispatched_turn(already, state.core.pending_frame_boundary, true)
                .await;
        }
    }
    let Some(val) = parsed_pre else {
        return true;
    };
    let mut ev_type = val.get("type").and_then(Value::as_str).unwrap_or("");
    if ev_type == "response"
        && val.get("command").and_then(Value::as_str) == Some("compact")
        && val["success"] == true
    {
        state.emit_compaction("Context compacted".into()).await;
        ev_type = "agent_end";
    }
    if state.active_turn_id.is_none()
        && !state.core.uncertain_prompts.is_empty()
        && ev_type == "response"
        && let Some(u) = val
            .get("id")
            .and_then(Value::as_str)
            .and_then(|cid| state.core.uncertain_prompts.take_by_rpc_key(cid))
    {
        let fseq = state.core.pending_frame_boundary;
        state.promote_uncertain_prompt(u, fseq).await;
    }
    match ev_type {
        "response" => {
            let cmd_name = val.get("command").and_then(Value::as_str).unwrap_or("");
            let ok = val.get("success").and_then(Value::as_bool).unwrap_or(true);
            if state.handle_settings_response(&val, cmd_name, ok).await {
                return true;
            }
            if !ok {
                let err_msg = val
                    .get("error")
                    .and_then(Value::as_str)
                    .unwrap_or("Pi RPC command failed")
                    .to_string();
                if matches!(cmd_name, "prompt" | "compact") {
                    state.seg_state.finalize_all_messages(&state.evt_tx).await;
                    let failed_tid = state.active_turn_id.take();
                    let dropped_ids = std::mem::take(&mut state.core.active_turn_message_ids);
                    if let Some(ref tid) = failed_tid {
                        emit_prompt_delivery(
                            &state.evt_tx,
                            tid,
                            &dropped_ids,
                            AgentMessageDeliveryStatus::Dropped,
                            None,
                        )
                        .await;
                    }
                    if let Some(next_q) = state.core.pop_next_queued_prompt() {
                        if !state.dispatch_queued_prompt(next_q, true).await {
                            return false;
                        }
                    } else {
                        let _ = state
                            .evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                message: err_msg,
                                recoverable: true,
                            }))
                            .await;
                    }
                } else {
                    debug!(
                        agent_id = %state.cfg.agent_id,
                        command = %cmd_name,
                        error = %err_msg,
                        "Pi RPC command returned error"
                    );
                    let _ = state
                        .evt_tx
                        .send(DriverEvent::Notice {
                            level: "warning".into(),
                            message: format!("Pi `{cmd_name}` failed: {err_msg}"),
                        })
                        .await;
                }
            }
        }
        "agent_start" | "turn_start" => {
            if state.active_turn_id.is_none() {
                let tid = format!("pi_turn_{}", uuid::Uuid::new_v4().simple());
                state.active_turn_id = Some(tid.clone());
                state.seg_state.reset_for_turn(&tid);
                state.turn_usage = PiTurnUsageAccumulator::default();
                let _ = state
                    .evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Running {
                        turn_id: tid,
                    }))
                    .await;
            }
        }
        "message_start" => {
            if val.pointer("/message/role").and_then(Value::as_str) == Some("assistant") {
                state.seg_state.start_message();
            }
        }
        "message_update" => {
            state
                .seg_state
                .handle_message_update(&val, &state.evt_tx)
                .await;
        }
        "message_end" => {
            if let Some(msg) = val.get("message")
                && msg.get("role").and_then(Value::as_str) == Some("assistant")
            {
                state.seg_state.finish_message(msg, &state.evt_tx).await;
                if !state.core.active_turn_is_historical_recovery
                    && state.turn_usage.record_message(msg)
                {
                    if let Some(call_prompt) = state.turn_usage.last_call_prompt_tokens {
                        let _ = state
                            .evt_tx
                            .send(DriverEvent::ContextTelemetry {
                                prompt_tokens: call_prompt,
                                context_window_tokens: None,
                            })
                            .await;
                    }
                    if let Some(progress) = state.turn_usage.to_progress_event() {
                        let _ = state.evt_tx.send(progress).await;
                    }
                }
            }
        }
        "tool_execution_start" | "tool_execution_update" | "tool_execution_end" => {
            state.handle_tool_execution(ev_type, &val).await;
        }
        "turn_end" => {
            state.seg_state.finalize_active_message(&state.evt_tx).await;
            state.seg_state.clear_active_thought();
        }
        "agent_end" => {
            if state.core.active_turn_is_historical_recovery
                && let Some(ref tid) = state.active_turn_id
            {
                state
                    .core
                    .historical_turn_steps
                    .insert(tid.clone(), state.seg_state.step_seq);
            }
            state.seg_state.finalize_all_messages(&state.evt_tx).await;
            let settled_usage = std::mem::take(&mut state.turn_usage);
            if !state.core.active_turn_is_historical_recovery
                && let Some(usage_evt) = settled_usage.into_turn_usage()
            {
                let _ = state.evt_tx.send(usage_evt).await;
            }
            let finished_tid = state.active_turn_id.take();
            if !state.core.active_turn_is_historical_recovery {
                state.pending_ext_reqs.clear();
            }
            state
                .core
                .emit_settled_active_turn(finished_tid.as_deref(), &state.evt_tx)
                .await;
            let was_historical_recovery =
                std::mem::take(&mut state.core.active_turn_is_historical_recovery);
            let replay_still_pending = state.core.is_replay_still_pending(was_historical_recovery);
            if let Some(already) = state
                .core
                .reattach_router
                .pop_ready_on_turn_end(state.core.pending_frame_boundary)
            {
                state
                    .activate_already_dispatched_turn(
                        already,
                        state.core.pending_frame_boundary,
                        false,
                    )
                    .await;
            } else if was_historical_recovery
                && !state.core.reattach_router.has_pending_turns()
                && let Some(suspended) = state.suspended_live_turn.take()
            {
                let fseq = state.core.pending_frame_boundary;
                state.restore_suspended_live_turn(suspended, fseq).await;
            } else if !replay_still_pending
                && let Some(next_q) = state.core.pop_next_queued_prompt()
            {
                if !state.dispatch_queued_prompt(next_q, true).await {
                    return false;
                }
            } else if !was_historical_recovery {
                let _ = state
                    .evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                    .await;
            }
        }
        "auto_compaction_start" | "compaction_start" => {
            let _ = state
                .evt_tx
                .send(DriverEvent::Notice {
                    level: "compaction_live".into(),
                    message: "Compacting context…".into(),
                })
                .await;
        }
        "auto_compaction_end" | "compaction_end" => {
            let aborted = val.get("aborted").and_then(Value::as_bool).unwrap_or(false);
            let failed = val.get("success").and_then(Value::as_bool) == Some(false);
            let has_err = val
                .get("errorMessage")
                .and_then(Value::as_str)
                .is_some_and(|s| !s.trim().is_empty());
            if !aborted && !failed && !has_err {
                let tokens_before = val
                    .get("tokensBefore")
                    .or_else(|| val.pointer("/result/tokensBefore"))
                    .and_then(Value::as_u64)
                    .filter(|&n| n > 0);
                let base = if ev_type == "auto_compaction_end" {
                    "Context compacted automatically"
                } else {
                    "Context compacted"
                };
                let message = match tokens_before {
                    Some(n) if n >= 1_000_000 => {
                        format!("{base} (from {:.1}M tokens)", n as f64 / 1_000_000.0)
                    }
                    Some(n) if n >= 1_000 => {
                        format!("{base} (from {}k tokens)", (n + 500) / 1_000)
                    }
                    Some(n) => format!("{base} (from {n} tokens)"),
                    None => base.to_string(),
                };
                state.emit_compaction(message).await;
            }
        }
        "extension_ui_request" => {
            state.handle_extension_ui_request(&val).await;
        }
        _ => {}
    }
    true
}
