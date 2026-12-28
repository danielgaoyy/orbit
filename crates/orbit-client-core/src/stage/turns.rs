//! Semantic turn coalescing, live segment construction, fold hints, and auxiliary stage state.

use std::collections::HashMap;

use orbit_protocol::{
    AgentMessageKind, ProviderSubagentDescriptor, ToolCallDetail, ToolCallStatus,
};

use super::insights::{
    PlanTool, contains_ascii_case_insensitive, derive_session_insights_borrowed, plan_action_label,
    truncate_chars_head,
};
use super::tool_describe::{
    SearchSubkind, basename_of_path, classify_search_tool, describe_tool_detail,
    is_file_create_detail, parse_generic_tool_name, stable_timeline_item_key,
    strip_workspace_prefix, summarize_work_items, timeline_item_seq, timeline_item_timestamp_ms,
};
use super::{
    AgentMessageVisibility, LONG_STEP_LIST_THRESHOLD, PendingPlanApprovalView,
    RECENT_VISIBLE_STEP_COUNT, SessionInsightsView, StageTurnView, TurnCompactionItemView,
    TurnFileDiffSummaryView, TurnFoldHintView, TurnLiveSegmentView,
};
use crate::render::{DiffFileView, parse_markdown_blocks};
use crate::viewmodel::{AgentCardView, TimelineItemView};

#[derive(Debug, Clone)]
pub struct SlicedStageTurns {
    pub turns: Vec<StageTurnView>,
    pub turn_item_starts: Vec<usize>,
}

fn starts_stage_turn_with_options(
    item: &TimelineItemView,
    has_open_turn: bool,
    current_turn_has_settled_assistant: bool,
    split_finish_reports: bool,
) -> bool {
    match item {
        TimelineItemView::UserPrompt { .. } => true,
        TimelineItemView::AgentMessage {
            kind,
            visibility,
            delivery_status,
            blocking_turn_id,
            permission_context,
            ..
        } => {
            if split_finish_reports
                && matches!(kind, AgentMessageKind::FinishNotification)
                && permission_context.is_none()
                && (!has_open_turn
                    || (current_turn_has_settled_assistant
                        && (blocking_turn_id.is_none()
                            || !matches!(
                                delivery_status,
                                Some(orbit_protocol::AgentMessageDeliveryStatus::Queued)
                            ))))
            {
                return true;
            }
            let stay_inline = has_open_turn
                && (matches!(
                    kind,
                    AgentMessageKind::FinishNotification | AgentMessageKind::Heartbeat
                ) || matches!(visibility, AgentMessageVisibility::Hidden)
                    || (matches!(
                        delivery_status,
                        Some(orbit_protocol::AgentMessageDeliveryStatus::Queued)
                    ) && (blocking_turn_id.is_some() || !current_turn_has_settled_assistant))
                    || (delivery_status.is_some() && !current_turn_has_settled_assistant));
            !stay_inline
        }
        _ => false,
    }
}

pub(super) fn starts_stage_turn(
    item: &TimelineItemView,
    has_open_turn: bool,
    current_turn_has_settled_assistant: bool,
) -> bool {
    starts_stage_turn_with_options(
        item,
        has_open_turn,
        current_turn_has_settled_assistant,
        false,
    )
}

/// Builds semantic turns starting at `start_item_idx` (and `start_turn_index`),
/// allowing `OrbitAppCore` to recompute only the active tail when streaming deltas arrive.
pub fn process_timeline_turns_slice(
    items: &[TimelineItemView],
    start_item_idx: usize,
    start_turn_index: u32,
    cwd: Option<&str>,
) -> SlicedStageTurns {
    process_timeline_turns_slice_with_options(items, start_item_idx, start_turn_index, cwd, false)
}

/// Builds semantic turns with optional `split_finish_reports` (enabled for Personal Agent threads
/// so background worker completion reports open their own clean assistant report turn instead of
/// gluing onto an unrelated earlier user turn), while preserving authoritative `turn_id` routing
/// across delayed recovery (`R8-02`).
pub fn process_timeline_turns_slice_with_options(
    items: &[TimelineItemView],
    start_item_idx: usize,
    start_turn_index: u32,
    cwd: Option<&str>,
    split_finish_reports: bool,
) -> SlicedStageTurns {
    process_timeline_turns_slice_borrowed(
        items,
        start_item_idx,
        start_turn_index,
        cwd,
        split_finish_reports,
    )
}

pub(crate) fn process_timeline_turns_slice_borrowed<T: std::borrow::Borrow<TimelineItemView>>(
    items: &[T],
    start_item_idx: usize,
    start_turn_index: u32,
    cwd: Option<&str>,
    split_finish_reports: bool,
) -> SlicedStageTurns {
    struct TurnBuilder {
        prompt: Option<TimelineItemView>,
        body: Vec<TimelineItemView>,
        item_start: usize,
        has_settled_assistant: bool,
    }

    impl TurnBuilder {
        fn new(prompt: Option<TimelineItemView>, item_start: usize) -> Self {
            Self {
                prompt,
                body: Vec::new(),
                item_start,
                has_settled_assistant: false,
            }
        }

        fn push_body(&mut self, item: TimelineItemView) {
            if matches!(
                item,
                TimelineItemView::AssistantMessage {
                    streaming: false,
                    ..
                }
            ) {
                self.has_settled_assistant = true;
            }
            self.body.push(item);
        }

        fn extend_body(&mut self, items: impl IntoIterator<Item = TimelineItemView>) {
            for item in items {
                self.push_body(item);
            }
        }
    }

    let mut builders: Vec<TurnBuilder> = Vec::new();
    let mut turn_idx_by_id: std::collections::HashMap<String, usize> =
        std::collections::HashMap::new();
    // Finish notifications that arrived mid-turn while the open turn had not yet produced its
    // settled assistant reply are deferred until the open turn's reply settles, preventing
    // them from splitting the active turn prematurely and stealing its assistant message.
    let mut deferred_finish_reports: Vec<(usize, TimelineItemView)> = Vec::new();

    for (abs_idx, raw_item_entry) in items.iter().enumerate().skip(start_item_idx) {
        let raw_item = raw_item_entry.borrow();
        if let TimelineItemView::PermissionRequest {
            resolved_decision: None,
            ..
        }
        | TimelineItemView::QuestionRequest {
            resolved_answers: None,
            ..
        } = raw_item
        {
            continue;
        }
        let item = enrich_item_descriptor(raw_item, cwd);

        let current_turn_has_settled_assistant =
            builders.last().is_some_and(|b| b.has_settled_assistant);

        // Once the open turn has settled its assistant reply, promote any deferred mid-turn
        // finish notifications into their own independent report turn BEFORE the next turn's
        // content (or user prompt) begins. Share `group_start` across the interleaved pair so
        // incremental tail rebuilds never slice between Turn 0 and Turn 1 and duplicate Turn 0's reply.
        if split_finish_reports
            && !deferred_finish_reports.is_empty()
            && current_turn_has_settled_assistant
        {
            let group_start = builders
                .last()
                .map(|b| b.item_start)
                .unwrap_or(start_item_idx);
            let mut drained = deferred_finish_reports.drain(..);
            if let Some((_, first_item)) = drained.next() {
                let b_idx = builders.len();
                if let Some(tid) = first_item.turn_id() {
                    turn_idx_by_id.insert(tid.to_string(), b_idx);
                }
                let mut report_turn = TurnBuilder::new(Some(first_item), group_start);
                report_turn.extend_body(drained.map(|(_, it)| it));
                builders.push(report_turn);
            }
        }

        let has_open_turn = !builders.is_empty();
        let current_turn_has_settled_assistant =
            builders.last().is_some_and(|b| b.has_settled_assistant);

        // Defer mid-turn dispatched/settled FinishNotifications on Personal Agent threads until
        // the open non-report turn settles its own assistant reply so Turn 1 never loses its reply.
        let current_prompt_is_finish = builders.last().is_some_and(|b| {
            matches!(
                b.prompt,
                Some(TimelineItemView::AgentMessage {
                    kind: AgentMessageKind::FinishNotification,
                    ..
                })
            )
        });
        if split_finish_reports
            && has_open_turn
            && !current_turn_has_settled_assistant
            && !current_prompt_is_finish
            && let TimelineItemView::AgentMessage {
                kind: AgentMessageKind::FinishNotification,
                permission_context: None,
                delivery_status,
                ..
            } = &item
            && !matches!(
                delivery_status,
                Some(orbit_protocol::AgentMessageDeliveryStatus::Queued)
            )
        {
            deferred_finish_reports.push((abs_idx, item));
            continue;
        }

        if starts_stage_turn_with_options(
            &item,
            has_open_turn,
            current_turn_has_settled_assistant,
            split_finish_reports,
        ) {
            let b_idx = builders.len();
            if let Some(tid) = item.turn_id() {
                turn_idx_by_id.insert(tid.to_string(), b_idx);
            }
            builders.push(TurnBuilder::new(Some(item), abs_idx));
            continue;
        }

        // Route non-prompt turn items by authoritative `turn_id` whenever an earlier turn with
        // that `turn_id` already exists (e.g. a live reply for Turn B arriving after delayed
        // recovery committed Turn A at a higher seq — R8-02). Fall back to the latest open turn
        // when `turn_id` is absent or unmatched.
        if let Some(tid) = item.turn_id()
            && let Some(&target_idx) = turn_idx_by_id.get(tid)
        {
            builders[target_idx].push_body(item);
            continue;
        }

        if builders.is_empty() {
            if let Some(tid) = item.turn_id() {
                turn_idx_by_id.insert(tid.to_string(), 0);
            }
            builders.push(TurnBuilder::new(None, abs_idx));
        }
        if let Some(last) = builders.last_mut() {
            last.push_body(item);
        }
    }

    let final_turn_has_settled_assistant = builders.last().is_some_and(|b| b.has_settled_assistant);
    if split_finish_reports && !deferred_finish_reports.is_empty() {
        if final_turn_has_settled_assistant {
            let group_start = builders
                .last()
                .map(|b| b.item_start)
                .unwrap_or(start_item_idx);
            let mut drained = deferred_finish_reports.drain(..);
            if let Some((_, first_item)) = drained.next() {
                let mut report_turn = TurnBuilder::new(Some(first_item), group_start);
                report_turn.extend_body(drained.map(|(_, it)| it));
                builders.push(report_turn);
            }
        } else {
            if builders.is_empty() {
                let first_start = deferred_finish_reports
                    .first()
                    .map(|(idx, _)| *idx)
                    .unwrap_or(start_item_idx);
                builders.push(TurnBuilder::new(None, first_start));
            }
            if let Some(last) = builders.last_mut() {
                last.extend_body(deferred_finish_reports.drain(..).map(|(_, it)| it));
            }
        }
    }

    let mut turns: Vec<StageTurnView> = Vec::with_capacity(builders.len());
    let mut turn_item_starts: Vec<usize> = Vec::with_capacity(builders.len());
    for (offset, b) in builders.into_iter().enumerate() {
        let idx = start_turn_index + offset as u32;
        turns.push(finalize_turn(idx, b.prompt, b.body, cwd));
        turn_item_starts.push(b.item_start);
    }

    SlicedStageTurns {
        turns,
        turn_item_starts,
    }
}

/// Collects unresolved HITL gates, structured pending plan approval, deduplicated session-wide
/// tool diffs, and derived session insights in a single pass.
pub fn collect_stage_auxiliary_state(
    items: &[TimelineItemView],
    cwd: Option<&str>,
    current_agent: Option<&AgentCardView>,
    host_agents: &[AgentCardView],
    provider_subagents: &[ProviderSubagentDescriptor],
) -> (
    Vec<TimelineItemView>,
    Vec<TimelineItemView>,
    Option<PendingPlanApprovalView>,
    Vec<DiffFileView>,
    SessionInsightsView,
) {
    collect_stage_auxiliary_state_borrowed(
        items,
        cwd,
        current_agent,
        host_agents,
        provider_subagents,
    )
}

pub(crate) fn collect_stage_auxiliary_state_borrowed<T: std::borrow::Borrow<TimelineItemView>>(
    items: &[T],
    cwd: Option<&str>,
    current_agent: Option<&AgentCardView>,
    host_agents: &[AgentCardView],
    provider_subagents: &[ProviderSubagentDescriptor],
) -> (
    Vec<TimelineItemView>,
    Vec<TimelineItemView>,
    Option<PendingPlanApprovalView>,
    Vec<DiffFileView>,
    SessionInsightsView,
) {
    const MAX_SESSION_TURN_DIFF_FILES: usize = 64;

    let mut pending_permissions: Vec<TimelineItemView> = Vec::new();
    let mut pending_questions: Vec<TimelineItemView> = Vec::new();
    let mut pending_plan_approval: Option<PendingPlanApprovalView> = None;
    let mut diff_index_by_path: std::collections::HashMap<String, usize> =
        std::collections::HashMap::new();
    let mut session_turn_diffs: Vec<DiffFileView> = Vec::new();

    let suppress_stale_gates = current_agent.is_some_and(|ag| {
        ag.archived_at_rfc3339.is_some()
            || matches!(
                ag.status,
                orbit_protocol::AgentStatus::Closed | orbit_protocol::AgentStatus::Error { .. }
            )
    });

    for raw_item_entry in items {
        let raw_item = raw_item_entry.borrow();
        match raw_item {
            TimelineItemView::ToolCall { diff_files, .. } => {
                for df in diff_files {
                    if let Some(&idx) = diff_index_by_path.get(&df.path) {
                        session_turn_diffs[idx] = df.clone();
                    } else if session_turn_diffs.len() < MAX_SESSION_TURN_DIFF_FILES {
                        diff_index_by_path.insert(df.path.clone(), session_turn_diffs.len());
                        session_turn_diffs.push(df.clone());
                    }
                }
            }
            TimelineItemView::PermissionRequest {
                seq,
                request_id,
                title,
                resolved_decision,
                plan_approval,
                timestamp_ms,
                ..
            } if resolved_decision.is_none() && !suppress_stale_gates => {
                if let Some(plan) = plan_approval {
                    let blocks = parse_markdown_blocks(&plan.plan_markdown, false);
                    pending_plan_approval = Some(PendingPlanApprovalView {
                        seq: *seq,
                        request_id: request_id.clone(),
                        title: title.clone(),
                        plan_markdown: plan.plan_markdown.clone(),
                        plan_title: plan.plan_title.clone(),
                        plan_file_path: plan.plan_file_path.clone(),
                        summary: plan.summary.clone(),
                        allowed_prompts: plan.allowed_prompts.clone(),
                        source: plan.source.clone(),
                        blocks,
                        timestamp_ms: *timestamp_ms,
                    });
                }
                pending_permissions.push(raw_item.clone());
            }
            TimelineItemView::QuestionRequest {
                resolved_answers, ..
            } if resolved_answers.is_none() && !suppress_stale_gates => {
                pending_questions.push(raw_item.clone());
            }
            _ => {}
        }
    }

    let insights = derive_session_insights_borrowed(
        items,
        cwd,
        current_agent,
        host_agents,
        provider_subagents,
    );
    (
        pending_permissions,
        pending_questions,
        pending_plan_approval,
        session_turn_diffs,
        insights,
    )
}

/// Settles any leftover running tool calls, streaming assistant messages, or unresolved
/// permission/question gates in a timeline slice belonging to an already-finished session/subagent
/// so turn projection never keeps phantom `has_active_item = true`, shimmering `Running…` step
/// summaries, or dead approval cards.
pub fn settle_timeline_items_for_finished_session(
    items: &mut [TimelineItemView],
    terminal_status: ToolCallStatus,
) {
    for item in items.iter_mut() {
        match item {
            TimelineItemView::ToolCall {
                status,
                step_descriptor,
                ..
            } if *status == ToolCallStatus::Running => {
                *status = terminal_status;
                *step_descriptor = None;
            }
            TimelineItemView::AssistantMessage { streaming, .. } if *streaming => {
                *streaming = false;
            }
            TimelineItemView::PermissionRequest {
                resolved_decision, ..
            } if resolved_decision.is_none() => {
                *resolved_decision = Some("cancelled".to_string());
            }
            TimelineItemView::QuestionRequest {
                resolved_answers, ..
            } if resolved_answers.is_none() => {
                *resolved_answers = Some(Vec::new());
            }
            _ => {}
        }
    }
}

pub fn process_timeline_for_stage(
    items: &[TimelineItemView],
    cwd: Option<&str>,
) -> (
    Vec<StageTurnView>,
    Vec<TimelineItemView>,
    Vec<TimelineItemView>,
    Vec<DiffFileView>,
) {
    let sliced = process_timeline_turns_slice(items, 0, 0, cwd);
    let (pending_permissions, pending_questions, _, session_turn_diffs, _) =
        collect_stage_auxiliary_state(items, cwd, None, &[], &[]);
    (
        sliced.turns,
        pending_permissions,
        pending_questions,
        session_turn_diffs,
    )
}

fn enrich_item_descriptor(item: &TimelineItemView, cwd: Option<&str>) -> TimelineItemView {
    let mut cloned = item.clone();
    if let TimelineItemView::ToolCall {
        status,
        ref summary_title,
        ref detail,
        ref diff_files,
        ref mut step_descriptor,
        ..
    } = cloned
        && step_descriptor.is_none()
    {
        *step_descriptor = Some(describe_tool_detail(
            status,
            summary_title,
            detail,
            diff_files,
            cwd,
        ));
    }
    cloned
}

fn finalize_turn(
    turn_index: u32,
    opener: Option<TimelineItemView>,
    body_items: Vec<TimelineItemView>,
    cwd: Option<&str>,
) -> StageTurnView {
    let (user_prompt, agent_message) = match opener {
        Some(item @ TimelineItemView::AgentMessage { .. }) => (None, Some(item)),
        other => (other, None),
    };
    let anchor_opener = user_prompt.as_ref().or(agent_message.as_ref());

    let anchor_seq = anchor_opener
        .map(timeline_item_seq)
        .or_else(|| body_items.first().map(timeline_item_seq))
        .unwrap_or(u64::from(turn_index));

    let key = match (&user_prompt, &agent_message) {
        (Some(TimelineItemView::UserPrompt { message_id, .. }), _) => format!("turn-{message_id}"),
        (_, Some(TimelineItemView::AgentMessage { message_id, .. })) => {
            format!("turn-am-{message_id}")
        }
        _ => body_items
            .first()
            .map(|it| format!("turn-init-{}", stable_timeline_item_key(it)))
            .unwrap_or_else(|| format!("turn-init-idx-{turn_index}")),
    };

    let raw_body_max_seq = body_items.iter().map(timeline_item_seq).max().unwrap_or(0);
    let body_items = coalesce_turn_retry_notices(body_items);

    let is_compaction_command = match &user_prompt {
        Some(TimelineItemView::UserPrompt { text, badges, .. }) => {
            orbit_protocol::is_compaction_command(text, badges)
        }
        _ => false,
    };

    let started_at_ms = anchor_opener
        .and_then(timeline_item_timestamp_ms)
        .or_else(|| body_items.iter().find_map(timeline_item_timestamp_ms));
    let last_body_ts_ms = body_items.iter().rev().find_map(timeline_item_timestamp_ms);

    let mut latest_activity_ms = started_at_ms;
    let mut latest_visible_progress_ms = anchor_opener
        .and_then(timeline_item_timestamp_ms)
        .or(started_at_ms);
    if let Some(ts) = anchor_opener.and_then(timeline_item_timestamp_ms) {
        latest_activity_ms = Some(latest_activity_ms.map_or(ts, |prev| prev.max(ts)));
    }

    // Build live segments while borrowing `body_items`, then consume `body_items` by move below
    // so items are not cloned redundantly into `non_notice_body`, `folded_steps`, and `terminal_reply`.
    let live_segments = build_live_segments(&body_items, started_at_ms, is_compaction_command);
    let display_segments = build_coalesced_display_segments(&live_segments);

    let mut notices: Vec<TimelineItemView> = Vec::new();
    let mut compactions: Vec<TurnCompactionItemView> = Vec::new();
    let mut non_notice_body: Vec<TimelineItemView> = Vec::with_capacity(body_items.len());
    let mut has_error = false;
    let mut has_active_item = false;

    let mut diff_paths_order: Vec<String> = Vec::new();
    let mut diff_by_path: HashMap<String, TurnFileDiffSummaryView> = HashMap::new();

    for it in body_items {
        if let Some(ts) = timeline_item_timestamp_ms(&it) {
            latest_activity_ms = Some(latest_activity_ms.map_or(ts, |prev| prev.max(ts)));
            if matches!(
                it,
                TimelineItemView::ToolCall { .. } | TimelineItemView::AssistantMessage { .. }
            ) {
                latest_visible_progress_ms =
                    Some(latest_visible_progress_ms.map_or(ts, |prev| prev.max(ts)));
            }
        }
        match &it {
            TimelineItemView::ToolCall {
                status,
                detail,
                diff_files,
                ..
            } => {
                if *status == ToolCallStatus::Running {
                    has_active_item = true;
                }
                if matches!(status, ToolCallStatus::Failed | ToolCallStatus::Denied) {
                    has_error = true;
                }
                for df in diff_files {
                    if matches!(status, ToolCallStatus::Failed | ToolCallStatus::Denied)
                        || orbit_protocol::looks_like_plan_file_path(&df.path)
                    {
                        continue;
                    }
                    let norm_path = strip_workspace_prefix(&df.path, cwd);
                    let key_path = if norm_path.is_empty() {
                        df.path.clone()
                    } else {
                        norm_path
                    };
                    if let Some(existing) = diff_by_path.get_mut(&key_path) {
                        existing.additions += df.additions;
                        existing.deletions += df.deletions;
                    } else {
                        diff_paths_order.push(key_path.clone());
                        diff_by_path.insert(
                            key_path.clone(),
                            TurnFileDiffSummaryView {
                                path: key_path,
                                additions: df.additions,
                                deletions: df.deletions,
                            },
                        );
                    }
                }
                if !matches!(status, ToolCallStatus::Failed | ToolCallStatus::Denied)
                    && let ToolCallDetail::FileEdit { path, .. } = detail
                    && !path.is_empty()
                    && !orbit_protocol::looks_like_plan_file_path(path)
                {
                    let norm_path = strip_workspace_prefix(path, cwd);
                    let key_path = if norm_path.is_empty() {
                        path.clone()
                    } else {
                        norm_path
                    };
                    if !diff_by_path.contains_key(&key_path) {
                        diff_paths_order.push(key_path.clone());
                        diff_by_path.insert(
                            key_path.clone(),
                            TurnFileDiffSummaryView {
                                path: key_path,
                                additions: 0,
                                deletions: 0,
                            },
                        );
                    }
                }
            }
            TimelineItemView::AssistantMessage {
                streaming: true, ..
            } => {
                has_active_item = true;
            }
            _ => {}
        }

        if let TimelineItemView::Notice {
            seq,
            ref level,
            ref message,
            ..
        } = it
        {
            if is_compaction_notice(level, message) {
                if !is_live_compaction_notice(level, message) {
                    let normalized = normalize_compaction_label(message, is_compaction_command);
                    let is_dup = compactions
                        .last()
                        .is_some_and(|prev| prev.label == normalized);
                    if !is_dup {
                        compactions.push(TurnCompactionItemView {
                            seq,
                            label: normalized,
                        });
                    }
                }
            } else {
                notices.push(it);
            }
            continue;
        }

        if matches!(it, TimelineItemView::AgentMessage { .. }) {
            continue;
        }

        non_notice_body.push(it);
    }

    let mut terminal_reply_index: Option<usize> = None;
    for (idx, candidate) in non_notice_body.iter().enumerate().rev() {
        match candidate {
            TimelineItemView::AssistantMessage {
                text, streaming, ..
            } => {
                if text.trim().is_empty() && !*streaming {
                    continue;
                }
                terminal_reply_index = Some(idx);
                break;
            }
            _ if is_step_row_item(candidate) => {
                break;
            }
            _ => {}
        }
    }

    let candidate_folded: &[TimelineItemView] = match terminal_reply_index {
        Some(idx) if idx > 0 => &non_notice_body[..idx],
        None => &non_notice_body,
        _ => &[],
    };

    let folded_has_running_tool = candidate_folded.iter().any(|it| {
        matches!(
            it,
            TimelineItemView::ToolCall {
                status: ToolCallStatus::Running,
                ..
            }
        )
    });

    let last_assistant_reply = non_notice_body
        .iter()
        .rev()
        .find(|it| matches!(it, TimelineItemView::AssistantMessage { text, .. } if !text.trim().is_empty()))
        .map(|it| match it {
            TimelineItemView::AssistantMessage {
                seq,
                item_id,
                text,
                streaming,
                timestamp_ms,
                ..
            } => TimelineItemView::AssistantMessage {
                seq: *seq,
                turn_id: None,
                item_id: item_id.clone(),
                text: text.clone(),
                streaming: *streaming,
                blocks: Vec::new(),
                timestamp_ms: *timestamp_ms,
            },
            other => other.clone(),
        });

    let (folded_slice, terminal_reply_ref): (&[TimelineItemView], Option<&TimelineItemView>) =
        match terminal_reply_index {
            Some(idx) if !folded_has_running_tool => {
                (&non_notice_body[..idx], Some(&non_notice_body[idx]))
            }
            None => (&non_notice_body[..], None),
            Some(_) => (&[], None),
        };

    let thought_duration_ms = compute_thought_duration_ms(folded_slice, terminal_reply_ref);
    let summary = summarize_work_items(folded_slice, thought_duration_ms);
    let full_turn_tool_summary = summarize_work_items(&non_notice_body, thought_duration_ms);

    let (folded_steps, terminal_reply) = match terminal_reply_index {
        Some(idx) if !folded_has_running_tool => {
            non_notice_body.truncate(idx + 1);
            let reply = non_notice_body.pop();
            (non_notice_body, reply)
        }
        None => (non_notice_body, None),
        Some(_) => (Vec::new(), None),
    };

    let work_start_ms = folded_steps
        .iter()
        .find_map(timeline_item_timestamp_ms)
        .or_else(|| anchor_opener.and_then(timeline_item_timestamp_ms));
    let work_end_ms = terminal_reply
        .as_ref()
        .and_then(timeline_item_timestamp_ms)
        .or_else(|| {
            folded_steps
                .iter()
                .rev()
                .find_map(timeline_item_timestamp_ms)
        });
    let work_duration_ms = match (work_start_ms, work_end_ms) {
        (Some(start), Some(end)) if end - start >= 1000 => Some(end - start),
        _ => None,
    };

    let completed_at_ms = terminal_reply
        .as_ref()
        .and_then(timeline_item_timestamp_ms)
        .or(last_body_ts_ms)
        .or(started_at_ms);

    let turn_duration_ms = match (started_at_ms, completed_at_ms) {
        (Some(start), Some(end)) if end > start => Some(end - start),
        _ => None,
    };

    let turn_diffs: Vec<TurnFileDiffSummaryView> = diff_paths_order
        .into_iter()
        .filter_map(|p| diff_by_path.remove(&p))
        .collect();

    let effective_segments = display_segments.as_deref().unwrap_or(&live_segments);
    let fold_hint = Some(compute_turn_fold_hint(effective_segments, has_active_item));

    let is_compaction_marker = is_compaction_command
        && folded_steps.is_empty()
        && terminal_reply.is_none()
        && last_assistant_reply.is_none();
    let has_visible_body = if is_compaction_marker {
        false
    } else if !live_segments.is_empty() {
        live_segments.iter().any(segment_contributes_visible_body)
    } else {
        !folded_steps.is_empty()
            || terminal_reply.is_some()
            || last_assistant_reply.is_some()
            || !notices.is_empty()
    };

    let mut max_seq = anchor_seq;
    let mut record_seq = |seq: u64| {
        if seq > max_seq {
            max_seq = seq;
        }
    };
    if let Some(item) = &user_prompt {
        record_seq(timeline_item_seq(item));
    }
    if let Some(item) = &agent_message {
        record_seq(timeline_item_seq(item));
    }
    if let Some(item) = &terminal_reply {
        record_seq(timeline_item_seq(item));
    }
    if let Some(item) = &last_assistant_reply {
        record_seq(timeline_item_seq(item));
    }
    for item in &folded_steps {
        record_seq(timeline_item_seq(item));
    }
    for item in &notices {
        record_seq(timeline_item_seq(item));
    }
    for comp in &compactions {
        record_seq(comp.seq);
    }
    for seg in &live_segments {
        record_segment_max_seq(seg, &mut record_seq);
    }
    if let Some(segs) = &display_segments {
        for seg in segs {
            record_segment_max_seq(seg, &mut record_seq);
        }
    }
    record_seq(raw_body_max_seq);
    let fork_up_to_seq = (max_seq > 0).then_some(max_seq);

    let footer_reply_text = extract_non_empty_assistant_text(last_assistant_reply.as_ref())
        .or_else(|| extract_non_empty_assistant_text(terminal_reply.as_ref()))
        .or_else(|| {
            effective_segments.iter().rev().find_map(|seg| match seg {
                TurnLiveSegmentView::AssistantMessage { item, .. } => {
                    extract_non_empty_assistant_text(Some(item))
                }
                _ => None,
            })
        });

    let effective_work_duration_ms = {
        let base = if work_duration_ms.is_some_and(|ms| ms >= 1000) {
            work_duration_ms
        } else if turn_duration_ms.is_some_and(|ms| ms >= 1000) {
            turn_duration_ms
        } else if let (Some(start), Some(end)) = (started_at_ms, completed_at_ms)
            && end > start
            && end - start >= 1000
        {
            Some(end - start)
        } else {
            None
        };
        base.or_else(|| {
            let seg_sum: i64 = effective_segments
                .iter()
                .filter_map(|seg| match seg {
                    TurnLiveSegmentView::StepGroup {
                        work_duration_ms: Some(ms),
                        ..
                    } if *ms > 0 => Some(*ms),
                    _ => None,
                })
                .sum();
            (seg_sum >= 1000).then_some(seg_sum)
        })
    };

    let has_prior_settled_boundary = live_segments.iter().any(|seg| match seg {
        TurnLiveSegmentView::AssistantMessage { item, .. } => matches!(
            item,
            TimelineItemView::AssistantMessage {
                streaming: false,
                ..
            }
        ),
        TurnLiveSegmentView::Wakeup { .. } | TurnLiveSegmentView::Compaction { .. } => true,
        _ => false,
    });
    let trailing_activity_started_at_ms = if anchor_opener.is_some() && !has_prior_settled_boundary
    {
        started_at_ms
    } else {
        latest_activity_ms
    };

    StageTurnView {
        key,
        turn_index,
        anchor_seq,
        user_prompt,
        agent_message,
        is_compaction_command,
        folded_steps,
        work_counts: summary.counts,
        work_summary_clauses: summary.clauses,
        work_summary_label: summary.label,
        work_summary_live_label: summary.live_label,
        work_summary_live_detail: summary.live_detail,
        work_summary_includes_failure: summary.label_includes_failure,
        thought_duration_ms,
        work_duration_ms,
        turn_duration_ms,
        terminal_reply,
        last_assistant_reply,
        notices,
        compactions,
        live_segments,
        turn_diffs,
        has_error,
        has_unrecovered_error: full_turn_tool_summary.counts.unrecovered_failure_count > 0,
        has_active_item,
        started_at_ms,
        completed_at_ms,
        latest_activity_ms,
        latest_visible_progress_ms,
        trailing_activity_started_at_ms,
        fold_hint,
        display_segments,
        has_visible_body,
        fork_up_to_seq,
        footer_reply_text,
        effective_work_duration_ms,
        turn_revision: 0,
    }
}

/// Returns true when a wakeup label represents a transient `Waiting for ...` state
/// (matches `/^waiting for\b/i` across Desktop, iOS, Android, and HarmonyOS).
pub fn is_waiting_wakeup_label(label: &str) -> bool {
    let trimmed = label.trim();
    if trimmed.is_empty() {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    lower.strip_prefix("waiting for").is_some_and(|rest| {
        rest.chars()
            .next()
            .is_none_or(|c| !(c.is_ascii_alphanumeric() || c == '_'))
    })
}

/// Returns true when a wakeup segment should be hidden from the main conversation stream
/// across all clients (EN/ZH/JA transient waiting and background-task resume dividers).
pub fn is_hidden_wakeup_label(label: &str) -> bool {
    let trimmed = label.trim();
    if trimmed.is_empty() {
        return true;
    }
    if is_waiting_wakeup_label(trimmed) {
        return true;
    }
    let lower = trimmed.to_ascii_lowercase();
    lower.starts_with("resumed from background task")
        || trimmed.starts_with("已从后台任务恢复")
        || trimmed.starts_with("バックグラウンドタスクから再開")
}

fn segment_contributes_visible_body(seg: &TurnLiveSegmentView) -> bool {
    match seg {
        TurnLiveSegmentView::Wakeup { label, .. } => !is_hidden_wakeup_label(label),
        TurnLiveSegmentView::AgentMessage { item, .. } => matches!(
            item,
            TimelineItemView::AgentMessage {
                visibility: AgentMessageVisibility::InlineCard,
                ..
            }
        ),
        _ => true,
    }
}

fn record_segment_max_seq(seg: &TurnLiveSegmentView, record: &mut impl FnMut(u64)) {
    match seg {
        TurnLiveSegmentView::StepGroup { items, .. } => {
            for item in items {
                record(timeline_item_seq(item));
            }
        }
        TurnLiveSegmentView::AssistantMessage { item, .. }
        | TurnLiveSegmentView::AgentMessage { item, .. }
        | TurnLiveSegmentView::Notice { item, .. } => {
            record(timeline_item_seq(item));
        }
        TurnLiveSegmentView::Compaction { .. } | TurnLiveSegmentView::Wakeup { .. } => {}
    }
}

fn extract_non_empty_assistant_text(item: Option<&TimelineItemView>) -> Option<String> {
    match item {
        Some(TimelineItemView::AssistantMessage { text, .. }) => {
            let trimmed = text.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_string())
        }
        _ => None,
    }
}

fn turn_has_streaming_assistant_message(turn: &StageTurnView) -> bool {
    if matches!(
        turn.terminal_reply,
        Some(TimelineItemView::AssistantMessage {
            streaming: true,
            ..
        })
    ) || matches!(
        turn.last_assistant_reply,
        Some(TimelineItemView::AssistantMessage {
            streaming: true,
            ..
        })
    ) {
        return true;
    }
    let segs = turn
        .display_segments
        .as_deref()
        .unwrap_or(&turn.live_segments);
    segs.iter().rev().any(|seg| {
        matches!(
            seg,
            TurnLiveSegmentView::AssistantMessage {
                item: TimelineItemView::AssistantMessage {
                    streaming: true,
                    ..
                },
                ..
            }
        )
    })
}

/// Authoritative active-turn key resolution shared across Desktop, iOS, Android, and HarmonyOS.
/// Uses foreground-running status + awaiting-permission/question gates so `TurnFooter`,
/// `StageChangesBar`, and step disclosures never flicker between consecutive tool calls.
pub fn resolve_active_turn_key(
    turns: &[StageTurnView],
    agent: Option<&AgentCardView>,
    pending_permissions: &[TimelineItemView],
    pending_questions: &[TimelineItemView],
) -> Option<String> {
    resolve_active_turn_key_borrowed(turns, agent, pending_permissions, pending_questions)
}

pub(crate) fn resolve_active_turn_key_borrowed<T: std::borrow::Borrow<StageTurnView>>(
    turns: &[T],
    agent: Option<&AgentCardView>,
    pending_permissions: &[TimelineItemView],
    pending_questions: &[TimelineItemView],
) -> Option<String> {
    let last_turn = turns.last()?.borrow();
    if last_turn.key.is_empty() {
        return None;
    }
    let has_streaming = turn_has_streaming_assistant_message(last_turn);
    let Some(ag) = agent else {
        return (last_turn.has_active_item || has_streaming).then(|| last_turn.key.clone());
    };
    let activity = ag.effective_activity_state();
    let is_waiting_or_terminal = activity.is_waiting() || activity.is_terminal();
    let is_fg_running = activity.is_foreground_running();
    let awaiting_gate = activity == orbit_protocol::AgentActivityState::AwaitingPermission
        || ag.is_awaiting_permission
        || matches!(
            ag.status,
            orbit_protocol::AgentStatus::AwaitingPermission { .. }
        )
        || !pending_permissions.is_empty()
        || !pending_questions.is_empty();
    if is_fg_running || awaiting_gate {
        return Some(last_turn.key.clone());
    }
    if !is_waiting_or_terminal && has_streaming {
        return Some(last_turn.key.clone());
    }
    None
}

/// Returns the first index of the trailing unrecovered failure streak in `items`, or `None`
/// when every failed/denied tool call was recovered by a later completed call (or none failed).
/// Mirrors `findTrailingUnrecoveredFailureStartIndex` in `stage-step-group.tsx:136-153`.
pub fn find_trailing_unrecovered_failure_start(items: &[TimelineItemView]) -> Option<u32> {
    find_trailing_unrecovered_failure_start_borrowed(items)
}

fn find_trailing_unrecovered_failure_start_refs(items: &[&TimelineItemView]) -> Option<u32> {
    find_trailing_unrecovered_failure_start_borrowed(items)
}

fn find_trailing_unrecovered_failure_start_borrowed<T: std::borrow::Borrow<TimelineItemView>>(
    items: &[T],
) -> Option<u32> {
    let mut trailing_start: Option<u32> = None;
    for (idx, item) in items.iter().enumerate() {
        if let TimelineItemView::ToolCall { status, .. } = item.borrow() {
            match status {
                ToolCallStatus::Failed | ToolCallStatus::Denied => {
                    if trailing_start.is_none() {
                        trailing_start = u32::try_from(idx).ok();
                    }
                }
                ToolCallStatus::Completed => {
                    trailing_start = None;
                }
                ToolCallStatus::Running => {}
            }
        }
    }
    trailing_start
}

pub(super) fn compute_step_group_fold_hint(items: &[TimelineItemView]) -> TurnFoldHintView {
    let item_count = u32::try_from(items.len()).unwrap_or(u32::MAX);
    let hidden_count = if item_count > LONG_STEP_LIST_THRESHOLD {
        item_count.saturating_sub(RECENT_VISIBLE_STEP_COUNT)
    } else {
        0
    };
    TurnFoldHintView {
        threshold: LONG_STEP_LIST_THRESHOLD,
        recent_visible: RECENT_VISIBLE_STEP_COUNT,
        hidden_count,
        is_worked_only_foldable: false,
        trailing_failure_start: find_trailing_unrecovered_failure_start(items),
    }
}

pub(super) fn build_coalesced_display_segments(
    live_segments: &[TurnLiveSegmentView],
) -> Option<Vec<TurnLiveSegmentView>> {
    let mut needs_coalesce = false;
    let mut prev_visible_wakeup: Option<String> = None;
    for seg in live_segments {
        match seg {
            TurnLiveSegmentView::AgentMessage {
                item:
                    TimelineItemView::AgentMessage {
                        visibility: AgentMessageVisibility::Hidden,
                        ..
                    },
                ..
            } => {
                needs_coalesce = true;
                break;
            }
            TurnLiveSegmentView::Wakeup { label, .. } => {
                if is_hidden_wakeup_label(label) {
                    needs_coalesce = true;
                    break;
                }
                let norm = label.trim().to_lowercase();
                if prev_visible_wakeup.as_deref() == Some(norm.as_str()) {
                    needs_coalesce = true;
                    break;
                }
                prev_visible_wakeup = Some(norm);
            }
            _ => {
                prev_visible_wakeup = None;
            }
        }
    }
    if !needs_coalesce {
        return None;
    }

    let mut coalesced: Vec<TurnLiveSegmentView> = Vec::with_capacity(live_segments.len());
    let mut next_work_ordinal: u32 = 0;

    for seg in live_segments {
        if matches!(
            seg,
            TurnLiveSegmentView::AgentMessage {
                item: TimelineItemView::AgentMessage {
                    visibility: AgentMessageVisibility::Hidden,
                    ..
                },
                ..
            }
        ) {
            continue;
        }
        if let TurnLiveSegmentView::Wakeup { label, .. } = seg {
            if is_hidden_wakeup_label(label) {
                continue;
            }
            let norm = label.trim().to_lowercase();
            if matches!(
                coalesced.last(),
                Some(TurnLiveSegmentView::Wakeup { label: prev, .. })
                    if prev.trim().to_lowercase() == norm
            ) {
                continue;
            }
        }
        match seg {
            TurnLiveSegmentView::StepGroup {
                items,
                thought_duration_ms,
                work_duration_ms,
                started_at_ms,
                latest_activity_ms,
                has_following_content,
                has_running_step,
                ..
            } => {
                if let Some(TurnLiveSegmentView::StepGroup {
                    items: prev_items,
                    summary: prev_summary,
                    thought_duration_ms: prev_thought_ms,
                    work_duration_ms: prev_work_ms,
                    started_at_ms: prev_started_at,
                    latest_activity_ms: prev_latest_activity,
                    has_following_content: prev_has_following,
                    has_running_step: prev_has_running,
                    fold_hint: prev_fold_hint,
                    ..
                }) = coalesced.last_mut()
                {
                    prev_items.extend(items.iter().cloned());
                    let merged_thought = match (*prev_thought_ms, *thought_duration_ms) {
                        (Some(a), Some(b)) => Some(a.saturating_add(b)),
                        (Some(a), None) => Some(a),
                        (None, Some(b)) => Some(b),
                        (None, None) => None,
                    };
                    *prev_thought_ms = merged_thought;
                    *prev_work_ms = match (*prev_work_ms, *work_duration_ms) {
                        (Some(a), Some(b)) => Some(a.saturating_add(b)),
                        (Some(a), None) => Some(a),
                        (None, Some(b)) => Some(b),
                        (None, None) => None,
                    };
                    if let Some(ts) = *started_at_ms {
                        *prev_started_at = Some(prev_started_at.map_or(ts, |prev| prev.min(ts)));
                    }
                    if let Some(ts) = *latest_activity_ms {
                        *prev_latest_activity =
                            Some(prev_latest_activity.map_or(ts, |prev| prev.max(ts)));
                    }
                    *prev_has_running = *prev_has_running || *has_running_step;
                    *prev_has_following = *has_following_content;
                    *prev_summary = summarize_work_items(prev_items, merged_thought);
                    *prev_fold_hint = Some(compute_step_group_fold_hint(prev_items));
                } else {
                    let mut cloned = seg.clone();
                    if let TurnLiveSegmentView::StepGroup {
                        work_ordinal,
                        fold_hint,
                        items: cloned_items,
                        ..
                    } = &mut cloned
                    {
                        *work_ordinal = next_work_ordinal;
                        next_work_ordinal = next_work_ordinal.saturating_add(1);
                        *fold_hint = Some(compute_step_group_fold_hint(cloned_items));
                    }
                    coalesced.push(cloned);
                }
            }
            other => coalesced.push(other.clone()),
        }
    }

    // Recompute `has_following_content` against visible coalesced segments so stripping
    // trailing hidden subagent finish callbacks / wakeups never leaves the final StepGroup
    // falsely marked `has_following_content = true` (which caused premature collapse and
    // spurious trailing `Working…` popups).
    let mut seen_visible_after = false;
    for seg in coalesced.iter_mut().rev() {
        if let TurnLiveSegmentView::StepGroup {
            has_following_content,
            ..
        } = seg
        {
            *has_following_content = seen_visible_after;
        }
        seen_visible_after = true;
    }

    Some(coalesced)
}

fn normalize_tool_leaf(tool_name: &str) -> String {
    let lower = tool_name.trim().to_ascii_lowercase();
    let without_run = if let Some(rest) = lower.strip_prefix("run") {
        if rest.starts_with(char::is_whitespace) {
            rest.trim_start()
        } else {
            lower.as_str()
        }
    } else {
        lower.as_str()
    };
    let last_part = without_run
        .split("__")
        .last()
        .unwrap_or(without_run)
        .rsplit([':', '/', '.'])
        .next()
        .unwrap_or(without_run)
        .trim();
    let mut leaf = String::with_capacity(last_part.len());
    let mut prev_ws = false;
    for ch in last_part.chars() {
        if ch.is_whitespace() {
            if !prev_ws {
                leaf.push('_');
                prev_ws = true;
            }
        } else {
            leaf.push(ch);
            prev_ws = false;
        }
    }
    leaf
}

pub(super) fn is_timer_tool_name(tool_name: &str) -> bool {
    matches!(
        normalize_tool_leaf(tool_name).as_str(),
        "schedule" | "orbit_timer" | "mcp_orbit_orbit_timer" | "schedule_wakeup"
    )
}

/// Classifies promoted session-level state-change milestone tool calls (`handoff_worktree`),
/// mirroring `classifyStateChangeMilestoneTool` in `turn-delegation-split.ts`.
pub fn is_promoted_state_change_milestone(item: &TimelineItemView) -> bool {
    let TimelineItemView::ToolCall { detail, .. } = item else {
        return false;
    };
    let ToolCallDetail::Generic { tool_name, .. } = detail else {
        return false;
    };
    let leaf = normalize_tool_leaf(tool_name);
    leaf == "handoff_worktree" || leaf == "mcp_orbit_handoff_worktree"
}

/// Computes deterministic folding and trailing-failure hints for a stage turn.
pub fn compute_turn_fold_hint(
    live_segments: &[TurnLiveSegmentView],
    has_active_item: bool,
) -> TurnFoldHintView {
    // Coalesce visible segments by suppressing `AgentMessageVisibility::Hidden` items
    // and joining adjacent `StepGroup`s (matching Desktop `coalescePeerFinishes`).
    enum CoalescedSeg<'a> {
        Steps {
            items: Vec<&'a TimelineItemView>,
            action_steps: u32,
        },
        Assistant {
            text: &'a str,
            streaming: bool,
        },
        Other,
    }

    let mut visible: Vec<CoalescedSeg<'_>> = Vec::with_capacity(live_segments.len());
    for seg in live_segments {
        match seg {
            TurnLiveSegmentView::AgentMessage {
                item: TimelineItemView::AgentMessage { visibility, .. },
                ..
            } if *visibility == AgentMessageVisibility::Hidden => {
                continue;
            }
            TurnLiveSegmentView::Wakeup { label, .. } if is_hidden_wakeup_label(label) => {
                continue;
            }
            TurnLiveSegmentView::StepGroup { items, summary, .. } => {
                if let Some(CoalescedSeg::Steps {
                    items: prev_items,
                    action_steps,
                }) = visible.last_mut()
                {
                    prev_items.extend(items.iter());
                    *action_steps = action_steps.saturating_add(summary.counts.action_steps);
                } else {
                    visible.push(CoalescedSeg::Steps {
                        items: items.iter().collect(),
                        action_steps: summary.counts.action_steps,
                    });
                }
            }
            TurnLiveSegmentView::AssistantMessage {
                item:
                    TimelineItemView::AssistantMessage {
                        text, streaming, ..
                    },
                ..
            } => {
                visible.push(CoalescedSeg::Assistant {
                    text: text.as_str(),
                    streaming: *streaming,
                });
            }
            _ => {
                visible.push(CoalescedSeg::Other);
            }
        }
    }

    let has_settled_final_assistant = !has_active_item
        && visible.len() >= 2
        && matches!(
            visible.last(),
            Some(CoalescedSeg::Assistant {
                text,
                streaming: false,
            }) if !text.trim().is_empty()
        );

    let mut is_worked_only_foldable = false;
    let mut worked_refs: Vec<&TimelineItemView> = Vec::new();
    if has_settled_final_assistant {
        let pre_final = &visible[..visible.len() - 1];
        let mut all_pure_steps = true;
        let mut total_action_steps: u32 = 0;
        for seg in pre_final {
            match seg {
                CoalescedSeg::Steps {
                    items,
                    action_steps,
                } => {
                    if items
                        .iter()
                        .any(|it| is_promoted_state_change_milestone(it))
                    {
                        all_pure_steps = false;
                        break;
                    }
                    total_action_steps = total_action_steps.saturating_add(*action_steps);
                    worked_refs.extend(items.iter().copied());
                }
                _ => {
                    all_pure_steps = false;
                    break;
                }
            }
        }
        if all_pure_steps && !worked_refs.is_empty() && total_action_steps > 0 {
            is_worked_only_foldable = true;
        } else {
            worked_refs.clear();
        }
    }

    let hint_refs: &[&TimelineItemView] = if is_worked_only_foldable {
        &worked_refs
    } else {
        visible
            .iter()
            .rev()
            .find_map(|seg| match seg {
                CoalescedSeg::Steps { items, .. } if !items.is_empty() => Some(items.as_slice()),
                _ => None,
            })
            .unwrap_or(&[])
    };

    let item_count = u32::try_from(hint_refs.len()).unwrap_or(u32::MAX);
    let hidden_count = if item_count > LONG_STEP_LIST_THRESHOLD {
        item_count.saturating_sub(RECENT_VISIBLE_STEP_COUNT)
    } else {
        0
    };
    let trailing_failure_start = find_trailing_unrecovered_failure_start_refs(hint_refs);

    TurnFoldHintView {
        threshold: LONG_STEP_LIST_THRESHOLD,
        recent_visible: RECENT_VISIBLE_STEP_COUNT,
        hidden_count,
        is_worked_only_foldable,
        trailing_failure_start,
    }
}

pub(super) fn build_live_segments(
    body_items: &[TimelineItemView],
    fallback_start_ms: Option<i64>,
    is_compaction_command: bool,
) -> Vec<TurnLiveSegmentView> {
    let mut raw_segments: Vec<TurnLiveSegmentView> = Vec::new();
    let mut step_buf: Vec<TimelineItemView> = Vec::new();
    let mut work_ordinal_counter: u32 = 0;

    let mut flush_steps = |raw_segments: &mut Vec<TurnLiveSegmentView>,
                           step_buf: &mut Vec<TimelineItemView>,
                           has_following_content: bool,
                           following_item: Option<&TimelineItemView>| {
        if step_buf.is_empty() {
            return;
        }
        let first_seq = timeline_item_seq(&step_buf[0]);
        let has_running_step = step_buf.iter().any(|it| {
            matches!(
                it,
                TimelineItemView::ToolCall {
                    status: ToolCallStatus::Running,
                    ..
                }
            )
        });
        let thought_ms = compute_thought_duration_ms(step_buf, following_item);
        let started_at_ms = step_buf
            .iter()
            .find_map(timeline_item_timestamp_ms)
            .or_else(|| {
                raw_segments
                    .is_empty()
                    .then_some(fallback_start_ms)
                    .flatten()
            });
        let latest_activity_ms = step_buf.iter().rev().find_map(timeline_item_timestamp_ms);
        let end_ms = following_item
            .and_then(timeline_item_timestamp_ms)
            .or(latest_activity_ms);
        let work_duration_ms = match (started_at_ms, end_ms) {
            (Some(s), Some(e)) if e - s >= 1000 => Some(e - s),
            _ => None,
        };
        let items = std::mem::take(step_buf);
        let group_key = format!("steps-{}", stable_timeline_item_key(&items[0]));
        let summary = summarize_work_items(&items, thought_ms);
        let fold_hint = Some(compute_step_group_fold_hint(&items));
        let work_ordinal = work_ordinal_counter;
        work_ordinal_counter = work_ordinal_counter.saturating_add(1);
        raw_segments.push(TurnLiveSegmentView::StepGroup {
            key: group_key,
            first_seq,
            items,
            summary,
            thought_duration_ms: thought_ms,
            work_duration_ms,
            started_at_ms,
            latest_activity_ms,
            has_following_content,
            has_running_step,
            work_ordinal,
            fold_hint,
        });
    };

    for (idx, it) in body_items.iter().enumerate() {
        if is_step_row_item(it) {
            step_buf.push(it.clone());
            continue;
        }

        match it {
            TimelineItemView::AssistantMessage {
                seq,
                item_id,
                text,
                streaming,
                ..
            } => {
                if text.trim().is_empty() && !*streaming {
                    continue;
                }
                flush_steps(&mut raw_segments, &mut step_buf, true, Some(it));
                let msg_key = if !item_id.is_empty() {
                    format!("msg-{item_id}")
                } else {
                    format!("msg-seq-{seq}")
                };
                raw_segments.push(TurnLiveSegmentView::AssistantMessage {
                    key: msg_key,
                    item: it.clone(),
                });
            }
            TimelineItemView::AgentMessage { .. } => {
                flush_steps(&mut raw_segments, &mut step_buf, true, Some(it));
                raw_segments.push(TurnLiveSegmentView::AgentMessage {
                    key: stable_timeline_item_key(it),
                    item: it.clone(),
                });
            }
            TimelineItemView::Notice {
                seq,
                level,
                message,
                ..
            } => {
                if level == "wakeup" {
                    flush_steps(&mut raw_segments, &mut step_buf, true, Some(it));
                    raw_segments.push(TurnLiveSegmentView::Wakeup {
                        key: format!("wakeup-{seq}"),
                        label: if message.is_empty() {
                            "Resumed from background task".to_string()
                        } else {
                            message.clone()
                        },
                    });
                } else if is_compaction_notice(level, message) {
                    let is_live = is_live_compaction_notice(level, message);
                    if is_live {
                        // Drop superseded in-progress compaction notices whenever a newer
                        // compaction notice (live or completed) already exists later in the turn.
                        let superseded = body_items[idx + 1..].iter().any(|later| {
                            matches!(
                                later,
                                TimelineItemView::Notice {
                                    level: l2,
                                    message: m2,
                                    ..
                                } if is_compaction_notice(l2, m2)
                            )
                        });
                        if !superseded {
                            flush_steps(&mut raw_segments, &mut step_buf, true, Some(it));
                            raw_segments.push(TurnLiveSegmentView::Compaction {
                                key: format!("compact-live-{seq}"),
                                label: if message.is_empty() {
                                    "Compacting context…".to_string()
                                } else {
                                    message.clone()
                                },
                            });
                        }
                    } else {
                        let normalized = normalize_compaction_label(message, is_compaction_command);
                        let is_dup = matches!(
                            raw_segments.last(),
                            Some(TurnLiveSegmentView::Compaction { label, .. }) if *label == normalized
                        );
                        if !is_dup {
                            flush_steps(&mut raw_segments, &mut step_buf, true, Some(it));
                            raw_segments.push(TurnLiveSegmentView::Compaction {
                                key: format!("compact-{seq}"),
                                label: normalized,
                            });
                        }
                    }
                } else {
                    flush_steps(&mut raw_segments, &mut step_buf, false, Some(it));
                    raw_segments.push(TurnLiveSegmentView::Notice {
                        key: format!("notice-{seq}"),
                        item: it.clone(),
                    });
                }
            }
            _ => {}
        }
    }

    flush_steps(&mut raw_segments, &mut step_buf, false, None);
    raw_segments
}

/// Coalesces contiguous transient API retry notices (`API error (attempt 1..N): ...`) within a
/// turn into a single `TimelineItemView::Notice` anchored at the burst's opening `seq`, so:
/// 1. Streaming retry bursts update ONE banner in place with zero DOM/list key churn,
/// 2. Legacy multi-row retry bursts in existing SQLite histories collapse cleanly into one row,
/// 3. Once forward progress occurs later in the turn, the burst marks `recovered = true` and
///    downgrades `"error"` to `"warning"`, while separate bursts divided by real work stay distinct.
pub(super) fn coalesce_turn_retry_notices(
    body_items: Vec<TimelineItemView>,
) -> Vec<TimelineItemView> {
    if !body_items
        .iter()
        .any(|it| as_retry_notice_item(it).is_some())
    {
        return body_items;
    }

    let mut out = Vec::with_capacity(body_items.len());
    let mut idx = 0;

    while idx < body_items.len() {
        let Some(first) = as_retry_notice_item(&body_items[idx]) else {
            out.push(body_items[idx].clone());
            idx += 1;
            continue;
        };

        let first_seq = first.seq;
        let first_turn_id = first.turn_id.map(ToOwned::to_owned);
        let first_level = first.level;
        let mut max_attempt = first.parsed.attempt;
        let mut max_attempts = first.parsed.max_attempts;
        let mut merged_count = 1u32;
        let mut any_error_level = first_level == "error";
        let mut any_already_recovered = first.parsed.already_recovered;
        let mut latest_detail = first.parsed.detail;
        let mut latest_ts = first.timestamp_ms;
        let mut hidden_between: Vec<TimelineItemView> = Vec::new();

        let mut scan = idx + 1;
        while scan < body_items.len() {
            if matches!(
                &body_items[scan],
                TimelineItemView::AgentMessage {
                    visibility: AgentMessageVisibility::Hidden,
                    ..
                }
            ) {
                hidden_between.push(body_items[scan].clone());
                scan += 1;
                continue;
            }

            if let Some(next) = as_retry_notice_item(&body_items[scan]) {
                merged_count = merged_count.saturating_add(1);
                if next.parsed.attempt >= max_attempt {
                    max_attempt = next.parsed.attempt;
                    if !next.parsed.detail.is_empty() {
                        latest_detail = next.parsed.detail;
                    }
                }
                if next.parsed.max_attempts.is_some() {
                    max_attempts = next.parsed.max_attempts;
                }
                if next.level == "error" {
                    any_error_level = true;
                }
                if next.parsed.already_recovered {
                    any_already_recovered = true;
                }
                if next.timestamp_ms.is_some() {
                    latest_ts = next.timestamp_ms;
                }
                scan += 1;
                continue;
            }

            break;
        }

        let recovered = any_already_recovered || has_subsequent_turn_progress(&body_items[scan..]);
        let effective_level = if recovered {
            "warning".to_string()
        } else if any_error_level {
            "error".to_string()
        } else {
            first_level.to_string()
        };
        let message = orbit_protocol::format_api_retry_notice_message(
            max_attempt,
            max_attempts,
            merged_count,
            recovered,
            &latest_detail,
        );
        let retry = Some(orbit_protocol::build_retry_notice_view(
            max_attempt,
            max_attempts,
            merged_count,
            recovered,
            &latest_detail,
        ));

        out.push(TimelineItemView::Notice {
            seq: first_seq,
            turn_id: first_turn_id,
            level: effective_level,
            message,
            retry,
            timestamp_ms: latest_ts,
        });
        out.extend(hidden_between);
        idx = scan;
    }

    out
}

struct RetryNoticeRef<'a> {
    seq: u64,
    turn_id: Option<&'a str>,
    level: &'a str,
    timestamp_ms: Option<i64>,
    parsed: orbit_protocol::ParsedApiRetryNotice,
}

fn as_retry_notice_item(item: &TimelineItemView) -> Option<RetryNoticeRef<'_>> {
    match item {
        TimelineItemView::Notice {
            seq,
            turn_id,
            level,
            message,
            timestamp_ms,
            ..
        } if level != "wakeup" && !is_compaction_notice(level, message) => {
            let parsed = orbit_protocol::parse_api_retry_notice(message)?;
            Some(RetryNoticeRef {
                seq: *seq,
                turn_id: turn_id.as_deref(),
                level: level.as_str(),
                timestamp_ms: *timestamp_ms,
                parsed,
            })
        }
        _ => None,
    }
}

fn has_subsequent_turn_progress(tail: &[TimelineItemView]) -> bool {
    for item in tail {
        match item {
            TimelineItemView::AssistantThinking { .. }
            | TimelineItemView::ToolCall { .. }
            | TimelineItemView::PermissionRequest { .. }
            | TimelineItemView::QuestionRequest { .. }
            | TimelineItemView::UserPrompt { .. } => return true,
            TimelineItemView::AssistantMessage {
                text, streaming, ..
            } => {
                if *streaming || !text.trim().is_empty() {
                    return true;
                }
            }
            TimelineItemView::AgentMessage { visibility, .. } => {
                if *visibility != AgentMessageVisibility::Hidden {
                    return true;
                }
            }
            TimelineItemView::Notice { level, message, .. } => {
                if level == "wakeup" || is_compaction_notice(level, message) {
                    return true;
                }
                if level == "error" {
                    return false;
                }
            }
        }
    }
    false
}

fn is_compaction_notice(level: &str, message: &str) -> bool {
    level == "compaction"
        || level == "compaction_live"
        || (level != "error" && contains_ascii_case_insensitive(message, "compact"))
}

fn is_live_compaction_notice(level: &str, message: &str) -> bool {
    level == "compaction_live"
        || contains_ascii_case_insensitive(message, "compacting")
        || contains_ascii_case_insensitive(message, "compaction requested")
}

/// Normalize provider compaction notice labels when the turn was explicitly triggered by a
/// manual `/compact` command. Some providers (e.g. Antigravity `CHECKPOINT`) emit the same
/// checkpoint event for manual and automatic compactions; rewriting the auto prefix here also
/// fixes already-persisted timeline history across all clients.
fn normalize_compaction_label(message: &str, is_compaction_command: bool) -> String {
    if !is_compaction_command {
        return message.to_string();
    }
    const AUTO_PREFIX: &str = "Context compacted automatically";
    let trimmed = message.trim();
    if let Some(prefix) = trimmed.get(..AUTO_PREFIX.len())
        && prefix.eq_ignore_ascii_case(AUTO_PREFIX)
    {
        let rest = &trimmed[AUTO_PREFIX.len()..];
        if rest.is_empty() || rest.starts_with(' ') || rest.starts_with('(') {
            return format!("Context compacted{rest}");
        }
    }
    message.to_string()
}

fn compute_thought_duration_ms(
    items: &[TimelineItemView],
    following_item: Option<&TimelineItemView>,
) -> Option<i64> {
    let (first_idx, start_ts) = items.iter().enumerate().find_map(|(idx, it)| {
        if matches!(it, TimelineItemView::AssistantThinking { .. }) {
            timeline_item_timestamp_ms(it).map(|ts| (idx, ts))
        } else {
            None
        }
    })?;

    let end_ts = items[first_idx + 1..]
        .iter()
        .find(|it| !matches!(it, TimelineItemView::AssistantThinking { .. }))
        .and_then(timeline_item_timestamp_ms)
        .or_else(|| {
            following_item
                .filter(|it| !matches!(it, TimelineItemView::AssistantThinking { .. }))
                .and_then(timeline_item_timestamp_ms)
        })?;

    let delta = end_ts - start_ts;
    if delta >= 1000 { Some(delta) } else { None }
}

fn is_step_row_item(item: &TimelineItemView) -> bool {
    matches!(
        item,
        TimelineItemView::AssistantThinking { .. }
            | TimelineItemView::ToolCall { .. }
            | TimelineItemView::PermissionRequest { .. }
            | TimelineItemView::QuestionRequest { .. }
    )
}

pub(super) fn summarize_single_tool_call(
    status: ToolCallStatus,
    summary_title: &str,
    detail: &ToolCallDetail,
) -> (String, bool, super::WorkSummaryClauseView) {
    use super::{WorkSummaryClauseKind, WorkSummaryClauseView};

    if status == ToolCallStatus::Denied {
        let lbl = if matches!(detail, ToolCallDetail::Shell { .. }) {
            "Stopped running the command"
        } else {
            "You declined"
        };
        return (
            lbl.to_string(),
            true,
            WorkSummaryClauseView {
                kind: WorkSummaryClauseKind::Declined,
                count: 1,
                target: None,
                failed: false,
            },
        );
    }

    let failed = status == ToolCallStatus::Failed;
    let with_failed = |base: String,
                       mut clause: WorkSummaryClauseView|
     -> (String, bool, WorkSummaryClauseView) {
        if failed {
            clause.failed = true;
            (format!("{base} (failed)"), true, clause)
        } else {
            (base, false, clause)
        }
    };

    match detail {
        ToolCallDetail::FileRead { path, .. } => {
            let name = basename_of_path(path);
            let clause = WorkSummaryClauseView {
                kind: WorkSummaryClauseKind::ReadFiles,
                count: 1,
                target: (!name.is_empty()).then_some(name.clone()),
                failed: false,
            };
            with_failed(
                if !name.is_empty() {
                    format!("Read {name}")
                } else {
                    "Read a file".to_string()
                },
                clause,
            )
        }
        ToolCallDetail::FileEdit { path, .. } => {
            let is_create = is_file_create_detail(summary_title, detail);
            let name = basename_of_path(path);
            let prefix = if is_create { "Created" } else { "Edited" };
            let clause = WorkSummaryClauseView {
                kind: if is_create {
                    WorkSummaryClauseKind::CreatedFiles
                } else {
                    WorkSummaryClauseKind::EditedFiles
                },
                count: 1,
                target: (!name.is_empty()).then_some(name.clone()),
                failed: false,
            };
            with_failed(
                if !name.is_empty() {
                    format!("{prefix} {name}")
                } else {
                    format!("{prefix} a file")
                },
                clause,
            )
        }
        ToolCallDetail::Search { query, .. } => match classify_search_tool(query, summary_title) {
            SearchSubkind::Web => {
                let clause = WorkSummaryClauseView {
                    kind: WorkSummaryClauseKind::SearchedWeb,
                    count: 1,
                    target: None,
                    failed,
                };
                if failed {
                    ("Failed to search the web".to_string(), true, clause)
                } else {
                    ("Searched the web".to_string(), false, clause)
                }
            }
            SearchSubkind::Glob => with_failed(
                "Looked for files".to_string(),
                WorkSummaryClauseView {
                    kind: WorkSummaryClauseKind::LookedForFiles,
                    count: 1,
                    target: None,
                    failed: false,
                },
            ),
            SearchSubkind::Grep => with_failed(
                "Searched files".to_string(),
                WorkSummaryClauseView {
                    kind: WorkSummaryClauseKind::SearchedFiles,
                    count: 1,
                    target: None,
                    failed: false,
                },
            ),
        },
        ToolCallDetail::Shell { .. } => {
            let clause = WorkSummaryClauseView {
                kind: WorkSummaryClauseKind::RanCommands,
                count: 1,
                target: None,
                failed,
            };
            if failed {
                ("Command failed".to_string(), true, clause)
            } else {
                ("Ran a command".to_string(), false, clause)
            }
        }
        ToolCallDetail::Subagent { .. } => with_failed(
            "Ran an agent".to_string(),
            WorkSummaryClauseView {
                kind: WorkSummaryClauseKind::RanAgents,
                count: 1,
                target: None,
                failed: false,
            },
        ),
        ToolCallDetail::Generic { tool_name, .. } => {
            if PlanTool::named(tool_name).is_some() {
                return (
                    plan_action_label(status).to_owned(),
                    failed,
                    WorkSummaryClauseView {
                        kind: WorkSummaryClauseKind::UpdatedPlan,
                        count: 1,
                        target: None,
                        failed,
                    },
                );
            }
            let parsed = parse_generic_tool_name(tool_name);
            if let Some(server) = parsed.server_name {
                with_failed(
                    format!("Used {server} integration"),
                    WorkSummaryClauseView {
                        kind: WorkSummaryClauseKind::UsedIntegration,
                        count: 1,
                        target: Some(server),
                        failed: false,
                    },
                )
            } else if !parsed.display_label.is_empty() && parsed.display_label != "Tool" {
                with_failed(
                    format!("Used {}", parsed.display_label),
                    WorkSummaryClauseView {
                        kind: WorkSummaryClauseKind::UsedTools,
                        count: 1,
                        target: Some(parsed.display_label),
                        failed: false,
                    },
                )
            } else if failed {
                (
                    "Failed".to_string(),
                    true,
                    WorkSummaryClauseView {
                        kind: WorkSummaryClauseKind::UsedTools,
                        count: 1,
                        target: None,
                        failed: true,
                    },
                )
            } else {
                (
                    "Used a tool".to_string(),
                    false,
                    WorkSummaryClauseView {
                        kind: WorkSummaryClauseKind::UsedTools,
                        count: 1,
                        target: None,
                        failed: false,
                    },
                )
            }
        }
    }
}

pub(super) fn build_live_step_status(item: Option<&TimelineItemView>) -> (String, Option<String>) {
    let Some(item) = item else {
        return ("Working…".to_string(), None);
    };
    match item {
        TimelineItemView::AssistantThinking { .. } => ("Thinking…".to_string(), None),
        TimelineItemView::ToolCall {
            summary_title,
            detail,
            status,
            ..
        } => match detail {
            ToolCallDetail::FileRead { path, .. } => {
                let name = basename_of_path(path);
                let label = if !name.is_empty() {
                    format!("Reading {name}…")
                } else {
                    "Reading a file…".to_string()
                };
                (label, None)
            }
            ToolCallDetail::FileEdit { path, .. } => {
                let is_create = is_file_create_detail(summary_title, detail);
                let name = basename_of_path(path);
                let verb = if is_create { "Creating" } else { "Editing" };
                let label = if !name.is_empty() {
                    format!("{verb} {name}…")
                } else {
                    format!("{verb} a file…")
                };
                (label, None)
            }
            ToolCallDetail::Search { query, .. } => {
                match classify_search_tool(query, summary_title) {
                    SearchSubkind::Web => ("Searching the web…".to_string(), None),
                    SearchSubkind::Glob => ("Looking for files…".to_string(), None),
                    SearchSubkind::Grep => {
                        let q = query.split_whitespace().collect::<Vec<_>>().join(" ");
                        let char_len = q.chars().count();
                        let label = if (1..=28).contains(&char_len) {
                            format!("Searching \"{q}\"…")
                        } else {
                            "Searching files…".to_string()
                        };
                        (label, None)
                    }
                }
            }
            ToolCallDetail::Shell { command, .. } => {
                let first_line = command
                    .lines()
                    .map(|ln| ln.split_whitespace().collect::<Vec<_>>().join(" "))
                    .find(|ln| !ln.is_empty())
                    .unwrap_or_default();
                let label = if first_line.is_empty() {
                    "Running a command…".to_string()
                } else {
                    let short_cmd = truncate_chars_head(&first_line, 36).trim_end().to_string();
                    if short_cmd.ends_with('…') {
                        format!("Running {short_cmd}")
                    } else {
                        format!("Running {short_cmd}…")
                    }
                };
                (label, None)
            }
            ToolCallDetail::Subagent { role, .. } => {
                let clean_role = role.split_whitespace().collect::<Vec<_>>().join(" ");
                let char_len = clean_role.chars().count();
                let label = if (1..=28).contains(&char_len) {
                    format!("Running {clean_role}…")
                } else {
                    "Running subagent…".to_string()
                };
                (label, None)
            }
            ToolCallDetail::Generic { tool_name, .. } => {
                if PlanTool::named(tool_name).is_some() {
                    return (plan_action_label(*status).to_owned(), None);
                }
                let parsed = parse_generic_tool_name(tool_name);
                let label = if let Some(server) = parsed.server_name {
                    format!("Using {server}…")
                } else if !parsed.display_label.is_empty() {
                    format!("Using {}…", parsed.display_label)
                } else {
                    "Using a tool…".to_string()
                };
                (label, None)
            }
        },
        TimelineItemView::PermissionRequest {
            resolved_decision, ..
        } => {
            if resolved_decision.is_some() {
                ("Thinking…".to_string(), None)
            } else {
                ("Waiting for approval…".to_string(), None)
            }
        }
        TimelineItemView::QuestionRequest {
            resolved_answers, ..
        } => {
            if resolved_answers.is_some() {
                ("Thinking…".to_string(), None)
            } else {
                ("Waiting for answer…".to_string(), None)
            }
        }
        _ => ("Working…".to_string(), None),
    }
}
