//! Commands sent to a running Pi RPC session.

use std::path::Path;

use orbit_protocol::{ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus};
use serde_json::{Value, json};

use crate::attachments::build_pi_prompt_payload_async;
use crate::driver::{
    ConfirmUncertainStep, ControlCommandOutcome, DriverCommand, DriverEvent, QueuedDriverPrompt,
    UncertainPreSendResolution, UncertainPromptDispatch, deferred_priority_for,
    emit_prompt_delivery, handle_query_write_status,
};

use super::{PiActorState, PiTurnUsageAccumulator};

pub(super) fn prepend_handoff_context(ctx: Option<String>, prompt: &str) -> String {
    let Some(ctx) = ctx.filter(|c| !c.trim().is_empty()) else {
        return prompt.to_string();
    };
    if prompt.contains("[Prior Conversation Context in this Workspace]") {
        return prompt.to_string();
    }
    format!("{ctx}\n\n{prompt}")
}

pub(super) async fn build_pi_prompt_command_async(
    cmd_id: &str,
    cmd_type: &str,
    prompt: &str,
    attachments_dir: Option<&Path>,
) -> String {
    if cmd_type == "prompt"
        && let Some(focus) = orbit_protocol::parse_native_compact_command(prompt)
    {
        return if focus.is_empty() {
            json!({"id": cmd_id, "type": "compact"}).to_string()
        } else {
            json!({"id": cmd_id, "type": "compact", "customInstructions": focus}).to_string()
        };
    }
    let (enriched, images) =
        build_pi_prompt_payload_async(prompt.to_string(), attachments_dir.map(Path::to_path_buf))
            .await;
    let mut obj = json!({
        "id": cmd_id,
        "type": cmd_type,
        "message": enriched,
    });
    if !images.is_empty() {
        obj["images"] = Value::Array(images);
    }
    obj.to_string()
}

pub(super) async fn handle_pi_driver_command(state: &mut PiActorState, cmd: DriverCommand) -> bool {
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
            if !state
                .core
                .check_send_prompt_entry(message_id.as_deref(), delivery_receipt.as_ref())
            {
                return true;
            }
            if state.active_turn_id.is_none()
                && state.core.uncertain_prompts.has_new_turn()
                && !state
                    .core
                    .uncertain_prompts
                    .contains_message_id(message_id.as_deref())
            {
                let queue_blocking_tid =
                    match state.core.resolve_pre_send_uncertain(&state.shim).await {
                        UncertainPreSendResolution::Clear => None,
                        UncertainPreSendResolution::PromoteDeliveredAndQueue(u) => {
                            let tid = u.turn_id.clone();
                            let cur_seq = state.seg_state.current_frame_seq;
                            state.promote_uncertain_prompt(u, cur_seq).await;
                            Some(tid)
                        }
                        UncertainPreSendResolution::StillInFlightQueueBehind {
                            blocking_turn_id,
                        } => Some(blocking_turn_id),
                    };
                if let Some(blocking_tid) = queue_blocking_tid {
                    let priority = deferred_priority_for(behavior, origin);
                    state
                        .core
                        .enqueue_prompt(
                            &state.evt_tx,
                            priority,
                            QueuedDriverPrompt {
                                turn_id,
                                prompt,
                                message_ids,
                                message_id,
                            },
                            Some(blocking_tid),
                            delivery_receipt.as_ref(),
                            true,
                        )
                        .await;
                    return true;
                }
            }
            let has_pending_gates = !state.pending_ext_reqs.is_empty();
            let will_dispatch_immediately = state.active_turn_id.is_none()
                && (!has_pending_gates || matches!(behavior, ActiveTurnBehavior::Interrupt));
            let steer_turn = state
                .active_turn_id
                .as_ref()
                .filter(|_| matches!(behavior, ActiveTurnBehavior::Steer) && !has_pending_gates)
                .cloned();
            let defer = !will_dispatch_immediately && steer_turn.is_none();
            let priority = deferred_priority_for(behavior, origin);
            if defer {
                state.core.seen_prompt_ids.record(message_id.as_deref());
                if let Some(ref receipt) = delivery_receipt {
                    receipt.acknowledge_deferred_in_queue(message_id.clone(), priority);
                }
            }
            let effective_prompt = if state.inject_handoff_on_next_prompt {
                state.inject_handoff_on_next_prompt = false;
                prepend_handoff_context(state.pending_handoff_context.take(), &prompt)
            } else {
                prompt
            };

            if let Some(blocking_tid) = steer_turn {
                let cmd_id = state.next_pi_cmd_id();
                let line = build_pi_prompt_command_async(
                    &cmd_id,
                    "steer",
                    &effective_prompt,
                    state.cfg.attachments_dir.as_deref(),
                )
                .await;
                if let Err(err) = crate::driver::write_prompt_to_shim(
                    &state.shim,
                    line,
                    message_id.clone(),
                    Some(blocking_tid.clone()),
                )
                .await
                {
                    if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                        state
                            .core
                            .uncertain_prompts
                            .record(UncertainPromptDispatch {
                                turn_id: blocking_tid.clone(),
                                message_id: message_id.clone(),
                                prompt: String::new(),
                                message_ids: message_ids.clone(),
                                rpc_key: None,
                                rpc_u64: None,
                                is_mid_turn_inject: true,
                                codex_next_had_plan_collab: false,
                            });
                    }
                    if let Some(ref receipt) = delivery_receipt {
                        crate::driver::reject_prompt_receipt_for_shim_err(receipt, &err);
                    }
                    if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                        emit_prompt_delivery(
                            &state.evt_tx,
                            &blocking_tid,
                            &message_ids,
                            AgentMessageDeliveryStatus::Dropped,
                            None,
                        )
                        .await;
                        state
                            .core
                            .drop_all_pending_and_active_prompts(Some(&blocking_tid), &state.evt_tx)
                            .await;
                        state.finalize_and_unexpected_exit().await;
                        return false;
                    }
                    return true;
                }
                state
                    .core
                    .confirm_mid_turn_injection(
                        &state.evt_tx,
                        &blocking_tid,
                        message_id,
                        message_ids,
                        delivery_receipt.as_ref(),
                    )
                    .await;
                return true;
            }
            if matches!(behavior, ActiveTurnBehavior::Interrupt)
                && (state.active_turn_id.is_some() || has_pending_gates)
            {
                state.cancel_pending_ext_reqs().await;
                if state.active_turn_id.is_some() && !state.send_abort().await {
                    emit_prompt_delivery(
                        &state.evt_tx,
                        &turn_id,
                        &message_ids,
                        AgentMessageDeliveryStatus::Dropped,
                        None,
                    )
                    .await;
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
            if defer {
                state
                    .core
                    .enqueue_prompt(
                        &state.evt_tx,
                        priority,
                        QueuedDriverPrompt {
                            turn_id,
                            prompt: effective_prompt,
                            message_ids,
                            message_id,
                        },
                        state.active_turn_id.clone(),
                        None,
                        false,
                    )
                    .await;
                return true;
            }

            let cmd_id = message_id
                .as_deref()
                .and_then(|mid| state.core.uncertain_prompts.take_by_message_id(mid))
                .and_then(|u| u.rpc_key)
                .unwrap_or_else(|| state.next_pi_cmd_id());
            let line = build_pi_prompt_command_async(
                &cmd_id,
                "prompt",
                &effective_prompt,
                state.cfg.attachments_dir.as_deref(),
            )
            .await;
            if let Err(err) = crate::driver::write_prompt_to_shim(
                &state.shim,
                line,
                message_id.clone(),
                Some(turn_id.clone()),
            )
            .await
            {
                if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                    state
                        .core
                        .uncertain_prompts
                        .record(UncertainPromptDispatch {
                            turn_id: turn_id.clone(),
                            message_id: message_id.clone(),
                            prompt: effective_prompt,
                            message_ids: message_ids.clone(),
                            rpc_key: Some(cmd_id),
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
                        &state.evt_tx,
                        &turn_id,
                        &message_ids,
                        AgentMessageDeliveryStatus::Dropped,
                        None,
                    )
                    .await;
                    state.core.drop_queued_prompts(&state.evt_tx).await;
                    state.finalize_and_unexpected_exit().await;
                    return false;
                }
                return true;
            }
            state.core.seen_prompt_ids.record(message_id.as_deref());
            state.active_turn_id = Some(turn_id.clone());
            state.core.active_turn_message_ids = message_ids;
            state.seg_state.reset_for_turn(&turn_id);
            state.turn_usage = PiTurnUsageAccumulator::default();
            if let Some(ref receipt) = delivery_receipt {
                receipt
                    .acknowledge_on(message_id, &state.evt_tx, &turn_id)
                    .await;
            }
            let _ = state
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Running {
                    turn_id: turn_id.clone(),
                }))
                .await;
            emit_prompt_delivery(
                &state.evt_tx,
                &turn_id,
                &state.core.active_turn_message_ids,
                AgentMessageDeliveryStatus::Dispatched,
                None,
            )
            .await;
        }
        DriverCommand::Interrupt => {
            state.core.uncertain_prompts.clear();
            state.core.drop_queued_prompts(&state.evt_tx).await;
            state.cancel_pending_ext_reqs().await;
            if !state.send_abort().await {
                if let Some(ref tid) = state.active_turn_id {
                    let active_ids = std::mem::take(&mut state.core.active_turn_message_ids);
                    emit_prompt_delivery(
                        &state.evt_tx,
                        tid,
                        &active_ids,
                        AgentMessageDeliveryStatus::Dropped,
                        None,
                    )
                    .await;
                }
                state.finalize_and_unexpected_exit().await;
                return false;
            }
        }
        DriverCommand::InterruptAndDrainQueue => {
            state.cancel_pending_ext_reqs().await;
            if state.active_turn_id.is_some() {
                if !state.send_abort().await {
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
            } else if let Some(next_q) = state.core.pop_next_queued_prompt()
                && !state.dispatch_queued_prompt(next_q, true).await
            {
                return false;
            }
        }
        DriverCommand::SetMode {
            mode: new_mode,
            ack,
        } => {
            if ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
                state.mode = new_mode;
                if let Some(tx) = ack {
                    tx.send(ControlCommandOutcome::applied_local_only());
                }
            }
        }
        DriverCommand::SetConfig {
            model,
            effort,
            fast_mode: _,
            ack,
        } => {
            state.start_runtime_settings(None, model, effort, ack).await;
        }
        DriverCommand::UpdateSettings {
            mode: new_mode,
            model,
            effort,
            fast_mode: _,
            ack,
        } => {
            state
                .start_runtime_settings(new_mode, model, effort, ack)
                .await;
        }
        DriverCommand::ResolvePermission {
            request_id,
            decision,
            delivery_receipt,
        } => {
            state
                .resolve_extension_permission(request_id, decision, delivery_receipt)
                .await;
        }
        DriverCommand::ResolvePlanApproval {
            request_id,
            action,
            target_mode,
            delivery_receipt,
            ..
        } => {
            if !state
                .resolve_extension_plan(request_id, action, target_mode, delivery_receipt)
                .await
            {
                return false;
            }
        }
        DriverCommand::AnswerQuestion {
            request_id,
            answers,
        } => {
            if !state.answer_extension_question(request_id, answers).await {
                return false;
            }
        }
        DriverCommand::ConfirmUncertainPrompt {
            turn_id,
            message_id,
            dispatched_after_seq,
            receipt,
        } => {
            match state
                .core
                .begin_confirm_uncertain_prompt(
                    &state.shim,
                    &state.evt_tx,
                    &turn_id,
                    &message_id,
                    dispatched_after_seq,
                    state.active_turn_id.as_deref(),
                    receipt,
                )
                .await
            {
                ConfirmUncertainStep::Done => {}
                ConfirmUncertainStep::FatalExit => return false,
                ConfirmUncertainStep::PromoteAndFinish { dispatch, receipt } => {
                    let cur_seq = state.seg_state.current_frame_seq;
                    state.promote_uncertain_prompt(dispatch, cur_seq).await;
                    if !state
                        .core
                        .finish_confirm_uncertain_prompt(receipt, &state.evt_tx)
                        .await
                    {
                        return false;
                    }
                }
            }
        }
        DriverCommand::QueryWriteStatus { keys, receipt } => {
            handle_query_write_status(&state.shim, &keys, receipt).await;
        }
        DriverCommand::Shutdown => {
            let _ = state.shim.kill().await;
            return false;
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::build_pi_prompt_command_async;

    #[tokio::test]
    async fn pi_compact_command_passes_optional_custom_instructions() {
        let bare = build_pi_prompt_command_async("c1", "prompt", "/compact", None).await;
        let bare_val: serde_json::Value = serde_json::from_str(&bare).expect("valid json");
        assert_eq!(bare_val["type"], "compact");
        assert!(bare_val.get("customInstructions").is_none());

        let focused =
            build_pi_prompt_command_async("c2", "prompt", "/compact keep auth types", None).await;
        let focused_val: serde_json::Value = serde_json::from_str(&focused).expect("valid json");
        assert_eq!(focused_val["type"], "compact");
        assert_eq!(focused_val["customInstructions"], "keep auth types");
    }
}
