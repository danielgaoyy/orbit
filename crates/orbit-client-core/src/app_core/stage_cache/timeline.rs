//! Timeline read APIs over the per-host cached replica.

use super::*;

impl OrbitAppCore {
    pub fn agent_timeline(&self, host_id: &str, agent_id: &str) -> AgentTimelineView {
        let delta = self.agent_timeline_delta(host_id, agent_id, 0);
        AgentTimelineView {
            revision: delta.revision,
            host_id: delta.host_id,
            agent: delta.agent,
            items: delta.upserted_items,
        }
    }

    pub fn agent_timeline_delta(
        &self,
        host_id: &str,
        agent_id: &str,
        since_seq: u64,
    ) -> AgentTimelineDeltaView {
        let rev = self.revision.load(Ordering::SeqCst);
        // Hydrate from local SQLite replica OUTSIDE `self.hosts` locks.
        self.prehydrate_timeline_outside_lock(host_id, agent_id);
        let Ok(mut guard) = self.hosts.write() else {
            return AgentTimelineDeltaView {
                revision: rev,
                host_id: host_id.to_string(),
                agent: None,
                latest_seq: since_seq,
                upserted_items: Vec::new(),
                resolved_permissions: HashMap::new(),
                resolved_questions: HashMap::new(),
                reset: false,
            };
        };
        let has_running_subagents = agent_has_running_subagents(&guard, host_id, agent_id);
        let Some(host_state) = guard.get_mut(host_id) else {
            return AgentTimelineDeltaView {
                revision: rev,
                host_id: host_id.to_string(),
                agent: None,
                latest_seq: since_seq,
                upserted_items: Vec::new(),
                resolved_permissions: HashMap::new(),
                resolved_questions: HashMap::new(),
                reset: false,
            };
        };

        let agent_card = {
            let prefs_guard = self.thread_prefs.read().ok();
            let has_armed_cond = collect_agents_with_armed_timers(host_state).contains(agent_id);
            let has_active_goal = collect_agents_with_active_goals(host_state).contains(agent_id);
            host_state.agents.get(agent_id).map(|a| {
                let pref = prefs_guard
                    .as_ref()
                    .and_then(|p| p.get(&(host_id.to_string(), a.agent_id.clone())));
                let mut card = agent_to_card_view_with_async_state(
                    a,
                    pref,
                    has_running_subagents,
                    has_armed_cond,
                    has_active_goal,
                );
                annotate_agent_card_queue_state(&mut card, host_state);
                card
            })
        };
        let agent_cwd = agent_card.as_ref().map(|a| a.cwd.clone());
        let timeline = host_state.timelines.get(agent_id);
        let events = timeline
            .map(|timeline| timeline.events.clone())
            .unwrap_or_default();
        let actual_max_seq = timeline.map_or(0, |timeline| timeline.max_seq);
        let was_rewound = host_state.rewound_agents.remove(agent_id);
        let needs_reset = was_rewound || (since_seq > 0 && actual_max_seq < since_seq);
        let effective_since_seq = if needs_reset { 0 } else { since_seq };

        let mut all_resolved_perms: HashMap<String, String> = HashMap::new();
        let mut all_resolved_questions: HashMap<String, Vec<Vec<String>>> = HashMap::new();
        let mut delta_resolved_perms: HashMap<String, String> = HashMap::new();
        let mut delta_resolved_questions: HashMap<String, Vec<Vec<String>>> = HashMap::new();
        let mut delivery_updates = collect_delivery_updates(&events);
        let mut touched_delivery_ids: HashSet<String> = HashSet::new();
        let mut latest_seq = if needs_reset {
            actual_max_seq
        } else {
            since_seq
        };
        for ev in &events {
            if ev.seq > latest_seq {
                latest_seq = ev.seq;
            }
            match &ev.payload {
                TimelinePayload::PermissionResolved {
                    request_id,
                    decision,
                } => {
                    all_resolved_perms.insert(request_id.clone(), decision.clone());
                    if effective_since_seq == 0 || ev.seq > effective_since_seq {
                        delta_resolved_perms.insert(request_id.clone(), decision.clone());
                    }
                }
                TimelinePayload::QuestionResolved {
                    request_id,
                    answers,
                } => {
                    all_resolved_questions.insert(request_id.clone(), answers.clone());
                    if effective_since_seq == 0 || ev.seq > effective_since_seq {
                        delta_resolved_questions.insert(request_id.clone(), answers.clone());
                    }
                }
                TimelinePayload::AgentMessageDeliveryUpdated { message_id, .. }
                    if effective_since_seq > 0 && ev.seq > effective_since_seq =>
                {
                    touched_delivery_ids.insert(message_id.clone());
                }
                _ => {}
            }
        }
        let _ = &mut delivery_updates;

        let mut upserted_items = Vec::new();
        let highlight_floor = events.len().saturating_sub(48);
        let markdown_caches = Arc::clone(&host_state.markdown_caches);
        drop(guard);
        {
            let mut caches = markdown_caches.lock().unwrap_or_else(|p| p.into_inner());
            let StageMarkdownCaches { settled, streaming } = &mut *caches;
            for (ev_idx, ev) in events.iter().enumerate() {
                let is_local_notice =
                    ev.seq == 0 && matches!(ev.payload, TimelinePayload::Notice { .. });
                let is_updated_prompt = matches!(
                    &ev.payload,
                    TimelinePayload::AgentMessage { message_id, .. }
                    | TimelinePayload::UserPrompt { message_id, .. }
                        if touched_delivery_ids.contains(message_id)
                );
                if effective_since_seq > 0
                    && ev.seq <= effective_since_seq
                    && !is_local_notice
                    && !is_updated_prompt
                {
                    continue;
                }
                if let Some(item) = render_timeline_event_view(
                    agent_id,
                    agent_cwd.as_deref(),
                    ev,
                    &all_resolved_perms,
                    &all_resolved_questions,
                    &delivery_updates,
                    ev_idx >= highlight_floor,
                    settled,
                    streaming,
                ) {
                    upserted_items.push(item);
                }
            }
        }

        AgentTimelineDeltaView {
            revision: rev,
            host_id: host_id.to_string(),
            agent: agent_card,
            latest_seq,
            upserted_items,
            resolved_permissions: delta_resolved_perms,
            resolved_questions: delta_resolved_questions,
            reset: needs_reset,
        }
    }

    pub fn get_tool_call_diff(&self, host_id: &str, agent_id: &str, seq: u64) -> Vec<DiffFileView> {
        // Snapshot the raw unified diff string and immediately release `self.hosts.read()`
        // BEFORE running syntect + similar diff parsing or hitting SQLite!
        let raw_diff_from_mem: Option<String> = self.hosts.read().ok().and_then(|guard| {
            guard.get(host_id).and_then(|h| {
                h.timelines.get(agent_id).and_then(|evs| {
                    evs.iter().find_map(|ev| {
                        if ev.seq != seq {
                            return None;
                        }
                        if let TimelinePayload::ToolCall {
                            detail: ToolCallDetail::FileEdit { unified_diff, .. },
                            ..
                        } = &ev.payload
                        {
                            unified_diff.clone()
                        } else {
                            None
                        }
                    })
                })
            })
        });
        if let Some(raw) = raw_diff_from_mem {
            return parse_unified_diff(&raw);
        }
        if !agent_id.starts_with("opt_")
            && let Ok(evs) = self.replica_timeline_all_for_host(host_id, agent_id)
            && let Some(raw) = evs.into_iter().find_map(|ev| {
                if ev.seq != seq {
                    return None;
                }
                if let TimelinePayload::ToolCall {
                    detail: ToolCallDetail::FileEdit { unified_diff, .. },
                    ..
                } = ev.payload
                {
                    unified_diff
                } else {
                    None
                }
            })
        {
            return parse_unified_diff(&raw);
        }
        Vec::new()
    }
}
