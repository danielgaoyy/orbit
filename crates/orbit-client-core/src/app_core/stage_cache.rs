//! Incremental stage projection cache and timeline prehydration.

use super::*;

mod auxiliary;
mod timeline;
mod turns;
mod views;

pub(super) fn immutable_event_reuse_key(ev: &TimelineEvent) -> (u64, u8, usize) {
    if ev.seq == 0 {
        return (0, 0, 0);
    }
    match &ev.payload {
        TimelinePayload::UserPrompt { text, .. } => (ev.seq, 1, text.len()),
        TimelinePayload::AssistantThinking { text, .. } => (ev.seq, 2, text.len()),
        TimelinePayload::AssistantMessage {
            text,
            streaming: false,
            ..
        } => (ev.seq, 3, text.len()),
        TimelinePayload::ToolCall {
            call_id,
            status,
            detail,
            ..
        } if *status != ToolCallStatus::Running => {
            let status_tag: usize = match status {
                ToolCallStatus::Completed => 1,
                ToolCallStatus::Failed => 2,
                ToolCallStatus::Denied => 3,
                ToolCallStatus::Running => 0,
            };
            let detail_len: usize = match detail {
                ToolCallDetail::Shell {
                    command,
                    output_preview,
                    ..
                } => command
                    .len()
                    .wrapping_add(output_preview.as_deref().map_or(0, str::len)),
                ToolCallDetail::FileEdit {
                    path, unified_diff, ..
                } => path
                    .len()
                    .wrapping_add(unified_diff.as_deref().map_or(0, str::len)),
                ToolCallDetail::FileRead { path, .. } => path.len(),
                ToolCallDetail::Search { query, .. } => query.len(),
                ToolCallDetail::Subagent {
                    role,
                    prompt_preview,
                    ..
                } => role.len().wrapping_add(prompt_preview.len()),
                ToolCallDetail::Generic {
                    tool_name,
                    arguments_json,
                } => tool_name.len().wrapping_add(arguments_json.len()),
            };
            (
                ev.seq,
                4,
                (status_tag << 28) ^ call_id.len() ^ (detail_len << 4),
            )
        }
        TimelinePayload::Notice { message, .. } => (ev.seq, 5, message.len()),
        TimelinePayload::AgentMessage {
            text,
            delivery_status,
            ..
        } if !matches!(
            delivery_status,
            Some(orbit_protocol::AgentMessageDeliveryStatus::Queued)
        ) =>
        {
            (ev.seq, 6, text.len())
        }
        _ => (0, 0, 0),
    }
}

pub(super) fn contains_ascii_case_insensitive_str(haystack: &str, needle: &str) -> bool {
    let nb = needle.as_bytes();
    if nb.is_empty() {
        return true;
    }
    haystack
        .as_bytes()
        .windows(nb.len())
        .any(|w| w.eq_ignore_ascii_case(nb))
}

pub(super) fn text_contains_localhost_preview_hint(text: &str) -> bool {
    (contains_ascii_case_insensitive_str(text, "http://")
        || contains_ascii_case_insensitive_str(text, "https://"))
        && (contains_ascii_case_insensitive_str(text, "localhost")
            || contains_ascii_case_insensitive_str(text, "127.0.0.1")
            || contains_ascii_case_insensitive_str(text, "0.0.0.0")
            || contains_ascii_case_insensitive_str(text, "[::1]"))
}

pub(super) fn payload_affects_auxiliary_state(payload: &TimelinePayload) -> bool {
    match payload {
        TimelinePayload::AssistantThinking { .. } => false,
        TimelinePayload::AssistantMessage {
            text, streaming, ..
        } => {
            if !*streaming {
                // Settled assistant messages may contain PRs, external links, or localhost URLs.
                contains_ascii_case_insensitive_str(text, "http://")
                    || contains_ascii_case_insensitive_str(text, "https://")
            } else {
                text_contains_localhost_preview_hint(text)
            }
        }
        TimelinePayload::ToolCall {
            status,
            detail,
            background_task,
            ..
        } => {
            if background_task.is_some() {
                return true;
            }
            match detail {
                // Search tool calls never contribute to touched_files, diffs, PRs, URLs,
                // subagents, plan steps, or background tasks.
                ToolCallDetail::Search { .. } => false,
                // Foreground running shell stdout chunks only affect auxiliary state if output
                // contains a URL (localhost preview / PR link) or legacy background task header.
                ToolCallDetail::Shell { output_preview, .. }
                    if *status == ToolCallStatus::Running =>
                {
                    output_preview.as_deref().is_some_and(|out| {
                        contains_ascii_case_insensitive_str(out, "http://")
                            || contains_ascii_case_insensitive_str(out, "https://")
                            || contains_ascii_case_insensitive_str(out, "background")
                            || contains_ascii_case_insensitive_str(out, "task_id")
                            || contains_ascii_case_insensitive_str(out, "output_file")
                    })
                }
                _ => true,
            }
        }
        _ => true,
    }
}

/// Delta-aware variant used during live streaming coalescing so an earlier `http://localhost:...`
/// mention in a long streaming reply does NOT trigger full-fleet `aux_dirty` rebuilds on every
/// subsequent 32ms token chunk.
pub(super) fn payload_delta_affects_auxiliary_state(
    prev_streaming_text_len: Option<usize>,
    payload: &TimelinePayload,
) -> bool {
    match payload {
        TimelinePayload::AssistantMessage {
            text,
            streaming: true,
            ..
        } => {
            let Some(prev_len) = prev_streaming_text_len else {
                return text_contains_localhost_preview_hint(text);
            };
            if text.len() <= prev_len {
                // Replacement or shrink: fall back to full check.
                return text_contains_localhost_preview_hint(text);
            }
            // Scan only the newly appended tail plus a 64-byte overlap window so a URL split
            // across adjacent streaming chunks is still caught immediately.
            let mut start = prev_len.saturating_sub(64);
            while start > 0 && !text.is_char_boundary(start) {
                start -= 1;
            }
            text_contains_localhost_preview_hint(&text[start..])
        }
        _ => payload_affects_auxiliary_state(payload),
    }
}

pub(super) fn dirty_index_for_event<E: std::borrow::Borrow<TimelineEvent>>(
    list: &[E],
    idx: usize,
    payload: &TimelinePayload,
) -> usize {
    match payload {
        TimelinePayload::PermissionResolved { request_id, .. } => list
            .iter()
            .position(|e| {
                matches!(
                    &e.borrow().payload,
                    TimelinePayload::PermissionRequest { request_id: rid, .. }
                        if rid == request_id
                )
            })
            .map_or(idx, |found| found.min(idx)),
        TimelinePayload::QuestionResolved { request_id, .. } => list
            .iter()
            .position(|e| {
                matches!(
                    &e.borrow().payload,
                    TimelinePayload::QuestionRequest { request_id: rid, .. }
                        if rid == request_id
                )
            })
            .map_or(idx, |found| found.min(idx)),
        TimelinePayload::AgentMessageDeliveryUpdated { message_id, .. } => list
            .iter()
            .position(|e| {
                matches!(
                    &e.borrow().payload,
                    TimelinePayload::AgentMessage { message_id: mid, .. }
                    | TimelinePayload::UserPrompt { message_id: mid, .. }
                        if mid == message_id
                )
            })
            .map_or(idx, |found| found.min(idx)),
        _ => idx,
    }
}

pub(super) fn agent_status_is_foreground_running(status: &AgentStatus) -> bool {
    status.is_foreground_busy() || matches!(status, AgentStatus::Initializing)
}

pub(super) fn merge_monotonic_opt_utc(
    prev: Option<chrono::DateTime<chrono::Utc>>,
    incoming: Option<chrono::DateTime<chrono::Utc>>,
) -> Option<chrono::DateTime<chrono::Utc>> {
    match (prev, incoming) {
        (Some(a), Some(b)) => Some(a.max(b)),
        (Some(a), None) => Some(a),
        (None, Some(b)) => Some(b),
        (None, None) => None,
    }
}

/// Returns true if all stage/card-relevant fields of `AgentSummary` are unchanged
/// (ignoring `read_seq`, `updated_at`, `last_activity_at`, and `last_human_prompt_at`).
pub(super) fn agent_stage_meta_unchanged(prev: &AgentSummary, next: &AgentSummary) -> bool {
    prev.workspace_id == next.workspace_id
        && prev.cwd == next.cwd
        && prev.title == next.title
        && prev.provider == next.provider
        && prev.acp_agent_id == next.acp_agent_id
        && prev.model == next.model
        && prev.effort == next.effort
        && prev.fast_mode == next.fast_mode
        && prev.mode == next.mode
        && prev.status == next.status
        && prev.parent_agent_id == next.parent_agent_id
        && prev.parent_host_id == next.parent_host_id
        && prev.latest_seq == next.latest_seq
        && prev.timeline_epoch == next.timeline_epoch
        && prev.archived_at == next.archived_at
        && prev.background == next.background
        && prev.auto_archive == next.auto_archive
        && prev.profile_id == next.profile_id
        && prev.labels == next.labels
        && prev.attention == next.attention
        && prev.is_pinned == next.is_pinned
        && prev.pinned_order == next.pinned_order
        && prev.handle == next.handle
        && prev.task_summary == next.task_summary
        && prev.forked_from_agent_id == next.forked_from_agent_id
        && prev.forked_at_seq == next.forked_at_seq
        && prev.has_pending_async_work == next.has_pending_async_work
        && prev.waiting_on == next.waiting_on
        && prev.foreground_started_at_ms == next.foreground_started_at_ms
        && prev.foreground_phase == next.foreground_phase
        && prev.queued_prompts.len() == next.queued_prompts.len()
        && prev
            .queued_prompts
            .iter()
            .zip(next.queued_prompts.iter())
            .all(|(a, b)| a.queue_id == b.queue_id && a.display_text == b.display_text)
        && prev.cluster_suggestion == next.cluster_suggestion
}

impl OrbitAppCore {
    fn acquire_stage_build_lock(&self, host_id: &str, agent_id: &str) -> Arc<Mutex<()>> {
        let key = (host_id.to_string(), agent_id.to_string());
        let mut map = self
            .stage_build_locks
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        if let Some(existing) = map.get(&key).and_then(std::sync::Weak::upgrade) {
            return existing;
        }
        if map.len() > 64 {
            map.retain(|_, weak| weak.strong_count() > 0);
        }
        let lock = Arc::new(Mutex::new(()));
        map.insert(key, Arc::downgrade(&lock));
        lock
    }

    fn try_read_warm_stage_fast_path(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Option<(Option<AgentCardView>, Arc<CachedAgentStage>)> {
        self.hosts.read().ok().and_then(|read_guard| {
            let host_state = read_guard.get(host_id)?;
            if host_state.stage_dirty.contains_key(agent_id) {
                return None;
            }
            let cached = Arc::clone(host_state.stage_cache.get(agent_id)?);
            let current_msg_ctx = stage::AgentMessageRenderContext::from_summary_iter(
                host_state.agents.get(agent_id),
                host_state.agents.values(),
            );
            if cached.agent_message_context != current_msg_ctx {
                return None;
            }
            let prefs_guard = self.thread_prefs.read().ok();
            let card = host_state.agents.get(agent_id).map(|ag| {
                let pref = prefs_guard
                    .as_ref()
                    .and_then(|p| p.get(&(host_id.to_string(), ag.agent_id.clone())));
                let has_running_subagents =
                    agent_has_running_subagents(&read_guard, host_id, &ag.agent_id);
                let has_armed_timers = agent_has_armed_timer(host_state, &ag.agent_id);
                let has_active_goal = agent_has_active_goal(host_state, &ag.agent_id);
                agent_to_card_view_with_async_state(
                    ag,
                    pref,
                    has_running_subagents,
                    has_armed_timers,
                    has_active_goal,
                )
            });
            Some((card, cached))
        })
    }

    pub(super) fn ensure_stage_fresh_and_read<R>(
        &self,
        host_id: &str,
        agent_id: &str,
        reader: impl FnOnce(Option<&AgentCardView>, Option<&CachedAgentStage>) -> R,
    ) -> R {
        // Fast path: serve warm, clean stage cache under a shared read lock (zero cloning of turns).
        if let Some((card, cached)) = self.try_read_warm_stage_fast_path(host_id, agent_id) {
            return reader(card.as_ref(), Some(cached.as_ref()));
        }

        // Single-flight guard per `(host_id, agent_id)`: if an overlapping hover/mouseDown
        // prewarm and click open hit the same cold conversation, only one caller hydrates SQLite
        // and builds the stage; the waiter immediately reuses the freshly committed cache.
        let build_lock = self.acquire_stage_build_lock(host_id, agent_id);
        let build_guard = build_lock.lock().unwrap_or_else(|p| p.into_inner());

        // Re-check warm cache after acquiring single-flight lock so coalesced callers skip both
        // SQLite prehydration and full turn/Markdown rebuilds.
        if let Some((card, cached)) = self.try_read_warm_stage_fast_path(host_id, agent_id) {
            drop(build_guard);
            return reader(card.as_ref(), Some(cached.as_ref()));
        }

        // Hydrate from local SQLite replica OUTSIDE `self.hosts` locks.
        self.prehydrate_timeline_outside_lock(host_id, agent_id);

        struct StageBuildSnapshot {
            snapshot_epoch: u64,
            dirty: Option<StageDirtyState>,
            prev_cached: Option<Arc<CachedAgentStage>>,
            raw_events: Vec<Arc<TimelineEvent>>,
            full_outline: Vec<TimelineOutlinePrompt>,
            provider_subagents: Vec<ProviderSubagentDescriptor>,
            split_finish_reports: bool,
            agent_message_context: stage::AgentMessageRenderContext,
            current_agent_card: Option<AgentCardView>,
            host_agent_cards: Vec<AgentCardView>,
            fleet_nodes: Vec<crate::subagents::FleetAgentNodeRef>,
            markdown_caches: Arc<Mutex<StageMarkdownCaches>>,
            latest_seq: u64,
        }

        enum StageReadSnapshot {
            Ready(Option<Box<AgentCardView>>, Arc<CachedAgentStage>),
            Build(Box<StageBuildSnapshot>),
        }

        const MAX_STAGE_BUILD_ATTEMPTS: usize = 3;
        let mut final_committed: Option<(Option<AgentCardView>, Arc<CachedAgentStage>)> = None;
        let mut fallback_result: Option<(Option<AgentCardView>, Arc<CachedAgentStage>)> = None;

        for attempt in 0..MAX_STAGE_BUILD_ATTEMPTS {
            let snapshot = {
                let Ok(read_guard) = self.hosts.read() else {
                    drop(build_guard);
                    return reader(None, None);
                };
                let Some(host_state) = read_guard.get(host_id) else {
                    drop(build_guard);
                    return reader(None, None);
                };
                let prefs_snapshot = self.thread_prefs.read().ok();
                let dirty_opt = host_state.stage_dirty.get(agent_id).cloned();
                let prev_cached_opt = host_state.stage_cache.get(agent_id).cloned();
                let current_msg_ctx = stage::AgentMessageRenderContext::from_summary_iter(
                    host_state.agents.get(agent_id),
                    host_state.agents.values(),
                );
                let msg_ctx_changed = prev_cached_opt
                    .as_ref()
                    .is_some_and(|c| c.agent_message_context != current_msg_ctx);

                if dirty_opt.is_none()
                    && !msg_ctx_changed
                    && let Some(cached) = prev_cached_opt
                {
                    let current_agent_card = host_state.agents.get(agent_id).map(|ag| {
                        let pref = prefs_snapshot
                            .as_ref()
                            .and_then(|p| p.get(&(host_id.to_string(), ag.agent_id.clone())));
                        let has_running_subagents =
                            agent_has_running_subagents(&read_guard, host_id, &ag.agent_id);
                        let has_armed_timers = agent_has_armed_timer(host_state, &ag.agent_id);
                        let has_active_goal = agent_has_active_goal(host_state, &ag.agent_id);
                        agent_to_card_view_with_async_state(
                            ag,
                            pref,
                            has_running_subagents,
                            has_armed_timers,
                            has_active_goal,
                        )
                    });
                    StageReadSnapshot::Ready(current_agent_card.map(Box::new), cached)
                } else {
                    let timeline = host_state.timelines.get(agent_id);
                    let raw_events_len = timeline.map_or(0, |t| t.events().len());
                    let needs_aux_or_meta = prev_cached_opt.is_none()
                        || msg_ctx_changed
                        || dirty_opt
                            .as_ref()
                            .is_none_or(|d| d.force_full || d.aux_dirty || d.meta_dirty)
                        || prev_cached_opt
                            .as_ref()
                            .is_some_and(|c| raw_events_len < c.rendered_by_event.len());

                    let (current_agent_card, host_agent_cards, fleet_nodes) = if needs_aux_or_meta {
                        let armed_timer_agents = collect_agents_with_armed_timers(host_state);
                        let active_goal_agents = collect_agents_with_active_goals(host_state);
                        let active_subagent_parents =
                            collect_parents_with_running_subagents(&read_guard);
                        let card_for = |ag: &AgentSummary| -> AgentCardView {
                            let pref = prefs_snapshot
                                .as_ref()
                                .and_then(|p| p.get(&(host_id.to_string(), ag.agent_id.clone())));
                            let has_running_subagents = active_subagent_parents
                                .contains(&(host_id.to_string(), ag.agent_id.clone()));
                            agent_to_card_view_with_async_state(
                                ag,
                                pref,
                                has_running_subagents,
                                armed_timer_agents.contains(&ag.agent_id),
                                active_goal_agents.contains(&ag.agent_id),
                            )
                        };
                        let current_card = host_state.agents.get(agent_id).map(card_for);
                        let host_cards: Vec<AgentCardView> =
                            host_state.agents.values().map(card_for).collect();
                        let fleet: Vec<crate::subagents::FleetAgentNodeRef> = read_guard
                            .iter()
                            .flat_map(|(hid, hs)| {
                                let hname = hs.effective_display_name();
                                let armed = collect_agents_with_armed_timers(hs);
                                let active_goals = collect_agents_with_active_goals(hs);
                                hs.agents
                                    .values()
                                    .map(|ag| {
                                        let pref = prefs_snapshot.as_ref().and_then(|p| {
                                            p.get(&(hid.clone(), ag.agent_id.clone()))
                                        });
                                        let has_run = active_subagent_parents
                                            .contains(&(hid.clone(), ag.agent_id.clone()));
                                        crate::subagents::FleetAgentNodeRef {
                                            host_id: hid.clone(),
                                            host_name: hname.clone(),
                                            agent: agent_to_card_view_with_async_state(
                                                ag,
                                                pref,
                                                has_run,
                                                armed.contains(&ag.agent_id),
                                                active_goals.contains(&ag.agent_id),
                                            ),
                                        }
                                    })
                                    .collect::<Vec<_>>()
                            })
                            .collect();
                        (current_card, host_cards, fleet)
                    } else {
                        // Delta fast path: `!aux_dirty && !meta_dirty` — skip O(Fleet) cloning of
                        // `fleet_nodes` and `host_agent_cards` and HashSet allocations completely!
                        let current_card = host_state.agents.get(agent_id).map(|ag| {
                            let pref = prefs_snapshot
                                .as_ref()
                                .and_then(|p| p.get(&(host_id.to_string(), ag.agent_id.clone())));
                            let has_running_subagents =
                                agent_has_running_subagents(&read_guard, host_id, &ag.agent_id);
                            let has_armed_timers = agent_has_armed_timer(host_state, &ag.agent_id);
                            let has_active_goal = agent_has_active_goal(host_state, &ag.agent_id);
                            agent_to_card_view_with_async_state(
                                ag,
                                pref,
                                has_running_subagents,
                                has_armed_timers,
                                has_active_goal,
                            )
                        });
                        (current_card, Vec::new(), Vec::new())
                    };

                    // O(N) Arc pointer clone instead of deep-cloning every TimelineEvent payload!
                    let raw_events = timeline
                        .map(CachedTimeline::events_vec_clone)
                        .unwrap_or_default();
                    let latest_seq = timeline
                        .map(|timeline| timeline.max_seq)
                        .filter(|&s| s > 0)
                        .unwrap_or_else(|| {
                            current_agent_card
                                .as_ref()
                                .map(|a| a.latest_seq)
                                .unwrap_or(0)
                        });
                    StageReadSnapshot::Build(Box::new(StageBuildSnapshot {
                        snapshot_epoch: host_state
                            .stage_input_epoch
                            .get(agent_id)
                            .copied()
                            .unwrap_or(0),
                        dirty: dirty_opt,
                        prev_cached: prev_cached_opt,
                        raw_events,
                        full_outline: if needs_aux_or_meta {
                            host_state
                                .full_outline_prompts
                                .get(agent_id)
                                .cloned()
                                .unwrap_or_default()
                        } else {
                            Vec::new()
                        },
                        provider_subagents: if needs_aux_or_meta {
                            host_state
                                .provider_subagents
                                .get(agent_id)
                                .cloned()
                                .unwrap_or_default()
                        } else {
                            Vec::new()
                        },
                        split_finish_reports: host_state
                            .agents
                            .get(agent_id)
                            .is_some_and(|a| a.is_personal_router()),
                        agent_message_context: current_msg_ctx,
                        current_agent_card,
                        host_agent_cards,
                        fleet_nodes,
                        markdown_caches: Arc::clone(&host_state.markdown_caches),
                        latest_seq,
                    }))
                }
            };

            let StageBuildSnapshot {
                snapshot_epoch,
                dirty,
                prev_cached,
                raw_events,
                full_outline,
                provider_subagents,
                split_finish_reports,
                agent_message_context,
                current_agent_card,
                host_agent_cards,
                fleet_nodes,
                markdown_caches,
                latest_seq,
            } = match snapshot {
                StageReadSnapshot::Ready(card, cached) => {
                    drop(build_guard);
                    return reader(card.as_deref(), Some(cached.as_ref()));
                }
                StageReadSnapshot::Build(build) => *build,
            };

            // Heavy Markdown / Syntect / turn-slicing computation runs completely OUTSIDE `self.hosts` locks.
            let cwd_owned = current_agent_card.as_ref().map(|a| a.cwd.clone());
            let cwd = cwd_owned.as_deref();
            let dirty_state = dirty.unwrap_or(StageDirtyState {
                dirty_from_event_idx: Some(0),
                force_full: true,
                meta_dirty: true,
                aux_dirty: true,
            });
            let msg_ctx_changed = prev_cached
                .as_ref()
                .is_some_and(|c| c.agent_message_context != agent_message_context);
            let force_full = prev_cached.is_none()
                || msg_ctx_changed
                || dirty_state.force_full
                || (dirty_state.aux_dirty && dirty_state.dirty_from_event_idx == Some(0))
                || prev_cached
                    .as_ref()
                    .is_some_and(|c| raw_events.len() < c.rendered_by_event.len());

            // Only scan `raw_events` for gate resolutions / delivery updates when the slice of
            // events being rendered actually contains gate requests or prompt openers.
            let render_slice: &[Arc<TimelineEvent>] = if force_full {
                &raw_events
            } else if let Some(dirty_idx) = dirty_state.dirty_from_event_idx {
                let clamped = prev_cached
                    .as_ref()
                    .map_or(0, |c| dirty_idx.min(c.rendered_by_event.len()));
                raw_events.get(clamped..).unwrap_or(&[])
            } else {
                &[]
            };
            let need_gate_maps = render_slice.iter().any(|ev| {
                matches!(
                    ev.payload,
                    TimelinePayload::PermissionRequest { .. }
                        | TimelinePayload::QuestionRequest { .. }
                )
            });
            let need_delivery_map = render_slice.iter().any(|ev| {
                matches!(
                    ev.payload,
                    TimelinePayload::AgentMessage { .. } | TimelinePayload::UserPrompt { .. }
                )
            });
            let (all_resolved_perms, all_resolved_questions) = if need_gate_maps {
                collect_resolved_gates(&raw_events)
            } else {
                (HashMap::new(), HashMap::new())
            };
            let delivery_updates = if need_delivery_map {
                collect_delivery_updates(&raw_events)
            } else {
                HashMap::new()
            };

            let built_stage: Arc<CachedAgentStage> = if force_full || prev_cached.is_none() {
                let (prev_rev, prev_aux_rev) = prev_cached
                    .as_ref()
                    .map(|c| (c.stage_revision, c.aux_revision))
                    .unwrap_or((0, 0));
                let next_rev = prev_rev.saturating_add(1).max(1);

                let mut rendered_by_event: Vec<Option<Arc<TimelineItemView>>> =
                    Vec::with_capacity(raw_events.len());
                let mut event_reuse_keys: Vec<(u64, u8, usize)> =
                    Vec::with_capacity(raw_events.len());
                let mut items: Vec<Arc<TimelineItemView>> = Vec::with_capacity(raw_events.len());
                let mut event_to_item_idx = Vec::with_capacity(raw_events.len());
                let highlight_floor = raw_events.len().saturating_sub(48);

                // Detect pure head-prepend suffix alignment so older-history pages reuse
                // settled suffix `Arc<TimelineItemView>` instances with O(1) refcount bumps.
                let suffix_reuse_prefix: Option<(usize, &CachedAgentStage)> = if msg_ctx_changed {
                    None
                } else {
                    prev_cached.as_deref().and_then(|prev| {
                        let prev_len = prev.event_reuse_keys.len();
                        if prev_len > 0 && raw_events.len() >= prev_len {
                            let prefix = raw_events.len() - prev_len;
                            let prev_hl_floor = prev_len.saturating_sub(48);
                            // Ensure highlight-floor offset matches (`raw_events.len() - 48 - prefix == prev_len - 48`).
                            if highlight_floor.saturating_sub(prefix) == prev_hl_floor {
                                return Some((prefix, prev));
                            }
                        }
                        None
                    })
                };

                for (ev_idx, ev) in raw_events.iter().enumerate() {
                    event_to_item_idx.push(items.len());
                    let reuse_key = immutable_event_reuse_key(ev);
                    event_reuse_keys.push(reuse_key);
                    let reused = if reuse_key.0 > 0
                        && !matches!(
                            &ev.payload,
                            TimelinePayload::AgentMessage { message_id, .. }
                            | TimelinePayload::UserPrompt { message_id, .. }
                                if delivery_updates.contains_key(message_id)
                        )
                        && let Some((prefix, prev)) = suffix_reuse_prefix
                        && ev_idx >= prefix
                    {
                        let prev_idx = ev_idx - prefix;
                        if prev.event_reuse_keys.get(prev_idx) == Some(&reuse_key) {
                            prev.rendered_by_event.get(prev_idx).cloned()
                        } else {
                            None
                        }
                    } else {
                        None
                    };
                    let rendered: Option<Arc<TimelineItemView>> = match reused {
                        Some(cached_opt) => cached_opt,
                        None => render_timeline_event_view_in_session_with_shared_caches(
                            agent_id,
                            cwd,
                            ev,
                            &all_resolved_perms,
                            &all_resolved_questions,
                            &delivery_updates,
                            ev_idx >= highlight_floor,
                            &markdown_caches,
                            &agent_message_context,
                        )
                        .map(Arc::new),
                    };
                    if let Some(ref item) = rendered {
                        items.push(Arc::clone(item));
                    }
                    rendered_by_event.push(rendered);
                }

                let (next_turns, next_turn_item_starts) = turns::project_rebuilt_turns(
                    &items,
                    suffix_reuse_prefix,
                    cwd,
                    split_finish_reports,
                );
                let (
                    pending_permissions,
                    pending_questions,
                    pending_plan_approval,
                    session_turn_diffs,
                    mut insights,
                ) = stage::collect_stage_auxiliary_state_borrowed(
                    &items,
                    cwd,
                    current_agent_card.as_ref(),
                    &host_agent_cards,
                    &provider_subagents,
                );
                let root_title = current_agent_card
                    .as_ref()
                    .map(|a| a.title.as_str())
                    .unwrap_or(agent_id);
                insights.apply_fleet_subagent_lineage(host_id, agent_id, root_title, &fleet_nodes);
                insights.merge_outline(&full_outline);
                insights.prune_outline_seqs(&stage::collect_hidden_agent_message_seqs(&items));
                let next_aux_rev = match prev_cached.as_deref() {
                    Some(prev) => {
                        let aux_changed = auxiliary::auxiliary_changed(
                            prev,
                            &pending_permissions,
                            &pending_questions,
                            &pending_plan_approval,
                            &session_turn_diffs,
                            &insights,
                        );
                        if aux_changed {
                            prev_aux_rev.saturating_add(1).max(1)
                        } else {
                            prev_aux_rev.max(1)
                        }
                    }
                    None => 1,
                };
                let tail_turn_unchanged = prev_cached.as_deref().is_some_and(|prev| {
                    let (Some(&prev_start), Some(&next_start)) =
                        (prev.turn_item_starts.last(), next_turn_item_starts.last())
                    else {
                        return prev.turns.is_empty() && next_turns.is_empty();
                    };
                    let prev_slice = prev.items.get(prev_start..).unwrap_or(&[]);
                    let next_slice = items.get(next_start..).unwrap_or(&[]);
                    prev.turns.last().map(|t| t.key.as_str())
                        == next_turns.last().map(|t| t.key.as_str())
                        && prev_slice.len() == next_slice.len()
                        && prev_slice
                            .iter()
                            .zip(next_slice.iter())
                            .all(|(a, b)| Arc::ptr_eq(a, b))
                });
                let tail_content_revision = if tail_turn_unchanged {
                    prev_cached
                        .as_deref()
                        .map(|p| p.tail_content_revision)
                        .unwrap_or(next_rev)
                } else {
                    next_rev
                };
                let (turn_ids_by_turn, turn_id_to_indices) =
                    turns::build_turn_id_lookup(&next_turns);
                Arc::new(CachedAgentStage {
                    rendered_by_event,
                    event_reuse_keys,
                    items,
                    event_to_item_idx,
                    turns: next_turns,
                    turn_item_starts: next_turn_item_starts,
                    turn_ids_by_turn: Arc::new(turn_ids_by_turn),
                    turn_id_to_indices: Arc::new(turn_id_to_indices),
                    pending_permissions: Arc::new(pending_permissions),
                    pending_questions: Arc::new(pending_questions),
                    pending_plan_approval: Arc::new(pending_plan_approval),
                    session_turn_diffs: Arc::new(session_turn_diffs),
                    insights: Arc::new(insights),
                    stage_revision: next_rev,
                    aux_revision: next_aux_rev,
                    last_reset_revision: next_rev,
                    history_floor_revision: next_rev,
                    tail_content_revision,
                    delta_history: VecDeque::new(),
                    tail_segment_history: VecDeque::new(),
                    latest_seq,
                    built_epoch: snapshot_epoch,
                    agent_message_context,
                })
            } else {
                let mut cached = prev_cached
                    .as_ref()
                    .map(|c| (**c).clone())
                    .unwrap_or_else(|| unreachable!("checked is_some above"));
                let prev_turns_len = cached.turns.len();
                let mut replace_from_turn_idx = prev_turns_len;
                if let Some(dirty_idx) = dirty_state.dirty_from_event_idx {
                    let clamped_idx = dirty_idx.min(cached.rendered_by_event.len());
                    let base_item_idx = if clamped_idx < cached.event_to_item_idx.len() {
                        cached.event_to_item_idx[clamped_idx]
                    } else {
                        cached.items.len()
                    };
                    cached.rendered_by_event.truncate(clamped_idx);
                    cached.event_reuse_keys.truncate(clamped_idx);
                    cached.event_to_item_idx.truncate(clamped_idx);
                    cached.items.truncate(base_item_idx);

                    for ev in raw_events.iter().skip(clamped_idx) {
                        cached.event_to_item_idx.push(cached.items.len());
                        cached.event_reuse_keys.push(immutable_event_reuse_key(ev));
                        let rendered = render_timeline_event_view_in_session_with_shared_caches(
                            agent_id,
                            cwd,
                            ev,
                            &all_resolved_perms,
                            &all_resolved_questions,
                            &delivery_updates,
                            true,
                            &markdown_caches,
                            &agent_message_context,
                        )
                        .map(Arc::new);
                        if let Some(ref item) = rendered {
                            cached.items.push(Arc::clone(item));
                        }
                        cached.rendered_by_event.push(rendered);
                    }

                    let prev_tail_snapshot =
                        prev_cached.as_deref().and_then(|p| p.turns.last().cloned());
                    let next_stage_rev = cached.stage_revision.saturating_add(1);
                    let dirty_min_seq = cached
                        .items
                        .get(base_item_idx..)
                        .and_then(|s| s.iter().map(|it| it.seq()).filter(|&sq| sq > 0).min())
                        .unwrap_or(0);
                    replace_from_turn_idx = turns::reproject_changed_turns(
                        &mut cached,
                        base_item_idx,
                        cwd,
                        split_finish_reports,
                    );
                    if replace_from_turn_idx + 1 == prev_turns_len
                        && cached.turns.len() == prev_turns_len
                        && let (Some(old_tail), Some(new_tail)) = (
                            prev_tail_snapshot.as_deref(),
                            cached.turns.last().map(Arc::as_ref),
                        )
                        && let Some(rec) = turns::compute_tail_segment_delta_record(
                            next_stage_rev,
                            old_tail,
                            new_tail,
                            dirty_min_seq,
                        )
                    {
                        cached.tail_segment_history.push_back(rec);
                        while cached.tail_segment_history.len() > 64 {
                            cached.tail_segment_history.pop_front();
                        }
                    } else {
                        // Structural multi-turn replacement or tail turn key switch breaks segment prefix chain.
                        cached.tail_segment_history.clear();
                    }
                }

                if dirty_state.aux_dirty {
                    let (
                        pending_permissions,
                        pending_questions,
                        pending_plan_approval,
                        session_turn_diffs,
                        mut insights,
                    ) = stage::collect_stage_auxiliary_state_borrowed(
                        &cached.items,
                        cwd,
                        current_agent_card.as_ref(),
                        &host_agent_cards,
                        &provider_subagents,
                    );
                    let root_title = current_agent_card
                        .as_ref()
                        .map(|a| a.title.as_str())
                        .unwrap_or(agent_id);
                    insights.apply_fleet_subagent_lineage(
                        host_id,
                        agent_id,
                        root_title,
                        &fleet_nodes,
                    );
                    insights.merge_outline(&full_outline);
                    insights.prune_outline_seqs(&stage::collect_hidden_agent_message_seqs(
                        &cached.items,
                    ));
                    let aux_changed = auxiliary::auxiliary_changed(
                        &cached,
                        &pending_permissions,
                        &pending_questions,
                        &pending_plan_approval,
                        &session_turn_diffs,
                        &insights,
                    );
                    if aux_changed {
                        cached.pending_permissions = Arc::new(pending_permissions);
                        cached.pending_questions = Arc::new(pending_questions);
                        cached.pending_plan_approval = Arc::new(pending_plan_approval);
                        cached.session_turn_diffs = Arc::new(session_turn_diffs);
                        cached.insights = Arc::new(insights);
                        cached.aux_revision = cached.aux_revision.saturating_add(1);
                    }
                } else if dirty_state.meta_dirty {
                    let mut next_insights = stage::derive_session_insights_borrowed(
                        &cached.items,
                        cwd,
                        current_agent_card.as_ref(),
                        &host_agent_cards,
                        &provider_subagents,
                    );
                    let root_title = current_agent_card
                        .as_ref()
                        .map(|a| a.title.as_str())
                        .unwrap_or(agent_id);
                    next_insights.apply_fleet_subagent_lineage(
                        host_id,
                        agent_id,
                        root_title,
                        &fleet_nodes,
                    );
                    next_insights.merge_outline(&full_outline);
                    next_insights.prune_outline_seqs(&stage::collect_hidden_agent_message_seqs(
                        &cached.items,
                    ));
                    if next_insights != *cached.insights {
                        cached.insights = Arc::new(next_insights);
                        cached.aux_revision = cached.aux_revision.saturating_add(1);
                    }
                }
                cached.latest_seq = latest_seq;
                cached.built_epoch = snapshot_epoch;
                cached.stage_revision = cached.stage_revision.saturating_add(1);
                if dirty_state.dirty_from_event_idx.is_some()
                    && (replace_from_turn_idx < cached.turns.len()
                        || cached.turns.len() != prev_turns_len)
                {
                    cached.tail_content_revision = cached.stage_revision;
                }
                cached.delta_history.push_back((
                    cached.stage_revision,
                    replace_from_turn_idx.min(cached.turns.len()),
                ));
                while cached.delta_history.len() > 64 {
                    if let Some((evicted_rev, _)) = cached.delta_history.pop_front() {
                        cached.history_floor_revision =
                            cached.history_floor_revision.max(evicted_rev);
                    }
                }
                Arc::new(cached)
            };

            // Briefly commit under `self.hosts.write()`.
            // Anti-livelock invariant: even when newer tokens raced mid-build (`current_epoch !=
            // snapshot_epoch`), commit `built_stage` whenever it is strictly fresher than the
            // cached epoch (preserving `stage_dirty` so subsequent reads still catch up), and
            // perform up to `MAX_STAGE_BUILD_ATTEMPTS` bounded retries so streaming readers
            // always make forward progress without stalling indefinitely.
            let mut should_retry = false;
            let committed_now: Option<(Option<AgentCardView>, Arc<CachedAgentStage>)> =
                if let Ok(mut guard) = self.hosts.write()
                    && let Some(host_state) = guard.get_mut(host_id)
                {
                    let current_epoch = host_state
                        .stage_input_epoch
                        .get(agent_id)
                        .copied()
                        .unwrap_or(0);
                    if current_epoch == snapshot_epoch {
                        host_state.stage_dirty.remove(agent_id);
                        host_state
                            .stage_cache
                            .insert(agent_id.to_string(), Arc::clone(&built_stage));
                    } else {
                        let is_fresher_than_cached = host_state
                            .stage_cache
                            .get(agent_id)
                            .is_none_or(|existing| built_stage.built_epoch > existing.built_epoch);
                        if is_fresher_than_cached {
                            host_state
                                .stage_cache
                                .insert(agent_id.to_string(), Arc::clone(&built_stage));
                            if let Some(d) = host_state.stage_dirty.get_mut(agent_id)
                                && let Some(idx) = d.dirty_from_event_idx
                            {
                                d.dirty_from_event_idx =
                                    Some(idx.min(built_stage.rendered_by_event.len()));
                            }
                        }
                        if attempt + 1 < MAX_STAGE_BUILD_ATTEMPTS {
                            should_retry = true;
                        }
                    }
                    if should_retry {
                        None
                    } else {
                        host_state.touch_stage_lru(agent_id);
                        host_state.enforce_memory_cache_bounds(agent_id);
                        let result_stage = host_state
                            .stage_cache
                            .get(agent_id)
                            .cloned()
                            .unwrap_or_else(|| Arc::clone(&built_stage));
                        let has_armed_timer = agent_has_armed_timer(host_state, agent_id);
                        let has_active_goal = agent_has_active_goal(host_state, agent_id);
                        enforce_global_memory_cache_bounds(&mut guard, host_id, agent_id);
                        let has_running_subagents =
                            agent_has_running_subagents(&guard, host_id, agent_id);
                        let prefs_guard = self.thread_prefs.read().ok();
                        let latest_card = guard.get(host_id).and_then(|ro_host| {
                            ro_host.agents.get(agent_id).map(|ag| {
                                let pref = prefs_guard.as_ref().and_then(|p| {
                                    p.get(&(host_id.to_string(), ag.agent_id.clone()))
                                });
                                agent_to_card_view_with_async_state(
                                    ag,
                                    pref,
                                    has_running_subagents,
                                    has_armed_timer,
                                    has_active_goal,
                                )
                            })
                        });
                        Some((latest_card, result_stage))
                    }
                } else {
                    None
                };

            if should_retry {
                continue;
            }
            if let Some(done) = committed_now {
                final_committed = Some(done);
            } else {
                fallback_result = Some((current_agent_card, built_stage));
            }
            break;
        }

        drop(build_guard);
        match final_committed.or(fallback_result) {
            Some((latest_card, stage)) => reader(latest_card.as_ref(), Some(stage.as_ref())),
            None => reader(None, None),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_protocol::{
        AccountFailoverPolicy, AccountIsolationKind, AccountSlotAuthState, ProviderAccountSlot,
    };

    fn make_event(seq: u64, item_id: &str, text: &str, streaming: bool) -> TimelineEvent {
        TimelineEvent {
            seq,
            epoch: 0,
            agent_id: "ag_test".to_string(),
            turn_id: None,
            timestamp: chrono::Utc::now(),
            payload: TimelinePayload::AssistantMessage {
                item_id: item_id.to_string(),
                text: text.to_string(),
                streaming,
            },
        }
    }

    #[test]
    fn payload_delta_aux_avoids_localhost_storm_while_catching_split_urls() {
        // 1. Chunk introducing http://localhost:3000 MUST mark aux dirty.
        let text_with_url = "Server running at http://localhost:3000 now.\n";
        let payload_intro = TimelinePayload::AssistantMessage {
            item_id: "m1".to_string(),
            text: text_with_url.to_string(),
            streaming: true,
        };
        assert!(payload_delta_affects_auxiliary_state(None, &payload_intro));

        // 2. Subsequent long prose tokens past the 64-byte overlap window MUST NOT mark aux dirty.
        let mut extended = text_with_url.to_string();
        extended.push_str(&"a".repeat(128));
        let prev_len = extended.len();
        extended.push_str(" more regular prose tokens streaming");
        let payload_prose = TimelinePayload::AssistantMessage {
            item_id: "m1".to_string(),
            text: extended,
            streaming: true,
        };
        assert!(!payload_delta_affects_auxiliary_state(
            Some(prev_len),
            &payload_prose
        ));

        // 3. A URL split across adjacent chunks (`http://local` + `host:5173`) MUST be caught.
        let first_half = format!("{}Check http://local", "x".repeat(96));
        let split_prev_len = first_half.len();
        let second_half = format!("{first_half}host:5173 for preview");
        let payload_split = TimelinePayload::AssistantMessage {
            item_id: "m1".to_string(),
            text: second_half,
            streaming: true,
        };
        assert!(payload_delta_affects_auxiliary_state(
            Some(split_prev_len),
            &payload_split
        ));

        // 4. Settled (`streaming: false`) assistant reply with external URL MUST still mark aux dirty once.
        let payload_settled = TimelinePayload::AssistantMessage {
            item_id: "m1".to_string(),
            text: "See https://example.com/pr/42 for details.".to_string(),
            streaming: false,
        };
        assert!(payload_delta_affects_auxiliary_state(
            Some(10),
            &payload_settled
        ));
    }

    #[test]
    fn cached_timeline_min_seq_stays_exact_across_push_coalesce_prepend_and_remove() {
        let mut tl = CachedTimeline::default();
        assert_eq!(tl.min_seq, 0);
        assert_eq!(tl.max_seq, 0);

        tl.push(make_event(10, "msg_a", "first", false));
        tl.push(make_event(12, "msg_b", "second", true));
        assert_eq!(tl.min_seq, 10);
        assert_eq!(tl.max_seq, 12);

        // Tail coalesce on matching item_id keeps min_seq O(1) at 10 while advancing max_seq to 13.
        tl.coalesce(make_event(13, "msg_b", "second updated", true));
        assert_eq!(tl.min_seq, 10);
        assert_eq!(tl.max_seq, 13);

        // Prepend older events lowers min_seq immediately.
        tl.prepend_older(vec![
            make_event(4, "msg_old_a", "older-a", false),
            make_event(7, "msg_old_b", "older-b", false),
        ]);
        assert_eq!(tl.min_seq, 4);
        assert_eq!(tl.max_seq, 13);

        // Removing slot 0 recomputes min_seq to 7 while preserving max_seq = 13.
        tl.remove(0);
        assert_eq!(tl.min_seq, 7);
        assert_eq!(tl.max_seq, 13);

        // Removing the tail slot recomputes max_seq to 10 while preserving min_seq = 7.
        let last_idx = tl.len() - 1;
        tl.remove(last_idx);
        assert_eq!(tl.min_seq, 7);
        assert_eq!(tl.max_seq, 10);

        // Removing remaining slots resets both min_seq and max_seq to 0.
        while !tl.is_empty() {
            tl.remove(0);
        }
        assert_eq!(tl.min_seq, 0);
        assert_eq!(tl.max_seq, 0);
    }

    #[test]
    fn account_slots_snapshot_noop_does_not_bump_core_revision() {
        let core = OrbitAppCore::open_in_memory().expect("in-memory core");
        let host_id = "host_slot_noop";
        {
            let mut guard = core.hosts.write().expect("hosts lock");
            guard.insert(
                host_id.to_string(),
                HostMemoryState::new(SavedHostProfile {
                    host_id: host_id.into(),
                    hostname: host_id.into(),
                    custom_name: None,
                    ssh_alias: None,
                    route_mode: HostRouteMode::Auto,
                    remote_daemon_port: 7474,
                    custom_direct_endpoint: None,
                    daemon_pubkey_b64: "pk".into(),
                    direct_endpoints: vec![],
                    relay_url: None,
                    pairing_secret: String::new(),
                    pairing_secret_updated_at_ms: 0,
                    mesh_participate: true,
                    state: HostConnectionState::OnlineDirect,
                }),
            );
        }

        let created_at = Utc::now();
        let make_msg = |slot_count: usize| WireMessage::AccountSlotsSnapshot {
            request_id: None,
            slots: (0..slot_count)
                .map(|i| ProviderAccountSlot {
                    slot_id: format!("slot_{i}"),
                    provider: ProviderKind::Codex,
                    label: format!("Slot {i}"),
                    isolation_kind: AccountIsolationKind::default(),
                    account_email: Some(format!("user{i}@example.com")),
                    is_system_default: i == 0,
                    principal_hash: None,
                    is_default: i == 0,
                    auth_state: AccountSlotAuthState::Ready,
                    cooldown_until: None,
                    created_at,
                    last_used_at: None,
                })
                .collect(),
            capabilities: Vec::new(),
            policy: AccountFailoverPolicy::default(),
            active_failovers: Vec::new(),
        };

        // First snapshot populates state and bumps revision.
        let rev0 = core.revision.load(Ordering::SeqCst);
        core.handle_inbound_wire(host_id, make_msg(1));
        let rev1 = core.revision.load(Ordering::SeqCst);
        assert!(
            rev1 > rev0,
            "initial AccountSlotsSnapshot should bump revision"
        );

        // Identical snapshot MUST be a strict no-op (no HostChanged revision storm).
        core.handle_inbound_wire(host_id, make_msg(1));
        assert_eq!(
            core.revision.load(Ordering::SeqCst),
            rev1,
            "identical AccountSlotsSnapshot must not bump core revision"
        );

        // Mutated snapshot MUST bump revision again.
        core.handle_inbound_wire(host_id, make_msg(2));
        assert!(
            core.revision.load(Ordering::SeqCst) > rev1,
            "changed AccountSlotsSnapshot should bump core revision"
        );
    }

    #[test]
    fn payload_affects_auxiliary_state_filters_search_and_foreground_shell_chunks() {
        let search_payload = TimelinePayload::ToolCall {
            call_id: "call_search".to_string(),
            status: ToolCallStatus::Running,
            detail: ToolCallDetail::Search {
                query: "fn main".to_string(),
                scope: None,
            },
            background_task: None,
        };
        assert!(
            !payload_affects_auxiliary_state(&search_payload),
            "non-background Search tool updates do not affect session insights"
        );

        let fg_shell_plain = TimelinePayload::ToolCall {
            call_id: "call_shell".to_string(),
            status: ToolCallStatus::Running,
            detail: ToolCallDetail::Shell {
                command: "cargo test".to_string(),
                cwd: None,
                exit_code: None,
                output_preview: Some("running 42 tests...\n".to_string()),
            },
            background_task: None,
        };
        assert!(
            !payload_affects_auxiliary_state(&fg_shell_plain),
            "foreground running shell chunks without URLs/bg markers should skip aux rebuild"
        );

        let fg_shell_with_url = TimelinePayload::ToolCall {
            call_id: "call_shell_url".to_string(),
            status: ToolCallStatus::Running,
            detail: ToolCallDetail::Shell {
                command: "vite".to_string(),
                cwd: None,
                exit_code: None,
                output_preview: Some("Local: http://localhost:5173/".to_string()),
            },
            background_task: None,
        };
        assert!(
            payload_affects_auxiliary_state(&fg_shell_with_url),
            "running shell chunk introducing localhost preview URL must mark aux dirty"
        );

        let fg_shell_completed = TimelinePayload::ToolCall {
            call_id: "call_shell".to_string(),
            status: ToolCallStatus::Completed,
            detail: ToolCallDetail::Shell {
                command: "cargo test".to_string(),
                cwd: None,
                exit_code: Some(0),
                output_preview: Some("ok".to_string()),
            },
            background_task: None,
        };
        assert!(
            payload_affects_auxiliary_state(&fg_shell_completed),
            "completed shell command must still update auxiliary state"
        );

        let bg_shell = TimelinePayload::ToolCall {
            call_id: "call_bg".to_string(),
            status: ToolCallStatus::Running,
            detail: ToolCallDetail::Shell {
                command: "sleep 30".to_string(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            background_task: Some(orbit_protocol::BackgroundTaskInfo {
                task_id: Some("bg_1".to_string()),
                label: Some("sleep 30".to_string()),
                log_path: None,
            }),
        };
        assert!(
            payload_affects_auxiliary_state(&bg_shell),
            "background shell tool updates must mark aux dirty"
        );
    }

    fn test_agent_summary(
        id: &str,
        parent: Option<&str>,
        status: AgentStatus,
        archived: bool,
    ) -> AgentSummary {
        let now = Utc::now();
        AgentSummary {
            agent_id: id.to_string(),
            workspace_id: "ws_test".to_string(),
            cwd: "/tmp".to_string(),
            title: id.to_string(),
            provider: ProviderKind::Codex,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status,
            parent_agent_id: parent.map(str::to_string),
            parent_host_id: None,
            latest_seq: 1,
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
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            archived_at: archived.then_some(now),
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: None,
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
        }
    }

    #[test]
    fn agent_has_running_subagents_matches_fleet_collector_across_ancestors_and_archived() {
        let mut hosts = HashMap::new();
        let mut host_a = HostMemoryState::new(SavedHostProfile {
            host_id: "host_a".into(),
            hostname: "host_a".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        host_a.agents.insert(
            "root".to_string(),
            test_agent_summary("root", None, AgentStatus::Idle, false),
        );
        host_a.agents.insert(
            "mid".to_string(),
            test_agent_summary("mid", Some("root"), AgentStatus::Idle, false),
        );
        host_a.agents.insert(
            "leaf_running".to_string(),
            test_agent_summary(
                "leaf_running",
                Some("mid"),
                AgentStatus::Running {
                    turn_id: "t1".into(),
                },
                false,
            ),
        );
        host_a.agents.insert(
            "other_root".to_string(),
            test_agent_summary("other_root", None, AgentStatus::Idle, false),
        );
        host_a.agents.insert(
            "archived_child".to_string(),
            test_agent_summary(
                "archived_child",
                Some("other_root"),
                AgentStatus::Running {
                    turn_id: "t2".into(),
                },
                true,
            ),
        );
        hosts.insert("host_a".to_string(), host_a);

        let fleet_parents = collect_parents_with_running_subagents(&hosts);
        for agent_id in [
            "root",
            "mid",
            "leaf_running",
            "other_root",
            "archived_child",
        ] {
            assert_eq!(
                agent_has_running_subagents(&hosts, "host_a", agent_id),
                fleet_parents.contains(&("host_a".to_string(), agent_id.to_string())),
                "parity mismatch for {agent_id}"
            );
        }
        assert!(agent_has_running_subagents(&hosts, "host_a", "root"));
        assert!(agent_has_running_subagents(&hosts, "host_a", "mid"));
        assert!(!agent_has_running_subagents(&hosts, "host_a", "other_root"));
    }

    #[test]
    fn reproject_changed_turns_reverse_index_widens_out_of_order_turn_id_and_preserves_lookup() {
        let core = OrbitAppCore::open_in_memory().expect("open core");
        let now = Utc::now();
        {
            let mut guard = core.hosts.write().expect("hosts lock");
            let mut mem = HostMemoryState::new(SavedHostProfile {
                host_id: "h_rev".into(),
                hostname: "h_rev".into(),
                custom_name: None,
                ssh_alias: None,
                route_mode: HostRouteMode::Auto,
                remote_daemon_port: 7474,
                custom_direct_endpoint: None,
                daemon_pubkey_b64: "pk".into(),
                direct_endpoints: vec![],
                relay_url: None,
                pairing_secret: String::new(),
                pairing_secret_updated_at_ms: 0,
                mesh_participate: true,
                state: HostConnectionState::OnlineDirect,
            });
            mem.agents.insert(
                "ag_turn".into(),
                test_agent_summary("ag_turn", None, AgentStatus::Idle, false),
            );
            guard.insert("h_rev".into(), mem);
        }

        let make_prompt = |seq: u64, turn_id: &str, text: &str| TimelineEvent {
            seq,
            epoch: 1,
            agent_id: "ag_turn".to_string(),
            turn_id: Some(turn_id.to_string()),
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                text: text.to_string(),
                message_id: format!("msg_{seq}"),
                badges: vec![],
            },
        };
        let make_reply = |seq: u64, turn_id: &str, item_id: &str, text: &str| TimelineEvent {
            seq,
            epoch: 1,
            agent_id: "ag_turn".to_string(),
            turn_id: Some(turn_id.to_string()),
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: item_id.to_string(),
                text: text.to_string(),
                streaming: false,
            },
        };

        core.handle_inbound_wire(
            "h_rev",
            WireMessage::TimelineCatchup {
                request_id: Uuid::new_v4(),
                agent_id: "ag_turn".into(),
                has_more: false,
                has_older_history: false,
                outline_prompts: Vec::new(),
                events: vec![
                    make_prompt(1, "t1", "First question"),
                    make_reply(2, "t1", "m1", "First answer"),
                    make_prompt(3, "t2", "Second question"),
                    make_reply(4, "t2", "m2", "Second answer"),
                ],
            },
        );
        let initial_stage = core.agent_stage("h_rev", "ag_turn");
        assert_eq!(initial_stage.turns.len(), 2);

        // Append a late-arriving event targeting turn "t1" at the tail; the O(1) reverse index
        // MUST widen reprojection back to turn 0 and stay identical to a clean full rebuild.
        core.handle_inbound_wire(
            "h_rev",
            WireMessage::TimelineLive {
                event: Box::new(make_reply(5, "t1", "m1_late", "Late addendum for t1")),
            },
        );
        let updated_stage = core.agent_stage("h_rev", "ag_turn");
        let guard = core.hosts.read().expect("hosts lock");
        let cached = guard
            .get("h_rev")
            .and_then(|h| h.stage_cache.get("ag_turn"))
            .expect("stage cache present");
        let (rebuilt_ids_by_turn, rebuilt_id_to_indices) =
            turns::build_turn_id_lookup(&cached.turns);
        assert_eq!(*cached.turn_ids_by_turn, rebuilt_ids_by_turn);
        assert_eq!(*cached.turn_id_to_indices, rebuilt_id_to_indices);

        let full_rebuilt =
            stage::process_timeline_turns_slice_borrowed(&cached.items, 0, 0, Some("/tmp"), false);
        assert_eq!(updated_stage.turns.len(), full_rebuilt.turns.len());
        for (inc, full) in updated_stage.turns.iter().zip(full_rebuilt.turns.iter()) {
            assert_eq!(inc.key, full.key);
            assert_eq!(inc.turn_index, full.turn_index);
            assert_eq!(inc.live_segments.len(), full.live_segments.len());
        }
    }

    #[test]
    fn concurrent_cold_stage_builds_for_same_agent_single_flight_and_reuse_cache() {
        let core = OrbitAppCore::open_in_memory().expect("open core");
        let now = Utc::now();
        {
            let mut guard = core.hosts.write().expect("hosts lock");
            let mut mem = HostMemoryState::new(SavedHostProfile {
                host_id: "h_sf".into(),
                hostname: "h_sf".into(),
                custom_name: None,
                ssh_alias: None,
                route_mode: HostRouteMode::Auto,
                remote_daemon_port: 7474,
                custom_direct_endpoint: None,
                daemon_pubkey_b64: "pk".into(),
                direct_endpoints: vec![],
                relay_url: None,
                pairing_secret: String::new(),
                pairing_secret_updated_at_ms: 0,
                mesh_participate: true,
                state: HostConnectionState::OnlineDirect,
            });
            mem.agents.insert(
                "ag_sf".into(),
                test_agent_summary("ag_sf", None, AgentStatus::Idle, false),
            );
            guard.insert("h_sf".into(), mem);
        }

        // Persist events into local replica so cold prehydration + build runs on first access.
        let mut events = Vec::new();
        for i in 0..20u64 {
            let base = i * 2 + 1;
            events.push(TimelineEvent {
                seq: base,
                epoch: 1,
                agent_id: "ag_sf".into(),
                turn_id: Some(format!("t{i}")),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    text: format!("Question {i}"),
                    message_id: format!("m_{base}"),
                    badges: vec![],
                },
            });
            events.push(TimelineEvent {
                seq: base + 1,
                epoch: 1,
                agent_id: "ag_sf".into(),
                turn_id: Some(format!("t{i}")),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: format!("a_{base}"),
                    text: format!("```rust\nfn answer_{i}() -> usize {{ {i} }}\n```\nDone {i}."),
                    streaming: false,
                },
            });
        }
        core.store
            .upsert_replica_timeline_events_batch_for_host("h_sf", &events)
            .expect("seed replica");

        let barrier = Arc::new(std::sync::Barrier::new(4));
        let mut handles = Vec::new();
        for _ in 0..4 {
            let core_c = Arc::clone(&core);
            let bar_c = Arc::clone(&barrier);
            handles.push(std::thread::spawn(move || {
                bar_c.wait();
                core_c.agent_stage("h_sf", "ag_sf")
            }));
        }
        let stages: Vec<stage::AgentStageView> = handles
            .into_iter()
            .map(|h| h.join().expect("join worker"))
            .collect();
        for stage in &stages {
            assert_eq!(stage.turns.len(), 20);
            // Single-flight guarantees only one cold build executes, leaving revision at 1.
            assert_eq!(stage.revision, 1);
        }
    }

    #[test]
    fn empty_noop_timeline_catchup_skips_redundant_timeline_changed_notification() {
        struct RecordingSub(Mutex<Vec<CoreNotification>>);
        impl CoreEventSubscriber for RecordingSub {
            fn on_notification(&self, event: CoreNotification) {
                self.0.lock().expect("lock").push(event);
            }
        }

        let core = OrbitAppCore::open_in_memory().expect("open core");
        let now = Utc::now();
        {
            let mut guard = core.hosts.write().expect("hosts lock");
            let mut mem = HostMemoryState::new(SavedHostProfile {
                host_id: "h_noop".into(),
                hostname: "h_noop".into(),
                custom_name: None,
                ssh_alias: None,
                route_mode: HostRouteMode::Auto,
                remote_daemon_port: 7474,
                custom_direct_endpoint: None,
                daemon_pubkey_b64: "pk".into(),
                direct_endpoints: vec![],
                relay_url: None,
                pairing_secret: String::new(),
                pairing_secret_updated_at_ms: 0,
                mesh_participate: true,
                state: HostConnectionState::OnlineDirect,
            });
            mem.agents.insert(
                "ag_noop".into(),
                test_agent_summary("ag_noop", None, AgentStatus::Idle, false),
            );
            guard.insert("h_noop".into(), mem);
        }

        core.handle_inbound_wire(
            "h_noop",
            WireMessage::TimelineCatchup {
                request_id: Uuid::new_v4(),
                agent_id: "ag_noop".into(),
                has_more: false,
                has_older_history: false,
                outline_prompts: Vec::new(),
                events: vec![TimelineEvent {
                    seq: 1,
                    epoch: 1,
                    agent_id: "ag_noop".into(),
                    turn_id: Some("t1".into()),
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        text: "hello".into(),
                        message_id: "m1".into(),
                        badges: vec![],
                    },
                }],
            },
        );
        // Populate warm stage cache as happens when the user opens the conversation.
        let stage = core.agent_stage("h_noop", "ag_noop");
        assert_eq!(stage.turns.len(), 1);

        let sub = Arc::new(RecordingSub(Mutex::new(Vec::new())));
        core.subscribe(sub.clone());

        // Incremental switch catchup with zero new events and unchanged outline / has_older.
        core.handle_inbound_wire(
            "h_noop",
            WireMessage::TimelineCatchup {
                request_id: Uuid::new_v4(),
                agent_id: "ag_noop".into(),
                has_more: false,
                has_older_history: false,
                outline_prompts: Vec::new(),
                events: Vec::new(),
            },
        );

        let received = sub.0.lock().expect("lock");
        assert!(
            !received.iter().any(|n| matches!(
                n,
                CoreNotification::TimelineChanged { host_id, agent_id, .. }
                    if host_id == "h_noop" && agent_id == "ag_noop"
            )),
            "expected no TimelineChanged on empty no-op catchup, got: {:?}",
            *received
        );
    }
}
