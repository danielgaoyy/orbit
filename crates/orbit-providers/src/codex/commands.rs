//! Client commands for the Codex driver, including prompt routing and approval replies.

use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus, ReasoningEffort, SessionMode,
};
use serde_json::json;

use super::CodexActorState;
use super::dispatch::TurnDelivery;
use crate::attachments::build_codex_input_items_async;
use crate::driver::{
    ConfirmUncertainStep, ControlCommandOutcome, ControlCommandReceipt, DeferredPromptPriority,
    DriverCommand, DriverEvent, QueuedDriverPrompt, UncertainPreSendResolution,
    UncertainPromptDispatch, deferred_priority_for, emit_prompt_delivery,
    handle_query_write_status,
};

impl CodexActorState {
    fn apply_settings(
        &mut self,
        new_mode: Option<SessionMode>,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
        ack: Option<ControlCommandReceipt>,
    ) {
        if !ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
            return;
        }
        if let Some(md) = new_mode {
            if matches!(self.mode, SessionMode::Plan) || matches!(md, SessionMode::Plan) {
                self.had_plan_collaboration_mode = true;
            }
            self.mode = md;
        }
        if let Some(m) = model {
            if effort.is_none()
                && m.to_ascii_lowercase().contains("luna")
                && self.current_effort == Some(ReasoningEffort::Ultra)
            {
                self.current_effort = Some(ReasoningEffort::Max);
            }
            self.resolved_model = Some(m);
        }
        if effort.is_some() {
            self.current_effort = effort;
        }
        if let Some(fm) = fast_mode {
            self.current_fast_mode = fm;
            self.service_tier_explicitly_controlled = true;
        }
        if let Some(tx) = ack {
            tx.send(ControlCommandOutcome::applied_local_only());
        }
    }
}

pub(super) async fn handle_codex_driver_command(
    state: &mut CodexActorState,
    cmd: DriverCommand,
) -> bool {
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
            if !state
                .core
                .check_send_prompt_entry(message_id.as_deref(), delivery_receipt.as_ref())
            {
                return true;
            }
            let has_pending_gates = state.has_open_gates();
            let will_dispatch_immediately = state.native_turn_id.is_none()
                && state.client_turn_id.is_none()
                && (!has_pending_gates || matches!(behavior, ActiveTurnBehavior::Interrupt));
            let will_steer_immediately = state.native_turn_id.is_some()
                && matches!(behavior, ActiveTurnBehavior::Steer)
                && !has_pending_gates;
            if state.native_turn_id.is_none()
                && state.client_turn_id.is_none()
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
                            state.promote_uncertain_prompt(u).await;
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
            let priority = deferred_priority_for(behavior, origin);
            if !will_dispatch_immediately && !will_steer_immediately {
                state.core.seen_prompt_ids.record(message_id.as_deref());
                if let Some(ref receipt) = delivery_receipt {
                    receipt.acknowledge_deferred_in_queue(message_id.clone(), priority);
                }
            }
            if state.inject_handoff_on_next_prompt {
                state.inject_handoff_on_next_prompt = false;
                if let Some(ctx) = state.pending_handoff_context.take()
                    && !ctx.trim().is_empty()
                    && !prompt.contains("[Prior Conversation Context in this Workspace]")
                {
                    prompt = format!("{ctx}\n\n{prompt}");
                }
            }
            if let Some(active_nat_tid) = state.native_turn_id.clone() {
                let blocking_tid = state
                    .client_turn_id
                    .clone()
                    .or_else(|| Some(active_nat_tid.clone()));
                match behavior {
                    ActiveTurnBehavior::Steer if !has_pending_gates => {
                        let input_items = build_codex_input_items_async(
                            prompt,
                            state.cfg.attachments_dir.clone(),
                        )
                        .await;
                        let reused_req_id = message_id
                            .as_deref()
                            .and_then(|mid| state.core.uncertain_prompts.take_by_message_id(mid))
                            .and_then(|u| u.rpc_u64);
                        let mut next_i64 = state.next_id.max(1) as i64;
                        let (alloc_id, steer_rpc_key) = match state
                            .core
                            .rpc_registry
                            .allocate_or_reuse_control_rpc(
                                &mut next_i64,
                                reused_req_id.map(|id| id as i64),
                                "turn/steer",
                            )
                            .await
                        {
                            Ok(pair) => pair,
                            Err(err) => {
                                let msg = format!(
                                    "failed to persist Codex turn/steer RPC binding: {err}"
                                );
                                if let Some(ref receipt) = delivery_receipt {
                                    receipt.reject_confirmed_unsent(msg.clone());
                                }
                                let _ = state
                                    .evt_tx
                                    .send(DriverEvent::Notice {
                                        level: "error".into(),
                                        message: msg,
                                    })
                                    .await;
                                let target_tid =
                                    state.client_turn_id.as_deref().unwrap_or(&active_nat_tid);
                                emit_prompt_delivery(
                                    &state.evt_tx,
                                    target_tid,
                                    &message_ids,
                                    AgentMessageDeliveryStatus::Dropped,
                                    None,
                                )
                                .await;
                                return true;
                            }
                        };
                        state.next_id = next_i64.max(1) as u64;
                        let req_id = alloc_id.max(1) as u64;
                        let steer = json!({
                            "id": req_id,
                            "method": "turn/steer",
                            "params": {
                                "threadId": state.thread_id,
                                "expectedTurnId": active_nat_tid,
                                "input": input_items
                            }
                        });
                        let target_tid = state.client_turn_id.clone().unwrap_or(active_nat_tid);
                        if let Err(err) = crate::driver::write_prompt_to_shim(
                            &state.shim,
                            steer.to_string(),
                            message_id.clone(),
                            Some(target_tid.clone()),
                        )
                        .await
                        {
                            if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                                state
                                    .core
                                    .uncertain_prompts
                                    .record(UncertainPromptDispatch {
                                        turn_id: target_tid.clone(),
                                        message_id: message_id.clone(),
                                        prompt: String::new(),
                                        message_ids: message_ids.clone(),
                                        rpc_key: None,
                                        rpc_u64: Some(req_id),
                                        is_mid_turn_inject: true,
                                        codex_next_had_plan_collab: state
                                            .had_plan_collaboration_mode,
                                    });
                            } else {
                                state
                                    .core
                                    .rpc_registry
                                    .rollback_control_rpc(&steer_rpc_key)
                                    .await;
                                emit_prompt_delivery(
                                    &state.evt_tx,
                                    &target_tid,
                                    &message_ids,
                                    AgentMessageDeliveryStatus::Dropped,
                                    None,
                                )
                                .await;
                            }
                            if let Some(ref receipt) = delivery_receipt {
                                crate::driver::reject_prompt_receipt_for_shim_err(receipt, &err);
                            }
                        } else {
                            state
                                .core
                                .confirm_mid_turn_injection(
                                    &state.evt_tx,
                                    &target_tid,
                                    message_id,
                                    message_ids,
                                    delivery_receipt.as_ref(),
                                )
                                .await;
                        }
                        return true;
                    }
                    ActiveTurnBehavior::Interrupt => {
                        state.pending_synthetic_plan_gate = None;
                        state.cancel_pending_gates().await;
                        state.send_turn_interrupt(&active_nat_tid).await;
                        state
                            .core
                            .enqueue_prompt(
                                &state.evt_tx,
                                DeferredPromptPriority::InterruptReplacement,
                                QueuedDriverPrompt {
                                    turn_id,
                                    prompt,
                                    message_ids,
                                    message_id,
                                },
                                blocking_tid,
                                None,
                                false,
                            )
                            .await;
                        return true;
                    }
                    _ => {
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
                                blocking_tid,
                                None,
                                false,
                            )
                            .await;
                        return true;
                    }
                }
            } else if let Some(blocking_ctid) = state.client_turn_id.clone() {
                if matches!(behavior, ActiveTurnBehavior::Interrupt) {
                    state.pending_synthetic_plan_gate = None;
                    state.cancel_pending_gates().await;
                    state.pending_interrupt_on_turn_started = true;
                }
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
                        Some(blocking_ctid),
                        None,
                        false,
                    )
                    .await;
                return true;
            } else if has_pending_gates {
                if matches!(behavior, ActiveTurnBehavior::Interrupt) {
                    state.pending_synthetic_plan_gate = None;
                    state.cancel_pending_gates().await;
                } else {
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
                            None,
                            None,
                            false,
                        )
                        .await;
                    return true;
                }
            }

            let reused_rpc_id = message_id
                .as_deref()
                .and_then(|mid| state.core.uncertain_prompts.take_by_message_id(mid))
                .and_then(|u| u.rpc_u64);
            let mut attempted_rpc_id: Option<u64> = None;
            let mut attempted_plan_collab = state.had_plan_collaboration_mode;
            state.pending_interrupt_on_turn_started = false;
            state.thread_observed_active_for_turn = false;
            state.pending_fallback_settlement = None;
            state.core.active_turn_message_ids = message_ids;
            if let Err(err) = state
                .dispatch_turn(
                    &turn_id,
                    &prompt,
                    TurnDelivery {
                        shim_idempotency_key: message_id.clone(),
                        delivery_receipt: delivery_receipt.as_ref(),
                        reused_rpc_id,
                        out_rpc_id: Some(&mut attempted_rpc_id),
                        out_next_plan_collab: Some(&mut attempted_plan_collab),
                        ..TurnDelivery::default()
                    },
                )
                .await
            {
                let dropped = std::mem::take(&mut state.core.active_turn_message_ids);
                if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                    state
                        .core
                        .uncertain_prompts
                        .record(UncertainPromptDispatch {
                            turn_id: turn_id.clone(),
                            message_id: message_id.clone(),
                            prompt,
                            message_ids: dropped.clone(),
                            rpc_key: None,
                            rpc_u64: attempted_rpc_id,
                            is_mid_turn_inject: false,
                            codex_next_had_plan_collab: attempted_plan_collab,
                        });
                }
                if let Some(ref receipt) = delivery_receipt {
                    crate::driver::reject_prompt_receipt_for_shim_err(receipt, &err);
                }
                if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                    emit_prompt_delivery(
                        &state.evt_tx,
                        &turn_id,
                        &dropped,
                        AgentMessageDeliveryStatus::Dropped,
                        None,
                    )
                    .await;
                    state.core.drop_queued_prompts(&state.evt_tx).await;
                    return false;
                }
                return true;
            }
            state.core.seen_prompt_ids.record(message_id.as_deref());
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
            let had_rpc_gates =
                !state.pending_approvals.is_empty() || !state.pending_questions.is_empty();
            state.cancel_pending_gates().await;
            let had_synthetic_gate = state.pending_synthetic_plan_gate.take().is_some();
            if let Some(nat_tid) = state.native_turn_id.clone() {
                state.pending_interrupt_on_turn_started = false;
                state.send_turn_interrupt(&nat_tid).await;
            } else if state.client_turn_id.is_some() {
                state.pending_interrupt_on_turn_started = true;
            } else if had_synthetic_gate || had_rpc_gates {
                let _ = state
                    .evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                    .await;
            }
        }
        DriverCommand::InterruptAndDrainQueue => {
            let had_rpc_gates =
                !state.pending_approvals.is_empty() || !state.pending_questions.is_empty();
            state.cancel_pending_gates().await;
            let had_synthetic_gate = state.pending_synthetic_plan_gate.take().is_some();
            if let Some(nat_tid) = state.native_turn_id.clone() {
                state.pending_interrupt_on_turn_started = false;
                state.send_turn_interrupt(&nat_tid).await;
            } else if state.client_turn_id.is_some() {
                state.pending_interrupt_on_turn_started = true;
            } else if let Some(next_q) = state.core.pop_next_queued_prompt() {
                if !state.dispatch_queued_turn(next_q, true).await {
                    return false;
                }
            } else if had_synthetic_gate || had_rpc_gates {
                let _ = state
                    .evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                    .await;
            }
        }
        DriverCommand::SetMode {
            mode: new_mode,
            ack,
        } => {
            state.apply_settings(Some(new_mode), None, None, None, ack);
        }
        DriverCommand::SetConfig {
            model,
            effort,
            fast_mode,
            ack,
        } => {
            state.apply_settings(None, model, effort, fast_mode, ack);
        }
        DriverCommand::UpdateSettings {
            mode: new_mode,
            model,
            effort,
            fast_mode,
            ack,
        } => {
            state.apply_settings(new_mode, model, effort, fast_mode, ack);
        }
        DriverCommand::ResolvePermission {
            request_id,
            decision,
            delivery_receipt,
        } => {
            if let Some(app) = state.pending_approvals.remove(&request_id) {
                let resp = json!({
                    "id": app.rpc_id,
                    "result": app.kind.response_result(decision.as_str())
                });
                let require_ack = delivery_receipt.is_some();
                if let Err(err) = crate::driver::write_permission_response_to_shim(
                    &state.shim,
                    &request_id,
                    decision.as_str(),
                    resp.to_string(),
                    require_ack,
                )
                .await
                {
                    state.pending_approvals.insert(request_id.clone(), app);
                    if let Some(receipt) = delivery_receipt {
                        receipt.confirm_err(format!(
                            "failed to write Codex permission response to child stdin: {err}"
                        ));
                    }
                } else {
                    state.core.resolved_perms.record(
                        app.rpc_id.to_string(),
                        app.source_shim_seq,
                        request_id.clone(),
                    );
                    if let Some(receipt) = delivery_receipt {
                        receipt.confirm_ok();
                    }
                    state.emit_post_gate_status().await;
                }
            } else if state.pending_synthetic_plan_gate.as_deref() == Some(request_id.as_str()) {
                state.pending_synthetic_plan_gate = None;
                if let Some(receipt) = delivery_receipt {
                    receipt.confirm_ok();
                }
                state.emit_post_gate_status().await;
            } else if let Some(receipt) = delivery_receipt {
                receipt.confirm_err(format!(
                    "permission request `{request_id}` not found in attached Codex driver"
                ));
            }
        }
        DriverCommand::ResolvePlanApproval {
            request_id,
            action,
            edited_plan_markdown,
            target_mode,
            delivery_receipt,
            ..
        } => {
            let has_rpc_app = state.pending_approvals.contains_key(&request_id);
            let is_synthetic =
                state.pending_synthetic_plan_gate.as_deref() == Some(request_id.as_str());
            if !has_rpc_app && !is_synthetic {
                if let Some(r) = delivery_receipt {
                    r.confirm_err(format!(
                        "plan approval `{request_id}` not found in attached Codex driver"
                    ));
                }
                return true;
            }
            if let Some(app) = state.pending_approvals.get(&request_id) {
                let has_edits = edited_plan_markdown
                    .as_deref()
                    .is_some_and(|s| !s.trim().is_empty());
                let wire_dec = match action {
                    orbit_protocol::PlanApprovalAction::ApproveAndBuild if !has_edits => "accept",
                    _ => "decline",
                };
                let resp = json!({
                    "id": app.rpc_id,
                    "result": { "decision": wire_dec }
                });
                if state.shim.write_stdin_line(resp.to_string()).await.is_err() {
                    if let Some(r) = delivery_receipt {
                        r.confirm_err("Codex shim stdin closed while sending plan approval");
                    }
                    return true;
                }
                state.pending_approvals.remove(&request_id);
                if matches!(action, orbit_protocol::PlanApprovalAction::ApproveAndBuild) {
                    if matches!(state.mode, SessionMode::Plan) {
                        state.had_plan_collaboration_mode = true;
                    }
                    state.mode = target_mode;
                }
                if let Some(r) = delivery_receipt {
                    r.confirm_ok();
                }
                state.emit_post_gate_status().await;
            } else if is_synthetic {
                state.pending_synthetic_plan_gate = None;
                if matches!(action, orbit_protocol::PlanApprovalAction::ApproveAndBuild) {
                    if matches!(state.mode, SessionMode::Plan) {
                        state.had_plan_collaboration_mode = true;
                    }
                    state.mode = target_mode;
                }
                if let Some(r) = delivery_receipt {
                    r.confirm_ok();
                }
                if matches!(action, orbit_protocol::PlanApprovalAction::Dismiss) {
                    if state.pending_approvals.is_empty()
                        && state.pending_questions.is_empty()
                        && let Some(next_q) = state.core.pop_next_queued_prompt()
                    {
                        if !state.dispatch_queued_turn(next_q, true).await {
                            return false;
                        }
                    } else {
                        state.emit_post_gate_status().await;
                    }
                }
            }
        }
        DriverCommand::AnswerQuestion {
            request_id,
            answers,
        } => {
            if let Some(pq) = state.pending_questions.remove(&request_id) {
                let mut ans_map = serde_json::Map::new();
                for (idx, qid) in pq.question_ids.iter().enumerate() {
                    let selected = answers.get(idx).cloned().unwrap_or_default();
                    ans_map.insert(qid.clone(), json!({ "answers": selected }));
                }
                let resp = json!({
                    "id": pq.rpc_id,
                    "result": { "answers": ans_map }
                });
                let _ = state.shim.write_stdin_line(resp.to_string()).await;
                state.emit_post_gate_status().await;
            }
        }
        DriverCommand::ConfirmUncertainPrompt {
            turn_id,
            message_id,
            dispatched_after_seq,
            receipt,
        } => {
            let active_fallback = state.active_turn_id_owned();
            match state
                .core
                .begin_confirm_uncertain_prompt(
                    &state.shim,
                    &state.evt_tx,
                    &turn_id,
                    &message_id,
                    dispatched_after_seq,
                    active_fallback.as_deref(),
                    receipt,
                )
                .await
            {
                ConfirmUncertainStep::Done => {}
                ConfirmUncertainStep::FatalExit => return false,
                ConfirmUncertainStep::PromoteAndFinish { dispatch, receipt } => {
                    state.promote_uncertain_prompt(dispatch).await;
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
