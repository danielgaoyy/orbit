//! Delivery receipts, deduplication trackers, and confirmed shim write helpers.

use std::sync::Arc;

use orbit_protocol::{ReasoningEffort, SessionMode};
use tokio::sync::mpsc;

use super::types::{DeferredPromptPriority, DriverEvent};

/// Shared tracker of same-generation resolved permission identities across all 6 providers so
/// lagged-cursor replays of already-settled permission frames NEVER mint a second UUID or reopen
/// a pending gate (R21-03).
#[derive(Debug, Default, Clone)]
pub struct ResolvedPermissionTracker {
    entries: Vec<(String, u64, String)>,
}

impl ResolvedPermissionTracker {
    pub fn record(
        &mut self,
        provider_rpc_id_json: String,
        source_shim_seq: u64,
        request_id: String,
    ) {
        if provider_rpc_id_json.is_empty()
            || provider_rpc_id_json == "null"
            || request_id.is_empty()
        {
            return;
        }
        if self.entries.iter().any(|(rpc, sseq, rid)| {
            rpc == &provider_rpc_id_json && *sseq == source_shim_seq && rid == &request_id
        }) {
            return;
        }
        if self.entries.len() >= 4096 {
            self.entries.remove(0);
        }
        self.entries
            .push((provider_rpc_id_json, source_shim_seq, request_id));
    }

    pub fn lookup_resolved(
        &self,
        provider_rpc_id_json: &str,
        frame_seq: Option<u64>,
    ) -> Option<&str> {
        if provider_rpc_id_json.is_empty() || provider_rpc_id_json == "null" {
            return None;
        }
        let fseq = frame_seq.unwrap_or(0);
        self.entries
            .iter()
            .rev()
            .find(|(rpc, sseq, _)| {
                rpc == provider_rpc_id_json && (*sseq == 0 || fseq == 0 || *sseq == fseq)
            })
            .map(|(_, _, rid)| rid.as_str())
    }
}

/// Writes a permission resolution JSON response to `shim`, strictly requiring a real
/// `WriteStdinAck` from `orbit-shim` after `child_stdin.write_all + flush` AND attaching a stable
/// `perm:{request_id}` idempotency key + decision metadata whenever `require_confirmed_ack` is
/// `true` (all daemon-initiated resolutions with a delivery receipt, R21-02 / R22-03 / R22-04 /
/// R22-05). Fails fast BEFORE writing a single byte when attached to a pre-R22 baseline shim that
/// does not advertise `write_stdin_ack_supported` in `AttachAck`.
pub fn permission_write_idempotency_key(request_id: &str) -> String {
    format!("perm:{}", request_id.trim())
}

pub async fn write_permission_response_to_shim(
    shim: &orbit_shim::ShimClient,
    request_id: &str,
    decision_meta: &str,
    line: String,
    require_confirmed_ack: bool,
) -> Result<bool, orbit_shim::ShimError> {
    if require_confirmed_ack {
        shim.write_stdin_line_confirmed_idempotent(
            line,
            Some(permission_write_idempotency_key(request_id)),
            None,
            Some(decision_meta.to_string()),
            std::time::Duration::from_secs(4),
        )
        .await
    } else {
        shim.write_stdin_line(line).await.map(|()| false)
    }
}

/// Writes an outbound prompt JSON line to `shim` across all 6 providers (R22-01 / R22-03 / R22-05):
/// - On candidate shims advertising `write_stdin_ack_supported` in `AttachAck`, strictly requires a
///   real `WriteStdinAck` confirming `child_stdin.write_all + flush` so broken pipes (`BrokenPipe`
///   / `child_stdin_broken`) NEVER silently swallow prompts or clear queues;
/// - On pre-R22 shims or raw mock test sockets without `WriteStdinAck` support, falls back to
///   `write_stdin_line_idempotent` without hanging.
pub async fn write_prompt_to_shim(
    shim: &orbit_shim::ShimClient,
    line: String,
    idempotency_key: Option<String>,
    turn_id: Option<String>,
) -> Result<bool, orbit_shim::ShimError> {
    if shim.supports_write_stdin_ack() {
        shim.write_stdin_line_confirmed_idempotent(
            line,
            idempotency_key,
            turn_id,
            None,
            std::time::Duration::from_secs(4),
        )
        .await
    } else {
        shim.write_stdin_line_idempotent(line, idempotency_key, turn_id)
            .await
            .map(|()| false)
    }
}

/// Maps a failed [`write_prompt_to_shim`] error onto a [`PromptDeliveryReceipt`], strictly
/// distinguishing confirmed-unsent pipe failures (`BrokenPipe` / `ConfirmedWriteFailed` /
/// `ChannelClosed` / `WriteAckUnsupported`) from uncertain `InFlight` timeouts (`WriteAckTimedOut`)
/// (R22-01 / R22-03).
pub fn reject_prompt_receipt_for_shim_err(
    receipt: &PromptDeliveryReceipt,
    err: &orbit_shim::ShimError,
) {
    if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
        receipt.reject_uncertain(err.to_string());
    } else {
        receipt.reject_confirmed_unsent(err.to_string());
    }
}

/// Bounded FIFO deduplicator for stable human prompt `message_id`s in provider drivers (R8-01).
#[derive(Debug, Default)]
pub struct PromptMessageIdDeduper {
    seen: std::collections::HashSet<String>,
    order: std::collections::VecDeque<String>,
}

impl PromptMessageIdDeduper {
    pub(super) const MAX_ENTRIES: usize = 512;

    /// Returns `true` if `message_id` is `Some(non-empty)` and was already accepted by this driver
    /// session WITHOUT mutating the deduper.
    pub fn contains(&self, message_id: Option<&str>) -> bool {
        let Some(id) = message_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return false;
        };
        self.seen.contains(id)
    }

    /// Records `message_id` as accepted once queued or confirmed written to the peer.
    pub fn record(&mut self, message_id: Option<&str>) {
        let Some(id) = message_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return;
        };
        if self.seen.contains(id) {
            return;
        }
        if self.order.len() >= Self::MAX_ENTRIES
            && let Some(oldest) = self.order.pop_front()
        {
            self.seen.remove(&oldest);
        }
        let owned = id.to_string();
        self.seen.insert(owned.clone());
        self.order.push_back(owned);
    }

    /// Removes `message_id` when a confirmed write failure (`BrokenPipe` / `child_stdin_broken`)
    /// proves the peer never received it, allowing clean same-ID retries (R22-01).
    pub fn remove(&mut self, message_id: Option<&str>) {
        let Some(id) = message_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return;
        };
        if self.seen.remove(id) {
            self.order.retain(|k| k != id);
        }
    }

    /// Returns `true` if `message_id` is `Some(non-empty)` and was already accepted by this driver
    /// session; otherwise records it and returns `false`.
    pub fn is_duplicate_and_record(&mut self, message_id: Option<&str>) -> bool {
        if self.contains(message_id) {
            return true;
        }
        self.record(message_id);
        false
    }
}

const PROMPT_DISPATCH_STATE_PENDING: u8 = 0;
const PROMPT_DISPATCH_STATE_DISPATCHING: u8 = 1;
const PROMPT_DISPATCH_STATE_CANCELLED: u8 = 2;

/// Atomically cancels a queued `DriverCommand::SendPrompt` receipt if the driver has NOT yet
/// begun dispatching it (`Pending -> Cancelled`). Returns `true` iff cancellation succeeded, in
/// which case the driver is guaranteed to skip the command with 0 bytes written to `shim.stdin`.
pub fn cancel_prompt_receipt_if_pending(flag: &std::sync::atomic::AtomicU8) -> bool {
    flag.compare_exchange(
        PROMPT_DISPATCH_STATE_PENDING,
        PROMPT_DISPATCH_STATE_CANCELLED,
        std::sync::atomic::Ordering::AcqRel,
        std::sync::atomic::Ordering::Acquire,
    )
    .is_ok()
}

/// One-shot receipt embedded in `DriverCommand::SendPrompt` so the actual receiver loop
/// confirms dequeuing the command by stable `message_id` and inserts an in-stream
/// `DriverEvent::TurnActivated` FIFO barrier onto `evt_tx` strictly after all prior-turn events
/// and strictly before any new-turn events (R9-01 / R10-01 / R11-01 / R12-02).
///
/// Holds only a `WeakSender<DriverEvent>` so neither `LiveAgentEntry` nor an unread queued
/// `SendPrompt` ever prevents `evt_rx` from observing EOF when the provider actor exits (R12-02).
#[derive(Clone, Default)]
pub struct PromptDeliveryReceipt {
    tx: std::sync::Arc<std::sync::Mutex<Option<tokio::sync::oneshot::Sender<Option<String>>>>>,
    acked: std::sync::Arc<std::sync::atomic::AtomicBool>,
    /// Atomic pre-dequeue cancellation gate (`0 = Pending`, `1 = Dispatching`, `2 = Cancelled`),
    /// mirroring `ControlCommandReceipt` (`R36-01`): if a caller times out before the driver
    /// dequeues `SendPrompt`, the caller transitions `Pending -> Cancelled` so the driver skips
    /// the stale command with 0 bytes written to `shim.stdin`.
    dispatch_state: std::sync::Arc<std::sync::atomic::AtomicU8>,
    turn_barrier: Option<(String, Option<String>, mpsc::WeakSender<DriverEvent>)>,
    barrier_emitted: std::sync::Arc<std::sync::atomic::AtomicBool>,
    /// Non-zero (`DeferredPromptPriority::as_u8()`) ONLY when the driver accepted this prompt
    /// into an internal in-memory queue (`pending_interrupt_replacement`, `pending_human_steers`,
    /// or `pending_prompts`) without yet delivering it to the upstream peer (R15-01).
    deferred_priority: std::sync::Arc<std::sync::atomic::AtomicU8>,
    /// Explicit rejection `(error_message, confirmed_unsent)` populated when child-pipe write
    /// confirmation fails (`BrokenPipe` / `child_stdin_broken` -> `confirmed_unsent = true`,
    /// `WriteAckTimedOut` -> `confirmed_unsent = false`) (R22-01 / R22-03).
    rejected: std::sync::Arc<std::sync::Mutex<Option<(String, bool)>>>,
}

impl std::fmt::Debug for PromptDeliveryReceipt {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PromptDeliveryReceipt")
            .field(
                "acked",
                &self.acked.load(std::sync::atomic::Ordering::Acquire),
            )
            .field(
                "barrier_emitted",
                &self
                    .barrier_emitted
                    .load(std::sync::atomic::Ordering::Acquire),
            )
            .field(
                "deferred_priority",
                &self
                    .deferred_priority
                    .load(std::sync::atomic::Ordering::Acquire),
            )
            .finish()
    }
}

impl PromptDeliveryReceipt {
    /// Creates a `(receipt, rx)` pair without an attached event-stream barrier. Moving `receipt`
    /// into `DriverCommand::SendPrompt` without retaining any extra clone of `receipt` (callers
    /// may retain `acked_flag()` without retaining `tx`) guarantees that if the receiver drops
    /// before acknowledging, `rx` resolves immediately with `Err(RecvError)`.
    pub fn pair() -> (Self, tokio::sync::oneshot::Receiver<Option<String>>) {
        let (tx, rx) = tokio::sync::oneshot::channel();
        (
            Self {
                tx: std::sync::Arc::new(std::sync::Mutex::new(Some(tx))),
                acked: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
                dispatch_state: std::sync::Arc::new(std::sync::atomic::AtomicU8::new(
                    PROMPT_DISPATCH_STATE_PENDING,
                )),
                turn_barrier: None,
                barrier_emitted: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
                deferred_priority: std::sync::Arc::new(std::sync::atomic::AtomicU8::new(0)),
                rejected: std::sync::Arc::new(std::sync::Mutex::new(None)),
            },
            rx,
        )
    }

    /// Creates a `(receipt, rx)` pair bound weakly to the session's ordered `evt_tx` stream so
    /// acknowledging delivery automatically enqueues `DriverEvent::TurnActivated { turn_id,
    /// message_id }` into the SAME FIFO stream strictly after any prior-turn events still
    /// buffered in `evt_tx` and strictly before any events emitted for the new turn, without
    /// extending the lifetime of `evt_tx` past provider exit (R11-01 / R12-02).
    pub fn pair_with_event_stream(
        turn_id: String,
        message_id: Option<String>,
        evt_tx: mpsc::WeakSender<DriverEvent>,
    ) -> (Self, tokio::sync::oneshot::Receiver<Option<String>>) {
        let (tx, rx) = tokio::sync::oneshot::channel();
        (
            Self {
                tx: std::sync::Arc::new(std::sync::Mutex::new(Some(tx))),
                acked: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
                dispatch_state: std::sync::Arc::new(std::sync::atomic::AtomicU8::new(
                    PROMPT_DISPATCH_STATE_PENDING,
                )),
                turn_barrier: Some((turn_id, message_id, evt_tx)),
                barrier_emitted: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
                deferred_priority: std::sync::Arc::new(std::sync::atomic::AtomicU8::new(0)),
                rejected: std::sync::Arc::new(std::sync::Mutex::new(None)),
            },
            rx,
        )
    }

    /// Returns a cloned handle to the release-acquire acknowledgment flag without cloning the
    /// underlying `oneshot::Sender`, so callers can test `Acquire` happens-before visibility while
    /// preserving immediate channel-drop detection (R10-01).
    pub fn acked_flag(&self) -> std::sync::Arc<std::sync::atomic::AtomicBool> {
        std::sync::Arc::clone(&self.acked)
    }

    /// Returns a cloned handle to the atomic pre-dequeue dispatch state (`Pending` / `Dispatching`
    /// / `Cancelled`) without cloning `oneshot::Sender`.
    pub fn dispatch_state_flag(&self) -> std::sync::Arc<std::sync::atomic::AtomicU8> {
        std::sync::Arc::clone(&self.dispatch_state)
    }

    /// Atomically transitions `Pending -> Dispatching`. Returns `false` if the caller already
    /// timed out and cancelled this queued prompt before the driver dequeued it, in which case the
    /// driver MUST skip it with 0 bytes written to `shim.stdin`.
    pub fn try_begin_dispatch(&self) -> bool {
        self.dispatch_state
            .compare_exchange(
                PROMPT_DISPATCH_STATE_PENDING,
                PROMPT_DISPATCH_STATE_DISPATCHING,
                std::sync::atomic::Ordering::AcqRel,
                std::sync::atomic::Ordering::Acquire,
            )
            .is_ok()
    }

    /// Returns a cloned handle to the `TurnActivated` barrier-emitted flag without cloning
    /// `oneshot::Sender` (R11-01).
    pub fn barrier_emitted_flag(&self) -> std::sync::Arc<std::sync::atomic::AtomicBool> {
        std::sync::Arc::clone(&self.barrier_emitted)
    }

    /// Returns a cloned handle to the driver-deferred priority flag (`0` = not deferred;
    /// `DeferredPromptPriority::as_u8()` = deferred in driver queue awaiting peer delivery)
    /// without cloning `oneshot::Sender` (R15-01).
    pub fn deferred_priority_flag(&self) -> std::sync::Arc<std::sync::atomic::AtomicU8> {
        std::sync::Arc::clone(&self.deferred_priority)
    }

    /// Returns a cloned handle to the explicit write-rejection slot `(error, confirmed_unsent)`
    /// without cloning `oneshot::Sender` (R22-01 / R22-03).
    pub fn rejected_slot(&self) -> std::sync::Arc<std::sync::Mutex<Option<(String, bool)>>> {
        std::sync::Arc::clone(&self.rejected)
    }

    /// Rejects this prompt delivery with a confirmed-unsent error (`BrokenPipe` /
    /// `child_stdin_broken` / `ChannelClosed`) and immediately wakes the waiting daemon without
    /// emitting `TurnActivated` or marking `acked` (R22-01).
    pub fn reject_confirmed_unsent(&self, error: impl Into<String>) {
        if let Ok(mut g) = self.rejected.lock() {
            *g = Some((error.into(), true));
        }
        let _ = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take();
    }

    /// Rejects this prompt delivery with an uncertain outcome (e.g. `WriteAckTimedOut` where the
    /// write remains `InFlight` in the shim ledger) without cancelling SQLite `'prepared'` (R22-03).
    pub fn reject_uncertain(&self, error: impl Into<String>) {
        if let Ok(mut g) = self.rejected.lock() {
            *g = Some((error.into(), false));
        }
        let _ = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take();
    }

    /// Returns `true` iff `acknowledge*()` has already executed (`Acquire` ordering) (R10-01).
    pub fn is_acknowledged(&self) -> bool {
        self.acked.load(std::sync::atomic::Ordering::Acquire)
    }

    /// Async driver-loop acknowledgment (R11-01): awaits sending `DriverEvent::TurnActivated`
    /// onto `evt_tx` strictly BEFORE setting `acked = true` and resolving the `oneshot` receipt,
    /// guaranteeing backpressure-safe FIFO ordering even when `evt_tx` is full.
    pub async fn acknowledge_on(
        &self,
        message_id: Option<String>,
        evt_tx: &mpsc::Sender<DriverEvent>,
        turn_id: &str,
    ) {
        if !self
            .barrier_emitted
            .swap(true, std::sync::atomic::Ordering::AcqRel)
        {
            let _ = evt_tx
                .send(DriverEvent::TurnActivated {
                    turn_id: turn_id.to_string(),
                    message_id: message_id.clone(),
                })
                .await;
        }
        self.complete_ack_only(message_id);
    }

    /// Acknowledges delivery WITHOUT emitting `DriverEvent::TurnActivated` (used when a driver
    /// deduplicates a retried `message_id` or injects a native mid-turn steer directly into the
    /// running upstream turn). Does NOT mark `deferred_priority` because the prompt is NOT waiting
    /// in an in-memory driver queue (R12-01 / R15-01).
    pub fn acknowledge_without_activating(&self, message_id: Option<String>) {
        self.barrier_emitted
            .store(true, std::sync::atomic::Ordering::Release);
        self.complete_ack_only(message_id);
    }

    /// Acknowledges delivery WITHOUT emitting `DriverEvent::TurnActivated` AND signals that this
    /// prompt was parked in a driver-internal in-memory queue (`priority`) before reaching the
    /// upstream peer, so the daemon durably persists it in `driver_deferred_prompts` until
    /// `DriverEvent::TurnActivated` confirms actual peer delivery (R15-01).
    pub fn acknowledge_deferred_in_queue(
        &self,
        message_id: Option<String>,
        priority: DeferredPromptPriority,
    ) {
        self.deferred_priority
            .store(priority.as_u8(), std::sync::atomic::Ordering::Release);
        self.barrier_emitted
            .store(true, std::sync::atomic::Ordering::Release);
        self.complete_ack_only(message_id);
    }

    /// Confirms that the driver's command receive loop dequeued the `SendPrompt` command.
    /// If bound to an ordered `evt_tx` stream and `TurnActivated` has not yet been emitted,
    /// enqueues `DriverEvent::TurnActivated` onto that `evt_tx` strictly BEFORE setting
    /// `acked = true` and waking `oneshot::Sender` (R10-01 / R11-01).
    /// Idempotent and poison-safe (zero `unwrap`/`expect`).
    pub fn acknowledge(&self, message_id: Option<String>) {
        if let Some((ref tid, ref mid_hint, ref weak_evt_tx)) = self.turn_barrier
            && !self
                .barrier_emitted
                .swap(true, std::sync::atomic::Ordering::AcqRel)
            && let Some(evt_tx) = weak_evt_tx.upgrade()
        {
            let turn_evt = DriverEvent::TurnActivated {
                turn_id: tid.clone(),
                message_id: message_id.clone().or_else(|| mid_hint.clone()),
            };
            match evt_tx.try_send(turn_evt) {
                Ok(()) | Err(mpsc::error::TrySendError::Closed(_)) => {}
                Err(mpsc::error::TrySendError::Full(ev)) => {
                    if let Ok(rt) = tokio::runtime::Handle::try_current() {
                        rt.spawn(async move {
                            let _ = evt_tx.send(ev).await;
                        });
                    }
                }
            }
        }
        self.complete_ack_only(message_id);
    }

    fn complete_ack_only(&self, message_id: Option<String>) {
        let sender = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take();
        if let Some(tx) = sender {
            self.acked.store(true, std::sync::atomic::Ordering::Release);
            let _ = tx.send(message_id);
        }
    }
}

type PermissionDeliveryTx = tokio::sync::oneshot::Sender<Result<(), String>>;

/// One-shot wire-delivery confirmation for `DriverCommand::ResolvePermission` (R20-03).
/// Kept cheaply `Clone`-able via `Arc<Mutex<Option<oneshot::Sender<...>>>>` so `DriverCommand`
/// keeps `#[derive(Debug, Clone)]`.
#[derive(Clone)]
pub struct PermissionDeliveryReceipt {
    tx: Arc<std::sync::Mutex<Option<PermissionDeliveryTx>>>,
}

impl std::fmt::Debug for PermissionDeliveryReceipt {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let pending = self.tx.lock().map(|g| g.is_some()).unwrap_or(false);
        f.debug_struct("PermissionDeliveryReceipt")
            .field("pending", &pending)
            .finish()
    }
}

impl PermissionDeliveryReceipt {
    pub fn new() -> (Self, tokio::sync::oneshot::Receiver<Result<(), String>>) {
        let (tx, rx) = tokio::sync::oneshot::channel();
        (
            Self {
                tx: Arc::new(std::sync::Mutex::new(Some(tx))),
            },
            rx,
        )
    }

    pub fn confirm_ok(&self) {
        if let Some(tx) = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take()
        {
            let _ = tx.send(Ok(()));
        }
    }

    pub fn confirm_err(&self, err: impl Into<String>) {
        if let Some(tx) = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take()
        {
            let _ = tx.send(Err(err.into()));
        }
    }
}

type ConfirmUncertainPromptTx = tokio::sync::oneshot::Sender<bool>;

/// One-shot acknowledgment for `DriverCommand::ConfirmUncertainPrompt` (R23-01).
/// Resolves to `true` when the live driver promoted a matching timed-out prompt into active turn
/// state, or `false` when it had already been promoted (e.g. by early peer stdout) or was absent.
#[derive(Clone)]
pub struct ConfirmUncertainPromptReceipt {
    tx: Arc<std::sync::Mutex<Option<ConfirmUncertainPromptTx>>>,
}

impl std::fmt::Debug for ConfirmUncertainPromptReceipt {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let pending = self.tx.lock().map(|g| g.is_some()).unwrap_or(false);
        f.debug_struct("ConfirmUncertainPromptReceipt")
            .field("pending", &pending)
            .finish()
    }
}

impl ConfirmUncertainPromptReceipt {
    pub fn new() -> (Self, tokio::sync::oneshot::Receiver<bool>) {
        let (tx, rx) = tokio::sync::oneshot::channel();
        (
            Self {
                tx: Arc::new(std::sync::Mutex::new(Some(tx))),
            },
            rx,
        )
    }

    pub fn resolve(&self, promoted: bool) {
        if let Some(tx) = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take()
        {
            let _ = tx.send(promoted);
        }
    }
}

type WriteStatusQueryTx =
    tokio::sync::oneshot::Sender<Option<orbit_shim::ShimWriteStatusQueryResult>>;

/// One-shot acknowledgment for `DriverCommand::QueryWriteStatus` (R25-01).
/// Allows `orbit-daemon` to query the surviving shim's non-blocking `WriteIdempotencyLedger`
/// **in-band** over the live driver's ALREADY-ATTACHED UDS even when the socket path on disk has
/// been temporarily moved/unlinked.
#[derive(Clone)]
pub struct WriteStatusQueryReceipt {
    tx: Arc<std::sync::Mutex<Option<WriteStatusQueryTx>>>,
}

impl std::fmt::Debug for WriteStatusQueryReceipt {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let pending = self.tx.lock().map(|g| g.is_some()).unwrap_or(false);
        f.debug_struct("WriteStatusQueryReceipt")
            .field("pending", &pending)
            .finish()
    }
}

impl WriteStatusQueryReceipt {
    pub fn new() -> (
        Self,
        tokio::sync::oneshot::Receiver<Option<orbit_shim::ShimWriteStatusQueryResult>>,
    ) {
        let (tx, rx) = tokio::sync::oneshot::channel();
        (
            Self {
                tx: Arc::new(std::sync::Mutex::new(Some(tx))),
            },
            rx,
        )
    }

    pub fn resolve(&self, result: Option<orbit_shim::ShimWriteStatusQueryResult>) {
        if let Some(tx) = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take()
        {
            let _ = tx.send(result);
        }
    }
}

const CTRL_STATE_PENDING: u8 = 0;
const CTRL_STATE_DISPATCHED: u8 = 1;
const CTRL_STATE_CANCELLED: u8 = 2;

/// Subset of fields physically delivered to the peer before a mid-batch transport failure (`R36-02`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ControlAppliedFields {
    pub mode: Option<SessionMode>,
    pub model: Option<String>,
    pub effort: Option<ReasoningEffort>,
    pub fast_mode: Option<bool>,
}

impl ControlAppliedFields {
    pub fn is_empty(&self) -> bool {
        self.mode.is_none()
            && self.model.is_none()
            && self.effort.is_none()
            && self.fast_mode.is_none()
    }
}

/// Fields already durably persisted onto `agents` inside `orbit-store`'s `IMMEDIATE` control
/// settlement transaction (respecting monotonic `rpc_id_num` ordering, `R38-02`). Daemon setters
/// MUST NOT overwrite these fields after receiving the receipt; instead they read back authoritative
/// SQLite state so out-of-order late confirmations can never revert newer values!
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ControlPersistedFields {
    pub mode: bool,
    pub model: bool,
    pub effort: bool,
    pub fast_mode: bool,
}

impl ControlPersistedFields {
    pub fn any(&self) -> bool {
        self.mode || self.model || self.effort || self.fast_mode
    }

    pub fn mark_field(&mut self, field: &str) {
        match field {
            "mode" => self.mode = true,
            "model" => self.model = true,
            "effort" => self.effort = true,
            "fast_mode" => self.fast_mode = true,
            _ => {}
        }
    }
}

/// Authoritative driver outcome for live runtime control commands (`R36-01` / `R36-02` / `R38-02`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ControlCommandOutcome {
    /// All requested sub-operations persisted & confirmed (or local-only).
    Applied { persisted: ControlPersistedFields },
    /// Rejected before ANY outbound bytes were written, on write failure, peer rejection, or
    /// SQLite settlement failure.
    Rejected { error: String },
    /// Earlier sub-operations succeeded before a subsequent step failed. Daemon reconciles ONLY
    /// non-persisted `applied` fields so local DB converges with the peer while returning `Err`.
    PartialDelivery {
        error: String,
        applied: ControlAppliedFields,
        persisted: ControlPersistedFields,
        transport_failure: bool,
    },
}

impl ControlCommandOutcome {
    pub const fn applied_local_only() -> Self {
        Self::Applied {
            persisted: ControlPersistedFields {
                mode: false,
                model: false,
                effort: false,
                fast_mode: false,
            },
        }
    }
}

type ControlAckSlot =
    Arc<std::sync::Mutex<Option<tokio::sync::oneshot::Sender<ControlCommandOutcome>>>>;

/// Caller-side handle for awaiting or cancelling a live control command (`R36-01`). Holds ONLY
/// the shared atomic cancellation gate and `oneshot::Receiver` (NEVER the `oneshot::Sender`), so
/// if the driver actor exits and drops `ControlCommandReceipt`, `rx` resolves immediately with
/// `RecvError`.
pub struct ControlCommandHandle {
    op_id: String,
    state: Arc<std::sync::atomic::AtomicU8>,
    pub rx: tokio::sync::oneshot::Receiver<ControlCommandOutcome>,
}

impl ControlCommandHandle {
    pub fn op_id(&self) -> &str {
        &self.op_id
    }

    /// Atomically transitions `Pending -> Cancelled` on caller timeout (`R36-01`). Returns `true`
    /// if the command was cancelled strictly before the driver began executing it; returns `false`
    /// if dispatch had already begun (caller MUST treat as in-flight and reconcile via `op_id`).
    pub fn cancel_if_pending(&self) -> bool {
        self.state
            .compare_exchange(
                CTRL_STATE_PENDING,
                CTRL_STATE_CANCELLED,
                std::sync::atomic::Ordering::AcqRel,
                std::sync::atomic::Ordering::Acquire,
            )
            .is_ok()
    }
}

impl Drop for ControlCommandHandle {
    /// Atomically cancels a still-`Pending` queued command whenever the caller task drops/aborts
    /// before the driver dequeues it (`R37-03`). Commands already claimed as `Dispatched` remain
    /// untouched so `R37-02`'s caller-independent durable reconciliation path completes them.
    fn drop(&mut self) {
        let _ = self.cancel_if_pending();
    }
}

/// Cloneable one-shot receipt + atomic cancellation gate for live runtime `SetMode` / `SetConfig`
/// / `UpdateSettings` control RPCs (`R35-02` / `R36-01` / `R36-02`).
#[derive(Debug, Clone)]
pub struct ControlCommandReceipt {
    op_id: String,
    state: Arc<std::sync::atomic::AtomicU8>,
    tx: ControlAckSlot,
}

impl ControlCommandReceipt {
    pub fn new() -> (Self, ControlCommandHandle) {
        let (tx, rx) = tokio::sync::oneshot::channel();
        let op_id = format!("ctrl_{}", uuid::Uuid::new_v4().simple());
        let state = Arc::new(std::sync::atomic::AtomicU8::new(CTRL_STATE_PENDING));
        (
            Self {
                op_id: op_id.clone(),
                state: Arc::clone(&state),
                tx: Arc::new(std::sync::Mutex::new(Some(tx))),
            },
            ControlCommandHandle { op_id, state, rx },
        )
    }

    pub fn op_id(&self) -> &str {
        &self.op_id
    }

    /// Atomically transitions `Pending -> Dispatched`. Returns `false` if the caller already
    /// timed out and cancelled this queued command before execution began (`R36-01`), in which
    /// case the driver MUST skip it with 0 DB mutations and 0 bytes written to `shim.stdin`.
    pub fn try_begin_dispatch(&self) -> bool {
        self.state
            .compare_exchange(
                CTRL_STATE_PENDING,
                CTRL_STATE_DISPATCHED,
                std::sync::atomic::Ordering::AcqRel,
                std::sync::atomic::Ordering::Acquire,
            )
            .is_ok()
    }

    pub fn has_live_waiter(&self) -> bool {
        self.tx
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|tx| !tx.is_closed()))
            .unwrap_or(false)
    }

    pub fn send(&self, outcome: ControlCommandOutcome) {
        if let Ok(mut guard) = self.tx.lock()
            && let Some(tx) = guard.take()
        {
            let _ = tx.send(outcome);
        }
    }
}
