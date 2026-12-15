//! Durable Finish & Permission-Checkpoint Subscriptions (`FinishSubscriptionManager`).
//!
//! Persists every `(caller_agent_id, child_agent_id, target_host_id)` watch in SQLite BEFORE
//! acknowledging `create_agent` / `send_agent_prompt`. Survives daemon restarts, emits actionable
//! permission checkpoints without ending the watch, retries notification delivery with exponential
//! backoff until acknowledged, and supports cross-host observation over `ConnectedHostsManager`.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use chrono::Utc;
use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentMessageKind, AgentStatus, AgentSummary,
    PermissionCheckpointRef, TimelineEvent, TimelinePayload, WireMessage,
};
use orbit_store::{OrbitStore, StoredFinishSubscription};
use tokio::sync::{Mutex, broadcast, oneshot};
use tokio::task::AbortHandle;
use tracing::{info, warn};
use uuid::Uuid;

use crate::connected_hosts::{ConnectedHostsManager, RemoteHostEvent};
use crate::manager::{AgentOrchestrator, DaemonBroadcast};
use crate::messaging::{AgentMessageDelivery, AgentPromptSource, QueuedAgentMessage};

const FINISH_NOTIFICATION_MSG_LIMIT: usize = 4000;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct WatchKey {
    caller_agent_id: String,
    child_agent_id: String,
    target_host_id: Option<String>,
}

pub struct FinishSubscriptionManager {
    self_host_id: String,
    store: Arc<OrbitStore>,
    orchestrator: Arc<AgentOrchestrator>,
    delivery: Arc<AgentMessageDelivery>,
    connected_hosts: Arc<ConnectedHostsManager>,
    active_watches: Mutex<HashMap<WatchKey, (String, AbortHandle)>>,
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
        })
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
        for mut row in rows {
            let normalized_host = row
                .target_host_id
                .as_deref()
                .map(str::trim)
                .filter(|h| !h.is_empty() && *h != self.self_host_id)
                .map(ToOwned::to_owned);
            if normalized_host.is_none() && row.caller_agent_id == row.child_agent_id {
                let _ = self.store.delete_finish_subscription(&row.id);
                cleaned_callers.insert(row.caller_agent_id);
                continue;
            }
            row.target_host_id = normalized_host;
            let key = WatchKey {
                caller_agent_id: row.caller_agent_id.clone(),
                child_agent_id: row.child_agent_id.clone(),
                target_host_id: row.target_host_id.clone(),
            };
            grouped.entry(key).or_default().push(row);
        }
        for (_, mut group) in grouped {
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
                if had_extras {
                    let _ = self.store.upsert_finish_subscription(&primary);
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
        let normalized_host = target_host_id
            .map(|h| h.trim().to_string())
            .filter(|h| !h.is_empty() && h != &self.self_host_id);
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
            .map(|(cid, host)| {
                let norm_host = host
                    .as_deref()
                    .map(str::trim)
                    .filter(|h| !h.is_empty() && *h != self.self_host_id)
                    .map(ToOwned::to_owned);
                (cid.clone(), norm_host)
            })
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
            let mut active = this.active_watches.lock().await;
            if active
                .get(&key_bg)
                .is_some_and(|(cur_id, _)| cur_id == &sub_id_bg)
            {
                active.remove(&key_bg);
            }
        });
        if let Some((_, prev_abort)) = guard.insert(key, (sub_id, handle.abort_handle())) {
            prev_abort.abort();
        }
    }

    fn local_tail_events(&self, agent_id: &str) -> Vec<TimelineEvent> {
        self.store
            .fetch_timeline_tail_budgeted(agent_id, 200, usize::MAX)
            .map(|(events, _)| events)
            .unwrap_or_default()
    }

    async fn fetch_remote_tail_events(
        &self,
        mesh_id: &str,
        target_host_id: &str,
        child_agent_id: &str,
    ) -> Option<Vec<TimelineEvent>> {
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
            Ok(WireMessage::TimelineCatchup { events, .. }) => Some(events),
            _ => None,
        }
    }

    async fn delete_subscription_silently(&self, sub: &StoredFinishSubscription) {
        let _ = self.store.delete_finish_subscription(&sub.id);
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
        let events = self.local_tail_events(&ag.agent_id);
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
        let events = self.local_tail_events(&ag.agent_id);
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
        let events = self.local_tail_events(&ag.agent_id);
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

    async fn run_local_watch(
        &self,
        mut sub: StoredFinishSubscription,
        is_recovery: bool,
        mut delivery_ack: Option<oneshot::Receiver<Result<(), String>>>,
    ) {
        let mut rx = self.orchestrator.broadcast_tx.subscribe();
        let mut saw_running_or_perm = false;

        // Inspect immediate persisted snapshot first (handles startup recovery or ultra-fast child completion).
        // NOTE: Never treat `Initializing` -> init-`Idle` (before `SendPrompt` begins) as finished,
        // and when anchored to `min_settled_seq = Some(base)` (follow-up prompts such as
        // `send_agent_prompt` / `message_peer`), never settle on stale pre-existing `Idle` / `Error` /
        // `Closed` / archived states from the previous turn!
        if let Ok(Some(cur)) = self.store.get_agent(&sub.child_agent_id) {
            if !self.caller_should_receive(&sub, Some(&cur)).await {
                self.delete_subscription_silently(&sub).await;
                return;
            }
            if self
                .should_settle_local_archived(&sub, &cur, saw_running_or_perm)
                .await
            {
                self.deliver_terminal_and_delete(&sub, &cur, Some("was closed"))
                    .await;
                return;
            }
            match &cur.status {
                AgentStatus::Initializing => {}
                AgentStatus::Running { .. }
                | AgentStatus::AutonomousWakeup { .. }
                | AgentStatus::Waiting { .. } => {
                    if sub.min_settled_seq.is_none()
                        || !self.delivery.has_pending(&cur.agent_id).await
                    {
                        saw_running_or_perm = true;
                    }
                }
                AgentStatus::AwaitingPermission { request_id, .. } => {
                    if sub.min_settled_seq.is_none()
                        || !self.delivery.has_pending(&cur.agent_id).await
                    {
                        saw_running_or_perm = true;
                    }
                    self.maybe_deliver_local_permission_checkpoint(&mut sub, &cur, request_id)
                        .await;
                }
                AgentStatus::Idle => {
                    if self
                        .child_has_pending_async_work(&sub.caller_agent_id, &cur)
                        .await
                    {
                        if sub.min_settled_seq.is_none()
                            || !self.delivery.has_pending(&cur.agent_id).await
                        {
                            saw_running_or_perm = true;
                        }
                    } else if self
                        .should_settle_local_idle(&sub, &cur, saw_running_or_perm, is_recovery)
                        .await
                    {
                        self.deliver_terminal_and_delete(&sub, &cur, Some("finished"))
                            .await;
                        return;
                    } else if is_recovery
                        && let Some(base) = sub.min_settled_seq
                        && !self.delivery.has_pending(&cur.agent_id).await
                        && !timeline_has_prompt_after(&self.local_tail_events(&cur.agent_id), base)
                    {
                        // Daemon restarted after an unclean crash before the queued follow-up
                        // prompt was ever dispatched; drop the stale watch cleanly without
                        // emitting a fabricated notification.
                        self.delete_subscription_silently(&sub).await;
                        return;
                    }
                }
                AgentStatus::Error { .. } | AgentStatus::Closed => {
                    if self
                        .should_settle_local_terminal(&sub, &cur, saw_running_or_perm)
                        .await
                    {
                        self.deliver_terminal_and_delete(&sub, &cur, None).await;
                        return;
                    } else if is_recovery
                        && let Some(base) = sub.min_settled_seq
                        && !self.delivery.has_pending(&cur.agent_id).await
                        && !timeline_has_prompt_after(&self.local_tail_events(&cur.agent_id), base)
                    {
                        self.delete_subscription_silently(&sub).await;
                        return;
                    }
                }
            }
        }

        // Wait on live daemon broadcast stream (and optional follow-up delivery acknowledgment).
        loop {
            tokio::select! {
                ack_res = recv_delivery_ack(&mut delivery_ack) => {
                    if let Err(dispatch_err) = ack_res {
                        self.deliver_dispatch_error_and_delete(&sub, &dispatch_err).await;
                        return;
                    }
                }
                recv_res = tokio::time::timeout(Duration::from_secs(30), rx.recv()) => {
                    match recv_res {
                        Ok(Ok(DaemonBroadcast::AgentUpdated(ag))) if ag.agent_id == sub.child_agent_id => {
                            if !self.caller_should_receive(&sub, Some(&ag)).await {
                                self.delete_subscription_silently(&sub).await;
                                return;
                            }
                            if self
                                .should_settle_local_archived(&sub, &ag, saw_running_or_perm)
                                .await
                            {
                                self.deliver_terminal_and_delete(&sub, &ag, Some("was closed"))
                                    .await;
                                return;
                            }
                            match &ag.status {
                                AgentStatus::Initializing => {}
                                AgentStatus::Running { .. }
                                | AgentStatus::AutonomousWakeup { .. }
                                | AgentStatus::Waiting { .. } => {
                                    if sub.min_settled_seq.is_none()
                                        || !self.delivery.has_pending(&ag.agent_id).await
                                    {
                                        saw_running_or_perm = true;
                                    }
                                }
                                AgentStatus::AwaitingPermission { request_id, .. } => {
                                    if sub.min_settled_seq.is_none()
                                        || !self.delivery.has_pending(&ag.agent_id).await
                                    {
                                        saw_running_or_perm = true;
                                    }
                                    self.maybe_deliver_local_permission_checkpoint(
                                        &mut sub, &ag, request_id,
                                    )
                                    .await;
                                }
                                AgentStatus::Idle => {
                                    if self
                                        .child_has_pending_async_work(&sub.caller_agent_id, &ag)
                                        .await
                                    {
                                        if sub.min_settled_seq.is_none()
                                            || !self.delivery.has_pending(&ag.agent_id).await
                                        {
                                            saw_running_or_perm = true;
                                        }
                                    } else if self
                                        .should_settle_local_idle(
                                            &sub,
                                            &ag,
                                            saw_running_or_perm,
                                            is_recovery,
                                        )
                                        .await
                                    {
                                        self.deliver_terminal_and_delete(&sub, &ag, Some("finished"))
                                            .await;
                                        return;
                                    }
                                }
                                AgentStatus::Error { .. } => {
                                    if self
                                        .should_settle_local_terminal(&sub, &ag, saw_running_or_perm)
                                        .await
                                    {
                                        self.deliver_terminal_and_delete(&sub, &ag, Some("errored"))
                                            .await;
                                        return;
                                    }
                                }
                                AgentStatus::Closed => {
                                    if self
                                        .should_settle_local_terminal(&sub, &ag, saw_running_or_perm)
                                        .await
                                    {
                                        self.deliver_terminal_and_delete(&sub, &ag, Some("was closed"))
                                            .await;
                                        return;
                                    }
                                }
                            }
                        }
                        Ok(Ok(DaemonBroadcast::AgentDeleted(deleted_id)))
                            if deleted_id == sub.child_agent_id =>
                        {
                            self.deliver_unavailable_and_delete(&sub, "is unavailable", None)
                                .await;
                            return;
                        }
                        Ok(Err(broadcast::error::RecvError::Lagged(_))) | Err(_) => {
                            // Periodic resync from SQLite in case a broadcast lagged
                            match self.store.get_agent(&sub.child_agent_id) {
                                Ok(Some(ag)) => {
                                    if !self.caller_should_receive(&sub, Some(&ag)).await {
                                        self.delete_subscription_silently(&sub).await;
                                        return;
                                    }
                                    if self
                                        .should_settle_local_archived(&sub, &ag, saw_running_or_perm)
                                        .await
                                    {
                                        self.deliver_terminal_and_delete(&sub, &ag, Some("was closed"))
                                            .await;
                                        return;
                                    }
                                    match &ag.status {
                                        AgentStatus::Running { .. }
                                        | AgentStatus::AutonomousWakeup { .. }
                                        | AgentStatus::Waiting { .. }
                                        | AgentStatus::AwaitingPermission { .. } => {
                                            if sub.min_settled_seq.is_none()
                                                || !self.delivery.has_pending(&ag.agent_id).await
                                            {
                                                saw_running_or_perm = true;
                                            }
                                        }
                                        AgentStatus::Idle => {
                                            if self
                                                .child_has_pending_async_work(&sub.caller_agent_id, &ag)
                                                .await
                                            {
                                                if sub.min_settled_seq.is_none()
                                                    || !self.delivery.has_pending(&ag.agent_id).await
                                                {
                                                    saw_running_or_perm = true;
                                                }
                                            } else if self
                                                .should_settle_local_idle(
                                                    &sub,
                                                    &ag,
                                                    saw_running_or_perm,
                                                    is_recovery,
                                                )
                                                .await
                                            {
                                                self.deliver_terminal_and_delete(
                                                    &sub,
                                                    &ag,
                                                    Some("finished"),
                                                )
                                                .await;
                                                return;
                                            }
                                        }
                                        AgentStatus::Error { .. } => {
                                            if self
                                                .should_settle_local_terminal(
                                                    &sub,
                                                    &ag,
                                                    saw_running_or_perm,
                                                )
                                                .await
                                            {
                                                self.deliver_terminal_and_delete(
                                                    &sub,
                                                    &ag,
                                                    Some("errored"),
                                                )
                                                .await;
                                                return;
                                            }
                                        }
                                        AgentStatus::Closed => {
                                            if self
                                                .should_settle_local_terminal(
                                                    &sub,
                                                    &ag,
                                                    saw_running_or_perm,
                                                )
                                                .await
                                            {
                                                self.deliver_terminal_and_delete(
                                                    &sub,
                                                    &ag,
                                                    Some("was closed"),
                                                )
                                                .await;
                                                return;
                                            }
                                        }
                                        AgentStatus::Initializing => {}
                                    }
                                }
                                Ok(None) => {
                                    self.deliver_unavailable_and_delete(&sub, "is unavailable", None)
                                        .await;
                                    return;
                                }
                                Err(_) => {}
                            }
                        }
                        Ok(Ok(_)) => {}
                        Ok(Err(broadcast::error::RecvError::Closed)) => return,
                    }
                }
            }
        }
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
                let _ = self.store.delete_finish_subscription(&sub.id);
                self.orchestrator
                    .notify_ancestors_async_dependency_settled(&sub.caller_agent_id)
                    .await;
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
                        if !self.caller_should_receive(&sub, Some(&child)).await {
                            let _ = self.store.delete_finish_subscription(&sub.id);
                            self.orchestrator
                                .notify_ancestors_async_dependency_settled(&sub.caller_agent_id)
                                .await;
                            return;
                        }
                        if child.archived_at.is_some() {
                            let archived_ready = match sub.min_settled_seq {
                                None => true,
                                Some(_) if saw_running => true,
                                Some(base) => self
                                    .fetch_remote_tail_events(
                                        &mesh_id,
                                        target_host_id,
                                        &child.agent_id,
                                    )
                                    .await
                                    .is_some_and(|evs| timeline_has_prompt_after(&evs, base)),
                            };
                            if archived_ready {
                                self.deliver_remote_terminal(
                                    &sub,
                                    &child,
                                    &mesh_id,
                                    target_host_id,
                                    "was closed",
                                )
                                .await;
                                return;
                            }
                        } else {
                            match &child.status {
                                AgentStatus::Initializing => {}
                                AgentStatus::Running { .. }
                                | AgentStatus::AutonomousWakeup { .. }
                                | AgentStatus::Waiting { .. } => {
                                    saw_running = true;
                                }
                                AgentStatus::AwaitingPermission { request_id, .. } => {
                                    saw_running = true;
                                    self.maybe_deliver_remote_permission_checkpoint(
                                        &mut sub,
                                        &child,
                                        &mesh_id,
                                        target_host_id,
                                        request_id,
                                    )
                                    .await;
                                }
                                AgentStatus::Idle => {
                                    if child.has_pending_async_work {
                                        saw_running = true;
                                    } else {
                                        let settled = if sub.min_settled_seq.is_some() {
                                            self.fetch_remote_tail_events(
                                                &mesh_id,
                                                target_host_id,
                                                &child.agent_id,
                                            )
                                            .await
                                            .is_some_and(|events| {
                                                timeline_ready_for_idle_settlement(
                                                    &events,
                                                    sub.min_settled_seq,
                                                    saw_running,
                                                    false,
                                                    child.latest_seq,
                                                )
                                            })
                                        } else if saw_running {
                                            true
                                        } else if is_recovery || sub.require_parent_owner {
                                            self.fetch_remote_tail_events(
                                                &mesh_id,
                                                target_host_id,
                                                &child.agent_id,
                                            )
                                            .await
                                            .is_some_and(|events| {
                                                !idle_snapshot_superseded(&events, child.latest_seq)
                                                    && timeline_has_completed_latest_turn(&events)
                                            })
                                        } else {
                                            false
                                        };
                                        if settled {
                                            self.deliver_remote_terminal(
                                                &sub,
                                                &child,
                                                &mesh_id,
                                                target_host_id,
                                                "finished",
                                            )
                                            .await;
                                            return;
                                        }
                                    }
                                }
                                AgentStatus::Error { .. } => {
                                    let settled =
                                        if sub.min_settled_seq.is_none() {
                                            true
                                        } else {
                                            self.fetch_remote_tail_events(
                                                &mesh_id,
                                                target_host_id,
                                                &child.agent_id,
                                            )
                                            .await
                                            .is_some_and(|events| {
                                                timeline_ready_for_terminal_settlement(
                                                    &events,
                                                    sub.min_settled_seq,
                                                    saw_running,
                                                    child.latest_seq,
                                                    false,
                                                )
                                            })
                                        };
                                    if settled {
                                        self.deliver_remote_terminal(
                                            &sub,
                                            &child,
                                            &mesh_id,
                                            target_host_id,
                                            "errored",
                                        )
                                        .await;
                                        return;
                                    }
                                }
                                AgentStatus::Closed => {
                                    let settled =
                                        if sub.min_settled_seq.is_none() {
                                            true
                                        } else {
                                            self.fetch_remote_tail_events(
                                                &mesh_id,
                                                target_host_id,
                                                &child.agent_id,
                                            )
                                            .await
                                            .is_some_and(|events| {
                                                timeline_ready_for_terminal_settlement(
                                                    &events,
                                                    sub.min_settled_seq,
                                                    saw_running,
                                                    child.latest_seq,
                                                    true,
                                                )
                                            })
                                        };
                                    if settled {
                                        self.deliver_remote_terminal(
                                            &sub,
                                            &child,
                                            &mesh_id,
                                            target_host_id,
                                            "was closed",
                                        )
                                        .await;
                                        return;
                                    }
                                }
                            }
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
            self.deliver_terminal_and_delete(sub, &child, Some("errored"))
                .await;
        } else {
            self.deliver_unavailable_and_delete(sub, "is unavailable", None)
                .await;
        }
    }

    async fn deliver_terminal_and_delete(
        &self,
        sub: &StoredFinishSubscription,
        child: &AgentSummary,
        reason_override: Option<&str>,
    ) {
        let reason = reason_override.unwrap_or(match child.status {
            AgentStatus::Error { .. } => "errored",
            AgentStatus::Closed => "was closed",
            _ => "finished",
        });
        let event_tag = match reason {
            "finished" => "finished",
            "errored" => "errored",
            _ => "closed",
        };
        let last_msg = self
            .store
            .last_assistant_message_text(&child.agent_id)
            .ok()
            .flatten();
        let body = format_terminal_notification_body(child, None, reason, last_msg.as_deref());
        let message_id = format!("fin_{}", Uuid::new_v4().simple());
        let msg = QueuedAgentMessage {
            recipient_id: sub.caller_agent_id.clone(),
            message_id: message_id.clone(),
            source: AgentPromptSource {
                kind: AgentMessageKind::FinishNotification,
                source_agent_id: Some(child.agent_id.clone()),
                source_host_id: Some(self.self_host_id.clone()),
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
        let _ = self.store.delete_finish_subscription(&sub.id);
        self.orchestrator
            .notify_ancestors_async_dependency_settled(&sub.caller_agent_id)
            .await;
        if delivered {
            info!(
                notification_id = %message_id,
                caller = %sub.caller_agent_id,
                child = %sub.child_agent_id,
                reason = %reason,
                "Enqueued durable finish notification for parent agent"
            );
        } else {
            warn!(
                notification_id = %message_id,
                caller = %sub.caller_agent_id,
                child = %sub.child_agent_id,
                reason = %reason,
                "Finish notification delivery exhausted retries; cleaned up subscription row"
            );
        }
    }

    async fn deliver_remote_terminal(
        &self,
        sub: &StoredFinishSubscription,
        child: &AgentSummary,
        mesh_id: &str,
        target_host_id: &str,
        reason: &str,
    ) {
        // Fetch remote child's last assistant message cleanly over Fleet Mesh
        let req_id = Uuid::new_v4();
        let last_msg = match self
            .connected_hosts
            .send_rpc_in_mesh(
                mesh_id,
                target_host_id,
                req_id,
                WireMessage::SubscribeTimeline {
                    request_id: req_id,
                    agent_id: child.agent_id.clone(),
                    since_seq: 0,
                    tail_limit: Some(200),
                },
                Duration::from_secs(10),
            )
            .await
        {
            Ok(WireMessage::TimelineCatchup { events, .. }) => {
                events.into_iter().rev().find_map(|ev| match ev.payload {
                    orbit_protocol::TimelinePayload::AssistantMessage { text, .. } => Some(text),
                    _ => None,
                })
            }
            _ => None,
        };
        let event_tag = match reason {
            "finished" => "finished",
            "errored" => "errored",
            _ => "closed",
        };
        let body = format_terminal_notification_body(
            child,
            Some(target_host_id),
            reason,
            last_msg.as_deref(),
        );
        let message_id = format!("rfin_{}", Uuid::new_v4().simple());
        let msg = QueuedAgentMessage {
            recipient_id: sub.caller_agent_id.clone(),
            message_id: message_id.clone(),
            source: AgentPromptSource {
                kind: AgentMessageKind::FinishNotification,
                source_agent_id: Some(child.agent_id.clone()),
                source_host_id: Some(target_host_id.to_string()),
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
        let _ = self.store.delete_finish_subscription(&sub.id);
        self.orchestrator
            .notify_ancestors_async_dependency_settled(&sub.caller_agent_id)
            .await;
        if delivered {
            info!(
                notification_id = %message_id,
                caller = %sub.caller_agent_id,
                child = %sub.child_agent_id,
                remote_host = %target_host_id,
                reason = %reason,
                "Enqueued remote finish notification for parent agent"
            );
        } else {
            warn!(
                notification_id = %message_id,
                caller = %sub.caller_agent_id,
                child = %sub.child_agent_id,
                remote_host = %target_host_id,
                reason = %reason,
                "Remote finish notification delivery exhausted retries; cleaned up subscription row"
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
        let _ = self.store.delete_finish_subscription(&sub.id);
        self.orchestrator
            .notify_ancestors_async_dependency_settled(&sub.caller_agent_id)
            .await;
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

fn latest_status(events: &[TimelineEvent]) -> Option<(u64, &AgentStatus)> {
    events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::StatusChanged { status } => Some((e.seq, status)),
        _ => None,
    })
}

// The summary and the timeline are separate reads. A final assistant message may
// belong to a turn that started and failed after we observed startup Idle.
fn idle_snapshot_superseded(events: &[TimelineEvent], snapshot_latest_seq: u64) -> bool {
    latest_status(events).is_some_and(|(seq, status)| {
        seq > snapshot_latest_seq && !matches!(status, AgentStatus::Idle)
    })
}

fn timeline_has_completed_latest_turn(events: &[TimelineEvent]) -> bool {
    let last_prompt_seq = events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::UserPrompt { .. } | TimelinePayload::AgentMessage { .. } => Some(e.seq),
        _ => None,
    });
    let last_reply_seq = events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::AssistantMessage {
            streaming: false, ..
        } => Some(e.seq),
        _ => None,
    });
    match (last_prompt_seq, last_reply_seq) {
        (Some(p), Some(r)) => r > p,
        (None, Some(_)) => true,
        _ => false,
    }
}

pub(crate) fn timeline_has_prompt_after(events: &[TimelineEvent], base: u64) -> bool {
    events.iter().rev().any(|e| {
        e.seq > base
            && matches!(
                e.payload,
                TimelinePayload::UserPrompt { .. } | TimelinePayload::AgentMessage { .. }
            )
    })
}

/// Shared settlement predicate for `AgentStatus::Idle` across `FinishSubscriptionManager` and
/// `wait_barrier`. When `min_settled_seq` is `Some(base)` (follow-up prompt on an existing agent),
/// returns `true` only once the new prompt (`seq > base`) is no longer `Queued` and either has a
/// completed reply (`last_reply_seq > base && > last_prompt_seq`) or was observed actively running.
pub(crate) fn timeline_ready_for_idle_settlement(
    events: &[TimelineEvent],
    min_settled_seq: Option<u64>,
    saw_active: bool,
    allow_unbaselined_completed: bool,
    snapshot_latest_seq: u64,
) -> bool {
    if idle_snapshot_superseded(events, snapshot_latest_seq) {
        return false;
    }
    let latest_prompt = events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::UserPrompt { .. } => Some((e.seq, false)),
        TimelinePayload::AgentMessage {
            delivery_status, ..
        } => Some((
            e.seq,
            matches!(delivery_status, Some(AgentMessageDeliveryStatus::Queued)),
        )),
        _ => None,
    });
    if matches!(latest_prompt, Some((_, true))) {
        return false;
    }
    let last_prompt_seq = latest_prompt.map(|(s, _)| s);
    let last_reply_seq = events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::AssistantMessage {
            streaming: false, ..
        } => Some(e.seq),
        _ => None,
    });
    if let Some(base) = min_settled_seq {
        let completed =
            last_reply_seq.is_some_and(|r| r > base && last_prompt_seq.is_none_or(|p| r > p));
        let active = saw_active && last_prompt_seq.is_some_and(|p| p > base);
        completed || active
    } else {
        saw_active || (allow_unbaselined_completed && timeline_has_completed_latest_turn(events))
    }
}

/// Shared settlement predicate for `AgentStatus::Error` and `AgentStatus::Closed` across
/// `FinishSubscriptionManager` and `wait_barrier`.
///
/// When `min_settled_seq` is `Some(base)`, stale pre-existing `Error` / `Closed` statuses at
/// `<= base` from the previous turn (and torn two-RPC snapshots where `events` already progressed
/// to a non-terminal `StatusChanged` past `snapshot_latest_seq`) are ignored until either:
/// - the latest `StatusChanged` is a brand-new `Error | Closed` at `seq > base` (and `> last_prompt_seq`), or
/// - `status_is_closed` (supporting status-only `kill_agent` closures) after the follow-up prompt
///   (`last_prompt_seq > base`) actually entered active execution.
pub(crate) fn timeline_ready_for_terminal_settlement(
    events: &[TimelineEvent],
    min_settled_seq: Option<u64>,
    saw_active: bool,
    snapshot_latest_seq: u64,
    status_is_closed: bool,
) -> bool {
    let Some(base) = min_settled_seq else {
        return true;
    };
    let latest_prompt = events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::UserPrompt { .. } => Some((e.seq, false)),
        TimelinePayload::AgentMessage {
            delivery_status, ..
        } => Some((
            e.seq,
            matches!(delivery_status, Some(AgentMessageDeliveryStatus::Queued)),
        )),
        _ => None,
    });
    let last_prompt_seq = latest_prompt.map(|(s, _)| s);
    let latest_prompt_queued = matches!(latest_prompt, Some((_, true)));
    let last_status_event = latest_status(events);
    // Torn-read guard: if the timeline already contains a newer non-terminal `StatusChanged`
    // beyond `snapshot_latest_seq`, the `Error`/`Closed` snapshot was already superseded.
    if let Some((status_seq, status)) = last_status_event
        && !matches!(status, AgentStatus::Error { .. } | AgentStatus::Closed)
        && status_seq > snapshot_latest_seq
    {
        return false;
    }
    if let Some((status_seq, status)) = last_status_event
        && matches!(status, AgentStatus::Error { .. } | AgentStatus::Closed)
        && status_seq > base
        && last_prompt_seq.is_none_or(|p| status_seq > p)
    {
        return true;
    }
    if status_is_closed
        && let Some(prompt_seq) = last_prompt_seq
        && prompt_seq > base
    {
        let last_active_status_seq = events.iter().rev().find_map(|e| match &e.payload {
            TimelinePayload::StatusChanged {
                status:
                    AgentStatus::Running { .. }
                    | AgentStatus::AutonomousWakeup { .. }
                    | AgentStatus::Waiting { .. }
                    | AgentStatus::AwaitingPermission { .. },
            } => Some(e.seq),
            _ => None,
        });
        let active_after_prompt = last_active_status_seq.is_some_and(|a| a > prompt_seq);
        if (saw_active && !latest_prompt_queued) || active_after_prompt {
            return true;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    use orbit_protocol::{
        AttentionState, OrchestrationConfig, ProviderKind, SessionMode, WorkspaceSetupStatus,
        WorkspaceSummary,
    };
    use tokio::sync::RwLock;

    use crate::keep_awake::KeepAwakeManager;
    use crate::workspace_runtime::WorkspaceScriptRegistry;

    async fn setup_test_finish_subs(
        tag: &str,
        fail_delivery: Arc<AtomicBool>,
    ) -> (
        PathBuf,
        Arc<OrbitStore>,
        Arc<AgentOrchestrator>,
        Arc<FinishSubscriptionManager>,
        Arc<Mutex<Vec<(String, String)>>>,
        Arc<AtomicUsize>,
    ) {
        let dir =
            std::env::temp_dir().join(format!("orbit_fs_unit_{tag}_{}", Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let store = Arc::new(OrbitStore::open(dir.join("orbit.db")).expect("open store"));
        let orch = AgentOrchestrator::new(
            dir.clone(),
            "host_local".into(),
            "tok_test".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            Arc::clone(&store),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(dir.clone()),
        )
        .await;
        orch.set_deferred_settlement_grace_for_tests(Some(Duration::from_millis(30)));

        let delivered = Arc::new(Mutex::new(Vec::<(String, String)>::new()));
        let delivered_cb = Arc::clone(&delivered);
        let dispatch_count = Arc::new(AtomicUsize::new(0));
        let dispatch_count_cb = Arc::clone(&dispatch_count);
        let delivery = AgentMessageDelivery::new(
            Duration::from_millis(10),
            Arc::new(move |batch| {
                let delivered_cb = Arc::clone(&delivered_cb);
                let dispatch_count_cb = Arc::clone(&dispatch_count_cb);
                let fail_delivery = Arc::clone(&fail_delivery);
                Box::pin(async move {
                    dispatch_count_cb.fetch_add(1, Ordering::SeqCst);
                    if fail_delivery.load(Ordering::SeqCst) {
                        anyhow::bail!("simulated delivery failure");
                    }
                    delivered_cb
                        .lock()
                        .await
                        .push((batch.recipient_id, batch.wire_prompt));
                    Ok(())
                })
            }),
        );
        let connected_hosts = ConnectedHostsManager::new("host_local".into(), Arc::clone(&store));
        let finish_subs = FinishSubscriptionManager::new(
            "host_local".into(),
            Arc::clone(&store),
            Arc::clone(&orch),
            delivery,
            connected_hosts,
        );
        (dir, store, orch, finish_subs, delivered, dispatch_count)
    }

    fn seed_ws_and_agent(
        store: &OrbitStore,
        ws_id: &str,
        cwd: &str,
        agent_id: &str,
        status: AgentStatus,
        parent_agent_id: Option<&str>,
    ) -> AgentSummary {
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: ws_id.into(),
                title: "FS Test WS".into(),
                cwd: cwd.into(),
                git_branch: Some("main".into()),
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: Some(cwd.into()),
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert ws");
        let mut labels = HashMap::new();
        labels.insert(
            "orbit.session_tier".into(),
            if parent_agent_id.is_some() {
                "subagent".into()
            } else {
                "conversation".into()
            },
        );
        let ag = AgentSummary {
            agent_id: agent_id.into(),
            workspace_id: ws_id.into(),
            cwd: cwd.into(),
            title: format!("Agent {agent_id}"),
            provider: ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            status,
            parent_agent_id: parent_agent_id.map(ToOwned::to_owned),
            parent_host_id: None,
            latest_seq: 1,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            last_activity_at: Some(now),
            last_human_prompt_at: Some(now),
            archived_at: None,
            background: false,
            auto_archive: false,
            labels,
            attention: AttentionState::None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: Some(agent_id.into()),
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            profile_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        };
        store.upsert_agent(&ag, None).expect("upsert agent");
        ag
    }

    fn seed_completed_turn(store: &OrbitStore, agent_id: &str, reply: &str) {
        store
            .append_timeline_event(
                agent_id,
                0,
                Some("t1"),
                TimelinePayload::UserPrompt {
                    text: "ping".into(),
                    message_id: format!("u_{agent_id}"),
                    badges: Vec::new(),
                },
            )
            .expect("append prompt");
        store
            .append_timeline_event(
                agent_id,
                0,
                Some("t1"),
                TimelinePayload::AssistantMessage {
                    item_id: format!("m_{agent_id}"),
                    text: reply.into(),
                    streaming: false,
                },
            )
            .expect("append reply");
    }

    #[tokio::test]
    async fn repeated_register_same_pair_replaces_row_and_settles_with_zero_orphans() {
        let fail = Arc::new(AtomicBool::new(false));
        let (dir, store, orch, finish_subs, delivered, _) =
            setup_test_finish_subs("repeat_reg", fail).await;
        let cwd = dir.to_string_lossy().to_string();

        seed_ws_and_agent(&store, "ws_1", &cwd, "ag_parent", AgentStatus::Idle, None);
        let child = seed_ws_and_agent(
            &store,
            "ws_1",
            &cwd,
            "ag_child",
            AgentStatus::Running {
                turn_id: "tc_1".into(),
            },
            Some("ag_parent"),
        );

        // Register 4 times for the same `(ag_parent, ag_child, None)` while child is Running.
        for _ in 0..4 {
            finish_subs
                .register("ag_parent".into(), "ag_child".into(), None, true)
                .await
                .expect("register");
        }
        assert_eq!(
            store.list_finish_subscriptions().expect("list").len(),
            1,
            "repeated register for the same pair must replace prior rows without leaking orphans"
        );

        // Finish child -> broadcast Idle.
        seed_completed_turn(&store, "ag_child", "CHILD_FINISHED_OK");
        let mut child_done = child.clone();
        child_done.status = AgentStatus::Idle;
        store.upsert_agent(&child_done, None).expect("update child");
        let _ = orch
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(child_done));

        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline {
            let parent_cleared = store
                .get_agent("ag_parent")
                .expect("get")
                .is_some_and(|p| !orch.cached_has_pending_async_work(&p));
            if store.list_finish_subscriptions().expect("list").is_empty()
                && !delivered.lock().await.is_empty()
                && parent_cleared
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(
            store.list_finish_subscriptions().expect("list").is_empty(),
            "settling the latest watch must leave zero rows in finish_subscriptions"
        );
        assert_eq!(
            delivered.lock().await.len(),
            1,
            "caller must receive exactly one finish notification"
        );
        let parent_now = store.get_agent("ag_parent").expect("get").expect("some");
        assert!(
            !orch.cached_has_pending_async_work(&parent_now),
            "parent pending async work cache must clear after subscription settles"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn mutual_peer_finish_subscriptions_settle_without_deadlock_on_recovery() {
        let fail = Arc::new(AtomicBool::new(false));
        let (dir, store, _orch, finish_subs, delivered, _) =
            setup_test_finish_subs("mutual_cycle", fail).await;
        let cwd = dir.to_string_lossy().to_string();

        // Both peers are Idle with completed turns AND mutually subscribed to each other (A <-> B).
        seed_ws_and_agent(&store, "ws_m", &cwd, "ag_a", AgentStatus::Idle, None);
        seed_ws_and_agent(&store, "ws_m", &cwd, "ag_b", AgentStatus::Idle, None);
        seed_completed_turn(&store, "ag_a", "A_DONE");
        seed_completed_turn(&store, "ag_b", "B_DONE");

        let now = Utc::now();
        store
            .upsert_finish_subscription(&StoredFinishSubscription {
                id: "fs_ab".into(),
                caller_agent_id: "ag_a".into(),
                child_agent_id: "ag_b".into(),
                target_host_id: None,
                require_parent_owner: false,
                delivered_perm_ids: Vec::new(),
                created_at: now,
                min_settled_seq: None,
            })
            .expect("fs_ab");
        store
            .upsert_finish_subscription(&StoredFinishSubscription {
                id: "fs_ba".into(),
                caller_agent_id: "ag_b".into(),
                child_agent_id: "ag_a".into(),
                target_host_id: None,
                require_parent_owner: false,
                delivered_perm_ids: Vec::new(),
                created_at: now,
                min_settled_seq: None,
            })
            .expect("fs_ba");

        finish_subs.start_recovery().await;

        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            if store.list_finish_subscriptions().expect("list").is_empty()
                && delivered.lock().await.len() >= 2
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(
            store.list_finish_subscriptions().expect("list").is_empty(),
            "mutual A <-> B finish subscriptions must settle cleanly without deadlocking"
        );
        assert_eq!(
            delivered.lock().await.len(),
            2,
            "both A and B must receive their pending completion notifications"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn register_rejects_self_subscription_and_recovery_purges_legacy_self_rows() {
        let fail = Arc::new(AtomicBool::new(false));
        let (dir, store, _orch, finish_subs, _, _) =
            setup_test_finish_subs("self_guard", fail).await;
        let cwd = dir.to_string_lossy().to_string();

        seed_ws_and_agent(&store, "ws_s", &cwd, "ag_self", AgentStatus::Idle, None);
        assert!(
            finish_subs
                .register("ag_self".into(), "ag_self".into(), None, false)
                .await
                .is_err(),
            "register must reject local self-subscription"
        );

        // Simulate a legacy pre-upgrade self-subscription persisted directly in SQLite.
        store
            .upsert_finish_subscription(&StoredFinishSubscription {
                id: "fs_legacy_self".into(),
                caller_agent_id: "ag_self".into(),
                child_agent_id: "ag_self".into(),
                target_host_id: None,
                require_parent_owner: false,
                delivered_perm_ids: Vec::new(),
                created_at: Utc::now(),
                min_settled_seq: None,
            })
            .expect("insert legacy self");
        finish_subs.start_recovery().await;
        assert!(
            store.list_finish_subscriptions().expect("list").is_empty(),
            "start_recovery must purge legacy self-subscription rows"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn failed_delivery_exhaustion_cleans_up_subscription_row_without_leaking() {
        let fail = Arc::new(AtomicBool::new(true));
        let (dir, store, orch, finish_subs, _, dispatch_count) =
            setup_test_finish_subs("fail_delivery", fail).await;
        let cwd = dir.to_string_lossy().to_string();

        seed_ws_and_agent(&store, "ws_f", &cwd, "ag_caller_f", AgentStatus::Idle, None);
        let child = seed_ws_and_agent(
            &store,
            "ws_f",
            &cwd,
            "ag_child_f",
            AgentStatus::Running {
                turn_id: "tf_1".into(),
            },
            Some("ag_caller_f"),
        );

        finish_subs
            .register("ag_caller_f".into(), "ag_child_f".into(), None, true)
            .await
            .expect("register");
        assert_eq!(store.list_finish_subscriptions().expect("list").len(), 1);

        // Archive caller right after the first failed delivery attempt so `enqueue_with_retry`
        // aborts early and returns `false` — `deliver_terminal_and_delete` must still clean up!
        let store_bg = Arc::clone(&store);
        let count_bg = Arc::clone(&dispatch_count);
        tokio::spawn(async move {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
            while tokio::time::Instant::now() < deadline {
                if count_bg.load(Ordering::SeqCst) >= 1 {
                    let _ = store_bg.archive_agent_soft("ag_caller_f");
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        });

        let mut child_done = child.clone();
        child_done.status = AgentStatus::Closed;
        store.upsert_agent(&child_done, None).expect("close child");
        let _ = orch
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(child_done));

        let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
        while tokio::time::Instant::now() < deadline {
            if store.list_finish_subscriptions().expect("list").is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        assert!(
            store.list_finish_subscriptions().expect("list").is_empty(),
            "exiting watch after failed delivery must delete its SQLite row rather than leaking a zombie"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn recovery_with_sibling_peer_and_legacy_self_host_sub_leaves_idle_peer_non_working() {
        let fail = Arc::new(AtomicBool::new(false));
        let (dir, store, orch, finish_subs, delivered, _) =
            setup_test_finish_subs("recover_sibling_peer", fail).await;
        let cwd = dir.to_string_lossy().to_string();

        // Simulate upgrading a host (like devbox v0.14.2) where an Idle top-level conversation A
        // has a persisted sibling peer subscription watching a still-Running top-level peer B,
        // plus a legacy row with `target_host_id = Some("host_local")` (self host).
        let peer_a = seed_ws_and_agent(&store, "ws_r", &cwd, "ag_peer_a", AgentStatus::Idle, None);
        let peer_b = seed_ws_and_agent(
            &store,
            "ws_r",
            &cwd,
            "ag_peer_b",
            AgentStatus::Running {
                turn_id: "tb_run".into(),
            },
            None,
        );
        let now = Utc::now();
        store
            .upsert_finish_subscription(&StoredFinishSubscription {
                id: "fs_legacy_1".into(),
                caller_agent_id: "ag_peer_a".into(),
                child_agent_id: "ag_peer_b".into(),
                target_host_id: None,
                require_parent_owner: false,
                delivered_perm_ids: Vec::new(),
                created_at: now,
                min_settled_seq: None,
            })
            .expect("insert sub 1");
        store
            .upsert_finish_subscription(&StoredFinishSubscription {
                id: "fs_legacy_selfhost".into(),
                caller_agent_id: "ag_peer_a".into(),
                child_agent_id: "ag_peer_b".into(),
                target_host_id: Some("host_local".into()),
                require_parent_owner: false,
                delivered_perm_ids: Vec::new(),
                created_at: now + chrono::Duration::seconds(1),
                min_settled_seq: None,
            })
            .expect("insert self-host dup");

        orch.recover_deferred_settlement_state().await;
        finish_subs.start_recovery().await;

        // `start_recovery` coalesces self-host + None into 1 local watch, and Idle sibling `ag_peer_a`
        // MUST NOT be marked `has_pending_async_work=true` while `ag_peer_b` runs!
        assert_eq!(
            store.list_finish_subscriptions().expect("list").len(),
            1,
            "self-host duplicate row must coalesce down to 1 local subscription on recovery"
        );
        let enriched = orch
            .enrich_agent_summaries_async_work(vec![peer_a.clone()])
            .await;
        assert!(
            !enriched[0].has_pending_async_work && !orch.cached_has_pending_async_work(&peer_a),
            "idle sibling peer must NOT report working state after restart recovery"
        );

        // Once sibling peer B finishes, the recovered watch still fires its finish notification & cleans up.
        seed_completed_turn(&store, "ag_peer_b", "PEER_B_DONE");
        let mut peer_b_done = peer_b.clone();
        peer_b_done.status = AgentStatus::Idle;
        store
            .upsert_agent(&peer_b_done, None)
            .expect("update peer b");
        let _ = orch
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(peer_b_done));

        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline {
            if store.list_finish_subscriptions().expect("list").is_empty()
                && !delivered.lock().await.is_empty()
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(
            store.list_finish_subscriptions().expect("list").is_empty(),
            "recovered sibling watch must delete row on completion"
        );
        assert_eq!(delivered.lock().await.len(), 1);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn followup_watch_ignores_stale_error_until_resumed_turn_finishes() {
        let fail = Arc::new(AtomicBool::new(false));
        let (dir, store, orch, finish_subs, delivered, _) =
            setup_test_finish_subs("followup_stale_err", fail).await;
        let cwd = dir.to_string_lossy().to_string();

        seed_ws_and_agent(&store, "ws_e", &cwd, "ag_parent_e", AgentStatus::Idle, None);
        let stale_err = AgentStatus::Error {
            message: "Subagent timed out after 900s".into(),
            recoverable: true,
        };
        let mut child = seed_ws_and_agent(
            &store,
            "ws_e",
            &cwd,
            "ag_child_e",
            stale_err.clone(),
            Some("ag_parent_e"),
        );
        let err_ev = store
            .append_timeline_event(
                "ag_child_e",
                1,
                None,
                TimelinePayload::StatusChanged {
                    status: stale_err.clone(),
                },
            )
            .expect("append stale error");
        let baseline = err_ev.seq;

        // Register a follow-up watch (simulating `send_agent_prompt` on a timed-out subagent).
        finish_subs
            .register_with_baseline(
                "ag_parent_e".into(),
                "ag_child_e".into(),
                None,
                false,
                Some(baseline),
                None,
            )
            .await
            .expect("register followup");

        // Simulate unrelated metadata broadcast + follow-up `AgentMessage(Queued)` landing while
        // the resuming driver has not yet transitioned out of the old `Error` status (Astra-4 order).
        child.latest_seq = baseline;
        let _ = orch
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(child.clone()));
        let queued_ev = store
            .append_timeline_event(
                "ag_child_e",
                1,
                Some("t_resume"),
                TimelinePayload::AgentMessage {
                    message_id: "am_resume".into(),
                    kind: AgentMessageKind::DirectMessage,
                    source_agent_id: Some("ag_parent_e".into()),
                    source_host_id: Some("host_local".into()),
                    source_title: Some("Parent".into()),
                    event: None,
                    text: "continue finishing".into(),
                    permission_context: None,
                    delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                    delivery_turn_id: Some("t_resume".into()),
                    blocking_turn_id: None,
                    queued_at_ms: Some(1),
                    dispatched_at_ms: None,
                    settled_at_ms: None,
                },
            )
            .expect("append queued prompt");
        child.latest_seq = queued_ev.seq;
        let _ = orch
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(child.clone()));

        // Wait well past delivery coalesce window (10ms in unit harness): MUST NOT fire stale error!
        tokio::time::sleep(Duration::from_millis(120)).await;
        assert!(
            delivered.lock().await.is_empty(),
            "follow-up watch must NEVER fire stale Error from prior turn: {:?}",
            delivered.lock().await
        );
        assert_eq!(
            store.list_finish_subscriptions().expect("list").len(),
            1,
            "watch row must stay armed while resuming driver boots"
        );

        // Now driver boots (Idle -> Running), dispatches message, and finishes cleanly.
        let _ = store.append_timeline_event(
            "ag_child_e",
            1,
            Some("t_resume"),
            TimelinePayload::AgentMessageDeliveryUpdated {
                message_id: "am_resume".into(),
                status: AgentMessageDeliveryStatus::Dispatched,
                delivery_turn_id: Some("t_resume".into()),
                blocking_turn_id: None,
                timestamp_ms: 2,
            },
        );
        child.status = AgentStatus::Running {
            turn_id: "t_resume".into(),
        };
        store.upsert_agent(&child, None).expect("set running");
        let _ = orch
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(child.clone()));

        let reply_ev = store
            .append_timeline_event(
                "ag_child_e",
                1,
                Some("t_resume"),
                TimelinePayload::AssistantMessage {
                    item_id: "m_resume".into(),
                    text: "ASTRA_RESUME_COMPLETE".into(),
                    streaming: false,
                },
            )
            .expect("append reply");
        child.status = AgentStatus::Idle;
        child.latest_seq = reply_ev.seq;
        store.upsert_agent(&child, None).expect("set idle");
        let _ = orch.broadcast_tx.send(DaemonBroadcast::AgentUpdated(child));

        let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
        while tokio::time::Instant::now() < deadline {
            if store.list_finish_subscriptions().expect("list").is_empty()
                && !delivered.lock().await.is_empty()
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let msgs = delivered.lock().await.clone();
        assert_eq!(
            msgs.len(),
            1,
            "expected exactly 1 final notification: {msgs:?}"
        );
        assert!(
            msgs[0].1.contains("finished.") && msgs[0].1.contains("ASTRA_RESUME_COMPLETE"),
            "expected real finished reply, got: {}",
            msgs[0].1
        );
        assert!(
            !msgs[0].1.contains("Subagent timed out after 900s"),
            "stale timeout error must not leak into resumed completion: {}",
            msgs[0].1
        );
        assert!(store.list_finish_subscriptions().expect("list").is_empty());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn followup_watch_settles_on_new_error_and_dispatch_failure_and_purges_unflushed_recovery()
     {
        let fail = Arc::new(AtomicBool::new(false));
        let (dir, store, orch, finish_subs, delivered, _) =
            setup_test_finish_subs("followup_err_paths", fail).await;
        let cwd = dir.to_string_lossy().to_string();

        seed_ws_and_agent(&store, "ws_ep", &cwd, "ag_p", AgentStatus::Idle, None);
        let old_err = AgentStatus::Error {
            message: "Subagent timed out after 900s".into(),
            recoverable: true,
        };
        let mut c1 = seed_ws_and_agent(
            &store,
            "ws_ep",
            &cwd,
            "ag_c1",
            old_err.clone(),
            Some("ag_p"),
        );
        let base1 = store
            .append_timeline_event(
                "ag_c1",
                1,
                None,
                TimelinePayload::StatusChanged { status: old_err },
            )
            .expect("old err")
            .seq;

        // Case A: A genuinely NEW `StatusChanged(Error)` after the follow-up prompt must settle
        // immediately even if the watch never observed an intermediate `Running` broadcast.
        finish_subs
            .register_with_baseline(
                "ag_p".into(),
                "ag_c1".into(),
                None,
                false,
                Some(base1),
                None,
            )
            .await
            .expect("reg c1");
        let _ = store.append_timeline_event(
            "ag_c1",
            1,
            Some("t2"),
            TimelinePayload::AgentMessage {
                message_id: "am_c1_2".into(),
                kind: AgentMessageKind::DirectMessage,
                source_agent_id: Some("ag_p".into()),
                source_host_id: Some("host_local".into()),
                source_title: None,
                event: None,
                text: "retry".into(),
                permission_context: None,
                delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                delivery_turn_id: Some("t2".into()),
                blocking_turn_id: None,
                queued_at_ms: Some(1),
                dispatched_at_ms: None,
                settled_at_ms: None,
            },
        );
        let new_err = AgentStatus::Error {
            message: "Fresh retry error".into(),
            recoverable: true,
        };
        let new_err_ev = store
            .append_timeline_event(
                "ag_c1",
                1,
                Some("t2"),
                TimelinePayload::StatusChanged {
                    status: new_err.clone(),
                },
            )
            .expect("new err");
        c1.status = new_err;
        c1.latest_seq = new_err_ev.seq;
        store.upsert_agent(&c1, None).expect("update c1");
        let _ = orch.broadcast_tx.send(DaemonBroadcast::AgentUpdated(c1));

        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            if !delivered.lock().await.is_empty()
                && store.list_finish_subscriptions().expect("list").is_empty()
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(delivered.lock().await.len(), 1);
        assert!(
            delivered.lock().await[0].1.contains("Fresh retry error"),
            "must report new error, got: {}",
            delivered.lock().await[0].1
        );

        // Case B: Dispatch failure via `delivery_ack` reports immediately instead of hanging.
        seed_ws_and_agent(
            &store,
            "ws_ep",
            &cwd,
            "ag_c2",
            AgentStatus::Closed,
            Some("ag_p"),
        );
        let (ack_tx, ack_rx) = oneshot::channel();
        finish_subs
            .register_with_baseline(
                "ag_p".into(),
                "ag_c2".into(),
                None,
                false,
                Some(5),
                Some(ack_rx),
            )
            .await
            .expect("reg c2");
        let _ = ack_tx.send(Err("driver binary missing".into()));
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            if delivered.lock().await.len() >= 2
                && store.list_finish_subscriptions().expect("list").is_empty()
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(delivered.lock().await.len(), 2);
        assert!(
            delivered.lock().await[1]
                .1
                .contains("Follow-up prompt delivery failed: driver binary missing"),
            "must report delivery failure, got: {}",
            delivered.lock().await[1].1
        );

        // Case C: Recovery of a baselined watch whose queued prompt was lost before dispatch
        // cleans up silently with zero fabricated stale error notifications.
        seed_ws_and_agent(
            &store,
            "ws_ep",
            &cwd,
            "ag_c3",
            AgentStatus::Error {
                message: "Old crash error".into(),
                recoverable: true,
            },
            Some("ag_p"),
        );
        store
            .upsert_finish_subscription(&StoredFinishSubscription {
                id: "fs_unflushed_c3".into(),
                caller_agent_id: "ag_p".into(),
                child_agent_id: "ag_c3".into(),
                target_host_id: None,
                require_parent_owner: false,
                delivered_perm_ids: Vec::new(),
                created_at: Utc::now(),
                min_settled_seq: Some(10),
            })
            .expect("seed unflushed sub");
        finish_subs.start_recovery().await;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            if store.list_finish_subscriptions().expect("list").is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(
            store.list_finish_subscriptions().expect("list").is_empty(),
            "unflushed baselined watch must be purged cleanly on recovery"
        );
        assert_eq!(
            delivered.lock().await.len(),
            2,
            "purged unflushed watch must not emit a fabricated stale error notification"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn idle_snapshot_cannot_settle_a_later_failed_turn() {
        let event = |seq, payload| TimelineEvent {
            seq,
            epoch: 1,
            agent_id: "child".into(),
            turn_id: Some("t1".into()),
            timestamp: Utc::now(),
            payload,
        };
        // ListAgents saw startup Idle at 2. The separate tail read includes the failure.
        let mut tail = vec![
            event(
                3,
                TimelinePayload::StatusChanged {
                    status: AgentStatus::Running {
                        turn_id: "t1".into(),
                    },
                },
            ),
            event(
                4,
                TimelinePayload::AssistantMessage {
                    item_id: "reply".into(),
                    text: "partial output".into(),
                    streaming: false,
                },
            ),
        ];
        assert!(!timeline_ready_for_idle_settlement(
            &tail, None, false, true, 2
        ));
        tail.push(event(
            5,
            TimelinePayload::StatusChanged {
                status: AgentStatus::Error {
                    message: "failed".into(),
                    recoverable: true,
                },
            },
        ));
        assert!(!timeline_ready_for_idle_settlement(
            &tail, None, false, true, 2
        ));
        assert!(!timeline_ready_for_idle_settlement(
            &tail,
            Some(1),
            true,
            false,
            2
        ));
        tail.push(event(
            6,
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
        ));
        assert!(timeline_ready_for_idle_settlement(
            &tail, None, false, true, 2
        ));
    }

    #[test]
    fn timeline_settlement_predicates_enforce_baseline_for_error_closed_and_queued_turns() {
        let mk = |seq: u64, payload: TimelinePayload| TimelineEvent {
            seq,
            epoch: 1,
            agent_id: "ag_pred".into(),
            turn_id: None,
            timestamp: Utc::now(),
            payload,
        };
        let mk_msg = |seq: u64, status: AgentMessageDeliveryStatus| {
            mk(
                seq,
                TimelinePayload::AgentMessage {
                    message_id: format!("am_{seq}"),
                    kind: AgentMessageKind::DirectMessage,
                    source_agent_id: Some("ag_parent".into()),
                    source_host_id: None,
                    source_title: None,
                    event: None,
                    text: "follow up".into(),
                    permission_context: None,
                    delivery_status: Some(status),
                    delivery_turn_id: None,
                    blocking_turn_id: None,
                    queued_at_ms: Some(1),
                    dispatched_at_ms: None,
                    settled_at_ms: None,
                },
            )
        };
        let old_err = mk(
            100,
            TimelinePayload::StatusChanged {
                status: AgentStatus::Error {
                    message: "Subagent timed out after 900s".into(),
                    recoverable: true,
                },
            },
        );

        // No baseline -> existing behavior: terminal error settles immediately.
        assert!(timeline_ready_for_terminal_settlement(
            std::slice::from_ref(&old_err),
            None,
            false,
            100,
            false
        ));

        // Baselined at 100: old Error at 100 (even after queued follow-up at 101) MUST NOT settle.
        assert!(!timeline_ready_for_terminal_settlement(
            std::slice::from_ref(&old_err),
            Some(100),
            false,
            100,
            false
        ));
        let queued_101 = mk_msg(101, AgentMessageDeliveryStatus::Queued);
        assert!(!timeline_ready_for_terminal_settlement(
            &[old_err.clone(), queued_101.clone()],
            Some(100),
            false,
            101,
            false
        ));
        // Even if saw_active was true from Turn 1 while Turn 2 is still Queued at 101:
        assert!(!timeline_ready_for_terminal_settlement(
            &[old_err.clone(), queued_101.clone()],
            Some(100),
            true,
            101,
            false
        ));

        // Torn two-RPC snapshot: stale `Error` snapshot (`latest_seq=101`) paired with timeline
        // that already advanced to `Running` at `seq=102` MUST NOT falsely settle as `Error` or `Closed`!
        let running_102 = mk(
            102,
            TimelinePayload::StatusChanged {
                status: AgentStatus::Running {
                    turn_id: "t2".into(),
                },
            },
        );
        assert!(!timeline_ready_for_terminal_settlement(
            &[old_err.clone(), queued_101.clone(), running_102.clone()],
            Some(100),
            false,
            101,
            false
        ));
        assert!(!timeline_ready_for_terminal_settlement(
            &[old_err.clone(), queued_101.clone(), running_102.clone()],
            Some(100),
            false,
            101,
            true
        ));

        // Status-only `kill_agent` (`Closed` without a new `StatusChanged` row) AFTER `Running`
        // at seq 102 (`snapshot_latest_seq = 102`) MUST settle.
        assert!(timeline_ready_for_terminal_settlement(
            &[old_err.clone(), queued_101.clone(), running_102],
            Some(100),
            true,
            102,
            true
        ));

        // Brand-new `StatusChanged(Error)` at 102 > prompt 101 MUST settle even without `saw_active`.
        let new_err_102 = mk(
            102,
            TimelinePayload::StatusChanged {
                status: AgentStatus::Error {
                    message: "fresh error".into(),
                    recoverable: true,
                },
            },
        );
        assert!(timeline_ready_for_terminal_settlement(
            &[old_err.clone(), queued_101.clone(), new_err_102],
            Some(100),
            false,
            102,
            false
        ));

        // Queued prompt at 101 must also block `Idle` settlement even with old reply <= 100.
        let old_reply_99 = mk(
            99,
            TimelinePayload::AssistantMessage {
                item_id: "r99".into(),
                text: "old".into(),
                streaming: false,
            },
        );
        assert!(!timeline_ready_for_idle_settlement(
            &[old_reply_99.clone(), queued_101],
            Some(100),
            true,
            true,
            101
        ));
        let dispatched_101 = mk_msg(101, AgentMessageDeliveryStatus::Dispatched);
        let new_reply_103 = mk(
            103,
            TimelinePayload::AssistantMessage {
                item_id: "r103".into(),
                text: "recovered".into(),
                streaming: false,
            },
        );
        assert!(timeline_ready_for_idle_settlement(
            &[old_reply_99, dispatched_101, new_reply_103],
            Some(100),
            false,
            false,
            103
        ));
    }
}
