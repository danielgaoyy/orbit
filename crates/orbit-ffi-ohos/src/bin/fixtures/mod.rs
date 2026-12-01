use orbit_client_core::contract::{RewindPreviewFileView, RewindPreviewView};
use orbit_client_core::personal_agent::PersonalAgentBriefingView;
use orbit_client_core::render::{DiffFileView, DiffLineKind, DiffLineView, TerminalScreenView};
use orbit_client_core::sidebar::FleetSidebarView;
use orbit_client_core::stage::{
    AgentStageDeltaView, PendingPlanApprovalView, StageTurnView, process_timeline_turns_slice,
};
use orbit_client_core::viewmodel::{
    FleetOverviewView, HostDetailView, TimelineItemView, project_timeline_items,
};
use orbit_ohos::dto::OhosUpdateAgentPayload;
use orbit_protocol::{
    AgentMessageDeliveryStatus, AgentMessageKind, BackgroundTaskInfo, ContextOccupancyBreakdown,
    ContextSegment, ControlOperationItemView, ControlOperationStatusView, GuardianAssessment,
    GuardianDecision, GuardianRiskLevel, PermissionCheckpointRef, PlanApprovalPayload, PromptBadge,
    QuestionItem, RewindCheckpointKind, TimelineEvent, TimelinePayload, ToolCallDetail,
    ToolCallStatus,
};
use serde_json::{Value, to_value};
use std::collections::HashMap;
use std::error::Error;

const HOST: &str = "replay-host";
const AGENT: &str = "ag_replay";
const FRAMES: u32 = 500;
const TURNS: u32 = 100;

fn make_event(seq: u64, turn_id: Option<&str>, payload: TimelinePayload) -> TimelineEvent {
    let total_ms = seq.saturating_mul(25);
    let secs = (total_ms / 1000) % 60;
    let mins = (total_ms / 60_000) % 60;
    let hours = (total_ms / 3_600_000) % 24;
    let ms = total_ms % 1000;
    let ts_iso = format!("1970-01-01T{hours:02}:{mins:02}:{secs:02}.{ms:03}Z");
    let raw = serde_json::json!({
        "agent_id": AGENT,
        "seq": seq,
        "epoch": 1,
        "turn_id": turn_id,
        "timestamp": ts_iso,
        "payload": payload,
    });
    serde_json::from_value(raw).unwrap_or_else(|e| panic!("valid fixture TimelineEvent: {e}"))
}

fn project_events(events: &[TimelineEvent]) -> Vec<TimelineItemView> {
    project_timeline_items(events, Some("/repo"))
}

fn prompt_event(seq: u64, turn_id: &str) -> TimelineEvent {
    make_event(
        seq,
        Some(turn_id),
        TimelinePayload::UserPrompt {
            message_id: format!("prompt-{seq}"),
            text: "/plan Show the result.".into(),
            badges: vec![PromptBadge {
                kind: "slash".into(),
                label: "/plan".into(),
                path: None,
            }],
        },
    )
}

fn reply_event(
    turn_index: u32,
    seq: u64,
    turn_id: &str,
    text: &str,
    streaming: bool,
) -> TimelineEvent {
    make_event(
        seq,
        Some(turn_id),
        TimelinePayload::AssistantMessage {
            item_id: format!("reply-{turn_index}"),
            text: text.into(),
            streaming,
        },
    )
}

fn turn(
    index: u32,
    seq: u64,
    text: &str,
    streaming: bool,
) -> Result<StageTurnView, Box<dyn Error>> {
    let tid = format!("turn-{index}");
    let events = [
        prompt_event(u64::from(index) * 2 + 1, &tid),
        reply_event(index, seq, &tid, text, streaming),
    ];
    let items = project_events(&events);
    process_timeline_turns_slice(&items, 0, index, Some("/repo"))
        .turns
        .pop()
        .ok_or_else(|| "stage projection produced no turn".into())
}

fn delta(revision: u64, replace: u32, turns: Vec<StageTurnView>) -> AgentStageDeltaView {
    let total_turn_count = replace + turns.len() as u32;
    AgentStageDeltaView {
        revision,
        host_id: HOST.into(),
        agent: None,
        replace_from_turn_index: replace,
        window_start_turn_index: 0,
        changed_turns: turns,
        total_turn_count,
        pending_permissions: vec![],
        pending_questions: vec![],
        pending_plan_approval: None,
        session_turn_diffs: vec![],
        insights: Default::default(),
        latest_seq: revision,
        reset: replace == 0,
        aux_revision: 1,
        aux_unchanged: replace > 0,
        has_older_turns: false,
        has_older_history: false,
        oldest_loaded_seq: 1,
    }
}

fn timeline_examples() -> Vec<TimelineItemView> {
    let detail = ToolCallDetail::FileRead {
        path: "README.md".into(),
        start_line: Some(1),
        end_line: Some(10),
    };
    let events = vec![
        prompt_event(1, "turn-0"),
        make_event(
            2,
            Some("turn-0"),
            TimelinePayload::AssistantThinking {
                item_id: "thought".into(),
                text: "Reading".into(),
            },
        ),
        reply_event(0, 3, "turn-0", "Finished.", false),
        make_event(
            4,
            Some("turn-0"),
            TimelinePayload::ToolCall {
                call_id: "read".into(),
                status: ToolCallStatus::Completed,
                detail: detail.clone(),
                background_task: Some(BackgroundTaskInfo {
                    task_id: Some("job".into()),
                    label: None,
                    log_path: None,
                }),
            },
        ),
        make_event(
            5,
            Some("turn-0"),
            TimelinePayload::PermissionRequest {
                request_id: "approval".into(),
                title: "Review change".into(),
                detail: detail.clone(),
                allowed_decisions: vec!["allow_once".into()],
                guardian_assessment: Some(GuardianAssessment {
                    risk_level: GuardianRiskLevel::Low,
                    decision: GuardianDecision::RequireHuman,
                    confidence: 1.,
                    classifier_tier: "deterministic_tier1".into(),
                    reason: "Requested review".into(),
                    signals: vec![],
                    latency_ms: 1,
                }),
                plan_approval: Some(PlanApprovalPayload {
                    plan_markdown: "Review the file.".into(),
                    plan_title: None,
                    plan_file_path: None,
                    summary: None,
                    plan_file_backed: false,
                    allowed_prompts: vec![],
                    source: None,
                }),
            },
        ),
        make_event(
            6,
            Some("turn-0"),
            TimelinePayload::QuestionRequest {
                request_id: "question".into(),
                questions: vec![QuestionItem {
                    id: "q1".into(),
                    header: None,
                    question: "Continue?".into(),
                    options: vec!["Yes".into()],
                    is_multi_select: false,
                }],
            },
        ),
        make_event(
            7,
            Some("turn-0"),
            TimelinePayload::Notice {
                level: "info".into(),
                message: "Ready".into(),
            },
        ),
        make_event(
            8,
            Some("turn-0"),
            TimelinePayload::AgentMessage {
                message_id: "agent-message".into(),
                kind: AgentMessageKind::DirectMessage,
                source_agent_id: Some("peer".into()),
                source_host_id: Some(HOST.into()),
                source_title: Some("Peer".into()),
                event: Some("review".into()),
                text: "Ready".into(),
                permission_context: Some(PermissionCheckpointRef {
                    agent_id: "peer".into(),
                    host_id: Some(HOST.into()),
                    request_id: "approval".into(),
                    title: "Read file".into(),
                    detail,
                    allowed_decisions: vec!["allow_once".into()],
                }),
                delivery_status: Some(AgentMessageDeliveryStatus::Settled),
                delivery_turn_id: Some("turn".into()),
                blocking_turn_id: Some("prior-turn".into()),
                queued_at_ms: Some(150),
                dispatched_at_ms: Some(175),
                settled_at_ms: Some(200),
            },
        ),
    ];
    project_events(&events)
}

fn rich_stage_turn() -> Result<StageTurnView, Box<dyn Error>> {
    let events = vec![
        prompt_event(1, "turn-rich"),
        make_event(
            2,
            Some("turn-rich"),
            TimelinePayload::ToolCall {
                call_id: "read-1".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::FileRead {
                    path: "README.md".into(),
                    start_line: Some(1),
                    end_line: Some(10),
                },
                background_task: None,
            },
        ),
        make_event(
            3,
            Some("turn-rich"),
            TimelinePayload::AgentMessage {
                message_id: "hidden-finish-3".into(),
                kind: AgentMessageKind::FinishNotification,
                source_agent_id: Some("peer".into()),
                source_host_id: Some(HOST.into()),
                source_title: Some("Peer".into()),
                event: Some("finished".into()),
                text: "Agent peer finished.".into(),
                permission_context: None,
                delivery_status: Some(AgentMessageDeliveryStatus::Settled),
                delivery_turn_id: None,
                blocking_turn_id: None,
                queued_at_ms: None,
                dispatched_at_ms: None,
                settled_at_ms: None,
            },
        ),
        make_event(
            4,
            Some("turn-rich"),
            TimelinePayload::ToolCall {
                call_id: "cmd-fail".into(),
                status: ToolCallStatus::Failed,
                detail: ToolCallDetail::Shell {
                    command: "cargo test".into(),
                    cwd: Some("/repo".into()),
                    exit_code: Some(1),
                    output_preview: Some("1 failed".into()),
                },
                background_task: None,
            },
        ),
        make_event(
            5,
            Some("turn-rich"),
            TimelinePayload::Notice {
                level: "wakeup".into(),
                message: "Resumed from background timer".into(),
            },
        ),
        reply_event(0, 6, "turn-rich", "Finished.", false),
    ];
    let items = project_events(&events);
    process_timeline_turns_slice(&items, 0, 0, Some("/repo"))
        .turns
        .pop()
        .ok_or_else(|| "stage projection produced no turn".into())
}

pub(super) fn contracts() -> Result<Vec<(String, Value)>, Box<dyn Error>> {
    let stage_turn = rich_stage_turn()?;
    let mut frame = delta(6, 0, vec![stage_turn.clone()]);
    frame.pending_plan_approval = Some(PendingPlanApprovalView {
        seq: 6,
        request_id: "approval".into(),
        title: "Review".into(),
        plan_markdown: "Read file".into(),
        plan_title: None,
        plan_file_path: None,
        summary: None,
        allowed_prompts: vec![],
        source: None,
        blocks: vec![],
        timestamp_ms: Some(50),
    });
    let rewind_preview = RewindPreviewView {
        agent_id: "ag_1".into(),
        to_seq: 6,
        checkpoint_kind: RewindCheckpointKind::GitTree,
        files: vec![RewindPreviewFileView {
            path: "README.md".into(),
            action: "modify".into(),
            additions: 1,
            deletions: 1,
            reverse_unified_diff: "--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-new\n+old\n"
                .into(),
            has_external_conflict: true,
            diff_file: Some(DiffFileView {
                path: "README.md".into(),
                additions: 1,
                deletions: 1,
                lines: vec![DiffLineView {
                    kind: DiffLineKind::Added,
                    old_line: None,
                    new_line: Some(1),
                    content: "old".into(),
                    tokens: vec![],
                    inline_changes: vec![],
                }],
            }),
        }],
        external_conflicts: vec!["README.md".into()],
    };
    let context_occupancy = ContextOccupancyBreakdown {
        agent_id: "ag_1".into(),
        model: "claude-opus-5-5".into(),
        context_window_tokens: 200_000,
        total_used_tokens: 140_000,
        occupancy_percent: 70.0,
        segments: vec![ContextSegment {
            category: "history".into(),
            label: "Conversation".into(),
            tokens: 140_000,
            percent: 70.0,
        }],
    };
    let mut labels = HashMap::new();
    labels.insert("role".into(), "reviewer".into());
    let update_agent_req = OhosUpdateAgentPayload {
        host_id: HOST.into(),
        agent_id: "ag_1".into(),
        title: Some("Renamed".into()),
        model: Some("claude-opus-5-5".into()),
        effort: Some("high".into()),
        fast_mode: Some(false),
        mode: Some("accept_edits".into()),
        labels: Some(labels),
        handle: Some("reviewer".into()),
    };
    let control_op_status = ControlOperationStatusView {
        found: true,
        op_id: "ctrl_sample_01".into(),
        agent_id: Some("ag_1".into()),
        aggregate_status: "partially_applied".into(),
        error: Some("session/set_model rejected (-32602): model unavailable".into()),
        items: vec![
            ControlOperationItemView {
                item_index: 0,
                method: "session/set_mode".into(),
                field: "mode".into(),
                target_value: "\"plan\"".into(),
                rpc_id: "101".into(),
                rpc_id_num: 101,
                status: "applied".into(),
                error: None,
                resolved_at_shim_seq: 42,
            },
            ControlOperationItemView {
                item_index: 1,
                method: "session/set_model".into(),
                field: "model".into(),
                target_value: "bad-model".into(),
                rpc_id: "102".into(),
                rpc_id_num: 102,
                status: "rejected".into(),
                error: Some("session/set_model rejected (-32602): model unavailable".into()),
                resolved_at_shim_seq: 43,
            },
        ],
    };
    let mut result = vec![
        ("AgentStageDeltaView".into(), to_value(frame)?),
        ("StageTurnView".into(), to_value(stage_turn)?),
        ("RewindPreviewView".into(), to_value(rewind_preview)?),
        (
            "ContextOccupancyBreakdownView".into(),
            to_value(context_occupancy)?,
        ),
        ("UpdateAgentRequestView".into(), to_value(update_agent_req)?),
        (
            "ControlOperationStatusView".into(),
            to_value(control_op_status)?,
        ),
        (
            "FleetOverviewView".into(),
            to_value(FleetOverviewView {
                revision: 1,
                total_pending_approvals: 0,
                hosts: vec![],
                projects: vec![],
                project_order: vec![],
            })?,
        ),
        (
            "HostDetailView".into(),
            to_value(HostDetailView::default())?,
        ),
        (
            "FleetSidebarView".into(),
            to_value(FleetSidebarView {
                revision: 1,
                projects: vec![],
                launchpad_projects: vec![],
                needs_attention: vec![],
                pinned_conversations: vec![],
            })?,
        ),
        (
            "PersonalAgentBriefingView".into(),
            to_value(PersonalAgentBriefingView::default())?,
        ),
        (
            "TerminalScreenView".into(),
            to_value(TerminalScreenView {
                cols: 80,
                rows: 24,
                cursor_row: 0,
                cursor_col: 0,
                rows_data: vec![],
            })?,
        ),
    ];
    for item in timeline_examples() {
        let value = to_value(item)?;
        let tag = value["item_type"]
            .as_str()
            .ok_or("missing timeline discriminator")?;
        result.push((format!("TimelineItemView.{tag}"), value));
    }
    Ok(result)
}

pub(super) fn recording() -> Result<String, Box<dyn Error>> {
    // The first frame seeds the history. Each further delta replaces only turn 99.
    let mut history = (0..TURNS - 1)
        .map(|i| turn(i, u64::from(i) * 2 + 2, "Done.", false))
        .collect::<Result<Vec<_>, _>>()?;
    const MARKDOWN: &str = concat!(
        "The stream contains one measurement per sensor. Each completed reading contributes ",
        "to a running total. The accumulator below starts at zero and uses the same units ",
        "as the original readings.\n\n",
        "```rust\nlet total: u32 = readings.iter().sum();\n```\n\n",
        "The first two readings give a small example that can be checked by hand.\n\n",
        "| Sensor | Reading |\n|---|---|\n| A | 3 |\n| B | 4 |\n\n",
        "For independent axes, the distance is $r=\\sqrt{x^2+y^2}$. Substituting the readings gives\n\n",
        "$$\nr^2 = 3^2 + 4^2 = 25\n$$\n\n",
        "The diagram shows how both inputs reach the distance calculation.\n\n",
        "```mermaid\ngraph TD\nA[Sensor A] --> C[Distance]\nB[Sensor B] --> C\n```\n\n",
        "The final distance is five units.",
    );
    let mut output = String::from("[\n");
    for i in 0..FRAMES {
        let revision = u64::from(TURNS * 2 + i);
        // ASCII recording: each frame reveals a longer prefix of the same reply.
        let end = (i as usize + 1) * MARKDOWN.len() / FRAMES as usize;
        let last = turn(TURNS - 1, revision, &MARKDOWN[..end], i + 1 != FRAMES)?;
        let frame = if i == 0 {
            history.push(last);
            delta(revision, 0, std::mem::take(&mut history))
        } else {
            delta(revision, TURNS - 1, vec![last])
        };
        if i > 0 {
            output.push_str(",\n");
        }
        output.push_str(&serde_json::to_string(&frame)?);
    }
    output.push_str("\n]\n");
    Ok(output)
}
