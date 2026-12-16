//! One host's in-memory replica. JS owns the socket and encrypted IndexedDB transactions.
#[cfg(test)]
use std::cell::Cell;
use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap, HashSet};

use orbit_client_core::{catalog, contract, personal_agent, stage, subagents, viewmodel::*};
use orbit_crypto::PairingOffer;
use orbit_protocol::{
    AgentStatus, PROTOCOL_VERSION, ProviderSubagentStatus, TimelineEvent, TimelineOutlinePrompt,
    TimelinePayload, WireMessage,
};
use wasm_bindgen::prelude::*;

use super::{error, from_js, js};

#[derive(Default)]
struct Timeline {
    events: BTreeMap<u64, TimelineEvent>,
    epoch: u32,
    outline: Vec<TimelineOutlinePrompt>,
    older: bool,
}

impl Timeline {
    // Empty pages still carry pagination metadata and have no event epoch.
    fn is_stale_page(&self, events: &[TimelineEvent]) -> bool {
        !events.is_empty() && events.iter().all(|event| event.epoch < self.epoch)
    }

    fn insert(&mut self, event: TimelineEvent) {
        if event.epoch < self.epoch {
            return;
        }
        if event.epoch > self.epoch {
            self.events.clear();
            self.outline.clear();
            self.older = false;
            self.epoch = event.epoch;
        }
        self.events.insert(event.seq, event);
    }
}

struct CachedStage {
    revision: u64,
    stage: stage::AgentStageView,
    active_turn_key: Option<String>,
}

#[wasm_bindgen]
pub struct WasmHost {
    detail: HostDetailView,
    timelines: HashMap<String, Timeline>,
    // Summary revisions can change without changing the epoch of retained events.
    timeline_epochs: HashMap<String, u64>,
    git_statuses: HashMap<String, orbit_protocol::GitStatusSnapshot>,
    git_diffs: HashMap<(String, Option<String>), String>,
    synced_composer_drafts: HashMap<String, orbit_protocol::ComposerDraftState>,
    stage_cache: RefCell<HashMap<String, CachedStage>>,
    #[cfg(test)]
    projection_count: Cell<usize>,
}

#[wasm_bindgen]
impl WasmHost {
    #[wasm_bindgen(constructor)]
    pub fn new(profile: JsValue, cached: JsValue) -> Result<Self, JsError> {
        let offer: PairingOffer = from_js(profile)?;
        let mut detail = if cached.is_null() || cached.is_undefined() {
            HostDetailView::default()
        } else {
            from_js(cached)?
        };
        detail.host = HostCardView {
            host_id: offer.host_id,
            display_name: offer.hostname.clone(),
            hostname: offer.hostname,
            daemon_pubkey_b64: offer.daemon_pubkey_b64,
            direct_endpoints: offer.direct_endpoints,
            relay_url: offer.relay_url,
            client_protocol_version: PROTOCOL_VERSION,
            ..Default::default()
        };
        Ok(Self {
            detail,
            timelines: HashMap::new(),
            timeline_epochs: HashMap::new(),
            git_statuses: HashMap::new(),
            git_diffs: HashMap::new(),
            synced_composer_drafts: HashMap::new(),
            stage_cache: RefCell::new(HashMap::new()),
            #[cfg(test)]
            projection_count: Cell::new(0),
        })
    }

    pub fn synced_composer_draft(&self, scope_key: &str) -> Result<JsValue, JsError> {
        js(&self.synced_composer_drafts.get(scope_key.trim()))
    }

    pub fn list_synced_composer_drafts(&self) -> Result<JsValue, JsError> {
        let mut out: Vec<&orbit_protocol::ComposerDraftState> =
            self.synced_composer_drafts.values().collect();
        out.sort_by_key(|d| d.revision);
        js(&out)
    }

    pub fn git_review(&self, cwd: String, path: Option<String>) -> Result<JsValue, JsError> {
        let raw = self
            .git_diffs
            .get(&(cwd.clone(), path.clone()))
            .map_or("", String::as_str);
        js(&project_git_review(
            self.detail.revision,
            &self.detail.host.host_id,
            &cwd,
            path.as_deref(),
            raw,
            self.git_statuses.get(&cwd).cloned(),
        ))
    }
    pub fn snapshot(&self) -> Result<JsValue, JsError> {
        js(&self.detail)
    }
    pub fn card(&self) -> Result<JsValue, JsError> {
        js(&self.detail.host)
    }
    pub fn connection(&mut self, state: JsValue, message: Option<String>) -> Result<(), JsError> {
        self.detail.host.connection_state = from_js(state)?;
        self.detail.host.last_error = message;
        self.detail.revision += 1;
        Ok(())
    }

    /// Returns the affected conversation, an empty string for host metadata, or null for a pure RPC response.
    pub fn receive(&mut self, json: &str) -> Result<Option<String>, JsError> {
        self.receive_wire(json).map_err(error)
    }

    pub fn cursor(&self, agent: &str) -> f64 {
        self.timelines
            .get(agent)
            .and_then(|t| t.events.last_key_value())
            .map_or(0., |(seq, _)| *seq as f64)
    }
    pub fn events(&self, agent: &str) -> Result<JsValue, JsError> {
        js(&self.event_list(agent))
    }
    pub fn stage(&self, agent_id: &str) -> Result<JsValue, JsError> {
        self.ensure_cached_stage(agent_id);
        let cache = self.stage_cache.borrow();
        if let Some(entry) = cache.get(agent_id) {
            js(&entry.stage)
        } else {
            drop(cache);
            js(&self.project_stage(agent_id))
        }
    }

    pub fn stage_delta(
        &self,
        agent: &str,
        since_revision: f64,
        tail_limit: Option<u32>,
    ) -> Result<JsValue, JsError> {
        js(&self.compute_stage_delta(agent, since_revision, tail_limit))
    }

    pub fn timeline(&self, agent_id: &str) -> Result<JsValue, JsError> {
        let agent = self.detail.agents.iter().find(|a| a.agent_id == agent_id);
        let items =
            project_timeline_items(&self.event_list(agent_id), agent.map(|a| a.cwd.as_str()));
        js(
            &serde_json::json!({"host_id":self.detail.host.host_id,"agent":agent,"items":items,"revision":self.detail.revision}),
        )
    }
    pub fn oldest(&self, agent: &str) -> f64 {
        self.timelines
            .get(agent)
            .filter(|t| t.older)
            .and_then(|t| t.events.first_key_value())
            .map_or(0., |(seq, _)| *seq as f64)
    }
}

impl WasmHost {
    fn receive_wire(&mut self, json: &str) -> Result<Option<String>, String> {
        use WireMessage::*;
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

    fn ensure_cached_stage(&self, agent_id: &str) {
        let rev = self.detail.revision;
        if self
            .stage_cache
            .borrow()
            .get(agent_id)
            .is_some_and(|entry| entry.revision == rev)
        {
            return;
        }
        let stage = self.project_stage(agent_id);
        let active_turn_key = stage::resolve_active_turn_key(
            &stage.turns,
            stage.agent.as_ref(),
            &stage.pending_permissions,
            &stage.pending_questions,
        );
        let mut cache = self.stage_cache.borrow_mut();
        if cache.len() >= 32 && !cache.contains_key(agent_id) {
            cache.retain(|_, entry| entry.revision == rev);
        }
        cache.insert(
            agent_id.to_string(),
            CachedStage {
                revision: rev,
                stage,
                active_turn_key,
            },
        );
    }

    fn compute_stage_delta(
        &self,
        agent: &str,
        since_revision: f64,
        tail_limit: Option<u32>,
    ) -> stage::AgentStageDeltaView {
        let rev = self.detail.revision;
        let oldest = self
            .timelines
            .get(agent)
            .and_then(|t| t.events.first_key_value())
            .map_or(0, |(seq, _)| *seq);
        let current = since_revision == rev as f64 && since_revision != 0.0;
        if current {
            let cached_meta = self.stage_cache.borrow().get(agent).and_then(|entry| {
                (entry.revision == rev).then(|| {
                    (
                        entry.stage.turns.len() as u32,
                        entry.stage.latest_seq,
                        entry.active_turn_key.clone(),
                    )
                })
            });
            let (count, latest_seq, active_turn_key) = if let Some(meta) = cached_meta {
                meta
            } else if self
                .timelines
                .get(agent)
                .is_none_or(|timeline| timeline.events.is_empty())
            {
                (0, 0, None)
            } else {
                self.ensure_cached_stage(agent);
                self.stage_cache
                    .borrow()
                    .get(agent)
                    .map(|entry| {
                        (
                            entry.stage.turns.len() as u32,
                            entry.stage.latest_seq,
                            entry.active_turn_key.clone(),
                        )
                    })
                    .unwrap_or((0, self.cursor(agent) as u64, None))
            };
            return stage::AgentStageDeltaView {
                revision: rev,
                host_id: self.detail.host.host_id.clone(),
                agent: self
                    .detail
                    .agents
                    .iter()
                    .find(|a| a.agent_id == agent)
                    .cloned(),
                replace_from_turn_index: count,
                window_start_turn_index: count,
                changed_turns: Vec::new(),
                total_turn_count: count,
                pending_permissions: Vec::new(),
                pending_questions: Vec::new(),
                pending_plan_approval: None,
                session_turn_diffs: Vec::new(),
                insights: Default::default(),
                latest_seq,
                reset: false,
                aux_revision: rev,
                aux_unchanged: true,
                has_older_turns: false,
                has_older_history: self.oldest(agent) > 0.,
                oldest_loaded_seq: oldest,
                active_turn_key,
            };
        }

        self.ensure_cached_stage(agent);
        let cache = self.stage_cache.borrow();
        if let Some(entry) = cache.get(agent) {
            let stage = &entry.stage;
            let count = stage.turns.len() as u32;
            let start = count.saturating_sub(tail_limit.filter(|n| *n > 0).unwrap_or(count));
            stage::AgentStageDeltaView {
                revision: stage.revision,
                host_id: stage.host_id.clone(),
                agent: stage.agent.clone(),
                replace_from_turn_index: start,
                window_start_turn_index: start,
                changed_turns: stage.turns[start as usize..].to_vec(),
                total_turn_count: count,
                pending_permissions: stage.pending_permissions.clone(),
                pending_questions: stage.pending_questions.clone(),
                pending_plan_approval: stage.pending_plan_approval.clone(),
                session_turn_diffs: stage.session_turn_diffs.clone(),
                insights: stage.insights.clone(),
                latest_seq: stage.latest_seq,
                reset: true,
                aux_revision: stage.revision,
                aux_unchanged: false,
                has_older_turns: start > 0,
                has_older_history: self.oldest(agent) > 0.,
                oldest_loaded_seq: oldest,
                active_turn_key: entry.active_turn_key.clone(),
            }
        } else {
            stage::AgentStageDeltaView {
                revision: rev,
                host_id: self.detail.host.host_id.clone(),
                agent: None,
                replace_from_turn_index: 0,
                window_start_turn_index: 0,
                changed_turns: Vec::new(),
                total_turn_count: 0,
                pending_permissions: Vec::new(),
                pending_questions: Vec::new(),
                pending_plan_approval: None,
                session_turn_diffs: Vec::new(),
                insights: Default::default(),
                latest_seq: 0,
                reset: true,
                aux_revision: rev,
                aux_unchanged: false,
                has_older_turns: false,
                has_older_history: false,
                oldest_loaded_seq: oldest,
                active_turn_key: None,
            }
        }
    }

    fn project_stage(&self, agent_id: &str) -> stage::AgentStageView {
        #[cfg(test)]
        self.projection_count.set(self.projection_count.get() + 1);
        let agent = self.detail.agents.iter().find(|a| a.agent_id == agent_id);
        let cwd = agent.map(|a| a.cwd.as_str());
        let items = project_timeline_items(&self.event_list(agent_id), cwd);
        let subs = self
            .detail
            .provider_subagents
            .get(agent_id)
            .map_or(&[][..], Vec::as_slice);
        let (
            pending_permissions,
            pending_questions,
            pending_plan_approval,
            session_turn_diffs,
            mut insights,
        ) = stage::collect_stage_auxiliary_state(&items, cwd, agent, &self.detail.agents, subs);
        let fleet_nodes: Vec<subagents::FleetAgentNodeRef> = self
            .detail
            .agents
            .iter()
            .map(|ag| subagents::FleetAgentNodeRef {
                host_id: self.detail.host.host_id.clone(),
                host_name: self.detail.host.display_name.clone(),
                agent: ag.clone(),
            })
            .collect();
        let root_title = agent.map_or(agent_id, |a| a.title.as_str());
        insights.apply_fleet_subagent_lineage(
            &self.detail.host.host_id,
            agent_id,
            root_title,
            &fleet_nodes,
        );
        if let Some(t) = self.timelines.get(agent_id) {
            insights.merge_outline(&t.outline);
        }
        let split_finish_reports = agent.is_some_and(|a| {
            a.labels
                .get(orbit_protocol::LABEL_AGENT_ROLE)
                .map(|r| r.trim().to_ascii_lowercase())
                .is_some_and(|r| {
                    matches!(r.as_str(), "personal_router" | "router" | "chief_of_staff")
                })
                || a.handle
                    .as_deref()
                    .is_some_and(|h| h.trim().eq_ignore_ascii_case("router"))
        });
        stage::AgentStageView {
            host_id: self.detail.host.host_id.clone(),
            revision: self.detail.revision,
            agent: agent.cloned(),
            turns: stage::process_timeline_turns_slice_with_options(
                &items,
                0,
                0,
                cwd,
                split_finish_reports,
            )
            .turns,
            latest_seq: self.cursor(agent_id) as u64,
            pending_permissions,
            pending_questions,
            pending_plan_approval,
            session_turn_diffs,
            insights,
        }
    }

    fn event_list(&self, agent: &str) -> Vec<TimelineEvent> {
        self.timelines
            .get(agent)
            .map(|t| t.events.values().cloned().collect())
            .unwrap_or_default()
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

#[wasm_bindgen]
pub fn resolve_model_selection(req: JsValue, live: JsValue) -> Result<JsValue, JsError> {
    let req: contract::ModelSelectionRequest = from_js(req)?;
    let catalogs = catalog::effective_provider_catalogs(&from_js::<Vec<_>>(live)?);
    js(&catalog::resolve_model_selection(
        &catalogs,
        req.provider,
        req.desired_model.as_deref(),
        req.desired_effort,
    ))
}

#[wasm_bindgen]
pub fn get_personal_agent_briefing(
    hosts: JsValue,
    primary_router_host_id: Option<String>,
    now_ms: Option<f64>,
) -> Result<JsValue, JsError> {
    let details: Vec<HostDetailView> = from_js(hosts)?;
    let empty_read = HashMap::new();
    let empty_previews = HashMap::new();
    let inputs: Vec<personal_agent::BriefingHostInput<'_>> = details
        .iter()
        .map(|d| personal_agent::BriefingHostInput {
            host_id: d.host.host_id.as_str(),
            host_name: d.host.display_name.as_str(),
            online: matches!(
                d.host.connection_state,
                HostConnectionState::OnlineDirect | HostConnectionState::OnlineRelay
            ),
            agents: d.agents.as_slice(),
            pending_permissions: d.pending_permissions.as_slice(),
            conditional_timers: d.conditional_timers.as_slice(),
            goal_runs: d.goal_runs.as_slice(),
            agent_read_at_ms: &empty_read,
            step_previews: &empty_previews,
        })
        .collect();
    let now = now_ms
        .filter(|v| v.is_finite() && *v > 0.0)
        .map(|v| v as i64)
        .unwrap_or(0);
    js(&personal_agent::build_personal_agent_briefing(
        &inputs,
        primary_router_host_id.as_deref(),
        now,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn test_host() -> WasmHost {
        let mut detail = HostDetailView::default();
        detail.host.host_id = "host_1".into();
        detail.host.display_name = "dev".into();
        detail.host.hostname = "dev".into();
        WasmHost {
            detail,
            timelines: HashMap::new(),
            timeline_epochs: HashMap::new(),
            git_statuses: HashMap::new(),
            git_diffs: HashMap::new(),
            synced_composer_drafts: HashMap::new(),
            stage_cache: RefCell::new(HashMap::new()),
            projection_count: Cell::new(0),
        }
    }

    fn send(host: &mut WasmHost, value: serde_json::Value) -> Option<String> {
        let raw = serde_json::to_string(&value).expect("serialize wire json");
        host.receive_wire(&raw).expect("receive wire message")
    }

    fn user_prompt_event(agent_id: &str, seq: u64, epoch: u32, text: &str) -> serde_json::Value {
        json!({
            "seq": seq,
            "epoch": epoch,
            "agent_id": agent_id,
            "timestamp": "2026-12-09T09:00:00Z",
            "payload": {
                "type": "user_prompt",
                "message_id": format!("msg_{seq}"),
                "text": text
            }
        })
    }

    #[test]
    fn agent_deleted_cleans_all_per_agent_maps_and_pending_approval_count() {
        let mut host = test_host();

        send(
            &mut host,
            json!({
                "op": "pending_permissions_snapshot",
                "request_id": "00000000-0000-0000-0000-000000000001",
                "permissions": [
                    {
                        "agent_id": "ag_del",
                        "agent_title": "To Delete",
                        "workspace_id": "ws_1",
                        "request_id": "perm_1",
                        "title": "Run shell",
                        "detail": { "kind": "shell", "command": "ls", "cwd": null, "exit_code": null, "output_preview": null },
                        "allowed_decisions": ["allow", "deny"],
                        "created_at": "2026-12-09T09:00:00Z"
                    },
                    {
                        "agent_id": "ag_keep",
                        "agent_title": "To Keep",
                        "workspace_id": "ws_1",
                        "request_id": "perm_2",
                        "title": "Run tests",
                        "detail": { "kind": "shell", "command": "cargo test", "cwd": null, "exit_code": null, "output_preview": null },
                        "allowed_decisions": ["allow", "deny"],
                        "created_at": "2026-12-09T09:00:00Z"
                    }
                ]
            }),
        );
        send(
            &mut host,
            json!({
                "op": "goal_runs_snapshot",
                "request_id": "00000000-0000-0000-0000-000000000002",
                "goals": [
                    {
                        "goal_id": "goal_del",
                        "agent_id": "ag_del",
                        "workspace_id": "ws_1",
                        "objective": "Ship",
                        "criteria": [],
                        "verify_command": null,
                        "max_iterations": 3,
                        "current_iteration": 0,
                        "max_duration_secs": 300,
                        "status": "running",
                        "last_verify_exit_code": null,
                        "last_verify_output": null,
                        "consecutive_identical_failures": 0,
                        "pause_reason": null,
                        "paused_by_user": false,
                        "active_duration_secs": 0,
                        "started_at_ms": 1,
                        "updated_at_ms": 1,
                        "finished_at_ms": null
                    },
                    {
                        "goal_id": "goal_keep",
                        "agent_id": "ag_keep",
                        "workspace_id": "ws_1",
                        "objective": "Verify",
                        "criteria": [],
                        "verify_command": null,
                        "max_iterations": 3,
                        "current_iteration": 0,
                        "max_duration_secs": 300,
                        "status": "running",
                        "last_verify_exit_code": null,
                        "last_verify_output": null,
                        "consecutive_identical_failures": 0,
                        "pause_reason": null,
                        "paused_by_user": false,
                        "active_duration_secs": 0,
                        "started_at_ms": 1,
                        "updated_at_ms": 1,
                        "finished_at_ms": null
                    }
                ]
            }),
        );
        send(
            &mut host,
            json!({
                "op": "conversation_failover_updated",
                "state": {
                    "agent_id": "ag_del",
                    "provider": "claude_code",
                    "status": "switching",
                    "updated_at": "2026-12-09T09:00:00Z"
                }
            }),
        );
        send(
            &mut host,
            json!({
                "op": "timeline_catchup",
                "request_id": "00000000-0000-0000-0000-000000000004",
                "agent_id": "ag_del",
                "events": [user_prompt_event("ag_del", 1, 0, "hello")],
                "has_more": false,
                "has_older_history": false
            }),
        );
        // Populate stage cache before deletion.
        let _ = host.compute_stage_delta("ag_del", 0.0, None);
        assert!(host.stage_cache.borrow().contains_key("ag_del"));
        assert_eq!(host.detail.host.pending_approval_count, 2);

        send(
            &mut host,
            json!({
                "op": "agent_deleted",
                "agent_id": "ag_del"
            }),
        );

        assert_eq!(host.detail.pending_permissions.len(), 1);
        assert_eq!(host.detail.pending_permissions[0].agent_id, "ag_keep");
        assert_eq!(host.detail.host.pending_approval_count, 1);
        assert_eq!(host.detail.goal_runs.len(), 1);
        assert_eq!(host.detail.goal_runs[0].agent_id, "ag_keep");
        assert!(host.detail.active_failovers.is_empty());
        assert!(!host.timelines.contains_key("ag_del"));
        assert!(!host.stage_cache.borrow().contains_key("ag_del"));
    }

    #[test]
    fn timeline_catchup_transitions_older_accurately() {
        let mut host = test_host();

        // Tail catchup sets `older = true`.
        send(
            &mut host,
            json!({
                "op": "timeline_catchup",
                "request_id": "00000000-0000-0000-0000-000000000010",
                "agent_id": "ag_1",
                "events": [user_prompt_event("ag_1", 10, 0, "tail")],
                "has_more": false,
                "has_older_history": true
            }),
        );
        assert_eq!(host.oldest("ag_1"), 10.0);

        // Pure forward incremental catchup (newer seq > 10) preserves `older = true`.
        send(
            &mut host,
            json!({
                "op": "timeline_catchup",
                "request_id": "00000000-0000-0000-0000-000000000011",
                "agent_id": "ag_1",
                "events": [user_prompt_event("ag_1", 11, 0, "incremental")],
                "has_more": false,
                "has_older_history": false
            }),
        );
        assert_eq!(host.oldest("ag_1"), 10.0);

        // Full / prepend catchup covering <= earliest loaded seq transitions `older` back to false.
        send(
            &mut host,
            json!({
                "op": "timeline_catchup",
                "request_id": "00000000-0000-0000-0000-000000000012",
                "agent_id": "ag_1",
                "events": [
                    user_prompt_event("ag_1", 1, 0, "first"),
                    user_prompt_event("ag_1", 10, 0, "tail")
                ],
                "has_more": false,
                "has_older_history": false
            }),
        );
        assert_eq!(host.oldest("ag_1"), 0.0);

        // Re-latch `older = true`, then verify epoch bump with `has_older_history = false` clears it.
        send(
            &mut host,
            json!({
                "op": "timeline_catchup",
                "request_id": "00000000-0000-0000-0000-000000000013",
                "agent_id": "ag_1",
                "events": [user_prompt_event("ag_1", 20, 0, "tail2")],
                "has_more": false,
                "has_older_history": true
            }),
        );
        assert!(host.oldest("ag_1") > 0.0);
        send(
            &mut host,
            json!({
                "op": "timeline_catchup",
                "request_id": "00000000-0000-0000-0000-000000000014",
                "agent_id": "ag_1",
                "events": [user_prompt_event("ag_1", 5, 1, "new epoch")],
                "has_more": false,
                "has_older_history": false
            }),
        );
        assert_eq!(host.oldest("ag_1"), 0.0);
    }

    #[test]
    fn snapshot_after_missed_rewind_drops_pre_rewind_turns_even_if_newer_events_exist() {
        let mut host = test_host();
        let snapshot = |timeline_epoch, latest_seq| {
            json!({
                "op": "agents_snapshot",
                "request_id": "00000000-0000-0000-0000-000000000010",
                "agents": [{
                    "agent_id": "ag_1", "workspace_id": "ws_1", "cwd": "/tmp/demo",
                    "title": "Demo", "provider": "codex", "mode": "default",
                    "status": { "state": "idle" }, "latest_seq": latest_seq,
                    "timeline_epoch": timeline_epoch,
                    "created_at": "2026-12-09T09:00:00Z", "updated_at": "2026-12-09T09:00:00Z"
                }]
            })
        };
        send(&mut host, snapshot(1, 10));
        send(
            &mut host,
            json!({
                "op": "timeline_live", "event": user_prompt_event("ag_1", 10, 0, "old")
            }),
        );
        send(&mut host, snapshot(1, 10));
        assert_eq!(host.cursor("ag_1"), 10.0);
        host.ensure_cached_stage("ag_1");
        send(&mut host, snapshot(2, 12));
        assert_eq!(host.cursor("ag_1"), 0.0);
        assert!(host.event_list("ag_1").is_empty());
        assert!(!host.stage_cache.borrow().contains_key("ag_1"));
    }

    #[test]
    fn stale_timeline_messages_leave_current_epoch_and_stage_unchanged() {
        let mut host = test_host();
        send(
            &mut host,
            json!({
                "op": "agent_updated",
                "agent": {
                    "agent_id": "ag_1", "workspace_id": "ws_1", "cwd": "/tmp/demo",
                    "title": "Demo", "provider": "codex", "mode": "default",
                    "status": { "state": "idle" }, "latest_seq": 10, "timeline_epoch": 1,
                    "created_at": "2026-12-09T09:00:00Z", "updated_at": "2026-12-09T09:00:00Z"
                }
            }),
        );
        let catchup = |epoch, text| {
            json!({
                "op": "timeline_catchup",
                "request_id": "00000000-0000-0000-0000-000000000010",
                "agent_id": "ag_1",
                "events": [user_prompt_event("ag_1", 10, epoch, text)],
                "outline_prompts": [{"seq": 10, "preview": text}],
                "has_more": false,
                "has_older_history": true
            })
        };
        send(&mut host, catchup(1, "current branch"));
        let revision = host.detail.revision;
        let stage = host.compute_stage_delta("ag_1", 0.0, None);
        assert!(stage.has_older_history);

        let stale_live = json!({
            "op": "timeline_live",
            "event": {
                "seq": 11,
                "epoch": 0,
                "agent_id": "ag_1",
                "timestamp": "2026-12-09T09:00:00Z",
                "payload": {
                    "type": "status_changed",
                    "status": { "state": "running", "turn_id": "old_turn" }
                }
            }
        });
        let live_change = send(&mut host, stale_live);

        let catchup_change = send(&mut host, catchup(0, "discarded branch"));

        let history_page = |epoch| {
            json!({
                "op": "timeline_history_page",
                "request_id": "00000000-0000-0000-0000-000000000011",
                "agent_id": "ag_1",
                "events": [user_prompt_event("ag_1", 1, epoch, "first prompt")],
                "has_more_older": false
            })
        };
        let history_change = send(&mut host, history_page(0));
        assert_eq!(
            (
                &host.detail.agents[0].status,
                host.timelines["ag_1"].outline[0].preview.as_str(),
                host.oldest("ag_1"),
            ),
            (&AgentStatus::Idle, "current branch", 10.0)
        );
        assert_eq!(
            (live_change, catchup_change, history_change),
            (None, None, None)
        );
        assert_eq!(host.cursor("ag_1"), 10.0);
        assert_eq!(host.detail.revision, revision);
        assert_eq!(host.projection_count.get(), 1);

        assert_eq!(send(&mut host, history_page(1)).as_deref(), Some("ag_1"));
        assert_eq!(host.oldest("ag_1"), 0.0);
        assert_eq!(host.event_list("ag_1").len(), 2);
    }

    #[test]
    fn stage_delta_fast_path_skips_reprojection_when_revision_unchanged() {
        let mut host = test_host();
        send(
            &mut host,
            json!({
                "op": "timeline_catchup",
                "request_id": "00000000-0000-0000-0000-000000000020",
                "agent_id": "ag_1",
                "events": [user_prompt_event("ag_1", 1, 0, "First prompt")],
                "has_more": false,
                "has_older_history": false
            }),
        );
        let rev1 = host.detail.revision;
        assert_eq!(host.projection_count.get(), 0);

        // Initial pull projects once and caches.
        let initial = host.compute_stage_delta("ag_1", 0.0, None);
        assert_eq!(host.projection_count.get(), 1);
        assert!(initial.reset);
        assert!(!initial.aux_unchanged);
        assert_eq!(initial.total_turn_count, 1);
        assert_eq!(initial.changed_turns.len(), 1);

        // Repeated pulls at the same revision hit the fast path with zero reprojection.
        let noop = host.compute_stage_delta("ag_1", rev1 as f64, None);
        assert_eq!(host.projection_count.get(), 1);
        assert!(!noop.reset);
        assert!(noop.aux_unchanged);
        assert!(noop.changed_turns.is_empty());
        assert_eq!(noop.total_turn_count, 1);
        assert_eq!(noop.replace_from_turn_index, 1);
        assert_eq!(noop.window_start_turn_index, 1);

        // Even an explicit full pull at the same revision reuses the cached projection.
        let cached_reset = host.compute_stage_delta("ag_1", 0.0, None);
        assert_eq!(host.projection_count.get(), 1);
        assert_eq!(cached_reset.changed_turns.len(), 1);

        // Advancing revision invalidates cache and recomputes once.
        send(
            &mut host,
            json!({
                "op": "timeline_live",
                "event": user_prompt_event("ag_1", 2, 0, "Second prompt")
            }),
        );
        let rev2 = host.detail.revision;
        assert!(rev2 > rev1);
        let updated = host.compute_stage_delta("ag_1", rev1 as f64, None);
        assert_eq!(host.projection_count.get(), 2);
        assert!(updated.reset);
        assert!(!updated.aux_unchanged);
        assert_eq!(updated.total_turn_count, 2);

        let noop2 = host.compute_stage_delta("ag_1", rev2 as f64, None);
        assert_eq!(host.projection_count.get(), 2);
        assert!(!noop2.reset);
        assert!(noop2.aux_unchanged);
        assert!(noop2.changed_turns.is_empty());
        assert_eq!(noop2.total_turn_count, 2);
    }
}
