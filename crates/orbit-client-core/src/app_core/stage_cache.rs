//! Incremental stage projection cache, timeline prehydration, search, export, and subagent turns.

use super::*;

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
            call_id, status, ..
        } if *status != ToolCallStatus::Running => (ev.seq, 4, call_id.len()),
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

pub(super) fn pending_gate_items_equal(a: &[TimelineItemView], b: &[TimelineItemView]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    if a.is_empty() {
        return true;
    }
    a.iter().zip(b.iter()).all(|(lhs, rhs)| match (lhs, rhs) {
        (
            TimelineItemView::PermissionRequest {
                seq: s1,
                request_id: r1,
                title: t1,
                allowed_decisions: d1,
                resolved_decision: res1,
                guardian_assessment: g1,
                diff_files: df1,
                ..
            },
            TimelineItemView::PermissionRequest {
                seq: s2,
                request_id: r2,
                title: t2,
                allowed_decisions: d2,
                resolved_decision: res2,
                guardian_assessment: g2,
                diff_files: df2,
                ..
            },
        ) => {
            s1 == s2
                && r1 == r2
                && t1 == t2
                && d1 == d2
                && res1 == res2
                && g1.as_ref().map(|g| {
                    (
                        g.risk_level,
                        g.confidence.to_bits(),
                        g.decision,
                        g.reason.as_str(),
                    )
                }) == g2.as_ref().map(|g| {
                    (
                        g.risk_level,
                        g.confidence.to_bits(),
                        g.decision,
                        g.reason.as_str(),
                    )
                })
                && df1 == df2
        }
        (
            TimelineItemView::QuestionRequest {
                seq: s1,
                request_id: r1,
                questions: q1,
                resolved_answers: res1,
                ..
            },
            TimelineItemView::QuestionRequest {
                seq: s2,
                request_id: r2,
                questions: q2,
                resolved_answers: res2,
                ..
            },
        ) => s1 == s2 && r1 == r2 && q1.len() == q2.len() && res1 == res2,
        _ => false,
    })
}

pub(super) fn provider_subagent_logical_key(
    payload: &TimelinePayload,
) -> Option<(&'static str, String)> {
    match payload {
        TimelinePayload::AssistantThinking { item_id, .. } if !item_id.is_empty() => {
            Some(("thinking", item_id.clone()))
        }
        TimelinePayload::AssistantMessage { item_id, .. } if !item_id.is_empty() => {
            Some(("msg", item_id.clone()))
        }
        TimelinePayload::ToolCall { call_id, .. } if !call_id.is_empty() => {
            Some(("tool", call_id.clone()))
        }
        TimelinePayload::UserPrompt { message_id, .. } if !message_id.is_empty() => {
            Some(("user", message_id.clone()))
        }
        _ => None,
    }
}

pub(super) fn coalesce_provider_subagent_retry_events(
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

pub(super) fn collect_running_provider_subagent_parents(h: &HostMemoryState) -> Vec<String> {
    let mut parents: Vec<String> = h
        .provider_subagents
        .iter()
        .filter(|(parent_id, subs)| {
            !parent_id.starts_with("opt_")
                && subs
                    .iter()
                    .any(|s| s.status == orbit_protocol::ProviderSubagentStatus::Running)
        })
        .map(|(parent_id, _)| parent_id.clone())
        .collect();
    parents.sort();
    parents
}

pub(super) fn collect_provider_subagent_resubscriptions(
    h: &HostMemoryState,
) -> Vec<(String, String, u64)> {
    let mut keys: Vec<(String, String)> = h.subscribed_provider_subagents.iter().cloned().collect();
    if let Some(ref active) = h.active_provider_subagent
        && !keys.contains(active)
    {
        keys.push(active.clone());
    }
    keys.sort();
    keys.into_iter()
        .map(|(parent_id, sub_id)| {
            let since_seq = h
                .provider_subagent_timelines
                .get(&(parent_id.clone(), sub_id.clone()))
                .and_then(|list| list.iter().map(|e| e.seq).max())
                .unwrap_or(0);
            (parent_id, sub_id, since_seq)
        })
        .collect()
}

#[derive(Debug, Clone)]
pub(super) struct CandidateSearchHit {
    pub(super) host_id: String,
    pub(super) agent_id: String,
    pub(super) seq: u64,
    pub(super) turn_id: Option<String>,
    pub(super) role: String,
    pub(super) snippet: String,
    pub(super) timestamp_rfc3339: Option<String>,
    pub(super) bm25_score: f64,
    pub(super) agent_title: Option<String>,
    pub(super) cwd: Option<String>,
    pub(super) from_local: bool,
    pub(super) from_remote: bool,
}

impl CandidateSearchHit {
    pub(super) fn from_local(hit: orbit_store::MessageSearchHit) -> Self {
        Self {
            host_id: hit.host_id,
            agent_id: hit.agent_id,
            seq: hit.seq,
            turn_id: hit.turn_id,
            role: hit.role,
            snippet: hit.snippet,
            timestamp_rfc3339: hit.timestamp_rfc3339,
            bm25_score: if hit.rank.is_finite() { hit.rank } else { 0.0 },
            agent_title: None,
            cwd: None,
            from_local: true,
            from_remote: false,
        }
    }

    pub(super) fn from_remote(host_id: String, hit: RemoteMessageSearchHit) -> Self {
        Self {
            host_id,
            agent_id: hit.agent_id,
            seq: hit.seq,
            turn_id: hit.turn_id,
            role: hit.role,
            snippet: hit.snippet,
            timestamp_rfc3339: hit.timestamp,
            bm25_score: if hit.bm25_score.is_finite() {
                hit.bm25_score
            } else {
                0.0
            },
            agent_title: (!hit.agent_title.trim().is_empty()).then_some(hit.agent_title),
            cwd: (!hit.cwd.trim().is_empty()).then_some(hit.cwd),
            from_local: false,
            from_remote: true,
        }
    }
}

/// Lower score = better rank, preserving SQLite FTS5 BM25 convention (more negative is stronger)
/// while adding a gentle bounded recency bonus (`[-0.35, 0.0]`) so near-ties favor fresh hits.
pub(super) fn combined_search_rank_score(
    bm25_score: f64,
    timestamp_rfc3339: Option<&str>,
    now: chrono::DateTime<Utc>,
) -> f64 {
    let base = if bm25_score.is_finite() {
        bm25_score
    } else {
        0.0
    };
    let recency_bonus = timestamp_rfc3339
        .and_then(|ts| chrono::DateTime::parse_from_rfc3339(ts).ok())
        .map(|dt| {
            let age_secs = (now - dt.with_timezone(&Utc)).num_seconds().max(0) as f64;
            let age_days = age_secs / 86_400.0;
            -0.35 / (1.0 + age_days / 7.0)
        })
        .unwrap_or(0.0);
    base + recency_bonus
}

/// Merge local replica and remote daemon hits, deduplicating by `(host_id, agent_id, seq)` and
/// ranking deterministically by BM25 + recency.
pub(super) fn merge_and_rank_search_candidates(
    local: Vec<CandidateSearchHit>,
    remote: Vec<CandidateSearchHit>,
    now: chrono::DateTime<Utc>,
) -> Vec<CandidateSearchHit> {
    let mut by_key: HashMap<(String, String, u64), CandidateSearchHit> =
        HashMap::with_capacity(local.len() + remote.len());

    for cand in local {
        let key = (cand.host_id.clone(), cand.agent_id.clone(), cand.seq);
        by_key.entry(key).or_insert(cand);
    }

    for cand in remote {
        let key = (cand.host_id.clone(), cand.agent_id.clone(), cand.seq);
        if let Some(existing) = by_key.get_mut(&key) {
            existing.from_remote = true;
            if cand.bm25_score.is_finite() && cand.bm25_score < existing.bm25_score {
                existing.bm25_score = cand.bm25_score;
            }
            if existing.turn_id.is_none() && cand.turn_id.is_some() {
                existing.turn_id = cand.turn_id;
            }
            if existing
                .timestamp_rfc3339
                .as_deref()
                .map(str::trim)
                .is_none_or(str::is_empty)
                && cand.timestamp_rfc3339.is_some()
            {
                existing.timestamp_rfc3339 = cand.timestamp_rfc3339;
            }
            if existing.snippet.trim().is_empty() && !cand.snippet.trim().is_empty() {
                existing.snippet = cand.snippet;
            }
            if existing.agent_title.is_none() && cand.agent_title.is_some() {
                existing.agent_title = cand.agent_title;
            }
            if existing.cwd.is_none() && cand.cwd.is_some() {
                existing.cwd = cand.cwd;
            }
        } else {
            by_key.insert(key, cand);
        }
    }

    let mut merged: Vec<CandidateSearchHit> = by_key.into_values().collect();
    merged.sort_by(|a, b| {
        let sa = combined_search_rank_score(a.bm25_score, a.timestamp_rfc3339.as_deref(), now);
        let sb = combined_search_rank_score(b.bm25_score, b.timestamp_rfc3339.as_deref(), now);
        sa.total_cmp(&sb)
            .then_with(|| b.seq.cmp(&a.seq))
            .then_with(|| a.host_id.cmp(&b.host_id))
            .then_with(|| a.agent_id.cmp(&b.agent_id))
    });
    merged
}

pub(crate) fn merge_persisted_and_memory_timeline(
    persisted: Vec<TimelineEvent>,
    mem_events: Vec<TimelineEvent>,
) -> Vec<TimelineEvent> {
    if persisted.is_empty() {
        return mem_events;
    }
    if mem_events.is_empty() {
        return persisted;
    }

    let max_epoch = persisted
        .iter()
        .chain(mem_events.iter())
        .filter(|e| e.seq > 0)
        .map(|e| e.epoch)
        .max()
        .unwrap_or(0);

    let mut positive: Vec<TimelineEvent> = Vec::with_capacity(persisted.len() + mem_events.len());
    let mut persisted_seqs: HashSet<u64> = HashSet::with_capacity(persisted.len());
    let mut persisted_prompt_ids: HashSet<String> = HashSet::new();
    let mut persisted_prompt_texts: HashSet<String> = HashSet::new();

    for ev in persisted {
        if ev.seq > 0 {
            if max_epoch > 0 && ev.epoch < max_epoch {
                continue;
            }
            persisted_seqs.insert(ev.seq);
            if let TimelinePayload::UserPrompt {
                message_id, text, ..
            } = &ev.payload
            {
                if !message_id.is_empty() {
                    persisted_prompt_ids.insert(message_id.clone());
                }
                let trimmed = text.trim();
                if !trimmed.is_empty() {
                    persisted_prompt_texts.insert(trimmed.to_string());
                }
            }
            positive.push(ev);
        }
    }

    let mut optimistic: Vec<TimelineEvent> = Vec::new();
    for ev in mem_events {
        if ev.seq > 0 {
            if max_epoch > 0 && ev.epoch < max_epoch {
                continue;
            }
            if persisted_seqs.insert(ev.seq) {
                if let TimelinePayload::UserPrompt {
                    message_id, text, ..
                } = &ev.payload
                {
                    if !message_id.is_empty() {
                        persisted_prompt_ids.insert(message_id.clone());
                    }
                    let trimmed = text.trim();
                    if !trimmed.is_empty() {
                        persisted_prompt_texts.insert(trimmed.to_string());
                    }
                }
                positive.push(ev);
            }
        } else {
            let is_dup_prompt = matches!(
                &ev.payload,
                TimelinePayload::UserPrompt { message_id, text, .. }
                    if (!message_id.is_empty() && persisted_prompt_ids.contains(message_id))
                        || (!text.trim().is_empty() && persisted_prompt_texts.contains(text.trim()))
            );
            if !is_dup_prompt {
                optimistic.push(ev);
            }
        }
    }

    positive.sort_by_key(|e| e.seq);
    positive.extend(optimistic);
    positive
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

pub(super) fn payload_affects_auxiliary_state(payload: &TimelinePayload) -> bool {
    match payload {
        TimelinePayload::AssistantThinking { .. } => false,
        TimelinePayload::AssistantMessage { text, .. } => {
            (contains_ascii_case_insensitive_str(text, "http://")
                || contains_ascii_case_insensitive_str(text, "https://"))
                && (contains_ascii_case_insensitive_str(text, "localhost")
                    || contains_ascii_case_insensitive_str(text, "127.0.0.1")
                    || contains_ascii_case_insensitive_str(text, "0.0.0.0")
                    || contains_ascii_case_insensitive_str(text, "[::1]"))
        }
        _ => true,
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
    fn replica_timeline_tail_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        limit: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), orbit_store::StoreError> {
        let (evs, has_older) = self
            .store
            .fetch_replica_timeline_tail_for_host(host_id, agent_id, limit)?;
        if !evs.is_empty() || host_id.is_empty() {
            Ok((evs, has_older))
        } else {
            // Fallback ONLY for legacy un-attributed rows (`host_id = ""`), never another host.
            self.store
                .fetch_replica_timeline_tail_for_host("", agent_id, limit)
        }
    }

    fn replica_has_older_for_host(&self, host_id: &str, agent_id: &str) -> bool {
        if self
            .store
            .get_replica_has_older_for_host(host_id, agent_id)
            .unwrap_or(false)
        {
            return true;
        }
        !host_id.is_empty()
            && self
                .store
                .get_replica_has_older_for_host("", agent_id)
                .unwrap_or(false)
    }

    fn replica_outline_prompts_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Option<Vec<TimelineOutlinePrompt>> {
        let scoped = self
            .store
            .fetch_replica_outline_prompts_for_host(host_id, agent_id)
            .ok()?;
        if !scoped.is_empty() || host_id.is_empty() {
            Some(scoped)
        } else {
            self.store
                .fetch_replica_outline_prompts_for_host("", agent_id)
                .ok()
        }
    }

    fn replica_contiguous_seq_for_host(&self, host_id: &str, agent_id: &str) -> u64 {
        let scoped = self
            .store
            .get_replica_contiguous_seq_for_host(host_id, agent_id)
            .unwrap_or(0);
        if scoped > 0 || host_id.is_empty() {
            scoped
        } else {
            self.store
                .get_replica_contiguous_seq_for_host("", agent_id)
                .unwrap_or(0)
        }
    }

    fn replica_timeline_before_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        before_seq: u64,
        limit: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), orbit_store::StoreError> {
        let (evs, has_more) = self
            .store
            .fetch_replica_timeline_before_for_host(host_id, agent_id, before_seq, limit)?;
        if !evs.is_empty() || host_id.is_empty() {
            Ok((evs, has_more))
        } else {
            self.store
                .fetch_replica_timeline_before_for_host("", agent_id, before_seq, limit)
        }
    }

    fn replica_has_timeline_before_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        before_seq: u64,
    ) -> bool {
        if self
            .store
            .has_replica_timeline_before_for_host(host_id, agent_id, before_seq)
            .unwrap_or(false)
        {
            return true;
        }
        !host_id.is_empty()
            && self
                .store
                .has_replica_timeline_before_for_host("", agent_id, before_seq)
                .unwrap_or(false)
    }

    fn replica_timeline_all_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<Vec<TimelineEvent>, orbit_store::StoreError> {
        let evs = self
            .store
            .fetch_replica_timeline_all_for_host(host_id, agent_id)?;
        if !evs.is_empty() || host_id.is_empty() {
            Ok(evs)
        } else {
            self.store.fetch_replica_timeline_all_for_host("", agent_id)
        }
    }

    pub(super) fn prehydrate_timeline_outside_lock(&self, host_id: &str, agent_id: &str) {
        if agent_id.starts_with("opt_") {
            return;
        }
        let already_loaded = self.hosts.read().ok().is_none_or(|guard| {
            guard
                .get(host_id)
                .is_none_or(|h| h.timelines.contains_key(agent_id))
        });
        if already_loaded {
            return;
        }
        let Ok((cached, local_has_older)) =
            self.replica_timeline_tail_for_host(host_id, agent_id, 300)
        else {
            return;
        };
        if cached.is_empty() {
            return;
        }
        let remote_has_older = self.replica_has_older_for_host(host_id, agent_id);
        let replica_outline = self.replica_outline_prompts_for_host(host_id, agent_id);
        let mut coalesced = Vec::with_capacity(cached.len());
        for ev in cached {
            coalesce_or_push_timeline(&mut coalesced, ev);
        }
        if let Ok(mut guard) = self.hosts.write()
            && let Some(host_state) = guard.get_mut(host_id)
            && !host_state.timelines.contains_key(agent_id)
        {
            if let Some(ref outline) = replica_outline {
                host_state.merge_outline_prompts(agent_id, outline);
            }
            host_state
                .timelines
                .insert(agent_id.to_string(), coalesced.into());
            host_state
                .timeline_has_older
                .insert(agent_id.to_string(), local_has_older || remote_has_older);
            host_state.mark_stage_dirty(agent_id, 0, true);
        }
    }

    pub(super) fn ensure_stage_fresh_and_read<R>(
        &self,
        host_id: &str,
        agent_id: &str,
        reader: impl FnOnce(Option<&AgentCardView>, Option<&CachedAgentStage>) -> R,
    ) -> R {
        // Fast path: serve warm, clean stage cache under a shared read lock (zero cloning of turns).
        let fast_snapshot = self.hosts.read().ok().and_then(|read_guard| {
            let host_state = read_guard.get(host_id)?;
            if host_state.stage_dirty.contains_key(agent_id) {
                return None;
            }
            let cached = Arc::clone(host_state.stage_cache.get(agent_id)?);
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
        });
        if let Some((card, cached)) = fast_snapshot {
            return reader(card.as_ref(), Some(cached.as_ref()));
        }

        // Hydrate from local SQLite replica OUTSIDE `self.hosts` locks.
        self.prehydrate_timeline_outside_lock(host_id, agent_id);

        enum StageReadSnapshot {
            Ready(Option<AgentCardView>, Arc<CachedAgentStage>),
            Build {
                snapshot_epoch: u64,
                dirty: Option<StageDirtyState>,
                prev_cached: Option<Arc<CachedAgentStage>>,
                raw_events: Vec<Arc<TimelineEvent>>,
                full_outline: Vec<TimelineOutlinePrompt>,
                provider_subagents: Vec<ProviderSubagentDescriptor>,
                split_finish_reports: bool,
                current_agent_card: Option<AgentCardView>,
                host_agent_cards: Vec<AgentCardView>,
                fleet_nodes: Vec<crate::subagents::FleetAgentNodeRef>,
                markdown_caches: Arc<Mutex<StageMarkdownCaches>>,
                latest_seq: u64,
            },
        }

        const MAX_STAGE_BUILD_ATTEMPTS: usize = 3;
        let mut final_committed: Option<(Option<AgentCardView>, Arc<CachedAgentStage>)> = None;
        let mut fallback_result: Option<(Option<AgentCardView>, Arc<CachedAgentStage>)> = None;

        for attempt in 0..MAX_STAGE_BUILD_ATTEMPTS {
            let snapshot = {
                let Ok(read_guard) = self.hosts.read() else {
                    return reader(None, None);
                };
                let Some(host_state) = read_guard.get(host_id) else {
                    return reader(None, None);
                };
                let prefs_snapshot = self.thread_prefs.read().ok();
                let dirty_opt = host_state.stage_dirty.get(agent_id).cloned();
                let prev_cached_opt = host_state.stage_cache.get(agent_id).cloned();

                if dirty_opt.is_none()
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
                    StageReadSnapshot::Ready(current_agent_card, cached)
                } else {
                    let timeline = host_state.timelines.get(agent_id);
                    let raw_events_len = timeline.map_or(0, |t| t.events.len());
                    let needs_aux_or_meta = prev_cached_opt.is_none()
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
                        let current_card = host_state.agents.get(agent_id).map(&card_for);
                        let host_cards: Vec<AgentCardView> =
                            host_state.agents.values().map(&card_for).collect();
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
                        .map(|timeline| timeline.events.clone())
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
                    StageReadSnapshot::Build {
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
                        current_agent_card,
                        host_agent_cards,
                        fleet_nodes,
                        markdown_caches: Arc::clone(&host_state.markdown_caches),
                        latest_seq,
                    }
                }
            };

            let (
                snapshot_epoch,
                dirty,
                prev_cached,
                raw_events,
                full_outline,
                provider_subagents,
                split_finish_reports,
                current_agent_card,
                host_agent_cards,
                fleet_nodes,
                markdown_caches,
                latest_seq,
            ) = match snapshot {
                StageReadSnapshot::Ready(card, cached) => {
                    return reader(card.as_ref(), Some(cached.as_ref()));
                }
                StageReadSnapshot::Build {
                    snapshot_epoch,
                    dirty,
                    prev_cached,
                    raw_events,
                    full_outline,
                    provider_subagents,
                    split_finish_reports,
                    current_agent_card,
                    host_agent_cards,
                    fleet_nodes,
                    markdown_caches,
                    latest_seq,
                } => (
                    snapshot_epoch,
                    dirty,
                    prev_cached,
                    raw_events,
                    full_outline,
                    provider_subagents,
                    split_finish_reports,
                    current_agent_card,
                    host_agent_cards,
                    fleet_nodes,
                    markdown_caches,
                    latest_seq,
                ),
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
            let force_full = prev_cached.is_none()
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
                let suffix_reuse_prefix: Option<(usize, &CachedAgentStage)> =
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
                    });

                {
                    let mut caches = markdown_caches.lock().unwrap_or_else(|p| p.into_inner());
                    let StageMarkdownCaches { settled, streaming } = &mut *caches;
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
                            None => render_timeline_event_view(
                                agent_id,
                                cwd,
                                ev,
                                &all_resolved_perms,
                                &all_resolved_questions,
                                &delivery_updates,
                                ev_idx >= highlight_floor,
                                settled,
                                streaming,
                            )
                            .map(Arc::new),
                        };
                        if let Some(ref item) = rendered {
                            items.push(Arc::clone(item));
                        }
                        rendered_by_event.push(rendered);
                    }
                }

                // Incremental head-prepend turn reuse: when older history events were prepended
                // onto an unchanged suffix, only re-project the newly prepended prefix + Turn 0
                // boundary and reuse `prev.turns[1..]` via O(1) `Arc::clone` (normalizing
                // `turn_index` lazily on the sliced views returned to callers).
                let (next_turns, next_turn_item_starts): (Vec<Arc<StageTurnView>>, Vec<usize>) =
                    if !split_finish_reports
                        && let Some((_, prev)) = suffix_reuse_prefix
                        && prev.turns.len() > 1
                        && prev.turn_item_starts.len() == prev.turns.len()
                        && items.len() >= prev.items.len()
                        && prev.turns[1..]
                            .iter()
                            .all(|t| !t.key.starts_with("turn-init-idx-"))
                    {
                        let prefix_items = items.len() - prev.items.len();
                        let old_t1_start = prev.turn_item_starts[1];
                        let boundary_item_end = prefix_items + old_t1_start;
                        let suffix_items_match = boundary_item_end <= items.len()
                            && items[boundary_item_end..]
                                .iter()
                                .zip(prev.items[old_t1_start..].iter())
                                .all(|(a, b)| Arc::ptr_eq(a, b));
                        let prefix_turn_ids: HashSet<&str> = items[..boundary_item_end]
                            .iter()
                            .filter_map(|it| it.turn_id())
                            .collect();
                        let no_cross_turn_id = suffix_items_match
                            && (prefix_turn_ids.is_empty()
                                || !items[boundary_item_end..].iter().any(|it| {
                                    it.turn_id()
                                        .is_some_and(|tid| prefix_turn_ids.contains(tid))
                                }));
                        if no_cross_turn_id {
                            let head_sliced = stage::process_timeline_turns_slice_borrowed(
                                &items[..boundary_item_end],
                                0,
                                0,
                                cwd,
                                false,
                            );
                            let mut merged_turns = Vec::with_capacity(
                                head_sliced.turns.len() + prev.turns.len().saturating_sub(1),
                            );
                            merged_turns.extend(head_sliced.turns.into_iter().map(Arc::new));
                            merged_turns.extend(prev.turns[1..].iter().cloned());

                            let mut merged_starts = Vec::with_capacity(
                                head_sliced.turn_item_starts.len()
                                    + prev.turn_item_starts.len().saturating_sub(1),
                            );
                            merged_starts.extend(head_sliced.turn_item_starts);
                            merged_starts.extend(
                                prev.turn_item_starts[1..].iter().map(|&s| s + prefix_items),
                            );
                            (merged_turns, merged_starts)
                        } else {
                            let sliced = stage::process_timeline_turns_slice_borrowed(
                                &items,
                                0,
                                0,
                                cwd,
                                split_finish_reports,
                            );
                            (
                                sliced.turns.into_iter().map(Arc::new).collect(),
                                sliced.turn_item_starts,
                            )
                        }
                    } else {
                        let sliced = stage::process_timeline_turns_slice_borrowed(
                            &items,
                            0,
                            0,
                            cwd,
                            split_finish_reports,
                        );
                        (
                            sliced.turns.into_iter().map(Arc::new).collect(),
                            sliced.turn_item_starts,
                        )
                    };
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
                let next_aux_rev = match prev_cached.as_deref() {
                    Some(prev) => {
                        let aux_changed = !pending_gate_items_equal(
                            &prev.pending_permissions,
                            &pending_permissions,
                        ) || !pending_gate_items_equal(
                            &prev.pending_questions,
                            &pending_questions,
                        ) || *prev.pending_plan_approval != pending_plan_approval
                            || *prev.session_turn_diffs != session_turn_diffs
                            || *prev.insights != insights;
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
                Arc::new(CachedAgentStage {
                    rendered_by_event,
                    event_reuse_keys,
                    items,
                    event_to_item_idx,
                    turns: next_turns,
                    turn_item_starts: next_turn_item_starts,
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
                    latest_seq,
                    built_epoch: snapshot_epoch,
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

                    {
                        let mut caches = markdown_caches.lock().unwrap_or_else(|p| p.into_inner());
                        let StageMarkdownCaches { settled, streaming } = &mut *caches;
                        for ev in raw_events.iter().skip(clamped_idx) {
                            cached.event_to_item_idx.push(cached.items.len());
                            cached.event_reuse_keys.push(immutable_event_reuse_key(ev));
                            let rendered = render_timeline_event_view(
                                agent_id,
                                cwd,
                                ev,
                                &all_resolved_perms,
                                &all_resolved_questions,
                                &delivery_updates,
                                true,
                                settled,
                                streaming,
                            )
                            .map(Arc::new);
                            if let Some(ref item) = rendered {
                                cached.items.push(Arc::clone(item));
                            }
                            cached.rendered_by_event.push(rendered);
                        }
                    }

                    replace_from_turn_idx = if cached.turn_item_starts.is_empty() {
                        0
                    } else {
                        cached
                            .turn_item_starts
                            .partition_point(|&start| start <= base_item_idx)
                            .saturating_sub(1)
                    };
                    while replace_from_turn_idx > 0
                        && cached.turn_item_starts[replace_from_turn_idx]
                            == cached.turn_item_starts[replace_from_turn_idx - 1]
                    {
                        replace_from_turn_idx -= 1;
                    }
                    // Fixpoint widening (R8-02 / R9-02): scan the ENTIRE replay range
                    // `cached.items[start_item_idx..]` (not just newly appended `base_item_idx..`)
                    // until fixed point so any item in the replayed suffix whose authoritative
                    // `turn_id` belongs to an earlier preserved turn pulls `replace_from_turn_idx`
                    // back to that turn, keeping incremental projection identical to cold replay.
                    let stage_turn_matches_id = |t: &stage::StageTurnView, tid: &str| -> bool {
                        if t.user_prompt.as_ref().and_then(TimelineItemView::turn_id) == Some(tid)
                            || t.agent_message.as_ref().and_then(TimelineItemView::turn_id)
                                == Some(tid)
                            || t.terminal_reply
                                .as_ref()
                                .and_then(TimelineItemView::turn_id)
                                == Some(tid)
                            || t.last_assistant_reply
                                .as_ref()
                                .and_then(TimelineItemView::turn_id)
                                == Some(tid)
                            || t.folded_steps.iter().any(|it| it.turn_id() == Some(tid))
                            || t.notices.iter().any(|it| it.turn_id() == Some(tid))
                        {
                            return true;
                        }
                        t.live_segments.iter().any(|seg| match seg {
                            stage::TurnLiveSegmentView::StepGroup { items, .. } => {
                                items.iter().any(|it| it.turn_id() == Some(tid))
                            }
                            stage::TurnLiveSegmentView::AssistantMessage { item, .. }
                            | stage::TurnLiveSegmentView::AgentMessage { item, .. }
                            | stage::TurnLiveSegmentView::Notice { item, .. } => {
                                item.turn_id() == Some(tid)
                            }
                            stage::TurnLiveSegmentView::Compaction { .. }
                            | stage::TurnLiveSegmentView::Wakeup { .. } => false,
                        })
                    };
                    let start_item_idx = loop {
                        while replace_from_turn_idx > 0
                            && cached.turn_item_starts[replace_from_turn_idx]
                                == cached.turn_item_starts[replace_from_turn_idx - 1]
                        {
                            replace_from_turn_idx -= 1;
                        }
                        let candidate_start = if replace_from_turn_idx == 0 {
                            0
                        } else {
                            cached.turn_item_starts[replace_from_turn_idx]
                        };
                        let mut widened = replace_from_turn_idx;
                        for item in &cached.items[candidate_start..] {
                            if let Some(tid) = item.turn_id()
                                && let Some(earlier_idx) = cached.turns[..widened]
                                    .iter()
                                    .rposition(|t| stage_turn_matches_id(t.as_ref(), tid))
                            {
                                widened = earlier_idx;
                            }
                        }
                        if widened == replace_from_turn_idx {
                            break candidate_start;
                        }
                        replace_from_turn_idx = widened;
                    };
                    cached.turns.truncate(replace_from_turn_idx);
                    cached.turn_item_starts.truncate(replace_from_turn_idx);

                    let sliced = stage::process_timeline_turns_slice_borrowed(
                        &cached.items,
                        start_item_idx,
                        replace_from_turn_idx as u32,
                        cwd,
                        split_finish_reports,
                    );
                    cached.turns.extend(sliced.turns.into_iter().map(Arc::new));
                    cached.turn_item_starts.extend(sliced.turn_item_starts);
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
                    let aux_changed = !pending_gate_items_equal(
                        &cached.pending_permissions,
                        &pending_permissions,
                    ) || !pending_gate_items_equal(
                        &cached.pending_questions,
                        &pending_questions,
                    ) || *cached.pending_plan_approval != pending_plan_approval
                        || *cached.session_turn_diffs != session_turn_diffs
                        || *cached.insights != insights;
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
                        let has_armed_timer =
                            collect_agents_with_armed_timers(host_state).contains(agent_id);
                        let has_active_goal =
                            collect_agents_with_active_goals(host_state).contains(agent_id);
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

        match final_committed.or(fallback_result) {
            Some((latest_card, stage)) => reader(latest_card.as_ref(), Some(stage.as_ref())),
            None => reader(None, None),
        }
    }

    pub(super) fn apply_foreground_trailing_anchor(
        turns: &mut [crate::stage::StageTurnView],
        active_turn_key: Option<&str>,
        agent: Option<&AgentCardView>,
    ) {
        let Some(fg_ms) = agent.and_then(|a| {
            a.is_foreground_running
                .then_some(a.foreground_started_at_ms)
                .flatten()
        }) else {
            return;
        };
        if let Some(key) = active_turn_key {
            if let Some(target) = turns.iter_mut().find(|t| t.key == key) {
                target.trailing_activity_started_at_ms = Some(fg_ms);
            }
        } else if let Some(last) = turns.last_mut() {
            last.trailing_activity_started_at_ms = Some(fg_ms);
        }
    }

    pub fn agent_stage(&self, host_id: &str, agent_id: &str) -> crate::stage::AgentStageView {
        self.ensure_stage_fresh_and_read(host_id, agent_id, |agent, cached| match cached {
            Some(c) => {
                let active_turn_key = crate::stage::resolve_active_turn_key_borrowed(
                    &c.turns,
                    agent,
                    &c.pending_permissions,
                    &c.pending_questions,
                );
                let mut turns: Vec<crate::stage::StageTurnView> = c
                    .turns
                    .iter()
                    .enumerate()
                    .map(|(idx, t)| {
                        let mut view = (**t).clone();
                        view.turn_index = idx as u32;
                        view
                    })
                    .collect();
                Self::apply_foreground_trailing_anchor(
                    &mut turns,
                    active_turn_key.as_deref(),
                    agent,
                );
                crate::stage::AgentStageView {
                    revision: c.stage_revision,
                    host_id: host_id.to_string(),
                    agent: agent.cloned(),
                    turns,
                    pending_permissions: (*c.pending_permissions).clone(),
                    pending_questions: (*c.pending_questions).clone(),
                    pending_plan_approval: (*c.pending_plan_approval).clone(),
                    session_turn_diffs: (*c.session_turn_diffs).clone(),
                    insights: (*c.insights).clone(),
                    latest_seq: c.latest_seq,
                }
            }
            None => crate::stage::AgentStageView {
                revision: 0,
                host_id: host_id.to_string(),
                agent: agent.cloned(),
                turns: Vec::new(),
                pending_permissions: Vec::new(),
                pending_questions: Vec::new(),
                pending_plan_approval: None,
                session_turn_diffs: Vec::new(),
                insights: crate::stage::SessionInsightsView::default(),
                latest_seq: agent.map(|a| a.latest_seq).unwrap_or(0),
            },
        })
    }

    pub fn agent_stage_delta(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
    ) -> crate::stage::AgentStageDeltaView {
        self.agent_stage_delta_with_options(host_id, agent_id, since_revision, None, None)
    }

    pub fn agent_stage_delta_with_aux(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
        since_aux_revision: Option<u64>,
    ) -> crate::stage::AgentStageDeltaView {
        self.agent_stage_delta_with_options(
            host_id,
            agent_id,
            since_revision,
            since_aux_revision,
            None,
        )
    }

    pub fn agent_stage_delta_with_options(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
        since_aux_revision: Option<u64>,
        tail_turn_limit: Option<usize>,
    ) -> crate::stage::AgentStageDeltaView {
        let mut delta = self.ensure_stage_fresh_and_read(host_id, agent_id, |agent, cached| {
            let Some(c) = cached else {
                return crate::stage::AgentStageDeltaView {
                    revision: 0,
                    host_id: host_id.to_string(),
                    agent: agent.cloned(),
                    replace_from_turn_index: 0,
                    window_start_turn_index: 0,
                    changed_turns: Vec::new(),
                    total_turn_count: 0,
                    pending_permissions: Vec::new(),
                    pending_questions: Vec::new(),
                    pending_plan_approval: None,
                    session_turn_diffs: Vec::new(),
                    insights: crate::stage::SessionInsightsView::default(),
                    latest_seq: agent.map(|a| a.latest_seq).unwrap_or(0),
                    reset: since_revision > 0,
                    aux_revision: 0,
                    aux_unchanged: false,
                    has_older_turns: false,
                    has_older_history: false,
                    oldest_loaded_seq: 0,
                    active_turn_key: None,
                };
            };

            let total_turns = c.turns.len();
            let active_turn_key = crate::stage::resolve_active_turn_key_borrowed(
                &c.turns,
                agent,
                &c.pending_permissions,
                &c.pending_questions,
            );
            if since_revision == c.stage_revision {
                let aux_unchanged =
                    matches!(since_aux_revision, Some(prev_aux) if prev_aux == c.aux_revision);
                return crate::stage::AgentStageDeltaView {
                    revision: c.stage_revision,
                    host_id: host_id.to_string(),
                    agent: agent.cloned(),
                    replace_from_turn_index: total_turns as u32,
                    window_start_turn_index: 0,
                    changed_turns: Vec::new(),
                    total_turn_count: total_turns as u32,
                    pending_permissions: if aux_unchanged {
                        Vec::new()
                    } else {
                        (*c.pending_permissions).clone()
                    },
                    pending_questions: if aux_unchanged {
                        Vec::new()
                    } else {
                        (*c.pending_questions).clone()
                    },
                    pending_plan_approval: if aux_unchanged {
                        None
                    } else {
                        (*c.pending_plan_approval).clone()
                    },
                    session_turn_diffs: if aux_unchanged {
                        Vec::new()
                    } else {
                        (*c.session_turn_diffs).clone()
                    },
                    insights: if aux_unchanged {
                        crate::stage::SessionInsightsView::default()
                    } else {
                        (*c.insights).clone()
                    },
                    latest_seq: c.latest_seq,
                    reset: false,
                    aux_revision: c.aux_revision,
                    aux_unchanged,
                    has_older_turns: false,
                    has_older_history: false,
                    oldest_loaded_seq: 0,
                    active_turn_key,
                };
            }

            let needs_reset = since_revision == 0
                || since_revision > c.stage_revision
                || since_revision < c.last_reset_revision
                || since_revision < c.history_floor_revision;

            let (replace_from, window_start) = if needs_reset {
                let start = match tail_turn_limit {
                    Some(limit) if limit > 0 && total_turns > limit => total_turns - limit,
                    _ => 0,
                };
                (start, start)
            } else {
                let from = c
                    .delta_history
                    .iter()
                    .filter(|(rev, _)| *rev > since_revision)
                    .map(|(_, idx)| *idx)
                    .min()
                    .unwrap_or(total_turns)
                    .min(total_turns);
                (from, 0)
            };

            let aux_unchanged = !needs_reset
                && matches!(since_aux_revision, Some(prev_aux) if prev_aux == c.aux_revision);

            let mut changed_turns: Vec<crate::stage::StageTurnView> = c.turns[replace_from..]
                .iter()
                .enumerate()
                .map(|(offset, t)| {
                    let mut view = (**t).clone();
                    view.turn_index = (replace_from + offset) as u32;
                    view
                })
                .collect();
            Self::apply_foreground_trailing_anchor(
                &mut changed_turns,
                active_turn_key.as_deref(),
                agent,
            );

            crate::stage::AgentStageDeltaView {
                revision: c.stage_revision,
                host_id: host_id.to_string(),
                agent: agent.cloned(),
                replace_from_turn_index: replace_from as u32,
                window_start_turn_index: window_start as u32,
                changed_turns,
                total_turn_count: total_turns as u32,
                pending_permissions: if aux_unchanged {
                    Vec::new()
                } else {
                    (*c.pending_permissions).clone()
                },
                pending_questions: if aux_unchanged {
                    Vec::new()
                } else {
                    (*c.pending_questions).clone()
                },
                pending_plan_approval: if aux_unchanged {
                    None
                } else {
                    (*c.pending_plan_approval).clone()
                },
                session_turn_diffs: if aux_unchanged {
                    Vec::new()
                } else {
                    (*c.session_turn_diffs).clone()
                },
                insights: if aux_unchanged {
                    crate::stage::SessionInsightsView::default()
                } else {
                    (*c.insights).clone()
                },
                latest_seq: c.latest_seq,
                reset: needs_reset,
                aux_revision: c.aux_revision,
                aux_unchanged,
                has_older_turns: window_start > 0,
                has_older_history: false,
                oldest_loaded_seq: 0,
                active_turn_key,
            }
        });
        if delta.revision > 0
            && let Ok(guard) = self.hosts.read()
            && let Some(h) = guard.get(host_id)
        {
            let oldest_seq = h
                .timelines
                .get(agent_id)
                .and_then(|evs| evs.iter().filter(|e| e.seq > 0).map(|e| e.seq).min())
                .unwrap_or(0);
            let remote_has_older = h.effective_timeline_has_older(agent_id, oldest_seq);
            delta.oldest_loaded_seq = oldest_seq;
            delta.has_older_history = remote_has_older;
            delta.has_older_turns = delta.window_start_turn_index > 0 || remote_has_older;
        }
        delta
    }

    pub fn agent_stage_delta_windowed(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
        since_aux_revision: Option<u64>,
        turn_limit: Option<u32>,
        since_window_start_turn_index: Option<u32>,
    ) -> crate::stage::AgentStageDeltaView {
        let base = self.ensure_stage_fresh_and_read(host_id, agent_id, |agent, cached| {
            let Some(c) = cached else {
                return (
                    crate::stage::AgentStageDeltaView {
                        revision: 0,
                        host_id: host_id.to_string(),
                        agent: agent.cloned(),
                        replace_from_turn_index: 0,
                        changed_turns: Vec::new(),
                        total_turn_count: 0,
                        pending_permissions: Vec::new(),
                        pending_questions: Vec::new(),
                        pending_plan_approval: None,
                        session_turn_diffs: Vec::new(),
                        insights: crate::stage::SessionInsightsView::default(),
                        latest_seq: agent.map(|a| a.latest_seq).unwrap_or(0),
                        reset: since_revision > 0,
                        aux_revision: 0,
                        aux_unchanged: false,
                        window_start_turn_index: 0,
                        has_older_turns: false,
                        has_older_history: false,
                        oldest_loaded_seq: 0,
                        active_turn_key: None,
                    },
                    None,
                );
            };

            let total_turns = c.turns.len();
            let active_turn_key = crate::stage::resolve_active_turn_key_borrowed(
                &c.turns,
                agent,
                &c.pending_permissions,
                &c.pending_questions,
            );
            let capped_limit = turn_limit.filter(|&n| n > 0).map(|n| n as usize);
            let full_reset = since_revision == 0
                || since_revision > c.stage_revision
                || since_revision < c.last_reset_revision
                || since_revision < c.history_floor_revision;

            if since_revision == c.stage_revision && capped_limit.is_none() {
                let aux_unchanged =
                    matches!(since_aux_revision, Some(prev_aux) if prev_aux == c.aux_revision);
                return (
                    crate::stage::AgentStageDeltaView {
                        revision: c.stage_revision,
                        host_id: host_id.to_string(),
                        agent: agent.cloned(),
                        replace_from_turn_index: total_turns as u32,
                        changed_turns: Vec::new(),
                        total_turn_count: total_turns as u32,
                        pending_permissions: if aux_unchanged {
                            Vec::new()
                        } else {
                            (*c.pending_permissions).clone()
                        },
                        pending_questions: if aux_unchanged {
                            Vec::new()
                        } else {
                            (*c.pending_questions).clone()
                        },
                        pending_plan_approval: if aux_unchanged {
                            None
                        } else {
                            (*c.pending_plan_approval).clone()
                        },
                        session_turn_diffs: if aux_unchanged {
                            Vec::new()
                        } else {
                            (*c.session_turn_diffs).clone()
                        },
                        insights: if aux_unchanged {
                            crate::stage::SessionInsightsView::default()
                        } else {
                            (*c.insights).clone()
                        },
                        latest_seq: c.latest_seq,
                        reset: false,
                        aux_revision: c.aux_revision,
                        aux_unchanged,
                        window_start_turn_index: 0,
                        has_older_turns: false,
                        has_older_history: false,
                        oldest_loaded_seq: 0,
                        active_turn_key,
                    },
                    Some(0),
                );
            }

            let raw_replace_from = if full_reset {
                0
            } else if since_revision == c.stage_revision {
                total_turns
            } else {
                c.delta_history
                    .iter()
                    .filter(|(rev, _)| *rev > since_revision)
                    .map(|(_, idx)| *idx)
                    .min()
                    .unwrap_or(total_turns)
                    .min(total_turns)
            };

            let (window_start, replace_from_window, reset_out) = if let Some(limit) = capped_limit {
                let default_ws = total_turns.saturating_sub(limit);
                if full_reset {
                    (default_ws, 0, since_revision > 0)
                } else if let Some(prev_ws_u32) = since_window_start_turn_index
                    && (prev_ws_u32 as usize) <= total_turns
                {
                    let prev_ws = prev_ws_u32 as usize;
                    if prev_ws > 0 && default_ws < prev_ws {
                        (default_ws, 0, true)
                    } else if raw_replace_from >= prev_ws {
                        (prev_ws, raw_replace_from - prev_ws, false)
                    } else {
                        (default_ws, 0, true)
                    }
                } else {
                    (default_ws, 0, since_revision > 0)
                }
            } else {
                (0, raw_replace_from, full_reset)
            };

            let slice_start = window_start
                .saturating_add(replace_from_window)
                .min(total_turns);
            let aux_unchanged = !reset_out
                && matches!(since_aux_revision, Some(prev_aux) if prev_aux == c.aux_revision);

            let mut changed_turns: Vec<crate::stage::StageTurnView> = c.turns[slice_start..]
                .iter()
                .enumerate()
                .map(|(offset, t)| {
                    let mut view = (**t).clone();
                    view.turn_index = (slice_start + offset) as u32;
                    view
                })
                .collect();
            Self::apply_foreground_trailing_anchor(
                &mut changed_turns,
                active_turn_key.as_deref(),
                agent,
            );

            (
                crate::stage::AgentStageDeltaView {
                    revision: c.stage_revision,
                    host_id: host_id.to_string(),
                    agent: agent.cloned(),
                    replace_from_turn_index: replace_from_window as u32,
                    changed_turns,
                    total_turn_count: total_turns as u32,
                    pending_permissions: if aux_unchanged {
                        Vec::new()
                    } else {
                        (*c.pending_permissions).clone()
                    },
                    pending_questions: if aux_unchanged {
                        Vec::new()
                    } else {
                        (*c.pending_questions).clone()
                    },
                    pending_plan_approval: if aux_unchanged {
                        None
                    } else {
                        (*c.pending_plan_approval).clone()
                    },
                    session_turn_diffs: if aux_unchanged {
                        Vec::new()
                    } else {
                        (*c.session_turn_diffs).clone()
                    },
                    insights: if aux_unchanged {
                        crate::stage::SessionInsightsView::default()
                    } else {
                        (*c.insights).clone()
                    },
                    latest_seq: c.latest_seq,
                    reset: reset_out,
                    aux_revision: c.aux_revision,
                    aux_unchanged,
                    window_start_turn_index: window_start as u32,
                    has_older_turns: window_start > 0,
                    has_older_history: false,
                    oldest_loaded_seq: 0,
                    active_turn_key,
                },
                Some(window_start),
            )
        });

        let mut delta = base.0;
        if let Some(ws) = base.1
            && let Ok(guard) = self.hosts.read()
            && let Some(h) = guard.get(host_id)
        {
            let oldest_seq = h
                .timelines
                .get(agent_id)
                .and_then(|evs| evs.iter().filter(|e| e.seq > 0).map(|e| e.seq).min())
                .unwrap_or(0);
            let remote_has_older = h.effective_timeline_has_older(agent_id, oldest_seq);
            delta.oldest_loaded_seq = oldest_seq;
            delta.has_older_history = remote_has_older;
            delta.has_older_turns = ws > 0 || remote_has_older;
        }
        delta
    }

    pub fn agent_stage_turns_slice(
        &self,
        host_id: &str,
        agent_id: &str,
        start_turn_index: usize,
        count: usize,
    ) -> Vec<crate::stage::StageTurnView> {
        if count == 0 {
            return Vec::new();
        }
        self.ensure_stage_fresh_and_read(host_id, agent_id, |_agent, cached| {
            let Some(c) = cached else {
                return Vec::new();
            };
            let total = c.turns.len();
            if start_turn_index >= total {
                return Vec::new();
            }
            let end = start_turn_index.saturating_add(count).min(total);
            c.turns[start_turn_index..end]
                .iter()
                .enumerate()
                .map(|(offset, t)| {
                    let mut view = (**t).clone();
                    view.turn_index = (start_turn_index + offset) as u32;
                    view
                })
                .collect()
        })
    }

    /// Prepend-only stage synchronization for clients that already hold `[0..known_turn_count]`
    /// and loaded an older history page (`TimelineHistoryPage` / local SQLite replica).
    /// Returns ONLY the newly prepended turns (plus the boundary turn if updated and any concurrent
    /// live tail turns) instead of re-serializing all `0..total_turns` turns.
    pub fn agent_stage_prepend_delta(
        &self,
        req: &crate::contract::AgentStagePrependRequest,
    ) -> crate::stage::AgentStagePrependDeltaView {
        let host_id = req.host_id.as_str();
        let agent_id = req.agent_id.as_str();
        let mut out = self.ensure_stage_fresh_and_read(host_id, agent_id, |agent, cached| {
            let make_fallback =
                |rev: u64, total: u32, latest: u64, aux_rev: u64, active_key: Option<String>| {
                    crate::stage::AgentStagePrependDeltaView {
                        revision: rev,
                        host_id: host_id.to_string(),
                        agent: agent.cloned(),
                        fallback_full: true,
                        replace_head_count: 0,
                        prepended_turns: Vec::new(),
                        tail_replace_from_turn_index: total,
                        tail_changed_turns: Vec::new(),
                        total_turn_count: total,
                        window_start_turn_index: 0,
                        has_older_turns: false,
                        has_older_history: false,
                        oldest_loaded_seq: 0,
                        latest_seq: latest,
                        aux_revision: aux_rev,
                        aux_unchanged: true,
                        pending_permissions: Vec::new(),
                        pending_questions: Vec::new(),
                        pending_plan_approval: None,
                        session_turn_diffs: Vec::new(),
                        insights: crate::stage::SessionInsightsView::default(),
                        active_turn_key: active_key,
                    }
                };

            let Some(c) = cached else {
                return make_fallback(0, 0, agent.map(|a| a.latest_seq).unwrap_or(0), 0, None);
            };
            let total = c.turns.len();
            let active_turn_key = crate::stage::resolve_active_turn_key_borrowed(
                &c.turns,
                agent,
                &c.pending_permissions,
                &c.pending_questions,
            );
            let known_count = req.known_turn_count as usize;
            if req.known_first_turn_key.is_empty() || total == 0 || known_count == 0 {
                return make_fallback(
                    c.stage_revision,
                    total as u32,
                    c.latest_seq,
                    c.aux_revision,
                    active_turn_key,
                );
            }

            let aux_unchanged =
                matches!(req.since_aux_revision, Some(prev_aux) if prev_aux == c.aux_revision);
            let full_reset = req.since_revision == 0
                || req.since_revision > c.stage_revision
                || req.since_revision < c.last_reset_revision
                || req.since_revision < c.history_floor_revision;

            // Locate the client's previous first (or second, if first merged across page boundary) turn.
            let first_pos = c
                .turns
                .iter()
                .position(|t| t.key == req.known_first_turn_key);

            let resolved: Option<(u32, usize, usize)> = if let Some(idx) = first_pos {
                // Verify second turn still aligns immediately after `idx` when client has >= 2 turns.
                let second_ok = req.known_second_turn_key.is_empty()
                    || c.turns
                        .get(idx + 1)
                        .is_some_and(|t| t.key == req.known_second_turn_key);
                if !second_ok {
                    None
                } else if idx == 0 {
                    if full_reset {
                        // Zero turns were prepended while delta history was invalidated (e.g.
                        // catchup backfill or >64 delta eviction): fall back to a full stage delta
                        // so live progress updates in the tail/middle turns are never dropped.
                        None
                    } else {
                        // Pure tail update while waiting for remote history page (0 head turns changed).
                        Some((0, 0, 0))
                    }
                } else {
                    // `idx` new turns prepended + refresh boundary turn at `idx` in place.
                    Some((1, idx + 1, idx))
                }
            } else if !req.known_second_turn_key.is_empty() {
                // Old first turn merged with newly loaded earlier events, changing its key.
                c.turns
                    .iter()
                    .position(|t| t.key == req.known_second_turn_key)
                    .and_then(|s_idx| {
                        if s_idx >= 1 {
                            Some((1, s_idx, s_idx - 1))
                        } else {
                            None
                        }
                    })
            } else {
                None
            };

            let Some((replace_head_count, head_slice_end, shift)) = resolved else {
                return make_fallback(
                    c.stage_revision,
                    total as u32,
                    c.latest_seq,
                    c.aux_revision,
                    active_turn_key,
                );
            };

            let expected_shifted_len = shift.saturating_add(known_count);
            if total < expected_shifted_len {
                // Timeline shrank (e.g. rewind/clear) — fall back to full delta.
                return make_fallback(
                    c.stage_revision,
                    total as u32,
                    c.latest_seq,
                    c.aux_revision,
                    active_turn_key,
                );
            }

            let mut prepended_turns: Vec<StageTurnView> = c.turns[..head_slice_end]
                .iter()
                .enumerate()
                .map(|(idx, t)| {
                    let mut view = (**t).clone();
                    view.turn_index = idx as u32;
                    view
                })
                .collect();

            let (tail_replace_from, mut tail_changed_turns) = if replace_head_count == 0
                && !full_reset
            {
                let raw_from = if req.since_revision == c.stage_revision {
                    total
                } else {
                    c.delta_history
                        .iter()
                        .filter(|(rev, _)| *rev > req.since_revision)
                        .map(|(_, idx)| *idx)
                        .min()
                        .unwrap_or(total)
                        .min(total)
                };
                (
                    raw_from,
                    c.turns[raw_from..]
                        .iter()
                        .enumerate()
                        .map(|(offset, t)| {
                            let mut view = (**t).clone();
                            view.turn_index = (raw_from + offset) as u32;
                            view
                        })
                        .collect(),
                )
            } else {
                let last_key_matches = c
                    .turns
                    .last()
                    .is_some_and(|t| t.key == req.known_tail_turn_key);
                let tail_seq_changed = req.known_latest_seq.is_none_or(|seq| c.latest_seq > seq);
                let tail_content_changed = c.tail_content_revision > req.since_revision;
                let tail_dirty = total > expected_shifted_len
                    || !last_key_matches
                    || tail_seq_changed
                    || tail_content_changed;
                if tail_dirty {
                    let tail_start = expected_shifted_len
                        .saturating_sub(1)
                        .max(head_slice_end)
                        .min(total);
                    (
                        tail_start,
                        c.turns[tail_start..]
                            .iter()
                            .enumerate()
                            .map(|(offset, t)| {
                                let mut view = (**t).clone();
                                view.turn_index = (tail_start + offset) as u32;
                                view
                            })
                            .collect(),
                    )
                } else {
                    (total, Vec::new())
                }
            };
            if head_slice_end == total {
                Self::apply_foreground_trailing_anchor(
                    &mut prepended_turns,
                    active_turn_key.as_deref(),
                    agent,
                );
            }
            Self::apply_foreground_trailing_anchor(
                &mut tail_changed_turns,
                active_turn_key.as_deref(),
                agent,
            );

            crate::stage::AgentStagePrependDeltaView {
                revision: c.stage_revision,
                host_id: host_id.to_string(),
                agent: agent.cloned(),
                fallback_full: false,
                replace_head_count,
                prepended_turns,
                tail_replace_from_turn_index: tail_replace_from as u32,
                tail_changed_turns,
                total_turn_count: total as u32,
                window_start_turn_index: 0,
                has_older_turns: false,
                has_older_history: false,
                oldest_loaded_seq: 0,
                latest_seq: c.latest_seq,
                aux_revision: c.aux_revision,
                aux_unchanged,
                pending_permissions: if aux_unchanged {
                    Vec::new()
                } else {
                    (*c.pending_permissions).clone()
                },
                pending_questions: if aux_unchanged {
                    Vec::new()
                } else {
                    (*c.pending_questions).clone()
                },
                pending_plan_approval: if aux_unchanged {
                    None
                } else {
                    (*c.pending_plan_approval).clone()
                },
                session_turn_diffs: if aux_unchanged || req.omit_session_diffs {
                    Vec::new()
                } else {
                    (*c.session_turn_diffs).clone()
                },
                insights: if aux_unchanged {
                    crate::stage::SessionInsightsView::default()
                } else {
                    (*c.insights).clone()
                },
                active_turn_key,
            }
        });

        if out.revision > 0
            && let Ok(guard) = self.hosts.read()
            && let Some(h) = guard.get(host_id)
        {
            let oldest_seq = h
                .timelines
                .get(agent_id)
                .and_then(|evs| evs.iter().filter(|e| e.seq > 0).map(|e| e.seq).min())
                .unwrap_or(0);
            let remote_has_older = h.effective_timeline_has_older(agent_id, oldest_seq);
            out.oldest_loaded_seq = oldest_seq;
            out.has_older_history = remote_has_older;
            out.has_older_turns = remote_has_older;
        }
        out
    }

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

    pub(super) fn load_full_agent_export_context(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<(crate::export::ExportAgentMeta, Vec<TimelineEvent>), String> {
        let mut meta = crate::export::ExportAgentMeta {
            host_id: host_id.to_string(),
            agent_id: agent_id.to_string(),
            title: String::new(),
            ..Default::default()
        };
        let mut mem_events: Vec<TimelineEvent> = Vec::new();
        let mut found_agent = false;

        if let Ok(guard) = self.hosts.read()
            && let Some(host_state) = guard.get(host_id)
        {
            let hname = host_state.effective_display_name();
            if !hname.trim().is_empty() {
                meta.host_name = Some(hname);
            }
            if let Some(ag) = host_state.agents.get(agent_id) {
                found_agent = true;
                meta.title = ag.title.clone();
                meta.provider = Some(ag.provider);
                meta.model = ag.model.clone();
                meta.cwd = Some(ag.cwd.clone());
                meta.task_summary = ag.task_summary.clone();
                meta.created_at = Some(ag.created_at);
                let ws_member_count = host_state
                    .agents
                    .values()
                    .filter(|other| other.workspace_id == ag.workspace_id)
                    .count();
                meta.workspace_title = host_state
                    .workspaces
                    .iter()
                    .find(|w| w.workspace_id == ag.workspace_id)
                    .filter(|w| ws_member_count > 1 || w.mission_goal.is_some() || w.is_worktree)
                    .map(|w| w.title.clone());
            }
            if let Some(list) = host_state.timelines.get(agent_id) {
                mem_events = list.events.iter().map(|e| (**e).clone()).collect();
            }
        }

        // Fall back to persisted replica metadata if this host/agent is not yet hydrated in memory.
        if !found_agent
            && let Ok(replica_agents) = self.store.list_replica_agents(host_id)
            && let Some(ag) = replica_agents.into_iter().find(|a| a.agent_id == agent_id)
        {
            found_agent = true;
            meta.title = ag.title.clone();
            meta.provider = Some(ag.provider);
            meta.model = ag.model.clone();
            meta.cwd = Some(ag.cwd.clone());
            meta.task_summary = ag.task_summary.clone();
            meta.created_at = Some(ag.created_at);
            if let Ok(ws_list) = self.store.list_replica_workspaces(host_id) {
                meta.workspace_title = ws_list
                    .into_iter()
                    .find(|w| w.workspace_id == ag.workspace_id)
                    .filter(|w| w.mission_goal.is_some() || w.is_worktree)
                    .map(|w| w.title);
            }
            if meta.host_name.is_none()
                && let Ok(saved_hosts) = self.store.list_client_hosts()
                && let Some(h) = saved_hosts.into_iter().find(|h| h.host_id == host_id)
            {
                let label = h
                    .meta
                    .custom_name
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .or_else(|| {
                        h.meta
                            .ssh_alias
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                    })
                    .unwrap_or(h.display_name.trim());
                if !label.is_empty() {
                    meta.host_name = Some(label.to_string());
                }
            }
        }

        // Strict multi-host isolation: NEVER query replica events unless this `host_id` owns `agent_id`.
        if !found_agent && mem_events.is_empty() {
            return Err(format!(
                "conversation `{agent_id}` not found on host `{host_id}`"
            ));
        }

        // Read the complete persisted local replica timeline so long virtualized conversations export in full.
        let persisted = self
            .store
            .fetch_replica_timeline_all_for_host(host_id, agent_id)
            .map_err(|e| format!("failed to load replica timeline for `{agent_id}`: {e}"))?;

        let combined = merge_persisted_and_memory_timeline(persisted, mem_events);
        Ok((meta, combined))
    }

    /// Export a complete conversation transcript (Markdown, JSON, or self-contained HTML5)
    /// directly from the local SQLite replica + live in-memory tail so virtualized threads never truncate.
    pub fn export_agent_transcript(
        &self,
        host_id: &str,
        agent_id: &str,
        opts: &crate::export::ExportOptions,
    ) -> Result<crate::export::ExportedTranscript, String> {
        let (meta, events) = self.load_full_agent_export_context(host_id, agent_id)?;
        Ok(crate::export::export_timeline_transcript(
            &meta, &events, opts,
        ))
    }

    /// Extract all fenced code blocks from assistant replies in reverse-chronological order.
    pub fn list_agent_code_blocks(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<Vec<crate::export::ExtractedCodeBlock>, String> {
        let (_meta, events) = self.load_full_agent_export_context(host_id, agent_id)?;
        Ok(crate::export::extract_code_blocks_from_timeline(&events))
    }

    /// Cross-conversation full-text search across all locally replicated timeline messages,
    /// backed by SQLite FTS5 + BM25 ranking and enriched with host/project/title metadata.
    pub fn search_messages(
        &self,
        query: impl AsRef<str>,
        limit: u32,
    ) -> Vec<ConversationSearchHit> {
        let q = query.as_ref().trim();
        if q.is_empty() {
            return Vec::new();
        }
        let max_hits = if limit == 0 {
            20
        } else {
            (limit as usize).min(100)
        };
        let raw_hits = match self.store.search_replica_messages(q, max_hits) {
            Ok(hits) => hits,
            Err(err) => {
                tracing::warn!(query = %q, error = %err, "FTS5 message search failed");
                return Vec::new();
            }
        };
        if raw_hits.is_empty() {
            return Vec::new();
        }

        let candidates: Vec<CandidateSearchHit> = raw_hits
            .into_iter()
            .map(CandidateSearchHit::from_local)
            .collect();
        self.enrich_search_candidates(candidates, max_hits)
    }

    /// Hybrid local-replica + concurrent remote-daemon full-history SQLite FTS5 search.
    ///
    /// - Queries local `client_timeline_fts` immediately so offline/slow hosts never drop local hits.
    /// - Fans out `WireMessage::SearchMessages` concurrently to every relevant online host with a
    ///   tight `2500ms` timeout per host.
    /// - Merges and deduplicates by `(host_id, agent_id, seq)`, ranks by BM25 + recency, and tags
    ///   `is_remote` / `is_unloaded` so clicking an un-replicated historical turn auto-paginates
    ///   directly to that `seq`.
    pub async fn search_messages_remote(
        self: &Arc<Self>,
        req: SearchMessagesRequest,
    ) -> SearchMessagesResponse {
        const REMOTE_SEARCH_TIMEOUT: Duration = Duration::from_millis(2500);

        let q = req.query.trim().to_string();
        if q.is_empty() {
            return SearchMessagesResponse::default();
        }
        if matches!(req.limit, Some(0)) {
            return SearchMessagesResponse::default();
        }
        let host_filter = req
            .host_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let agent_filter = req
            .agent_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let max_hits = match req.limit {
            Some(n) => (n as usize).clamp(1, 100),
            None => {
                if agent_filter.is_some() {
                    100
                } else {
                    20
                }
            }
        };

        // 1. Local SQLite replica search (fast, local-first)
        let local_raw = if let Some(ref aid) = agent_filter {
            self.store
                .search_replica_messages_for_agent(&q, host_filter.as_deref(), aid, max_hits)
        } else {
            self.store
                .search_replica_messages_for_host(&q, host_filter.as_deref(), max_hits)
        };
        let local_candidates: Vec<CandidateSearchHit> = match local_raw {
            Ok(hits) => hits
                .into_iter()
                .map(CandidateSearchHit::from_local)
                .collect(),
            Err(err) => {
                tracing::warn!(query = %q, error = %err, "local replica FTS5 search failed");
                Vec::new()
            }
        };

        // 2. Identify online target hosts to fan out `WireMessage::SearchMessages`
        let targets: Vec<(String, HostSessionHandle)> = match self.hosts.read() {
            Ok(guard) => {
                if let Some(ref hid) = host_filter {
                    guard
                        .get(hid)
                        .and_then(|h| h.session.clone().map(|s| (hid.clone(), s)))
                        .into_iter()
                        .collect()
                } else if let Some(ref aid) = agent_filter {
                    let exact: Vec<(String, HostSessionHandle)> = guard
                        .iter()
                        .filter_map(|(hid, h)| {
                            if h.agents.contains_key(aid) {
                                h.session.clone().map(|s| (hid.clone(), s))
                            } else {
                                None
                            }
                        })
                        .collect();
                    if !exact.is_empty() {
                        exact
                    } else {
                        guard
                            .iter()
                            .filter_map(|(hid, h)| h.session.clone().map(|s| (hid.clone(), s)))
                            .collect()
                    }
                } else {
                    guard
                        .iter()
                        .filter_map(|(hid, h)| h.session.clone().map(|s| (hid.clone(), s)))
                        .collect()
                }
            }
            Err(_) => Vec::new(),
        };

        // 3. Fan out concurrently onto `self.runtime` with a tight 2500ms timeout per host
        let (remote_candidates, remote_hosts_queried, remote_hosts_failed) = if targets.is_empty() {
            (Vec::new(), 0u32, 0u32)
        } else {
            let core = Arc::clone(self);
            let q_owned = q.clone();
            let agent_owned = agent_filter.clone();
            let limit_u32 = max_hits as u32;
            let (res_tx, res_rx) = tokio::sync::oneshot::channel();

            self.runtime.spawn(async move {
                let futs = targets.into_iter().map(|(target_host_id, session)| {
                    let core = Arc::clone(&core);
                    let query = q_owned.clone();
                    let agent_id = agent_owned.clone();
                    async move {
                        let req_id = Uuid::new_v4();
                        let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

                        let registered = match core.hosts.write() {
                            Ok(mut guard) => match guard.get_mut(&target_host_id) {
                                Some(h) if h.session.is_some() => {
                                    h.pending_rpcs.insert_typed::<Vec<RemoteMessageSearchHit>>(
                                        req_id, ack_tx,
                                    );
                                    true
                                }
                                _ => false,
                            },
                            Err(_) => false,
                        };
                        if !registered {
                            return (target_host_id, Err("host disconnected".to_string()));
                        }

                        let send_res = session
                            .send_wire(WireMessage::SearchMessages {
                                request_id: req_id,
                                query,
                                agent_id,
                                limit: Some(limit_u32),
                            })
                            .await;
                        if let Err(err) = send_res {
                            if let Ok(mut guard) = core.hosts.write()
                                && let Some(h) = guard.get_mut(&target_host_id)
                            {
                                h.pending_rpcs.remove(&req_id);
                            }
                            return (target_host_id, Err(format!("send failed: {err}")));
                        }

                        match tokio::time::timeout(REMOTE_SEARCH_TIMEOUT, ack_rx).await {
                            Ok(Ok(Ok(hits))) => (target_host_id, Ok(hits)),
                            Ok(Ok(Err(rpc_err))) => (target_host_id, Err(rpc_err)),
                            Ok(Err(_)) => (target_host_id, Err("host disconnected".to_string())),
                            Err(_) => {
                                if let Ok(mut guard) = core.hosts.write()
                                    && let Some(h) = guard.get_mut(&target_host_id)
                                {
                                    h.pending_rpcs.remove(&req_id);
                                }
                                (target_host_id, Err("timed out".to_string()))
                            }
                        }
                    }
                });

                let outcomes = futures_util::future::join_all(futs).await;
                let mut merged_remote = Vec::new();
                let mut queried = 0u32;
                let mut failed = 0u32;
                for (hid, outcome) in outcomes {
                    match outcome {
                        Ok(hits) => {
                            queried += 1;
                            for h in hits {
                                merged_remote.push(CandidateSearchHit::from_remote(hid.clone(), h));
                            }
                        }
                        Err(err) => {
                            failed += 1;
                            tracing::debug!(
                                host_id = %hid,
                                error = %err,
                                "remote FTS5 SearchMessages skipped for host"
                            );
                        }
                    }
                }
                let _ = res_tx.send((merged_remote, queried, failed));
            });

            res_rx.await.unwrap_or_else(|_| (Vec::new(), 0, 0))
        };

        // 4. Resolve empty host_id on local candidates before deduping against remote hits
        let resolved_local = self.resolve_local_candidate_host_ids(local_candidates);

        // 5. Merge, deduplicate by `(host_id, agent_id, seq)`, rank by BM25 + recency, and enrich
        let merged =
            merge_and_rank_search_candidates(resolved_local, remote_candidates, Utc::now());
        let hits = self.enrich_search_candidates(merged, max_hits);

        SearchMessagesResponse {
            hits,
            remote_hosts_queried,
            remote_hosts_failed,
        }
    }

    pub fn search_messages_remote_blocking(
        self: &Arc<Self>,
        req: SearchMessagesRequest,
    ) -> SearchMessagesResponse {
        self.run_mobile_rpc(self.search_messages_remote(req))
    }

    pub(super) fn resolve_local_candidate_host_ids(
        &self,
        candidates: Vec<CandidateSearchHit>,
    ) -> Vec<CandidateSearchHit> {
        let Ok(hosts_guard) = self.hosts.read() else {
            return candidates;
        };
        candidates
            .into_iter()
            .map(|mut c| {
                if c.host_id.is_empty()
                    && let Some((hid, _)) = hosts_guard
                        .iter()
                        .find(|(_, mem)| mem.agents.contains_key(&c.agent_id))
                {
                    c.host_id = hid.clone();
                }
                c
            })
            .collect()
    }

    pub(super) fn enrich_search_candidates(
        &self,
        candidates: Vec<CandidateSearchHit>,
        max_hits: usize,
    ) -> Vec<ConversationSearchHit> {
        if candidates.is_empty() || max_hits == 0 {
            return Vec::new();
        }
        let Ok(hosts_guard) = self.hosts.read() else {
            return Vec::new();
        };
        let projects_guard = self.projects.read().ok();
        let mut results = Vec::with_capacity(candidates.len().min(max_hits));

        for cand in candidates {
            let matched_pair = if !cand.host_id.is_empty() {
                hosts_guard
                    .get(&cand.host_id)
                    .map(|mem| (cand.host_id.as_str(), mem))
            } else {
                hosts_guard
                    .iter()
                    .find(|(_, mem)| mem.agents.contains_key(&cand.agent_id))
                    .map(|(hid, mem)| (hid.as_str(), mem))
            };

            let Some((hid, mem)) = matched_pair else {
                continue;
            };
            if hid.is_empty() {
                continue;
            }

            let mem_agent = mem.agents.get(&cand.agent_id);
            // Local-only orphan FTS rows whose agent no longer exists on the host must never surface.
            if mem_agent.is_none() && !cand.from_remote {
                continue;
            }

            let resolved_host_id = hid.to_string();
            let mut host_name = mem.effective_display_name();
            if host_name.is_empty() {
                host_name = resolved_host_id.clone();
            }

            let title = if let Some(ag) = mem_agent {
                if ag.title.trim().is_empty() {
                    cand.agent_title
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("Conversation")
                        .to_string()
                } else {
                    ag.title.clone()
                }
            } else {
                cand.agent_title
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("Conversation")
                    .to_string()
            };

            let mut updated_at_rfc3339 = cand.timestamp_rfc3339.clone().unwrap_or_default();
            if updated_at_rfc3339.is_empty()
                && let Some(ag) = mem_agent
            {
                updated_at_rfc3339 = ag.last_activity_at.unwrap_or(ag.updated_at).to_rfc3339();
            }

            let fallback_cwd = cand.cwd.as_deref().unwrap_or("");
            let ag_cwd = mem_agent.map(|ag| ag.cwd.as_str()).unwrap_or(fallback_cwd);
            let effective_cwd = mem_agent
                .and_then(|ag| {
                    mem.workspaces
                        .iter()
                        .find(|w| w.workspace_id == ag.workspace_id)
                        .and_then(|w| {
                            w.project_root
                                .as_deref()
                                .or(w.source_cwd.as_deref())
                                .or(Some(w.cwd.as_str()))
                        })
                })
                .unwrap_or(ag_cwd);

            let mut project_name = String::new();
            if let Some(ref projects) = projects_guard
                && let Some(proj) = projects.values().find(|p| {
                    p.host_id == resolved_host_id
                        && p.directories.iter().any(|dir| {
                            (!effective_cwd.is_empty() && cwd_paths_equivalent(effective_cwd, dir))
                                || (!ag_cwd.is_empty() && cwd_paths_equivalent(ag_cwd, dir))
                        })
                })
            {
                project_name = proj.name.clone();
            }
            if project_name.is_empty() && !effective_cwd.is_empty() {
                project_name = crate::sidebar::basename_of_project_path(effective_cwd);
            }

            let is_unloaded = match mem.timelines.get(&cand.agent_id) {
                Some(evs) if !evs.is_empty() => {
                    let oldest_loaded_seq = evs
                        .iter()
                        .filter(|e| e.seq > 0)
                        .map(|e| e.seq)
                        .min()
                        .unwrap_or(0);
                    oldest_loaded_seq > 0 && cand.seq < oldest_loaded_seq
                }
                _ => !cand.from_local,
            };

            results.push(ConversationSearchHit {
                host_id: resolved_host_id,
                host_name,
                agent_id: cand.agent_id,
                seq: cand.seq,
                turn_id: cand.turn_id,
                role: cand.role,
                title,
                project_name,
                snippet: cand.snippet,
                updated_at_rfc3339,
                is_remote: cand.from_remote && !cand.from_local,
                is_unloaded,
            });
            if results.len() >= max_hits {
                break;
            }
        }
        results
    }

    pub fn agent_stage_delta_by_request(
        &self,
        req: &crate::contract::AgentStageDeltaRequest,
    ) -> crate::stage::AgentStageDeltaView {
        self.agent_stage_delta_windowed(
            &req.host_id,
            &req.agent_id,
            req.since_revision,
            req.since_aux_revision,
            req.turn_limit,
            req.since_window_start_turn_index,
        )
    }

    pub(super) fn safe_catchup_since_seq_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        mem_max_seq: u64,
    ) -> u64 {
        let contiguous_seq = self.replica_contiguous_seq_for_host(host_id, agent_id);
        // Only perform incremental catchup when a contiguous replica cursor has been confirmed;
        // otherwise start from `0` so any historical gap from a prior interrupted sync self-heals.
        if contiguous_seq == 0 {
            0
        } else {
            contiguous_seq.min(mem_max_seq)
        }
    }

    pub(super) fn collect_timeline_resubscriptions(
        &self,
        h: &HostMemoryState,
    ) -> Vec<(String, u64)> {
        let host_id = &h.profile.host_id;
        let mut agent_ids: HashSet<&str> = HashSet::new();
        for aid in h.timelines.keys() {
            if !aid.starts_with("opt_") {
                agent_ids.insert(aid.as_str());
            }
        }
        for aid in &h.subscribed_timelines {
            if !aid.starts_with("opt_") {
                agent_ids.insert(aid.as_str());
            }
        }
        if let Some(ref active) = h.active_timeline_agent_id
            && !active.starts_with("opt_")
        {
            agent_ids.insert(active.as_str());
        }
        agent_ids
            .into_iter()
            .map(|aid| {
                let mem_max_seq = h.timelines.get(aid).map_or(0, |evs| evs.max_seq);
                (
                    aid.to_string(),
                    self.safe_catchup_since_seq_for_host(host_id, aid, mem_max_seq),
                )
            })
            .collect()
    }

    pub(super) fn schedule_timeline_gap_watchdog(
        self: &Arc<Self>,
        host_id: String,
        agent_id: String,
    ) {
        let core = Arc::clone(self);
        let delay = if cfg!(test) {
            Duration::from_millis(40)
        } else {
            Duration::from_millis(1500)
        };
        self.runtime.spawn(async move {
            tokio::time::sleep(delay).await;
            let catchup = core.hosts.write().ok().and_then(|mut guard| {
                let h = guard.get_mut(&host_id)?;
                h.pending_gap_resubscribe.remove(&agent_id);
                let handle = h.session.clone()?;
                if !h.is_timeline_subscribed(&agent_id)
                    || h.pending_tail_catchups.contains(&agent_id)
                {
                    return None;
                }
                let remote_seq = h.agents.get(&agent_id).map_or(0, |a| a.latest_seq);
                let local_seq = h.timelines.get(&agent_id).map_or(0, |evs| evs.max_seq);
                if remote_seq <= local_seq {
                    return None;
                }
                let since_seq =
                    core.safe_catchup_since_seq_for_host(&host_id, &agent_id, local_seq);
                h.caught_up_agents.remove(&agent_id);
                if since_seq == 0 {
                    h.pending_tail_catchups.insert(agent_id.clone());
                }
                Some((handle, since_seq))
            });
            if let Some((handle, since_seq)) = catchup {
                let _ = handle
                    .send_wire(WireMessage::SubscribeTimeline {
                        request_id: Uuid::new_v4(),
                        agent_id,
                        since_seq,
                        tail_limit: Some(300),
                    })
                    .await;
            }
        });
    }

    pub fn open_agent_timeline(self: &Arc<Self>, host_id: &str, agent_id: &str) {
        if agent_id.starts_with("opt_") {
            return;
        }
        self.prehydrate_timeline_outside_lock(host_id, agent_id);
        let mem_max_seq = if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.active_timeline_agent_id = Some(agent_id.to_string());
            h.subscribed_timelines.insert(agent_id.to_string());
            h.caught_up_agents.remove(agent_id);
            h.timelines.get(agent_id).map_or(0, |list| list.max_seq)
        } else {
            0
        };
        let since_seq = self.safe_catchup_since_seq_for_host(host_id, agent_id, mem_max_seq);
        if since_seq == 0
            && let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.pending_tail_catchups.insert(agent_id.to_string());
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::SubscribeTimeline {
                request_id: Uuid::new_v4(),
                agent_id: agent_id.to_string(),
                since_seq,
                tail_limit: Some(300),
            },
        );
    }

    /// Passively warms a session's local SQLite replica, optional projected `stage_cache`, and
    /// (when `fetch_remote` is true and the host is online with newer events) issues a bounded
    /// `SubscribeTimeline` catchup **without** overwriting `active_timeline_agent_id`.
    /// Returns `true` when local timeline events are already warm in memory.
    pub fn prewarm_agent_timeline(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        fetch_remote: bool,
        warm_stage_cache: bool,
    ) -> bool {
        let host_id = host_id.trim();
        let agent_id = agent_id.trim();
        if host_id.is_empty() || agent_id.is_empty() || agent_id.starts_with("opt_") {
            return false;
        }
        self.prehydrate_timeline_outside_lock(host_id, agent_id);
        let state_snapshot = self.hosts.read().ok().and_then(|guard| {
            let h = guard.get(host_id)?;
            let timeline = h.timelines.get(agent_id);
            let has_events = timeline.is_some_and(|list| !list.events.is_empty());
            let mem_max_seq = timeline.map_or(0, |list| list.max_seq);
            let remote_seq_opt = h.agents.get(agent_id).map(|a| a.latest_seq);
            let is_online = h.session.is_some();
            let pending_tail = h.pending_tail_catchups.contains(agent_id);
            let caught_up = h.caught_up_agents.contains(agent_id);
            Some((
                has_events,
                mem_max_seq,
                remote_seq_opt,
                is_online,
                pending_tail,
                caught_up,
            ))
        });
        let Some((has_events, mem_max_seq, remote_seq_opt, is_online, pending_tail, caught_up)) =
            state_snapshot
        else {
            return false;
        };

        let needs_remote = fetch_remote
            && is_online
            && !pending_tail
            && match remote_seq_opt {
                Some(remote_seq) => remote_seq > mem_max_seq,
                None => mem_max_seq == 0 && !caught_up,
            };

        if needs_remote {
            let since_seq = self.safe_catchup_since_seq_for_host(host_id, agent_id, mem_max_seq);
            let should_send = if let Ok(mut guard) = self.hosts.write()
                && let Some(h) = guard.get_mut(host_id)
                && h.session.is_some()
                && !h.pending_tail_catchups.contains(agent_id)
            {
                h.subscribed_timelines.insert(agent_id.to_string());
                h.caught_up_agents.remove(agent_id);
                if since_seq == 0 {
                    h.pending_tail_catchups.insert(agent_id.to_string());
                }
                true
            } else {
                false
            };
            if should_send {
                self.dispatch_wire_queued(
                    host_id,
                    WireMessage::SubscribeTimeline {
                        request_id: Uuid::new_v4(),
                        agent_id: agent_id.to_string(),
                        since_seq,
                        tail_limit: Some(300),
                    },
                );
            }
        }

        if warm_stage_cache && has_events {
            self.ensure_stage_fresh_and_read(host_id, agent_id, |_, _| ());
        }
        has_events
    }

    pub fn load_older_agent_timeline(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        limit_events: u32,
    ) -> bool {
        if agent_id.starts_with("opt_") {
            return false;
        }
        let limit = limit_events.clamp(50, 500);
        let (oldest_seq, has_older_flag, has_session, already_loading) = {
            let Ok(guard) = self.hosts.read() else {
                return false;
            };
            let Some(h) = guard.get(host_id) else {
                return false;
            };
            let oldest_seq = h
                .timelines
                .get(agent_id)
                .and_then(|evs| evs.iter().filter(|e| e.seq > 0).map(|e| e.seq).min())
                .unwrap_or(0);
            let has_older_flag = h.effective_timeline_has_older(agent_id, oldest_seq);
            let has_session = h.session.is_some();
            let already_loading = h.timeline_loading_older.contains(agent_id);
            (oldest_seq, has_older_flag, has_session, already_loading)
        };

        if oldest_seq <= 1 {
            return false;
        }

        if let Ok((local_older, local_has_more)) =
            self.replica_timeline_before_for_host(host_id, agent_id, oldest_seq, limit as usize)
            && !local_older.is_empty()
        {
            let new_oldest_opt = if let Ok(mut guard) = self.hosts.write()
                && let Some(h) = guard.get_mut(host_id)
            {
                for ev in &local_older {
                    h.observe_outline_prompt(ev);
                }
                let list = h.timelines.entry(agent_id.to_string()).or_default();
                let new_oldest = list.prepend_older(local_older);
                h.mark_stage_dirty(agent_id, 0, true);
                Some(new_oldest)
            } else {
                None
            };
            if let Some(new_oldest) = new_oldest_opt {
                // Perform SQLite lookups strictly outside `self.hosts.write()`.
                let still_local = local_has_more
                    || self.replica_has_timeline_before_for_host(host_id, agent_id, new_oldest);
                let remote_store_flag = self.replica_has_older_for_host(host_id, agent_id);
                if let Ok(mut guard) = self.hosts.write()
                    && let Some(h) = guard.get_mut(host_id)
                {
                    let remote_flag = remote_store_flag
                        || (!h.timeline_reached_origin.contains(agent_id)
                            && h.outline_proves_older(agent_id, new_oldest));
                    h.timeline_has_older
                        .insert(agent_id.to_string(), still_local || remote_flag);
                }
            }
            self.emit(|revision| CoreNotification::TimelineChanged {
                revision,
                host_id: host_id.to_string(),
                agent_id: agent_id.to_string(),
            });
            return true;
        }

        if !has_older_flag || !has_session || already_loading {
            return false;
        }

        let req_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            if h.timeline_loading_older.contains(agent_id) {
                return false;
            }
            h.timeline_loading_older.insert(agent_id.to_string());
            h.pending_timeline_before_requests
                .insert(req_id, agent_id.to_string());
        } else {
            return false;
        }

        self.dispatch_wire(
            host_id,
            WireMessage::FetchTimelineBefore {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                before_seq: oldest_seq,
                limit,
            },
        );
        true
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

    pub fn list_provider_subagents(self: &Arc<Self>, host_id: &str, parent_agent_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ListProviderSubagents {
                request_id: Uuid::new_v4(),
                parent_agent_id: parent_agent_id.to_string(),
            },
        );
    }

    pub fn open_provider_subagent_timeline(
        self: &Arc<Self>,
        host_id: &str,
        parent_agent_id: &str,
        subagent_id: &str,
    ) {
        let key = (parent_agent_id.to_string(), subagent_id.to_string());
        let since_seq = self
            .hosts
            .write()
            .ok()
            .and_then(|mut g| {
                let host_state = g.get_mut(host_id)?;
                host_state.active_provider_subagent = Some(key.clone());
                host_state.subscribed_provider_subagents.insert(key.clone());
                if host_state.provider_subagent_timelines.contains_key(&key) {
                    host_state.touch_provider_subagent_lru(&key);
                }
                host_state
                    .provider_subagent_timelines
                    .get(&key)
                    .and_then(|list| list.iter().map(|e| e.seq).max())
            })
            .unwrap_or(0);
        self.dispatch_wire_queued(
            host_id,
            WireMessage::SubscribeProviderSubagent {
                request_id: Uuid::new_v4(),
                parent_agent_id: parent_agent_id.to_string(),
                subagent_id: subagent_id.to_string(),
                since_seq,
            },
        );
    }

    /// Passively pre-warms a provider-native subagent timeline without overwriting
    /// `active_provider_subagent`. When `only_if_empty` is true and events are already cached in
    /// RAM, touches LRU and returns `true` with zero wire traffic.
    pub fn prewarm_provider_subagent_timeline(
        self: &Arc<Self>,
        host_id: &str,
        parent_agent_id: &str,
        subagent_id: &str,
        only_if_empty: bool,
    ) -> bool {
        let host_id = host_id.trim();
        let parent_agent_id = parent_agent_id.trim();
        let subagent_id = subagent_id.trim();
        if host_id.is_empty() || parent_agent_id.is_empty() || subagent_id.is_empty() {
            return false;
        }
        let key = (parent_agent_id.to_string(), subagent_id.to_string());
        let decision = self.hosts.write().ok().and_then(|mut g| {
            let host_state = g.get_mut(host_id)?;
            let had_entry = host_state.provider_subagent_timelines.contains_key(&key);
            let (has_events, since_seq) = host_state
                .provider_subagent_timelines
                .get(&key)
                .map(|list| {
                    (
                        !list.is_empty(),
                        list.iter().map(|e| e.seq).max().unwrap_or(0),
                    )
                })
                .unwrap_or((false, 0));
            if only_if_empty && has_events {
                host_state.touch_provider_subagent_lru(&key);
                return Some((true, None));
            }
            if host_state.session.is_none() {
                return Some((has_events, None));
            }
            host_state.subscribed_provider_subagents.insert(key.clone());
            if had_entry {
                host_state.touch_provider_subagent_lru(&key);
            }
            Some((has_events, Some(since_seq)))
        });
        let Some((has_events, maybe_since)) = decision else {
            return false;
        };
        if let Some(since_seq) = maybe_since {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::SubscribeProviderSubagent {
                    request_id: Uuid::new_v4(),
                    parent_agent_id: parent_agent_id.to_string(),
                    subagent_id: subagent_id.to_string(),
                    since_seq,
                },
            );
        }
        has_events
    }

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
            let mut caches = host_state
                .markdown_caches
                .lock()
                .unwrap_or_else(|p| p.into_inner());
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
