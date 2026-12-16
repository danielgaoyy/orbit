//! Apply authenticated wire messages to one host's in-memory replica.
use super::*;
use std::collections::HashSet;

use orbit_protocol::{ProviderSubagentStatus, TimelinePayload, WireMessage::*};

impl WasmHost {
    pub(super) fn receive_wire(&mut self, json: &str) -> Result<Option<String>, String> {
        let wire = serde_json::from_str(json).map_err(|e| e.to_string())?;
        let h = &mut self.detail;
        let mut changed = String::new();
        match wire {
            Welcome { host } => {
                if host.host_id != h.host.host_id || host.public_key_b64 != h.host.daemon_pubkey_b64
                {
                    return Err("paired host identity mismatch".to_string());
                }
                h.host.daemon_version = Some(host.daemon_version);
                h.host.daemon_protocol_version = Some(host.protocol_version);
                h.host.available_providers = host.available_providers;
                h.host.os_arch = Some(format!("{} {}", host.os, host.arch));
                h.host.supports_server_queue = host.protocol_version >= 4;
                h.host.supports_safe_queue_flush = host.supports_safe_queue_flush;
                h.host.board_cas_supported = host.board_cas_supported;
                h.host.composer_draft_sync_supported = host.composer_draft_sync_supported;
                h.host.supports_rich_side_sessions = host.supports_rich_side_sessions;
                // Reset cached revision watermarks on reconnect so a daemon restart resetting
                // in-memory `next_rev` to 1 never gets rejected as stale.
                for draft in self.synced_composer_drafts.values_mut() {
                    draft.revision = 0;
                }
            }
            AgentsSnapshot { agents, .. } => {
                for agent in &agents {
                    let id = &agent.agent_id;
                    let previous = self
                        .timeline_epochs
                        .insert(id.clone(), agent.timeline_epoch);
                    if previous.is_some_and(|epoch| agent.timeline_epoch > epoch) {
                        self.timelines.remove(id);
                        self.stage_cache.borrow_mut().remove(id);
                    }
                }
                h.agents = agents
                    .iter()
                    .map(|a| project_agent_card(a, 0, false, false, false, false))
                    .collect();
                h.provider_subagents.retain(|parent_id, _| {
                    h.agents.iter().any(|ag| {
                        &ag.agent_id == parent_id
                            && ag.archived_at_rfc3339.is_none()
                            && !matches!(ag.status, AgentStatus::Closed)
                    })
                });
            }
            AgentCreated { agent, .. } | AgentUpdated { agent } | AgentForked { agent, .. } => {
                self.timeline_epochs
                    .entry(agent.agent_id.clone())
                    .or_insert(agent.timeline_epoch);
                h.agents.retain(|a| a.agent_id != agent.agent_id);
                h.agents
                    .push(project_agent_card(&agent, 0, false, false, false, false));
            }
            AgentDeleted { agent_id } => {
                self.timeline_epochs.remove(&agent_id);
                h.agents.retain(|a| a.agent_id != agent_id);
                h.provider_subagents.remove(&agent_id);
                h.conditional_timers.retain(|t| t.agent_id != agent_id);
                h.pending_permissions.retain(|p| p.agent_id != agent_id);
                h.goal_runs.retain(|g| g.agent_id != agent_id);
                h.active_failovers.retain(|f| f.agent_id != agent_id);
                self.timelines.remove(&agent_id);
                self.stage_cache.borrow_mut().remove(&agent_id);
            }
            WorkspacesSnapshot { workspaces, .. } => h.workspaces = workspaces,
            WorkspaceCreated { workspace, .. } | WorkspaceUpdated { workspace } => {
                h.workspaces
                    .retain(|w| w.workspace_id != workspace.workspace_id);
                h.workspaces.push(*workspace);
            }
            DiscoveredProjectsSnapshot { projects, .. } => h.discovered_projects = projects,
            GitStatusResponse { status, .. } => {
                self.git_statuses.insert(status.cwd.clone(), *status);
                return Ok(None);
            }
            GitDiffResponse {
                cwd,
                path,
                unified_diff,
                ..
            } => {
                self.git_diffs.insert((cwd, path), unified_diff);
                return Ok(None);
            }
            ModelsSnapshot { models, .. } => h.models_by_provider = models,
            ProviderModelsSnapshot { catalogs, .. } => h.provider_catalogs = catalogs,
            QuotaReport { mut snapshots, .. } => {
                orbit_protocol::canonicalize_provider_quotas(&mut snapshots);
                h.quotas = snapshots;
            }
            PendingPermissionsSnapshot { permissions, .. } => h.pending_permissions = permissions,
            ComposerDraftUpdated { draft } => {
                let scope = draft.scope_key.clone();
                let stale = self
                    .synced_composer_drafts
                    .get(&scope)
                    .is_some_and(|prev| draft.revision > 0 && draft.revision <= prev.revision);
                if !stale {
                    if draft.text.is_empty() && draft.config.is_none() {
                        self.synced_composer_drafts.remove(&scope);
                    } else {
                        self.synced_composer_drafts.insert(scope.clone(), *draft);
                    }
                    return Ok(Some(format!("draft:{scope}")));
                }
                return Ok(None);
            }
            ComposerDraftsSnapshot { drafts } => {
                self.synced_composer_drafts.clear();
                for draft in drafts {
                    self.synced_composer_drafts
                        .insert(draft.scope_key.clone(), draft);
                }
                return Ok(Some("draft:*".to_string()));
            }
            ConditionalTimersSnapshot { timers, .. } => h.conditional_timers = timers,
            ConditionalTimerCreated { timer, .. } | ConditionalTimerUpdated { timer, .. } => {
                if let Some(slot) = h
                    .conditional_timers
                    .iter_mut()
                    .find(|existing| existing.timer_id == timer.timer_id)
                {
                    *slot = *timer;
                } else {
                    h.conditional_timers.insert(0, *timer);
                }
            }
            ProviderSubagentsSnapshot {
                parent_agent_id,
                subagents,
                ..
            } => {
                h.provider_subagents.insert(parent_agent_id, subagents);
            }
            ProviderSubagentUpdated { subagent } => {
                let list = h
                    .provider_subagents
                    .entry(subagent.parent_agent_id.clone())
                    .or_default();
                if let Some(slot) = list
                    .iter_mut()
                    .find(|existing| existing.subagent_id == subagent.subagent_id)
                {
                    *slot = *subagent;
                } else {
                    list.push(*subagent);
                }
            }
            GoalRunsSnapshot { goals, .. } => h.goal_runs = goals,
            GoalRunUpdated { goal, .. } | GoalRunEvent { goal } => {
                if let Some(slot) = h
                    .goal_runs
                    .iter_mut()
                    .find(|existing| existing.goal_id == goal.goal_id)
                {
                    *slot = *goal;
                } else {
                    h.goal_runs.insert(0, *goal);
                }
            }
            TaskRoutingPolicySnapshot {
                policy,
                effective_routes,
                ready_provider_count,
                distinct_family_count,
                ..
            } => {
                h.task_routing_policy = Some(*policy);
                h.effective_task_routes = effective_routes;
                h.routing_ready_provider_count = ready_provider_count;
                h.routing_distinct_family_count = distinct_family_count;
            }
            AcpAgentsSnapshot { agents, .. } => {
                let acp = orbit_protocol::ProviderKind::Acp;
                let providers = &mut h.host.available_providers;
                if agents.iter().any(|a| a.installed && a.spec.enabled) {
                    if !providers.contains(&acp) {
                        providers.push(acp);
                    }
                } else {
                    providers.retain(|p| *p != acp);
                }
                h.acp_agents = agents;
            }
            AccountSlotsSnapshot {
                slots,
                capabilities,
                policy,
                active_failovers,
                ..
            } => {
                h.account_slots = slots;
                h.account_capabilities = capabilities;
                h.account_failover_policy = policy;
                h.active_failovers = active_failovers;
            }
            AccountSlotCreated { slot, .. } => {
                h.account_slots
                    .retain(|s| !(s.provider == slot.provider && s.slot_id == slot.slot_id));
                h.account_slots.push(*slot);
            }
            ConversationAccountSwitched { state: fstate, .. }
            | ConversationFailoverUpdated { state: fstate, .. } => {
                h.active_failovers.retain(|f| f.agent_id != fstate.agent_id);
                if fstate.status != orbit_protocol::ConversationFailoverStatus::Idle {
                    h.active_failovers.push(*fstate);
                }
            }
            AccountLoginSessionUpdated { session, .. } => {
                h.active_account_logins
                    .retain(|s| s.session_id != session.session_id);
                h.active_account_logins.push(*session);
                if h.active_account_logins.len() > 8 {
                    let excess = h.active_account_logins.len() - 8;
                    h.active_account_logins.drain(0..excess);
                }
            }
            DirectoryEntriesResponse {
                current_path,
                parent_path,
                entries,
                ..
            } => {
                h.directory_listing = Some(DirectoryListingView {
                    current_path,
                    parent_path,
                    entries,
                })
            }
            TimelineLive { event } => {
                changed.clone_from(&event.agent_id);
                let timeline = self.timelines.entry(changed.clone()).or_default();
                if event.epoch < timeline.epoch {
                    return Ok(None);
                }
                if let TimelinePayload::StatusChanged { ref status } = event.payload
                    && let Some(card) = h.agents.iter_mut().find(|a| a.agent_id == changed)
                {
                    apply_live_status_to_card(card, status);
                }
                timeline.insert(*event);
            }
            TimelineCatchup {
                agent_id,
                events,
                outline_prompts,
                has_older_history,
                ..
            } => {
                let timeline = self.timelines.entry(agent_id.clone()).or_default();
                if timeline.is_stale_page(&events) {
                    return Ok(None);
                }
                let prev_epoch = timeline.epoch;
                let prev_first_seq = timeline.events.first_key_value().map(|(seq, _)| *seq);
                let mut min_incoming_seq: Option<u64> = None;
                for event in events {
                    let event_seq = event.seq;
                    let event_epoch = event.epoch;
                    if event_epoch > timeline.epoch {
                        min_incoming_seq = None;
                    }
                    timeline.insert(event);
                    if event_epoch >= timeline.epoch && event_seq > 0 {
                        min_incoming_seq =
                            Some(min_incoming_seq.map_or(event_seq, |min_s| min_s.min(event_seq)));
                    }
                }
                if !outline_prompts.is_empty() {
                    timeline.outline = outline_prompts;
                }
                let epoch_reset = timeline.epoch != prev_epoch;
                let covers_oldest_or_empty = prev_first_seq.is_none()
                    || min_incoming_seq
                        .is_some_and(|min_seq| prev_first_seq.is_none_or(|first| min_seq <= first));
                if has_older_history || epoch_reset || covers_oldest_or_empty {
                    timeline.older = has_older_history;
                }
                changed = agent_id;
            }
            TimelineHistoryPage {
                agent_id,
                events,
                has_more_older,
                ..
            } => {
                let timeline = self.timelines.entry(agent_id.clone()).or_default();
                if timeline.is_stale_page(&events) {
                    return Ok(None);
                }
                for event in events {
                    timeline.insert(event);
                }
                timeline.older = has_more_older;
                changed = agent_id;
            }
            AgentRewound { agent, events, .. } => {
                changed.clone_from(&agent.agent_id);
                self.timeline_epochs
                    .insert(changed.clone(), agent.timeline_epoch);
                let mut timeline = Timeline::default();
                for event in events {
                    timeline.insert(event);
                }
                self.timelines.insert(changed.clone(), timeline);
                h.agents.retain(|a| a.agent_id != changed);
                h.agents
                    .push(project_agent_card(&agent, 0, false, false, false, false));
            }
            _ => return Ok(None),
        }
        reconcile_agent_runtime_flags(h);
        h.revision += 1;
        h.host.agent_count = h.agents.len() as u32;
        h.host.workspace_count = h.workspaces.len() as u32;
        h.host.pending_approval_count = h.pending_permissions.len() as u32;
        Ok(Some(changed))
    }
}

fn agent_card_is_active_subagent(card: &AgentCardView) -> bool {
    card.status.is_foreground_busy()
        || matches!(
            card.status,
            AgentStatus::Initializing | AgentStatus::AwaitingPermission { .. }
        )
        || card.status.is_waiting()
        || card.has_pending_async_work
}

fn apply_live_status_to_card(card: &mut AgentCardView, status: &AgentStatus) {
    card.status = status.clone();
    if !status.is_foreground_busy() {
        card.foreground_phase = None;
    } else if card.foreground_phase.is_none() {
        card.foreground_phase = Some(orbit_protocol::ForegroundTurnPhase::Working);
    }
    if matches!(
        status,
        AgentStatus::Idle | AgentStatus::Closed | AgentStatus::Error { .. }
    ) {
        card.waiting_on = None;
    } else if let AgentStatus::Waiting { waiting_on, .. } = status {
        card.waiting_on = (!waiting_on.is_empty()).then_some(*waiting_on);
    }
    orbit_client_core::viewmodel::reconcile_agent_card_activity(
        card,
        card.has_pending_async_work,
        card.has_running_subagents,
        card.has_armed_timers,
        card.waiting_on.is_some_and(|w| w.goals > 0),
    );
}

fn reconcile_agent_runtime_flags(h: &mut HostDetailView) {
    let host_id = h.host.host_id.clone();
    let armed_timer_agents: HashSet<&str> = h
        .conditional_timers
        .iter()
        .filter(|t| t.state.is_armed())
        .map(|t| t.agent_id.as_str())
        .collect();

    let mut active_parents: HashSet<(String, String)> = HashSet::new();
    let mut parent_by_agent: HashMap<(String, String), (String, String)> = HashMap::new();
    for ag in &h.agents {
        if ag.archived_at_rfc3339.is_some() {
            continue;
        }
        if let Some(pid) = ag
            .parent_agent_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let target_host = ag
                .parent_host_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(host_id.as_str());
            parent_by_agent.insert(
                (host_id.clone(), ag.agent_id.clone()),
                (target_host.to_string(), pid.to_string()),
            );
            if agent_card_is_active_subagent(ag) {
                active_parents.insert((target_host.to_string(), pid.to_string()));
            }
        }
    }
    for (parent_agent_id, subs) in &h.provider_subagents {
        let parent_inactive = h
            .agents
            .iter()
            .find(|ag| &ag.agent_id == parent_agent_id)
            .is_some_and(|ag| {
                ag.archived_at_rfc3339.is_some()
                    || matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. })
            });
        if !parent_inactive
            && subs
                .iter()
                .any(|ps| ps.status == ProviderSubagentStatus::Running)
        {
            active_parents.insert((host_id.clone(), parent_agent_id.clone()));
        }
    }
    let active_ancestors = subagents::propagate_active_ancestors(active_parents, &parent_by_agent);

    let active_goal_agents: HashSet<&str> = h
        .goal_runs
        .iter()
        .filter(|g| {
            matches!(
                g.status,
                orbit_protocol::GoalStatus::Running | orbit_protocol::GoalStatus::Verifying
            )
        })
        .map(|g| g.agent_id.as_str())
        .collect();

    for ag in &mut h.agents {
        let has_running_sub = active_ancestors.contains(&(host_id.clone(), ag.agent_id.clone()));
        let has_armed_timer = armed_timer_agents.contains(ag.agent_id.as_str());
        let has_active_goal = active_goal_agents.contains(ag.agent_id.as_str());
        let raw_pending = ag.has_pending_async_work;
        orbit_client_core::viewmodel::reconcile_agent_card_activity(
            ag,
            raw_pending,
            has_running_sub,
            has_armed_timer,
            has_active_goal,
        );
        if ag.has_pending_async_work
            && !matches!(
                ag.attention,
                orbit_protocol::AttentionState::ManualUnread
                    | orbit_protocol::AttentionState::Error
                    | orbit_protocol::AttentionState::Permission
            )
        {
            ag.is_unread = false;
        }
    }
}
