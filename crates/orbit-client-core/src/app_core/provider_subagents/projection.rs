//! Retry notices and the shared Stage projection for provider-native transcripts.

use super::*;

fn coalesce_provider_subagent_retry_events(
    mut events: Vec<ProviderSubagentEvent>,
) -> Vec<ProviderSubagentEvent> {
    // Compact the caller's snapshot. Only move an event after a previous run left a gap.
    let mut kept = 0;
    let mut read = 0;
    while let Some((event, rest)) = events[read..].split_first_mut() {
        let consumed = merge_retry_run(event, rest);
        if kept != read {
            events.swap(kept, read);
        }
        kept += 1;
        read += consumed;
    }
    events.truncate(kept);
    events
}

/// Fold adjacent retries into the first event, preserving its sequence and the last timestamp.
fn merge_retry_run(first: &mut ProviderSubagentEvent, rest: &[ProviderSubagentEvent]) -> usize {
    let TimelinePayload::Notice { level, message } = &mut first.payload else {
        return 1;
    };
    let Some(mut retry) = orbit_protocol::parse_api_retry_notice(message) else {
        return 1;
    };

    let mut consumed = 1;
    let mut following = rest;
    while let Some((event, tail)) = following.split_first()
        && let TimelinePayload::Notice {
            level: next_level,
            message: next_message,
        } = &event.payload
        && let Some(next) = orbit_protocol::parse_api_retry_notice(next_message)
    {
        if next.attempt >= retry.attempt {
            retry.attempt = next.attempt;
            if !next.detail.is_empty() {
                retry.detail = next.detail;
            }
        }
        retry.max_attempts = next.max_attempts.or(retry.max_attempts);
        retry.already_recovered |= next.already_recovered;
        if next_level == "error" {
            level.clone_from(next_level);
        }
        first.timestamp = event.timestamp;
        consumed += 1;
        following = tail;
    }

    let recovered = retry.already_recovered || progressed_after_retry(following);
    if recovered {
        "warning".clone_into(level);
    }
    *message = orbit_protocol::format_api_retry_notice_message(
        retry.attempt,
        retry.max_attempts,
        u32::try_from(consumed).unwrap_or(u32::MAX),
        recovered,
        &retry.detail,
    );
    consumed
}

fn progressed_after_retry(events: &[ProviderSubagentEvent]) -> bool {
    for event in events {
        match &event.payload {
            TimelinePayload::UserPrompt { .. } => return false,
            TimelinePayload::Notice { level, .. } if level == "error" => return false,
            TimelinePayload::AssistantThinking { .. }
            | TimelinePayload::ToolCall { .. }
            | TimelinePayload::PermissionRequest { .. }
            | TimelinePayload::QuestionRequest { .. } => return true,
            TimelinePayload::AssistantMessage {
                text, streaming, ..
            } if *streaming || !text.trim().is_empty() => return true,
            TimelinePayload::Notice { level, .. } if level == "wakeup" || level == "compaction" => {
                return true;
            }
            _ => {}
        }
    }
    false
}

impl OrbitAppCore {
    pub fn provider_subagent_timeline(
        &self,
        host_id: &str,
        parent_agent_id: &str,
        subagent_id: &str,
    ) -> Vec<ProviderSubagentEvent> {
        let raw = self
            .hosts
            .read()
            .ok()
            .and_then(|g| {
                g.get(host_id)?
                    .provider_subagent_timelines
                    .get(&(parent_agent_id.to_string(), subagent_id.to_string()))
                    .cloned()
            })
            .unwrap_or_default();
        coalesce_provider_subagent_retry_events(raw)
    }

    /// Projects a provider-native subagent's `TimelinePayload` stream through the exact same
    /// markdown / thinking / tool-coalescing stage pipeline as primary conversations.
    pub fn provider_subagent_turns(
        &self,
        host_id: &str,
        parent_agent_id: &str,
        subagent_id: &str,
        fallback_prompt: Option<&str>,
    ) -> Vec<StageTurnView> {
        let Ok(mut hosts) = self.hosts.write() else {
            return Vec::new();
        };
        let Some(host_state) = hosts.get_mut(host_id) else {
            return Vec::new();
        };

        let cwd = host_state
            .agents
            .get(parent_agent_id)
            .map(|a| a.cwd.clone());
        let key = (parent_agent_id.to_string(), subagent_id.to_string());
        let raw_events = host_state
            .provider_subagent_timelines
            .get(&key)
            .cloned()
            .unwrap_or_default();
        if !raw_events.is_empty() {
            host_state.touch_provider_subagent_lru(&key);
            host_state.enforce_provider_subagent_timeline_bounds(Some(&key));
        }
        let descriptor = host_state
            .provider_subagents
            .get(parent_agent_id)
            .and_then(|list| list.iter().find(|ps| ps.subagent_id == subagent_id))
            .cloned();

        // Match the main Stage lock order. Rendering only needs the snapshot and its host cache.
        let markdown_caches = Arc::clone(&host_state.markdown_caches);
        drop(hosts);

        let starts_with_prompt = raw_events
            .first()
            .is_some_and(|ev| matches!(ev.payload, TimelinePayload::UserPrompt { .. }));

        let resolved_prompt = fallback_prompt
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
            .or_else(|| {
                descriptor.as_ref().and_then(|d| {
                    let sub = d.subtitle.as_deref()?.trim();
                    if sub.is_empty()
                        || sub.eq_ignore_ascii_case("antigravity")
                        || sub.eq_ignore_ascii_case("codex")
                        || sub.eq_ignore_ascii_case("claude")
                        || sub.eq_ignore_ascii_case("claude code")
                    {
                        None
                    } else {
                        Some(sub.to_string())
                    }
                })
            });

        let mut timeline_events: Vec<TimelineEvent> =
            Vec::with_capacity(raw_events.len() + usize::from(!starts_with_prompt));

        if !starts_with_prompt && let Some(prompt_text) = resolved_prompt {
            let prompt_ts = raw_events
                .first()
                .map(|ev| ev.timestamp)
                .or_else(|| descriptor.as_ref().map(|d| d.created_at))
                .unwrap_or_else(Utc::now);
            timeline_events.push(TimelineEvent {
                seq: 0,
                epoch: 1,
                agent_id: subagent_id.to_string(),
                turn_id: None,
                timestamp: prompt_ts,
                payload: TimelinePayload::UserPrompt {
                    message_id: format!("sub_prompt_{subagent_id}"),
                    text: prompt_text,
                    badges: Vec::new(),
                },
            });
        }

        for ev in raw_events {
            timeline_events.push(TimelineEvent {
                seq: ev.seq,
                epoch: 1,
                agent_id: subagent_id.to_string(),
                turn_id: None,
                timestamp: ev.timestamp,
                payload: ev.payload,
            });
        }

        if timeline_events.is_empty() {
            return Vec::new();
        }

        let (all_resolved_perms, all_resolved_questions) = collect_resolved_gates(&timeline_events);
        let delivery_updates = collect_delivery_updates(&timeline_events);
        let cache_scope_id = format!("subagent:{parent_agent_id}:{subagent_id}");
        let mut items: Vec<TimelineItemView> = Vec::with_capacity(timeline_events.len());
        {
            let mut caches = markdown_caches.lock().unwrap_or_else(|p| p.into_inner());
            let StageMarkdownCaches { settled, streaming } = &mut *caches;
            for ev in &timeline_events {
                if let Some(item) = render_timeline_event_view(
                    &cache_scope_id,
                    cwd.as_deref(),
                    ev,
                    &all_resolved_perms,
                    &all_resolved_questions,
                    &delivery_updates,
                    false,
                    settled,
                    streaming,
                ) {
                    items.push(item);
                }
            }
        }

        if let Some(d) = descriptor.as_ref() {
            let terminal_status = match d.status {
                orbit_protocol::ProviderSubagentStatus::Running => None,
                orbit_protocol::ProviderSubagentStatus::Completed => {
                    Some(ToolCallStatus::Completed)
                }
                orbit_protocol::ProviderSubagentStatus::Failed
                | orbit_protocol::ProviderSubagentStatus::Canceled => Some(ToolCallStatus::Failed),
            };
            if let Some(status) = terminal_status {
                stage::settle_timeline_items_for_finished_session(&mut items, status);
            }
        }

        stage::process_timeline_turns_slice(&items, 0, 0, cwd.as_deref()).turns
    }
}
