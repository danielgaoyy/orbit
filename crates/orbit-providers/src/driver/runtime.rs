//! Shared provider actor runtime primitives (`ActorDeadline`, bounded `ToolCallCache`, and
//! common queue/exit/boundary helpers shared across ACP, Codex, Claude, and Pi drivers).

use std::collections::{HashMap, VecDeque};
use std::time::Duration;

use orbit_protocol::{AgentMessageDeliveryStatus, AgentStatus, ToolCallDetail};
use tokio::sync::mpsc;

use super::attribution::{
    PendingAttributionBuffer, ReattachJournalRingMerger, ReplayPopOutcome, ReplaySpillQueue,
    RingFrameAction, emit_reattach_merge_failure,
};
use super::control_ops::can_flush_frame_boundary;
use super::receipts::ConfirmUncertainPromptReceipt;
use super::types::{
    DriverEvent, FailedControlSettlement, QueuedDriverPrompt, emit_dropped_queued_prompts,
    emit_prompt_delivery, emit_shim_frame_boundary, emit_turn_activated,
};

/// Default hard capacity cap for [`ToolCallCache`] so long sessions never accumulate unbounded
/// tool metadata even if a provider omits terminal completion events for some tool calls.
pub const DEFAULT_TOOL_CALL_CACHE_CAPACITY: usize = 512;

/// Persisted non-starving deadline timer for `tokio::select!` actor loops.
///
/// Unlike inline `tokio::time::sleep(dur)` inside `tokio::select!` — which creates a brand-new
/// sleep future starting at `now + dur` on every loop iteration and starves indefinitely under
/// continuous higher-priority event traffic — `ActorDeadline` anchors a single
/// `tokio::time::Instant` when its guard condition first becomes active and keeps that exact
/// deadline across select iterations until either the deadline fires (`clear` / `rearm`) or the
/// guard condition becomes inactive.
#[derive(Debug, Clone, Copy)]
pub struct ActorDeadline {
    period: Duration,
    deadline: Option<tokio::time::Instant>,
}

impl ActorDeadline {
    /// Creates an unarmed deadline with the given repeating/guard period.
    pub const fn new(period: Duration) -> Self {
        Self {
            period,
            deadline: None,
        }
    }

    /// Synchronizes the deadline with whether its guard condition is currently active.
    ///
    /// - When `active == true`: arms once to `now + period` if unarmed; preserves the existing
    ///   deadline unchanged if already armed.
    /// - When `active == false`: clears any armed deadline.
    pub fn sync(&mut self, active: bool) -> Option<tokio::time::Instant> {
        if active {
            let period = self.period;
            Some(
                *self
                    .deadline
                    .get_or_insert_with(|| tokio::time::Instant::now() + period),
            )
        } else {
            self.deadline = None;
            None
        }
    }

    /// Returns the currently armed deadline, if any.
    pub fn deadline(&self) -> Option<tokio::time::Instant> {
        self.deadline
    }

    /// Returns `true` when armed and the deadline has already elapsed (`Instant::now() >= d`).
    pub fn is_due(&self) -> bool {
        self.deadline
            .is_some_and(|d| tokio::time::Instant::now() >= d)
    }

    /// Clears the armed deadline after firing so the next `sync(true)` arms a fresh period if the
    /// guard condition remains active.
    pub fn clear(&mut self) {
        self.deadline = None;
    }

    /// Rearms immediately to `now + period` if `still_active`, otherwise clears.
    pub fn rearm(&mut self, still_active: bool) {
        self.deadline = if still_active {
            Some(tokio::time::Instant::now() + self.period)
        } else {
            None
        };
    }
}

/// Sleeps until `deadline` when `Some(d)`, or pends forever when `None`.
///
/// Designed for guarded `tokio::select!` arms:
/// ```ignore
/// _ = wait_deadline(wake_at), if wake_at.is_some() => { ... }
/// ```
pub async fn wait_deadline(deadline: Option<tokio::time::Instant>) {
    match deadline {
        Some(d) => tokio::time::sleep_until(d).await,
        None => std::future::pending::<()>().await,
    }
}

/// Bounded O(1)-amortized LRU/FIFO cache for in-flight tool call metadata (defaulting to
/// [`ToolCallDetail`]), with explicit eviction on completion and automatic oldest-entry eviction
/// when inserting beyond `max_entries`.
#[derive(Debug, Clone)]
pub struct ToolCallCache<V = ToolCallDetail> {
    entries: HashMap<String, (V, u64)>,
    order: VecDeque<(String, u64)>,
    next_gen: u64,
    max_entries: usize,
}

impl<V> Default for ToolCallCache<V> {
    fn default() -> Self {
        Self::new(DEFAULT_TOOL_CALL_CACHE_CAPACITY)
    }
}

impl<V> ToolCallCache<V> {
    /// Creates a bounded cache capped at `max_entries` (minimum 1).
    pub fn new(max_entries: usize) -> Self {
        Self {
            entries: HashMap::new(),
            order: VecDeque::new(),
            next_gen: 1,
            max_entries: max_entries.max(1),
        }
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn max_entries(&self) -> usize {
        self.max_entries
    }

    pub fn get(&self, call_id: &str) -> Option<&V> {
        self.entries.get(call_id).map(|(v, _)| v)
    }

    pub fn get_mut(&mut self, call_id: &str) -> Option<&mut V> {
        self.entries.get_mut(call_id).map(|(v, _)| v)
    }

    pub fn contains_key(&self, call_id: &str) -> bool {
        self.entries.contains_key(call_id)
    }

    /// Inserts or updates `call_id`, refreshing its recency position and evicting the oldest live
    /// entry if inserting a new key would exceed `max_entries`.
    pub fn insert(&mut self, call_id: String, value: V) -> Option<V> {
        let epoch = self.next_gen;
        self.next_gen = self.next_gen.wrapping_add(1);
        let prev = self
            .entries
            .insert(call_id.clone(), (value, epoch))
            .map(|(v, _)| v);
        self.order.push_back((call_id, epoch));
        self.evict_excess();
        self.compact_tombstones_if_needed();
        prev
    }

    /// Removes and returns `call_id` (used when a tool call reaches a terminal status).
    pub fn remove(&mut self, call_id: &str) -> Option<V> {
        let removed = self.entries.remove(call_id).map(|(v, _)| v);
        if removed.is_some() {
            self.compact_tombstones_if_needed();
        }
        removed
    }

    /// Alias for [`Self::remove`] making terminal completion eviction self-documenting.
    pub fn complete(&mut self, call_id: &str) -> Option<V> {
        self.remove(call_id)
    }

    pub fn clear(&mut self) {
        self.entries.clear();
        self.order.clear();
    }

    fn evict_excess(&mut self) {
        while self.entries.len() > self.max_entries {
            let Some((oldest_key, oldest_gen)) = self.order.pop_front() else {
                break;
            };
            if self
                .entries
                .get(&oldest_key)
                .is_some_and(|(_, cur_gen)| *cur_gen == oldest_gen)
            {
                self.entries.remove(&oldest_key);
            }
        }
    }

    fn compact_tombstones_if_needed(&mut self) {
        let limit = self.max_entries.saturating_mul(4).max(64);
        if self.order.len() > limit {
            self.order
                .retain(|(k, g)| self.entries.get(k).is_some_and(|(_, cur_gen)| cur_gen == g));
        }
    }
}

/// Drops all queued prompts (`pending_human_steers`, `pending_interrupt_replacement`,
/// `queued_prompts`) and any active turn's `active_turn_message_ids`, emitting
/// `AgentMessageDeliveryStatus::Dropped` for each. Shared across provider exit/fatal-write paths.
pub async fn drop_all_pending_and_active_prompts(
    evt_tx: &mpsc::Sender<DriverEvent>,
    active_turn_id: Option<&str>,
    active_turn_message_ids: &mut Vec<String>,
    pending_human_steers: &mut VecDeque<QueuedDriverPrompt>,
    pending_interrupt_replacement: &mut Option<QueuedDriverPrompt>,
    queued_prompts: &mut VecDeque<QueuedDriverPrompt>,
) {
    emit_dropped_queued_prompts(evt_tx, None, pending_human_steers).await;
    emit_dropped_queued_prompts(evt_tx, pending_interrupt_replacement.take(), queued_prompts).await;
    if let Some(tid) = active_turn_id {
        let active_ids = std::mem::take(active_turn_message_ids);
        emit_prompt_delivery(
            evt_tx,
            tid,
            &active_ids,
            AgentMessageDeliveryStatus::Dropped,
            None,
        )
        .await;
    }
}

/// Flushes `pending_frame_boundary` onto `shim_seq_tracker` and `evt_tx` when safe (neither held
/// behind an unattributed frame in `pending_attribution_frames` nor fenced behind a failed control
/// settlement in `failed_control_settlements`).
pub async fn flush_pending_frame_boundary_if_safe(
    pending_frame_boundary: &mut Option<u64>,
    pending_attribution_frames: &PendingAttributionBuffer,
    failed_control_settlements: &[FailedControlSettlement],
    shim_seq_tracker: &std::sync::atomic::AtomicU64,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    if let Some(seq) = pending_frame_boundary.take()
        && pending_attribution_frames
            .oldest_seq()
            .is_none_or(|min_seq| seq < min_seq)
        && can_flush_frame_boundary(seq, failed_control_settlements)
    {
        shim_seq_tracker.fetch_max(seq, std::sync::atomic::Ordering::Relaxed);
        emit_shim_frame_boundary(evt_tx, seq).await;
    }
}

/// Pops the next queued prompt using Orbit's strict priority order:
/// 1. `pending_interrupt_replacement` (explicit Interrupt replacement)
/// 2. `pending_human_steers` (FIFO human steer queue)
/// 3. `queued_prompts` (FIFO regular queue)
pub fn pop_next_queued_prompt(
    pending_interrupt_replacement: &mut Option<QueuedDriverPrompt>,
    pending_human_steers: &mut VecDeque<QueuedDriverPrompt>,
    queued_prompts: &mut VecDeque<QueuedDriverPrompt>,
) -> Option<QueuedDriverPrompt> {
    pending_interrupt_replacement
        .take()
        .or_else(|| pending_human_steers.pop_front())
        .or_else(|| queued_prompts.pop_front())
}

/// Returns `true` when any driver prompt queue (replacement, human steer, or regular queue) is
/// non-empty.
pub fn has_any_queued_prompt(
    pending_interrupt_replacement: &Option<QueuedDriverPrompt>,
    pending_human_steers: &VecDeque<QueuedDriverPrompt>,
    queued_prompts: &VecDeque<QueuedDriverPrompt>,
) -> bool {
    pending_interrupt_replacement.is_some()
        || !pending_human_steers.is_empty()
        || !queued_prompts.is_empty()
}

/// Emits the canonical turn-start triad (`TurnActivated` -> `StatusChanged(Running)` ->
/// `PromptDelivery(Dispatched)`) shared across ACP, Codex, Claude, and Pi drivers.
pub async fn emit_turn_running_dispatched(
    evt_tx: &mpsc::Sender<DriverEvent>,
    turn_id: &str,
    message_id: Option<String>,
    message_ids: &[String],
) {
    emit_turn_activated(evt_tx, turn_id, message_id).await;
    let _ = evt_tx
        .send(DriverEvent::StatusChanged(AgentStatus::Running {
            turn_id: turn_id.to_string(),
        }))
        .await;
    emit_prompt_delivery(
        evt_tx,
        turn_id,
        message_ids,
        AgentMessageDeliveryStatus::Dispatched,
        None,
    )
    .await;
}

/// Outcome of resolving the next shim frame from `ready_replay_frames`, `reattach_merger`, or
/// the live `shim.rx` stream inside a provider actor loop.
pub enum NextShimFrameAction {
    Frame(orbit_shim::ShimFrame),
    Skip,
    Eof,
    FatalFailClosed,
}

/// Checks whether `reattach_merger` has a local journal frame ready before polling `shim.rx`.
/// Returns `Some(ready)` normally, or `None` after clearing replay state and emitting
/// `reattach_merge_failure` + `Exited` on a fail-closed merge error so the caller can `break`.
#[allow(clippy::too_many_arguments)]
pub async fn check_reattach_ready_before_rx(
    provider_label: &str,
    agent_id: &str,
    persisted_shim_gen: &str,
    shim_instance_id: Option<&str>,
    last_seen_frame_seq: u64,
    pending_attribution_frames: &mut PendingAttributionBuffer,
    ready_replay_frames: &mut ReplaySpillQueue,
    reattach_merger: &mut ReattachJournalRingMerger,
    evt_tx: &mpsc::Sender<DriverEvent>,
) -> Option<bool> {
    if !ready_replay_frames.is_empty() {
        return Some(false);
    }
    match reattach_merger.should_pop_before_rx() {
        Ok(b) => Some(b),
        Err(err) => {
            tracing::warn!(
                agent_id = %agent_id,
                provider = provider_label,
                error = %err,
                "ReattachJournalRingMerger failed (fail-closed)"
            );
            pending_attribution_frames.clear();
            ready_replay_frames.clear();
            reattach_merger.clear();
            emit_reattach_merge_failure(
                evt_tx,
                &err,
                persisted_shim_gen,
                shim_instance_id,
                last_seen_frame_seq.saturating_add(1),
            )
            .await;
            let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
            None
        }
    }
}

/// Resolves the next frame from `ready_replay_frames`, `reattach_merger`, or `maybe_frame` from
/// `shim.rx`, handling all fail-closed replay/merge errors identically across provider drivers.
#[allow(clippy::too_many_arguments)]
pub async fn resolve_next_shim_frame(
    provider_label: &str,
    agent_id: &str,
    persisted_shim_gen: &str,
    shim_instance_id: Option<&str>,
    last_seen_frame_seq: u64,
    reattach_ready_before_rx: bool,
    maybe_frame: Option<orbit_shim::ShimFrame>,
    pending_attribution_frames: &mut PendingAttributionBuffer,
    ready_replay_frames: &mut ReplaySpillQueue,
    reattach_merger: &mut ReattachJournalRingMerger,
    evt_tx: &mpsc::Sender<DriverEvent>,
) -> NextShimFrameAction {
    if !ready_replay_frames.is_empty() {
        match ready_replay_frames.pop_next() {
            Ok(ReplayPopOutcome::Frame(replayed)) => NextShimFrameAction::Frame(replayed),
            Ok(ReplayPopOutcome::Exhausted) => NextShimFrameAction::Skip,
            Err(err) => {
                tracing::warn!(
                    agent_id = %agent_id,
                    provider = provider_label,
                    error = %err,
                    "ReplaySpillQueue read failed (fail-closed)"
                );
                pending_attribution_frames.clear();
                ready_replay_frames.clear();
                reattach_merger.clear();
                let _ = evt_tx
                    .send(DriverEvent::Notice {
                        level: "error".into(),
                        message: format!(
                            "Pending attribution replay read failed (fail-closed): {err}"
                        ),
                    })
                    .await;
                let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                NextShimFrameAction::FatalFailClosed
            }
        }
    } else if reattach_ready_before_rx {
        match reattach_merger.pop_ready_before_rx() {
            Ok(Some(RingFrameAction::Emit(replayed))) => NextShimFrameAction::Frame(replayed),
            Ok(Some(RingFrameAction::SkipDuplicate)) | Ok(None) => NextShimFrameAction::Skip,
            Err(err) => {
                tracing::warn!(
                    agent_id = %agent_id,
                    provider = provider_label,
                    error = %err,
                    "ReattachJournalRingMerger local replay failed (fail-closed)"
                );
                pending_attribution_frames.clear();
                ready_replay_frames.clear();
                reattach_merger.clear();
                emit_reattach_merge_failure(
                    evt_tx,
                    &err,
                    persisted_shim_gen,
                    shim_instance_id,
                    last_seen_frame_seq.saturating_add(1),
                )
                .await;
                let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                NextShimFrameAction::FatalFailClosed
            }
        }
    } else if let Some(raw_frame) = maybe_frame {
        match reattach_merger.accept_ring_frame(raw_frame) {
            Ok(RingFrameAction::Emit(f)) => NextShimFrameAction::Frame(f),
            Ok(RingFrameAction::SkipDuplicate) => NextShimFrameAction::Skip,
            Err(err) => {
                tracing::warn!(
                    agent_id = %agent_id,
                    provider = provider_label,
                    error = %err,
                    "ReattachJournalRingMerger ring conflict detected (fail-closed)"
                );
                pending_attribution_frames.clear();
                ready_replay_frames.clear();
                reattach_merger.clear();
                emit_reattach_merge_failure(
                    evt_tx,
                    &err,
                    persisted_shim_gen,
                    shim_instance_id,
                    last_seen_frame_seq.saturating_add(1),
                )
                .await;
                let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                NextShimFrameAction::FatalFailClosed
            }
        }
    } else {
        match reattach_merger.on_rx_eof() {
            Ok(ReplayPopOutcome::Frame(replayed)) => NextShimFrameAction::Frame(replayed),
            Ok(ReplayPopOutcome::Exhausted) => NextShimFrameAction::Eof,
            Err(err) => {
                tracing::warn!(
                    agent_id = %agent_id,
                    provider = provider_label,
                    error = %err,
                    "ReattachJournalRingMerger EOF drain failed (fail-closed)"
                );
                pending_attribution_frames.clear();
                ready_replay_frames.clear();
                reattach_merger.clear();
                emit_reattach_merge_failure(
                    evt_tx,
                    &err,
                    persisted_shim_gen,
                    shim_instance_id,
                    last_seen_frame_seq.saturating_add(1),
                )
                .await;
                let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                NextShimFrameAction::FatalFailClosed
            }
        }
    }
}

/// Drains `pending_attribution_frames` into `ready_replay_frames` with optional trailing frame; on
/// spill error, clears buffers, resolves optional `receipt` as `false`, emits fail-closed notice +
/// `Exited`, and returns `false` so the caller can `break`.
#[allow(clippy::too_many_arguments)]
pub async fn drain_pending_attribution_or_fail_closed(
    provider_label: &str,
    agent_id: &str,
    context: &str,
    pending_attribution_frames: &mut PendingAttributionBuffer,
    ready_replay_frames: &mut ReplaySpillQueue,
    trailing_frame: Option<orbit_shim::ShimFrame>,
    receipt: Option<&mut Option<ConfirmUncertainPromptReceipt>>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) -> bool {
    if let Err(err) =
        pending_attribution_frames.drain_into_replay(ready_replay_frames, trailing_frame)
    {
        tracing::warn!(
            agent_id = %agent_id,
            provider = provider_label,
            context,
            error = %err,
            "PendingAttributionBuffer spill handoff failed (fail-closed)"
        );
        pending_attribution_frames.clear();
        ready_replay_frames.clear();
        if let Some(r) = receipt.and_then(Option::take) {
            r.resolve(false);
        }
        let _ = evt_tx
            .send(DriverEvent::Notice {
                level: "error".into(),
                message: format!("Pending attribution spill handoff failed (fail-closed): {err}"),
            })
            .await;
        let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
        return false;
    }
    true
}

/// Pushes a frame onto `pending_attribution_frames`; on spill error, clears buffers, emits
/// fail-closed notice + `Exited`, and returns `false` so the caller can `break`.
pub async fn push_pending_attribution_or_fail_closed(
    provider_label: &str,
    agent_id: &str,
    pending_attribution_frames: &mut PendingAttributionBuffer,
    ready_replay_frames: &mut ReplaySpillQueue,
    frame: orbit_shim::ShimFrame,
    evt_tx: &mpsc::Sender<DriverEvent>,
) -> bool {
    if let Err(err) = pending_attribution_frames.push_frame(frame) {
        tracing::warn!(
            agent_id = %agent_id,
            provider = provider_label,
            error = %err,
            "PendingAttributionBuffer spill failed (fail-closed)"
        );
        pending_attribution_frames.clear();
        ready_replay_frames.clear();
        let _ = evt_tx
            .send(DriverEvent::Notice {
                level: "error".into(),
                message: format!("Pending attribution spill failed (fail-closed): {err}"),
            })
            .await;
        let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
        return false;
    }
    true
}

// ---------------------------------------------------------------------------
// Shared `pitfall_07`-safe process-group isolation & termination helpers
// (delegating directly to `orbit_shim::process::*`)
// ---------------------------------------------------------------------------

/// Places `cmd` into its own isolated process group (Unix `process_group(0)`, Windows
/// `CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW`) so cancelling/shutting down a worker can
/// reliably reap its entire descendant tree without affecting Orbit itself.
pub(crate) fn configure_isolated_process_group(cmd: &mut tokio::process::Command) {
    #[cfg(unix)]
    {
        cmd.process_group(0);
    }
    #[cfg(windows)]
    {
        // CREATE_NEW_PROCESS_GROUP (0x200) | CREATE_NO_WINDOW (0x0800_0000)
        cmd.creation_flags(0x0000_0200 | 0x0800_0000);
    }
}

/// Synchronously delivers `signal` to an isolated process group via `orbit_shim::process`
/// (`pgid > 1` + mandatory `--` before `-<pgid>` on Unix; `taskkill /T /F` on Windows).
pub(crate) fn terminate_process_group_sync(pgid: u32, signal: &str) {
    #[cfg(unix)]
    {
        orbit_shim::process::signal_pid_group(pgid, signal);
    }
    #[cfg(windows)]
    {
        let _ = signal;
        if pgid > 1 {
            orbit_shim::process::kill_process_tree_sync(pgid);
        }
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (pgid, signal);
    }
}

/// Non-blocking async delivery of `signal` to an isolated process group via `orbit_shim::process`
/// (offloaded onto Tokio's blocking pool on Unix; async `taskkill` on Windows).
pub(crate) async fn terminate_process_group_async(pgid: u32, signal: &'static str) {
    #[cfg(unix)]
    {
        orbit_shim::process::signal_pid_group_async(pgid, signal).await;
    }
    #[cfg(windows)]
    {
        let _ = signal;
        if pgid > 1 {
            orbit_shim::process::kill_process_tree_async(pgid).await;
        }
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (pgid, signal);
    }
}

/// Non-blocking `SIGTERM -> grace -> SIGKILL` process-group escalation guarded by an atomic
/// `live_pgid` cell (retired to `0` by the owning task upon `child.wait()` so a reaped/recycled
/// PID is NEVER signalled with `SIGKILL`).
pub(crate) async fn terminate_live_pgid_escalating(
    live_pgid: &std::sync::atomic::AtomicU32,
    grace: Duration,
) {
    let pgid = live_pgid.load(std::sync::atomic::Ordering::Acquire);
    if pgid <= 1 {
        return;
    }
    terminate_process_group_async(pgid, "TERM").await;
    let deadline = tokio::time::Instant::now() + grace;
    while tokio::time::Instant::now() < deadline {
        if live_pgid.load(std::sync::atomic::Ordering::Acquire) == 0 {
            return;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let still_live = live_pgid.swap(0, std::sync::atomic::Ordering::AcqRel);
    if still_live > 1 {
        terminate_process_group_async(still_live, "KILL").await;
    }
}

/// Non-blocking `SIGTERM -> grace -> SIGKILL` escalation for a raw PGID when no owning reaper cell
/// exists (e.g. drop fallback or detached `SharedCodexSideServer` teardown).
pub(crate) async fn terminate_pgid_escalating_detached(pgid: u32, grace: Duration) {
    if pgid <= 1 {
        return;
    }
    terminate_process_group_async(pgid, "TERM").await;
    let deadline = tokio::time::Instant::now() + grace;
    while tokio::time::Instant::now() < deadline {
        let alive = tokio::task::spawn_blocking(move || orbit_shim::process::is_pid_alive(pgid))
            .await
            .unwrap_or(false);
        if !alive {
            return;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    let still_alive = tokio::task::spawn_blocking(move || orbit_shim::process::is_pid_alive(pgid))
        .await
        .unwrap_or(false);
    if still_alive {
        terminate_process_group_async(pgid, "KILL").await;
    }
}

/// Schedules non-blocking `SIGTERM -> SIGKILL` escalation for an atomic `live_pgid` cell when
/// invoked from a synchronous `Drop` context; falls back to sync `SIGTERM` only if no Tokio
/// runtime is active.
pub(crate) fn spawn_or_sync_terminate_live_pgid(
    live_pgid: std::sync::Arc<std::sync::atomic::AtomicU32>,
    grace: Duration,
) {
    let pgid = live_pgid.load(std::sync::atomic::Ordering::Acquire);
    if pgid <= 1 {
        return;
    }
    if let Ok(handle) = tokio::runtime::Handle::try_current() {
        handle.spawn(async move {
            terminate_live_pgid_escalating(&live_pgid, grace).await;
        });
    } else {
        let pgid = live_pgid.swap(0, std::sync::atomic::Ordering::AcqRel);
        if pgid > 1 {
            terminate_process_group_sync(pgid, "TERM");
        }
    }
}

/// RAII guard for one-shot isolated child process groups (e.g., `/btw` side questions / Guardian
/// classifiers) so future cancellation or timeout drops never strand grandchild processes.
pub(crate) struct ProcessGroupDropGuard {
    pgid: u32,
}

impl ProcessGroupDropGuard {
    pub(crate) fn new(child_pid: Option<u32>) -> Self {
        Self {
            pgid: child_pid.filter(|&p| p > 1).unwrap_or(0),
        }
    }

    pub(crate) fn disarm(&mut self) {
        self.pgid = 0;
    }
}

impl Drop for ProcessGroupDropGuard {
    fn drop(&mut self) {
        let pgid = std::mem::replace(&mut self.pgid, 0);
        if pgid <= 1 {
            return;
        }
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn(async move {
                terminate_pgid_escalating_detached(pgid, Duration::from_millis(150)).await;
            });
        } else {
            terminate_process_group_sync(pgid, "TERM");
        }
    }
}
