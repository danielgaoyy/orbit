//! Async dependency tracking, deferred settlement grace timers, and waiting-on snapshots.

#[allow(unused_imports)]
use super::*;

/// Grace window between the last async dependency settling and marking a deferred top-level
/// session `AttentionState::Finished` + `SessionSettled`. Absorbs the handoff interval while a
/// finish subscription / conditional timer / goal continuation wakes the parent back to `Running`.
pub(super) const DEFERRED_SETTLEMENT_GRACE_MS: u64 = 1500;

/// Per-agent deferred settlement state for top-level sessions whose main turn ended while
/// async work (subagents, finish subscriptions, background tasks, timers, active goals) was still
/// in flight.
pub(super) struct DeferredFinishState {
    pub(super) generation: u64,
    pub(super) grace_abort: Option<tokio::task::AbortHandle>,
}

/// Breakdown of in-flight async work that keeps a session logically active across `Idle` /
/// `waiting:*` turn boundaries.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(crate) struct PendingAsyncWork {
    pub active_managed_subagents: bool,
    pub active_provider_subagents: bool,
    pub pending_finish_subscriptions: bool,
    pub armed_conditional_timers: bool,
    pub active_goal_run: bool,
    pub provider_background_waiting: bool,
    /// Structured counts of REAL waiting dependencies (strictly excluding notification grace
    /// windows so UI waiting badges clear immediately when the last timer/subagent/task/goal ends).
    pub waiting: orbit_protocol::AgentWaitingSummary,
}

impl PendingAsyncWork {
    pub(crate) const fn any(&self) -> bool {
        self.active_managed_subagents
            || self.active_provider_subagents
            || self.pending_finish_subscriptions
            || self.armed_conditional_timers
            || self.active_goal_run
            || self.provider_background_waiting
    }

    pub(crate) const fn waiting_on(&self) -> Option<orbit_protocol::AgentWaitingSummary> {
        if self.waiting.is_empty() {
            None
        } else {
            Some(self.waiting)
        }
    }
}

/// Atomic single-lock cache pairing `has_pending_async_work`, structured `waiting_on`, and live
/// `foreground_phase` per agent so concurrent writers and WebSocket broadcast readers never
/// observe a torn state while preserving valid notification-grace `(true, None)` snapshots.
#[derive(Debug, Default)]
pub(super) struct AsyncWorkCache {
    pub(super) pending: std::collections::HashSet<String>,
    pub(super) waiting: HashMap<String, orbit_protocol::AgentWaitingSummary>,
    pub(super) foreground_phase: HashMap<String, orbit_protocol::ForegroundTurnPhase>,
}

impl AsyncWorkCache {
    pub(super) fn sync(
        &mut self,
        agent_id: &str,
        pending: bool,
        waiting: Option<orbit_protocol::AgentWaitingSummary>,
    ) -> bool {
        let normalized_waiting = waiting.filter(|w| !w.is_empty());
        let effective_pending = pending || normalized_waiting.is_some();
        let pending_changed = if effective_pending {
            self.pending.insert(agent_id.to_string())
        } else {
            self.pending.remove(agent_id)
        };
        let waiting_changed = match normalized_waiting {
            Some(w) => self.waiting.insert(agent_id.to_string(), w) != Some(w),
            None => self.waiting.remove(agent_id).is_some(),
        };
        pending_changed || waiting_changed
    }

    pub(super) fn sync_foreground_phase(
        &mut self,
        agent_id: &str,
        phase: Option<orbit_protocol::ForegroundTurnPhase>,
    ) -> bool {
        match phase {
            Some(p) => self.foreground_phase.insert(agent_id.to_string(), p) != Some(p),
            None => self.foreground_phase.remove(agent_id).is_some(),
        }
    }

    pub(super) fn clear(&mut self, agent_id: &str) -> bool {
        let changed = self.sync(agent_id, false, None);
        let phase_changed = self.sync_foreground_phase(agent_id, None);
        changed || phase_changed
    }
}

pub(super) struct StatusCommitMeta {
    pub(super) agent: AgentSummary,
    pub(super) peeked_prompt_id: Option<String>,
    pub(super) session_settled_now: bool,
    pub(super) defer_finish_now: bool,
    pub(super) settled_preview: Option<String>,
}

impl AgentOrchestrator {
    pub fn are_all_workspace_peers_settled(&self, agent_id: &str) -> bool {
        let Some(agent) = self.store.get_agent(agent_id).ok().flatten() else {
            return false;
        };
        let peers = self
            .store
            .list_agents_filtered(Some(&agent.workspace_id), false, false, None)
            .unwrap_or_default();
        !peers.into_iter().any(|p| {
            p.agent_id != agent_id
                && p.parent_agent_id.is_none()
                && (p.status.is_foreground_busy()
                    || matches!(p.status, AgentStatus::AwaitingPermission { .. }))
        })
    }

    pub(super) fn are_all_subagents_settled_from_store(
        store: &OrbitStore,
        parent_agent_id: &str,
        grace_agents: Option<&std::collections::HashSet<String>>,
        self_host_id: Option<&str>,
    ) -> bool {
        if Self::has_active_managed_descendants_in_store_with_grace(
            store,
            parent_agent_id,
            grace_agents,
            self_host_id,
        ) {
            return false;
        }
        let native_running = store
            .list_provider_subagents(parent_agent_id)
            .map(|subs| {
                subs.into_iter()
                    .any(|s| s.status == orbit_protocol::ProviderSubagentStatus::Running)
            })
            .unwrap_or(false);
        !native_running
    }

    pub(super) async fn are_all_subagents_settled_async(&self, parent_agent_id: &str) -> bool {
        let pid = parent_agent_id.to_string();
        let grace_ids = self.active_deferred_grace_ids();
        let self_host_id = self.host_id.clone();
        self.with_store(move |s| {
            Self::are_all_subagents_settled_from_store(
                s,
                &pid,
                Some(&grace_ids),
                Some(&self_host_id),
            )
        })
        .await
        .unwrap_or(false)
    }

    pub(super) async fn broadcast_settled_provider_subagents(
        &self,
        parent_agent_id: &str,
        settled: Vec<orbit_protocol::ProviderSubagentDescriptor>,
    ) {
        if settled.is_empty() {
            return;
        }
        for desc in settled {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::ProviderSubagentUpdated(desc));
        }
        if let Some(timers) = self.conditional_timers().await {
            let all_settled = self.are_all_subagents_settled_async(parent_agent_id).await;
            timers
                .notify_subagent_settled(parent_agent_id, all_settled)
                .await;
        }
        self.on_async_dependency_settled(parent_agent_id).await;
    }

    pub(super) async fn settle_orphaned_provider_subagents_before_status_commit(
        &self,
        parent_agent_id: &str,
        terminal: orbit_protocol::ProviderSubagentStatus,
    ) {
        let aid = parent_agent_id.to_string();
        let settled = self
            .with_store(move |s| {
                s.settle_running_provider_subagents_for_agent(&aid, terminal)
                    .unwrap_or_default()
            })
            .await
            .unwrap_or_default();
        if settled.is_empty() {
            return;
        }
        for desc in settled {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::ProviderSubagentUpdated(desc));
        }
        if let Some(timers) = self.conditional_timers().await {
            let all_settled = self.are_all_subagents_settled_async(parent_agent_id).await;
            timers
                .notify_subagent_settled(parent_agent_id, all_settled)
                .await;
        }
    }

    #[cfg(test)]
    pub(crate) fn set_deferred_settlement_grace_for_tests(&self, grace: Option<Duration>) {
        *self
            .deferred_settlement_grace_override
            .lock()
            .unwrap_or_else(|p| p.into_inner()) = grace;
    }

    pub(super) fn deferred_settlement_grace(&self) -> Duration {
        #[cfg(test)]
        if let Some(custom) = *self
            .deferred_settlement_grace_override
            .lock()
            .unwrap_or_else(|p| p.into_inner())
        {
            return custom;
        }
        Duration::from_millis(DEFERRED_SETTLEMENT_GRACE_MS)
    }

    pub(super) fn is_in_deferred_grace(&self, agent_id: &str) -> bool {
        self.slots
            .with_existing_state(agent_id, |st| {
                st.deferred_finish
                    .as_ref()
                    .is_some_and(|df| df.grace_abort.is_some())
            })
            .unwrap_or(false)
    }

    pub(crate) fn active_deferred_grace_ids(&self) -> std::collections::HashSet<String> {
        self.slots.active_deferred_grace_ids()
    }

    pub(super) fn sync_async_work_cache(
        &self,
        agent_id: &str,
        pending: bool,
        waiting: Option<orbit_protocol::AgentWaitingSummary>,
    ) -> bool {
        self.async_work_cache
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .sync(agent_id, pending, waiting)
    }

    pub(super) fn sync_foreground_phase(
        &self,
        agent_id: &str,
        phase: Option<orbit_protocol::ForegroundTurnPhase>,
    ) -> bool {
        self.async_work_cache
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .sync_foreground_phase(agent_id, phase)
    }

    pub(super) fn cached_raw_foreground_phase(
        &self,
        agent_id: &str,
    ) -> Option<orbit_protocol::ForegroundTurnPhase> {
        self.async_work_cache
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .foreground_phase
            .get(agent_id)
            .copied()
    }

    pub fn cached_foreground_phase(
        &self,
        agent: &AgentSummary,
    ) -> Option<orbit_protocol::ForegroundTurnPhase> {
        if agent.archived_at.is_some() || !agent.status.is_foreground_busy() {
            return None;
        }
        self.cached_raw_foreground_phase(&agent.agent_id)
    }

    /// Atomic O(1) snapshot of `(has_pending_async_work, waiting_on)` under a single lock so
    /// unrelated `AgentUpdated` broadcasts (auto-naming, pin, seq bumps) never observe a torn
    /// `(false, Some(...))` pair while still preserving valid grace-window `(true, None)` states.
    pub fn cached_async_work_snapshot(
        &self,
        agent: &AgentSummary,
    ) -> (bool, Option<orbit_protocol::AgentWaitingSummary>) {
        if agent.archived_at.is_some()
            || matches!(
                agent.status,
                AgentStatus::Closed | AgentStatus::Error { .. }
            )
        {
            return (false, None);
        }
        let in_grace = self.is_in_deferred_grace(&agent.agent_id);
        let (cached_pending, cached_waiting) = {
            let guard = self
                .async_work_cache
                .lock()
                .unwrap_or_else(|p| p.into_inner());
            (
                guard.pending.contains(&agent.agent_id),
                guard
                    .waiting
                    .get(&agent.agent_id)
                    .copied()
                    .filter(|w| !w.is_empty()),
            )
        };
        let status_waiting = agent.status.waiting_summary();
        let merged = cached_waiting.unwrap_or_default().merge_max(status_waiting);
        let waiting_on = (!merged.is_empty()).then_some(merged);
        let has_pending =
            agent.status.is_waiting() || in_grace || cached_pending || waiting_on.is_some();
        (has_pending, waiting_on)
    }

    /// Fast O(1) lookup for structured `waiting_on` via the atomic async-work snapshot.
    pub fn cached_waiting_on(
        &self,
        agent: &AgentSummary,
    ) -> Option<orbit_protocol::AgentWaitingSummary> {
        self.cached_async_work_snapshot(agent).1
    }

    /// Fast O(1) lookup for `has_pending_async_work` via the atomic async-work snapshot.
    pub fn cached_has_pending_async_work(&self, agent: &AgentSummary) -> bool {
        self.cached_async_work_snapshot(agent).0
    }

    const MAX_ASYNC_WORK_DEPTH: usize = 8;
    const MAX_ASYNC_WORK_STEPS: usize = 512;

    /// Returns whether a local `FinishSubscription` represents owned worker async work that should
    /// hold `caller_agent_id` in `has_pending_async_work = true` (driving a working spinner and
    /// deferring session settlement).
    ///
    /// Subscriptions targeting independent visible sibling conversations (e.g. `message_peer`
    /// with `notify_on_finish: true`, or `send_agent_prompt` to an unrelated top-level peer)
    /// still fire their background wakeup notification when the peer finishes, but do NOT mark
    /// the idle caller as actively "working".
    pub(crate) fn is_owned_local_finish_sub(
        caller_agent_id: &str,
        sub: &orbit_store::StoredFinishSubscription,
        child: &AgentSummary,
    ) -> bool {
        sub.require_parent_owner
            || child.parent_agent_id.as_deref() == Some(caller_agent_id)
            || !child.is_primary_conversation()
    }

    pub(super) fn node_has_intrinsic_async_work(
        store: &OrbitStore,
        agent_id: &str,
        status: &AgentStatus,
    ) -> bool {
        if matches!(status, AgentStatus::Closed | AgentStatus::Error { .. }) {
            return false;
        }
        if status.is_waiting() {
            return true;
        }
        if store
            .list_open_provider_bg_tasks(agent_id)
            .map(|tasks| !tasks.is_empty())
            .unwrap_or(false)
        {
            return true;
        }
        if store
            .list_provider_subagents(agent_id)
            .map(|subs| {
                subs.into_iter()
                    .any(|s| s.status == orbit_protocol::ProviderSubagentStatus::Running)
            })
            .unwrap_or(false)
        {
            return true;
        }
        if store
            .list_armed_conditional_timers(Some(agent_id))
            .map(|timers| !timers.is_empty())
            .unwrap_or(false)
        {
            return true;
        }
        store
            .get_active_goal_for_agent(agent_id)
            .ok()
            .flatten()
            .is_some_and(|(g, _)| {
                matches!(
                    g.status,
                    orbit_protocol::GoalStatus::Running | orbit_protocol::GoalStatus::Verifying
                )
            })
    }

    pub(super) fn is_remote_target_host(
        target_host_id: Option<&str>,
        self_host_id: Option<&str>,
    ) -> bool {
        target_host_id
            .map(str::trim)
            .filter(|h| !h.is_empty())
            .is_some_and(|h| self_host_id.is_none_or(|self_h| h != self_h))
    }

    pub(super) fn has_active_managed_descendants_inner(
        store: &OrbitStore,
        root_agent_id: &str,
        grace_agents: Option<&std::collections::HashSet<String>>,
        self_host_id: Option<&str>,
        path: &mut std::collections::HashSet<String>,
        steps: &mut usize,
        depth: usize,
    ) -> bool {
        if depth >= Self::MAX_ASYNC_WORK_DEPTH || *steps >= Self::MAX_ASYNC_WORK_STEPS {
            return false;
        }
        let Ok(children) = store.list_agents_filtered(None, false, true, Some(root_agent_id))
        else {
            return false;
        };
        for child in children {
            if *steps >= Self::MAX_ASYNC_WORK_STEPS {
                break;
            }
            if child.archived_at.is_some()
                || matches!(
                    child.status,
                    AgentStatus::Closed | AgentStatus::Error { .. }
                )
            {
                continue;
            }
            if !path.insert(child.agent_id.clone()) {
                continue;
            }
            *steps += 1;
            let active = child.status.is_foreground_busy()
                || matches!(child.status, AgentStatus::AwaitingPermission { .. })
                || child.status.is_waiting()
                || grace_agents.is_some_and(|ids| ids.contains(&child.agent_id))
                || Self::node_has_intrinsic_async_work(store, &child.agent_id, &child.status)
                || Self::has_owned_non_cyclic_finish_subs_inner(
                    store,
                    &child.agent_id,
                    grace_agents,
                    self_host_id,
                    path,
                    steps,
                    depth + 1,
                )
                || Self::has_active_managed_descendants_inner(
                    store,
                    &child.agent_id,
                    grace_agents,
                    self_host_id,
                    path,
                    steps,
                    depth + 1,
                );
            path.remove(&child.agent_id);
            if active {
                return true;
            }
        }
        false
    }

    fn child_has_owned_local_or_remote_finish_sub(
        store: &OrbitStore,
        child_agent_id: &str,
        self_host_id: Option<&str>,
    ) -> bool {
        let child_subs = store
            .list_finish_subscriptions_for_caller(child_agent_id)
            .unwrap_or_default();
        child_subs.iter().any(|cs| {
            if Self::is_remote_target_host(cs.target_host_id.as_deref(), self_host_id) {
                return true;
            }
            if cs.child_agent_id == child_agent_id {
                return false;
            }
            store
                .get_agent(&cs.child_agent_id)
                .ok()
                .flatten()
                .is_some_and(|gc| {
                    gc.archived_at.is_none()
                        && !matches!(gc.status, AgentStatus::Closed | AgentStatus::Error { .. })
                        && Self::is_owned_local_finish_sub(child_agent_id, cs, &gc)
                })
        })
    }

    pub(super) fn has_owned_non_cyclic_finish_subs_inner(
        store: &OrbitStore,
        caller_id: &str,
        grace_agents: Option<&std::collections::HashSet<String>>,
        self_host_id: Option<&str>,
        path: &mut std::collections::HashSet<String>,
        steps: &mut usize,
        depth: usize,
    ) -> bool {
        if depth >= Self::MAX_ASYNC_WORK_DEPTH || *steps >= Self::MAX_ASYNC_WORK_STEPS {
            return false;
        }
        let Ok(subs) = store.list_finish_subscriptions_for_caller(caller_id) else {
            return false;
        };
        for sub in subs {
            if *steps >= Self::MAX_ASYNC_WORK_STEPS {
                break;
            }
            if Self::is_remote_target_host(sub.target_host_id.as_deref(), self_host_id) {
                return true;
            }
            if sub.child_agent_id == caller_id || path.contains(&sub.child_agent_id) {
                continue;
            }
            let Ok(Some(child)) = store.get_agent(&sub.child_agent_id) else {
                continue;
            };
            if child.archived_at.is_some()
                || matches!(
                    child.status,
                    AgentStatus::Closed | AgentStatus::Error { .. }
                )
            {
                continue;
            }
            if !Self::is_owned_local_finish_sub(caller_id, &sub, &child) {
                continue;
            }
            if child.status.is_foreground_busy()
                || matches!(child.status, AgentStatus::AwaitingPermission { .. })
                || child.status.is_waiting()
                || grace_agents.is_some_and(|ids| ids.contains(&child.agent_id))
            {
                return true;
            }
            // Owned local target is currently `Idle`. Explore with cycle detection:
            // - Intrinsic work / active managed descendants -> genuinely active.
            // - Acyclic owned leaf (no owned downstream subscriptions) -> briefly pending until
            //   `FinishSubscriptionManager` delivers the completion and removes the row.
            // - Downstream owned subscriptions -> pending ONLY if at least one escapes `path`
            //   with real/acyclic work (breaking pure all-Idle cycles like A <-> B or A->B->C->A).
            if !path.insert(child.agent_id.clone()) {
                continue;
            }
            *steps += 1;
            let child_own_work =
                Self::node_has_intrinsic_async_work(store, &child.agent_id, &child.status)
                    || Self::has_active_managed_descendants_inner(
                        store,
                        &child.agent_id,
                        grace_agents,
                        self_host_id,
                        path,
                        steps,
                        depth + 1,
                    );
            let child_pending = child_own_work
                || !Self::child_has_owned_local_or_remote_finish_sub(
                    store,
                    &child.agent_id,
                    self_host_id,
                )
                || Self::has_owned_non_cyclic_finish_subs_inner(
                    store,
                    &child.agent_id,
                    grace_agents,
                    self_host_id,
                    path,
                    steps,
                    depth + 1,
                );
            path.remove(&child.agent_id);
            if child_pending {
                return true;
            }
        }
        false
    }

    /// Cycle-safe check used by `FinishSubscriptionManager` and `orbit_agent(action="wait")` to
    /// decide whether an `Idle` target still has genuine pending async work independent of
    /// `excluded_caller_id`.
    ///
    /// Seeding `path` with `{ excluded_caller_id, agent_id }` guarantees that mutual watches
    /// (`A <-> B` or `A -> B -> C -> A`) never deadlock each other, while still holding off when
    /// `agent_id` has active managed children, running provider subagents, armed timers, active
    /// goals, grace-window coalescing, or an acyclic downstream child subscription.
    pub(crate) fn agent_has_non_cyclic_pending_async_work_excluding(
        store: &OrbitStore,
        agent_id: &str,
        status: &AgentStatus,
        grace_agents: Option<&std::collections::HashSet<String>>,
        excluded_caller_id: Option<&str>,
        self_host_id: Option<&str>,
    ) -> bool {
        if matches!(status, AgentStatus::Closed | AgentStatus::Error { .. }) {
            return false;
        }
        if grace_agents.is_some_and(|ids| ids.contains(agent_id)) {
            return true;
        }
        if Self::node_has_intrinsic_async_work(store, agent_id, status) {
            return true;
        }
        let mut path = std::collections::HashSet::new();
        path.insert(agent_id.to_string());
        if let Some(excluded) = excluded_caller_id {
            path.insert(excluded.to_string());
        }
        let mut steps = 0usize;
        if Self::has_active_managed_descendants_inner(
            store,
            agent_id,
            grace_agents,
            self_host_id,
            &mut path,
            &mut steps,
            0,
        ) {
            return true;
        }
        Self::has_owned_non_cyclic_finish_subs_inner(
            store,
            agent_id,
            grace_agents,
            self_host_id,
            &mut path,
            &mut steps,
            0,
        )
    }

    pub(super) fn has_active_managed_descendants_in_store_with_grace(
        store: &OrbitStore,
        root_agent_id: &str,
        grace_agents: Option<&std::collections::HashSet<String>>,
        self_host_id: Option<&str>,
    ) -> bool {
        let mut path = std::collections::HashSet::new();
        path.insert(root_agent_id.to_string());
        let mut steps = 0usize;
        Self::has_active_managed_descendants_inner(
            store,
            root_agent_id,
            grace_agents,
            self_host_id,
            &mut path,
            &mut steps,
            0,
        )
    }

    #[cfg(test)]
    pub(crate) fn compute_pending_async_work_in_store(
        store: &OrbitStore,
        agent_id: &str,
        status: &AgentStatus,
    ) -> PendingAsyncWork {
        Self::compute_pending_async_work_in_store_for_host(store, agent_id, status, None, None)
    }

    pub(super) fn count_active_subagents_without_grace(
        store: &OrbitStore,
        agent_id: &str,
        self_host_id: Option<&str>,
    ) -> u32 {
        let mut active_ids: std::collections::HashSet<String> = std::collections::HashSet::new();
        if let Ok(children) = store.list_agents_filtered(None, false, true, Some(agent_id)) {
            for child in children {
                if child.archived_at.is_some()
                    || matches!(
                        child.status,
                        AgentStatus::Closed | AgentStatus::Error { .. }
                    )
                {
                    continue;
                }
                let mut path = std::collections::HashSet::new();
                path.insert(agent_id.to_string());
                path.insert(child.agent_id.clone());
                let mut steps = 0usize;
                let active = child.status.is_foreground_busy()
                    || matches!(child.status, AgentStatus::AwaitingPermission { .. })
                    || child.status.is_waiting()
                    || Self::node_has_intrinsic_async_work(store, &child.agent_id, &child.status)
                    || Self::has_owned_non_cyclic_finish_subs_inner(
                        store,
                        &child.agent_id,
                        None,
                        self_host_id,
                        &mut path,
                        &mut steps,
                        1,
                    )
                    || Self::has_active_managed_descendants_inner(
                        store,
                        &child.agent_id,
                        None,
                        self_host_id,
                        &mut path,
                        &mut steps,
                        1,
                    );
                if active {
                    active_ids.insert(child.agent_id);
                }
            }
        }
        if let Ok(subs) = store.list_finish_subscriptions_for_caller(agent_id) {
            for sub in subs {
                if Self::is_remote_target_host(sub.target_host_id.as_deref(), self_host_id) {
                    active_ids.insert(format!(
                        "remote:{}:{}",
                        sub.target_host_id.as_deref().unwrap_or(""),
                        sub.child_agent_id
                    ));
                    continue;
                }
                if sub.child_agent_id == agent_id || active_ids.contains(&sub.child_agent_id) {
                    continue;
                }
                let Ok(Some(child)) = store.get_agent(&sub.child_agent_id) else {
                    continue;
                };
                if child.archived_at.is_some()
                    || matches!(
                        child.status,
                        AgentStatus::Closed | AgentStatus::Error { .. }
                    )
                    || !Self::is_owned_local_finish_sub(agent_id, &sub, &child)
                {
                    continue;
                }
                if child.status.is_foreground_busy()
                    || matches!(child.status, AgentStatus::AwaitingPermission { .. })
                    || child.status.is_waiting()
                {
                    active_ids.insert(child.agent_id);
                    continue;
                }
                let mut path = std::collections::HashSet::new();
                path.insert(agent_id.to_string());
                path.insert(child.agent_id.clone());
                let mut steps = 0usize;
                let child_own_work =
                    Self::node_has_intrinsic_async_work(store, &child.agent_id, &child.status)
                        || Self::has_active_managed_descendants_inner(
                            store,
                            &child.agent_id,
                            None,
                            self_host_id,
                            &mut path,
                            &mut steps,
                            1,
                        );
                let child_pending = child_own_work
                    || !Self::child_has_owned_local_or_remote_finish_sub(
                        store,
                        &child.agent_id,
                        self_host_id,
                    )
                    || Self::has_owned_non_cyclic_finish_subs_inner(
                        store,
                        &child.agent_id,
                        None,
                        self_host_id,
                        &mut path,
                        &mut steps,
                        1,
                    );
                if child_pending {
                    active_ids.insert(child.agent_id);
                }
            }
        }
        active_ids.len() as u32
    }

    pub(crate) fn compute_pending_async_work_in_store_for_host(
        store: &OrbitStore,
        agent_id: &str,
        status: &AgentStatus,
        grace_agents: Option<&std::collections::HashSet<String>>,
        self_host_id: Option<&str>,
    ) -> PendingAsyncWork {
        let open_bg_tasks = if matches!(status, AgentStatus::Closed | AgentStatus::Error { .. }) {
            Vec::new()
        } else {
            store
                .list_open_provider_bg_tasks(agent_id)
                .unwrap_or_default()
        };
        let status_waiting = status.waiting_summary();
        let status_bg_waiting = status.is_waiting();
        let provider_background_waiting = status_bg_waiting || !open_bg_tasks.is_empty();
        let active_managed_subagents = Self::has_active_managed_descendants_in_store_with_grace(
            store,
            agent_id,
            grace_agents,
            self_host_id,
        );
        let running_provider_subagents_count = store
            .list_provider_subagents(agent_id)
            .map(|subs| {
                subs.into_iter()
                    .filter(|s| s.status == orbit_protocol::ProviderSubagentStatus::Running)
                    .count() as u32
            })
            .unwrap_or(0);
        let active_provider_subagents = running_provider_subagents_count > 0;
        let mut sub_path = std::collections::HashSet::new();
        sub_path.insert(agent_id.to_string());
        let mut sub_steps = 0usize;
        let pending_finish_subscriptions = Self::has_owned_non_cyclic_finish_subs_inner(
            store,
            agent_id,
            grace_agents,
            self_host_id,
            &mut sub_path,
            &mut sub_steps,
            0,
        );
        let armed_timers_count = store
            .list_armed_conditional_timers(Some(agent_id))
            .map(|timers| timers.len() as u32)
            .unwrap_or(0);
        let armed_conditional_timers = armed_timers_count > 0;
        let active_goal_run = store
            .get_active_goal_for_agent(agent_id)
            .ok()
            .flatten()
            .is_some_and(|(g, _)| {
                matches!(
                    g.status,
                    orbit_protocol::GoalStatus::Running | orbit_protocol::GoalStatus::Verifying
                )
            });

        // Structured waiting counts (pure real dependencies; strictly excludes grace windows).
        // Component-wise max reconciles live `AgentStatus::Waiting.waiting_on` with persisted
        // SQLite rows without double-counting or cross-contaminating subagents/timers/bg tasks.
        let open_bg_timers = open_bg_tasks
            .iter()
            .filter(|(_, kind)| kind == "timer")
            .count() as u32;
        let open_bg_non_timer = open_bg_tasks
            .iter()
            .filter(|(_, kind)| kind != "timer")
            .count() as u32;
        let provider_timers = open_bg_timers.max(status_waiting.timers);
        let provider_bg_tasks = open_bg_non_timer.max(status_waiting.background_tasks);
        let provider_subagents = running_provider_subagents_count.max(status_waiting.subagents);
        let provider_goals = u32::from(active_goal_run).max(status_waiting.goals);
        let managed_and_sub_count = if active_managed_subagents || pending_finish_subscriptions {
            Self::count_active_subagents_without_grace(store, agent_id, self_host_id)
        } else {
            0
        };
        let waiting = orbit_protocol::AgentWaitingSummary {
            timers: armed_timers_count.saturating_add(provider_timers),
            subagents: managed_and_sub_count.saturating_add(provider_subagents),
            background_tasks: provider_bg_tasks,
            goals: provider_goals,
        };

        PendingAsyncWork {
            active_managed_subagents,
            active_provider_subagents,
            pending_finish_subscriptions,
            armed_conditional_timers,
            active_goal_run,
            provider_background_waiting,
            waiting,
        }
    }

    pub(super) fn extract_turn_completed_preview_from_store(
        store: &OrbitStore,
        agent_id: &str,
        task_summary_fallback: Option<&str>,
    ) -> Option<String> {
        if let Ok(events) = store.fetch_recent_timeline(agent_id, 20) {
            for ev in events.iter().rev() {
                if let TimelinePayload::AssistantMessage { text, .. } = &ev.payload {
                    let cleaned = strip_internal_thinking_tags(text);
                    if !cleaned.trim().is_empty() {
                        return Some(crate::hooks::truncate_hook_preview(&cleaned, 300));
                    }
                }
            }
        }
        task_summary_fallback
            .map(strip_internal_thinking_tags)
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .map(|s| crate::hooks::truncate_hook_preview(&s, 300))
    }

    pub(super) fn spawn_turn_completed_notification_hook(
        hooks: &Arc<crate::hooks::HooksEngine>,
        ag: &AgentSummary,
        preview: Option<String>,
    ) {
        let aid_payload = ag.agent_id.clone();
        let ws_bg = ag.workspace_id.clone();
        let cwd_str = ag.cwd.clone();
        let cwd_hook = PathBuf::from(&ag.cwd);
        let title_bg = ag.title.clone();
        let prov_bg = ag.provider.slug().to_string();
        let summary = preview.unwrap_or_else(|| "Turn completed".to_string());
        let _ = hooks.spawn_bounded_async(
            orbit_protocol::HookEventKind::Notification,
            move |hooks| async move {
                let notif_payload = serde_json::json!({
                    "event": "notification",
                    "kind": "turn_completed",
                    "agent_id": &aid_payload,
                    "agent_title": &title_bg,
                    "workspace_id": &ws_bg,
                    "cwd": &cwd_str,
                    "provider": &prov_bg,
                    "message": summary,
                });
                let _ = hooks
                    .dispatch_event_with_targets(
                        orbit_protocol::HookEventKind::Notification,
                        Some(&cwd_hook),
                        &["turn_completed".to_string(), prov_bg],
                        notif_payload,
                    )
                    .await;
            },
        );
    }

    pub(super) fn mark_deferred_finish(&self, agent_id: &str) {
        let generation = self
            .deferred_finish_gen_counter
            .fetch_add(1, Ordering::AcqRel);
        let prev = self.slots.with_state_mut(agent_id, |st| {
            st.deferred_finish.replace(DeferredFinishState {
                generation,
                grace_abort: None,
            })
        });
        if let Some(prev) = prev
            && let Some(abort) = prev.grace_abort
        {
            abort.abort();
        }
    }

    pub(super) fn cancel_deferred_finish(&self, agent_id: &str) {
        let removed = self
            .slots
            .with_existing_state_mut(agent_id, |st| st.deferred_finish.take())
            .flatten();
        if let Some(state) = removed
            && let Some(abort) = state.grace_abort
        {
            abort.abort();
        }
    }

    /// Authoritatively populate `has_pending_async_work` and structured `waiting_on` on a batch of
    /// `AgentSummary` records (used by `ListAgents` / snapshot queries) and sync the fast
    /// in-memory caches.
    pub async fn enrich_agent_summaries_async_work(
        &self,
        mut agents: Vec<AgentSummary>,
    ) -> Vec<AgentSummary> {
        if agents.is_empty() {
            return agents;
        }
        let live_account_slots = self.live_account_slot_map().await;
        let deferred_grace_ids = self.active_deferred_grace_ids();
        let store = Arc::clone(&self.store);
        let async_cache = Arc::clone(&self.async_work_cache);
        let self_host_id = self.host_id.clone();
        tokio::task::spawn_blocking(move || {
            let mut updates: Vec<(String, bool, Option<orbit_protocol::AgentWaitingSummary>)> =
                Vec::with_capacity(agents.len());
            for ag in &mut agents {
                if let Some(live_slot) = live_account_slots.get(&ag.agent_id) {
                    ag.labels.insert(
                        orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
                        live_slot.clone(),
                    );
                }
                let (pending, waiting_on) = if ag.archived_at.is_some()
                    || matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. })
                {
                    (false, None)
                } else {
                    let work = Self::compute_pending_async_work_in_store_for_host(
                        &store,
                        &ag.agent_id,
                        &ag.status,
                        Some(&deferred_grace_ids),
                        Some(&self_host_id),
                    );
                    (
                        deferred_grace_ids.contains(&ag.agent_id) || work.any(),
                        work.waiting_on(),
                    )
                };
                ag.has_pending_async_work = pending;
                ag.waiting_on = waiting_on;
                updates.push((ag.agent_id.clone(), pending, waiting_on));
            }
            let mut guard = async_cache.lock().unwrap_or_else(|p| p.into_inner());
            for (aid, pending, waiting_on) in updates {
                guard.sync(&aid, pending, waiting_on);
            }
            for ag in &mut agents {
                ag.foreground_phase = if ag.archived_at.is_none() && ag.status.is_foreground_busy()
                {
                    guard.foreground_phase.get(&ag.agent_id).copied()
                } else {
                    None
                };
            }
            agents
        })
        .await
        .unwrap_or_default()
    }

    /// Recompute `has_pending_async_work` and `waiting_on` for `agent_id`, sync caches, and
    /// broadcast an `AgentUpdated` snapshot when either field changed.
    pub(crate) async fn refresh_agent_async_work_flag(&self, agent_id: &str) {
        let aid = agent_id.to_string();
        let grace_ids = self.active_deferred_grace_ids();
        let in_grace = grace_ids.contains(agent_id);
        let self_host_id = self.host_id.clone();
        if let Ok(Some(ag)) = self
            .with_store(move |s| {
                let mut ag = s.get_agent(&aid).ok().flatten()?;
                let (pending, waiting_on) = if ag.archived_at.is_some()
                    || matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. })
                {
                    (false, None)
                } else {
                    let work = Self::compute_pending_async_work_in_store_for_host(
                        s,
                        &aid,
                        &ag.status,
                        Some(&grace_ids),
                        Some(&self_host_id),
                    );
                    (in_grace || work.any(), work.waiting_on())
                };
                ag.has_pending_async_work = pending;
                ag.waiting_on = waiting_on;
                Some(ag)
            })
            .await
        {
            let pending = ag.has_pending_async_work;
            let waiting = ag.waiting_on;
            let mut ag = ag;
            ag.foreground_phase = self.cached_foreground_phase(&ag);
            if self.sync_async_work_cache(agent_id, pending, waiting) {
                let _ = self.broadcast_tx.send(DaemonBroadcast::AgentUpdated(ag));
            }
        }
    }

    /// Rebuilds in-memory `pending_async_agents`, `cached_waiting_on`, and `deferred_finish_agents`
    /// after a daemon restart / hot upgrade so surviving subagents, finish subscriptions, armed
    /// timers, active goals, or provider `waiting:*` tasks still settle cleanly with
    /// `AttentionState::Finished` and `DaemonBroadcast::SessionSettled` once they complete.
    pub async fn recover_deferred_settlement_state(&self) {
        let self_host_id = self.host_id.clone();
        let recovered = self
            .with_store(move |s| {
                let Ok(agents) = s.list_agents_filtered(None, false, true, None) else {
                    return Vec::new();
                };
                let mut out = Vec::new();
                for ag in agents {
                    if ag.archived_at.is_some()
                        || matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. })
                    {
                        continue;
                    }
                    let work = Self::compute_pending_async_work_in_store_for_host(
                        s,
                        &ag.agent_id,
                        &ag.status,
                        None,
                        Some(&self_host_id),
                    );
                    if !work.any() {
                        continue;
                    }
                    let should_defer = !ag.background
                        && ag.attention == AttentionState::None
                        && ((matches!(ag.status, AgentStatus::Idle) && ag.latest_seq > 0)
                            || ag.status.is_waiting());
                    out.push((ag.agent_id, should_defer, work.waiting_on()));
                }
                out
            })
            .await
            .unwrap_or_default();

        for (agent_id, should_defer, waiting_on) in recovered {
            self.sync_async_work_cache(&agent_id, true, waiting_on);
            if should_defer {
                self.mark_deferred_finish(&agent_id);
            }
        }
    }

    /// Walk up the managed parent chain (bounded at depth 8 with cycle guard) and refresh
    /// `has_pending_async_work` on every ancestor.
    pub(crate) async fn refresh_ancestors_async_work_flag(&self, start_parent_id: &str) {
        let ancestors = self.collect_ancestor_agent_ids(start_parent_id).await;
        for ancestor_id in ancestors {
            self.refresh_agent_async_work_flag(&ancestor_id).await;
        }
    }

    pub(super) async fn collect_ancestor_agent_ids(&self, start_parent_id: &str) -> Vec<String> {
        let start = start_parent_id.to_string();
        self.with_store(move |s| {
            let mut out = Vec::new();
            let mut visited = std::collections::HashSet::new();
            let mut cursor = Some(start);
            while let Some(current) = cursor {
                if out.len() >= 8 || !visited.insert(current.clone()) {
                    break;
                }
                let next_parent = s
                    .get_agent(&current)
                    .ok()
                    .flatten()
                    .and_then(|a| a.parent_agent_id);
                out.push(current);
                cursor = next_parent;
            }
            out
        })
        .await
        .unwrap_or_default()
    }

    /// Called whenever an async dependency (managed child, native provider subagent, durable
    /// `FinishSubscription`, armed `ConditionalTimer`, active `GoalRun`, or provider `waiting:*`)
    /// settles for `agent_id`. Recomputes `has_pending_async_work`, broadcasts updated state, and
    /// — if the session owes a deferred completion — arms the coalescing grace timer before
    /// silently marking `AttentionState::Finished` + `SessionSettled`.
    pub(crate) async fn on_async_dependency_settled(&self, agent_id: &str) {
        let aid = agent_id.to_string();
        let grace_ids = self.active_deferred_grace_ids();
        let self_host_id = self.host_id.clone();
        let snapshot = self
            .with_store(move |s| {
                let ag = s.get_agent(&aid).ok().flatten()?;
                let pending = Self::compute_pending_async_work_in_store_for_host(
                    s,
                    &aid,
                    &ag.status,
                    Some(&grace_ids),
                    Some(&self_host_id),
                );
                let has_queued = s.peek_next_queued_prompt(&aid).ok().flatten().is_some();
                Some((ag, pending.any(), pending.waiting_on(), has_queued))
            })
            .await
            .ok()
            .flatten();

        let Some((mut ag, still_pending, waiting_on, has_queued)) = snapshot else {
            self.cancel_deferred_finish(agent_id);
            self.sync_async_work_cache(agent_id, false, None);
            return;
        };

        let is_terminal_or_archived = ag.archived_at.is_some()
            || matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. });
        if is_terminal_or_archived {
            self.cancel_deferred_finish(agent_id);
            self.sync_async_work_cache(agent_id, false, None);
            return;
        }

        if still_pending {
            // At least one other async dependency is still active; abort any stale grace timer
            // while keeping the deferred-finish intent armed.
            if let Some(abort) = self
                .slots
                .with_existing_state_mut(agent_id, |st| {
                    st.deferred_finish
                        .as_mut()
                        .and_then(|df| df.grace_abort.take())
                })
                .flatten()
            {
                abort.abort();
            }
            ag.has_pending_async_work = true;
            ag.waiting_on = waiting_on;
            if self.sync_async_work_cache(agent_id, true, waiting_on) {
                let _ = self.broadcast_tx.send(DaemonBroadcast::AgentUpdated(ag));
            }
            return;
        }

        // All REAL waiting dependencies have settled — record whether `waiting_on` was previously
        // non-empty and immediately clear it from the atomic cache when staying in grace (or clear
        // both atomically when not entering grace).
        ag.waiting_on = None;

        let can_arm_grace = !ag.background
            && matches!(ag.status, AgentStatus::Idle)
            && !has_queued
            && ag.attention == AttentionState::None;

        if can_arm_grace {
            let expected_gen = self
                .slots
                .with_existing_state_mut(agent_id, |st| match st.deferred_finish.as_mut() {
                    Some(state) => {
                        if state.grace_abort.is_some() {
                            // Grace timer already armed for this generation; keep pending flag true.
                            None
                        } else {
                            let next_gen = self
                                .deferred_finish_gen_counter
                                .fetch_add(1, Ordering::AcqRel);
                            state.generation = next_gen;
                            Some(next_gen)
                        }
                    }
                    None => None,
                })
                .flatten();

            if let Some(gen_token) = expected_gen {
                let mgr_weak = self.self_weak.clone();
                let store = Arc::clone(&self.store);
                let hooks = Arc::clone(&self.hooks);
                let broadcast_tx = self.broadcast_tx.clone();
                let slots_bg = Arc::clone(&self.slots);
                let async_cache = Arc::clone(&self.async_work_cache);
                let aid_task = agent_id.to_string();
                let grace = self.deferred_settlement_grace();
                let host_id_task = self.host_id.clone();

                let handle = tokio::spawn(async move {
                    tokio::time::sleep(grace).await;

                    let still_matching = slots_bg
                        .with_existing_state(&aid_task, |st| {
                            st.deferred_finish
                                .as_ref()
                                .is_some_and(|df| df.generation == gen_token)
                        })
                        .unwrap_or(false);
                    if !still_matching {
                        return;
                    }

                    let store_commit = Arc::clone(&store);
                    let slots_commit = Arc::clone(&slots_bg);
                    let async_commit = Arc::clone(&async_cache);
                    let aid_commit = aid_task.clone();
                    let host_id_commit = host_id_task.clone();
                    let commit_outcome = tokio::task::spawn_blocking(move || {
                        let Some(mut ag) = store_commit.get_agent(&aid_commit).ok().flatten()
                        else {
                            slots_commit.with_existing_state_mut(&aid_commit, |st| {
                                st.deferred_finish = None;
                            });
                            async_commit
                                .lock()
                                .unwrap_or_else(|p| p.into_inner())
                                .clear(&aid_commit);
                            return None;
                        };
                        let grace_snapshot =
                            slots_commit.active_deferred_grace_ids_excluding(Some(&aid_commit));
                        let work_now = Self::compute_pending_async_work_in_store_for_host(
                            &store_commit,
                            &aid_commit,
                            &ag.status,
                            Some(&grace_snapshot),
                            Some(&host_id_commit),
                        );
                        let still_pending_now = work_now.any();
                        let queued_now = store_commit
                            .peek_next_queued_prompt(&aid_commit)
                            .ok()
                            .flatten()
                            .is_some();

                        let proceed = slots_commit
                            .with_existing_state_mut(&aid_commit, |st| {
                                let matches_gen = st
                                    .deferred_finish
                                    .as_ref()
                                    .is_some_and(|df| df.generation == gen_token);
                                if !matches_gen {
                                    return false;
                                }
                                if still_pending_now {
                                    if let Some(df) = st.deferred_finish.as_mut() {
                                        df.grace_abort = None;
                                    }
                                    async_commit.lock().unwrap_or_else(|p| p.into_inner()).sync(
                                        &aid_commit,
                                        true,
                                        work_now.waiting_on(),
                                    );
                                    return false;
                                }
                                st.deferred_finish = None;
                                true
                            })
                            .unwrap_or(false);
                        if !proceed {
                            return None;
                        }

                        async_commit
                            .lock()
                            .unwrap_or_else(|p| p.into_inner())
                            .clear(&aid_commit);

                        let is_top_level = !ag.background && ag.parent_agent_id.is_none();
                        let eligible = ag.archived_at.is_none()
                            && !ag.background
                            && matches!(ag.status, AgentStatus::Idle)
                            && !queued_now
                            && ag.attention == AttentionState::None;
                        ag.has_pending_async_work = false;
                        ag.waiting_on = None;
                        if !eligible {
                            return Some((ag, false, None));
                        }

                        let _ =
                            store_commit.set_agent_attention(&aid_commit, AttentionState::Finished);
                        ag.attention = AttentionState::Finished;
                        let preview = if is_top_level {
                            Self::extract_turn_completed_preview_from_store(
                                &store_commit,
                                &aid_commit,
                                ag.task_summary.as_deref(),
                            )
                        } else {
                            None
                        };
                        Some((ag, is_top_level, preview))
                    })
                    .await
                    .ok()
                    .flatten();

                    if let Some((settled_ag, emit_top_level_settled, preview)) = commit_outcome {
                        let parent_to_notify = settled_ag.parent_agent_id.clone();
                        if emit_top_level_settled {
                            Self::spawn_turn_completed_notification_hook(
                                &hooks,
                                &settled_ag,
                                preview.clone(),
                            );
                        }
                        let settled_evt = if emit_top_level_settled {
                            Some(DaemonBroadcast::SessionSettled {
                                agent_id: settled_ag.agent_id.clone(),
                                title: settled_ag.title.clone(),
                                workspace_id: settled_ag.workspace_id.clone(),
                                preview,
                            })
                        } else {
                            None
                        };
                        let _ = broadcast_tx.send(DaemonBroadcast::AgentUpdated(settled_ag));
                        if let Some(ev) = settled_evt {
                            let _ = broadcast_tx.send(ev);
                        }
                        if let Some(parent_id) = parent_to_notify
                            && let Some(mgr) = mgr_weak.upgrade()
                        {
                            if let Some(timers) = mgr.conditional_timers().await {
                                let all_settled =
                                    mgr.are_all_subagents_settled_async(&parent_id).await;
                                timers
                                    .notify_subagent_settled(&parent_id, all_settled)
                                    .await;
                            }
                            mgr.notify_ancestors_async_dependency_settled(&parent_id)
                                .await;
                        }
                    }
                });

                let abort_handle = handle.abort_handle();
                let armed = self
                    .slots
                    .with_existing_state_mut(agent_id, |st| {
                        if let Some(state) = st.deferred_finish.as_mut()
                            && state.generation == gen_token
                        {
                            state.grace_abort = Some(abort_handle.clone());
                            true
                        } else {
                            false
                        }
                    })
                    .unwrap_or(false);
                if armed {
                    if self.sync_async_work_cache(agent_id, true, None) {
                        ag.has_pending_async_work = true;
                        let _ = self.broadcast_tx.send(DaemonBroadcast::AgentUpdated(ag));
                    }
                    return;
                }
                abort_handle.abort();
                return;
            }

            // If we are already inside an active grace window, leave `has_pending_async_work = true`
            // and `waiting_on = None` until either reactive wakeup cancels it or the grace timer fires.
            if self.is_in_deferred_grace(agent_id) {
                if self.sync_async_work_cache(agent_id, true, None) {
                    ag.has_pending_async_work = true;
                    let _ = self.broadcast_tx.send(DaemonBroadcast::AgentUpdated(ag));
                }
                return;
            }
        } else if !matches!(ag.status, AgentStatus::Idle) {
            // Session is already running/awaiting permission again; clear deferred intent.
            self.cancel_deferred_finish(agent_id);
        }

        // No deferred finish pending (or not eligible); atomically clear both `has_pending_async_work`
        // and `waiting_on`, and notify clients (and any parent session) only when changed.
        let parent_to_notify = ag.parent_agent_id.clone();
        let is_now_idle = matches!(ag.status, AgentStatus::Idle);
        ag.has_pending_async_work = false;
        ag.waiting_on = None;
        if self.sync_async_work_cache(agent_id, false, None) {
            let _ = self.broadcast_tx.send(DaemonBroadcast::AgentUpdated(ag));
            if is_now_idle && let Some(ref parent_id) = parent_to_notify {
                if let Some(timers) = self.conditional_timers().await {
                    let all_settled = self.are_all_subagents_settled_async(parent_id).await;
                    timers.notify_subagent_settled(parent_id, all_settled).await;
                }
                self.notify_ancestors_async_dependency_settled(parent_id)
                    .await;
            }
        }
    }

    pub(crate) fn notify_ancestors_async_dependency_settled<'a>(
        &'a self,
        start_parent_id: &'a str,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        Box::pin(async move {
            let ancestors = self.collect_ancestor_agent_ids(start_parent_id).await;
            for ancestor_id in ancestors {
                self.on_async_dependency_settled(&ancestor_id).await;
            }
        })
    }

    pub(super) async fn record_context_telemetry(
        &self,
        agent_id: &str,
        prompt_tokens: u64,
        context_window_tokens: Option<u64>,
        recorded_at_ms: i64,
    ) {
        let incoming_win = context_window_tokens.filter(|&w| w > 0);
        let prev_in_mem_win = self
            .slots
            .with_existing_state(agent_id, |st| {
                st.last_call_prompt_occupancy
                    .and_then(|t| t.context_window_tokens)
                    .filter(|&w| w > 0)
            })
            .flatten();
        let aid = agent_id.to_string();
        let eff_win = match incoming_win.or(prev_in_mem_win) {
            Some(w) => Some(w),
            None => self
                .with_store({
                    let aid = aid.clone();
                    move |s| {
                        s.get_agent_context_telemetry(&aid)
                            .ok()
                            .flatten()
                            .and_then(|t| t.context_window_tokens)
                            .filter(|&w| w > 0)
                    }
                })
                .await
                .ok()
                .flatten(),
        };
        let telemetry = orbit_store::AgentContextTelemetry {
            prompt_tokens,
            context_window_tokens: eff_win,
            recorded_at_ms,
        };
        self.slots.with_state_mut(&aid, |st| {
            st.last_call_prompt_occupancy = Some(telemetry);
        });
        let _ = self
            .with_store(move |s| {
                let _ = s.upsert_agent_context_telemetry(&aid, telemetry);
            })
            .await;
    }
}
