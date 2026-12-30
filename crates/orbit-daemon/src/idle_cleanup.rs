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
                if ticks.is_multiple_of(30) && !this.orchestrator.has_foreground_busy_agents().await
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
        let live_entries = self.orchestrator.list_live_agent_generations().await;
        if live_entries.is_empty() {
            return Vec::new();
        }
        let live_ids_for_query: Vec<String> =
            live_entries.iter().map(|(id, _)| id.clone()).collect();
        let Ok(Ok((by_id, persisted_ids, heartbeat_ids))) =
            crate::manager::with_store(&self.store, move |s| {
                let all_agents = s.list_agents_filtered(None, false, true, None)?;
                let persisted = s.list_persisted_agent_ids(&live_ids_for_query)?;
                let heartbeats = s.list_active_heartbeat_agent_ids()?;
                let map: HashMap<String, AgentSummary> = all_agents
                    .into_iter()
                    .map(|a| (a.agent_id.clone(), a))
                    .collect();
                Ok::<_, orbit_store::StoreError>((map, persisted, heartbeats))
            })
            .await
        else {
            return Vec::new();
        };

        // Pre-build parent -> children adjacency once per sweep instead of scanning all agents
        // at every BFS node.
        let mut children_by_parent: HashMap<&str, Vec<&str>> = HashMap::new();
        for ag in by_id.values() {
            if let Some(parent_id) = ag.parent_agent_id.as_deref() {
                children_by_parent
                    .entry(parent_id)
                    .or_default()
                    .push(ag.agent_id.as_str());
            }
        }

        let timeout = chrono::Duration::seconds(cfg.idle_timeout_secs as i64);
        let mut collected = Vec::new();
        // Memoize subtree eligibility across live roots in this sweep so a chain of length V
        // evaluates each node once (`O(V)`) instead of `O(V^2)`.
        let mut family_memo: HashMap<String, bool> = HashMap::new();

        for (agent_id, live_gen) in live_entries {
            let Some(agent) = by_id.get(&agent_id) else {
                continue;
            };
            let is_terminal = matches!(
                agent.status,
                AgentStatus::Error { .. } | AgentStatus::Closed
            );
            let require_resumable = !is_terminal;
            // Healthy `Idle` runtimes without a durable provider persistence handle keep unique
            // in-memory context and are never evicted; dead/terminal `Error`/`Closed` runtimes
            // can still be reclaimed once idle and family-eligible.
            if require_resumable && !persisted_ids.contains(&agent_id) {
                continue;
            }
            let last_act = agent.last_activity_at.unwrap_or(agent.updated_at);
            if now - last_act < timeout {
                continue;
            }
            if !self
                .is_family_eligible(
                    &agent_id,
                    &by_id,
                    &children_by_parent,
                    &heartbeat_ids,
                    &mut family_memo,
                )
                .await
            {
                continue;
            }
            // Final guarded revalidation under `start_lock` -> `live_agents.write()`.
            if self
                .orchestrator
                .close_idle_runtime_for_cleanup(
                    &agent_id,
                    Some(live_gen),
                    Some(agent.latest_seq),
                    require_resumable,
                )
                .await
            {
                info!(
                    agent_id = %agent_id,
                    terminal = is_terminal,
                    "Collected idle agent runtime"
                );
                collected.push(agent_id);
            }
        }
        collected
    }

    fn is_node_statically_eligible(
        cur_id: &str,
        by_id: &HashMap<String, AgentSummary>,
        heartbeat_ids: &HashSet<String>,
    ) -> bool {
        if let Some(ag) = by_id.get(cur_id) {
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
        !heartbeat_ids.contains(cur_id)
    }

    async fn is_node_dynamically_eligible(&self, cur_id: &str) -> bool {
        if self.delivery.has_pending(cur_id).await {
            return false;
        }
        if self.finish_subs.has_pending_for_caller(cur_id) {
            return false;
        }
        if self.orchestrator.has_pending_human_gates(cur_id).await {
            return false;
        }
        true
    }

    /// Cycle-safe iterative post-order DFS over the immutable sweep snapshot (`by_id` +
    /// `heartbeat_ids`). Memoizes ONLY static snapshot eligibility (`static_memo`) so deep
    /// families evaluate statically in `O(V)` without ever caching mutable dynamic protections.
    fn is_family_statically_eligible(
        root_id: &str,
        by_id: &HashMap<String, AgentSummary>,
        children_by_parent: &HashMap<&str, Vec<&str>>,
        heartbeat_ids: &HashSet<String>,
        static_memo: &mut HashMap<String, bool>,
    ) -> bool {
        if let Some(&cached) = static_memo.get(root_id) {
            return cached;
        }
        let mut visiting: HashSet<&str> = HashSet::new();
        let mut saw_cycle_in_subtree: HashSet<&str> = HashSet::new();
        enum Frame<'a> {
            Enter(&'a str),
            Exit(&'a str),
        }
        let mut stack: Vec<Frame<'_>> = vec![Frame::Enter(root_id)];
        let mut results: HashMap<&str, bool> = HashMap::new();

        while let Some(frame) = stack.pop() {
            match frame {
                Frame::Enter(node) => {
                    if let Some(&cached) = static_memo.get(node) {
                        results.insert(node, cached);
                        continue;
                    }
                    if results.contains_key(node) {
                        continue;
                    }
                    if !visiting.insert(node) {
                        saw_cycle_in_subtree.insert(node);
                        continue;
                    }
                    if !Self::is_node_statically_eligible(node, by_id, heartbeat_ids) {
                        visiting.remove(node);
                        results.insert(node, false);
                        static_memo.insert(node.to_string(), false);
                        continue;
                    }
                    stack.push(Frame::Exit(node));
                    if let Some(children) = children_by_parent.get(node) {
                        for &child in children {
                            if visiting.contains(child) {
                                saw_cycle_in_subtree.insert(node);
                                continue;
                            }
                            if !static_memo.contains_key(child) && !results.contains_key(child) {
                                stack.push(Frame::Enter(child));
                            }
                        }
                    }
                }
                Frame::Exit(node) => {
                    visiting.remove(node);
                    let mut eligible = true;
                    let mut has_cycle = saw_cycle_in_subtree.contains(node);
                    if let Some(children) = children_by_parent.get(node) {
                        for &child in children {
                            if saw_cycle_in_subtree.contains(child) {
                                has_cycle = true;
                            }
                            let child_ok = static_memo
                                .get(child)
                                .copied()
                                .or_else(|| results.get(child).copied())
                                .unwrap_or(true);
                            if !child_ok {
                                eligible = false;
                            }
                        }
                    }
                    if has_cycle {
                        saw_cycle_in_subtree.insert(node);
                    }
                    results.insert(node, eligible);
                    // Only memoize cycle-free static subtrees (or definite `false`) so cyclic
                    // back-edges never leak a traversal-order-dependent `true`.
                    if !eligible || !has_cycle {
                        static_memo.insert(node.to_string(), eligible);
                    }
                }
            }
        }
        results
            .get(root_id)
            .copied()
            .or_else(|| static_memo.get(root_id).copied())
            .unwrap_or(false)
    }

    async fn is_family_eligible(
        &self,
        root_id: &str,
        by_id: &HashMap<String, AgentSummary>,
        children_by_parent: &HashMap<&str, Vec<&str>>,
        heartbeat_ids: &HashSet<String>,
        static_memo: &mut HashMap<String, bool>,
    ) -> bool {
        if !Self::is_family_statically_eligible(
            root_id,
            by_id,
            children_by_parent,
            heartbeat_ids,
            static_memo,
        ) {
            return false;
        }
        // Always evaluate live dynamic protections (pending deliveries, finish subscriptions,
        // pending human gates) fresh across the candidate's family — NEVER memoize dynamic `true`.
        let mut visited: HashSet<&str> = HashSet::new();
        let mut stack: Vec<&str> = vec![root_id];
        while let Some(node) = stack.pop() {
            if !visited.insert(node) {
                continue;
            }
            if !self.is_node_dynamically_eligible(node).await {
                return false;
            }
            if let Some(children) = children_by_parent.get(node) {
                for &child in children {
                    if !visited.contains(child) {
                        stack.push(child);
                    }
                }
            }
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hooks::HooksEngine;
    use crate::keep_awake::KeepAwakeManager;
    use crate::workspace_runtime::WorkspaceScriptRegistry;
    use chrono::Utc;
    use orbit_protocol::{AttentionState, ProviderKind, SessionMode};
    use std::sync::RwLock;
    use uuid::Uuid;

    fn sample_agent(agent_id: &str, parent_agent_id: Option<&str>) -> AgentSummary {
        let now = Utc::now();
        AgentSummary {
            agent_id: agent_id.into(),
            workspace_id: "ws_1".into(),
            cwd: "/tmp".into(),
            title: agent_id.into(),
            provider: ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: parent_agent_id.map(ToOwned::to_owned),
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        }
    }

    async fn build_cleanup() -> (Arc<IdleRuntimeCleanup>, std::path::PathBuf) {
        let store = Arc::new(OrbitStore::open_in_memory().expect("store"));
        let tmp = std::env::temp_dir().join(format!("orbit-idle-test-{}", Uuid::new_v4().simple()));
        std::fs::create_dir_all(&tmp).expect("mkdir");
        let cfg = Arc::new(tokio::sync::RwLock::new(OrchestrationConfig::default()));
        let orch = AgentOrchestrator::new(
            tmp.clone(),
            "host_test".into(),
            "mcp_tok".into(),
            Arc::new(tokio::sync::RwLock::new(7788)),
            Arc::clone(&cfg),
            Arc::clone(&store),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(tokio::sync::RwLock::new(None)),
            HooksEngine::new(tmp.clone()),
        )
        .await;
        let delivery = AgentMessageDelivery::new(
            crate::messaging::DEFAULT_COALESCE_WINDOW,
            Arc::new(|_batch| Box::pin(async move { Ok(()) })),
        );
        let connected_hosts = crate::connected_hosts::ConnectedHostsManager::new(
            "host_test".into(),
            Arc::clone(&store),
        );
        let finish_subs = FinishSubscriptionManager::new(
            "host_test".into(),
            Arc::clone(&store),
            Arc::clone(&orch),
            Arc::clone(&delivery),
            connected_hosts,
        );
        let _ = RwLock::new(());
        (
            IdleRuntimeCleanup::new(store, orch, delivery, finish_subs, cfg),
            tmp,
        )
    }

    #[tokio::test]
    async fn is_family_eligible_memoizes_deep_chains_and_handles_cycles_safely() {
        let (cleanup, tmp) = build_cleanup().await;

        // 1. 64-node chain a_0 -> a_1 -> ... -> a_63 where all nodes are eligible.
        let mut by_id = HashMap::new();
        for i in 0..64usize {
            let id = format!("a_{i}");
            let parent = (i > 0).then(|| format!("a_{}", i - 1));
            by_id.insert(id.clone(), sample_agent(&id, parent.as_deref()));
        }
        let mut children_by_parent: HashMap<&str, Vec<&str>> = HashMap::new();
        for ag in by_id.values() {
            if let Some(pid) = ag.parent_agent_id.as_deref() {
                children_by_parent
                    .entry(pid)
                    .or_default()
                    .push(ag.agent_id.as_str());
            }
        }
        let mut memo = HashMap::new();
        let empty_hb = HashSet::new();
        assert!(
            cleanup
                .is_family_eligible("a_0", &by_id, &children_by_parent, &empty_hb, &mut memo)
                .await
        );
        assert_eq!(
            memo.len(),
            64,
            "single traversal of cycle-free chain must memoize all 64 nodes for O(V) sweep"
        );
        for i in 0..64usize {
            assert_eq!(memo.get(&format!("a_{i}")), Some(&true));
        }

        // 2. Same 64-node chain with a heartbeat on deepest leaf `a_63` -> every ancestor false.
        let mut hb_leaf = HashSet::new();
        hb_leaf.insert("a_63".to_string());
        let mut memo_blocked = HashMap::new();
        assert!(
            !cleanup
                .is_family_eligible(
                    "a_0",
                    &by_id,
                    &children_by_parent,
                    &hb_leaf,
                    &mut memo_blocked
                )
                .await
        );
        for i in 0..64usize {
            assert_eq!(memo_blocked.get(&format!("a_{i}")), Some(&false));
        }

        // 3. Cyclic graph `cyc_a <-> cyc_b` where `cyc_a -> bad_leaf` (heartbeat):
        //    neither `cyc_a` nor `cyc_b` may falsely report eligible regardless of entry order.
        let mut cyc_by_id = HashMap::new();
        cyc_by_id.insert("cyc_a".to_string(), sample_agent("cyc_a", Some("cyc_b")));
        cyc_by_id.insert("cyc_b".to_string(), sample_agent("cyc_b", Some("cyc_a")));
        cyc_by_id.insert(
            "bad_leaf".to_string(),
            sample_agent("bad_leaf", Some("cyc_a")),
        );
        let mut cyc_children: HashMap<&str, Vec<&str>> = HashMap::new();
        cyc_children.insert("cyc_a", vec!["cyc_b", "bad_leaf"]);
        cyc_children.insert("cyc_b", vec!["cyc_a"]);
        let mut hb_bad = HashSet::new();
        hb_bad.insert("bad_leaf".to_string());
        let mut cyc_memo = HashMap::new();
        assert!(
            !cleanup
                .is_family_eligible("cyc_a", &cyc_by_id, &cyc_children, &hb_bad, &mut cyc_memo)
                .await
        );
        assert!(
            !cleanup
                .is_family_eligible("cyc_b", &cyc_by_id, &cyc_children, &hb_bad, &mut cyc_memo)
                .await
        );

        // 4. Clean cycle `x <-> y` with no blockers terminates safely and returns true.
        let mut clean_cyc_by_id = HashMap::new();
        clean_cyc_by_id.insert("x".to_string(), sample_agent("x", Some("y")));
        clean_cyc_by_id.insert("y".to_string(), sample_agent("y", Some("x")));
        let mut clean_cyc_children: HashMap<&str, Vec<&str>> = HashMap::new();
        clean_cyc_children.insert("x", vec!["y"]);
        clean_cyc_children.insert("y", vec!["x"]);
        let mut clean_memo = HashMap::new();
        assert!(
            cleanup
                .is_family_eligible(
                    "x",
                    &clean_cyc_by_id,
                    &clean_cyc_children,
                    &empty_hb,
                    &mut clean_memo
                )
                .await
        );

        // 5. Dynamic descendant protection MUST NOT be bypassed by static memo:
        //    First check `a_63` -> populates `memo["a_63"] = true`.
        //    Then add a live pending permission gate on `a_63`.
        //    Re-checking ancestor `a_0` with the SAME `memo` MUST now return `false`!
        let mut shared_memo = HashMap::new();
        assert!(
            cleanup
                .is_family_eligible(
                    "a_63",
                    &by_id,
                    &children_by_parent,
                    &empty_hb,
                    &mut shared_memo
                )
                .await
        );
        assert_eq!(shared_memo.get("a_63"), Some(&true));
        cleanup
            .orchestrator
            .insert_pending_permission_for_test(orbit_protocol::PendingPermissionSummary {
                agent_id: "a_63".into(),
                agent_title: "Leaf".into(),
                workspace_id: "ws_1".into(),
                request_id: "perm_dyn_1".into(),
                title: "Approve".into(),
                detail: orbit_protocol::ToolCallDetail::Shell {
                    command: "echo hi".into(),
                    cwd: None,
                    exit_code: None,
                    output_preview: None,
                },
                allowed_decisions: vec!["allow".into(), "deny".into()],
                guardian_assessment: None,
                plan_approval: None,
                human_only: false,
                router_recommendation: None,
                created_at: Utc::now(),
            })
            .await;
        assert!(
            !cleanup
                .is_family_eligible(
                    "a_0",
                    &by_id,
                    &children_by_parent,
                    &empty_hb,
                    &mut shared_memo
                )
                .await,
            "ancestor check reusing static_memo must still detect newly arrived dynamic gate on descendant"
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
