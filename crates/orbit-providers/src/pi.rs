//! Native Rust driver for Pi (`pi --mode rpc`) over `orbit shim` UDS.
//!
//! Runs Pi's headless JSONL RPC protocol inside a detached `orbit shim` process so
//! `orbit daemon` restarts never interrupt active Pi coding sessions.

use std::collections::HashMap;
use std::sync::atomic::Ordering;

use orbit_protocol::{AgentMessageDeliveryStatus, AgentStatus, SessionMode};
use orbit_shim::{ShimClient, spawn_detached_shim};
use serde_json::json;
use tokio::sync::mpsc;
use tracing::warn;

use crate::driver::{
    ActorRuntimeCore, DriverCommand, DriverEvent, PendingControlBatch, QueuedDriverPrompt,
    SessionLaunchConfig, UncertainPromptDispatch, UncertainWakeStep, emit_prompt_delivery,
    emit_turn_activated, emit_turn_running_dispatched, wait_deadline,
};

mod catalog;
mod commands;
mod extension_ui;
mod frames;
mod launch;
mod settings;
mod stream;
mod tools;
mod usage;

#[cfg(test)]
mod tests;

use commands::{build_pi_prompt_command_async, handle_pi_driver_command};
use extension_ui::{PendingExtensionRequest, restore_pending_extension_requests};
use frames::handle_pi_shim_step;
#[cfg(test)]
use launch::build_pi_spawn_spec;
use launch::{
    boot_pi_get_state, kill_and_wait_shim, try_build_pi_spawn_spec, write_pi_mcp_config_file,
};
pub use launch::{reap_snapshotted_pi_mcp_configs, snapshot_pi_mcp_config_files, spawn_pi_session};
use settings::{PiSettingEffect, apply_settled_pi_field};
use stream::PiStreamSegmentState;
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
        self.seg_state.finalize_all_messages(&self.evt_tx).await;
        let _ = self.evt_tx.send(DriverEvent::Exited { code: None }).await;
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
                let fresh_spec = match try_build_pi_spawn_spec(
                    &cfg,
                    false,
                    fresh_mcp_guard.as_ref().and_then(|g| g.path()),
                ) {
                    Ok(spec) => spec,
                    Err(e) => {
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                message: format!(
                                    "Pi startup failed: {first_err} (fresh launch spec failed: {e})"
                                ),
                                recoverable: false,
                            }))
                            .await;
                        return;
                    }
                };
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
