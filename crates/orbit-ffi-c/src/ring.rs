//! Dual-priority MPSC ingress (Control 0ms immediate / Data 8ms & 16 KiB coalescer with automatic
//! `AssistantAppendDelta` tail extraction + 4 MiB background `RESYNC_REQUIRED` collapse) and
//! race-free `SeqCst` Eventcount cross-thread wakeup (`#[forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, RwLock};
use std::time::{Duration, Instant};

use orbit_protocol::{
    OrbitAuxCodec, OrbitRecordKind, RECORD_FLAG_IS_THINKING, RECORD_FLAG_STREAMING, TimelineEvent,
    TimelinePayload, split_payload_for_record,
};

use crate::abi::{ORBIT_PAGE_FLAG_RESYNC_SNAPSHOT, OrbitRecordHeaderC, OrbitStreamKind};
use crate::slab::{OrbitBatchPage, OrbitPagePool, PageBuilder, StagedRecordInput};

/// Target micro-batch window for high-frequency Data Lane streaming (`8 ms` / `16 KiB`).
pub const DATA_COALESCE_WINDOW: Duration = Duration::from_millis(8);
pub const DATA_COALESCE_THRESHOLD_BYTES: usize = 16 * 1024;
/// Unconsumed Data Lane backlog ceiling (`4 MiB`) before background `RESYNC_REQUIRED` collapse.
pub const MAX_UNCONSUMED_DATA_BYTES: usize = 4 * 1024 * 1024;

const EVENTCOUNT_PARKING_BIT: u64 = 1;
const EVENTCOUNT_EPOCH_STEP: u64 = 2;

/// Lock-free Eventcount preventing lost-wakeup races between multi-host Tokio producers and the
/// single native UI / FFI consumer thread.
///
/// Protocol:
/// - Consumer observes lanes empty -> calls `prepare_wait()` (`fetch_or(PARKING_BIT, SeqCst)`) ->
///   **re-checks lanes** -> calls `commit_wait(ticket, timeout)` ONLY if still empty.
/// - Producer pushes item -> calls `notify()` (`SeqCst` load of `state`; if `PARKING_BIT != 0`,
///   increments epoch & clears `PARKING_BIT` via `fetch_add` / CAS and wakes `Condvar` + optional
///   platform callback).
pub struct Eventcount {
    state: AtomicU64,
    wait_mu: Mutex<()>,
    cv: Condvar,
    /// `RwLock` ensures `set_wake_hook(None)` during `orbit_channel_destroy` waits for any
    /// in-flight producer `hook()` invocation to return before freeing `wake_ctx` (zero UAF).
    wake_hook: RwLock<Option<Arc<dyn Fn() + Send + Sync>>>,
}

impl Default for Eventcount {
    fn default() -> Self {
        Self::new()
    }
}

impl Eventcount {
    pub fn new() -> Self {
        Self {
            state: AtomicU64::new(0),
            wait_mu: Mutex::new(()),
            cv: Condvar::new(),
            wake_hook: RwLock::new(None),
        }
    }

    pub fn set_wake_hook(&self, hook: Option<Arc<dyn Fn() + Send + Sync>>) {
        *self.wake_hook.write().unwrap_or_else(|e| e.into_inner()) = hook;
    }

    #[inline]
    pub fn prepare_wait(&self) -> u64 {
        let prev = self
            .state
            .fetch_or(EVENTCOUNT_PARKING_BIT, Ordering::SeqCst);
        prev | EVENTCOUNT_PARKING_BIT
    }

    #[inline]
    pub fn cancel_wait(&self) {
        self.state
            .fetch_and(!EVENTCOUNT_PARKING_BIT, Ordering::SeqCst);
    }

    pub fn commit_wait(&self, ticket: u64, timeout: Duration) {
        if self.state.load(Ordering::SeqCst) != ticket {
            return;
        }
        let guard = self.wait_mu.lock().unwrap_or_else(|e| e.into_inner());
        if self.state.load(Ordering::SeqCst) == ticket {
            let _ = self.cv.wait_timeout(guard, timeout);
        }
    }

    #[inline]
    pub fn notify(&self) {
        // Atomic CAS update guarantees strictly monotonic epoch increments with zero lost updates
        // across concurrent producers, acquiring `wait_mu` only when a consumer had armed `PARKING_BIT`.
        let mut prev = self.state.load(Ordering::SeqCst);
        let had_parking_bit = loop {
            let parked = (prev & EVENTCOUNT_PARKING_BIT) != 0;
            let next = (prev & !EVENTCOUNT_PARKING_BIT).wrapping_add(EVENTCOUNT_EPOCH_STEP);
            match self
                .state
                .compare_exchange_weak(prev, next, Ordering::SeqCst, Ordering::SeqCst)
            {
                Ok(_) => break parked,
                Err(actual) => prev = actual,
            }
        };
        if had_parking_bit {
            // Acquire and drop `wait_mu` as a barrier before `notify_all()` so a consumer between
            // `state.load() == ticket` and `cv.wait_timeout()` cannot miss the wakeup.
            let _guard = self.wait_mu.lock().unwrap_or_else(|e| e.into_inner());
            self.cv.notify_all();
        }

        let hook_guard = self.wake_hook.read().unwrap_or_else(|e| e.into_inner());
        if let Some(ref hook) = *hook_guard {
            hook();
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ScopedStreamTarget {
    pub host_slot: u16,
    pub host_gen: u16,
    pub agent_handle: u32,
    pub turn_slot: u32,
    pub stream_kind: OrbitStreamKind,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct StreamItemKey {
    host_slot: u16,
    host_gen: u16,
    agent_handle: u32,
    epoch: u32,
    is_thinking: bool,
    item_id: String,
}

struct QueuedRecord {
    target: ScopedStreamTarget,
    seq: u64,
    timestamp_ms: i64,
    epoch: u32,
    content_rev: u32,
    record_kind: OrbitRecordKind,
    aux_codec: OrbitAuxCodec,
    flags: u32,
    metric_a: u32,
    primary_bytes: Vec<u8>,
    aux_bytes: Vec<u8>,
    coalesce_key: Option<StreamItemKey>,
}

impl QueuedRecord {
    fn estimated_bytes(&self) -> usize {
        64 + self.primary_bytes.len() + self.aux_bytes.len()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ResyncWatermark {
    pub host_slot: u16,
    pub host_gen: u16,
    pub agent_handle: u32,
    pub epoch: u32,
}

struct DualLaneInner {
    /// Control Lane: 0ms latency, never coalesced, never dropped!
    control_queue: VecDeque<QueuedRecord>,
    /// Data Lane: 8ms / 16 KiB micro-batch coalesced streaming lane.
    data_queue: VecDeque<QueuedRecord>,
    data_queued_bytes: usize,
    first_data_enqueued_at: Option<Instant>,
    /// Tracks delivered UTF-8 byte length of active streaming items so `TimelineLive` full-text
    /// updates automatically compress into $O(\Delta)$ `AssistantAppendDelta` slices!
    delivered_stream_prefixes: HashMap<StreamItemKey, String>,
    content_rev_counter: u32,
    resync_watermarks: Vec<ResyncWatermark>,
}

/// Generation-checked `(HostSlot, HostGen)`, `AgentHandle`, and `TurnSlot` interning table owned
/// by [`OrbitDualPriorityChannel`] so C-ABI consumers can resolve compact 64-byte record headers
/// back to authoritative string identifiers with ABA protection on host/agent slot reuse.
#[derive(Default)]
pub struct ChannelScopeInterners {
    hosts: Vec<(u16, Option<String>)>,
    host_by_id: HashMap<String, (u16, u16)>,
    agents: Vec<(u8, Option<String>)>,
    agent_by_id: HashMap<String, u32>,
    turns: Vec<String>,
    turn_by_id: HashMap<String, u32>,
}

impl ChannelScopeInterners {
    pub fn intern_host(&mut self, host_id: &str) -> (u16, u16) {
        if let Some(&existing) = self.host_by_id.get(host_id) {
            return existing;
        }
        if let Some((idx, (generation, slot_val))) = self
            .hosts
            .iter_mut()
            .enumerate()
            .find(|(_, (_, val))| val.is_none())
        {
            let next_gen = if *generation == u16::MAX {
                1
            } else {
                generation.saturating_add(1).max(1)
            };
            *generation = next_gen;
            *slot_val = Some(host_id.to_string());
            let pair = (idx as u16, next_gen);
            self.host_by_id.insert(host_id.to_string(), pair);
            return pair;
        }
        let slot = u16::try_from(self.hosts.len()).unwrap_or(u16::MAX);
        let generation = 1u16;
        self.hosts.push((generation, Some(host_id.to_string())));
        let pair = (slot, generation);
        self.host_by_id.insert(host_id.to_string(), pair);
        pair
    }

    pub fn release_host(&mut self, host_id: &str) -> bool {
        let Some((slot, _)) = self.host_by_id.remove(host_id) else {
            return false;
        };
        if let Some((generation, val)) = self.hosts.get_mut(slot as usize) {
            *val = None;
            *generation = if *generation == u16::MAX {
                1
            } else {
                generation.saturating_add(1)
            };
        }
        true
    }

    pub fn resolve_host(&self, slot: u16, generation: u16) -> Option<&str> {
        let (stored_gen, ref val) = *self.hosts.get(slot as usize)?;
        if stored_gen != generation {
            return None;
        }
        val.as_deref()
    }

    pub fn intern_agent(&mut self, agent_id: &str) -> u32 {
        if let Some(&handle) = self.agent_by_id.get(agent_id) {
            return handle;
        }
        // Reserve slot 0 as unassigned sentinel; allocate 1-indexed slots up to 24-bit max.
        if self.agents.is_empty() {
            self.agents.push((0, None));
        }
        if let Some((idx, (generation, slot_val))) = self
            .agents
            .iter_mut()
            .enumerate()
            .skip(1)
            .find(|(_, (_, val))| val.is_none())
        {
            let next_gen = if *generation == u8::MAX {
                1
            } else {
                generation.saturating_add(1).max(1)
            };
            *generation = next_gen;
            *slot_val = Some(agent_id.to_string());
            let handle = OrbitRecordHeaderC::pack_agent_handle(next_gen, idx as u32);
            self.agent_by_id.insert(agent_id.to_string(), handle);
            return handle;
        }
        let slot = (self.agents.len() as u32) & 0x00FF_FFFF;
        let generation = 1u8;
        self.agents.push((generation, Some(agent_id.to_string())));
        let handle = OrbitRecordHeaderC::pack_agent_handle(generation, slot);
        self.agent_by_id.insert(agent_id.to_string(), handle);
        handle
    }

    pub fn resolve_agent(&self, agent_handle: u32) -> Option<&str> {
        let (generation, slot) = OrbitRecordHeaderC::unpack_agent_handle(agent_handle);
        if slot == 0 {
            return None;
        }
        let (stored_gen, ref val) = *self.agents.get(slot as usize)?;
        if stored_gen != generation {
            return None;
        }
        val.as_deref()
    }

    pub fn intern_turn(&mut self, turn_id: Option<&str>) -> u32 {
        let Some(tid) = turn_id.filter(|s| !s.is_empty()) else {
            return 0;
        };
        if let Some(&slot) = self.turn_by_id.get(tid) {
            return slot;
        }
        // Bounded 64K ring reset on turn table to keep memory bounded over week-long sessions.
        if self.turns.len() >= 65_535 {
            self.turns.clear();
            self.turn_by_id.clear();
        }
        let slot = (self.turns.len() + 1) as u32;
        self.turns.push(tid.to_string());
        self.turn_by_id.insert(tid.to_string(), slot);
        slot
    }

    pub fn resolve_turn(&self, turn_slot: u32) -> Option<&str> {
        if turn_slot == 0 {
            return None;
        }
        self.turns.get((turn_slot - 1) as usize).map(String::as_str)
    }
}

/// Thread-safe MPSC dual-priority channel + `OrbitPagePool` feeding native UI runtimes.
pub struct OrbitDualPriorityChannel {
    pool: Arc<OrbitPagePool>,
    inner: Mutex<DualLaneInner>,
    interners: RwLock<ChannelScopeInterners>,
    eventcount: Eventcount,
}

impl Default for OrbitDualPriorityChannel {
    fn default() -> Self {
        Self::new(Arc::new(OrbitPagePool::default()))
    }
}

impl OrbitDualPriorityChannel {
    pub fn new(pool: Arc<OrbitPagePool>) -> Self {
        Self {
            pool,
            inner: Mutex::new(DualLaneInner {
                control_queue: VecDeque::with_capacity(64),
                data_queue: VecDeque::with_capacity(256),
                data_queued_bytes: 0,
                first_data_enqueued_at: None,
                delivered_stream_prefixes: HashMap::new(),
                content_rev_counter: 0,
                resync_watermarks: Vec::new(),
            }),
            interners: RwLock::new(ChannelScopeInterners::default()),
            eventcount: Eventcount::new(),
        }
    }

    /// Intern `(host_id, agent_id, turn_id)` and push `ev` directly onto the dual-priority channel.
    pub fn push_named_timeline_event(
        &self,
        host_id: &str,
        agent_id: &str,
        stream_kind: OrbitStreamKind,
        ev: &TimelineEvent,
    ) -> ScopedStreamTarget {
        let target = {
            let mut g = self.interners.write().unwrap_or_else(|e| e.into_inner());
            let (host_slot, host_gen) = g.intern_host(host_id);
            let agent_handle = g.intern_agent(agent_id);
            let turn_slot = g.intern_turn(ev.turn_id.as_deref());
            ScopedStreamTarget {
                host_slot,
                host_gen,
                agent_handle,
                turn_slot,
                stream_kind,
            }
        };
        self.push_timeline_event(target, ev);
        target
    }

    pub fn resolve_host_id(&self, host_slot: u16, host_gen: u16) -> Option<String> {
        let g = self.interners.read().unwrap_or_else(|e| e.into_inner());
        g.resolve_host(host_slot, host_gen).map(str::to_string)
    }

    pub fn resolve_agent_id(&self, agent_handle: u32) -> Option<String> {
        let g = self.interners.read().unwrap_or_else(|e| e.into_inner());
        g.resolve_agent(agent_handle).map(str::to_string)
    }

    pub fn resolve_turn_id(&self, turn_slot: u32) -> Option<String> {
        let g = self.interners.read().unwrap_or_else(|e| e.into_inner());
        g.resolve_turn(turn_slot).map(str::to_string)
    }

    pub fn pool(&self) -> &Arc<OrbitPagePool> {
        &self.pool
    }

    pub fn eventcount(&self) -> &Eventcount {
        &self.eventcount
    }

    /// Returns `true` when `payload` belongs on the 0ms never-dropped Control Lane.
    pub fn is_control_payload(payload: &TimelinePayload) -> bool {
        matches!(
            payload,
            TimelinePayload::PermissionRequest { .. }
                | TimelinePayload::PermissionResolved { .. }
                | TimelinePayload::QuestionRequest { .. }
                | TimelinePayload::QuestionResolved { .. }
                | TimelinePayload::StatusChanged { .. }
                | TimelinePayload::AgentMessageDeliveryUpdated { .. }
        )
    }

    /// Invalidate tracked streaming prefix baselines for `(host_slot, host_gen, agent_handle)` on
    /// rewind or epoch bump so fresh turns never diff against stale text.
    pub fn reset_agent_stream_state(&self, host_slot: u16, host_gen: u16, agent_handle: u32) {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        g.delivered_stream_prefixes.retain(|k, _| {
            !(k.host_slot == host_slot && k.host_gen == host_gen && k.agent_handle == agent_handle)
        });
    }

    /// Enqueue a raw binary C-ABI record directly by `(host_id, agent_id, turn_id)` without
    /// JSON serialization (`0` `serde_json` dependency), interning ABA-safe handles automatically.
    #[allow(clippy::too_many_arguments)]
    pub fn push_raw_named_record(
        &self,
        host_id: &str,
        agent_id: &str,
        stream_kind: OrbitStreamKind,
        seq: u64,
        timestamp_ms: i64,
        epoch: u32,
        turn_id: Option<&str>,
        record_kind: OrbitRecordKind,
        aux_codec: OrbitAuxCodec,
        flags: u32,
        metric_a: u32,
        primary_bytes: &[u8],
        aux_bytes: &[u8],
    ) -> ScopedStreamTarget {
        let target = {
            let mut g = self.interners.write().unwrap_or_else(|e| e.into_inner());
            let (host_slot, host_gen) = g.intern_host(host_id);
            let agent_handle = g.intern_agent(agent_id);
            let turn_slot = g.intern_turn(turn_id);
            ScopedStreamTarget {
                host_slot,
                host_gen,
                agent_handle,
                turn_slot,
                stream_kind,
            }
        };
        let is_ctrl = matches!(
            record_kind,
            OrbitRecordKind::PermissionRequest
                | OrbitRecordKind::PermissionResolved
                | OrbitRecordKind::QuestionRequest
                | OrbitRecordKind::QuestionResolved
                | OrbitRecordKind::StatusChanged
        ) || matches!(stream_kind, OrbitStreamKind::Control);
        let should_wake;
        {
            let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            g.content_rev_counter = g.content_rev_counter.wrapping_add(1);
            let record = QueuedRecord {
                target,
                seq,
                timestamp_ms,
                epoch,
                content_rev: g.content_rev_counter,
                record_kind,
                aux_codec,
                flags,
                metric_a,
                primary_bytes: primary_bytes.to_vec(),
                aux_bytes: aux_bytes.to_vec(),
                coalesce_key: None,
            };
            if is_ctrl {
                g.control_queue.push_back(record);
                should_wake = true;
            } else {
                should_wake = enqueue_data_record(&mut g, record);
            }
        }
        if should_wake {
            self.eventcount.notify();
        }
        target
    }

    /// Enqueue a [`TimelineEvent`] from any host Tokio task into the appropriate priority lane.
    pub fn push_timeline_event(&self, target: ScopedStreamTarget, ev: &TimelineEvent) {
        let is_ctrl = Self::is_control_payload(&ev.payload);
        let should_wake;
        {
            let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            g.content_rev_counter = g.content_rev_counter.wrapping_add(1);
            let content_rev = g.content_rev_counter;
            let ts_ms = ev.timestamp.timestamp_millis();

            if is_ctrl {
                if matches!(ev.payload, TimelinePayload::StatusChanged { .. }) {
                    // Evict any completed thinking prefix entries for this agent on status transition.
                    g.delivered_stream_prefixes.retain(|k, _| {
                        !(k.is_thinking
                            && k.host_slot == target.host_slot
                            && k.host_gen == target.host_gen
                            && k.agent_handle == target.agent_handle)
                    });
                }
                let split = split_payload_for_record(&ev.payload);
                g.control_queue.push_back(QueuedRecord {
                    target,
                    seq: ev.seq,
                    timestamp_ms: ts_ms,
                    epoch: ev.epoch,
                    content_rev,
                    record_kind: split.record_kind,
                    aux_codec: split.aux_codec,
                    flags: split.flags,
                    metric_a: split.metric_a,
                    primary_bytes: split.primary_utf8.as_bytes().to_vec(),
                    aux_bytes: split.aux_bytes,
                    coalesce_key: None,
                });
                should_wake = true;
            } else {
                let record = build_or_delta_data_record(&mut g, target, ev, ts_ms, content_rev);
                should_wake = enqueue_data_record(&mut g, record);
            }
        }

        if should_wake {
            self.eventcount.notify();
        }
    }

    /// Drain up to `max_pages` ready [`OrbitBatchPage`]s, invoking `visit` synchronously on each
    /// page and **immediately recycling the page** into `self.pool` when `visit` returns
    /// (enforcing the Scoped-Borrow Transit invariant!).
    pub fn drain_scoped<F>(&self, max_pages: usize, mut visit: F) -> usize
    where
        F: FnMut(&OrbitBatchPage),
    {
        if max_pages == 0 {
            return 0;
        }
        let mut drained = 0usize;
        while drained < max_pages {
            let Some(page) = self.pop_next_page() else {
                break;
            };
            visit(&page);
            self.pool.release(page);
            drained += 1;
        }
        drained
    }

    /// Block until at least one Control item or ready Data batch is available (or `timeout`
    /// expires), free of lost-wakeup races.
    pub fn wait_for_ready(&self, timeout: Duration) {
        if self.has_drainable_items() {
            return;
        }
        let ticket = self.eventcount.prepare_wait();
        if self.has_drainable_items() {
            self.eventcount.cancel_wait();
            return;
        }
        self.eventcount.commit_wait(ticket, timeout);
    }

    pub fn has_drainable_items(&self) -> bool {
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        !g.control_queue.is_empty() || !g.resync_watermarks.is_empty() || !g.data_queue.is_empty()
    }

    pub fn take_resync_watermarks(&self) -> Vec<ResyncWatermark> {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        std::mem::take(&mut g.resync_watermarks)
    }

    fn pop_next_page(&self) -> Option<OrbitBatchPage> {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());

        // 1. Strict priority: Control Lane ALWAYS drains ahead of Data Lane!
        if !g.control_queue.is_empty() {
            let mut builder = PageBuilder::new(OrbitStreamKind::Control, 0);
            while let Some(front) = g.control_queue.front() {
                if !builder.is_empty()
                    && !builder
                        .can_fit_in_warm_page(front.primary_bytes.len(), front.aux_bytes.len())
                {
                    break;
                }
                let Some(rec) = g.control_queue.pop_front() else {
                    break;
                };
                push_queued_into_builder(&mut builder, &rec, &self.pool);
            }
            drop(g);
            return Some(builder.finalize(&self.pool));
        }

        // 2. Data Lane + any pending `RESYNC_REQUIRED` flag
        if g.data_queue.is_empty() && g.resync_watermarks.is_empty() {
            return None;
        }

        let extra_flags = if !g.resync_watermarks.is_empty() {
            ORBIT_PAGE_FLAG_RESYNC_SNAPSHOT
        } else {
            0
        };
        let stream_kind = g
            .data_queue
            .front()
            .map_or(OrbitStreamKind::MainTimeline, |r| r.target.stream_kind);
        let mut builder = PageBuilder::new(stream_kind, extra_flags);

        // Emit synthetic control records for any `RESYNC_REQUIRED` watermarks before data records
        let watermarks = std::mem::take(&mut g.resync_watermarks);
        for wm in watermarks {
            builder.push_record(StagedRecordInput {
                header: OrbitRecordHeaderC {
                    seq: 0,
                    timestamp_ms: 0,
                    epoch: wm.epoch,
                    content_rev: 0,
                    host_slot: wm.host_slot,
                    host_gen: wm.host_gen,
                    agent_handle: wm.agent_handle,
                    turn_slot: 0,
                    record_kind: OrbitRecordKind::Notice as u16,
                    aux_codec: OrbitAuxCodec::RawUtf8 as u16,
                    flags: u32::from(ORBIT_PAGE_FLAG_RESYNC_SNAPSHOT),
                    metric_a: 0,
                    ..Default::default()
                },
                primary_bytes: b"RESYNC_REQUIRED",
                aux_bytes: b"overflow",
            });
        }

        while let Some(front) = g.data_queue.front() {
            if front.target.stream_kind != stream_kind && !builder.is_empty() {
                break;
            }
            if !builder.is_empty()
                && !builder.can_fit_in_warm_page(front.primary_bytes.len(), front.aux_bytes.len())
            {
                break;
            }
            let Some(rec) = g.data_queue.pop_front() else {
                break;
            };
            g.data_queued_bytes = g.data_queued_bytes.saturating_sub(rec.estimated_bytes());
            push_queued_into_builder(&mut builder, &rec, &self.pool);
        }
        if g.data_queue.is_empty() {
            g.data_queued_bytes = 0;
            g.first_data_enqueued_at = None;
        }
        drop(g);
        Some(builder.finalize(&self.pool))
    }
}

fn push_queued_into_builder(builder: &mut PageBuilder, rec: &QueuedRecord, pool: &OrbitPagePool) {
    builder.push_record_with_pool(
        StagedRecordInput {
            header: OrbitRecordHeaderC {
                seq: rec.seq,
                timestamp_ms: rec.timestamp_ms,
                epoch: rec.epoch,
                content_rev: rec.content_rev,
                host_slot: rec.target.host_slot,
                host_gen: rec.target.host_gen,
                agent_handle: rec.target.agent_handle,
                turn_slot: rec.target.turn_slot,
                record_kind: rec.record_kind as u16,
                aux_codec: rec.aux_codec as u16,
                flags: rec.flags,
                metric_a: rec.metric_a,
                ..Default::default()
            },
            primary_bytes: &rec.primary_bytes,
            aux_bytes: &rec.aux_bytes,
        },
        Some(pool),
    );
}

fn build_or_delta_data_record(
    g: &mut DualLaneInner,
    target: ScopedStreamTarget,
    ev: &TimelineEvent,
    ts_ms: i64,
    content_rev: u32,
) -> QueuedRecord {
    // Bound `delivered_stream_prefixes` so abandoned thinking blocks can never grow unboundedly.
    if g.delivered_stream_prefixes.len() > 256 {
        g.delivered_stream_prefixes.retain(|k, _| !k.is_thinking);
        if g.delivered_stream_prefixes.len() > 256 {
            g.delivered_stream_prefixes.clear();
        }
    }

    match &ev.payload {
        TimelinePayload::AssistantMessage {
            item_id,
            text,
            streaming,
        } if !item_id.is_empty() => {
            let key = StreamItemKey {
                host_slot: target.host_slot,
                host_gen: target.host_gen,
                agent_handle: target.agent_handle,
                epoch: ev.epoch,
                is_thinking: false,
                item_id: item_id.clone(),
            };
            let flags = if *streaming { RECORD_FLAG_STREAMING } else { 0 };
            if let Some(prev) = g.delivered_stream_prefixes.get(&key)
                && text.len() >= prev.len()
                && text.starts_with(prev.as_str())
            {
                let append_offset = prev.len() as u32;
                let delta_bytes = text.as_bytes()[prev.len()..].to_vec();
                if *streaming {
                    g.delivered_stream_prefixes
                        .insert(key.clone(), text.clone());
                } else {
                    g.delivered_stream_prefixes.remove(&key);
                }
                return QueuedRecord {
                    target,
                    seq: ev.seq,
                    timestamp_ms: ts_ms,
                    epoch: ev.epoch,
                    content_rev,
                    record_kind: OrbitRecordKind::AssistantAppendDelta,
                    aux_codec: OrbitAuxCodec::RawUtf8,
                    flags,
                    metric_a: append_offset,
                    primary_bytes: delta_bytes,
                    aux_bytes: item_id.as_bytes().to_vec(),
                    coalesce_key: Some(key),
                };
            }
            if *streaming {
                g.delivered_stream_prefixes
                    .insert(key.clone(), text.clone());
            } else {
                g.delivered_stream_prefixes.remove(&key);
            }
            QueuedRecord {
                target,
                seq: ev.seq,
                timestamp_ms: ts_ms,
                epoch: ev.epoch,
                content_rev,
                record_kind: OrbitRecordKind::AssistantFull,
                aux_codec: OrbitAuxCodec::RawUtf8,
                flags,
                metric_a: 0,
                primary_bytes: text.as_bytes().to_vec(),
                aux_bytes: item_id.as_bytes().to_vec(),
                coalesce_key: Some(key),
            }
        }
        TimelinePayload::AssistantThinking { item_id, text } if !item_id.is_empty() => {
            let key = StreamItemKey {
                host_slot: target.host_slot,
                host_gen: target.host_gen,
                agent_handle: target.agent_handle,
                epoch: ev.epoch,
                is_thinking: true,
                item_id: item_id.clone(),
            };
            if let Some(prev) = g.delivered_stream_prefixes.get(&key)
                && text.len() >= prev.len()
                && text.starts_with(prev.as_str())
            {
                let append_offset = prev.len() as u32;
                let delta_bytes = text.as_bytes()[prev.len()..].to_vec();
                g.delivered_stream_prefixes
                    .insert(key.clone(), text.clone());
                return QueuedRecord {
                    target,
                    seq: ev.seq,
                    timestamp_ms: ts_ms,
                    epoch: ev.epoch,
                    content_rev,
                    record_kind: OrbitRecordKind::AssistantAppendDelta,
                    aux_codec: OrbitAuxCodec::RawUtf8,
                    flags: RECORD_FLAG_STREAMING | RECORD_FLAG_IS_THINKING,
                    metric_a: append_offset,
                    primary_bytes: delta_bytes,
                    aux_bytes: item_id.as_bytes().to_vec(),
                    coalesce_key: Some(key),
                };
            }
            g.delivered_stream_prefixes
                .insert(key.clone(), text.clone());
            QueuedRecord {
                target,
                seq: ev.seq,
                timestamp_ms: ts_ms,
                epoch: ev.epoch,
                content_rev,
                record_kind: OrbitRecordKind::AssistantThinking,
                aux_codec: OrbitAuxCodec::RawUtf8,
                flags: 0,
                metric_a: 0,
                primary_bytes: text.as_bytes().to_vec(),
                aux_bytes: item_id.as_bytes().to_vec(),
                coalesce_key: Some(key),
            }
        }
        other => {
            let split = split_payload_for_record(other);
            QueuedRecord {
                target,
                seq: ev.seq,
                timestamp_ms: ts_ms,
                epoch: ev.epoch,
                content_rev,
                record_kind: split.record_kind,
                aux_codec: split.aux_codec,
                flags: split.flags,
                metric_a: split.metric_a,
                primary_bytes: split.primary_utf8.as_bytes().to_vec(),
                aux_bytes: split.aux_bytes,
                coalesce_key: None,
            }
        }
    }
}

fn enqueue_data_record(g: &mut DualLaneInner, rec: QueuedRecord) -> bool {
    let was_empty = g.data_queue.is_empty();
    // Coalesce consecutive unconsumed `AssistantAppendDelta` chunks for the exact same streaming
    // item in-place so an 8ms burst of 20 tokens merges into ONE record!
    if rec.record_kind == OrbitRecordKind::AssistantAppendDelta
        && let Some(ref key) = rec.coalesce_key
        && let Some(back) = g.data_queue.back_mut()
        && back.coalesce_key.as_ref() == Some(key)
        && matches!(
            back.record_kind,
            OrbitRecordKind::AssistantAppendDelta
                | OrbitRecordKind::AssistantFull
                | OrbitRecordKind::AssistantThinking
        )
    {
        let added = rec.primary_bytes.len();
        back.primary_bytes.extend_from_slice(&rec.primary_bytes);
        back.seq = rec.seq;
        back.timestamp_ms = rec.timestamp_ms;
        back.epoch = rec.epoch;
        back.content_rev = rec.content_rev;
        back.flags = rec.flags;
        g.data_queued_bytes = g.data_queued_bytes.saturating_add(added);
    } else {
        if was_empty {
            g.first_data_enqueued_at = Some(Instant::now());
        }
        g.data_queued_bytes = g.data_queued_bytes.saturating_add(rec.estimated_bytes());
        g.data_queue.push_back(rec);
    }

    // 4 MiB background backpressure collapse: never drop Control Lane, fold Data Lane & record
    // deduplicated `RESYNC_REQUIRED(host_slot, host_gen, agent_handle, epoch)` watermark!
    if g.data_queued_bytes > MAX_UNCONSUMED_DATA_BYTES {
        while g.data_queued_bytes > MAX_UNCONSUMED_DATA_BYTES / 2 {
            let Some(dropped) = g.data_queue.pop_front() else {
                break;
            };
            g.data_queued_bytes = g
                .data_queued_bytes
                .saturating_sub(dropped.estimated_bytes());
            let wm = ResyncWatermark {
                host_slot: dropped.target.host_slot,
                host_gen: dropped.target.host_gen,
                agent_handle: dropped.target.agent_handle,
                epoch: dropped.epoch,
            };
            if !g.resync_watermarks.contains(&wm) {
                g.resync_watermarks.push(wm);
            }
            if let Some(ref k) = dropped.coalesce_key {
                g.delivered_stream_prefixes.remove(k);
            }
        }
        return true;
    }

    let window_elapsed = g
        .first_data_enqueued_at
        .is_some_and(|t| t.elapsed() >= DATA_COALESCE_WINDOW);
    // Wake immediately on empty -> non-empty transition (0ms first-token latency), or once the
    // unconsumed batch reaches 16 KiB or 8 ms (coalescing 20+ rapid tokens into 1 wakeup).
    was_empty || g.data_queued_bytes >= DATA_COALESCE_THRESHOLD_BYTES || window_elapsed
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::slab::{read_page_header_le, read_record_header_le, slice_page_span};
    use chrono::Utc;
    use orbit_protocol::AgentStatus;

    #[test]
    fn streaming_messages_emit_linear_append_deltas_and_control_lane_preempts_data_lane() {
        let ch = OrbitDualPriorityChannel::default();
        let target = ScopedStreamTarget {
            host_slot: 1,
            host_gen: 3,
            agent_handle: OrbitRecordHeaderC::pack_agent_handle(1, 42),
            turn_slot: 9,
            stream_kind: OrbitStreamKind::MainTimeline,
        };

        // 1. Stream chunk 1 ("Hello ") -> drained as AssistantFull
        let ev1 = TimelineEvent {
            seq: 1,
            epoch: 1,
            agent_id: "ag_42".into(),
            turn_id: Some("t9".into()),
            timestamp: Utc::now(),
            payload: TimelinePayload::AssistantMessage {
                item_id: "msg_1".into(),
                text: "Hello ".into(),
                streaming: true,
            },
        };
        ch.push_timeline_event(target, &ev1);
        ch.drain_scoped(1, |page| {
            let hdr = read_page_header_le(page.as_bytes()).expect("hdr");
            let rec = read_record_header_le(page.as_bytes(), &hdr, 0).expect("rec");
            assert_eq!(rec.record_kind, OrbitRecordKind::AssistantFull as u16);
            assert_eq!(
                slice_page_span(page.as_bytes(), rec.primary_span),
                Some(&b"Hello "[..])
            );
        });

        // 2. Push two more streaming tokens ("Hello world", "Hello world! 🚀") PLUS a Control Lane
        //    PermissionRequest -> Control Lane MUST drain FIRST, and the two streaming tokens MUST
        //    coalesce into ONE `AssistantAppendDelta` carrying ONLY `"world! 🚀"` (`metric_a == 6`)!
        for (seq, text) in [(2, "Hello world"), (3, "Hello world! 🚀")] {
            ch.push_timeline_event(
                target,
                &TimelineEvent {
                    seq,
                    epoch: 1,
                    agent_id: "ag_42".into(),
                    turn_id: Some("t9".into()),
                    timestamp: Utc::now(),
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "msg_1".into(),
                        text: text.into(),
                        streaming: true,
                    },
                },
            );
        }
        ch.push_timeline_event(
            target,
            &TimelineEvent {
                seq: 4,
                epoch: 1,
                agent_id: "ag_42".into(),
                turn_id: Some("t9".into()),
                timestamp: Utc::now(),
                payload: TimelinePayload::StatusChanged {
                    status: AgentStatus::AwaitingPermission {
                        turn_id: "t9".into(),
                        request_id: "perm_99".into(),
                    },
                },
            },
        );

        let mut seen_kinds = Vec::new();
        ch.drain_scoped(4, |page| {
            let hdr = read_page_header_le(page.as_bytes()).expect("hdr");
            for idx in 0..(hdr.record_count as usize) {
                let rec = read_record_header_le(page.as_bytes(), &hdr, idx).expect("rec");
                seen_kinds.push(rec.record_kind);
                if rec.record_kind == OrbitRecordKind::AssistantAppendDelta as u16 {
                    assert_eq!(
                        rec.metric_a, 6,
                        "append_utf8_offset must equal 'Hello '.len()"
                    );
                    assert_eq!(
                        slice_page_span(page.as_bytes(), rec.primary_span),
                        Some("world! 🚀".as_bytes())
                    );
                }
            }
        });
        assert_eq!(
            seen_kinds,
            vec![
                OrbitRecordKind::StatusChanged as u16,
                OrbitRecordKind::AssistantAppendDelta as u16
            ],
            "Control Lane must strictly preempt Data Lane, and consecutive tokens must coalesce"
        );
    }

    #[test]
    fn background_4mib_overflow_preserves_control_lane_and_emits_resync_required() {
        let ch = OrbitDualPriorityChannel::default();
        let target = ScopedStreamTarget {
            host_slot: 2,
            host_gen: 1,
            agent_handle: OrbitRecordHeaderC::pack_agent_handle(1, 5),
            turn_slot: 1,
            stream_kind: OrbitStreamKind::MainTimeline,
        };
        let chunk = "x".repeat(64 * 1024);
        for seq in 1..=80u64 {
            ch.push_timeline_event(
                target,
                &TimelineEvent {
                    seq,
                    epoch: 7,
                    agent_id: "ag_bg".into(),
                    turn_id: Some("t1".into()),
                    timestamp: Utc::now(),
                    payload: TimelinePayload::Notice {
                        level: "info".into(),
                        message: chunk.clone(),
                    },
                },
            );
        }
        // Control item pushed during overflow must NEVER be dropped
        ch.push_timeline_event(
            target,
            &TimelineEvent {
                seq: 81,
                epoch: 7,
                agent_id: "ag_bg".into(),
                turn_id: Some("t1".into()),
                timestamp: Utc::now(),
                payload: TimelinePayload::PermissionResolved {
                    request_id: "p1".into(),
                    decision: "allow".into(),
                },
            },
        );

        let mut saw_ctrl = false;
        let mut saw_resync_flag = false;
        ch.drain_scoped(128, |page| {
            let hdr = read_page_header_le(page.as_bytes()).expect("hdr");
            if (hdr.page_flags & ORBIT_PAGE_FLAG_RESYNC_SNAPSHOT) != 0 {
                saw_resync_flag = true;
            }
            for i in 0..(hdr.record_count as usize) {
                let rec = read_record_header_le(page.as_bytes(), &hdr, i).expect("rec");
                if rec.record_kind == OrbitRecordKind::PermissionResolved as u16 {
                    saw_ctrl = true;
                }
            }
        });
        assert!(
            saw_ctrl,
            "Control Lane event must never drop under 4 MiB data overflow"
        );
        assert!(
            saw_resync_flag,
            "4 MiB overflow must flag ORBIT_PAGE_FLAG_RESYNC_SNAPSHOT"
        );
    }

    #[test]
    fn multithreaded_mpsc_eventcount_stress_delivers_all_control_events_with_zero_deadlocks() {
        let ch = Arc::new(OrbitDualPriorityChannel::default());
        let producers = 4usize;
        let per_producer = 250u64;
        let mut handles = Vec::with_capacity(producers);

        for p in 0..producers {
            let ch_prod = Arc::clone(&ch);
            handles.push(std::thread::spawn(move || {
                let target = ScopedStreamTarget {
                    host_slot: p as u16,
                    host_gen: 1,
                    agent_handle: OrbitRecordHeaderC::pack_agent_handle(1, p as u32),
                    turn_slot: 1,
                    stream_kind: OrbitStreamKind::MainTimeline,
                };
                for i in 1..=per_producer {
                    ch_prod.push_timeline_event(
                        target,
                        &TimelineEvent {
                            seq: i,
                            epoch: 1,
                            agent_id: format!("ag_{p}"),
                            turn_id: None,
                            timestamp: Utc::now(),
                            payload: TimelinePayload::PermissionResolved {
                                request_id: format!("r_{p}_{i}"),
                                decision: "ok".into(),
                            },
                        },
                    );
                }
            }));
        }

        let expected_total = (producers as u64) * per_producer;
        let mut received = 0u64;
        let deadline = Instant::now() + Duration::from_secs(5);
        while received < expected_total && Instant::now() < deadline {
            ch.wait_for_ready(Duration::from_millis(20));
            ch.drain_scoped(32, |page| {
                let hdr = read_page_header_le(page.as_bytes()).expect("hdr");
                received += u64::from(hdr.record_count);
            });
        }
        for h in handles {
            h.join().expect("producer join");
        }
        assert_eq!(received, expected_total);
    }
}
