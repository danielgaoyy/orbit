//! Shared provider actor state (`ActorRuntimeCore`) and canonical workflow helpers used by all 5
//! shim-backed provider actors (`acp`, `pi`, `codex`, `claude`, `antigravity`).

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use orbit_protocol::{ActiveTurnBehavior, AgentMessageDeliveryStatus, SessionMode, ToolCallDetail};
use orbit_shim::{ShimClient, ShimFrame};
use tokio::sync::mpsc;

use super::attribution::{
    ConfirmUncertainOutcome, PendingAttributionBuffer, PendingBufferCheck,
    ReattachJournalRingMerger, ReplaySpillQueue, UncertainFrameResolution,
    UncertainPreSendResolution, UncertainPromptDispatch, UncertainPromptTracker,
    check_pending_attribution_buffer, check_pending_attribution_buffer_throttled,
    emit_reattach_merge_failure, resolve_confirm_uncertain_prompt,
    resolve_uncertain_prompt_for_frame, resolve_uncertain_prompt_for_new_send,
};
use super::control_ops::{
    ReattachControlReconcileState, reconcile_reattach_control_ops, retry_failed_control_settlements,
};
use super::reattach::{
    ReattachReplayRouter, effective_reattach_earliest_seq,
    hydrate_persisted_deferred_prompts_with_settlement, resolve_reattach_replay_bounds,
};
use super::receipts::{
    ConfirmUncertainPromptReceipt, PromptDeliveryReceipt, PromptMessageIdDeduper,
    ResolvedPermissionTracker, WriteStatusQueryReceipt,
};
use super::rpc_registry::SessionRpcRegistry;
use super::runtime::{
    ActorDeadline, NextShimFrameAction, ToolCallCache, check_reattach_ready_before_rx,
    drain_pending_attribution_or_fail_closed, drop_all_pending_and_active_prompts,
    flush_pending_frame_boundary_if_safe, has_any_queued_prompt, pop_next_queued_prompt,
    push_pending_attribution_or_fail_closed, resolve_next_shim_frame,
};
use super::types::{
    DeferredPromptPriority, DriverEvent, FailedControlSettlement, PersistedOpenSegment,
    PromptOrigin, QueuedDriverPrompt, SessionLaunchConfig, emit_dropped_queued_prompts,
    emit_prompt_delivery, emit_shim_frame_begin, emit_shim_frame_boundary,
};

/// Maps `(ActiveTurnBehavior, PromptOrigin)` to Orbit's canonical `DeferredPromptPriority`.
pub(crate) fn deferred_priority_for(
    behavior: ActiveTurnBehavior,
    origin: PromptOrigin,
) -> DeferredPromptPriority {
    if matches!(behavior, ActiveTurnBehavior::Interrupt) {
        DeferredPromptPriority::InterruptReplacement
    } else if origin == PromptOrigin::Human && matches!(behavior, ActiveTurnBehavior::Steer) {
        DeferredPromptPriority::HumanSteer
    } else {
        DeferredPromptPriority::Queue
    }
}

/// Resolves an in-band `DriverCommand::QueryWriteStatus` against the live shim connection.
pub(crate) async fn handle_query_write_status(
    shim: &ShimClient,
    keys: &[String],
    receipt: WriteStatusQueryReceipt,
) {
    let res = shim
        .query_write_status_in_band(keys, Duration::from_millis(500))
        .await
        .ok();
    receipt.resolve(res);
}

/// Outcome of `ActorRuntimeCore::begin_confirm_uncertain_prompt`.
pub(crate) enum ConfirmUncertainStep {
    Done,
    PromoteAndFinish {
        dispatch: UncertainPromptDispatch,
        receipt: Option<ConfirmUncertainPromptReceipt>,
    },
    FatalExit,
}

/// Outcome of `ActorRuntimeCore::step_uncertain_wake`.
pub(crate) enum UncertainWakeStep {
    Done,
    Promote {
        dispatch: UncertainPromptDispatch,
        drain_after: bool,
    },
    DispatchQueued(QueuedDriverPrompt),
    FatalExit,
}

/// Outcome of `ActorRuntimeCore::step_eof_pending_attribution`.
pub(crate) enum EofAttributionStep {
    ContinueReplay {
        promote: Option<UncertainPromptDispatch>,
    },
    ProceedExit {
        promote_before_drop: Option<UncertainPromptDispatch>,
    },
}

/// Outcome of `ActorRuntimeCore::step_frame_pending_attribution`.
pub(crate) enum FrameAttributionStep {
    Proceed(ShimFrame),
    HandledContinue,
    PromoteAndDrain {
        dispatch: UncertainPromptDispatch,
        frame: ShimFrame,
    },
    FatalExit,
}

/// Outcome of `ActorRuntimeCore::resolve_frame_uncertain_prompt`.
pub(crate) enum FrameUncertainStep {
    Proceed(String),
    Promote {
        dispatch: UncertainPromptDispatch,
        line: String,
    },
    DeferredContinue,
    FatalExit,
}

/// Shared runtime state consolidated across all 5 shim-backed provider actors (`acp`, `pi`,
/// `codex`, `claude`, `antigravity`).
pub(crate) struct ActorRuntimeCore {
    pub(crate) provider_label: String,
    pub(crate) agent_id: String,
    pub(crate) shim_socket: PathBuf,
    pub(crate) shim_generation_id: String,
    pub(crate) shim_seq_tracker: Arc<AtomicU64>,
    pub(crate) rpc_registry: SessionRpcRegistry,
    pub(crate) tool_cache: ToolCallCache<ToolCallDetail>,
    pub(crate) resolved_perms: ResolvedPermissionTracker,
    pub(crate) pending_human_steers: VecDeque<QueuedDriverPrompt>,
    pub(crate) pending_prompts: VecDeque<QueuedDriverPrompt>,
    pub(crate) pending_interrupt_replacement: Option<QueuedDriverPrompt>,
    pub(crate) active_turn_message_ids: Vec<String>,
    pub(crate) seen_prompt_ids: PromptMessageIdDeduper,
    pub(crate) uncertain_prompts: UncertainPromptTracker,
    pub(crate) pending_attribution_frames: PendingAttributionBuffer,
    pub(crate) ready_replay_frames: ReplaySpillQueue,
    pub(crate) reattach_merger: ReattachJournalRingMerger,
    pub(crate) reattach_router: ReattachReplayRouter,
    pub(crate) failed_control_settlements: Vec<FailedControlSettlement>,
    pub(crate) reattach_control_reconcile: ReattachControlReconcileState,
    pub(crate) historical_open_segments: HashMap<String, Vec<PersistedOpenSegment>>,
    pub(crate) historical_turn_steps: HashMap<String, u64>,
    pub(crate) is_offline_replay: bool,
    pub(crate) boot_seq: u64,
    pub(crate) last_seen_frame_seq: u64,
    pub(crate) pending_frame_boundary: Option<u64>,
    pub(crate) active_turn_is_historical_recovery: bool,
    pub(crate) boot_deferred_drain_pending: bool,
    pub(crate) uncertain_wake_deadline: ActorDeadline,
    pub(crate) failed_settlement_deadline: ActorDeadline,
}

impl ActorRuntimeCore {
    /// Initializes all shared reattach/attribution/queue/control-reconcile state for a provider
    /// actor, emitting the initial `ShimFrameBoundary(boot_seq)` or fail-closed merge error +
    /// `Exited` (returning `None` so the actor exits cleanly).
    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn init_for_session(
        provider_label: impl Into<String>,
        cfg: &SessionLaunchConfig,
        shim: &ShimClient,
        is_reattached: bool,
        rpc_registry: SessionRpcRegistry,
        active_turn_id: Option<&str>,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) -> Option<Self> {
        let provider_label = provider_label.into();
        let mut seen_prompt_ids = PromptMessageIdDeduper::default();
        let mut uncertain_prompts = UncertainPromptTracker::default();
        let pending_attribution_frames =
            PendingAttributionBuffer::for_session_config(cfg, shim, is_reattached);
        if is_reattached {
            for u in &cfg.persisted_reattach_state.in_flight_prompts {
                uncertain_prompts.push(u.clone());
            }
        }
        let ack_latest_seq = if is_reattached {
            shim.attach_ack_seq().unwrap_or(0).max(
                cfg.persisted_reattach_state
                    .persisted_attribution_dedup_through_seq,
            )
        } else {
            0
        };
        let (boot_seq, _) = resolve_reattach_replay_bounds(
            is_reattached,
            cfg.shim_after_seq,
            cfg.shim_seq_tracker.load(Ordering::Relaxed),
            ack_latest_seq,
        );
        let reattach_merger = match ReattachJournalRingMerger::from_reattach_state(
            is_reattached,
            &cfg.persisted_reattach_state.persisted_attribution_journals,
            boot_seq,
            shim.earliest_buffered_seq(),
            shim.attach_ack_seq().unwrap_or(0),
        ) {
            Ok(m) => m.with_required_frame_digests(
                cfg.persisted_reattach_state.required_frame_digests.clone(),
            ),
            Err(err) => {
                tracing::warn!(
                    agent_id = %cfg.agent_id,
                    provider = %provider_label,
                    error = %err,
                    "Persisted attribution journal failed validation at boot (fail-closed)"
                );
                emit_reattach_merge_failure(
                    evt_tx,
                    &err,
                    &cfg.persisted_reattach_state.shim_generation_id,
                    shim.shim_instance_id(),
                    boot_seq.saturating_add(1),
                )
                .await;
                let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                return None;
            }
        };

        let mut pending_human_steers = VecDeque::new();
        let mut pending_prompts = VecDeque::new();
        let mut pending_interrupt_replacement = None;
        let effective_earliest_seq = effective_reattach_earliest_seq(
            shim.earliest_buffered_seq(),
            cfg.persisted_reattach_state
                .persisted_attribution_earliest_seq,
        );
        let reattach_router = if is_reattached {
            hydrate_persisted_deferred_prompts_with_settlement(
                &cfg.persisted_deferred_prompts,
                shim.dispatched_prompts(),
                &cfg.persisted_reattach_state.extra_dispatched_prompts,
                &cfg.persisted_settled_turn_ids,
                &cfg.persisted_reattach_state.settled_within_confirmed_cursor,
                active_turn_id,
                boot_seq,
                effective_earliest_seq,
                ack_latest_seq,
                cfg.persisted_reattach_state
                    .persisted_status_settled_at_boot,
                cfg.persisted_reattach_state.max_settled_shim_seq,
                &cfg.persisted_reattach_state
                    .active_pending_dispatch_turn_ids,
                &mut seen_prompt_ids,
                &mut pending_interrupt_replacement,
                &mut pending_human_steers,
                &mut pending_prompts,
            )
        } else {
            ReattachReplayRouter::default()
        };
        let boot_deferred_drain_pending = is_reattached && reattach_router.is_replaying(boot_seq);
        emit_shim_frame_boundary(evt_tx, boot_seq).await;

        Some(Self {
            provider_label,
            agent_id: cfg.agent_id.clone(),
            shim_socket: cfg.shim_socket.clone(),
            shim_generation_id: cfg.persisted_reattach_state.shim_generation_id.clone(),
            shim_seq_tracker: Arc::clone(&cfg.shim_seq_tracker),
            rpc_registry,
            tool_cache: ToolCallCache::default(),
            resolved_perms: ResolvedPermissionTracker::default(),
            pending_human_steers,
            pending_prompts,
            pending_interrupt_replacement,
            active_turn_message_ids: Vec::new(),
            seen_prompt_ids,
            uncertain_prompts,
            pending_attribution_frames,
            ready_replay_frames: ReplaySpillQueue::default(),
            reattach_merger,
            reattach_router,
            failed_control_settlements: Vec::new(),
            reattach_control_reconcile: ReattachControlReconcileState::new(is_reattached),
            historical_open_segments: cfg
                .persisted_reattach_state
                .persisted_historical_open_segments
                .clone(),
            historical_turn_steps: cfg
                .persisted_reattach_state
                .persisted_turn_step_seqs
                .clone(),
            is_offline_replay: cfg.persisted_reattach_state.offline_replay_shim.is_some(),
            boot_seq,
            last_seen_frame_seq: boot_seq,
            pending_frame_boundary: None,
            active_turn_is_historical_recovery: false,
            boot_deferred_drain_pending,
            uncertain_wake_deadline: ActorDeadline::new(Duration::from_millis(250)),
            failed_settlement_deadline: ActorDeadline::new(Duration::from_millis(350)),
        })
    }

    pub(crate) fn is_replaying(&self) -> bool {
        self.reattach_router.is_replaying(self.last_seen_frame_seq)
    }

    pub(crate) fn can_accept_commands(&self) -> bool {
        !self.is_replaying() && self.ready_replay_frames.is_empty()
    }

    pub(crate) fn can_resume_control_now(&self) -> bool {
        !self.is_offline_replay && !self.is_replaying() && self.ready_replay_frames.is_empty()
    }

    pub(crate) fn is_replay_still_pending(&self, was_historical_recovery: bool) -> bool {
        self.reattach_router.has_pending_turns()
            || (was_historical_recovery
                && self
                    .pending_frame_boundary
                    .is_some_and(|s| s < self.reattach_router.reattach_latest_seq()))
    }

    pub(crate) fn pop_next_queued_prompt(&mut self) -> Option<QueuedDriverPrompt> {
        pop_next_queued_prompt(
            &mut self.pending_interrupt_replacement,
            &mut self.pending_human_steers,
            &mut self.pending_prompts,
        )
    }

    pub(crate) fn has_any_queued_prompt(&self) -> bool {
        has_any_queued_prompt(
            &self.pending_interrupt_replacement,
            &self.pending_human_steers,
            &self.pending_prompts,
        )
    }

    pub(crate) fn sync_uncertain_wake_deadline(
        &mut self,
        is_idle_without_active_turn: bool,
    ) -> Option<tokio::time::Instant> {
        let active = is_idle_without_active_turn
            && self.ready_replay_frames.is_empty()
            && self.uncertain_prompts.has_new_turn()
            && (self.has_any_queued_prompt() || !self.pending_attribution_frames.is_empty());
        self.uncertain_wake_deadline.sync(active)
    }

    pub(crate) fn sync_settlement_retry_deadline(&mut self) -> Option<tokio::time::Instant> {
        self.failed_settlement_deadline
            .sync(!self.failed_control_settlements.is_empty())
    }

    pub(crate) async fn flush_frame_boundary_if_safe(
        &mut self,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) {
        flush_pending_frame_boundary_if_safe(
            &mut self.pending_frame_boundary,
            &self.pending_attribution_frames,
            &self.failed_control_settlements,
            &self.shim_seq_tracker,
            evt_tx,
        )
        .await;
    }

    pub(crate) async fn begin_frame_boundary(
        &mut self,
        frame_seq: Option<u64>,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) {
        self.pending_frame_boundary = frame_seq;
        if let Some(seq) = frame_seq {
            self.last_seen_frame_seq = self.last_seen_frame_seq.max(seq);
            emit_shim_frame_begin(evt_tx, seq).await;
        }
    }

    pub(crate) async fn drop_queued_prompts(&mut self, evt_tx: &mpsc::Sender<DriverEvent>) {
        emit_dropped_queued_prompts(evt_tx, None, &mut self.pending_human_steers).await;
        emit_dropped_queued_prompts(
            evt_tx,
            self.pending_interrupt_replacement.take(),
            &mut self.pending_prompts,
        )
        .await;
    }

    pub(crate) async fn drop_all_pending_and_active_prompts(
        &mut self,
        active_turn_id: Option<&str>,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) {
        drop_all_pending_and_active_prompts(
            evt_tx,
            active_turn_id,
            &mut self.active_turn_message_ids,
            &mut self.pending_human_steers,
            &mut self.pending_interrupt_replacement,
            &mut self.pending_prompts,
        )
        .await;
    }

    pub(crate) async fn emit_settled_active_turn(
        &mut self,
        finished_tid: Option<&str>,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) {
        let settled_ids = std::mem::take(&mut self.active_turn_message_ids);
        if let Some(tid) = finished_tid {
            emit_prompt_delivery(
                evt_tx,
                tid,
                &settled_ids,
                AgentMessageDeliveryStatus::Settled,
                None,
            )
            .await;
        }
    }

    /// A native injection keeps the running turn alive. Human prompts have a single
    /// dispatch ID instead of a batch of notification IDs. Publish its delivery too,
    /// so clients can associate the prompt with the turn that actually received it.
    pub(crate) async fn confirm_mid_turn_injection(
        &mut self,
        evt_tx: &mpsc::Sender<DriverEvent>,
        target_turn_id: &str,
        message_id: Option<String>,
        mut message_ids: Vec<String>,
        receipt: Option<&PromptDeliveryReceipt>,
    ) {
        self.seen_prompt_ids.record(message_id.as_deref());
        if let Some(receipt) = receipt {
            receipt.acknowledge_without_activating(message_id.clone());
        }
        if message_ids.is_empty() {
            message_ids.extend(message_id);
        }
        emit_prompt_delivery(
            evt_tx,
            target_turn_id,
            &message_ids,
            AgentMessageDeliveryStatus::Dispatched,
            None,
        )
        .await;
        self.active_turn_message_ids.extend(message_ids);
    }

    /// Runs the `SendPrompt` entry gate (`try_begin_dispatch` + `seen_prompt_ids` dedup).
    /// Returns `false` if the command was already cancelled or deduplicated and should be skipped.
    pub(crate) fn check_send_prompt_entry(
        &self,
        message_id: Option<&str>,
        delivery_receipt: Option<&PromptDeliveryReceipt>,
    ) -> bool {
        if delivery_receipt.is_some_and(|r| !r.try_begin_dispatch()) {
            return false;
        }
        if self.seen_prompt_ids.contains(message_id) {
            if let Some(receipt) = delivery_receipt {
                receipt.acknowledge_without_activating(message_id.map(ToOwned::to_owned));
            }
            return false;
        }
        true
    }

    /// Parks a prompt into the matching priority queue, emitting `Queued` (and `Dropped` if an
    /// earlier `InterruptReplacement` was replaced) and optionally recording `seen_prompt_ids` +
    /// `delivery_receipt.acknowledge_deferred_in_queue`.
    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn enqueue_prompt(
        &mut self,
        evt_tx: &mpsc::Sender<DriverEvent>,
        priority: DeferredPromptPriority,
        queued: QueuedDriverPrompt,
        blocking_tid: Option<String>,
        delivery_receipt: Option<&PromptDeliveryReceipt>,
        record_seen_and_ack: bool,
    ) {
        if record_seen_and_ack {
            self.seen_prompt_ids.record(queued.message_id.as_deref());
            if let Some(receipt) = delivery_receipt {
                receipt.acknowledge_deferred_in_queue(queued.message_id.clone(), priority);
            }
        }
        if matches!(priority, DeferredPromptPriority::InterruptReplacement)
            && let Some(prev_rep) = self.pending_interrupt_replacement.take()
        {
            emit_prompt_delivery(
                evt_tx,
                &prev_rep.turn_id,
                &prev_rep.message_ids,
                AgentMessageDeliveryStatus::Dropped,
                None,
            )
            .await;
        }
        emit_prompt_delivery(
            evt_tx,
            &queued.turn_id,
            &queued.message_ids,
            AgentMessageDeliveryStatus::Queued,
            blocking_tid,
        )
        .await;
        match priority {
            DeferredPromptPriority::InterruptReplacement => {
                self.pending_interrupt_replacement = Some(queued);
            }
            DeferredPromptPriority::HumanSteer => {
                self.pending_human_steers.push_back(queued);
            }
            DeferredPromptPriority::Queue => {
                self.pending_prompts.push_back(queued);
            }
        }
    }

    pub(crate) async fn check_reattach_ready_before_rx(
        &mut self,
        shim: &ShimClient,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) -> Option<bool> {
        check_reattach_ready_before_rx(
            &self.provider_label,
            &self.agent_id,
            &self.shim_generation_id,
            shim.shim_instance_id(),
            self.last_seen_frame_seq,
            &mut self.pending_attribution_frames,
            &mut self.ready_replay_frames,
            &mut self.reattach_merger,
            evt_tx,
        )
        .await
    }

    pub(crate) async fn resolve_next_shim_frame(
        &mut self,
        shim: &ShimClient,
        reattach_ready_before_rx: bool,
        maybe_frame: Option<ShimFrame>,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) -> NextShimFrameAction {
        resolve_next_shim_frame(
            &self.provider_label,
            &self.agent_id,
            &self.shim_generation_id,
            shim.shim_instance_id(),
            self.last_seen_frame_seq,
            reattach_ready_before_rx,
            maybe_frame,
            &mut self.pending_attribution_frames,
            &mut self.ready_replay_frames,
            &mut self.reattach_merger,
            evt_tx,
        )
        .await
    }

    pub(crate) async fn drain_pending_attribution(
        &mut self,
        context: &str,
        trailing_frame: Option<ShimFrame>,
        receipt: Option<&mut Option<ConfirmUncertainPromptReceipt>>,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) -> bool {
        drain_pending_attribution_or_fail_closed(
            &self.provider_label,
            &self.agent_id,
            context,
            &mut self.pending_attribution_frames,
            &mut self.ready_replay_frames,
            trailing_frame,
            receipt,
            evt_tx,
        )
        .await
    }

    /// Reconciles pending reattach control ops when due (non-replaying, empty replay queue).
    pub(crate) async fn reconcile_reattach_control_if_due<FApply>(
        &mut self,
        shim: &ShimClient,
        evt_tx: &mpsc::Sender<DriverEvent>,
        apply_field: FApply,
    ) where
        FApply: FnMut(&str, &str) -> Option<SessionMode>,
    {
        if self.reattach_control_reconcile.is_due() && self.ready_replay_frames.is_empty() {
            if self.is_offline_replay {
                self.reattach_control_reconcile.completed = true;
            } else {
                let outcome = reconcile_reattach_control_ops(
                    shim,
                    evt_tx,
                    &mut self.rpc_registry,
                    &mut self.failed_control_settlements,
                    self.pending_frame_boundary,
                    apply_field,
                )
                .await;
                self.reattach_control_reconcile.record_outcome(outcome);
            }
        }
    }

    /// Retries any failed SQLite control settlements once the settlement retry deadline fires.
    pub(crate) async fn retry_failed_control_settlements<FApply>(
        &mut self,
        shim: &ShimClient,
        evt_tx: &mpsc::Sender<DriverEvent>,
        apply_field: FApply,
    ) where
        FApply: FnMut(&str, &str) -> Option<SessionMode>,
    {
        self.failed_settlement_deadline.clear();
        let can_resume_now = self.can_resume_control_now();
        retry_failed_control_settlements(
            shim,
            evt_tx,
            &mut self.rpc_registry,
            &mut self.failed_control_settlements,
            &self.shim_seq_tracker,
            self.last_seen_frame_seq,
            self.pending_attribution_frames.oldest_seq(),
            can_resume_now,
            apply_field,
        )
        .await;
    }

    /// Handles `DriverCommand::ConfirmUncertainPrompt` up to any driver-specific new-turn
    /// promotion (returning `ConfirmUncertainStep::PromoteAndFinish` so the caller runs its own
    /// promote method and then calls [`Self::finish_confirm_uncertain_prompt`]).
    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn begin_confirm_uncertain_prompt(
        &mut self,
        shim: &ShimClient,
        evt_tx: &mpsc::Sender<DriverEvent>,
        turn_id: &str,
        message_id: &str,
        dispatched_after_seq: Option<u64>,
        active_turn_fallback: Option<&str>,
        mut receipt: Option<ConfirmUncertainPromptReceipt>,
    ) -> ConfirmUncertainStep {
        match resolve_confirm_uncertain_prompt(
            &mut self.uncertain_prompts,
            &self.shim_socket,
            shim,
            turn_id,
            message_id,
            dispatched_after_seq,
            self.last_seen_frame_seq,
        )
        .await
        {
            ConfirmUncertainOutcome::PromoteNow(u) => {
                if u.is_mid_turn_inject {
                    self.confirm_mid_turn_injection(
                        evt_tx,
                        active_turn_fallback.unwrap_or(&u.turn_id),
                        u.message_id,
                        u.message_ids,
                        None,
                    )
                    .await;
                    if !self
                        .drain_pending_attribution("confirm", None, Some(&mut receipt), evt_tx)
                        .await
                    {
                        return ConfirmUncertainStep::FatalExit;
                    }
                    if let Some(r) = receipt {
                        r.resolve(true);
                    }
                    ConfirmUncertainStep::Done
                } else {
                    ConfirmUncertainStep::PromoteAndFinish {
                        dispatch: u,
                        receipt,
                    }
                }
            }
            ConfirmUncertainOutcome::DeferUntilAfterSeq(_) => {
                if !self
                    .drain_pending_attribution("deferred", None, Some(&mut receipt), evt_tx)
                    .await
                {
                    return ConfirmUncertainStep::FatalExit;
                }
                if let Some(r) = receipt {
                    r.resolve(false);
                }
                ConfirmUncertainStep::Done
            }
            ConfirmUncertainOutcome::NotFound => {
                if let Some(r) = receipt {
                    r.resolve(false);
                }
                ConfirmUncertainStep::Done
            }
        }
    }

    /// Completes `ConfirmUncertainStep::PromoteAndFinish` after the driver promoted the turn.
    pub(crate) async fn finish_confirm_uncertain_prompt(
        &mut self,
        mut receipt: Option<ConfirmUncertainPromptReceipt>,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) -> bool {
        if !self
            .drain_pending_attribution("confirm", None, Some(&mut receipt), evt_tx)
            .await
        {
            return false;
        }
        if let Some(r) = receipt {
            r.resolve(true);
        }
        true
    }

    /// Executes the periodic uncertain-prompt wakeup guard inside the `tokio::select!` loop.
    pub(crate) async fn step_uncertain_wake(
        &mut self,
        shim: &ShimClient,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) -> UncertainWakeStep {
        self.uncertain_wake_deadline.clear();
        if !self.pending_attribution_frames.is_empty() {
            match check_pending_attribution_buffer(
                &mut self.uncertain_prompts,
                &self.shim_socket,
                shim,
            )
            .await
            {
                PendingBufferCheck::StillUnknownDefer => return UncertainWakeStep::Done,
                PendingBufferCheck::FlushAndReplay {
                    promote_without_seq,
                } => {
                    if let Some(u) = promote_without_seq {
                        return UncertainWakeStep::Promote {
                            dispatch: u,
                            drain_after: true,
                        };
                    }
                    return if self
                        .drain_pending_attribution("wake", None, None, evt_tx)
                        .await
                    {
                        UncertainWakeStep::Done
                    } else {
                        UncertainWakeStep::FatalExit
                    };
                }
            }
        }
        match resolve_uncertain_prompt_for_new_send(
            &mut self.uncertain_prompts,
            &self.shim_socket,
            shim,
            self.last_seen_frame_seq,
        )
        .await
        {
            UncertainPreSendResolution::PromoteDeliveredAndQueue(u) => UncertainWakeStep::Promote {
                dispatch: u,
                drain_after: false,
            },
            UncertainPreSendResolution::Clear => match self.pop_next_queued_prompt() {
                Some(next_q) => UncertainWakeStep::DispatchQueued(next_q),
                None => UncertainWakeStep::Done,
            },
            UncertainPreSendResolution::StillInFlightQueueBehind { .. } => UncertainWakeStep::Done,
        }
    }

    /// Checks and drains/preserves `pending_attribution_frames` when the shim stream hits EOF.
    pub(crate) async fn step_eof_pending_attribution(
        &mut self,
        shim: &ShimClient,
    ) -> EofAttributionStep {
        if !self.pending_attribution_frames.is_empty() {
            match check_pending_attribution_buffer(
                &mut self.uncertain_prompts,
                &self.shim_socket,
                shim,
            )
            .await
            {
                PendingBufferCheck::FlushAndReplay {
                    promote_without_seq,
                } => {
                    if self
                        .pending_attribution_frames
                        .drain_into_replay(
                            &mut self.ready_replay_frames,
                            Some(ShimFrame::Exited { code: None }),
                        )
                        .is_ok()
                    {
                        return EofAttributionStep::ContinueReplay {
                            promote: promote_without_seq,
                        };
                    }
                    self.pending_attribution_frames
                        .preserve_on_exit(&self.uncertain_prompts, None);
                    self.ready_replay_frames.clear();
                    return EofAttributionStep::ProceedExit {
                        promote_before_drop: promote_without_seq,
                    };
                }
                PendingBufferCheck::StillUnknownDefer => {
                    self.pending_attribution_frames
                        .preserve_on_exit(&self.uncertain_prompts, None);
                }
            }
        }
        self.ready_replay_frames.clear();
        EofAttributionStep::ProceedExit {
            promote_before_drop: None,
        }
    }

    /// Checks `pending_attribution_frames` when a new `ShimFrame` arrives while frames are
    /// buffered awaiting attribution.
    pub(crate) async fn step_frame_pending_attribution(
        &mut self,
        shim: &ShimClient,
        frame: ShimFrame,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) -> FrameAttributionStep {
        if self.pending_attribution_frames.is_empty() {
            return FrameAttributionStep::Proceed(frame);
        }
        let check_outcome = if matches!(frame, ShimFrame::Exited { .. }) {
            check_pending_attribution_buffer(&mut self.uncertain_prompts, &self.shim_socket, shim)
                .await
        } else {
            check_pending_attribution_buffer_throttled(
                &mut self.uncertain_prompts,
                &mut self.pending_attribution_frames,
                &self.shim_socket,
                shim,
            )
            .await
        };
        match check_outcome {
            PendingBufferCheck::StillUnknownDefer => {
                if let ShimFrame::Exited { code } = frame {
                    self.pending_attribution_frames
                        .preserve_on_exit(&self.uncertain_prompts, code);
                    FrameAttributionStep::Proceed(frame)
                } else if push_pending_attribution_or_fail_closed(
                    &self.provider_label,
                    &self.agent_id,
                    &mut self.pending_attribution_frames,
                    &mut self.ready_replay_frames,
                    frame,
                    evt_tx,
                )
                .await
                {
                    FrameAttributionStep::HandledContinue
                } else {
                    FrameAttributionStep::FatalExit
                }
            }
            PendingBufferCheck::FlushAndReplay {
                promote_without_seq,
            } => {
                if let Some(u) = promote_without_seq {
                    FrameAttributionStep::PromoteAndDrain { dispatch: u, frame }
                } else if self
                    .drain_pending_attribution("frame", Some(frame), None, evt_tx)
                    .await
                {
                    FrameAttributionStep::HandledContinue
                } else {
                    FrameAttributionStep::FatalExit
                }
            }
        }
    }

    /// Resolves an uncertain prompt against an incoming stdout line that needs frame attribution.
    pub(crate) async fn resolve_frame_uncertain_prompt(
        &mut self,
        shim: &ShimClient,
        evt_tx: &mpsc::Sender<DriverEvent>,
        frame_seq: Option<u64>,
        line: String,
    ) -> FrameUncertainStep {
        match resolve_uncertain_prompt_for_frame(
            &mut self.uncertain_prompts,
            &self.shim_socket,
            shim,
            frame_seq,
        )
        .await
        {
            UncertainFrameResolution::DeferAttribution => {
                if push_pending_attribution_or_fail_closed(
                    &self.provider_label,
                    &self.agent_id,
                    &mut self.pending_attribution_frames,
                    &mut self.ready_replay_frames,
                    ShimFrame::StdoutLine {
                        seq: frame_seq,
                        line,
                    },
                    evt_tx,
                )
                .await
                {
                    FrameUncertainStep::DeferredContinue
                } else {
                    FrameUncertainStep::FatalExit
                }
            }
            UncertainFrameResolution::Promote(u) => {
                FrameUncertainStep::Promote { dispatch: u, line }
            }
            UncertainFrameResolution::AttributeToPriorTurn => FrameUncertainStep::Proceed(line),
        }
    }

    /// Checks whether a new `SendPrompt` must wait behind an in-flight uncertain prompt.
    pub(crate) async fn resolve_pre_send_uncertain(
        &mut self,
        shim: &ShimClient,
    ) -> UncertainPreSendResolution {
        resolve_uncertain_prompt_for_new_send(
            &mut self.uncertain_prompts,
            &self.shim_socket,
            shim,
            self.last_seen_frame_seq,
        )
        .await
    }
}
