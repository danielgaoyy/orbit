//! Shared activity-aware liveness, stall detection, and repeated-failure loop guard SSOT.
//!
//! Used uniformly by `FinishSubscriptionManager` (reactive async watches),
//! `wait_barrier` (`orbit_agent(action="wait")`), and `WorkflowManager` (Batch / DAG / Best-of-N)
//! so subagents run without arbitrary preset wall-clock limits while genuinely stalled or looping
//! workers are surfaced promptly and non-destructively.

use std::collections::HashMap;
use std::time::Duration;

use chrono::{DateTime, Utc};
use orbit_protocol::{
    AgentStatus, AgentSummary, OrchestrationConfig, TimelineEvent, TimelinePayload, ToolCallDetail,
    ToolCallStatus,
};

/// Effective activity-aware liveness & loop-guard policy derived from `OrchestrationConfig`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct LivenessPolicy {
    /// Emit a non-destructive soft stall advisory to the parent after this duration of silence
    /// while actively running (`None` = disabled).
    pub(crate) stall_warn_after: Option<Duration>,
    /// Interrupt a genuinely stuck turn into a recoverable paused/error state after this sustained
    /// silence while actively running (`None` = disabled).
    pub(crate) stall_pause_after: Option<Duration>,
    /// Emit a soft loop advisory after this many consecutive identical failing tool calls within
    /// the current turn (`0` = disabled).
    pub(crate) loop_warn_threshold: u32,
}

impl LivenessPolicy {
    pub(crate) fn from_orchestration_config(cfg: &OrchestrationConfig) -> Self {
        let stall_warn_after = (cfg.subagent_stall_warn_secs > 0)
            .then(|| Duration::from_secs(cfg.subagent_stall_warn_secs));
        let stall_pause_after = (cfg.subagent_stall_pause_secs > 0).then(|| {
            let secs = cfg.subagent_stall_pause_secs;
            let effective = match stall_warn_after {
                Some(warn) => secs.max(warn.as_secs()),
                None => secs,
            };
            Duration::from_secs(effective)
        });
        Self {
            stall_warn_after,
            stall_pause_after,
            loop_warn_threshold: cfg.subagent_loop_warn_threshold,
        }
    }
}

/// Summary of consecutive repeated tool failures at the tail of the current turn.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct LoopDetection {
    pub(crate) consecutive_failures: u32,
    pub(crate) tool_name: Option<String>,
    pub(crate) summary: Option<String>,
    pub(crate) last_call_seq: u64,
}

/// Structured liveness & progress snapshot for an active subagent or peer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct AgentLivenessSnapshot {
    pub(crate) last_activity_secs_ago: u64,
    pub(crate) active_tool_name: Option<String>,
    pub(crate) last_event_kind: Option<&'static str>,
    pub(crate) is_exempt_from_stall: bool,
    pub(crate) is_making_progress: bool,
    pub(crate) stall_suspected: bool,
    pub(crate) repeated_failure_count: u32,
    pub(crate) repeated_failure_tool: Option<String>,
}

/// Returns `true` when `status` / suspension state MUST NOT accumulate stall time.
///
/// Exempt states include startup/slot queuing (`Initializing`), human/parent permission gates
/// (`AwaitingPermission`), passive waits on subagents/background tasks/timers (`Waiting`,
/// `Idle` with `has_pending_async_work`, or parked inside `orbit_agent(action="wait")`), and
/// terminal states (`Idle`, `Error`, `Closed`).
pub(crate) fn is_status_exempt_from_stall(
    status: &AgentStatus,
    has_pending_async_work: bool,
    is_suspended_in_wait: bool,
) -> bool {
    if is_suspended_in_wait {
        return true;
    }
    match status {
        AgentStatus::Running { .. } | AgentStatus::AutonomousWakeup { .. } => {
            has_pending_async_work
        }
        AgentStatus::Initializing
        | AgentStatus::AwaitingPermission { .. }
        | AgentStatus::Waiting { .. }
        | AgentStatus::Idle
        | AgentStatus::Error { .. }
        | AgentStatus::Closed => true,
    }
}

/// Returns `true` when a `TimelinePayload` represents forward execution activity that should
/// reset inactivity/stall timers.
pub(crate) fn is_progress_timeline_event(payload: &TimelinePayload) -> bool {
    matches!(
        payload,
        TimelinePayload::AssistantThinking { .. }
            | TimelinePayload::AssistantMessage { .. }
            | TimelinePayload::ToolCall { .. }
            | TimelinePayload::UserPrompt { .. }
            | TimelinePayload::AgentMessage { .. }
            | TimelinePayload::PermissionResolved { .. }
            | TimelinePayload::QuestionResolved { .. }
            | TimelinePayload::Notice { .. }
    )
}

pub(crate) fn timeline_event_kind_label(payload: &TimelinePayload) -> &'static str {
    match payload {
        TimelinePayload::UserPrompt { .. } => "user_prompt",
        TimelinePayload::AssistantThinking { .. } => "thinking",
        TimelinePayload::AssistantMessage {
            streaming: true, ..
        } => "assistant_streaming",
        TimelinePayload::AssistantMessage {
            streaming: false, ..
        } => "assistant_message",
        TimelinePayload::ToolCall { .. } => "tool_call",
        TimelinePayload::PermissionRequest { .. } => "permission_request",
        TimelinePayload::PermissionResolved { .. } => "permission_resolved",
        TimelinePayload::QuestionRequest { .. } => "question_request",
        TimelinePayload::QuestionResolved { .. } => "question_resolved",
        TimelinePayload::Notice { .. } => "notice",
        TimelinePayload::AgentMessage { .. } => "agent_message",
        TimelinePayload::AgentMessageDeliveryUpdated { .. } => "delivery_updated",
        TimelinePayload::StatusChanged { .. } => "status_changed",
    }
}

pub(crate) fn tool_detail_display_name(detail: &ToolCallDetail) -> String {
    match detail {
        ToolCallDetail::Shell { command, .. } => {
            let trimmed = command.trim();
            if trimmed.is_empty() {
                "shell".to_string()
            } else {
                let first_line = trimmed.lines().next().unwrap_or(trimmed).trim();
                let preview: String = first_line.chars().take(60).collect();
                if first_line.chars().count() > 60 {
                    format!("shell: {preview}…")
                } else {
                    format!("shell: {preview}")
                }
            }
        }
        ToolCallDetail::FileRead { path, .. } => format!("read: {path}"),
        ToolCallDetail::FileEdit { path, .. } => format!("edit: {path}"),
        ToolCallDetail::Search { query, .. } => {
            let preview: String = query.trim().chars().take(48).collect();
            format!("search: {preview}")
        }
        ToolCallDetail::Subagent { role, .. } => format!("subagent: {role}"),
        ToolCallDetail::Generic { tool_name, .. } => {
            let t = tool_name.trim();
            if t.is_empty() {
                "tool".to_string()
            } else {
                t.to_string()
            }
        }
    }
}

fn normalized_tool_failure_signature(detail: &ToolCallDetail) -> (String, String) {
    match detail {
        ToolCallDetail::Shell { command, .. } => {
            let norm = command
                .split_whitespace()
                .collect::<Vec<_>>()
                .join(" ")
                .chars()
                .take(120)
                .collect::<String>();
            ("shell".to_string(), format!("shell:{norm}"))
        }
        ToolCallDetail::FileRead { path, .. } => {
            ("file_read".to_string(), format!("read:{}", path.trim()))
        }
        ToolCallDetail::FileEdit { path, .. } => {
            ("file_edit".to_string(), format!("edit:{}", path.trim()))
        }
        ToolCallDetail::Search { query, scope } => (
            "search".to_string(),
            format!(
                "search:{}:{}",
                query.trim(),
                scope.as_deref().unwrap_or("").trim()
            ),
        ),
        ToolCallDetail::Subagent { role, .. } => {
            ("subagent".to_string(), format!("subagent:{}", role.trim()))
        }
        ToolCallDetail::Generic {
            tool_name,
            arguments_json,
        } => {
            let name = tool_name.trim().to_string();
            let args_norm: String = arguments_json
                .split_whitespace()
                .collect::<Vec<_>>()
                .join(" ")
                .chars()
                .take(120)
                .collect();
            (name.clone(), format!("generic:{name}:{args_norm}"))
        }
    }
}

/// Inspect the tail of the current turn (events after the most recent prompt boundary) to detect
/// consecutive identical failing/denied tool calls.
///
/// Any successful `ToolCallStatus::Completed` resets the consecutive streak.
pub(crate) fn detect_repeated_tool_failure_loop(events: &[TimelineEvent]) -> LoopDetection {
    let turn_start_idx = events
        .iter()
        .rposition(|ev| {
            matches!(
                ev.payload,
                TimelinePayload::UserPrompt { .. } | TimelinePayload::AgentMessage { .. }
            )
        })
        .map_or(0, |idx| idx + 1);

    // Coalesce repeated updates to the same `call_id` into its latest state while preserving order.
    let mut order: Vec<String> = Vec::new();
    let mut latest_by_call: HashMap<String, (u64, ToolCallStatus, &ToolCallDetail)> =
        HashMap::new();
    for ev in &events[turn_start_idx..] {
        if let TimelinePayload::ToolCall {
            call_id,
            status,
            detail,
            ..
        } = &ev.payload
        {
            let key = if call_id.trim().is_empty() {
                format!("seq_{}", ev.seq)
            } else {
                call_id.clone()
            };
            if !latest_by_call.contains_key(&key) {
                order.push(key.clone());
            }
            latest_by_call.insert(key, (ev.seq, *status, detail));
        }
    }

    let mut target_sig: Option<String> = None;
    let mut target_tool: Option<String> = None;
    let mut target_summary: Option<String> = None;
    let mut last_call_seq = 0u64;
    let mut streak = 0u32;

    for key in order.into_iter().rev() {
        let Some(&(seq, status, detail)) = latest_by_call.get(&key) else {
            continue;
        };
        match status {
            ToolCallStatus::Running => continue,
            ToolCallStatus::Completed => break,
            ToolCallStatus::Failed | ToolCallStatus::Denied => {
                let (tool_name, sig) = normalized_tool_failure_signature(detail);
                match target_sig.as_deref() {
                    None => {
                        target_sig = Some(sig);
                        target_tool = Some(tool_name);
                        target_summary = Some(tool_detail_display_name(detail));
                        last_call_seq = seq;
                        streak = 1;
                    }
                    Some(expected) if expected == sig => {
                        streak = streak.saturating_add(1);
                    }
                    Some(_) => break,
                }
            }
        }
    }

    LoopDetection {
        consecutive_failures: streak,
        tool_name: target_tool,
        summary: target_summary,
        last_call_seq,
    }
}

/// Compute a structured liveness snapshot for `agent` using its recent timeline tail.
pub(crate) fn inspect_agent_liveness(
    agent: &AgentSummary,
    events: &[TimelineEvent],
    now: DateTime<Utc>,
    is_suspended_in_wait: bool,
    policy: &LivenessPolicy,
) -> AgentLivenessSnapshot {
    let is_exempt = is_status_exempt_from_stall(
        &agent.status,
        agent.has_pending_async_work,
        is_suspended_in_wait,
    );

    let last_progress_ev = events
        .iter()
        .rev()
        .find(|ev| is_progress_timeline_event(&ev.payload));
    let mut last_activity_at = agent.updated_at;
    if let Some(ts) = agent.last_activity_at
        && ts > last_activity_at
    {
        last_activity_at = ts;
    }
    if let Some(ev) = last_progress_ev
        && ev.timestamp > last_activity_at
    {
        last_activity_at = ev.timestamp;
    }
    let last_activity_secs_ago = now
        .signed_duration_since(last_activity_at)
        .num_seconds()
        .max(0) as u64;

    // Identify the most recent tool call that is still in `Running` status.
    let mut active_tool_name: Option<String> = None;
    let mut resolved_calls = std::collections::HashSet::new();
    for ev in events.iter().rev() {
        if let TimelinePayload::ToolCall {
            call_id,
            status,
            detail,
            ..
        } = &ev.payload
        {
            let has_id = !call_id.trim().is_empty();
            match status {
                ToolCallStatus::Completed | ToolCallStatus::Failed | ToolCallStatus::Denied => {
                    if has_id {
                        resolved_calls.insert(call_id.as_str());
                    }
                }
                ToolCallStatus::Running => {
                    if !has_id || !resolved_calls.contains(call_id.as_str()) {
                        active_tool_name = Some(tool_detail_display_name(detail));
                        break;
                    }
                }
            }
        }
    }

    let last_event_kind = last_progress_ev.map(|ev| timeline_event_kind_label(&ev.payload));
    let loop_info = detect_repeated_tool_failure_loop(events);

    let stall_suspected = !is_exempt
        && policy
            .stall_warn_after
            .is_some_and(|warn| last_activity_secs_ago >= warn.as_secs());
    let is_making_progress = is_exempt || !stall_suspected;

    AgentLivenessSnapshot {
        last_activity_secs_ago,
        active_tool_name,
        last_event_kind,
        is_exempt_from_stall: is_exempt,
        is_making_progress,
        stall_suspected,
        repeated_failure_count: loop_info.consecutive_failures,
        repeated_failure_tool: loop_info.summary,
    }
}

pub(crate) fn format_stall_warning_body(
    child: &AgentSummary,
    silent_secs: u64,
    active_tool_name: Option<&str>,
    pause_after_secs: Option<u64>,
) -> String {
    let mut sections = vec![format!(
        "Agent {} ({}) has emitted no new progress events for {}s while still running (NOT killed).",
        child.agent_id, child.title, silent_secs
    )];
    if let Some(tool) = active_tool_name {
        sections.push(format!("Last active tool: {tool}"));
    }
    let pause_note = match pause_after_secs {
        Some(p) if p > silent_secs => format!(
            " If silence continues until {}s, Orbit will pause the stuck turn cleanly while preserving all workspace edits and transcript.",
            p
        ),
        _ => String::new(),
    };
    sections.push(format!(
        "<subagent-stall-advisory>\n\
         This is a non-destructive liveness advisory — the subagent is still running.{pause_note}\n\
         - If a long build, test suite, or deep reasoning step is expected, you may ignore this notice and let it finish (Orbit will wake you automatically when done).\n\
         - To inspect or nudge it, call `orbit_agent(action=\"activity\", agent_id=\"{}\")` or `send_agent_prompt(agent_id=\"{}\", prompt=..., active_turn_behavior=\"steer\")`.\n\
         - Only call `orbit_agent(action=\"cancel\", agent_id=\"{}\")` if you confirm it is genuinely wedged.\n\
         </subagent-stall-advisory>",
        child.agent_id, child.agent_id, child.agent_id
    ));
    sections.join("\n\n")
}

pub(crate) fn format_stall_paused_body(
    child: &AgentSummary,
    silent_secs: u64,
    active_tool_name: Option<&str>,
) -> String {
    let mut sections = vec![format!(
        "Agent {} ({}) was paused after {}s without any progress events.",
        child.agent_id, child.title, silent_secs
    )];
    if let Some(tool) = active_tool_name {
        sections.push(format!("Last active tool before pause: {tool}"));
    }
    sections.push(format!(
        "<subagent-stall-paused>\n\
         Orbit interrupted only the stalled turn while preserving the subagent's session context and workspace/worktree edits.\n\
         Inspect `orbit_agent(action=\"activity\", agent_id=\"{}\")` and either resume with `send_agent_prompt(agent_id=\"{}\", prompt=...)` or handle the remaining work directly.\n\
         </subagent-stall-paused>",
        child.agent_id, child.agent_id
    ));
    sections.join("\n\n")
}

pub(crate) fn format_loop_warning_body(child: &AgentSummary, detection: &LoopDetection) -> String {
    let tool_desc = detection
        .summary
        .as_deref()
        .or(detection.tool_name.as_deref())
        .unwrap_or("tool");
    format!(
        "Agent {} ({}) hit {} consecutive identical tool failures ({}) in the current turn (NOT killed).\n\n\
         <subagent-loop-advisory>\n\
         The worker may be stuck retrying the same failing operation. Inspect `orbit_agent(action=\"activity\", agent_id=\"{}\")` and consider steering it with `send_agent_prompt(agent_id=\"{}\", prompt=..., active_turn_behavior=\"steer\")` or cancelling via `orbit_agent(action=\"cancel\", agent_id=\"{}\")`.\n\
         </subagent-loop-advisory>",
        child.agent_id,
        child.title,
        detection.consecutive_failures,
        tool_desc,
        child.agent_id,
        child.agent_id,
        child.agent_id,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_protocol::{AttentionState, ProviderKind, SessionMode};

    fn dummy_agent(status: AgentStatus, updated_at: DateTime<Utc>) -> AgentSummary {
        AgentSummary {
            agent_id: "ag_worker".into(),
            workspace_id: "ws_1".into(),
            title: "Worker".into(),
            cwd: "/tmp".into(),
            provider: ProviderKind::ClaudeCode,
            acp_agent_id: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
            status,
            attention: AttentionState::None,
            latest_seq: 1,
            timeline_epoch: 0,
            read_seq: 0,
            queued_prompts: Vec::new(),
            is_pinned: false,
            pinned_order: 0,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_phase: None,
            foreground_started_at_ms: None,
            parent_agent_id: Some("ag_parent".into()),
            parent_host_id: None,
            profile_id: None,
            background: false,
            auto_archive: false,
            archived_at: None,
            handle: None,
            labels: HashMap::new(),
            created_at: updated_at,
            updated_at,
            last_activity_at: Some(updated_at),
            last_human_prompt_at: None,
        }
    }

    fn tool_ev(
        seq: u64,
        call_id: &str,
        status: ToolCallStatus,
        cmd: &str,
        ts: DateTime<Utc>,
    ) -> TimelineEvent {
        TimelineEvent {
            seq,
            epoch: 1,
            agent_id: "ag_worker".into(),
            turn_id: Some("t1".into()),
            timestamp: ts,
            payload: TimelinePayload::ToolCall {
                call_id: call_id.into(),
                status,
                detail: ToolCallDetail::Shell {
                    command: cmd.into(),
                    cwd: None,
                    exit_code: if status == ToolCallStatus::Failed {
                        Some(1)
                    } else {
                        Some(0)
                    },
                    output_preview: None,
                },
                background_task: None,
            },
        }
    }

    #[test]
    fn exempt_states_never_flag_stall_suspected() {
        let now = Utc::now();
        let old = now - chrono::Duration::seconds(900);
        let policy = LivenessPolicy {
            stall_warn_after: Some(Duration::from_secs(300)),
            stall_pause_after: Some(Duration::from_secs(1800)),
            loop_warn_threshold: 5,
        };

        for status in [
            AgentStatus::Initializing,
            AgentStatus::AwaitingPermission {
                turn_id: "t1".into(),
                request_id: "p1".into(),
            },
            AgentStatus::Waiting {
                turn_id: None,
                waiting_on: orbit_protocol::AgentWaitingSummary::default(),
            },
        ] {
            let ag = dummy_agent(status, old);
            let snap = inspect_agent_liveness(&ag, &[], now, false, &policy);
            assert!(snap.is_exempt_from_stall);
            assert!(!snap.stall_suspected);
            assert!(snap.is_making_progress);
        }

        // Running but suspended in wait barrier is also exempt.
        let running = dummy_agent(
            AgentStatus::Running {
                turn_id: "t1".into(),
            },
            old,
        );
        let snap_wait = inspect_agent_liveness(&running, &[], now, true, &policy);
        assert!(snap_wait.is_exempt_from_stall);
        assert!(!snap_wait.stall_suspected);

        // Running without progress past stall_warn_after IS suspected.
        let snap_stalled = inspect_agent_liveness(&running, &[], now, false, &policy);
        assert!(!snap_stalled.is_exempt_from_stall);
        assert!(snap_stalled.stall_suspected);
        assert!(!snap_stalled.is_making_progress);
    }

    #[test]
    fn repeated_failure_loop_detects_streak_and_resets_on_success_or_new_prompt() {
        let now = Utc::now();
        let mut events = vec![
            tool_ev(1, "c1", ToolCallStatus::Failed, "cargo test", now),
            tool_ev(2, "c2", ToolCallStatus::Failed, "cargo   test", now),
            tool_ev(3, "c3", ToolCallStatus::Failed, "cargo test", now),
        ];
        let det = detect_repeated_tool_failure_loop(&events);
        assert_eq!(det.consecutive_failures, 3);
        assert_eq!(det.last_call_seq, 3);

        // A successful call resets the streak.
        events.push(tool_ev(
            4,
            "c4",
            ToolCallStatus::Completed,
            "cargo test",
            now,
        ));
        assert_eq!(
            detect_repeated_tool_failure_loop(&events).consecutive_failures,
            0
        );

        // Prior turn failures do not leak across a new UserPrompt boundary.
        events.push(tool_ev(5, "c5", ToolCallStatus::Failed, "cargo test", now));
        events.push(tool_ev(6, "c6", ToolCallStatus::Failed, "cargo test", now));
        events.push(TimelineEvent {
            seq: 7,
            epoch: 1,
            agent_id: "ag_worker".into(),
            turn_id: Some("t2".into()),
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: "u2".into(),
                text: "try another approach".into(),
                badges: Vec::new(),
            },
        });
        events.push(tool_ev(8, "c8", ToolCallStatus::Failed, "cargo test", now));
        assert_eq!(
            detect_repeated_tool_failure_loop(&events).consecutive_failures,
            1
        );
    }

    #[test]
    fn active_tool_name_tracks_unresolved_running_call() {
        let now = Utc::now();
        let ag = dummy_agent(
            AgentStatus::Running {
                turn_id: "t1".into(),
            },
            now,
        );
        let policy = LivenessPolicy::from_orchestration_config(&OrchestrationConfig::default());
        let events = vec![
            tool_ev(1, "c1", ToolCallStatus::Running, "cargo check", now),
            tool_ev(2, "c1", ToolCallStatus::Completed, "cargo check", now),
            tool_ev(
                3,
                "c2",
                ToolCallStatus::Running,
                "cargo test --workspace",
                now,
            ),
        ];
        let snap = inspect_agent_liveness(&ag, &events, now, false, &policy);
        assert_eq!(
            snap.active_tool_name.as_deref(),
            Some("shell: cargo test --workspace")
        );
        assert!(snap.is_making_progress);
    }
}
