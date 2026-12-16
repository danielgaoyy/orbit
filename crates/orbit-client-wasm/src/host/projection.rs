//! Stage projection and windowed delta generation for one host replica.
use super::*;

pub(super) struct CachedStage {
    revision: u64,
    pub(super) stage: stage::AgentStageView,
    active_turn_key: Option<String>,
}

impl WasmHost {
    pub(super) fn ensure_cached_stage(&self, agent_id: &str) {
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

    pub(super) fn compute_stage_delta(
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

    pub(super) fn project_stage(&self, agent_id: &str) -> stage::AgentStageView {
        #[cfg(test)]
        self.projection_count.set(self.projection_count.get() + 1);
        let agent = self.detail.agents.iter().find(|a| a.agent_id == agent_id);
        let cwd = agent.map(|a| a.cwd.as_str());
        let items = project_timeline_items_for_agent(
            &self.event_list(agent_id),
            agent,
            &self.detail.agents,
        );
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
            insights.prune_outline_seqs(&stage::collect_hidden_agent_message_seqs(&items));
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
}
