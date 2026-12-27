//! Core notifications, event subscriber coalescing, and bounded binary terminal queues.

use super::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SubscribeOptions {
    pub min_interval_ms: u64,
    pub include_terminal_raw_bytes: bool,
}

impl Default for SubscribeOptions {
    fn default() -> Self {
        Self {
            min_interval_ms: 0,
            include_terminal_raw_bytes: true,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum CoreNotification {
    FleetChanged {
        revision: u64,
    },
    HostChanged {
        revision: u64,
        host_id: String,
    },
    TimelineChanged {
        revision: u64,
        host_id: String,
        agent_id: String,
    },
    GitChanged {
        revision: u64,
        host_id: String,
        cwd: String,
    },
    TerminalChanged {
        revision: u64,
        host_id: String,
        slot: u8,
        raw_bytes: Vec<u8>,
    },
    /// Lightweight ephemeral notification fired exclusively when a remote device updates or clears
    /// a live composer draft (text or pre-creation config). Never triggers fleet/host/stage churn.
    ComposerDraftChanged {
        revision: u64,
        host_id: String,
        scope_key: String,
    },
    /// Fired whenever strongly-typed cross-device UI preferences (`ClientUiPreferencesView`) change
    /// locally, via Daemon real-time sync, or via E2EE Cloud Vault merge.
    UiPreferencesChanged {
        revision: u64,
    },
}

impl CoreNotification {
    #[inline]
    pub(super) fn affects_sidebar(&self) -> bool {
        matches!(
            self,
            Self::FleetChanged { .. }
                | Self::HostChanged { .. }
                | Self::GitChanged { .. }
                | Self::UiPreferencesChanged { .. }
        )
    }

    #[inline]
    pub(super) fn set_revision(&mut self, next_revision: u64) {
        match self {
            Self::FleetChanged { revision }
            | Self::HostChanged { revision, .. }
            | Self::TimelineChanged { revision, .. }
            | Self::GitChanged { revision, .. }
            | Self::TerminalChanged { revision, .. }
            | Self::ComposerDraftChanged { revision, .. }
            | Self::UiPreferencesChanged { revision } => *revision = next_revision,
        }
    }
}

pub trait CoreEventSubscriber: Send + Sync {
    fn on_notification(&self, event: CoreNotification);
}

pub(super) const MAX_TERMINAL_RAW_HISTORY_BYTES: usize = 256 * 1024;
pub(super) const MAX_TERMINAL_BINARY_QUEUE_BYTES: usize = 2 * 1024 * 1024;
pub(super) const MAX_PENDING_SLOT_FRAMES: usize = 64;
pub(super) const TERMINAL_RESYNC_RESET_SEQ: &[u8] = b"\x1b[0m\x1b[2J\x1b[H";

/// A drained chunk from [`TerminalBinaryReceiver`] carrying raw PTY bytes alongside an explicit
/// resync flag. When `is_resync` is `true` (queue overflow or daemon reconnect snapshot), native
/// terminal surfaces (e.g., `libghostty`) should emit a full terminal reset (`ESC c`) before
/// feeding `bytes`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TerminalBinaryChunk {
    pub bytes: Vec<u8>,
    pub is_resync: bool,
}

#[derive(Default)]
pub(super) struct TerminalBinaryQueueState {
    /// Whole atomic chunks queued for delivery (never sliced mid-UTF-8 / mid-ANSI on overflow).
    pub(super) chunks: VecDeque<Vec<u8>>,
    pub(super) pending_bytes: usize,
    pub(super) overflowed: bool,
    pub(super) resync_pending: bool,
    pub(super) closed: bool,
}

pub(super) struct TerminalBinaryQueue {
    pub(super) state: Mutex<TerminalBinaryQueueState>,
    pub(super) notify: tokio::sync::Notify,
    pub(super) max_bytes: usize,
}

impl TerminalBinaryQueue {
    pub(super) fn new(initial_bytes: Vec<u8>) -> Self {
        Self::new_with_cap(initial_bytes, MAX_TERMINAL_BINARY_QUEUE_BYTES)
    }

    pub(super) fn new_with_cap(initial_bytes: Vec<u8>, max_bytes: usize) -> Self {
        let cap = max_bytes.max(TERMINAL_RESYNC_RESET_SEQ.len());
        let mut chunks = VecDeque::new();
        let mut pending_bytes = 0;
        let mut overflowed = false;
        if !initial_bytes.is_empty() {
            if initial_bytes.len() <= cap {
                pending_bytes = initial_bytes.len();
                chunks.push_back(initial_bytes);
            } else {
                // Never slice arbitrary bytes out of an oversized replay buffer; emit a clean reset.
                overflowed = true;
                let reset = TERMINAL_RESYNC_RESET_SEQ.to_vec();
                pending_bytes = reset.len();
                chunks.push_back(reset);
            }
        }
        Self {
            state: Mutex::new(TerminalBinaryQueueState {
                chunks,
                pending_bytes,
                overflowed,
                resync_pending: overflowed,
                closed: false,
            }),
            notify: tokio::sync::Notify::new(),
            max_bytes: cap,
        }
    }

    #[cfg(test)]
    pub(super) fn push_with_resync(
        &self,
        data: &[u8],
        make_resync: impl FnOnce() -> Vec<u8>,
    ) -> bool {
        self.push_frame(data, false, make_resync)
    }

    pub(super) fn push_frame(
        &self,
        data: &[u8],
        is_snapshot: bool,
        make_resync: impl FnOnce() -> Vec<u8>,
    ) -> bool {
        if data.is_empty() {
            return !self.is_closed();
        }
        let Ok(mut guard) = self.state.lock() else {
            return false;
        };
        if guard.closed {
            return false;
        }
        if is_snapshot {
            // A full reconnect snapshot supersedes any earlier buffered output; discard stale
            // chunks and flag `resync_pending` so surfaces reset cleanly before applying it.
            guard.chunks.clear();
            guard.pending_bytes = 0;
            guard.resync_pending = true;
            if data.len() <= self.max_bytes {
                guard.pending_bytes = data.len();
                guard.chunks.push_back(data.to_vec());
            } else {
                guard.overflowed = true;
                let mut resync = make_resync();
                if resync.is_empty() || resync.len() > self.max_bytes {
                    resync = TERMINAL_RESYNC_RESET_SEQ.to_vec();
                }
                guard.pending_bytes = resync.len();
                guard.chunks.push_back(resync);
            }
        } else if guard.pending_bytes.saturating_add(data.len()) > self.max_bytes {
            guard.overflowed = true;
            guard.resync_pending = true;
            guard.chunks.clear();
            guard.pending_bytes = 0;

            let mut resync = make_resync();
            if resync.is_empty() || !resync.starts_with(TERMINAL_RESYNC_RESET_SEQ) {
                let mut prefixed =
                    Vec::with_capacity(TERMINAL_RESYNC_RESET_SEQ.len() + resync.len());
                prefixed.extend_from_slice(TERMINAL_RESYNC_RESET_SEQ);
                prefixed.extend_from_slice(&resync);
                resync = prefixed;
            }
            if resync.len() > self.max_bytes {
                // Even a clean screen resync exceeded a tiny test/safety cap: emit pure reset
                // rather than ever slicing mid-UTF-8 or mid-ANSI escape sequences.
                resync = TERMINAL_RESYNC_RESET_SEQ.to_vec();
            }
            guard.pending_bytes = resync.len();
            guard.chunks.push_back(resync);
        } else {
            guard.pending_bytes += data.len();
            guard.chunks.push_back(data.to_vec());
        }
        drop(guard);
        self.notify.notify_one();
        true
    }

    pub(super) fn is_closed(&self) -> bool {
        self.state.lock().map(|g| g.closed).unwrap_or(true)
    }

    pub(super) fn close(&self) {
        if let Ok(mut guard) = self.state.lock() {
            guard.closed = true;
            guard.chunks.clear();
            guard.pending_bytes = 0;
        }
        self.notify.notify_waiters();
    }

    pub(super) fn drain_chunk_locked(
        guard: &mut TerminalBinaryQueueState,
    ) -> Option<TerminalBinaryChunk> {
        if guard.chunks.is_empty() {
            return None;
        }
        let bytes = if guard.chunks.len() == 1 {
            guard.chunks.pop_front().unwrap_or_default()
        } else {
            let mut merged = Vec::with_capacity(guard.pending_bytes);
            while let Some(chunk) = guard.chunks.pop_front() {
                merged.extend_from_slice(&chunk);
            }
            merged
        };
        let is_resync = guard.resync_pending || guard.overflowed;
        guard.pending_bytes = 0;
        guard.overflowed = false;
        guard.resync_pending = false;
        Some(TerminalBinaryChunk { bytes, is_resync })
    }

    pub(super) fn take_pending(&self) -> Option<Vec<u8>> {
        self.take_pending_chunk().map(|c| c.bytes)
    }

    pub(super) fn take_pending_chunk(&self) -> Option<TerminalBinaryChunk> {
        let Ok(mut guard) = self.state.lock() else {
            return None;
        };
        Self::drain_chunk_locked(&mut guard)
    }
}

pub(super) struct TerminalBinarySubscriberEntry {
    pub(super) subscription_id: String,
    pub(super) host_id: String,
    pub(super) terminal_id: String,
    pub(super) slot_fallback: Option<u8>,
    pub(super) queue: Arc<TerminalBinaryQueue>,
}

pub(super) fn matches_terminal_binary_subscriber(
    sub: &TerminalBinarySubscriberEntry,
    host_id: &str,
    slot: u8,
    resolved_terminal_id: Option<&str>,
) -> bool {
    if sub.host_id != host_id {
        return false;
    }
    if !sub.terminal_id.is_empty() {
        resolved_terminal_id == Some(sub.terminal_id.as_str())
    } else {
        sub.slot_fallback == Some(slot)
    }
}

pub(super) fn append_terminal_history_or_resync(
    buf: &mut Vec<u8>,
    chunk: &[u8],
    cap: usize,
    make_resync: impl FnOnce() -> Vec<u8>,
) {
    if chunk.is_empty() {
        return;
    }
    if buf.len().saturating_add(chunk.len()) <= cap {
        buf.extend_from_slice(chunk);
        return;
    }
    let resync = make_resync();
    if !resync.is_empty() && resync.len() <= cap {
        *buf = resync;
    } else {
        *buf = TERMINAL_RESYNC_RESET_SEQ.to_vec();
    }
}

pub(super) fn push_pending_slot_frame(
    queue: &mut VecDeque<TerminalBinaryFrame>,
    frame: TerminalBinaryFrame,
) {
    // Coalesce consecutive Resize frames so only the latest viewport dimensions are sent
    if matches!(frame, TerminalBinaryFrame::Resize { .. }) {
        queue.retain(|existing| !matches!(existing, TerminalBinaryFrame::Resize { .. }));
    }
    while queue.len() >= MAX_PENDING_SLOT_FRAMES {
        queue.pop_front();
    }
    queue.push_back(frame);
}

/// Dedicated low-latency binary PTY byte stream receiver for a single `(host_id, terminal_id)`.
pub struct TerminalBinaryReceiver {
    pub(super) subscription_id: String,
    pub(super) queue: Arc<TerminalBinaryQueue>,
}

impl TerminalBinaryReceiver {
    pub fn subscription_id(&self) -> &str {
        &self.subscription_id
    }

    /// Non-blocking drain of currently buffered raw bytes.
    pub fn try_recv(&self) -> Option<Vec<u8>> {
        self.queue.take_pending()
    }

    /// Non-blocking drain of currently buffered raw bytes along with resync metadata.
    pub fn try_recv_chunk(&self) -> Option<TerminalBinaryChunk> {
        self.queue.take_pending_chunk()
    }

    /// Close this receiver immediately and wake any blocked `recv` / `recv_chunk` waiter.
    pub fn close(&self) {
        self.queue.close();
    }

    /// Returns `true` once closed or unsubscribed.
    pub fn is_closed(&self) -> bool {
        self.queue.is_closed()
    }

    /// Await the next raw PTY byte chunk. Returns `None` once unsubscribed or terminal is closed.
    pub async fn recv(&mut self) -> Option<Vec<u8>> {
        self.recv_chunk().await.map(|c| c.bytes)
    }

    /// Await the next raw PTY byte chunk with explicit resync metadata (`is_resync = true` on
    /// queue overflow or daemon reconnect snapshot). Returns `None` once closed.
    pub async fn recv_chunk(&mut self) -> Option<TerminalBinaryChunk> {
        loop {
            let notified = self.queue.notify.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();

            if let Ok(mut guard) = self.queue.state.lock() {
                if let Some(chunk) = TerminalBinaryQueue::drain_chunk_locked(&mut guard) {
                    return Some(chunk);
                }
                if guard.closed {
                    return None;
                }
            } else {
                return None;
            }

            notified.await;
        }
    }
}

impl Drop for TerminalBinaryReceiver {
    fn drop(&mut self) {
        self.queue.close();
    }
}

const MAX_COALESCED_TERMINAL_BYTES: usize = 128 * 1024;
const MAX_COALESCER_SLOTS: usize = 256;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(super) enum CoalesceTopic {
    Fleet,
    Host(String),
    Git(String, String),
    Timeline(String, String),
    Terminal(String, u8),
}

pub(super) struct CoalesceSlot<T> {
    pub(super) last_emit: Option<tokio::time::Instant>,
    pub(super) pending: Option<T>,
    pub(super) timer_scheduled: bool,
}

impl<T> Default for CoalesceSlot<T> {
    fn default() -> Self {
        Self {
            last_emit: None,
            pending: None,
            timer_scheduled: false,
        }
    }
}

/// Generic topic-keyed coalescer with lazy bounded map pruning (zero per-event idle eviction tasks).
pub(super) struct TopicCoalescer<K: Eq + std::hash::Hash + Clone, V> {
    slots: HashMap<K, CoalesceSlot<V>>,
    soft_cap: usize,
}

impl<K: Eq + std::hash::Hash + Clone, V> TopicCoalescer<K, V> {
    pub(super) fn new(soft_cap: usize) -> Self {
        Self {
            slots: HashMap::new(),
            soft_cap: soft_cap.max(16),
        }
    }

    #[cfg(test)]
    pub(super) fn len(&self) -> usize {
        self.slots.len()
    }

    #[cfg(test)]
    pub(super) fn prune_idle(&mut self, now: tokio::time::Instant, retention: Duration) {
        self.slots.retain(|_, slot| {
            slot.timer_scheduled
                || slot.pending.is_some()
                || slot
                    .last_emit
                    .is_some_and(|last| now.saturating_duration_since(last) < retention)
        });
    }

    /// Prune idle slots once map size reaches `soft_cap`, without spawning background tasks.
    fn prune_idle_if_needed(&mut self, now: tokio::time::Instant, retention: Duration) {
        if self.slots.len() < self.soft_cap {
            return;
        }
        self.slots.retain(|_, slot| {
            slot.timer_scheduled
                || slot.pending.is_some()
                || slot
                    .last_emit
                    .is_some_and(|last| now.saturating_duration_since(last) < retention)
        });
        let hard_cap = self.soft_cap.saturating_mul(2);
        if self.slots.len() >= hard_cap {
            let mut idle_keys: Vec<(K, Option<tokio::time::Instant>)> = self
                .slots
                .iter()
                .filter(|(_, slot)| !slot.timer_scheduled && slot.pending.is_none())
                .map(|(k, slot)| (k.clone(), slot.last_emit))
                .collect();
            idle_keys.sort_by_key(|(_, ts)| *ts);
            let to_drop = self.slots.len().saturating_sub(self.soft_cap);
            for (k, _) in idle_keys.into_iter().take(to_drop) {
                self.slots.remove(&k);
            }
        }
    }

    /// Record an inbound event for `key`.
    /// Returns `(emit_now, schedule_trailing_after)`:
    /// - `(true, None)`: caller emits immediately (leading edge).
    /// - `(false, Some(wait))`: caller spawns a single trailing flush timer after `wait`.
    /// - `(false, None)`: merged into an already-scheduled trailing flush.
    pub(super) fn record(
        &mut self,
        key: K,
        now: tokio::time::Instant,
        interval: Duration,
        retention: Duration,
        merge_pending: impl FnOnce(&mut Option<V>),
    ) -> (bool, Option<Duration>) {
        self.prune_idle_if_needed(now, retention);
        let slot = self.slots.entry(key).or_default();
        let elapsed = slot.last_emit.map(|t| now.saturating_duration_since(t));
        if !slot.timer_scheduled && elapsed.is_none_or(|d| d >= interval) {
            slot.last_emit = Some(now);
            (true, None)
        } else {
            merge_pending(&mut slot.pending);
            if !slot.timer_scheduled {
                slot.timer_scheduled = true;
                let wait = elapsed
                    .map(|d| interval.saturating_sub(d))
                    .unwrap_or(interval);
                (false, Some(wait))
            } else {
                (false, None)
            }
        }
    }

    pub(super) fn take_trailing(&mut self, key: &K, now: tokio::time::Instant) -> Option<V> {
        let slot = self.slots.get_mut(key)?;
        slot.timer_scheduled = false;
        let ev = slot.pending.take()?;
        slot.last_emit = Some(now);
        Some(ev)
    }
}

pub(super) struct StripTerminalBytesSubscriber {
    pub(super) downstream: Arc<dyn CoreEventSubscriber>,
}

impl CoreEventSubscriber for StripTerminalBytesSubscriber {
    fn on_notification(&self, mut event: CoreNotification) {
        if let CoreNotification::TerminalChanged {
            ref mut raw_bytes, ..
        } = event
        {
            raw_bytes.clear();
        }
        self.downstream.on_notification(event);
    }
}

pub(super) struct CoalescingSubscriber {
    pub(super) downstream: Arc<dyn CoreEventSubscriber>,
    pub(super) runtime_handle: tokio::runtime::Handle,
    pub(super) interval: Duration,
    pub(super) include_terminal_raw_bytes: bool,
    pub(super) coalescer: Arc<Mutex<TopicCoalescer<CoalesceTopic, CoreNotification>>>,
}

impl CoalescingSubscriber {
    pub(super) fn new(
        downstream: Arc<dyn CoreEventSubscriber>,
        runtime_handle: tokio::runtime::Handle,
        interval: Duration,
        include_terminal_raw_bytes: bool,
    ) -> Self {
        Self::new_with_cap(
            downstream,
            runtime_handle,
            interval,
            include_terminal_raw_bytes,
            MAX_COALESCER_SLOTS,
        )
    }

    pub(super) fn new_with_cap(
        downstream: Arc<dyn CoreEventSubscriber>,
        runtime_handle: tokio::runtime::Handle,
        interval: Duration,
        include_terminal_raw_bytes: bool,
        soft_cap: usize,
    ) -> Self {
        Self {
            downstream,
            runtime_handle,
            interval,
            include_terminal_raw_bytes,
            coalescer: Arc::new(Mutex::new(TopicCoalescer::new(soft_cap))),
        }
    }

    pub(super) fn meta_interval(&self) -> Duration {
        self.interval.saturating_mul(2)
    }

    fn normalize_leading(&self, mut event: CoreNotification) -> CoreNotification {
        if !self.include_terminal_raw_bytes
            && let CoreNotification::TerminalChanged {
                ref mut raw_bytes, ..
            } = event
        {
            raw_bytes.clear();
        }
        event
    }

    fn merge_pending(&self, slot_pending: &mut Option<CoreNotification>, event: CoreNotification) {
        match event {
            CoreNotification::TerminalChanged {
                revision,
                host_id,
                slot: term_slot,
                raw_bytes,
            } => match slot_pending {
                Some(CoreNotification::TerminalChanged {
                    revision: prev_rev,
                    raw_bytes: prev_bytes,
                    ..
                }) => {
                    *prev_rev = revision;
                    if self.include_terminal_raw_bytes {
                        prev_bytes.extend_from_slice(&raw_bytes);
                        if prev_bytes.len() > MAX_COALESCED_TERMINAL_BYTES {
                            let excess = prev_bytes.len() - MAX_COALESCED_TERMINAL_BYTES;
                            prev_bytes.drain(..excess);
                        }
                    } else {
                        prev_bytes.clear();
                    }
                }
                _ => {
                    *slot_pending = Some(CoreNotification::TerminalChanged {
                        revision,
                        host_id,
                        slot: term_slot,
                        raw_bytes: if self.include_terminal_raw_bytes {
                            raw_bytes
                        } else {
                            Vec::new()
                        },
                    });
                }
            },
            other => {
                *slot_pending = Some(other);
            }
        }
    }
}

impl CoreEventSubscriber for CoalescingSubscriber {
    fn on_notification(&self, event: CoreNotification) {
        let (topic, interval) = match &event {
            CoreNotification::FleetChanged { .. } => (CoalesceTopic::Fleet, self.meta_interval()),
            CoreNotification::HostChanged { host_id, .. } => {
                (CoalesceTopic::Host(host_id.clone()), self.meta_interval())
            }
            CoreNotification::GitChanged { host_id, cwd, .. } => (
                CoalesceTopic::Git(host_id.clone(), cwd.clone()),
                self.meta_interval(),
            ),
            CoreNotification::TimelineChanged {
                host_id, agent_id, ..
            } => (
                CoalesceTopic::Timeline(host_id.clone(), agent_id.clone()),
                self.interval,
            ),
            CoreNotification::TerminalChanged { host_id, slot, .. } => (
                CoalesceTopic::Terminal(host_id.clone(), *slot),
                self.interval,
            ),
            CoreNotification::ComposerDraftChanged { .. }
            | CoreNotification::UiPreferencesChanged { .. } => {
                self.downstream.on_notification(event);
                return;
            }
        };

        let now = tokio::time::Instant::now();
        let retention = self.meta_interval().max(self.interval);
        let mut leading_event: Option<CoreNotification> = Some(event);
        let (emit_now, schedule_after) = if let Ok(mut guard) = self.coalescer.lock() {
            guard.record(topic.clone(), now, interval, retention, |slot_pending| {
                if let Some(ev) = leading_event.take() {
                    self.merge_pending(slot_pending, ev);
                }
            })
        } else {
            (true, None)
        };

        if emit_now {
            if let Some(ev) = leading_event {
                self.downstream.on_notification(self.normalize_leading(ev));
            }
        } else if let Some(wait) = schedule_after {
            let coalescer = Arc::clone(&self.coalescer);
            let downstream = Arc::clone(&self.downstream);
            self.runtime_handle.spawn(async move {
                tokio::time::sleep(wait).await;
                let ready = coalescer
                    .lock()
                    .ok()
                    .and_then(|mut g| g.take_trailing(&topic, tokio::time::Instant::now()));
                if let Some(ev) = ready {
                    downstream.on_notification(ev);
                }
            });
        }
    }
}
