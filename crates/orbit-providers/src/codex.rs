//! Native Rust driver for OpenAI Codex (`codex app-server` JSON-RPC 2.0 + `~/.codex/auth.json` Wham Usage).

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::atomic::Ordering;

use orbit_protocol::{
    AgentMessageDeliveryStatus, AgentStatus, ProviderSubagentStatus, ReasoningEffort, SessionMode,
};
use orbit_shim::ShimFrame;
use serde_json::Value;
use tokio::sync::mpsc;

use crate::driver::{
    ActorRuntimeCore, DeferredOpenSegments, DriverCommand, DriverEvent, EofAttributionStep,
    FrameAttributionStep, FrameUncertainStep, NextShimFrameAction, QueuedDriverPrompt,
    ReattachSegmentGuard, SessionLaunchConfig, UncertainPromptDispatch, UncertainWakeStep,
    emit_prompt_delivery, emit_turn_activated, emit_turn_running_dispatched, wait_deadline,
};

mod account;
mod catalog;
mod commands;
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
use commands::handle_codex_driver_command;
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
    pending_active_turn_probe_rpc_id: Option<u64>,
    pending_interrupt_on_turn_started: bool,
    pending_native_steer_turn_ids: HashSet<String>,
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

    async fn promote_uncertain_prompt(&mut self, u: UncertainPromptDispatch) {
        self.core.seen_prompt_ids.record(u.message_id.as_deref());
        self.had_plan_collaboration_mode = u.codex_next_had_plan_collab;
        self.pending_turn_start_rpc_id = u.rpc_u64;
        self.pending_active_turn_probe_rpc_id = None;
        self.pending_native_steer_turn_ids.clear();
        self.native_turn_id = None;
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

    pub(super) async fn probe_active_native_turn_id_if_needed(&mut self) {
        if self.native_turn_id.is_some()
            || self.client_turn_id.is_none()
            || self.pending_turn_start_rpc_id.is_some()
            || self.pending_active_turn_probe_rpc_id.is_some()
            || self.core.active_turn_is_historical_recovery
            || !self.core.can_resume_control_now()
            || self.thread_id.is_empty()
            || self.thread_id == "unknown"
        {
            return;
        }
        let mut next = self.next_id.max(1) as i64;
        let Ok(id) = self.core.rpc_registry.reserve_rpc_id(&mut next).await else {
            return;
        };
        self.next_id = next.max(1) as u64;
        let req_id = id.max(1) as u64;
        let request = serde_json::json!({
            "id": req_id,
            "method": "thread/turns/list",
            "params": {
                "threadId": self.thread_id,
                "limit": 1,
                "sortDirection": "desc",
                "itemsView": "notLoaded"
            }
        });
        if self
            .shim
            .write_stdin_line(request.to_string())
            .await
            .is_ok()
        {
            self.pending_active_turn_probe_rpc_id = Some(req_id);
        }
    }

    async fn receive_active_turn_probe(&mut self, rid: u64, response: &Value) -> bool {
        if self.pending_active_turn_probe_rpc_id != Some(rid) {
            return false;
        }
        self.pending_active_turn_probe_rpc_id = None;
        if self.core.active_turn_is_historical_recovery
            || self.client_turn_id.is_none()
            || self.native_turn_id.is_some()
            || response.get("error").is_some_and(|v| !v.is_null())
        {
            return true;
        }
        let Some(turn) = response.pointer("/result/data/0") else {
            return true;
        };
        if turn.get("status").and_then(Value::as_str) != Some("inProgress") {
            return true;
        }
        if let Some(tid) = turn
            .get("id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            self.native_turn_id = Some(tid.to_string());
            self.thread_observed_active_for_turn = true;
            self.pending_fallback_settlement = None;
            self.on_native_turn_id_bound(tid).await;
        }
        true
    }

    async fn maybe_recover_native_turn_id_from_params(&mut self, params: &Value) {
        if self.core.active_turn_is_historical_recovery
            || self.client_turn_id.is_none()
            || self.native_turn_id.is_some()
            || self.pending_turn_start_rpc_id.is_some()
            || !codex_notification_matches_thread(params, &self.thread_id)
        {
            return;
        }
        if let Some(tid) = notifications::codex_params_turn_id(params) {
            self.native_turn_id = Some(tid.to_string());
            self.thread_observed_active_for_turn = true;
            self.pending_fallback_settlement = None;
            self.on_native_turn_id_bound(tid).await;
        }
    }

    pub(super) async fn on_native_turn_id_bound(&mut self, nat_tid: &str) {
        self.pending_active_turn_probe_rpc_id = None;
        if !self.core.active_turn_is_historical_recovery
            && let Some(ref ctid) = self.client_turn_id
        {
            let _ = self
                .evt_tx
                .send(DriverEvent::NativeTurnBound {
                    turn_id: ctid.clone(),
                    native_turn_id: nat_tid.to_string(),
                })
                .await;
        }
        if self.pending_interrupt_on_turn_started {
            self.pending_interrupt_on_turn_started = false;
            self.pending_native_steer_turn_ids.clear();
            self.send_turn_interrupt(nat_tid).await;
            return;
        }
        if !self.core.active_turn_is_historical_recovery
            && self.core.can_resume_control_now()
            && !self.has_open_gates()
            && !self.pending_native_steer_turn_ids.is_empty()
        {
            self.flush_pending_native_steers(nat_tid).await;
        }
    }

    async fn flush_pending_native_steers(&mut self, active_nat_tid: &str) {
        let mut remaining = VecDeque::with_capacity(self.core.pending_human_steers.len());
        let mut to_steer = Vec::new();
        while let Some(q) = self.core.pending_human_steers.pop_front() {
            if self.pending_native_steer_turn_ids.remove(&q.turn_id) {
                to_steer.push(q);
            } else {
                remaining.push_back(q);
            }
        }
        self.core.pending_human_steers = remaining;
        for q in to_steer {
            self.send_native_turn_steer(
                active_nat_tid,
                q.prompt,
                q.message_id,
                q.message_ids,
                None,
            )
            .await;
        }
    }

    async fn activate_already_dispatched_turn(&mut self, already: QueuedDriverPrompt) {
        self.pending_interrupt_on_turn_started = false;
        self.pending_active_turn_probe_rpc_id = None;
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
            self.native_turn_id = None;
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
    let native_turn_id = if is_reattached && client_turn_id.is_some() {
        cfg.persisted_reattach_state
            .persisted_native_turn_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
    } else {
        None
    };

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
        native_turn_id,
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
        pending_active_turn_probe_rpc_id: None,
        pending_interrupt_on_turn_started: false,
        pending_native_steer_turn_ids: HashSet::new(),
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
                            state.pending_active_turn_probe_rpc_id = None;
                            state.pending_interrupt_on_turn_started = false;
                            state.pending_native_steer_turn_ids.clear();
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
                            state.pending_active_turn_probe_rpc_id = None;
                            state.pending_interrupt_on_turn_started = false;
                            state.pending_native_steer_turn_ids.clear();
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
        state
            .maybe_recover_native_turn_id_from_params(&val["params"])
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
        let prev_native_turn_id = state.native_turn_id.clone();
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
        {
            if state.native_turn_id != prev_native_turn_id
                && let Some(nat_tid) = state.native_turn_id.clone()
            {
                state.on_native_turn_id_bound(&nat_tid).await;
            } else if state.pending_interrupt_on_turn_started
                && let Some(nat_tid) = state.native_turn_id.clone()
            {
                state.pending_interrupt_on_turn_started = false;
                state.pending_native_steer_turn_ids.clear();
                state.send_turn_interrupt(&nat_tid).await;
            }
        } else if !matches!(m, "turn/completed" | "thread/closed" | "thread/started") {
            state
                .maybe_recover_native_turn_id_from_params(&val["params"])
                .await;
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
            state.pending_active_turn_probe_rpc_id = None;
            state.pending_interrupt_on_turn_started = false;
            state.pending_native_steer_turn_ids.clear();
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
            state.pending_active_turn_probe_rpc_id = None;
            state.pending_native_steer_turn_ids.clear();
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
        if state.receive_active_turn_probe(rid, &val).await {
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
                state.pending_active_turn_probe_rpc_id = None;
                state.pending_interrupt_on_turn_started = false;
                state.pending_native_steer_turn_ids.clear();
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
            state.on_native_turn_id_bound(tid).await;
        }
    }
    true
}

#[cfg(test)]
mod tests;
