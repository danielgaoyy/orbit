//! Idle Runtime Cleanup (`IdleRuntimeCleanup`) — reclaims inactive resumable provider processes
//! while strictly protecting agents with active descendants, pending messages, finish subscriptions,
//! heartbeats, or pending permissions.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

use chrono::{DateTime, Utc};
use orbit_protocol::{AgentStatus, AgentSummary, OrchestrationConfig};
use orbit_store::OrbitStore;
use tokio::sync::RwLock;
use tracing::info;

use crate::finish_subscriptions::FinishSubscriptionManager;
use crate::manager::AgentOrchestrator;
use crate::messaging::AgentMessageDelivery;

pub struct IdleRuntimeCleanup {
    store: Arc<OrbitStore>,
    orchestrator: Arc<AgentOrchestrator>,
    delivery: Arc<AgentMessageDelivery>,
    finish_subs: Arc<FinishSubscriptionManager>,
    config: Arc<RwLock<OrchestrationConfig>>,
}

impl IdleRuntimeCleanup {
    pub fn new(
        store: Arc<OrbitStore>,
        orchestrator: Arc<AgentOrchestrator>,
        delivery: Arc<AgentMessageDelivery>,
        finish_subs: Arc<FinishSubscriptionManager>,
        config: Arc<RwLock<OrchestrationConfig>>,
    ) -> Arc<Self> {
        Arc::new(Self {
            store,
            orchestrator,
            delivery,
            finish_subs,
            config,
        })
    }

    pub fn spawn_background(self: &Arc<Self>) -> tokio::task::JoinHandle<()> {
        let this = Arc::clone(self);
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(60));
            let mut ticks = 0u64;
            loop {
                interval.tick().await;
                ticks = ticks.wrapping_add(1);
                let _ = this.sweep_once(Utc::now()).await;
                // Every 30 minutes, run passive SQLite WAL checkpoint, planner `PRAGMA optimize`,
                // and bounded incremental vacuum when no live agent runtime is foreground-busy.
                if ticks.is_multiple_of(30)
                    && this.orchestrator.list_live_agent_ids().await.is_empty()
                {
                    let _ = crate::manager::with_store(&this.store, |s| {
                        s.run_idle_maintenance(1_000);
                    })
                    .await;
                }
            }
        })
    }

    /// Execute one deterministic cleanup sweep and return IDs of collected runtimes.
    pub async fn sweep_once(&self, now: DateTime<Utc>) -> Vec<String> {
        let cfg = self.config.read().await.clone();
        if !cfg.idle_cleanup_enabled || cfg.idle_timeout_secs == 0 {
            return Vec::new();
        }
        let live_ids = self.orchestrator.list_live_agent_ids().await;
        if live_ids.is_empty() {
            return Vec::new();
        }
        let live_ids_for_query = live_ids.clone();
        let Ok((by_id, persisted_ids, heartbeat_ids)) =
            crate::manager::with_store(&self.store, move |s| {
                let all_agents = s
                    .list_agents_filtered(None, false, true, None)
                    .unwrap_or_default();
                let mut persisted = HashSet::new();
                for id in &live_ids_for_query {
                    if s.get_persistence_ref(id).ok().flatten().is_some() {
                        persisted.insert(id.clone());
                    }
                }
                let mut heartbeats = HashSet::new();
                for ag in &all_agents {
                    if s.has_active_heartbeats_for_agent(&ag.agent_id)
                        .unwrap_or(false)
                    {
                        heartbeats.insert(ag.agent_id.clone());
                    }
                }
                let map: HashMap<String, AgentSummary> = all_agents
                    .into_iter()
                    .map(|a| (a.agent_id.clone(), a))
                    .collect();
                (map, persisted, heartbeats)
            })
            .await
        else {
            return Vec::new();
        };

        let timeout = chrono::Duration::seconds(cfg.idle_timeout_secs as i64);
        let mut collected = Vec::new();

        for agent_id in live_ids {
            let Some(agent) = by_id.get(&agent_id) else {
                continue;
            };
            // Must have a durable provider persistence handle so next prompt resumes transparently
            if !persisted_ids.contains(&agent_id) {
                continue;
            }
            let last_act = agent.last_activity_at.unwrap_or(agent.updated_at);
            if now - last_act < timeout {
                continue;
            }
            if !self
                .is_family_eligible(&agent_id, &by_id, &heartbeat_ids)
                .await
            {
                continue;
            }
            // Final atomic revalidation before releasing runtime
            if self.orchestrator.close_idle_runtime(&agent_id).await {
                info!(agent_id = %agent_id, "Collected idle resumable agent runtime");
                collected.push(agent_id);
            }
        }
        collected
    }

    async fn is_family_eligible(
        &self,
        root_id: &str,
        by_id: &HashMap<String, AgentSummary>,
        heartbeat_ids: &HashSet<String>,
    ) -> bool {
        // BFS over root and all managed descendants
        let mut visited: HashSet<String> = HashSet::new();
        let mut queue = vec![root_id.to_string()];
        while let Some(cur_id) = queue.pop() {
            if !visited.insert(cur_id.clone()) {
                continue;
            }
            if let Some(ag) = by_id.get(&cur_id) {
                // Canonical Personal Router sessions stay warm and are never idle-reclaimed.
                if ag.is_personal_router() {
                    return false;
                }
                match ag.status {
                    AgentStatus::Idle | AgentStatus::Error { .. } | AgentStatus::Closed => {}
                    AgentStatus::Initializing
                    | AgentStatus::Running { .. }
                    | AgentStatus::AutonomousWakeup { .. }
                    | AgentStatus::Waiting { .. }
                    | AgentStatus::AwaitingPermission { .. } => return false,
                }
            }
            if self.delivery.has_pending(&cur_id).await {
                return false;
            }
            if self.finish_subs.has_pending_for_caller(&cur_id) {
                return false;
            }
            if heartbeat_ids.contains(&cur_id) {
                return false;
            }
            if self.orchestrator.has_pending_human_gates(&cur_id).await {
                return false;
            }
            for child in by_id.values() {
                if child.parent_agent_id.as_deref() == Some(cur_id.as_str()) {
                    queue.push(child.agent_id.clone());
                }
            }
        }
        true
    }
}
