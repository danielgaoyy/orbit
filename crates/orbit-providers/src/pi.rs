//! Native Rust driver for Pi (`pi --mode rpc`) over `orbit shim` UDS.
//!
//! Runs Pi's headless JSONL RPC protocol inside a detached `orbit shim` process so
//! `orbit daemon` restarts never interrupt active Pi coding sessions.

use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::Ordering;

use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus, SessionMode, ToolCallStatus,
};
use orbit_shim::{ShimClient, ShimFrame, spawn_detached_shim};
use serde_json::{Value, json};
use tokio::sync::mpsc;
use tracing::{debug, warn};

use crate::attachments::build_pi_prompt_payload_async;
use crate::driver::{
    ActorRuntimeCore, ConfirmUncertainStep, ControlCommandOutcome, DeferredPromptPriority,
    DriverCommand, DriverEvent, EofAttributionStep, FrameAttributionStep, FrameUncertainStep,
    NextShimFrameAction, PendingControlBatch, PromptOrigin, QueuedDriverPrompt,
    SessionLaunchConfig, UncertainPreSendResolution, UncertainPromptDispatch, UncertainWakeStep,
    deferred_priority_for, emit_prompt_delivery, emit_turn_activated, emit_turn_running_dispatched,
    handle_query_write_status, wait_deadline,
};

mod catalog;
mod extension_ui;
mod launch;
mod settings;
mod stream;
mod tools;
mod usage;

#[cfg(test)]
mod tests;

use extension_ui::{PendingExtensionRequest, restore_pending_extension_requests};
use launch::{
    boot_pi_get_state, build_pi_spawn_spec, kill_and_wait_shim, write_pi_mcp_config_file,
};
pub use launch::{reap_snapshotted_pi_mcp_configs, snapshot_pi_mcp_config_files, spawn_pi_session};
use settings::{PiSettingEffect, apply_settled_pi_field};
use stream::PiStreamSegmentState;
use tools::map_pi_tool_detail;
use usage::PiTurnUsageAccumulator;

pub use catalog::{
    fallback_pi_models, parse_pi_list_models_output, pi_thinking_level, probe_pi_models,
};

/// Preserves an actively running foreground turn and its live streaming accumulators while
/// cold-reattach replays unconfirmed frames from an earlier settled historical turn (R20-04).
struct SuspendedPiLiveTurn {
    turn_id: String,
    message_ids: Vec<String>,
    seg_state: PiStreamSegmentState,
    turn_usage: PiTurnUsageAccumulator,
}

fn prepend_handoff_context(ctx: Option<String>, prompt: &str) -> String {
    let Some(ctx) = ctx.filter(|c| !c.trim().is_empty()) else {
        return prompt.to_string();
    };
    if prompt.contains("[Prior Conversation Context in this Workspace]") {
        return prompt.to_string();
    }
    format!("{ctx}\n\n{prompt}")
}

async fn build_pi_prompt_command_async(
    cmd_id: &str,
    cmd_type: &str,
    prompt: &str,
    attachments_dir: Option<&Path>,
) -> String {
    if cmd_type == "prompt" && prompt.trim() == "/compact" {
        return json!({"id":cmd_id,"type":"compact"}).to_string();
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

async fn finalize_and_emit_unexpected_exit(
    seg_state: &mut PiStreamSegmentState,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    seg_state.finalize_all_messages(evt_tx).await;
    let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
}

struct PiActorState {
    cfg: SessionLaunchConfig,
    shim: ShimClient,
    evt_tx: mpsc::Sender<DriverEvent>,
    core: ActorRuntimeCore,
    next_cmd_id: u64,
    mode: SessionMode,
    active_pi_provider: Option<String>,
    inject_handoff_on_next_prompt: bool,
    pending_handoff_context: Option<String>,
    active_turn_id: Option<String>,
    seg_state: PiStreamSegmentState,
    turn_usage: PiTurnUsageAccumulator,
    pending_ext_reqs: HashMap<String, PendingExtensionRequest>,
    suspended_live_turn: Option<SuspendedPiLiveTurn>,
    pending_control_batches: HashMap<String, PendingControlBatch<PiSettingEffect>>,
}

impl PiActorState {
    fn next_pi_cmd_id(&mut self) -> String {
        let id = format!("pi_cmd_{}", self.next_cmd_id);
        self.next_cmd_id += 1;
        id
    }

    async fn finalize_and_unexpected_exit(&mut self) {
        finalize_and_emit_unexpected_exit(&mut self.seg_state, &self.evt_tx).await;
    }

    async fn send_abort(&mut self) -> bool {
        let cmd_id = self.next_pi_cmd_id();
        let abort_line = json!({ "id": cmd_id, "type": "abort" }).to_string();
        self.shim.write_stdin_line(abort_line).await.is_ok()
    }

    async fn promote_uncertain_prompt(
        &mut self,
        u: UncertainPromptDispatch,
        cur_frame_seq: Option<u64>,
    ) {
        self.core.seen_prompt_ids.record(u.message_id.as_deref());
        self.active_turn_id = Some(u.turn_id.clone());
        self.core.active_turn_message_ids = u.message_ids;
        self.seg_state.reset_for_turn(&u.turn_id);
        self.seg_state.current_frame_seq = cur_frame_seq;
        self.turn_usage = PiTurnUsageAccumulator::default();
        emit_turn_running_dispatched(
            &self.evt_tx,
            &u.turn_id,
            u.message_id,
            &self.core.active_turn_message_ids,
        )
        .await;
    }

    async fn activate_already_dispatched_turn(
        &mut self,
        already: QueuedDriverPrompt,
        frame_seq: Option<u64>,
        hydrate_open_segments: bool,
    ) {
        self.core.active_turn_is_historical_recovery = false;
        if self
            .suspended_live_turn
            .as_ref()
            .is_some_and(|s| s.turn_id == already.turn_id)
            && let Some(mut suspended) = self.suspended_live_turn.take()
        {
            suspended.seg_state.current_frame_seq = frame_seq;
            self.active_turn_id = Some(suspended.turn_id);
            self.core.active_turn_message_ids = if !suspended.message_ids.is_empty() {
                suspended.message_ids
            } else {
                already.message_ids
            };
            self.seg_state = suspended.seg_state;
            self.turn_usage = suspended.turn_usage;
        } else {
            self.active_turn_id = Some(already.turn_id.clone());
            self.core.active_turn_message_ids = already.message_ids;
            let step_seq = self
                .core
                .historical_turn_steps
                .get(&already.turn_id)
                .copied()
                .unwrap_or(0);
            self.seg_state
                .reset_for_turn_with_step(&already.turn_id, step_seq);
            self.turn_usage = PiTurnUsageAccumulator::default();
            if hydrate_open_segments {
                self.seg_state.hydrate_turn_open_segments(
                    &already.turn_id,
                    self.core.boot_seq,
                    &mut self.core.historical_open_segments,
                );
            }
            if frame_seq.is_some() {
                self.seg_state.current_frame_seq = frame_seq;
            }
        }
        emit_turn_running_dispatched(
            &self.evt_tx,
            &already.turn_id,
            already.message_id,
            &self.core.active_turn_message_ids,
        )
        .await;
    }

    async fn restore_suspended_live_turn(
        &mut self,
        mut suspended: SuspendedPiLiveTurn,
        frame_seq: Option<u64>,
    ) {
        if frame_seq.is_some() {
            suspended.seg_state.current_frame_seq = frame_seq;
        }
        self.core.active_turn_is_historical_recovery = false;
        self.active_turn_id = Some(suspended.turn_id.clone());
        self.core.active_turn_message_ids = suspended.message_ids;
        self.seg_state = suspended.seg_state;
        self.turn_usage = suspended.turn_usage;
        emit_turn_activated(&self.evt_tx, &suspended.turn_id, None).await;
    }

    /// Dispatches a queued prompt to Pi. Returns `false` if the actor must break & exit.
    async fn dispatch_queued_prompt(
        &mut self,
        next_q: QueuedDriverPrompt,
        fatal_on_any_err: bool,
    ) -> bool {
        let cmd_id = self.next_pi_cmd_id();
        let line = build_pi_prompt_command_async(
            &cmd_id,
            "prompt",
            &next_q.prompt,
            self.cfg.attachments_dir.as_deref(),
        )
        .await;
        if let Err(err) = crate::driver::write_prompt_to_shim(
            &self.shim,
            line,
            next_q.message_id.clone(),
            Some(next_q.turn_id.clone()),
        )
        .await
        {
            emit_prompt_delivery(
                &self.evt_tx,
                &next_q.turn_id,
                &next_q.message_ids,
                AgentMessageDeliveryStatus::Dropped,
                None,
            )
            .await;
            if fatal_on_any_err {
                self.core.drop_queued_prompts(&self.evt_tx).await;
                self.finalize_and_unexpected_exit().await;
                return false;
            }
            if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                self.finalize_and_unexpected_exit().await;
                return false;
            }
            return true;
        }
        self.active_turn_id = Some(next_q.turn_id.clone());
        self.core.active_turn_message_ids = next_q.message_ids;
        self.seg_state.reset_for_turn(&next_q.turn_id);
        self.turn_usage = PiTurnUsageAccumulator::default();
        emit_turn_running_dispatched(
            &self.evt_tx,
            &next_q.turn_id,
            next_q.message_id,
            &self.core.active_turn_message_ids,
        )
        .await;
        true
    }
}

#[cfg(all(test, unix))]
async fn run_pi_actor(
    cfg: SessionLaunchConfig,
    shim: ShimClient,
    is_reattached: bool,
    cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
) {
    Box::pin(run_pi_actor_with_readiness(
        cfg,
        shim,
        is_reattached,
        cmd_rx,
        evt_tx,
        None,
    ))
    .await;
}

async fn run_pi_actor_with_readiness(
    cfg: SessionLaunchConfig,
    mut shim: ShimClient,
    is_reattached: bool,
    mut cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
    ready_tx: Option<tokio::sync::watch::Sender<crate::driver::DriverReadiness>>,
) {
    let mut rpc_registry =
        crate::driver::SessionRpcRegistry::from_session_config(&cfg, &shim, is_reattached);
    let mut next_cmd_id: u64 = rpc_registry
        .initial_next_rpc_id(is_reattached, 100_000, 1)
        .max(1) as u64;
    let mut inject_handoff_on_next_prompt = false;
    let pending_handoff_context = cfg.fallback_handoff_context.clone();

    let (persistence_ref, current_model, active_pi_provider) = if is_reattached {
        let inferred_provider = cfg
            .model
            .as_deref()
            .and_then(|m| m.split_once('/'))
            .map(|(p, _)| p.trim().to_string())
            .filter(|p| !p.is_empty());
        (
            cfg.resume_session_id
                .clone()
                .unwrap_or_else(|| format!("pi_{}", cfg.agent_id)),
            cfg.model.clone(),
            inferred_provider,
        )
    } else {
        match boot_pi_get_state(&cfg, &mut shim, &mut next_cmd_id, &mut rpc_registry).await {
            Ok(boot) => (boot.persistence_ref, boot.model, boot.active_provider),
            Err(first_err) if cfg.resume_session_id.is_some() => {
                warn!(
                    agent_id = %cfg.agent_id,
                    resume_session_id = ?cfg.resume_session_id,
                    error = %first_err,
                    "Pi session resume failed; restarting fresh Pi session with handoff context"
                );
                kill_and_wait_shim(&mut shim).await;
                cfg.shim_seq_tracker.store(0, Ordering::Relaxed);
                let mut fresh_mcp_guard = match cfg.mcp_spec {
                    Some(ref mcp) => {
                        match write_pi_mcp_config_file(&cfg.runtime_dir, &cfg.agent_id, mcp) {
                            Ok(guard) => Some(guard),
                            Err(e) => {
                                let _ = evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                        message: format!(
                                            "Pi startup failed: {first_err} (fresh MCP config failed: {e})"
                                        ),
                                        recoverable: false,
                                    }))
                                    .await;
                                return;
                            }
                        }
                    }
                    None => None,
                };
                let fresh_spec = build_pi_spawn_spec(
                    &cfg,
                    false,
                    fresh_mcp_guard.as_ref().and_then(|g| g.path()),
                );
                match spawn_detached_shim(&cfg.orbit_exe, &cfg.shim_socket, &fresh_spec).await {
                    Ok(mut fresh_shim) => {
                        if let Some(ref mut guard) = fresh_mcp_guard {
                            guard.disarm();
                        }
                        rpc_registry.reset_for_fresh_shim(&fresh_shim);
                        next_cmd_id = 1;
                        match boot_pi_get_state(
                            &cfg,
                            &mut fresh_shim,
                            &mut next_cmd_id,
                            &mut rpc_registry,
                        )
                        .await
                        {
                            Ok(boot) => {
                                shim = fresh_shim;
                                inject_handoff_on_next_prompt = true;
                                let _ = evt_tx
                                    .send(DriverEvent::Notice {
                                        level: "info".into(),
                                        message: "Previous Pi session could not be resumed; started a fresh session with recent conversation context.".into(),
                                    })
                                    .await;
                                (boot.persistence_ref, boot.model, boot.active_provider)
                            }
                            Err(e) => {
                                kill_and_wait_shim(&mut fresh_shim).await;
                                let _ = evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                        message: format!(
                                            "Pi startup failed: {first_err} (fresh fallback: {e})"
                                        ),
                                        recoverable: false,
                                    }))
                                    .await;
                                return;
                            }
                        }
                    }
                    Err(e) => {
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                message: format!(
                                    "Pi startup failed: {first_err} (fresh shim failed: {e})"
                                ),
                                recoverable: false,
                            }))
                            .await;
                        return;
                    }
                }
            }
            Err(err) => {
                warn!(agent_id = %cfg.agent_id, error = %err, "Pi RPC boot failed");
                kill_and_wait_shim(&mut shim).await;
                let _ = evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                        message: format!("Pi RPC boot failed: {err}"),
                        recoverable: false,
                    }))
                    .await;
                return;
            }
        }
    };

    let _ = evt_tx
        .send(DriverEvent::SessionInitialized {
            persistence_ref,
            model: if is_reattached { None } else { current_model },
        })
        .await;
    if !is_reattached || cfg.persisted_initializing {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
    }

    let mode = cfg.mode.clone();
    let active_turn_id: Option<String> = if is_reattached {
        cfg.persisted_active_turn_id.clone()
    } else {
        None
    };
    let mut seg_state = PiStreamSegmentState::default();
    if let Some(ref tid) = active_turn_id {
        seg_state.reset_for_turn_with_step(tid, cfg.persisted_turn_step_seq);
    }
    if is_reattached {
        let reattach_boot_seq = crate::driver::resolve_reattach_replay_bounds(
            is_reattached,
            cfg.shim_after_seq,
            cfg.shim_seq_tracker.load(Ordering::Relaxed),
            shim.attach_ack_seq().unwrap_or(0),
        )
        .0;
        seg_state.hydrate_live_open_segments(
            &cfg.persisted_open_assistant_segments,
            &cfg.persisted_reattach_state.open_segment_provenance,
            reattach_boot_seq,
        );
    }

    let Some(mut core) = ActorRuntimeCore::init_for_session(
        "Pi",
        &cfg,
        &shim,
        is_reattached,
        rpc_registry,
        active_turn_id.as_deref(),
        &evt_tx,
    )
    .await
    else {
        return;
    };

    let pending_ext_reqs = if is_reattached {
        restore_pending_extension_requests(
            &cfg.persisted_reattach_state.persisted_pending_permissions,
            &mut core.resolved_perms,
        )
    } else {
        HashMap::new()
    };

    let mut state = PiActorState {
        cfg,
        shim,
        evt_tx,
        core,
        next_cmd_id,
        mode,
        active_pi_provider,
        inject_handoff_on_next_prompt,
        pending_handoff_context,
        active_turn_id,
        seg_state,
        turn_usage: PiTurnUsageAccumulator::default(),
        pending_ext_reqs,
        suspended_live_turn: None,
        pending_control_batches: HashMap::new(),
    };

    // R15-01 / R16-01 / R17-01 / R20-01: Resume any already-dispatched follow-up turn ready at
    // `boot_seq` WITHOUT writing to stdin, or once replay finishes dispatch the highest-priority
    // persisted deferred prompt.
    if is_reattached && state.active_turn_id.is_none() && state.pending_ext_reqs.is_empty() {
        if let Some(already) = state
            .core
            .reattach_router
            .pop_ready_at_boot(state.core.boot_seq)
        {
            state
                .activate_already_dispatched_turn(already, None, false)
                .await;
        } else if !state.core.is_replaying()
            && !state.core.uncertain_prompts.has_new_turn()
            && let Some(next_q) = state.core.pop_next_queued_prompt()
            && !state.dispatch_queued_prompt(next_q, true).await
        {
            return;
        }
    }

    if let Some(ref tx) = ready_tx {
        let _ = tx.send(crate::driver::DriverReadiness::Ready);
    }

    loop {
        state.core.flush_frame_boundary_if_safe(&state.evt_tx).await;
        if !state.core.is_replaying() {
            let prov_ref = &mut state.active_pi_provider;
            state
                .core
                .reconcile_reattach_control_if_due(&state.shim, &state.evt_tx, |tf, tv| {
                    apply_settled_pi_field(prov_ref, tf, tv)
                })
                .await;
            if state.suspended_live_turn.is_some()
                && (state.active_turn_id.is_none() || state.core.active_turn_is_historical_recovery)
            {
                if state.core.active_turn_is_historical_recovery {
                    if let Some(prev_tid) = state.active_turn_id.as_ref() {
                        state
                            .core
                            .historical_turn_steps
                            .insert(prev_tid.clone(), state.seg_state.step_seq);
                    }
                    state.seg_state.finalize_all_messages(&state.evt_tx).await;
                }
                if let Some(suspended) = state.suspended_live_turn.take() {
                    state.restore_suspended_live_turn(suspended, None).await;
                }
            }
            if state.core.boot_deferred_drain_pending {
                state.core.boot_deferred_drain_pending = false;
                if state.active_turn_id.is_none()
                    && state.pending_ext_reqs.is_empty()
                    && !state.core.reattach_router.has_pending_turns()
                    && let Some(next_q) = state.core.pop_next_queued_prompt()
                    && !state.dispatch_queued_prompt(next_q, true).await
                {
                    break;
                }
            }
        }
        let Some(reattach_ready_before_rx) = state
            .core
            .check_reattach_ready_before_rx(&state.shim, &state.evt_tx)
            .await
        else {
            break;
        };
        let reattach_retry_at = state.core.reattach_control_reconcile.retry_deadline();
        let uncertain_wake_at = state
            .core
            .sync_uncertain_wake_deadline(state.active_turn_id.is_none());
        let settlement_retry_at = state.core.sync_settlement_retry_deadline();

        tokio::select! {
            _ = wait_deadline(reattach_retry_at), if reattach_retry_at.is_some() => {}
            _ = wait_deadline(uncertain_wake_at), if uncertain_wake_at.is_some() => {
                match state.core.step_uncertain_wake(&state.shim, &state.evt_tx).await {
                    UncertainWakeStep::Done => {}
                    UncertainWakeStep::FatalExit => break,
                    UncertainWakeStep::Promote { dispatch, drain_after } => {
                        let cur_seq = state.seg_state.current_frame_seq;
                        state.promote_uncertain_prompt(dispatch, cur_seq).await;
                        if drain_after
                            && !state.core.drain_pending_attribution("wake", None, None, &state.evt_tx).await
                        {
                            break;
                        }
                    }
                    UncertainWakeStep::DispatchQueued(next_q) => {
                        if !state.dispatch_queued_prompt(next_q, false).await {
                            break;
                        }
                    }
                }
            }
            maybe_cmd = cmd_rx.recv(), if state.core.can_accept_commands() => {
                let Some(cmd) = maybe_cmd else { break; };
                if !handle_pi_driver_command(&mut state, cmd).await {
                    break;
                }
            }
            maybe_frame = async {
                if !state.core.ready_replay_frames.is_empty() || reattach_ready_before_rx {
                    None
                } else {
                    state.shim.rx.recv().await
                }
            } => {
                if !handle_pi_shim_step(&mut state, maybe_frame, reattach_ready_before_rx).await {
                    break;
                }
            }
            _ = wait_deadline(settlement_retry_at), if settlement_retry_at.is_some() => {
                let prov_ref = &mut state.active_pi_provider;
                state
                    .core
                    .retry_failed_control_settlements(&state.shim, &state.evt_tx, |tf, tv| {
                        apply_settled_pi_field(prov_ref, tf, tv)
                    })
                    .await;
            }
        }
    }
}

async fn handle_pi_driver_command(state: &mut PiActorState, cmd: DriverCommand) -> bool {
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
            let will_steer_immediately = matches!(behavior, ActiveTurnBehavior::Steer)
                && state.active_turn_id.is_some()
                && !has_pending_gates;
            let priority = deferred_priority_for(behavior, origin);
            if !will_dispatch_immediately && !will_steer_immediately {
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

            if state.active_turn_id.is_some() || has_pending_gates {
                let blocking_tid_opt = state.active_turn_id.clone();
                match behavior {
                    ActiveTurnBehavior::Steer => {
                        if has_pending_gates || state.active_turn_id.is_none() {
                            let steer_prio = if origin == PromptOrigin::Human {
                                DeferredPromptPriority::HumanSteer
                            } else {
                                DeferredPromptPriority::Queue
                            };
                            state
                                .core
                                .enqueue_prompt(
                                    &state.evt_tx,
                                    steer_prio,
                                    QueuedDriverPrompt {
                                        turn_id,
                                        prompt: effective_prompt,
                                        message_ids,
                                        message_id,
                                    },
                                    blocking_tid_opt,
                                    None,
                                    false,
                                )
                                .await;
                            return true;
                        }
                        let blocking_tid = state
                            .active_turn_id
                            .clone()
                            .unwrap_or_else(|| turn_id.clone());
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
                                    .drop_all_pending_and_active_prompts(
                                        Some(&blocking_tid),
                                        &state.evt_tx,
                                    )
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
                    ActiveTurnBehavior::Queue => {
                        state
                            .core
                            .enqueue_prompt(
                                &state.evt_tx,
                                DeferredPromptPriority::Queue,
                                QueuedDriverPrompt {
                                    turn_id,
                                    prompt: effective_prompt,
                                    message_ids,
                                    message_id,
                                },
                                blocking_tid_opt,
                                None,
                                false,
                            )
                            .await;
                        return true;
                    }
                    ActiveTurnBehavior::Interrupt => {
                        state.cancel_pending_ext_reqs().await;
                        if state.active_turn_id.is_some() {
                            if !state.send_abort().await {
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
                            state
                                .core
                                .enqueue_prompt(
                                    &state.evt_tx,
                                    DeferredPromptPriority::InterruptReplacement,
                                    QueuedDriverPrompt {
                                        turn_id,
                                        prompt: effective_prompt,
                                        message_ids,
                                        message_id,
                                    },
                                    blocking_tid_opt,
                                    None,
                                    false,
                                )
                                .await;
                            return true;
                        }
                    }
                }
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

async fn handle_pi_shim_step(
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
    mut line: String,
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
                FrameUncertainStep::Promote {
                    dispatch,
                    line: restored,
                } => {
                    line = restored;
                    state.promote_uncertain_prompt(dispatch, frame_seq).await;
                }
                FrameUncertainStep::Proceed(restored) => {
                    line = restored;
                }
            }
        }
    }
    let _ = line;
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
        let _ = state
            .evt_tx
            .send(DriverEvent::Notice {
                level: "compaction".into(),
                message: "Context compacted".into(),
            })
            .await;
        let _ = state
            .evt_tx
            .send(DriverEvent::ContextTelemetry {
                prompt_tokens: 0,
                context_window_tokens: None,
            })
            .await;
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
        "tool_execution_start" | "tool_execution_update" => {
            if ev_type == "tool_execution_start" {
                state.seg_state.finalize_active_message(&state.evt_tx).await;
                state.seg_state.clear_active_thought();
            }
            let call_id = val
                .get("toolCallId")
                .and_then(Value::as_str)
                .unwrap_or("pi_tool")
                .to_string();
            let tool_name = val
                .get("toolName")
                .and_then(Value::as_str)
                .unwrap_or("tool");
            let result_val = (ev_type == "tool_execution_update")
                .then(|| val.get("partialResult"))
                .flatten();
            let detail = map_pi_tool_detail(
                tool_name,
                val.get("args"),
                result_val,
                state.core.tool_cache.get(&call_id),
            );
            state
                .core
                .tool_cache
                .insert(call_id.clone(), detail.clone());
            let _ = state
                .evt_tx
                .send(DriverEvent::ToolCall {
                    call_id,
                    status: ToolCallStatus::Running,
                    detail,
                    background_task: None,
                })
                .await;
        }
        "tool_execution_end" => {
            let call_id = val
                .get("toolCallId")
                .and_then(Value::as_str)
                .unwrap_or("pi_tool")
                .to_string();
            let tool_name = val
                .get("toolName")
                .and_then(Value::as_str)
                .unwrap_or("tool");
            let is_error = val.get("isError").and_then(Value::as_bool).unwrap_or(false);
            let prev = state.core.tool_cache.complete(&call_id);
            let detail =
                map_pi_tool_detail(tool_name, val.get("args"), val.get("result"), prev.as_ref());
            let _ = state
                .evt_tx
                .send(DriverEvent::ToolCall {
                    call_id,
                    status: if is_error {
                        ToolCallStatus::Failed
                    } else {
                        ToolCallStatus::Completed
                    },
                    detail,
                    background_task: None,
                })
                .await;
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
                let _ = state
                    .evt_tx
                    .send(DriverEvent::Notice {
                        level: "compaction".into(),
                        message,
                    })
                    .await;
                let _ = state
                    .evt_tx
                    .send(DriverEvent::ContextTelemetry {
                        prompt_tokens: 0,
                        context_window_tokens: None,
                    })
                    .await;
            }
        }
        "extension_ui_request" => {
            state.handle_extension_ui_request(&val).await;
        }
        _ => {}
    }
    true
}
