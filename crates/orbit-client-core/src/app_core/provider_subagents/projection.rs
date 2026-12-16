//! Retry notices and the shared Stage projection for provider-native transcripts.

use super::*;

fn coalesce_provider_subagent_retry_events(
    events: &[ProviderSubagentEvent],
) -> Vec<ProviderSubagentEvent> {
    if events.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::with_capacity(events.len());
    let mut idx = 0;

    while idx < events.len() {
        let ev = &events[idx];
        let TimelinePayload::Notice { level, message } = &ev.payload else {
            out.push(ev.clone());
            idx += 1;
            continue;
        };
        let Some(first_parsed) = orbit_protocol::parse_api_retry_notice(message) else {
            out.push(ev.clone());
            idx += 1;
            continue;
        };

        let mut max_attempt = first_parsed.attempt;
        let mut max_attempts = first_parsed.max_attempts;
        let mut merged_count = 1u32;
        let mut any_error_level = level == "error";
        let mut any_already_recovered = first_parsed.already_recovered;
        let mut latest_detail = first_parsed.detail;
        let mut latest_ts = ev.timestamp;

        let mut scan = idx + 1;
        while scan < events.len() {
            if let TimelinePayload::Notice {
                level: l2,
                message: m2,
            } = &events[scan].payload
                && let Some(next_parsed) = orbit_protocol::parse_api_retry_notice(m2)
            {
                merged_count = merged_count.saturating_add(1);
                if next_parsed.attempt >= max_attempt {
                    max_attempt = next_parsed.attempt;
                    if !next_parsed.detail.is_empty() {
                        latest_detail = next_parsed.detail;
                    }
                }
                if next_parsed.max_attempts.is_some() {
                    max_attempts = next_parsed.max_attempts;
                }
                if l2 == "error" {
                    any_error_level = true;
                }
                if next_parsed.already_recovered {
                    any_already_recovered = true;
                }
                latest_ts = events[scan].timestamp;
                scan += 1;
                continue;
            }
            break;
        }

        let recovered = any_already_recovered || {
            let mut progressed = false;
            for later in &events[scan..] {
                match &later.payload {
                    TimelinePayload::UserPrompt { .. } => break,
                    TimelinePayload::Notice { level: l, .. } if l == "error" => break,
                    TimelinePayload::AssistantThinking { .. }
                    | TimelinePayload::ToolCall { .. }
                    | TimelinePayload::PermissionRequest { .. }
                    | TimelinePayload::QuestionRequest { .. } => {
                        progressed = true;
                        break;
                    }
                    TimelinePayload::AssistantMessage {
                        text, streaming, ..
                    } if *streaming || !text.trim().is_empty() => {
                        progressed = true;
                        break;
                    }
                    TimelinePayload::Notice { level: l, .. }
                        if l == "wakeup" || l == "compaction" =>
                    {
                        progressed = true;
                        break;
                    }
                    _ => {}
                }
            }
            progressed
        };
        let effective_level = if recovered {
            "warning".to_string()
        } else if any_error_level {
            "error".to_string()
        } else {
            level.clone()
        };
        let clean_msg = orbit_protocol::format_api_retry_notice_message(
            max_attempt,
            max_attempts,
            merged_count,
            recovered,
            &latest_detail,
        );
        out.push(ProviderSubagentEvent {
            seq: ev.seq,
            parent_agent_id: ev.parent_agent_id.clone(),
            subagent_id: ev.subagent_id.clone(),
            timestamp: latest_ts,
            payload: TimelinePayload::Notice {
                level: effective_level,
                message: clean_msg,
            },
        });
        idx = scan;
    }

    out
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
        coalesce_provider_subagent_retry_events(&raw)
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
