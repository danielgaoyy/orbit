//! Native Rust driver for OpenAI Codex (`codex app-server` JSON-RPC 2.0 + `~/.codex/auth.json` Wham Usage).

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::Ordering;

use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus, ProviderSubagentStatus,
    ReasoningEffort, SessionMode,
};
use orbit_shim::ShimFrame;
use serde_json::{Value, json};
use tokio::sync::mpsc;

use crate::attachments::build_codex_input_items_async;
use crate::driver::{
    ActorRuntimeCore, ConfirmUncertainStep, ControlCommandOutcome, ControlCommandReceipt,
    DeferredOpenSegments, DeferredPromptPriority, DriverCommand, DriverEvent, EofAttributionStep,
    FrameAttributionStep, FrameUncertainStep, NextShimFrameAction, QueuedDriverPrompt,
    ReattachSegmentGuard, SessionLaunchConfig, UncertainPreSendResolution, UncertainPromptDispatch,
    UncertainWakeStep, deferred_priority_for, emit_prompt_delivery, emit_turn_activated,
    emit_turn_running_dispatched, handle_query_write_status, wait_deadline,
};

mod account;
mod catalog;
mod dispatch;
mod launch;
mod notifications;
mod permissions;
mod requests;
mod subagents;
mod tools;
mod transfer;
mod usage;

pub use account::{
    CodexAccountIdentity, detect_codex_account_identity, probe_codex_quota,
    probe_codex_quota_in_dir, resolve_default_codex_home_dir,
};
pub use catalog::{
    codex_model_supports_fast_mode, fallback_codex_models, format_codex_display_name,
    probe_codex_models,
};
use dispatch::TurnDelivery;
pub(crate) use launch::resolve_default_codex_home;
pub use launch::spawn_codex_session;
use launch::{OpenedCodexThread, open_codex_thread};
use notifications::{
    CodexNotificationOutcome, PendingCodexFallbackSettlement, codex_notification_matches_thread,
    handle_codex_notification,
};
use permissions::{
    PendingCodexApproval, PendingCodexApprovalKind, PendingCodexQuestion,
    cancel_pending_codex_approvals_and_questions, emit_codex_post_gate_status,
    handle_codex_server_request,
};
use subagents::CodexCollabSubagentTracker;
pub use transfer::{CodexTransferReport, transfer_codex_rollout};
use usage::CodexTurnUsageTracker;

/// Preserves an actively running foreground turn while cold-reattach replays unconfirmed frames
/// from an earlier settled historical turn (R20-04).
struct SuspendedCodexLiveTurn {
    client_turn_id: String,
    native_turn_id: Option<String>,
    message_ids: Vec<String>,
    msg_accum: HashMap<String, String>,
    thought_accum: HashMap<String, String>,
    reattach_guard: crate::driver::ReattachSegmentGuard,
    deferred_open_segments: crate::driver::DeferredOpenSegments,
}

/// Restores open (`streaming == true`) assistant message accumulators & segment provenance for a
/// Codex turn entered during cold-reattach replay (R21-01 / R22-02), matching ACP & Pi.
fn hydrate_codex_turn_open_segments(
    msg_accum: &mut HashMap<String, String>,
    reattach_guard: &mut crate::driver::ReattachSegmentGuard,
    deferred_open_segments: &mut crate::driver::DeferredOpenSegments,
    turn_id: &str,
    boot_seq: u64,
    historical_open_segments: &mut HashMap<String, Vec<crate::driver::PersistedOpenSegment>>,
) {
    msg_accum.clear();
    reattach_guard.clear();
    deferred_open_segments.clear();
    let Some(open_segs) = historical_open_segments.remove(turn_id) else {
        return;
    };
    for seg in open_segs {
        if seg.item_id.is_empty() {
            continue;
        }
        if seg.covered_through_shim_seq > 0 {
            reattach_guard.insert_provenance(
                seg.item_id.clone(),
                crate::driver::OpenSegmentReattachProvenance {
                    covered_through_shim_seq: seg.covered_through_shim_seq,
                    first_source_shim_seq: seg.effective_first_seq(),
                    has_legacy_unsequenced: false,
                    ambiguous_ring_evicted_legacy: false,
                },
            );
        }
        if seg.effective_first_seq() > boot_seq {
            deferred_open_segments.insert(seg.item_id, seg.text);
            continue;
        }
        msg_accum.insert(seg.item_id, seg.text);
    }
}

struct CodexActorState {
    cfg: SessionLaunchConfig,
    shim: orbit_shim::ShimClient,
    evt_tx: mpsc::Sender<DriverEvent>,
    core: ActorRuntimeCore,
    next_id: u64,
    thread_id: String,
    mode: SessionMode,
    resolved_model: Option<String>,
    current_effort: Option<ReasoningEffort>,
    current_fast_mode: bool,
    service_tier_explicitly_controlled: bool,
    inject_handoff_on_next_prompt: bool,
    pending_handoff_context: Option<String>,
    native_turn_id: Option<String>,
    client_turn_id: Option<String>,
    msg_accum: HashMap<String, String>,
    thought_accum: HashMap<String, String>,
    reattach_guard: ReattachSegmentGuard,
    deferred_open_segments: DeferredOpenSegments,
    pending_proposed_plan: Option<String>,
    pending_synthetic_plan_gate: Option<String>,
    had_plan_collaboration_mode: bool,
    pending_approvals: HashMap<String, PendingCodexApproval>,
    pending_questions: HashMap<String, PendingCodexQuestion>,
    pending_gate_order: VecDeque<String>,
    pending_turn_start_rpc_id: Option<u64>,
    pending_interrupt_on_turn_started: bool,
    thread_observed_active_for_turn: bool,
    pending_fallback_settlement: Option<(tokio::time::Instant, PendingCodexFallbackSettlement)>,
    collab_subagents: CodexCollabSubagentTracker,
    usage_tracker: CodexTurnUsageTracker,
    suspended_live_turn: Option<SuspendedCodexLiveTurn>,
}

impl CodexActorState {
    fn active_turn_id_owned(&self) -> Option<String> {
        self.client_turn_id
            .clone()
            .or_else(|| self.native_turn_id.clone())
    }

    fn has_open_gates(&self) -> bool {
        !self.pending_approvals.is_empty()
            || !self.pending_questions.is_empty()
            || self.pending_synthetic_plan_gate.is_some()
    }

    async fn emit_post_gate_status(&mut self) {
        emit_codex_post_gate_status(
            &self.pending_approvals,
            &self.pending_questions,
            &self.pending_synthetic_plan_gate,
            &mut self.pending_gate_order,
            &self.client_turn_id,
            &self.evt_tx,
        )
        .await;
    }

    async fn cancel_pending_gates(&mut self) {
        cancel_pending_codex_approvals_and_questions(
            &self.shim,
            &mut self.pending_approvals,
            &mut self.pending_questions,
            &mut self.pending_gate_order,
        )
        .await;
    }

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

    async fn promote_uncertain_prompt(&mut self, u: UncertainPromptDispatch) {
        self.core.seen_prompt_ids.record(u.message_id.as_deref());
        self.had_plan_collaboration_mode = u.codex_next_had_plan_collab;
        self.pending_turn_start_rpc_id = u.rpc_u64;
        self.client_turn_id = Some(u.turn_id.clone());
        self.core.active_turn_message_ids = u.message_ids;
        self.msg_accum.clear();
        self.thought_accum.clear();
        emit_turn_running_dispatched(
            &self.evt_tx,
            &u.turn_id,
            u.message_id,
            &self.core.active_turn_message_ids,
        )
        .await;
    }

    async fn activate_already_dispatched_turn(&mut self, already: QueuedDriverPrompt) {
        self.pending_interrupt_on_turn_started = false;
        self.core.active_turn_is_historical_recovery = false;
        if self
            .suspended_live_turn
            .as_ref()
            .is_some_and(|s| s.client_turn_id == already.turn_id)
            && let Some(suspended) = self.suspended_live_turn.take()
        {
            self.client_turn_id = Some(suspended.client_turn_id);
            self.native_turn_id = suspended.native_turn_id;
            self.core.active_turn_message_ids = if !suspended.message_ids.is_empty() {
                suspended.message_ids
            } else {
                already.message_ids
            };
            self.msg_accum = suspended.msg_accum;
            self.thought_accum = suspended.thought_accum;
            self.reattach_guard = suspended.reattach_guard;
            self.deferred_open_segments = suspended.deferred_open_segments;
        } else {
            self.core.active_turn_message_ids = already.message_ids;
            self.client_turn_id = Some(already.turn_id.clone());
            hydrate_codex_turn_open_segments(
                &mut self.msg_accum,
                &mut self.reattach_guard,
                &mut self.deferred_open_segments,
                &already.turn_id,
                self.core.boot_seq,
                &mut self.core.historical_open_segments,
            );
            self.thought_accum.clear();
        }
        emit_turn_running_dispatched(
            &self.evt_tx,
            &already.turn_id,
            already.message_id,
            &self.core.active_turn_message_ids,
        )
        .await;
    }

    async fn restore_suspended_live_turn(&mut self, suspended: SuspendedCodexLiveTurn) {
        self.core.active_turn_is_historical_recovery = false;
        self.client_turn_id = Some(suspended.client_turn_id.clone());
        self.native_turn_id = suspended.native_turn_id;
        self.core.active_turn_message_ids = suspended.message_ids;
        self.msg_accum = suspended.msg_accum;
        self.thought_accum = suspended.thought_accum;
        self.reattach_guard = suspended.reattach_guard;
        self.deferred_open_segments = suspended.deferred_open_segments;
        emit_turn_activated(&self.evt_tx, &suspended.client_turn_id, None).await;
    }
}

#[cfg(test)]
async fn run_codex_actor(
    cfg: SessionLaunchConfig,
    shim: orbit_shim::ShimClient,
    is_reattached: bool,
    cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
) {
    Box::pin(run_codex_actor_with_readiness(
        cfg,
        shim,
        is_reattached,
        cmd_rx,
        evt_tx,
        None,
    ))
    .await;
}

async fn run_codex_actor_with_readiness(
    mut cfg: SessionLaunchConfig,
    mut shim: orbit_shim::ShimClient,
    is_reattached: bool,
    mut cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
    ready_tx: Option<tokio::sync::watch::Sender<crate::driver::DriverReadiness>>,
) {
    let mut rpc_registry =
        crate::driver::SessionRpcRegistry::from_session_config(&cfg, &shim, is_reattached);
    let (eff_sgen, _) = crate::driver::effective_shim_identity(&cfg, &shim, is_reattached);
    cfg.persisted_reattach_state.shim_generation_id = eff_sgen;
    let mut next_id: u64 = rpc_registry
        .initial_next_rpc_id(is_reattached, 1000, 2)
        .max(2) as u64;
    let mode = cfg.mode.clone();

    let pending_handoff_context = cfg.fallback_handoff_context.clone();
    let Some(OpenedCodexThread {
        thread_id,
        resolved_model,
        inject_handoff_on_next_prompt,
    }) = open_codex_thread(
        &cfg,
        &mut shim,
        is_reattached,
        &mut rpc_registry,
        &mut next_id,
        &evt_tx,
    )
    .await
    else {
        return;
    };
    let current_effort = cfg.effort;
    let current_fast_mode = cfg.fast_mode;
    let service_tier_explicitly_controlled = cfg.fast_mode;

    let _ = evt_tx
        .send(DriverEvent::SessionInitialized {
            persistence_ref: thread_id.clone(),
            model: if is_reattached {
                None
            } else {
                resolved_model.clone()
            },
        })
        .await;
    if !is_reattached || cfg.persisted_initializing {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
    }

    let client_turn_id: Option<String> = if is_reattached {
        cfg.persisted_active_turn_id.clone()
    } else {
        None
    };
    let mut msg_accum: HashMap<String, String> = HashMap::new();
    let mut reattach_guard = ReattachSegmentGuard::default();
    let mut deferred_open_segments = DeferredOpenSegments::default();
    if is_reattached {
        let reattach_boot_seq = crate::driver::resolve_reattach_replay_bounds(
            is_reattached,
            cfg.shim_after_seq,
            cfg.shim_seq_tracker.load(Ordering::Relaxed),
            shim.attach_ack_seq().unwrap_or(0),
        )
        .0;
        for (mid, text) in &cfg.persisted_open_assistant_segments {
            if !mid.is_empty() {
                let prov = cfg
                    .persisted_reattach_state
                    .open_segment_provenance
                    .get(mid);
                let is_ambig = prov.is_some_and(|p| p.ambiguous_ring_evicted_legacy);
                let first_seq = prov.map(|p| p.effective_first_seq()).unwrap_or(0);
                if !is_ambig && first_seq > reattach_boot_seq {
                    deferred_open_segments.insert(mid.clone(), text.clone());
                    continue;
                }
                if !is_ambig {
                    msg_accum.insert(mid.clone(), text.clone());
                }
            }
        }
        reattach_guard =
            ReattachSegmentGuard::new(&cfg.persisted_reattach_state.open_segment_provenance);
    }

    let pending_turn_start_rpc_id: Option<u64> = if is_reattached {
        client_turn_id
            .as_deref()
            .and_then(|tid| rpc_registry.prompt_rpc_for_turn(tid))
            .and_then(|k| k.strip_prefix("n:")?.parse::<u64>().ok())
    } else {
        None
    };

    let Some(mut core) = ActorRuntimeCore::init_for_session(
        "Codex",
        &cfg,
        &shim,
        is_reattached,
        rpc_registry,
        client_turn_id.as_deref(),
        &evt_tx,
    )
    .await
    else {
        return;
    };

    let mut pending_synthetic_plan_gate: Option<String> = None;
    let mut pending_approvals: HashMap<String, PendingCodexApproval> = HashMap::new();
    let mut pending_gate_order: VecDeque<String> = VecDeque::new();
    if is_reattached {
        for p in &cfg.persisted_reattach_state.persisted_pending_permissions {
            if p.resolved {
                core.resolved_perms.record(
                    p.provider_rpc_id_json.clone(),
                    p.source_shim_seq,
                    p.request_id.clone(),
                );
                continue;
            }
            let route: Value =
                serde_json::from_str(&p.provider_routing_json).unwrap_or(Value::Null);
            if route
                .get("synthetic_plan")
                .and_then(Value::as_bool)
                .unwrap_or(false)
            {
                pending_synthetic_plan_gate = Some(p.request_id.clone());
                if !pending_gate_order.contains(&p.request_id) {
                    pending_gate_order.push_back(p.request_id.clone());
                }
            } else if let Ok(rpc_id) = serde_json::from_str::<Value>(&p.provider_rpc_id_json)
                && (rpc_id.is_number() || rpc_id.is_string())
            {
                pending_approvals.insert(
                    p.request_id.clone(),
                    PendingCodexApproval {
                        rpc_id,
                        source_shim_seq: p.source_shim_seq,
                        kind: PendingCodexApprovalKind::from_routing(&route),
                    },
                );
                if !pending_gate_order.contains(&p.request_id) {
                    pending_gate_order.push_back(p.request_id.clone());
                }
            }
        }
    }

    let had_plan_collaboration_mode = matches!(mode, SessionMode::Plan);
    let thread_observed_active_for_turn = is_reattached && client_turn_id.is_some();

    let mut state = CodexActorState {
        cfg,
        shim,
        evt_tx,
        core,
        next_id,
        thread_id,
        mode,
        resolved_model,
        current_effort,
        current_fast_mode,
        service_tier_explicitly_controlled,
        inject_handoff_on_next_prompt,
        pending_handoff_context,
        native_turn_id: None,
        client_turn_id,
        msg_accum,
        thought_accum: HashMap::new(),
        reattach_guard,
        deferred_open_segments,
        pending_proposed_plan: None,
        pending_synthetic_plan_gate,
        had_plan_collaboration_mode,
        pending_approvals,
        pending_questions: HashMap::new(),
        pending_gate_order,
        pending_turn_start_rpc_id,
        pending_interrupt_on_turn_started: false,
        thread_observed_active_for_turn,
        pending_fallback_settlement: None,
        collab_subagents: CodexCollabSubagentTracker::default(),
        usage_tracker: CodexTurnUsageTracker::default(),
        suspended_live_turn: None,
    };

    // R15-01 / R16-01 / R17-01 / R20-01: Resume any already-dispatched follow-up turn ready at
    // `boot_seq` WITHOUT writing to stdin, or once replay finishes dispatch the highest-priority
    // persisted deferred prompt.
    if is_reattached
        && state.native_turn_id.is_none()
        && state.client_turn_id.is_none()
        && !state.has_open_gates()
    {
        if let Some(already) = state
            .core
            .reattach_router
            .pop_ready_at_boot(state.core.boot_seq)
        {
            state.activate_already_dispatched_turn(already).await;
        } else if !state.core.is_replaying()
            && !state.core.uncertain_prompts.has_new_turn()
            && let Some(next_q) = state.core.pop_next_queued_prompt()
            && !state.dispatch_queued_turn(next_q, true).await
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
            if state.suspended_live_turn.is_some()
                && (state.client_turn_id.is_none() || state.core.active_turn_is_historical_recovery)
                && let Some(suspended) = state.suspended_live_turn.take()
            {
                state.restore_suspended_live_turn(suspended).await;
            }
            if state.core.boot_deferred_drain_pending {
                state.core.boot_deferred_drain_pending = false;
                if state.native_turn_id.is_none()
                    && state.client_turn_id.is_none()
                    && !state.has_open_gates()
                    && !state.core.reattach_router.has_pending_turns()
                    && let Some(next_q) = state.core.pop_next_queued_prompt()
                    && !state.dispatch_queued_turn(next_q, true).await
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
        let uncertain_wake_at = state.core.sync_uncertain_wake_deadline(
            state.client_turn_id.is_none() && state.native_turn_id.is_none(),
        );
        let fallback_dl = state.pending_fallback_settlement.as_ref().map(|(d, _)| *d);

        tokio::select! {
            _ = wait_deadline(fallback_dl), if fallback_dl.is_some() && state.core.can_accept_commands() => {
                if let Some((_, settlement)) = state.pending_fallback_settlement.take()
                    && (state.client_turn_id.is_some() || state.native_turn_id.is_some())
                {
                    match settlement {
                        PendingCodexFallbackSettlement::Idle if state.has_open_gates() => {}
                        PendingCodexFallbackSettlement::Idle => {
                            let tid = state.active_turn_id_owned();
                            state.core.emit_settled_active_turn(tid.as_deref(), &state.evt_tx).await;
                            state.native_turn_id = None;
                            state.client_turn_id = None;
                            state.pending_turn_start_rpc_id = None;
                            state.pending_interrupt_on_turn_started = false;
                            state.thread_observed_active_for_turn = false;
                            state.collab_subagents
                                .settle_all_running(ProviderSubagentStatus::Completed, &state.evt_tx)
                                .await;
                            if !state.core.active_turn_is_historical_recovery
                                && let Some(usage_evt) = state.usage_tracker.finalize_turn(&Value::Null)
                            {
                                let _ = state.evt_tx.send(usage_evt).await;
                            }
                            let _ = state.evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                .await;
                            if state.pending_synthetic_plan_gate.is_none()
                                && !state.core.reattach_router.has_pending_turns()
                                && let Some(next_q) = state.core.pop_next_queued_prompt()
                                && !state.dispatch_queued_turn(next_q, true).await
                            {
                                break;
                            }
                        }
                        PendingCodexFallbackSettlement::Error(err_msg) => {
                            state.cancel_pending_gates().await;
                            let tid = state.active_turn_id_owned();
                            state.core.emit_settled_active_turn(tid.as_deref(), &state.evt_tx).await;
                            state.native_turn_id = None;
                            state.client_turn_id = None;
                            state.pending_turn_start_rpc_id = None;
                            state.pending_interrupt_on_turn_started = false;
                            state.thread_observed_active_for_turn = false;
                            state.collab_subagents
                                .settle_all_running(ProviderSubagentStatus::Failed, &state.evt_tx)
                                .await;
                            let _ = state.evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                    message: err_msg,
                                    recoverable: true,
                                }))
                                .await;
                        }
                    }
                }
            }
            _ = wait_deadline(uncertain_wake_at), if uncertain_wake_at.is_some() => {
                match state.core.step_uncertain_wake(&state.shim, &state.evt_tx).await {
                    UncertainWakeStep::Done => {}
                    UncertainWakeStep::FatalExit => break,
                    UncertainWakeStep::Promote { dispatch, drain_after } => {
                        state.promote_uncertain_prompt(dispatch).await;
                        if drain_after
                            && !state.core.drain_pending_attribution("wake", None, None, &state.evt_tx).await
                        {
                            break;
                        }
                    }
                    UncertainWakeStep::DispatchQueued(next_q) => {
                        let _ = state.dispatch_queued_turn(next_q, false).await;
                    }
                }
            }
            maybe_cmd = cmd_rx.recv(), if state.core.can_accept_commands() => {
                let Some(cmd) = maybe_cmd else { break; };
                if !handle_codex_driver_command(&mut state, cmd).await {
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
                if !handle_codex_shim_step(&mut state, maybe_frame, reattach_ready_before_rx).await {
                    break;
                }
            }
        }
    }
}

async fn handle_codex_driver_command(state: &mut CodexActorState, cmd: DriverCommand) -> bool {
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

async fn handle_codex_shim_step(
    state: &mut CodexActorState,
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
                    state.promote_uncertain_prompt(u).await;
                }
                return true;
            }
            EofAttributionStep::ProceedExit {
                promote_before_drop,
            } => {
                if let Some(u) = promote_before_drop {
                    state.promote_uncertain_prompt(u).await;
                }
                state
                    .collab_subagents
                    .settle_all_running(ProviderSubagentStatus::Failed, &state.evt_tx)
                    .await;
                let active_tid = state.active_turn_id_owned();
                state
                    .core
                    .drop_all_pending_and_active_prompts(active_tid.as_deref(), &state.evt_tx)
                    .await;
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
            state.promote_uncertain_prompt(dispatch).await;
            return state
                .core
                .drain_pending_attribution("frame", Some(frame), None, &state.evt_tx)
                .await;
        }
    };
    let frame_seq = frame.seq();
    if !matches!(frame, ShimFrame::StdoutLine { .. }) {
        state
            .core
            .begin_frame_boundary(frame_seq, &state.evt_tx)
            .await;
    }
    match frame {
        ShimFrame::StdoutLine { line, .. } => {
            handle_codex_stdout_line(state, line, frame_seq).await
        }
        ShimFrame::Exited { code } => {
            let sub_term = if code.is_some_and(|c| c != 0) {
                ProviderSubagentStatus::Failed
            } else {
                ProviderSubagentStatus::Completed
            };
            state
                .collab_subagents
                .settle_all_running(sub_term, &state.evt_tx)
                .await;
            let active_tid = state.active_turn_id_owned();
            state
                .core
                .drop_all_pending_and_active_prompts(active_tid.as_deref(), &state.evt_tx)
                .await;
            let _ = state.evt_tx.send(DriverEvent::Exited { code }).await;
            state.core.flush_frame_boundary_if_safe(&state.evt_tx).await;
            false
        }
        _ => true,
    }
}

async fn handle_codex_stdout_line(
    state: &mut CodexActorState,
    mut line: String,
    frame_seq: Option<u64>,
) -> bool {
    let parsed_pre = serde_json::from_str::<Value>(&line).ok();
    if state.client_turn_id.is_none()
        && state.native_turn_id.is_none()
        && state.core.uncertain_prompts.has_new_turn()
        && let Some(ref val_pre) = parsed_pre
    {
        let rpc_id_pre = val_pre.get("id").and_then(|v| v.as_u64());
        let method_pre = val_pre.get("method").and_then(|v| v.as_str());
        let needs_frame_attr = (rpc_id_pre.is_some() && method_pre.is_some())
            || (rpc_id_pre.is_none()
                && method_pre.is_some_and(|m| m.starts_with("turn/") || m.starts_with("item/"))
                && codex_notification_matches_thread(&val_pre["params"], &state.thread_id));
        if needs_frame_attr {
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
                    state.promote_uncertain_prompt(dispatch).await;
                }
                FrameUncertainStep::Proceed(restored) => {
                    line = restored;
                }
            }
        }
    }
    let _ = line;
    state
        .core
        .begin_frame_boundary(frame_seq, &state.evt_tx)
        .await;
    if let Some(switched) = state.core.reattach_router.take_turn_for_frame(
        state.core.pending_frame_boundary,
        state.client_turn_id.as_deref(),
    ) {
        let already = switched.prompt;
        if switched.historical_recovery {
            if !state.core.active_turn_is_historical_recovery
                && let Some(live_tid) = state.client_turn_id.take()
            {
                state.suspended_live_turn = Some(SuspendedCodexLiveTurn {
                    client_turn_id: live_tid,
                    native_turn_id: state.native_turn_id.take(),
                    message_ids: std::mem::take(&mut state.core.active_turn_message_ids),
                    msg_accum: std::mem::take(&mut state.msg_accum),
                    thought_accum: std::mem::take(&mut state.thought_accum),
                    reattach_guard: std::mem::take(&mut state.reattach_guard),
                    deferred_open_segments: std::mem::take(&mut state.deferred_open_segments),
                });
            }
            state.pending_interrupt_on_turn_started = false;
            state.core.active_turn_is_historical_recovery = true;
            state.core.active_turn_message_ids = already.message_ids;
            state.client_turn_id = Some(already.turn_id.clone());
            hydrate_codex_turn_open_segments(
                &mut state.msg_accum,
                &mut state.reattach_guard,
                &mut state.deferred_open_segments,
                &already.turn_id,
                state.core.boot_seq,
                &mut state.core.historical_open_segments,
            );
            state.thought_accum.clear();
            emit_turn_activated(&state.evt_tx, &already.turn_id, already.message_id).await;
        } else {
            state.activate_already_dispatched_turn(already).await;
        }
    }
    let Some(val) = parsed_pre else {
        return true;
    };
    let raw_rpc_id = val
        .get("id")
        .filter(|v| v.is_number() || v.is_string())
        .cloned();
    let rpc_id = raw_rpc_id.as_ref().and_then(Value::as_u64);
    let method = val.get("method").and_then(|v| v.as_str());

    if let (Some(id_val), Some(m)) = (raw_rpc_id, method) {
        state.pending_fallback_settlement = None;
        handle_codex_server_request(
            &id_val,
            m,
            &val["params"],
            &state.mode,
            &state.client_turn_id,
            state.core.pending_frame_boundary,
            &state.core.tool_cache,
            &state.shim,
            &mut state.pending_approvals,
            &mut state.pending_questions,
            &mut state.pending_gate_order,
            &state.core.resolved_perms,
            &state.evt_tx,
        )
        .await;
    } else if rpc_id.is_none()
        && val.get("id").is_none_or(Value::is_null)
        && let Some(m) = method
    {
        if m == "serverRequest/resolved"
            && codex_notification_matches_thread(&val["params"], &state.thread_id)
            && let Some(req_rpc_id) = val["params"]
                .get("requestId")
                .or_else(|| val["params"].get("request_id"))
                .filter(|v| v.is_number() || v.is_string())
        {
            let before_a = state.pending_approvals.len();
            let before_q = state.pending_questions.len();
            state
                .pending_approvals
                .retain(|_, app| &app.rpc_id != req_rpc_id);
            state
                .pending_questions
                .retain(|_, pq| &pq.rpc_id != req_rpc_id);
            if state.pending_approvals.len() != before_a
                || state.pending_questions.len() != before_q
            {
                state.emit_post_gate_status().await;
            }
            return true;
        }
        if m == "turn/completed"
            && codex_notification_matches_thread(&val["params"], &state.thread_id)
        {
            if !state.core.active_turn_is_historical_recovery {
                state.cancel_pending_gates().await;
            }
            let tid = state.active_turn_id_owned();
            state
                .core
                .emit_settled_active_turn(tid.as_deref(), &state.evt_tx)
                .await;
        }
        let has_open_gates = state.has_open_gates();
        let notif_outcome = handle_codex_notification(
            &state.cfg.agent_id,
            &state.thread_id,
            m,
            &val["params"],
            &state.mode,
            state.core.active_turn_is_historical_recovery,
            has_open_gates,
            state.core.pending_frame_boundary,
            &mut state.native_turn_id,
            &mut state.client_turn_id,
            &mut state.thread_observed_active_for_turn,
            &mut state.pending_fallback_settlement,
            &mut state.collab_subagents,
            &mut state.msg_accum,
            &mut state.thought_accum,
            &mut state.reattach_guard,
            &mut state.deferred_open_segments,
            &mut state.core.tool_cache,
            &mut state.pending_proposed_plan,
            &mut state.pending_synthetic_plan_gate,
            &mut state.pending_gate_order,
            &mut state.usage_tracker,
            &state.evt_tx,
        )
        .await;
        if m == "turn/started"
            && codex_notification_matches_thread(&val["params"], &state.thread_id)
            && state.pending_interrupt_on_turn_started
            && let Some(nat_tid) = state.native_turn_id.clone()
        {
            state.pending_interrupt_on_turn_started = false;
            state.send_turn_interrupt(&nat_tid).await;
        }
        if let CodexNotificationOutcome::ReadSubagent(child) = notif_outcome {
            if !state.core.active_turn_is_historical_recovery && state.core.can_resume_control_now()
            {
                state.read_subagent_items(&child).await;
            }
        } else if notif_outcome == CodexNotificationOutcome::ThreadClosed {
            if !state.core.active_turn_is_historical_recovery {
                state.cancel_pending_gates().await;
            }
            let tid = state.active_turn_id_owned();
            state
                .core
                .emit_settled_active_turn(tid.as_deref(), &state.evt_tx)
                .await;
            state.native_turn_id = None;
            state.client_turn_id = None;
            state.pending_turn_start_rpc_id = None;
            state.pending_interrupt_on_turn_started = false;
            state.thread_observed_active_for_turn = false;
            state.pending_fallback_settlement = None;
            state.core.drop_queued_prompts(&state.evt_tx).await;
            let _ = state
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Error {
                    message: "Codex thread closed unexpectedly".into(),
                    recoverable: true,
                }))
                .await;
        } else if notif_outcome == CodexNotificationOutcome::TurnCompleted {
            let was_historical_recovery =
                std::mem::take(&mut state.core.active_turn_is_historical_recovery);
            let replay_still_pending = state.core.is_replay_still_pending(was_historical_recovery);
            state.pending_interrupt_on_turn_started = false;
            state.pending_turn_start_rpc_id = None;
            state.thread_observed_active_for_turn = false;
            state.pending_fallback_settlement = None;
            state.core.active_turn_message_ids.clear();
            state.reattach_guard.clear();
            state.deferred_open_segments.clear();
            if state.pending_synthetic_plan_gate.is_none()
                && let Some(already) = state
                    .core
                    .reattach_router
                    .pop_ready_on_turn_end(state.core.pending_frame_boundary)
            {
                state.activate_already_dispatched_turn(already).await;
            } else if was_historical_recovery
                && !state.core.reattach_router.has_pending_turns()
                && let Some(suspended) = state.suspended_live_turn.take()
            {
                state.restore_suspended_live_turn(suspended).await;
            } else if state.pending_synthetic_plan_gate.is_none()
                && !replay_still_pending
                && let Some(next_q) = state.core.pop_next_queued_prompt()
                && !state.dispatch_queued_turn(next_q, true).await
            {
                return false;
            }
        }
    } else if let Some(rid) = rpc_id
        && method.is_none()
    {
        if state.receive_subagent_items(rid, &val).await {
            return true;
        }
        let rpc_key = crate::driver::RpcId::Num(rid as i64).as_key();
        let is_known_control_resp = state
            .core
            .rpc_registry
            .consume_control_rpc(&rpc_key, state.core.pending_frame_boundary)
            .await;
        if !is_known_control_resp
            && state.pending_turn_start_rpc_id.is_none()
            && state.client_turn_id.is_none()
            && let Some(u) = state.core.uncertain_prompts.take_by_rpc_u64(rid)
        {
            state.promote_uncertain_prompt(u).await;
        }
        let is_turn_start_resp = !is_known_control_resp
            && state.pending_turn_start_rpc_id.is_some()
            && state.pending_turn_start_rpc_id == Some(rid);
        if is_turn_start_resp {
            state.pending_turn_start_rpc_id = None;
            state
                .core
                .rpc_registry
                .mark_rpc_resolved(&rpc_key, state.core.pending_frame_boundary)
                .await;
        }
        if let Some(err) = val.get("error").filter(|v| !v.is_null()) {
            let msg = err
                .get("message")
                .and_then(|v| v.as_str())
                .unwrap_or("Codex RPC error")
                .to_string();
            if is_turn_start_resp {
                let failed_tid = state.client_turn_id.take();
                state.native_turn_id = None;
                state.pending_interrupt_on_turn_started = false;
                state.thread_observed_active_for_turn = false;
                state.pending_fallback_settlement = None;
                state.msg_accum.clear();
                state.thought_accum.clear();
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
                if state.pending_synthetic_plan_gate.is_none()
                    && let Some(next_q) = state.core.pop_next_queued_prompt()
                {
                    if !state.dispatch_queued_turn(next_q, true).await {
                        return false;
                    }
                } else {
                    let _ = state
                        .evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Error {
                            message: msg,
                            recoverable: true,
                        }))
                        .await;
                }
            } else if !msg.contains("no active turn") {
                let _ = state
                    .evt_tx
                    .send(DriverEvent::Notice {
                        level: "error".into(),
                        message: msg,
                    })
                    .await;
            }
        } else if is_turn_start_resp
            && state.native_turn_id.is_none()
            && let Some(tid) = val.pointer("/result/turn/id").and_then(|v| v.as_str())
        {
            state.native_turn_id = Some(tid.to_string());
            state.thread_observed_active_for_turn = true;
            state.pending_fallback_settlement = None;
            if state.pending_interrupt_on_turn_started {
                state.pending_interrupt_on_turn_started = false;
                state.send_turn_interrupt(tid).await;
            }
        }
    }
    true
}

#[cfg(test)]
mod tests;
