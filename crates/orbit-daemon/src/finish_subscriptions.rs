//! Durable Finish & Permission-Checkpoint Subscriptions (`FinishSubscriptionManager`).
//!
//! Persists every `(caller_agent_id, child_agent_id, target_host_id)` watch in SQLite BEFORE
//! acknowledging `create_agent` / `send_agent_prompt`. Survives daemon restarts, emits actionable
//! permission checkpoints without ending the watch, retries notification delivery with exponential
//! backoff until acknowledged, and supports cross-host observation over `ConnectedHostsManager`.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, Instant};

use chrono::Utc;
use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageKind, AgentStatus, AgentSummary, PermissionCheckpointRef,
    TimelineEvent, TimelinePayload, WireMessage,
};
use orbit_store::{OrbitStore, StoredFinishSubscription};
use tokio::sync::{Mutex, broadcast, oneshot};
use tokio::task::AbortHandle;
use tracing::{info, warn};
use uuid::Uuid;

use crate::connected_hosts::{ConnectedHostsManager, RemoteHostEvent};
use crate::manager::{AgentOrchestrator, DaemonBroadcast};
use crate::messaging::{AgentMessageDelivery, AgentPromptSource, QueuedAgentMessage};

pub(crate) mod liveness;
pub(crate) mod settlement;
use liveness::{
    LivenessPolicy, detect_repeated_tool_failure_loop, format_loop_warning_body,
    format_stall_paused_body, format_stall_warning_body, inspect_agent_liveness,
    is_progress_timeline_event, is_status_exempt_from_stall,
};
use settlement::{
    remote_finish_reason, timeline_has_prompt_after, timeline_ready_for_idle_settlement,
    timeline_ready_for_terminal_settlement,
};

const FINISH_NOTIFICATION_MSG_LIMIT: usize = 4000;
const STATUS_POLL_WINDOW: Duration = Duration::from_secs(180);
const MAX_TRACKED_STATUS_POLLS: usize = 2048;
const EXTERNAL_STATUS_POLL_CALLER: &str = "__external__";

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct WatchKey {
    caller_agent_id: String,
    child_agent_id: String,
    target_host_id: Option<String>,
}

#[derive(Debug, Clone, Copy)]
struct StatusPollEntry {
    count: u32,
    last_polled_at: Instant,
}

#[derive(Clone, Copy)]
enum LocalWatchSource {
    Startup,
    Broadcast,
    Resync,
}

pub struct FinishSubscriptionManager {
    self_host_id: String,
    store: Arc<OrbitStore>,
    orchestrator: Arc<AgentOrchestrator>,
    delivery: Arc<AgentMessageDelivery>,
    connected_hosts: Arc<ConnectedHostsManager>,
    active_watches: Mutex<HashMap<WatchKey, (String, AbortHandle)>>,
    status_polls: Mutex<HashMap<WatchKey, StatusPollEntry>>,
    #[cfg(test)]
    liveness_policy_override: std::sync::Mutex<Option<LivenessPolicy>>,
}

impl FinishSubscriptionManager {
    pub fn new(
        self_host_id: String,
        store: Arc<OrbitStore>,
        orchestrator: Arc<AgentOrchestrator>,
        delivery: Arc<AgentMessageDelivery>,
        connected_hosts: Arc<ConnectedHostsManager>,
    ) -> Arc<Self> {
        Arc::new(Self {
            self_host_id,
            store,
            orchestrator,
            delivery,
            connected_hosts,
            active_watches: Mutex::new(HashMap::new()),
            status_polls: Mutex::new(HashMap::new()),
            #[cfg(test)]
            liveness_policy_override: std::sync::Mutex::new(None),
        })
    }

    #[cfg(test)]
    pub(crate) fn set_liveness_policy_override(&self, policy: Option<LivenessPolicy>) {
        if let Ok(mut guard) = self.liveness_policy_override.lock() {
            *guard = policy;
        }
    }

    async fn effective_liveness_policy(&self) -> LivenessPolicy {
        #[cfg(test)]
        if let Ok(guard) = self.liveness_policy_override.lock()
            && let Some(policy) = *guard
        {
            return policy;
        }
        let cfg = self.orchestrator.orch_config().read().await.clone();
        LivenessPolicy::from_orchestration_config(&cfg)
    }

    fn normalize_target_host(&self, target_host_id: Option<&str>) -> Option<String> {
        target_host_id
            .map(str::trim)
            .filter(|h| !h.is_empty() && *h != self.self_host_id)
            .map(ToOwned::to_owned)
    }

    fn status_poll_key(
        &self,
        caller_agent_id: Option<&str>,
        target_agent_id: &str,
        target_host_id: Option<&str>,
    ) -> WatchKey {
        let caller = caller_agent_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(EXTERNAL_STATUS_POLL_CALLER);
        WatchKey {
            caller_agent_id: caller.to_string(),
            child_agent_id: target_agent_id.to_string(),
            target_host_id: self.normalize_target_host(target_host_id),
        }
    }

    /// Restore all persisted finish subscriptions from SQLite after daemon startup & shim recovery.
    pub async fn start_recovery(self: &Arc<Self>) {
        let Ok(rows) = self.store.list_finish_subscriptions() else {
            return;
        };
        // Coalesce duplicate persisted rows for the same (caller, child, host) and drop invalid
        // self-subscriptions so legacy/orphan rows can never keep callers stuck in pending state.
        let mut grouped: HashMap<WatchKey, Vec<StoredFinishSubscription>> = HashMap::new();
        let mut cleaned_callers: std::collections::HashSet<String> =
            std::collections::HashSet::new();
        for row in rows {
            let normalized_host = self.normalize_target_host(row.target_host_id.as_deref());
            if normalized_host.is_none() && row.caller_agent_id == row.child_agent_id {
                let _ = self.store.delete_finish_subscription(&row.id);
                cleaned_callers.insert(row.caller_agent_id);
                continue;
            }
            let key = WatchKey {
                caller_agent_id: row.caller_agent_id.clone(),
                child_agent_id: row.child_agent_id.clone(),
                target_host_id: normalized_host,
            };
            grouped.entry(key).or_default().push(row);
        }
        for (key, mut group) in grouped {
            if let Some(mut primary) = group.pop() {
                let had_extras = !group.is_empty();
                for extra in group {
                    if extra.require_parent_owner {
                        primary.require_parent_owner = true;
                    }
                    primary.min_settled_seq = match (primary.min_settled_seq, extra.min_settled_seq)
                    {
                        (Some(a), Some(b)) => Some(a.max(b)),
                        (a, b) => a.or(b),
                    };
                    for perm_id in extra.delivered_perm_ids {
                        if !primary.delivered_perm_ids.iter().any(|p| p == &perm_id) {
                            primary.delivered_perm_ids.push(perm_id);
                        }
                    }
                    let _ = self.store.delete_finish_subscription(&extra.id);
                }
                // Cancellation uses the normalized watch key. Persist it even for a
                // single legacy row that explicitly named this host.
                if had_extras || primary.target_host_id != key.target_host_id {
                    primary.target_host_id = key.target_host_id;
                    let _ = self.store.upsert_finish_subscription(&primary);
                }
                if had_extras {
                    cleaned_callers.insert(primary.caller_agent_id.clone());
                }
                self.spawn_watch(primary, true, None).await;
            }
        }
        for caller_id in cleaned_callers {
            self.orchestrator
                .notify_ancestors_async_dependency_settled(&caller_id)
                .await;
        }
    }

    /// Commit a durable finish subscription to SQLite and begin observing immediately.
    pub async fn register(
        self: &Arc<Self>,
        caller_agent_id: String,
        child_agent_id: String,
        target_host_id: Option<String>,
        require_parent_owner: bool,
    ) -> anyhow::Result<StoredFinishSubscription> {
        self.register_with_baseline(
            caller_agent_id,
            child_agent_id,
            target_host_id,
            require_parent_owner,
            None,
            None,
        )
        .await
    }

    /// Commit a durable finish subscription anchored to an optional pre-prompt `min_settled_seq`
    /// baseline and optional local delivery acknowledgment receiver.
    ///
    /// When `min_settled_seq` is `Some(base)` (follow-up prompts such as `send_agent_prompt` or
    /// `message_peer` on an existing agent), pre-existing `Idle`, `Error`, `Closed`, or archived
    /// states at `<= base` are ignored while the new prompt wakes up and resumes the driver,
    /// preventing duplicate stale failure notifications and preserving completion delivery.
    pub async fn register_with_baseline(
        self: &Arc<Self>,
        caller_agent_id: String,
        child_agent_id: String,
        target_host_id: Option<String>,
        require_parent_owner: bool,
        min_settled_seq: Option<u64>,
        delivery_ack: Option<oneshot::Receiver<Result<(), String>>>,
    ) -> anyhow::Result<StoredFinishSubscription> {
        let normalized_host = self.normalize_target_host(target_host_id.as_deref());
        if normalized_host.is_none() && caller_agent_id == child_agent_id {
            anyhow::bail!("cannot register finish subscription for self (`{caller_agent_id}`)");
        }
        let sub = StoredFinishSubscription {
            id: format!("fs_{}", Uuid::new_v4().simple()),
            caller_agent_id,
            child_agent_id,
            target_host_id: normalized_host,
            require_parent_owner,
            delivered_perm_ids: Vec::new(),
            created_at: Utc::now(),
            min_settled_seq,
        };
        self.store.upsert_finish_subscription(&sub)?;
        self.clear_status_poll(
            Some(&sub.caller_agent_id),
            &sub.child_agent_id,
            sub.target_host_id.as_deref(),
        )
        .await;
        self.spawn_watch(sub.clone(), false, delivery_ack).await;
        self.orchestrator
            .refresh_ancestors_async_work_flag(&sub.caller_agent_id)
            .await;
        Ok(sub)
    }

    pub fn has_pending_for_caller(&self, caller_agent_id: &str) -> bool {
        self.store
            .has_finish_subscriptions_for_caller(caller_agent_id)
            .unwrap_or(false)
    }

    /// Return `true` if `caller_agent_id` currently has an active finish watch for `(child_agent_id, target_host_id)`.
    pub async fn has_active_watch(
        &self,
        caller_agent_id: &str,
        child_agent_id: &str,
        target_host_id: Option<&str>,
    ) -> bool {
        let key = WatchKey {
            caller_agent_id: caller_agent_id.to_string(),
            child_agent_id: child_agent_id.to_string(),
            target_host_id: self.normalize_target_host(target_host_id),
        };
        self.active_watches.lock().await.contains_key(&key)
    }

    /// Record an inspection (`status` / `activity` / peer peek) against a still-active target and
    /// return the consecutive poll count within [`STATUS_POLL_WINDOW`].
    pub async fn record_active_status_poll(
        &self,
        caller_agent_id: Option<&str>,
        target_agent_id: &str,
        target_host_id: Option<&str>,
    ) -> u32 {
        let key = self.status_poll_key(caller_agent_id, target_agent_id, target_host_id);
        let now = Instant::now();
        let mut guard = self.status_polls.lock().await;
        if let Some(entry) = guard.get_mut(&key) {
            if now.saturating_duration_since(entry.last_polled_at) <= STATUS_POLL_WINDOW {
                entry.count = entry.count.saturating_add(1);
            } else {
                entry.count = 1;
            }
            entry.last_polled_at = now;
            return entry.count;
        }
        if guard.len() >= MAX_TRACKED_STATUS_POLLS {
            guard.retain(|_, v| {
                now.saturating_duration_since(v.last_polled_at) <= STATUS_POLL_WINDOW
            });
            if guard.len() >= MAX_TRACKED_STATUS_POLLS
                && let Some(oldest_key) = guard
                    .iter()
                    .min_by_key(|(_, v)| v.last_polled_at)
                    .map(|(k, _)| k.clone())
            {
                guard.remove(&oldest_key);
            }
        }
        guard.insert(
            key,
            StatusPollEntry {
                count: 1,
                last_polled_at: now,
            },
        );
        1
    }

    /// Reset any tracked active-status poll counter for `(caller_agent_id, target_agent_id, target_host_id)`.
    pub async fn clear_status_poll(
        &self,
        caller_agent_id: Option<&str>,
        target_agent_id: &str,
        target_host_id: Option<&str>,
    ) {
        let key = self.status_poll_key(caller_agent_id, target_agent_id, target_host_id);
        self.status_polls.lock().await.remove(&key);
    }

    /// Cancel any active watches owned by a caller that was archived or deleted.
    pub async fn cancel_for_caller(&self, caller_agent_id: &str) {
        let _ = self
            .store
            .delete_finish_subscriptions_for_caller(caller_agent_id);
        let mut guard = self.active_watches.lock().await;
        guard.retain(|k, (_, abort)| {
            if k.caller_agent_id == caller_agent_id {
                abort.abort();
                false
            } else {
                true
            }
        });
        drop(guard);
        self.status_polls
            .lock()
            .await
            .retain(|k, _| k.caller_agent_id != caller_agent_id);
        self.orchestrator
            .notify_ancestors_async_dependency_settled(caller_agent_id)
            .await;
    }

    /// Silently cancel an active finish subscription for a specific `(caller, child, host)` pair
    /// (used when the caller archives/kills its child or settles it synchronously via `wait`).
    pub async fn cancel_for_pair(
        &self,
        caller_agent_id: &str,
        child_agent_id: &str,
        target_host_id: Option<&str>,
    ) {
        let pair = [(
            child_agent_id.to_string(),
            target_host_id.map(ToOwned::to_owned),
        )];
        self.cancel_for_pairs(caller_agent_id, &pair).await;
    }

    /// Silently cancel active finish subscriptions for multiple `(child, host)` pairs owned by `caller_agent_id`.
    pub async fn cancel_for_pairs(
        &self,
        caller_agent_id: &str,
        pairs: &[(String, Option<String>)],
    ) {
        if pairs.is_empty() {
            return;
        }
        let normalized: Vec<(String, Option<String>)> = pairs
            .iter()
            .map(|(cid, host)| (cid.clone(), self.normalize_target_host(host.as_deref())))
            .collect();
        for (child_id, host_opt) in &normalized {
            let _ = self.store.delete_finish_subscription_for_pair(
                caller_agent_id,
                child_id,
                host_opt.as_deref(),
            );
        }
        let mut guard = self.active_watches.lock().await;
        guard.retain(|k, (_, abort)| {
            let matches = k.caller_agent_id == caller_agent_id
                && normalized
                    .iter()
                    .any(|(cid, host)| k.child_agent_id == *cid && k.target_host_id == *host);
            if matches {
                abort.abort();
                false
            } else {
                true
            }
        });
        drop(guard);
        self.status_polls.lock().await.retain(|k, _| {
            !(k.caller_agent_id == caller_agent_id
                && normalized
                    .iter()
                    .any(|(cid, host)| k.child_agent_id == *cid && k.target_host_id == *host))
        });
        self.orchestrator
            .notify_ancestors_async_dependency_settled(caller_agent_id)
            .await;
    }

    async fn spawn_watch(
        self: &Arc<Self>,
        sub: StoredFinishSubscription,
        is_recovery: bool,
        delivery_ack: Option<oneshot::Receiver<Result<(), String>>>,
    ) {
        let key = WatchKey {
            caller_agent_id: sub.caller_agent_id.clone(),
            child_agent_id: sub.child_agent_id.clone(),
            target_host_id: sub.target_host_id.clone(),
        };
        let sub_id = sub.id.clone();
        let this = Arc::clone(self);
        let key_bg = key.clone();
        let sub_id_bg = sub_id.clone();
        let mut guard = self.active_watches.lock().await;
        let handle = tokio::spawn(async move {
            if sub.target_host_id.is_some() {
                this.run_remote_watch(sub, is_recovery).await;
            } else {
                this.run_local_watch(sub, is_recovery, delivery_ack).await;
            }
            let removed = {
                let mut active = this.active_watches.lock().await;
                if active
                    .get(&key_bg)
                    .is_some_and(|(cur_id, _)| cur_id == &sub_id_bg)
                {
                    active.remove(&key_bg);
                    true
                } else {
                    false
                }
            };
            if removed {
                this.status_polls.lock().await.remove(&key_bg);
            }
        });
        if let Some((_, prev_abort)) = guard.insert(key, (sub_id, handle.abort_handle())) {
            prev_abort.abort();
        }
    }

    #[cfg(test)]
    fn local_tail_events(&self, agent_id: &str) -> Vec<TimelineEvent> {
        self.store
            .fetch_timeline_tail_budgeted(agent_id, 200, usize::MAX)
            .map(|(events, _)| events)
            .unwrap_or_default()
    }

    async fn local_tail_events_async(&self, agent_id: &str) -> Vec<TimelineEvent> {
        let aid = agent_id.to_string();
        crate::manager::with_store(&self.store, move |s| {
            s.fetch_timeline_tail_budgeted(&aid, 200, usize::MAX)
                .map(|(events, _)| events)
                .unwrap_or_default()
        })
        .await
        .unwrap_or_default()
    }

    async fn fetch_remote_tail_events(
        &self,
        mesh_id: &str,
        target_host_id: &str,
        child_agent_id: &str,
    ) -> Vec<TimelineEvent> {
        let tl_req = Uuid::new_v4();
        match self
            .connected_hosts
            .send_rpc_in_mesh(
                mesh_id,
                target_host_id,
                tl_req,
                WireMessage::SubscribeTimeline {
                    request_id: tl_req,
                    agent_id: child_agent_id.to_string(),
                    since_seq: 0,
                    tail_limit: Some(200),
                },
                Duration::from_secs(10),
            )
            .await
        {
            Ok(WireMessage::TimelineCatchup { events, .. }) => events,
            _ => Vec::new(),
        }
    }

    async fn delete_subscription_silently(&self, sub: &StoredFinishSubscription) {
        let sub_id = sub.id.clone();
        let _ = crate::manager::with_store(&self.store, move |s| {
            let _ = s.delete_finish_subscription(&sub_id);
        })
        .await;
        self.orchestrator
            .notify_ancestors_async_dependency_settled(&sub.caller_agent_id)
            .await;
    }

    async fn should_settle_local_archived(
        &self,
        sub: &StoredFinishSubscription,
        ag: &AgentSummary,
        saw_running_or_perm: bool,
    ) -> bool {
        if ag.archived_at.is_none() {
            return false;
        }
        let Some(base) = sub.min_settled_seq else {
            return true;
        };
        if self.delivery.has_pending(&ag.agent_id).await {
            return false;
        }
        if saw_running_or_perm {
            return true;
        }
        let events = self.local_tail_events_async(&ag.agent_id).await;
        timeline_has_prompt_after(&events, base)
    }

    async fn should_settle_local_terminal(
        &self,
        sub: &StoredFinishSubscription,
        ag: &AgentSummary,
        saw_running_or_perm: bool,
    ) -> bool {
        if sub.min_settled_seq.is_none() {
            return true;
        }
        if self.delivery.has_pending(&ag.agent_id).await {
            return false;
        }
        let events = self.local_tail_events_async(&ag.agent_id).await;
        timeline_ready_for_terminal_settlement(
            &events,
            sub.min_settled_seq,
            saw_running_or_perm,
            ag.latest_seq,
            matches!(ag.status, AgentStatus::Closed),
        )
    }

    async fn should_settle_local_idle(
        &self,
        sub: &StoredFinishSubscription,
        ag: &AgentSummary,
        saw_running_or_perm: bool,
        is_recovery: bool,
    ) -> bool {
        if sub.min_settled_seq.is_some() && self.delivery.has_pending(&ag.agent_id).await {
            return false;
        }
        let events = self.local_tail_events_async(&ag.agent_id).await;
        timeline_ready_for_idle_settlement(
            &events,
            sub.min_settled_seq,
            saw_running_or_perm,
            is_recovery || sub.require_parent_owner,
            ag.latest_seq,
        )
    }

    async fn child_has_pending_async_work(
        &self,
        caller_agent_id: &str,
        child: &AgentSummary,
    ) -> bool {
        if child.archived_at.is_some()
            || matches!(
                child.status,
                AgentStatus::Closed | AgentStatus::Error { .. }
            )
        {
            return false;
        }
        let aid = child.agent_id.clone();
        let status = child.status.clone();
        let caller_id = caller_agent_id.to_string();
        let self_host_id = self.self_host_id.clone();
        let grace_ids = self.orchestrator.active_deferred_grace_ids();
        self.orchestrator
            .with_store(move |s| {
                AgentOrchestrator::agent_has_non_cyclic_pending_async_work_excluding(
                    s,
                    &aid,
                    &status,
                    Some(&grace_ids),
                    Some(&caller_id),
                    Some(&self_host_id),
                )
            })
            .await
            .unwrap_or(false)
    }

    async fn caller_should_receive(
        &self,
        sub: &StoredFinishSubscription,
        child: Option<&AgentSummary>,
    ) -> bool {
        let Ok(Some(caller)) = self.store.get_agent(&sub.caller_agent_id) else {
            return false;
        };
        if caller.archived_at.is_some() {
            return false;
        }
        if sub.require_parent_owner
            && let Some(c) = child
        {
            let matches_parent = c.parent_agent_id.as_deref() == Some(sub.caller_agent_id.as_str())
                && c.parent_host_id
                    .as_deref()
                    .is_none_or(|ph| ph == self.self_host_id);
            let matches_router = c.routed_by_agent_id() == Some(sub.caller_agent_id.as_str())
                && c.routed_by_host_id()
                    .is_none_or(|rh| rh == self.self_host_id);
            if !matches_parent && !matches_router {
                return false;
            }
        }
        true
    }

    // Return true once the subscription has settled or been removed.
    async fn observe_local_child(
        &self,
        sub: &mut StoredFinishSubscription,
        child: &AgentSummary,
        saw_active: &mut bool,
        is_recovery: bool,
        source: LocalWatchSource,
    ) -> bool {
        if !self.caller_should_receive(sub, Some(child)).await {
            self.delete_subscription_silently(sub).await;
            return true;
        }
        if self
            .should_settle_local_archived(sub, child, *saw_active)
            .await
        {
            self.deliver_local_terminal(sub, child, "was closed").await;
            return true;
        }

        let reason = match &child.status {
            AgentStatus::Initializing => return false,
            AgentStatus::Running { .. }
            | AgentStatus::AutonomousWakeup { .. }
            | AgentStatus::Waiting { .. }
            | AgentStatus::AwaitingPermission { .. } => {
                if sub.min_settled_seq.is_none()
                    || !self.delivery.has_pending(&child.agent_id).await
                {
                    *saw_active = true;
                }
                if let AgentStatus::AwaitingPermission { request_id, .. } = &child.status
                    && !matches!(source, LocalWatchSource::Resync)
                {
                    self.maybe_deliver_local_permission_checkpoint(sub, child, request_id)
                        .await;
                }
                return false;
            }
            AgentStatus::Idle => {
                if self
                    .child_has_pending_async_work(&sub.caller_agent_id, child)
                    .await
                {
                    if sub.min_settled_seq.is_none()
                        || !self.delivery.has_pending(&child.agent_id).await
                    {
                        *saw_active = true;
                    }
                    return false;
                }
                self.should_settle_local_idle(sub, child, *saw_active, is_recovery)
                    .await
                    .then_some("finished")
            }
            AgentStatus::Error { .. } | AgentStatus::Closed => self
                .should_settle_local_terminal(sub, child, *saw_active)
                .await
                .then_some(match child.status {
                    AgentStatus::Closed => "was closed",
                    _ => "errored",
                }),
        };
        if let Some(reason) = reason {
            self.deliver_local_terminal(sub, child, reason).await;
            return true;
        }
        if is_recovery
            && matches!(source, LocalWatchSource::Startup)
            && let Some(base) = sub.min_settled_seq
            && !self.delivery.has_pending(&child.agent_id).await
            && !timeline_has_prompt_after(
                &self.local_tail_events_async(&child.agent_id).await,
                base,
            )
        {
            // The queued follow-up was lost before dispatch. Remove its recovered watch.
            self.delete_subscription_silently(sub).await;
            return true;
        }
        false
    }

    async fn run_local_watch(
        &self,
        mut sub: StoredFinishSubscription,
        is_recovery: bool,
        mut delivery_ack: Option<oneshot::Receiver<Result<(), String>>>,
    ) {
        let mut rx = self.orchestrator.broadcast_tx.subscribe();
        let mut saw_active = false;
        let mut last_progress_at = Instant::now();
        let mut last_seen_seq = 0u64;
        let mut soft_stall_warned = false;
        let mut hard_stall_paused = false;
        let mut last_loop_warn_seq = 0u64;

        // Subscribe before checking SQLite so startup cannot miss a fast child transition.
        if let Ok(Some(child)) = self.store.get_agent(&sub.child_agent_id) {
            last_seen_seq = child.latest_seq;
            if self
                .observe_local_child(
                    &mut sub,
                    &child,
                    &mut saw_active,
                    is_recovery,
                    LocalWatchSource::Startup,
                )
                .await
            {
                return;
            }
        }

        loop {
            let policy = self.effective_liveness_policy().await;
            let mut wait_dur = Duration::from_secs(30);
            if saw_active {
                let elapsed = last_progress_at.elapsed();
                if !soft_stall_warned && let Some(warn) = policy.stall_warn_after {
                    wait_dur =
                        wait_dur.min(warn.saturating_sub(elapsed).max(Duration::from_millis(20)));
                }
                if !hard_stall_paused && let Some(pause) = policy.stall_pause_after {
                    wait_dur =
                        wait_dur.min(pause.saturating_sub(elapsed).max(Duration::from_millis(20)));
                }
            }

            tokio::select! {
                ack_res = recv_delivery_ack(&mut delivery_ack) => {
                    if let Err(dispatch_err) = ack_res {
                        self.deliver_dispatch_error_and_delete(&sub, &dispatch_err).await;
                        return;
                    }
                }
                recv_res = tokio::time::timeout(wait_dur, rx.recv()) => {
                    let (child, source, check_stall) = match recv_res {
                        Ok(Ok(DaemonBroadcast::TimelineLive(ev))) if ev.agent_id == sub.child_agent_id => {
                            if ev.seq > last_seen_seq {
                                last_seen_seq = ev.seq;
                            }
                            if is_progress_timeline_event(&ev.payload) {
                                last_progress_at = Instant::now();
                                soft_stall_warned = false;
                                hard_stall_paused = false;
                            }
                            if policy.loop_warn_threshold > 0
                                && matches!(
                                    ev.payload,
                                    TimelinePayload::ToolCall {
                                        status: orbit_protocol::ToolCallStatus::Failed
                                            | orbit_protocol::ToolCallStatus::Denied,
                                        ..
                                    }
                                )
                            {
                                let events = self.local_tail_events_async(&sub.child_agent_id).await;
                                let det = detect_repeated_tool_failure_loop(&events);
                                if det.consecutive_failures >= policy.loop_warn_threshold
                                    && det
                                        .consecutive_failures
                                        .is_multiple_of(policy.loop_warn_threshold)
                                    && det.last_call_seq > last_loop_warn_seq
                                    && let Ok(Some(child)) = self.store.get_agent(&sub.child_agent_id)
                                    && self.caller_should_receive(&sub, Some(&child)).await
                                {
                                    last_loop_warn_seq = det.last_call_seq;
                                    self.deliver_local_liveness_advisory(
                                        &sub,
                                        &child,
                                        "subagent_loop_warning",
                                        format_loop_warning_body(&child, &det),
                                    )
                                    .await;
                                }
                            }
                            continue;
                        }
                        Ok(Ok(DaemonBroadcast::AgentUpdated(child))) if child.agent_id == sub.child_agent_id => {
                            if child.latest_seq > last_seen_seq {
                                last_seen_seq = child.latest_seq;
                                last_progress_at = Instant::now();
                                soft_stall_warned = false;
                                hard_stall_paused = false;
                            }
                            (child, LocalWatchSource::Broadcast, false)
                        }
                        Ok(Ok(DaemonBroadcast::AgentDeleted(deleted_id))) if deleted_id == sub.child_agent_id => {
                            self.deliver_unavailable_and_delete(&sub, "is unavailable", None).await;
                            return;
                        }
                        Ok(Err(broadcast::error::RecvError::Lagged(_))) | Err(_) => {
                            match self.store.get_agent(&sub.child_agent_id) {
                                Ok(Some(child)) => {
                                    if child.latest_seq > last_seen_seq {
                                        last_seen_seq = child.latest_seq;
                                        last_progress_at = Instant::now();
                                        soft_stall_warned = false;
                                        hard_stall_paused = false;
                                    }
                                    (child, LocalWatchSource::Resync, true)
                                }
                                Ok(None) => {
                                    self.deliver_unavailable_and_delete(&sub, "is unavailable", None).await;
                                    return;
                                }
                                Err(_) => continue,
                            }
                        }
                        Ok(Ok(_)) => continue,
                        Ok(Err(broadcast::error::RecvError::Closed)) => return,
                    };
                    if self.observe_local_child(
                        &mut sub, &child, &mut saw_active, is_recovery, source,
                    ).await {
                        return;
                    }
                    let has_pending = self
                        .child_has_pending_async_work(&sub.caller_agent_id, &child)
                        .await;
                    let is_suspended = self
                        .orchestrator
                        .subagent_scheduler
                        .is_suspended(&child.agent_id);
                    if is_status_exempt_from_stall(&child.status, has_pending, is_suspended) {
                        // Exempt states (permission gates, nested waits, initializing/queuing)
                        // never burn stall time.
                        last_progress_at = Instant::now();
                        soft_stall_warned = false;
                        continue;
                    }
                    if check_stall && saw_active && !hard_stall_paused {
                        let silent = last_progress_at.elapsed();
                        let should_pause = policy
                            .stall_pause_after
                            .is_some_and(|pause| silent >= pause);
                        let should_warn = !soft_stall_warned
                            && policy
                                .stall_warn_after
                                .is_some_and(|warn| silent >= warn);
                        if should_pause || should_warn {
                            let events = self.local_tail_events_async(&child.agent_id).await;
                            let snap = inspect_agent_liveness(
                                &child,
                                &events,
                                Utc::now(),
                                is_suspended,
                                &policy,
                            );
                            if should_pause {
                                hard_stall_paused = true;
                                soft_stall_warned = true;
                                warn!(
                                    caller = %sub.caller_agent_id,
                                    child = %child.agent_id,
                                    silent_secs = silent.as_secs(),
                                    "Subagent sustained inactivity reached stall_pause_after; interrupting stuck turn cleanly"
                                );
                                let _ = self.orchestrator.interrupt_agent(&child.agent_id).await;
                                self.deliver_local_liveness_advisory(
                                    &sub,
                                    &child,
                                    "subagent_stall_paused",
                                    format_stall_paused_body(
                                        &child,
                                        silent.as_secs(),
                                        snap.active_tool_name.as_deref(),
                                    ),
                                )
                                .await;
                            } else if should_warn {
                                soft_stall_warned = true;
                                info!(
                                    caller = %sub.caller_agent_id,
                                    child = %child.agent_id,
                                    silent_secs = silent.as_secs(),
                                    "Subagent inactivity reached stall_warn_after; sending non-destructive advisory to parent"
                                );
                                self.deliver_local_liveness_advisory(
                                    &sub,
                                    &child,
                                    "subagent_stall_warning",
                                    format_stall_warning_body(
                                        &child,
                                        silent.as_secs(),
                                        snap.active_tool_name.as_deref(),
                                        policy.stall_pause_after.map(|d| d.as_secs()),
                                    ),
                                )
                                .await;
                            }
                        }
                    }
                }
            }
        }
    }

    async fn deliver_local_liveness_advisory(
        &self,
        sub: &StoredFinishSubscription,
        child: &AgentSummary,
        event: &str,
        body: String,
    ) {
        if !self.caller_should_receive(sub, Some(child)).await {
            return;
        }
        let message_id = format!("live_{}", Uuid::new_v4().simple());
        let msg = QueuedAgentMessage {
            recipient_id: sub.caller_agent_id.clone(),
            message_id: message_id.clone(),
            source: AgentPromptSource {
                kind: AgentMessageKind::FinishNotification,
                source_agent_id: Some(child.agent_id.clone()),
                source_host_id: Some(self.self_host_id.clone()),
                source_title: Some(child.title.clone()),
                event: Some(event.to_string()),
                permission_context: None,
            },
            body,
            active_turn_behavior: ActiveTurnBehavior::Queue,
            session_mode: None,
            unarchive: false,
        };
        if self.enqueue_with_retry(msg).await {
            info!(
                notification_id = %message_id,
                caller = %sub.caller_agent_id,
                child = %child.agent_id,
                event = %event,
                "Enqueued subagent liveness advisory for parent agent"
            );
        }
    }

    async fn observe_remote_child(
        &self,
        sub: &mut StoredFinishSubscription,
        child: &AgentSummary,
        mesh_id: &str,
        target_host_id: &str,
        saw_running: &mut bool,
        is_recovery: bool,
    ) -> bool {
        if !self.caller_should_receive(sub, Some(child)).await {
            self.delete_subscription_silently(sub).await;
            return true;
        }

        if child.archived_at.is_none() {
            match &child.status {
                AgentStatus::Initializing => return false,
                AgentStatus::Running { .. }
                | AgentStatus::AutonomousWakeup { .. }
                | AgentStatus::Waiting { .. }
                | AgentStatus::AwaitingPermission { .. } => {
                    *saw_running = true;
                    if let AgentStatus::AwaitingPermission { request_id, .. } = &child.status {
                        self.maybe_deliver_remote_permission_checkpoint(
                            sub,
                            child,
                            mesh_id,
                            target_host_id,
                            request_id,
                        )
                        .await;
                    }
                    return false;
                }
                AgentStatus::Idle if child.has_pending_async_work => {
                    *saw_running = true;
                    return false;
                }
                AgentStatus::Idle
                    if sub.min_settled_seq.is_none()
                        && !*saw_running
                        && !is_recovery
                        && !sub.require_parent_owner =>
                {
                    return false;
                }
                AgentStatus::Idle | AgentStatus::Error { .. } | AgentStatus::Closed => {}
            }
        }

        // Use one host-scoped snapshot for both the decision and its reply. A second
        // read could include the next turn. An unavailable tail supplies no evidence.
        let events = self
            .fetch_remote_tail_events(mesh_id, target_host_id, &child.agent_id)
            .await;
        let Some(reason) = remote_finish_reason(child, sub.min_settled_seq, *saw_running, &events)
        else {
            return false;
        };
        let last_msg = events.into_iter().rev().find_map(|ev| match ev.payload {
            TimelinePayload::AssistantMessage { text, .. } => Some(text),
            _ => None,
        });
        self.deliver_terminal_and_delete(sub, child, reason, last_msg.as_deref())
            .await;
        true
    }

    async fn run_remote_watch(&self, mut sub: StoredFinishSubscription, is_recovery: bool) {
        let Some(ref target_host_id) = sub.target_host_id.clone() else {
            return;
        };
        let caller_mesh_scope = self
            .store
            .get_agent(&sub.caller_agent_id)
            .ok()
            .flatten()
            .and_then(|a| a.mesh_scope());
        let mesh_id = match self
            .connected_hosts
            .resolve_effective_mesh_id(caller_mesh_scope.as_ref().map(|s| s.mesh_id.as_str()))
        {
            Ok(id) => id,
            Err(_) => {
                self.deliver_unavailable_and_delete(
                    &sub,
                    "ambiguous mesh scope",
                    Some(target_host_id.as_str()),
                )
                .await;
                return;
            }
        };
        if caller_mesh_scope
            .as_ref()
            .is_some_and(|sc| !sc.allows_host(target_host_id))
        {
            self.deliver_unavailable_and_delete(
                &sub,
                "host outside mesh scope",
                Some(target_host_id.as_str()),
            )
            .await;
            return;
        }
        let mut remote_rx = self.connected_hosts.remote_events_tx.subscribe();
        let mut consecutive_failures: u32 = 0;
        let mut saw_running = false;

        loop {
            if !self.caller_should_receive(&sub, None).await {
                self.delete_subscription_silently(&sub).await;
                return;
            }
            if !self
                .connected_hosts
                .is_host_registered_in_mesh(&mesh_id, target_host_id)
                .await
            {
                self.deliver_unavailable_and_delete(
                    &sub,
                    "host removed",
                    Some(target_host_id.as_str()),
                )
                .await;
                return;
            }

            // Probe remote agent status over Fleet Mesh
            let req_id = Uuid::new_v4();
            let probe_res = self
                .connected_hosts
                .send_rpc_in_mesh(
                    &mesh_id,
                    target_host_id,
                    req_id,
                    WireMessage::ListAgents {
                        request_id: req_id,
                        workspace_id: None,
                        include_archived: true,
                        include_background: true,
                        parent_agent_id: None,
                    },
                    Duration::from_secs(10),
                )
                .await;

            match probe_res {
                Ok(WireMessage::AgentsSnapshot { agents, .. }) => {
                    consecutive_failures = 0;
                    if let Some(child) = agents.into_iter().find(|a| {
                        a.agent_id == sub.child_agent_id
                            && caller_mesh_scope.as_ref().is_none_or(|cs| {
                                a.mesh_scope().is_none_or(|cm| cm.mesh_id == cs.mesh_id)
                            })
                    }) {
                        if self
                            .observe_remote_child(
                                &mut sub,
                                &child,
                                &mesh_id,
                                target_host_id,
                                &mut saw_running,
                                is_recovery,
                            )
                            .await
                        {
                            return;
                        }
                    } else {
                        self.deliver_unavailable_and_delete(
                            &sub,
                            "is unavailable",
                            Some(target_host_id.as_str()),
                        )
                        .await;
                        return;
                    }
                }
                _ => {
                    consecutive_failures += 1;
                    if consecutive_failures >= 3 {
                        self.deliver_unavailable_and_delete(
                            &sub,
                            "host unreachable",
                            Some(target_host_id.as_str()),
                        )
                        .await;
                        return;
                    }
                    let delay = Duration::from_secs((1u64 << consecutive_failures).min(5));
                    tokio::time::sleep(delay).await;
                    continue;
                }
            }

            // Wait for live push event from remote host (or re-poll every 3s)
            match tokio::time::timeout(Duration::from_secs(3), remote_rx.recv()).await {
                Ok(Ok(RemoteHostEvent::AgentUpdated {
                    mesh_id: ev_mesh,
                    host_id,
                    agent,
                })) if ev_mesh == mesh_id
                    && host_id == *target_host_id
                    && agent.agent_id == sub.child_agent_id =>
                {
                    if matches!(
                        agent.status,
                        AgentStatus::Running { .. }
                            | AgentStatus::AutonomousWakeup { .. }
                            | AgentStatus::Waiting { .. }
                            | AgentStatus::AwaitingPermission { .. }
                    ) {
                        saw_running = true;
                    }
                    // Loop around to process cleanly
                }
                Ok(Ok(RemoteHostEvent::HostRemoved {
                    mesh_id: ev_mesh,
                    host_id,
                })) if ev_mesh == mesh_id && host_id == *target_host_id => {
                    self.deliver_unavailable_and_delete(
                        &sub,
                        "host removed",
                        Some(target_host_id.as_str()),
                    )
                    .await;
                    return;
                }
                _ => {}
            }
        }
    }

    async fn maybe_deliver_local_permission_checkpoint(
        &self,
        sub: &mut StoredFinishSubscription,
        child: &AgentSummary,
        request_id: &str,
    ) {
        if sub.delivered_perm_ids.iter().any(|id| id == request_id) {
            return;
        }
        // PersonalRouter receives single-source risk-tiered pre-review notifications directly
        // from `AgentOrchestrator` (`manager.rs`); never emit a duplicate raw `permission_required`
        // wake-up that contradicts `pre_review_mode` or wakes the Router on Tier-3 / Plan gates.
        if self
            .store
            .get_agent(&sub.caller_agent_id)
            .ok()
            .flatten()
            .is_some_and(|caller| caller.is_personal_router())
        {
            sub.delivered_perm_ids.push(request_id.to_string());
            let _ = self
                .store
                .mark_finish_subscription_perm_delivered(&sub.id, request_id);
            return;
        }
        // Wait briefly in case `StatusChanged(AwaitingPermission)` arrived just ahead of
        // `PermissionRequest` ingestion on another task.
        let mut perm = None;
        for attempt in 0..8 {
            if let Some(found) = self
                .orchestrator
                .get_pending_permission(&child.agent_id, request_id)
                .await
            {
                perm = Some(found);
                break;
            }
            if attempt < 7 {
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        }
        let Some(perm) = perm else {
            return;
        };
        let perm_ref = PermissionCheckpointRef {
            agent_id: child.agent_id.clone(),
            host_id: None,
            request_id: perm.request_id.clone(),
            title: perm.title.clone(),
            detail: perm.detail.clone(),
            allowed_decisions: perm.allowed_decisions.clone(),
        };
        let body = format_permission_notification_body(child, None, &perm_ref);
        let message_id = format!("perm_chk_{}", Uuid::new_v4().simple());
        let msg = QueuedAgentMessage {
            recipient_id: sub.caller_agent_id.clone(),
            message_id: message_id.clone(),
            source: AgentPromptSource {
                kind: AgentMessageKind::FinishNotification,
                source_agent_id: Some(child.agent_id.clone()),
                source_host_id: Some(self.self_host_id.clone()),
                source_title: Some(child.title.clone()),
                event: Some("permission_required".into()),
                permission_context: Some(perm_ref),
            },
            body,
            active_turn_behavior: ActiveTurnBehavior::Queue,
            session_mode: None,
            unarchive: false,
        };
        if self.enqueue_with_retry(msg).await {
            sub.delivered_perm_ids.push(request_id.to_string());
            let _ = self
                .store
                .mark_finish_subscription_perm_delivered(&sub.id, request_id);
            info!(
                notification_id = %message_id,
                caller = %sub.caller_agent_id,
                child = %child.agent_id,
                request_id = %request_id,
                "Enqueued permission checkpoint notification for parent agent"
            );
        }
    }

    async fn maybe_deliver_remote_permission_checkpoint(
        &self,
        sub: &mut StoredFinishSubscription,
        child: &AgentSummary,
        mesh_id: &str,
        target_host_id: &str,
        request_id: &str,
    ) {
        if sub.delivered_perm_ids.iter().any(|id| id == request_id) {
            return;
        }
        // Remote async Guardian Tier-2 evaluation may still be in-flight when `StatusChanged(AwaitingPermission)`
        // arrives; retry with bounded backoff until the remote host publishes the pending permission.
        let mut matched_perm: Option<orbit_protocol::PendingPermissionSummary> = None;
        for attempt in 0..12u32 {
            let req_id = Uuid::new_v4();
            let perm_resp = self
                .connected_hosts
                .send_rpc_in_mesh(
                    mesh_id,
                    target_host_id,
                    req_id,
                    WireMessage::ListPendingPermissions {
                        request_id: req_id,
                        agent_id: Some(child.agent_id.clone()),
                    },
                    Duration::from_secs(10),
                )
                .await;
            match perm_resp {
                Ok(WireMessage::PendingPermissionsSnapshot { permissions, .. }) => {
                    if let Some(found) =
                        permissions.into_iter().find(|p| p.request_id == request_id)
                    {
                        matched_perm = Some(found);
                        break;
                    }
                    if attempt < 11 {
                        tokio::time::sleep(Duration::from_millis(250)).await;
                    }
                }
                _ => return,
            }
        }
        let Some(perm) = matched_perm else {
            return;
        };
        let caller_is_router = self
            .store
            .get_agent(&sub.caller_agent_id)
            .ok()
            .flatten()
            .is_some_and(|caller| caller.is_personal_router());
        let (event_tag, body) = if caller_is_router {
            let risk_level = perm
                .guardian_assessment
                .as_ref()
                .map(|a| a.risk_level)
                .unwrap_or(orbit_protocol::GuardianRiskLevel::High);
            let pre_review_mode = if let Some(router) = self.orchestrator.personal_router().await {
                router.config().await.pre_review_mode
            } else {
                orbit_protocol::RouterPreReviewMode::Disabled
            };
            // Never wake PersonalRouter for Tier-3 High/Critical, human_only, plan approvals,
            // or when pre-review is disabled.
            if perm.human_only
                || perm.plan_approval.is_some()
                || !matches!(
                    pre_review_mode,
                    orbit_protocol::RouterPreReviewMode::MediumRiskOnly
                        | orbit_protocol::RouterPreReviewMode::AssistOnly
                )
                || !matches!(
                    risk_level,
                    orbit_protocol::GuardianRiskLevel::Low
                        | orbit_protocol::GuardianRiskLevel::Medium
                )
            {
                sub.delivered_perm_ids.push(request_id.to_string());
                let _ = self
                    .store
                    .mark_finish_subscription_perm_delivered(&sub.id, request_id);
                return;
            }
            let prompt_body = if pre_review_mode == orbit_protocol::RouterPreReviewMode::AssistOnly
            {
                format!(
                    "Worker `{}` ({}) on host `{}` requests Tier-2 ({}) permission `{}`: {}.\n\
                     Pre-review mode is `assist_only`: do NOT resolve directly. \
                     Call `orbit_control(action=\"recommend_permission\", host_id=\"{}\", agent_id=\"{}\", request_id=\"{}\", decision=\"allow\"|\"deny\", reason=\"...\")` \
                     to attach your recommendation for the human.",
                    child.title,
                    child.agent_id,
                    target_host_id,
                    risk_level.as_str(),
                    perm.request_id,
                    perm.title,
                    target_host_id,
                    child.agent_id,
                    perm.request_id,
                )
            } else {
                format!(
                    "Worker `{}` ({}) on host `{}` requests Tier-2 ({}) permission `{}`: {}.\n\
                     Evaluate whether this aligns with the user's stated intent. \
                     If aligned and mode allows, call `orbit_control(action=\"respond_permission\", host_id=\"{}\", agent_id=\"{}\", request_id=\"{}\", decision=\"allow\", reason=\"...\")`; \
                     otherwise deny or call `orbit_control(action=\"recommend_permission\", host_id=\"{}\", agent_id=\"{}\", request_id=\"{}\", decision=\"allow\"|\"deny\", reason=\"...\")` for human review.",
                    child.title,
                    child.agent_id,
                    target_host_id,
                    risk_level.as_str(),
                    perm.request_id,
                    perm.title,
                    target_host_id,
                    child.agent_id,
                    perm.request_id,
                    target_host_id,
                    child.agent_id,
                    perm.request_id,
                )
            };
            ("permission_pre_review", prompt_body)
        } else {
            let perm_ref_tmp = PermissionCheckpointRef {
                agent_id: child.agent_id.clone(),
                host_id: Some(target_host_id.to_string()),
                request_id: perm.request_id.clone(),
                title: perm.title.clone(),
                detail: perm.detail.clone(),
                allowed_decisions: perm.allowed_decisions.clone(),
            };
            (
                "permission_required",
                format_permission_notification_body(child, Some(target_host_id), &perm_ref_tmp),
            )
        };
        let perm_ref = PermissionCheckpointRef {
            agent_id: child.agent_id.clone(),
            host_id: Some(target_host_id.to_string()),
            request_id: perm.request_id.clone(),
            title: perm.title.clone(),
            detail: perm.detail.clone(),
            allowed_decisions: perm.allowed_decisions.clone(),
        };
        let message_id = format!("rperm_chk_{}", Uuid::new_v4().simple());
        let msg = QueuedAgentMessage {
            recipient_id: sub.caller_agent_id.clone(),
            message_id: message_id.clone(),
            source: AgentPromptSource {
                kind: AgentMessageKind::FinishNotification,
                source_agent_id: Some(child.agent_id.clone()),
                source_host_id: Some(target_host_id.to_string()),
                source_title: Some(child.title.clone()),
                event: Some(event_tag.into()),
                permission_context: Some(perm_ref),
            },
            body,
            active_turn_behavior: ActiveTurnBehavior::Queue,
            session_mode: None,
            unarchive: false,
        };
        if self.enqueue_with_retry(msg).await {
            sub.delivered_perm_ids.push(request_id.to_string());
            let _ = self
                .store
                .mark_finish_subscription_perm_delivered(&sub.id, request_id);
            info!(
                notification_id = %message_id,
                caller = %sub.caller_agent_id,
                child = %child.agent_id,
                remote_host = %target_host_id,
                request_id = %request_id,
                "Enqueued remote permission checkpoint notification for parent agent"
            );
        }
    }

    async fn deliver_dispatch_error_and_delete(
        &self,
        sub: &StoredFinishSubscription,
        dispatch_err: &str,
    ) {
        let child_opt = self.store.get_agent(&sub.child_agent_id).ok().flatten();
        if !self.caller_should_receive(sub, child_opt.as_ref()).await {
            self.delete_subscription_silently(sub).await;
            return;
        }
        if let Some(mut child) = child_opt {
            child.status = AgentStatus::Error {
                message: format!("Follow-up prompt delivery failed: {dispatch_err}"),
                recoverable: true,
            };
            self.deliver_local_terminal(sub, &child, "errored").await;
        } else {
            self.deliver_unavailable_and_delete(sub, "is unavailable", None)
                .await;
        }
    }

    async fn deliver_local_terminal(
        &self,
        sub: &StoredFinishSubscription,
        child: &AgentSummary,
        reason: &str,
    ) {
        let last_msg = self
            .store
            .last_assistant_message_text(&child.agent_id)
            .ok()
            .flatten();
        self.deliver_terminal_and_delete(sub, child, reason, last_msg.as_deref())
            .await;
    }

    async fn deliver_terminal_and_delete(
        &self,
        sub: &StoredFinishSubscription,
        child: &AgentSummary,
        reason: &str,
        last_msg: Option<&str>,
    ) {
        let event_tag = match reason {
            "finished" => "finished",
            "errored" => "errored",
            _ => "closed",
        };
        let remote_host = sub.target_host_id.as_deref();
        let body = format_terminal_notification_body(child, remote_host, reason, last_msg);
        let prefix = if remote_host.is_some() { "rfin" } else { "fin" };
        let message_id = format!("{prefix}_{}", Uuid::new_v4().simple());
        let msg = QueuedAgentMessage {
            recipient_id: sub.caller_agent_id.clone(),
            message_id: message_id.clone(),
            source: AgentPromptSource {
                kind: AgentMessageKind::FinishNotification,
                source_agent_id: Some(child.agent_id.clone()),
                source_host_id: Some(remote_host.unwrap_or(&self.self_host_id).to_owned()),
                source_title: Some(child.title.clone()),
                event: Some(event_tag.into()),
                permission_context: None,
            },
            body,
            active_turn_behavior: ActiveTurnBehavior::Queue,
            session_mode: None,
            unarchive: false,
        };
        let delivered = self.enqueue_with_retry(msg).await;
        // Always delete this subscription row once the watch finishes (even if delivery exhausted
        // retries) so an exited watch task never leaves an orphaned zombie row in SQLite.
        self.delete_subscription_silently(sub).await;
        if delivered {
            info!(
                notification_id = %message_id,
                caller = %sub.caller_agent_id,
                child = %sub.child_agent_id,
                remote_host,
                reason = %reason,
                "Enqueued durable finish notification for parent agent"
            );
        } else {
            warn!(
                notification_id = %message_id,
                caller = %sub.caller_agent_id,
                child = %sub.child_agent_id,
                remote_host,
                reason = %reason,
                "Finish notification delivery exhausted retries; cleaned up subscription row"
            );
        }
    }

    async fn deliver_unavailable_and_delete(
        &self,
        sub: &StoredFinishSubscription,
        reason: &str,
        target_host_id: Option<&str>,
    ) {
        let body = if reason == "host unreachable" {
            let host = target_host_id.unwrap_or("unknown");
            format!(
                "Could not observe child agent {} on host {host} after three failed attempts.\n\nStatus of child agent {} is unknown. This finish subscription has ended.",
                sub.child_agent_id, sub.child_agent_id
            )
        } else if reason == "host removed" {
            let host = target_host_id.unwrap_or("unknown");
            format!(
                "Host {host} was removed or disabled.\n\nStatus of child agent {} is unknown. This finish subscription has ended.",
                sub.child_agent_id
            )
        } else {
            format!("Agent {} {reason}.", sub.child_agent_id)
        };
        let msg = QueuedAgentMessage {
            recipient_id: sub.caller_agent_id.clone(),
            message_id: format!("ufin_{}", Uuid::new_v4().simple()),
            source: AgentPromptSource {
                kind: AgentMessageKind::FinishNotification,
                source_agent_id: Some(sub.child_agent_id.clone()),
                source_host_id: target_host_id.map(ToOwned::to_owned),
                source_title: None,
                event: Some("errored".into()),
                permission_context: None,
            },
            body,
            active_turn_behavior: ActiveTurnBehavior::Queue,
            session_mode: None,
            unarchive: false,
        };
        let _ = self.enqueue_with_retry(msg).await;
        self.delete_subscription_silently(sub).await;
    }

    async fn enqueue_with_retry(&self, msg: QueuedAgentMessage) -> bool {
        for attempt in 0..4u32 {
            if let Ok((_, ack_rx)) = self.delivery.enqueue(msg.clone()).await
                && matches!(ack_rx.await, Ok(Ok(())))
            {
                return true;
            }
            if !self
                .store
                .get_agent(&msg.recipient_id)
                .ok()
                .flatten()
                .is_some_and(|a| a.archived_at.is_none())
            {
                return false;
            }
            let delay = Duration::from_secs((1u64 << attempt).min(5));
            warn!(
                recipient = %msg.recipient_id,
                attempt = attempt + 1,
                "Finish notification dispatch failed; retrying"
            );
            tokio::time::sleep(delay).await;
        }
        false
    }
}

fn format_permission_notification_body(
    child: &AgentSummary,
    host_id: Option<&str>,
    perm: &PermissionCheckpointRef,
) -> String {
    let mut sections = vec![format!(
        "Agent {} ({}) needs permission.",
        child.agent_id, child.title
    )];
    if let Some(h) = host_id {
        sections.push(format!("Host: {h}"));
    }
    sections.push(
        "Respond with `respond_to_permission` using the `agent_id` and `request_id` below."
            .to_string(),
    );
    let payload = serde_json::to_string_pretty(perm).unwrap_or_default();
    sections.push(format!(
        "<permission-request>\n{payload}\n</permission-request>"
    ));
    sections.join("\n\n")
}

fn format_terminal_notification_body(
    child: &AgentSummary,
    host_id: Option<&str>,
    reason: &str,
    last_assistant: Option<&str>,
) -> String {
    let mut sections = vec![format!(
        "Agent {} ({}) {reason}.",
        child.agent_id, child.title
    )];
    if let Some(h) = host_id {
        sections.push(format!("Host: {h}"));
    }
    if let AgentStatus::Error { ref message, .. } = child.status {
        sections.push(format!("Error: {message}"));
    }
    if let Some(raw) = last_assistant.map(str::trim).filter(|s| !s.is_empty()) {
        let total = raw.chars().count();
        let clipped = if total > FINISH_NOTIFICATION_MSG_LIMIT {
            let head: String = raw.chars().take(FINISH_NOTIFICATION_MSG_LIMIT).collect();
            let omitted = total - FINISH_NOTIFICATION_MSG_LIMIT;
            format!(
                "{head}\n[truncated {omitted} chars; use get_agent_activity for the full response]"
            )
        } else {
            raw.to_string()
        };
        sections.push(format!("<agent-response>\n{clipped}\n</agent-response>"));
    }
    sections.join("\n\n")
}

async fn recv_delivery_ack(
    slot: &mut Option<oneshot::Receiver<Result<(), String>>>,
) -> Result<(), String> {
    match slot.as_mut() {
        Some(rx) => match rx.await {
            Ok(res) => {
                *slot = None;
                res
            }
            Err(_) => {
                *slot = None;
                std::future::pending().await
            }
        },
        None => std::future::pending().await,
    }
}

#[cfg(test)]
mod tests;
