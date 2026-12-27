//! Cohesive per-agent runtime state slots, bounded FIFO deduplication rings, weak-keyed async
//! locks, and multi-failure control-settlement cursor fences for [`super::AgentOrchestrator`].

use std::borrow::Borrow;
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::hash::Hash;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak};

use orbit_protocol::SessionMode;

use super::async_work::DeferredFinishState;
use super::spill_journal::{ConflictTurnFence, GapRebuildTurnState};
use super::telemetry::TurnTelemetryTracker;
use crate::workspace_board::WorkspaceRosterState;

/// Multi-failure control-settlement cursor fence (`R38-04` / Wave 4B P1 fix).
///
/// Tracks ALL active unsettled control-settlement frame sequences in a reference-counted
/// `BTreeMap<u64, usize>` while exposing a lock-free `AtomicU64` fast-path minimum watermark for
/// hot cursor checks (`0` = unfenced).
///
/// Unlike a single scalar `AtomicU64`, when failures at sequences `[10, 20]` are active and `10`
/// clears, the fence advances cleanly to `20` (allowing cursors up to `19`) and only clears to `0`
/// once `20` also clears. Duplicate failures on the same sequence number are reference-counted so
/// clearing one does not prematurely un-fence the other.
#[derive(Debug, Default)]
pub(super) struct ControlSettlementFence {
    active: Mutex<BTreeMap<u64, usize>>,
    min_watermark: AtomicU64,
}

impl ControlSettlementFence {
    pub(super) fn new() -> Self {
        Self {
            active: Mutex::new(BTreeMap::new()),
            min_watermark: AtomicU64::new(0),
        }
    }

    #[inline]
    fn normalize_seq(frame_seq: u64) -> u64 {
        if frame_seq > 0 { frame_seq } else { 1 }
    }

    /// Lock-free fast-path minimum active failure sequence (`0` = unfenced).
    #[inline]
    pub(super) fn min_seq(&self) -> u64 {
        self.min_watermark.load(Ordering::Acquire)
    }

    /// Returns `true` if `seq` is blocked by an active control settlement fence.
    #[inline]
    pub(super) fn blocks_cursor(&self, seq: u64) -> bool {
        let fence = self.min_seq();
        fence > 0 && seq >= fence
    }

    /// Clamps a candidate cursor `raw` so it remains strictly `< min_seq()` whenever fenced.
    #[inline]
    pub(super) fn clamp_cursor(&self, raw: u64) -> u64 {
        let fence = self.min_seq();
        if fence > 0 && raw >= fence {
            fence.saturating_sub(1)
        } else {
            raw
        }
    }

    /// Records a failed control settlement at `frame_seq` (`0` normalized to `1`) and refreshes
    /// the cached minimum watermark.
    pub(super) fn record_failure(&self, frame_seq: u64) {
        let key = Self::normalize_seq(frame_seq);
        let mut guard = self.active.lock().unwrap_or_else(|p| p.into_inner());
        *guard.entry(key).or_insert(0) += 1;
        let min = guard.keys().next().copied().unwrap_or(0);
        self.min_watermark.store(min, Ordering::Release);
    }

    /// Clears ONE failed control settlement at `frame_seq` (`0` normalized to `1`) and refreshes
    /// the cached minimum watermark. Returns `true` when the minimum watermark relaxed (either
    /// became unfenced `0` or increased to a higher remaining sequence), signalling that any
    /// deferred cursor advancement can now proceed safely up to the new bound.
    pub(super) fn clear_failure(&self, frame_seq: u64) -> bool {
        let key = Self::normalize_seq(frame_seq);
        let mut guard = self.active.lock().unwrap_or_else(|p| p.into_inner());
        let old_min = guard.keys().next().copied().unwrap_or(0);
        if let Some(count) = guard.get_mut(&key) {
            if *count <= 1 {
                guard.remove(&key);
            } else {
                *count -= 1;
            }
        }
        let new_min = guard.keys().next().copied().unwrap_or(0);
        self.min_watermark.store(new_min, Ordering::Release);
        old_min != 0 && (new_min == 0 || new_min > old_min)
    }
}

/// Fixed-capacity FIFO deduplication ring (`VecDeque<K>` + `HashSet<K>`).
///
/// Replaces cliff-evicting `if set.len() > N { set.clear(); }` wipes so inserting entry `N + 1`
/// evicts ONLY the single oldest entry rather than flushing active deduplication state for other
/// concurrent agents (preventing false permission/hook flashes).
#[derive(Debug, Clone)]
pub(super) struct BoundedKeyRing<K> {
    cap: usize,
    order: VecDeque<K>,
    set: HashSet<K>,
}

impl<K: Eq + Hash + Clone> BoundedKeyRing<K> {
    pub(super) fn new(cap: usize) -> Self {
        let cap = cap.max(1);
        Self {
            cap,
            order: VecDeque::with_capacity(cap.min(64)),
            set: HashSet::with_capacity(cap.min(64)),
        }
    }

    /// Inserts `key` if absent, evicting the oldest entry if already at capacity.
    /// Returns `true` if `key` was newly inserted, `false` if already present.
    pub(super) fn insert(&mut self, key: K) -> bool {
        if self.set.contains(&key) {
            return false;
        }
        while self.set.len() >= self.cap {
            if let Some(oldest) = self.order.pop_front() {
                self.set.remove(&oldest);
            } else {
                break;
            }
        }
        self.order.push_back(key.clone());
        self.set.insert(key)
    }

    pub(super) fn contains<Q>(&self, key: &Q) -> bool
    where
        K: Borrow<Q>,
        Q: Hash + Eq + ?Sized,
    {
        self.set.contains(key)
    }

    pub(super) fn remove<Q>(&mut self, key: &Q) -> bool
    where
        K: Borrow<Q>,
        Q: Hash + Eq + ?Sized,
    {
        if self.set.remove(key) {
            self.order.retain(|existing| existing.borrow() != key);
            true
        } else {
            false
        }
    }

    pub(super) fn retain<F>(&mut self, mut predicate: F)
    where
        F: FnMut(&K) -> bool,
    {
        self.set.retain(|k| predicate(k));
        let set_ref = &self.set;
        self.order.retain(|k| set_ref.contains(k));
    }

    #[cfg(test)]
    pub(super) fn len(&self) -> usize {
        self.set.len()
    }
}

/// Weak-referenced keyed async mutex map that automatically removes entries the instant the last
/// active [`WeakLockHandle`] drops — eliminating unbounded per-prompt (`prompt_finalize_locks`)
/// and per-worktree (`repo_handoff_locks`) memory growth.
pub(super) struct WeakLockMap<K> {
    map: Arc<Mutex<HashMap<K, Weak<tokio::sync::Mutex<()>>>>>,
}

impl<K: Eq + Hash + Clone> Default for WeakLockMap<K> {
    fn default() -> Self {
        Self::new()
    }
}

impl<K: Eq + Hash + Clone> WeakLockMap<K> {
    pub(super) fn new() -> Self {
        Self {
            map: Arc::new(Mutex::new(HashMap::new())),
        }
    }

    pub(super) fn get_or_create(&self, key: K) -> WeakLockHandle<K> {
        let mut guard = self.map.lock().unwrap_or_else(|p| p.into_inner());
        if let Some(existing) = guard.get(&key).and_then(Weak::upgrade) {
            return WeakLockHandle {
                map: Arc::clone(&self.map),
                key,
                lock: Some(existing),
            };
        }
        if guard.len() >= 64 {
            guard.retain(|_, w| w.strong_count() > 0);
        }
        let arc = Arc::new(tokio::sync::Mutex::new(()));
        guard.insert(key.clone(), Arc::downgrade(&arc));
        WeakLockHandle {
            map: Arc::clone(&self.map),
            key,
            lock: Some(arc),
        }
    }

    pub(super) fn remove_matching<F>(&self, mut predicate: F)
    where
        F: FnMut(&K) -> bool,
    {
        let mut guard = self.map.lock().unwrap_or_else(|p| p.into_inner());
        guard.retain(|k, w| w.strong_count() > 0 && !predicate(k));
    }

    #[cfg(test)]
    pub(super) fn len(&self) -> usize {
        self.map.lock().unwrap_or_else(|p| p.into_inner()).len()
    }
}

/// RAII handle returned by [`WeakLockMap::get_or_create`]. Dropping the last handle for `key`
/// synchronously removes the entry under the map lock so zero dead entries remain.
pub(super) struct WeakLockHandle<K: Eq + Hash + Clone> {
    map: Arc<Mutex<HashMap<K, Weak<tokio::sync::Mutex<()>>>>>,
    key: K,
    lock: Option<Arc<tokio::sync::Mutex<()>>>,
}

impl<K: Eq + Hash + Clone> WeakLockHandle<K> {
    pub(super) async fn lock(&self) -> tokio::sync::MutexGuard<'_, ()> {
        // `self.lock` is always `Some` until `Drop` runs.
        match self.lock.as_ref() {
            Some(m) => m.lock().await,
            None => unreachable!("WeakLockHandle::lock called after Drop"),
        }
    }
}

impl<K: Eq + Hash + Clone> Drop for WeakLockHandle<K> {
    fn drop(&mut self) {
        let Some(arc) = self.lock.take() else {
            return;
        };
        // Hold the fast synchronous map mutex BEFORE dropping `arc` so a concurrent
        // `get_or_create(&self.key)` cannot observe a torn upgrade/remove race.
        let mut guard = self.map.lock().unwrap_or_else(|p| p.into_inner());
        drop(arc);
        if guard.get(&self.key).is_some_and(|w| w.strong_count() == 0) {
            guard.remove(&self.key);
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct PendingAccountSlotSwitch {
    pub(super) target_slot_id: String,
    pub(super) pin_override: Option<bool>,
}

/// Synchronous per-agent runtime state protected by the slot's own short-critical-section mutex
/// (NEVER held across `.await`).
#[derive(Default)]
pub(super) struct AgentSlotState {
    pub(super) generation: u64,
    /// Physical `shim_instance_id` populated strictly from the attached/spawned shim's
    /// `AttachAck` (`(live_generation, shim_instance_id)`, R27-03).
    pub(super) live_shim_instance: Option<(u64, String)>,
    /// Per-generation driver startup readiness receiver (`(live_generation, ready_rx)`).
    pub(super) driver_readiness: Option<(
        u64,
        tokio::sync::watch::Receiver<orbit_providers::DriverReadiness>,
    )>,
    /// Turn IDs (with `""` fallback) that experienced a timeline persistence failure during the
    /// current live session generation (R21-01).
    pub(super) failed_persist_turns: HashSet<String>,
    /// Turn IDs that experienced a confirmed irrecoverable frame gap on cold reattach (R27-01).
    pub(super) gap_incomplete_turns: HashSet<String>,
    /// Staging state for turns undergoing atomic full-evidence rebuild (`R29-04`).
    pub(super) gap_rebuild_staging: HashMap<String, GapRebuildTurnState>,
    /// Unresolved conflict persistence fences (`turn_id -> ConflictTurnFence`, `R30-03`).
    pub(super) conflict_blocked_turns: HashMap<String, ConflictTurnFence>,
    /// Saved pre-`Plan` `SessionMode` so approving a plan restores e.g. `AcceptEdits`.
    pub(super) pre_plan_mode: Option<SessionMode>,
    /// Incremental `<orbit-workspace>` roster tracking state.
    pub(super) roster_state: Option<WorkspaceRosterState>,
    /// Injected `<WORKSPACE_RULES>` hashes (`rule_id -> content_hash`).
    pub(super) injected_rule_hashes: HashMap<String, String>,
    /// Suppresses automatic queue drain on the next idle transition after explicit interrupt or
    /// flush-now.
    pub(super) suppress_auto_drain: bool,
    /// Agent created with an initial prompt not yet dispatched to a driver.
    pub(super) pending_initial_prompt: bool,
    /// True from agent creation with a non-empty `initial_prompt` until the driver's single
    /// startup `StatusChanged(Idle)` handshake is consumed or Turn 1 transitions out of `Idle`,
    /// preventing false `Initializing -> Idle -> Running` flickers even when prompt enrichment
    /// pushes `SendPrompt` into `cmd_tx` before the driver finishes booting.
    pub(super) awaiting_initial_turn_start: bool,
    /// Agent already persisted provider-reported `DriverEvent::TurnUsage` for the active turn.
    pub(super) turn_usage_recorded: bool,
    /// True when the active turn emitted an entitlement quota exhaustion signal (e.g. Antigravity
    /// emitting `⚠ Individual quota reached...` as assistant text before transitioning to `Idle`),
    /// so `Idle` preserves `blocked_prompt` and failover state for one-click/auto switch & replay.
    pub(super) turn_hit_quota: bool,
    /// Bounded snapshot of the most recent short assistant text (`<= 600` bytes) observed during
    /// the active turn so streaming-only providers that transition straight to `Idle` without a
    /// `streaming: false` flush still trigger assistant-banner quota detection.
    pub(super) turn_last_assistant_text: Option<String>,
    /// Cached `principal_hash` of the host default CLI account observed when this agent's live
    /// shim booted, enabling external re-login detection (`agy login` / `codex login`).
    pub(super) started_account_principal_hash: Option<String>,
    /// Account slot ID (`"default"`, `"slot_1"`, ...) that this agent's live shim actually booted
    /// with, so host-wide account switches accurately detect stale running shims even when
    /// `orbit.account_slot_id` was originally unset.
    pub(super) started_account_slot_id: Option<String>,
    /// Deferred target account slot queued by a manual or host-wide account switch while this
    /// agent is actively executing a healthy turn; applied automatically once the turn settles or
    /// immediately if the in-flight turn hits quota exhaustion.
    pub(super) pending_account_slot_switch: Option<PendingAccountSlotSwitch>,
    /// True while a deferred or host-wide account switch is actively stopping/updating this agent.
    pub(super) account_switch_in_flight: bool,
    /// Last context compaction timestamp & token count.
    pub(super) last_compaction: Option<(std::time::Instant, u64)>,
    /// Most recent provider-reported instantaneous single-call context telemetry.
    pub(super) last_call_prompt_occupancy: Option<orbit_store::AgentContextTelemetry>,
    /// Deferred finish grace timer state for top-level sessions with active async work.
    pub(super) deferred_finish: Option<DeferredFinishState>,
    /// Live and last-settled per-turn streaming telemetry tracker (TPS, TTFT, active gen time).
    pub(super) telemetry: TurnTelemetryTracker,
    /// Cached per-session aggregate usage & runtime timing totals updated whenever turn usage settles.
    pub(super) cached_telemetry_totals: Option<orbit_store::SessionTelemetryTotals>,
    pub(super) telemetry_totals_rev: u64,
    pub(super) telemetry_totals_hydrated: bool,
    pub(super) telemetry_totals_hydrating: bool,
    /// Cached `(provider_slug, model)` metadata for live mid-turn cost estimation without disk I/O.
    pub(super) telemetry_provider_slug: Option<String>,
    pub(super) telemetry_fallback_model: Option<String>,
}

/// Cohesive per-agent runtime slot bundling serialization locks and synchronous runtime state.
///
/// Dropping a slot via [`AgentSlots::remove`] on `delete_agent` automatically reclaims ALL 19
/// per-agent state fields with zero leak risk by construction.
pub(super) struct AgentRuntimeSlot {
    /// Serializes driver startup so concurrent eager fork + `send_prompt` never collide on UDS.
    pub(super) start_lock: Arc<tokio::sync::Mutex<()>>,
    /// Serializes human gate creation with protective queue claim+dispatch.
    /// Strict lock order: `gate_lock` -> `queue_lock` -> `prompt_finalize_locks`.
    pub(super) gate_lock: Arc<tokio::sync::Mutex<()>>,
    /// Serializes all prompt queue mutations (`enqueue` / `remove` / `reorder` / `take` / `restore`).
    pub(super) queue_lock: Arc<tokio::sync::Mutex<()>>,
    /// Serializes deferred / host-wide account slot switches with prompt dispatch so no prompt
    /// races onto an old shim while a pending slot switch is in progress.
    pub(super) account_switch_lock: Arc<tokio::sync::Mutex<()>>,
    /// Short-critical-section synchronous state (never held across `.await`).
    pub(super) state: Mutex<AgentSlotState>,
}

impl Default for AgentRuntimeSlot {
    fn default() -> Self {
        Self {
            start_lock: Arc::new(tokio::sync::Mutex::new(())),
            gate_lock: Arc::new(tokio::sync::Mutex::new(())),
            queue_lock: Arc::new(tokio::sync::Mutex::new(())),
            account_switch_lock: Arc::new(tokio::sync::Mutex::new(())),
            state: Mutex::new(AgentSlotState::default()),
        }
    }
}

/// Registry of cohesive per-agent [`AgentRuntimeSlot`]s.
#[derive(Default)]
pub(super) struct AgentSlots {
    slots: Mutex<HashMap<String, Arc<AgentRuntimeSlot>>>,
}

impl AgentSlots {
    pub(super) fn new() -> Self {
        Self {
            slots: Mutex::new(HashMap::new()),
        }
    }

    /// Returns the existing slot for `agent_id`, creating one if absent.
    pub(super) fn get_or_create(&self, agent_id: &str) -> Arc<AgentRuntimeSlot> {
        let mut guard = self.slots.lock().unwrap_or_else(|p| p.into_inner());
        if let Some(slot) = guard.get(agent_id) {
            return Arc::clone(slot);
        }
        let slot = Arc::new(AgentRuntimeSlot::default());
        guard.insert(agent_id.to_string(), Arc::clone(&slot));
        slot
    }

    /// Returns the existing slot for `agent_id` without allocating a new entry.
    pub(super) fn get(&self, agent_id: &str) -> Option<Arc<AgentRuntimeSlot>> {
        self.slots
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .get(agent_id)
            .cloned()
    }

    /// Mutates `agent_id`'s slot state (creating the slot if needed).
    pub(super) fn with_state_mut<R>(
        &self,
        agent_id: &str,
        f: impl FnOnce(&mut AgentSlotState) -> R,
    ) -> R {
        let slot = self.get_or_create(agent_id);
        let mut st = slot.state.lock().unwrap_or_else(|p| p.into_inner());
        f(&mut st)
    }

    /// Reads `agent_id`'s slot state if a slot currently exists, without allocating one.
    pub(super) fn with_existing_state<R>(
        &self,
        agent_id: &str,
        f: impl FnOnce(&AgentSlotState) -> R,
    ) -> Option<R> {
        let slot = self.get(agent_id)?;
        let st = slot.state.lock().unwrap_or_else(|p| p.into_inner());
        Some(f(&st))
    }

    /// Mutates `agent_id`'s slot state ONLY if a slot already exists (no allocation on cleanup).
    pub(super) fn with_existing_state_mut<R>(
        &self,
        agent_id: &str,
        f: impl FnOnce(&mut AgentSlotState) -> R,
    ) -> Option<R> {
        let slot = self.get(agent_id)?;
        let mut st = slot.state.lock().unwrap_or_else(|p| p.into_inner());
        Some(f(&mut st))
    }

    /// Removes `agent_id`'s entire runtime slot (cancelling any armed deferred-finish grace task
    /// and releasing all 19 consolidated per-agent state fields at once).
    pub(super) fn remove(&self, agent_id: &str) -> bool {
        let removed = self
            .slots
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .remove(agent_id);
        if let Some(slot) = removed {
            let mut st = slot.state.lock().unwrap_or_else(|p| p.into_inner());
            if let Some(df) = st.deferred_finish.take()
                && let Some(abort) = df.grace_abort
            {
                abort.abort();
            }
            true
        } else {
            false
        }
    }

    /// Snapshots all agent IDs currently inside an armed deferred-settlement grace window.
    pub(super) fn active_deferred_grace_ids(&self) -> HashSet<String> {
        self.active_deferred_grace_ids_excluding(None)
    }

    /// Snapshots all agent IDs currently inside an armed deferred-settlement grace window,
    /// optionally excluding `exclude_agent_id`.
    pub(super) fn active_deferred_grace_ids_excluding(
        &self,
        exclude_agent_id: Option<&str>,
    ) -> HashSet<String> {
        let pairs: Vec<(String, Arc<AgentRuntimeSlot>)> = self
            .slots
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .iter()
            .filter(|(k, _)| exclude_agent_id.is_none_or(|ex| k.as_str() != ex))
            .map(|(k, v)| (k.clone(), Arc::clone(v)))
            .collect();
        let mut ids = HashSet::new();
        for (aid, slot) in pairs {
            let st = slot.state.lock().unwrap_or_else(|p| p.into_inner());
            if st
                .deferred_finish
                .as_ref()
                .is_some_and(|df| df.grace_abort.is_some())
            {
                ids.insert(aid);
            }
        }
        ids
    }

    /// Clears cached `<WORKSPACE_RULES>` hashes across every slot matching `agent_ids` (or all
    /// slots when `agent_ids` is `None`).
    pub(super) fn clear_injected_rule_hashes(&self, filter_agent_ids: Option<&HashSet<String>>) {
        let pairs: Vec<(String, Arc<AgentRuntimeSlot>)> = self
            .slots
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .iter()
            .map(|(k, v)| (k.clone(), Arc::clone(v)))
            .collect();
        for (aid, slot) in pairs {
            if filter_agent_ids.is_none_or(|ids| ids.contains(&aid)) {
                let mut st = slot.state.lock().unwrap_or_else(|p| p.into_inner());
                st.injected_rule_hashes.clear();
            }
        }
    }

    #[cfg(test)]
    pub(super) fn contains_agent(&self, agent_id: &str) -> bool {
        self.slots
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .contains_key(agent_id)
    }
}
