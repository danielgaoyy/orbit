use std::collections::HashMap;

use super::envelopes::*;
use super::insights::*;
use super::tool_describe::*;
use super::turns::*;
use super::*;
use orbit_protocol::QuestionItem;
use orbit_protocol::{
    AgentMessageKind, ProviderSubagentDescriptor, ProviderSubagentStatus, ToolCallDetail,
};

use crate::render::{DiffLineKind, DiffLineView};

fn make_tool(
    seq: u64,
    status: ToolCallStatus,
    summary_title: &str,
    detail: ToolCallDetail,
    diff_files: Vec<DiffFileView>,
    ts: i64,
) -> TimelineItemView {
    TimelineItemView::ToolCall {
        turn_id: None,
        seq,
        call_id: format!("tc_{seq}"),
        status,
        summary_title: summary_title.to_string(),
        detail,
        background_task: None,
        step_descriptor: None,
        diff_files,
        timestamp_ms: Some(ts),
    }
}

#[test]
fn plan_snapshots_replace_atomically_and_keep_ids_when_reordered() {
    use SessionPlanStepStatus::*;
    let agy = plan_tool(
        1,
        "Run default_api: update_steps",
        r#"{"steps":[
            {"title":"A","status":"done"},{"title":"B","status":"running"},
            {"title":"C","status":"canceled"},{"title":"D","status":"error"},
            {"title":"E","status":"unknown"},{"title":"A","status":"pending"}]}"#,
    );
    let first = plan_steps(std::slice::from_ref(&agy));
    assert_eq!(
        first.iter().map(|s| s.status).collect::<Vec<_>>(),
        [Completed, InProgress, Skipped, Failed, Pending, Pending]
    );
    assert_ne!(first[0].id, first[5].id);

    let codex = plan_tool(
        2,
        "codex/update_plan",
        r#"{"explanation":"reordered","plan":[{"step":"B","status":"completed"},{"step":"A","status":"in_progress"}]}"#,
    );
    let items = [agy, codex];
    let second = plan_steps(&items);
    assert_eq!(second.len(), 2);
    assert_eq!((&second[0].id, second[0].status), (&first[1].id, Completed));
    assert_eq!(
        (&second[1].id, second[1].status),
        (&first[0].id, InProgress)
    );
    assert!(second.iter().all(|s| s.updated_seq == 2));
}

fn plan_tool(seq: u64, name: &str, args: &str) -> TimelineItemView {
    make_tool(
        seq,
        ToolCallStatus::Completed,
        name,
        ToolCallDetail::Generic {
            tool_name: name.to_owned(),
            arguments_json: args.to_owned(),
        },
        Vec::new(),
        0,
    )
}

fn plan_notice(seq: u64, message: &str) -> TimelineItemView {
    TimelineItemView::Notice {
        turn_id: None,
        seq,
        level: "info".into(),
        message: message.to_owned(),
        retry: None,
        timestamp_ms: None,
    }
}

fn plan_prompt(seq: u64) -> TimelineItemView {
    TimelineItemView::UserPrompt {
        turn_id: None,
        seq,
        message_id: format!("prompt-{seq}"),
        text: String::new(),
        display_text: String::new(),
        slash_directive: None,
        badges: Vec::new(),
        inferred_badges: Vec::new(),
        blocks: Vec::new(),
        timestamp_ms: None,
    }
}

fn plan_steps(items: &[TimelineItemView]) -> Vec<SessionPlanStepView> {
    derive_session_insights(items, None, None, &[], &[]).plan_steps
}

#[test]
fn plan_todowrite_and_acp_replay_exact_notice_markers() {
    use SessionPlanStepStatus::*;
    let mut items = vec![plan_tool(
        1,
        "todo_write",
        r#"{"todos":[{"content":" Build ","id":"abc","status":"in_progress","activeForm":"Building"}]}"#,
    )];
    assert_eq!(
        plan_steps(&items),
        [SessionPlanStepView {
            title: "Build".into(),
            id: "abc".into(),
            status: InProgress,
            active_form: Some("Building".into()),
            updated_seq: 1,
        }]
    );
    items.push(plan_notice(
        2,
        "Plan:\n[x] Shipped\n[~] Verify\non device\n[ ] Await review\n[-] Skip\n[!] Retry",
    ));
    let steps = plan_steps(&items);
    assert_eq!(
        steps
            .iter()
            .map(|s| (s.title.as_str(), s.status))
            .collect::<Vec<_>>(),
        [
            ("Shipped", Completed),
            ("Verify\non device", InProgress),
            ("Await review", Pending),
            ("Skip", Skipped),
            ("Retry", Failed)
        ]
    );
    assert!(
        steps
            .iter()
            .all(|s| s.active_form.is_none() && s.updated_seq == 2)
    );
    items.push(plan_notice(3, "Plan:\n"));
    assert!(plan_steps(&items).is_empty());
}

#[test]
fn plan_task_updates_patch_delete_and_preserve_sequential_ids() {
    let mut items = vec![
        plan_tool(
            1,
            "TaskCreate",
            r#"{"subject":"Compile","description":"test","activeForm":"Compiling"}"#,
        ),
        plan_tool(2, "TaskCreate", r#"{"subject":"Test"}"#),
        plan_tool(3, "TaskUpdate", r#"{"taskId":"1","status":"in_progress"}"#),
        plan_tool(
            4,
            "TaskUpdate",
            r#"{"taskId":"1","subject":"Rebuild","activeForm":"Rebuilding"}"#,
        ),
        plan_tool(5, "TaskUpdate", r#"{"taskId":"2","status":"deleted"}"#),
        plan_tool(6, "TaskUpdate", r#"{"taskId":"missing","status":"failed"}"#),
        plan_tool(7, "TaskList", "{}"),
    ];
    let steps = plan_steps(&items);
    assert_eq!(
        steps,
        [SessionPlanStepView {
            id: "1".into(),
            title: "Rebuild".into(),
            active_form: Some("Rebuilding".into()),
            status: SessionPlanStepStatus::InProgress,
            updated_seq: 4,
        }]
    );
    let third = plan_tool(8, "TaskCreate", r#"{"subject":"Ship"}"#);
    items.extend([third.clone(), third]);
    let steps = plan_steps(&items);
    assert_eq!(steps.len(), 2);
    assert_eq!(steps[1].id, "3");
    assert_eq!(steps[1].status, SessionPlanStepStatus::Pending);
    items.push(plan_tool(
        9,
        "TaskUpdate",
        r#"{"taskId":"1","status":"deleted"}"#,
    ));
    items.push(plan_tool(
        10,
        "TaskUpdate",
        r#"{"taskId":"3","status":"deleted"}"#,
    ));
    assert!(plan_steps(&items).is_empty());
}

#[test]
fn plan_task_create_uses_available_result_id_before_falling_back() {
    let items = [
        plan_tool(
            1,
            "TaskCreate",
            r#"{"subject":"A","output_preview":"Task #17 created successfully: A"}"#,
        ),
        plan_tool(
            2,
            "TaskCreate",
            r#"{"subject":"B","output_preview":"{\"task\":{\"id\":\"abc\"}}"}"#,
        ),
        plan_tool(
            3,
            "TaskCreate",
            r#"{"subject":"C","output_preview":{"task":{"id":"21"}}}"#,
        ),
        plan_tool(
            4,
            "TaskCreate",
            r#"{"subject":"Ticket #99","output_preview":"unrelated #99"}"#,
        ),
        plan_tool(5, "TaskUpdate", r#"{"taskId":"abc","status":"completed"}"#),
    ];
    let steps = plan_steps(&items);
    assert_eq!(
        steps.iter().map(|s| s.id.as_str()).collect::<Vec<_>>(),
        ["17", "abc", "21", "22"]
    );
    assert_eq!(steps[1].status, SessionPlanStepStatus::Completed);
}

#[test]
fn plan_survives_turn_boundary_until_a_new_plan_is_created() {
    let mut items = vec![
        plan_prompt(1),
        plan_tool(2, "TaskCreate", r#"{"subject":"Old"}"#),
        plan_prompt(3),
        plan_tool(4, "TaskUpdate", r#"{"taskId":"1","status":"completed"}"#),
    ];
    assert_eq!(
        plan_steps(&items)[0].status,
        SessionPlanStepStatus::Completed
    );
    items.push(plan_tool(5, "TaskCreate", r#"{"subject":"New"}"#));
    let steps = plan_steps(&items);
    assert_eq!(steps.len(), 1);
    assert_eq!(
        (steps[0].id.as_str(), steps[0].title.as_str()),
        ("2", "New")
    );
    items.push(plan_prompt(6));
    items.push(plan_notice(7, "Plan:\n[~] From ACP"));
    let steps = plan_steps(&items);
    assert_eq!(steps.len(), 1);
    assert_eq!(steps[0].title, "From ACP");
}

#[test]
fn plan_rejects_partial_malformed_denied_and_unrelated_updates() {
    let mut items = vec![plan_notice(1, "Plan:\n[~] Keep")];
    let original = plan_steps(&items);
    let mut failed = plan_tool(2, "update_plan", r#"{"plan":[]}"#);
    if let TimelineItemView::ToolCall { status, .. } = &mut failed {
        *status = ToolCallStatus::Failed;
    }
    let mut denied = plan_tool(3, "TodoWrite", r#"{"todos":[]}"#);
    if let TimelineItemView::ToolCall { status, .. } = &mut denied {
        *status = ToolCallStatus::Denied;
    }
    items.extend([
        failed,
        denied,
        plan_prompt(4),
        plan_tool(5, "update_steps", r#"{"steps":[{"title":"partial"}"#),
        plan_tool(6, "TodoWrite", r#"{"todos":[{"content":"valid"},{}]}"#),
        plan_tool(7, "TaskCreate", r#"{"description":"missing subject"}"#),
        plan_tool(8, "TodoWrite", r#"{"todos":null}"#),
        plan_tool(
            9,
            "TodoWrite",
            r#"{"todos":[{"id":"dup","content":"A"},{"id":"dup","content":"B"}]}"#,
        ),
        plan_tool(10, "pretend_update_plan", r#"{"plan":[]}"#),
        plan_notice(11, "prefix Plan:\n[ ] ignore"),
        plan_notice(12, "Plan:\nmalformed"),
    ]);
    assert_eq!(plan_steps(&items), original);
    items.push(plan_tool(13, "mcp__agent__update_plan", r#"{"plan":[]}"#));
    assert!(plan_steps(&items).is_empty());
}

#[test]
fn plan_work_steps_have_quiet_labels_and_keep_failures_visible() {
    let mut items = Vec::new();
    for name in [
        "Run update_steps",
        "mcp__agent__update_plan",
        "TodoWrite",
        "TaskCreate",
        "TaskUpdate",
    ] {
        let item = plan_tool(1, name, "{}");
        let summary = summarize_work_items(std::slice::from_ref(&item), None);
        assert_eq!(summary.label, "Updated plan");
        let descriptor = describe_tool_step(&item, None).expect("tool descriptor");
        assert_eq!(descriptor.verb, "Updated plan");
        assert!(descriptor.target.is_empty());
        items.push(item);
    }
    assert_eq!(summarize_work_items(&items, None).label, "Updated plan");
    let mut item = plan_tool(1, "TaskUpdate", "{}");
    for (next, label) in [
        (ToolCallStatus::Running, "Updating plan…"),
        (ToolCallStatus::Failed, "Plan update failed"),
    ] {
        if let TimelineItemView::ToolCall { status, .. } = &mut item {
            *status = next;
        }
        let summary = summarize_work_items(std::slice::from_ref(&item), None);
        assert_eq!(summary.live_label, label);
        assert_eq!(summary.label, label);
        assert_eq!(
            summary.label_includes_failure,
            next == ToolCallStatus::Failed
        );
    }
}

#[test]
fn plan_json_accepts_legacy_snapshots_and_omits_empty_fields() {
    let legacy = serde_json::to_value(SessionInsightsView::default()).expect("legacy insights");
    assert!(legacy.get("plan_steps").is_none());
    let saved: SessionInsightsView = serde_json::from_value(legacy).expect("compatible insights");
    assert!(saved.plan_steps.is_empty());
    let views =
        derive_session_insights(&[plan_notice(9, "Plan:\n[~] Build")], None, None, &[], &[]);
    let json = serde_json::to_value(&views).expect("insights with plan");
    let first = &json["plan_steps"][0];
    assert_eq!(first["status"], "in_progress");
    assert_eq!(first["updated_seq"], 9);
    assert!(first.get("active_form").is_none());
    assert_eq!(
        serde_json::from_value::<SessionInsightsView>(json).expect("read"),
        views
    );
}

#[test]
fn single_tool_calls_and_step_descriptors_match_desktop() {
    let read_item = make_tool(
        1,
        ToolCallStatus::Completed,
        "Read file",
        ToolCallDetail::FileRead {
            path: "/workspace/orbit/src/omni-composer.tsx".into(),
            start_line: Some(10),
            end_line: Some(45),
        },
        Vec::new(),
        1000,
    );
    let desc = describe_tool_step(&read_item, Some("/workspace/orbit")).expect("desc");
    assert_eq!(desc.kind, ToolStepKind::FileRead);
    assert_eq!(desc.verb, "Read");
    assert_eq!(desc.target, "src/omni-composer.tsx");
    assert_eq!(desc.secondary_meta.as_deref(), Some("L10–45"));

    let summary = summarize_work_items(&[read_item], None);
    assert_eq!(summary.label, "Read omni-composer.tsx");
    assert!(!summary.label_includes_failure);

    let failed_shell = make_tool(
        2,
        ToolCallStatus::Failed,
        "$ cargo test",
        ToolCallDetail::Shell {
            command: "cargo test".into(),
            cwd: None,
            exit_code: Some(101),
            output_preview: Some("test failed".into()),
        },
        Vec::new(),
        2000,
    );
    let shell_summary = summarize_work_items(&[failed_shell], None);
    assert_eq!(shell_summary.label, "Command failed");
    assert!(shell_summary.label_includes_failure);
}

#[test]
fn multi_tool_category_bucketing_prioritizes_and_collapses_overflow() {
    let items = vec![
        make_tool(
            1,
            ToolCallStatus::Completed,
            "Read a",
            ToolCallDetail::FileRead {
                path: "/repo/a.rs".into(),
                start_line: None,
                end_line: None,
            },
            Vec::new(),
            1000,
        ),
        make_tool(
            2,
            ToolCallStatus::Completed,
            "Edit a",
            ToolCallDetail::FileEdit {
                path: "/repo/a.rs".into(),
                unified_diff: None,
            },
            Vec::new(),
            1500,
        ),
        make_tool(
            3,
            ToolCallStatus::Completed,
            "Edit b",
            ToolCallDetail::FileEdit {
                path: "/repo/b.rs".into(),
                unified_diff: None,
            },
            Vec::new(),
            2000,
        ),
        make_tool(
            4,
            ToolCallStatus::Completed,
            "$ cargo check",
            ToolCallDetail::Shell {
                command: "cargo check".into(),
                cwd: None,
                exit_code: Some(0),
                output_preview: None,
            },
            Vec::new(),
            2500,
        ),
    ];

    // 3 categories (edit tier 1, explore tier 3, shell tier 4) -> count-free natural clauses
    let three_cat = summarize_work_items(&items, None);
    assert_eq!(three_cat.label, "Edited files, read a file, ran a command");

    // 2 categories (edit + shell) -> exact `Edited files, ran a command`
    let two_cat = summarize_work_items(&items[1..], None);
    assert_eq!(two_cat.label, "Edited files, ran a command");

    // 4 categories -> lists all categories without numeric counts or `and N more steps`
    let mut four_cat_items = items;
    four_cat_items.push(make_tool(
        5,
        ToolCallStatus::Completed,
        "mcp__github__list_pulls",
        ToolCallDetail::Generic {
            tool_name: "mcp__github__list_pulls".into(),
            arguments_json: "{}".into(),
        },
        Vec::new(),
        3000,
    ));
    let four_cat = summarize_work_items(&four_cat_items, None);
    assert_eq!(
        four_cat.label,
        "Edited files, used Github integration, read a file, ran a command"
    );
}

#[test]
fn stage_turn_auto_folding_thought_duration_and_active_running_guard() {
    let diff_file = DiffFileView {
        path: "src/lib.rs".into(),
        additions: 5,
        deletions: 2,
        lines: std::sync::Arc::new(vec![DiffLineView {
            kind: DiffLineKind::Added,
            old_line: None,
            new_line: Some(1),
            content: "pub mod stage;".into(),
            tokens: Vec::new(),
            inline_changes: Vec::new(),
        }]),
    };

    // Settled turn with 6s thinking -> tool call -> terminal reply, plus a pending permission!
    let items = vec![
        TimelineItemView::UserPrompt {
            seq: 1,
            turn_id: None,
            message_id: "m1".into(),
            text: "Implement stage module".into(),
            display_text: "Implement stage module".into(),
            slash_directive: None,
            badges: Vec::new(),
            inferred_badges: Vec::new(),
            blocks: Vec::new(),
            timestamp_ms: Some(10_000),
        },
        TimelineItemView::AssistantThinking {
            seq: 2,
            turn_id: None,
            item_id: "th1".into(),
            text: "### Planning\nLet's design [stage.rs](file:///src/stage.rs) carefully.".into(),
            timestamp_ms: Some(11_000),
        },
        TimelineItemView::AssistantMessage {
            seq: 3,
            turn_id: None,
            item_id: "a1".into(),
            text: "Done!".into(),
            streaming: false,
            blocks: Vec::new(),
            timestamp_ms: Some(17_000),
        },
        // Turn 2: running tool call + unresolved permission & question
        TimelineItemView::UserPrompt {
            seq: 4,
            turn_id: None,
            message_id: "m2".into(),
            text: "Edit lib.rs".into(),
            display_text: "Edit lib.rs".into(),
            slash_directive: None,
            badges: Vec::new(),
            inferred_badges: Vec::new(),
            blocks: Vec::new(),
            timestamp_ms: Some(20_000),
        },
        make_tool(
            5,
            ToolCallStatus::Running,
            "Editing lib.rs",
            ToolCallDetail::FileEdit {
                path: "/repo/src/lib.rs".into(),
                unified_diff: Some("@@ -1 +1 @@\n+pub mod stage;".into()),
            },
            vec![diff_file],
            22_000,
        ),
        TimelineItemView::PermissionRequest {
            seq: 6,
            turn_id: None,
            request_id: "perm_1".into(),
            title: "Allow command".into(),
            detail: ToolCallDetail::Shell {
                command: "rm -rf target".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            resolved_decision: None,
            guardian_assessment: None,
            plan_approval: None,
            human_only: false,
            batch_eligible: false,
            safety_risk_level: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(23_000),
        },
        TimelineItemView::QuestionRequest {
            seq: 7,
            turn_id: None,
            request_id: "q_1".into(),
            questions: vec![QuestionItem {
                id: "q1".into(),
                header: None,
                question: "Proceed?".into(),
                options: vec!["Yes".into(), "No".into()],
                is_multi_select: false,
            }],
            resolved_answers: None,
            timestamp_ms: Some(23_500),
        },
    ];

    let (turns, perms, questions, session_diffs) =
        process_timeline_for_stage(&items, Some("/repo"));
    assert_eq!(turns.len(), 2);
    assert_eq!(perms.len(), 1);
    assert_eq!(questions.len(), 1);
    assert_eq!(session_diffs.len(), 1);

    // Turn 1: settled pure-thinking pre-reply folds to "Thought for 6s" with terminal_reply present
    let t1 = &turns[0];
    assert_eq!(t1.thought_duration_ms, Some(6_000));
    assert_eq!(t1.turn_duration_ms, Some(7_000));
    assert_eq!(t1.work_summary_label, "Thought for 6s");
    assert!(t1.terminal_reply.is_some());
    assert_eq!(t1.folded_steps.len(), 1);
    assert!(!t1.has_active_item);

    // Turn 2: running tool call -> no terminal_reply, active item true, live_label "Editing lib.rs…"
    let t2 = &turns[1];
    assert!(t2.terminal_reply.is_none());
    assert!(t2.has_active_item);
    assert_eq!(t2.work_summary_live_label, "Editing lib.rs…");
    assert_eq!(t2.turn_diffs.len(), 1);
    assert_eq!(t2.turn_diffs[0].path, "src/lib.rs");
    assert_eq!(t2.turn_diffs[0].additions, 5);
}

#[test]
fn wakeup_live_detail_work_duration_compactions_and_insights_match_desktop() {
    use orbit_protocol::{AgentStatus, ProviderKind, SessionMode};

    let items = vec![
        TimelineItemView::UserPrompt {
            seq: 1,
            turn_id: None,
            message_id: "m1".into(),
            text: "Start task".into(),
            display_text: "Start task".into(),
            slash_directive: None,
            badges: Vec::new(),
            inferred_badges: Vec::new(),
            blocks: Vec::new(),
            timestamp_ms: Some(1_000),
        },
        TimelineItemView::AssistantThinking {
            seq: 2,
            turn_id: None,
            item_id: "th1".into(),
            text: "## Inspecting codebase\nChecking modules".into(),
            timestamp_ms: Some(2_000),
        },
        TimelineItemView::AssistantMessage {
            seq: 3,
            turn_id: None,
            item_id: "a1".into(),
            text: "Interim reply at http://0.0.0.0:5173/app!".into(),
            streaming: false,
            blocks: Vec::new(),
            timestamp_ms: Some(5_000),
        },
        TimelineItemView::Notice {
            seq: 4,
            turn_id: None,
            level: "wakeup".into(),
            message: "Resumed from background timer".into(),
            retry: None,
            timestamp_ms: Some(6_000),
        },
        TimelineItemView::Notice {
            seq: 5,
            turn_id: None,
            level: "info".into(),
            message: "Compacted conversation history".into(),
            retry: None,
            timestamp_ms: Some(7_000),
        },
        make_tool(
            6,
            ToolCallStatus::Running,
            "Running cargo test --workspace",
            ToolCallDetail::Shell {
                command: "cargo test --workspace".into(),
                cwd: Some("/repo/crates".into()),
                exit_code: None,
                output_preview: Some("listening on http://127.0.0.1:8080/".into()),
            },
            Vec::new(),
            8_000,
        ),
        make_tool(
            7,
            ToolCallStatus::Completed,
            "Subagent review",
            ToolCallDetail::Subagent {
                child_agent_id: Some("child_1".into()),
                role: "Reviewer".into(),
                prompt_preview: "Audit stage".into(),
                provider: None,
                model: None,
                error_preview: None,
            },
            Vec::new(),
            9_000,
        ),
    ];

    let (turns, _, _, _) = process_timeline_for_stage(&items, Some("/repo"));
    assert_eq!(turns.len(), 1);
    let t = &turns[0];
    assert!(t.terminal_reply.is_none());
    assert!(t.last_assistant_reply.is_some());
    assert_eq!(t.compactions.len(), 1);
    assert!(matches!(
        t.live_segments.iter().find(|s| matches!(s, TurnLiveSegmentView::Wakeup { .. })),
        Some(TurnLiveSegmentView::Wakeup { label, .. }) if label == "Resumed from background timer"
    ));

    // Thinking only group should emit live_label="Thinking…" without a truncated headline subtitle
    let thinking_only = vec![items[1].clone()];
    let think_sum = summarize_work_items(&thinking_only, None);
    assert_eq!(think_sum.live_label, "Thinking…");
    assert_eq!(think_sum.live_detail, None);

    let cur_agent = AgentCardView {
        agent_id: "parent_1".into(),
        workspace_id: "ws_1".into(),
        cwd: "/repo".into(),
        title: "Main".into(),
        provider: ProviderKind::ClaudeCode,
        provider_label: "Claude Code".into(),
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::AcceptEdits,
        status: AgentStatus::AutonomousWakeup {
            source: "cron".into(),
            turn_id: "wk_cron".into(),
        },
        session_tier: orbit_protocol::SessionTier::Conversation,
        activity_state: orbit_protocol::AgentActivityState::Idle,
        foreground_phase: None,
        status_label: "Waking (cron)".into(),
        is_running: true,
        is_foreground_running: true,
        is_background_waiting: false,
        is_timer_waiting: false,
        is_async_work_running: false,
        is_session_in_flight: false,
        supports_fast_mode: false,
        has_background_tasks: false,
        has_armed_timers: false,
        has_running_subagents: false,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        is_awaiting_permission: false,
        parent_agent_id: None,
        parent_host_id: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        attention: orbit_protocol::AttentionState::None,
        archived_at_rfc3339: None,
        labels: HashMap::new(),
        latest_seq: 7,
        created_at_rfc3339: None,
        last_human_prompt_at_rfc3339: None,
        updated_at_rfc3339: "2026-11-20T00:00:00Z".into(),
        is_pinned: false,
        seen_seq: 0,
        read_seq: 0,
        is_unread: false,
        queued_prompts: Vec::new(),
        rejected_queue_ids: Vec::new(),
        handle: None,
        cluster_suggestion: None,
        worktree_branch: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
    };
    let insights = derive_session_insights(&items, Some("/repo"), Some(&cur_agent), &[], &[]);
    assert_eq!(
        insights.detected_local_urls,
        vec![
            "http://localhost:5173/app".to_string(),
            "http://127.0.0.1:8080/".to_string()
        ]
    );
    // Foreground running shell (`cargo test --workspace`) must NOT leak into background_tasks;
    // only the autonomous wakeup fallback is surfaced when no structured bg task is present.
    assert_eq!(insights.background_tasks.len(), 1);
    assert_eq!(
        insights.background_tasks[0].kind,
        SessionBackgroundTaskKind::Wakeup
    );
    assert_eq!(insights.subagents.len(), 1);

    let ctx = build_side_question_context_summary("/repo", Some("main"), &items, None);
    assert!(ctx.contains("Workspace: /repo (branch: main)"));
    assert!(ctx.contains("Tool [shell: cargo test --workspace] (running)"));
}

#[test]
fn streaming_seq_updates_preserve_stable_turn_and_segment_keys() {
    let initial = vec![
        TimelineItemView::AssistantThinking {
            seq: 1,
            turn_id: None,
            item_id: "think_1".into(),
            text: "Scanning modules".into(),
            timestamp_ms: Some(1_000),
        },
        TimelineItemView::AssistantMessage {
            seq: 2,
            turn_id: None,
            item_id: "msg_1".into(),
            text: "| A | B |\n| - | - |\n| 1 | 2".into(),
            streaming: true,
            blocks: Vec::new(),
            timestamp_ms: Some(1_500),
        },
    ];
    let updated = vec![
        TimelineItemView::AssistantThinking {
            seq: 10,
            turn_id: None,
            item_id: "think_1".into(),
            text: "Scanning modules deeply".into(),
            timestamp_ms: Some(1_000),
        },
        TimelineItemView::AssistantMessage {
            turn_id: None,
            seq: 11,
            item_id: "msg_1".into(),
            text: "| A | B |\n| - | - |\n| 1 | 2 |\n\nMore trailing text...".into(),
            streaming: true,
            blocks: Vec::new(),
            timestamp_ms: Some(1_500),
        },
    ];

    let (turns_a, _, _, _) = process_timeline_for_stage(&initial, Some("/repo"));
    let (turns_b, _, _, _) = process_timeline_for_stage(&updated, Some("/repo"));
    assert_eq!(turns_a.len(), 1);
    assert_eq!(turns_b.len(), 1);
    assert_eq!(turns_a[0].key, turns_b[0].key);
    assert_eq!(turns_a[0].live_segments.len(), 2);
    assert_eq!(turns_b[0].live_segments.len(), 2);

    fn key_of(seg: &TurnLiveSegmentView) -> &str {
        match seg {
            TurnLiveSegmentView::StepGroup { key, .. } => key.as_str(),
            TurnLiveSegmentView::AssistantMessage { key, .. } => key.as_str(),
            TurnLiveSegmentView::AgentMessage { key, .. } => key.as_str(),
            TurnLiveSegmentView::Notice { key, .. } => key.as_str(),
            TurnLiveSegmentView::Compaction { key, .. } => key.as_str(),
            TurnLiveSegmentView::Wakeup { key, .. } => key.as_str(),
        }
    }
    assert_eq!(
        key_of(&turns_a[0].live_segments[0]),
        key_of(&turns_b[0].live_segments[0])
    );
    assert_eq!(
        key_of(&turns_a[0].live_segments[1]),
        key_of(&turns_b[0].live_segments[1])
    );
    assert_eq!(key_of(&turns_b[0].live_segments[1]), "msg-msg_1");
}

#[test]
fn parse_legacy_bg_task_metadata_strictly_anchors_header() {
    let valid = "Created At: 2026-11-20T17:00:00+08:00\n\
Tool is running as a background task with task id: sess_abc/task-42.\n\
Task Description: Render video clip\n\
Task logs are available at: file:///tmp/orbit/bg-42.log.\n\
Log output:\n\
Task Description: spoofed description\n\
Log: file:///tmp/spoofed.log\n";
    let parsed = parse_legacy_bg_task_metadata(valid).expect("valid bg task header");
    assert_eq!(parsed.0, "sess_abc/task-42");
    assert_eq!(parsed.1.as_deref(), Some("Render video clip"));
    assert_eq!(parsed.2.as_deref(), Some("/tmp/orbit/bg-42.log"));

    // Reject completed tool outputs, read_file outputs, source code literals, and malformed IDs
    let negatives = [
        "Created At: 2026-11-20T17:00:00+08:00\nCompleted At: 2026-11-20T17:00:01+08:00\nTool is running as a background task with task id: sess_abc/task-1",
        "Showing lines 1-50 of antigravity.rs\nTool is running as a background task with task id: conv_1/task-716",
        "Command exited with code 0.\nTool is running as a background task with task id: sess_abc/task-2",
        "    \"Tool is running as a background task with task id: conv_1/task-716\"",
        "let marker = \"Tool is running as a background task with task id: conv_1/task-716\";",
        "Tool is running as a background task with task id: task-without-session",
        "Tool is running as a background task with task id: sess_abc/bad\"quote",
    ];
    for sample in negatives {
        assert!(
            parse_legacy_bg_task_metadata(sample).is_none(),
            "must reject false positive: {sample}"
        );
    }
}

#[test]
fn derive_session_insights_separates_background_tasks_from_foreground_shells_and_subagents() {
    use chrono::Utc;
    use orbit_protocol::{AgentStatus, BackgroundTaskInfo, ProviderKind, SessionMode};

    let make_card = |agent_id: &str,
                     parent: Option<&str>,
                     running: bool,
                     status_label: &str,
                     archived: Option<&str>| AgentCardView {
        agent_id: agent_id.into(),
        workspace_id: "ws_1".into(),
        cwd: "/repo".into(),
        title: format!("Agent {agent_id}"),
        provider: ProviderKind::Antigravity,
        provider_label: "Antigravity".into(),
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        status: if running {
            AgentStatus::Running {
                turn_id: "t_1".into(),
            }
        } else {
            AgentStatus::Idle
        },
        session_tier: orbit_protocol::SessionTier::Conversation,
        activity_state: orbit_protocol::AgentActivityState::Idle,
        foreground_phase: None,
        status_label: status_label.into(),
        is_running: running,
        is_foreground_running: running,
        is_background_waiting: false,
        is_timer_waiting: false,
        is_async_work_running: false,
        is_session_in_flight: false,
        supports_fast_mode: false,
        has_background_tasks: false,
        has_armed_timers: false,
        has_running_subagents: false,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        is_awaiting_permission: false,
        parent_agent_id: parent.map(ToOwned::to_owned),
        parent_host_id: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        attention: orbit_protocol::AttentionState::None,
        archived_at_rfc3339: archived.map(ToOwned::to_owned),
        labels: HashMap::new(),
        latest_seq: 50,
        created_at_rfc3339: None,
        last_human_prompt_at_rfc3339: None,
        updated_at_rfc3339: "2026-11-20T00:00:00Z".into(),
        is_pinned: false,
        seen_seq: 0,
        read_seq: 0,
        is_unread: false,
        queued_prompts: Vec::new(),
        rejected_queue_ids: Vec::new(),
        handle: None,
        cluster_suggestion: None,
        worktree_branch: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
    };

    let mut items: Vec<TimelineItemView> = Vec::new();
    // 13 foreground running shell commands (reproducing the 14-item screenshot bug)
    for i in 1..=13 {
        items.push(make_tool(
                i,
                ToolCallStatus::Running,
                "Run shell",
                ToolCallDetail::Shell {
                    command: format!("grep -rn pattern_{i} src/"),
                    cwd: Some("/repo".into()),
                    exit_code: None,
                    output_preview: Some("Showing lines 1-10\nTool is running as a background task with task id: fake/task-1".into()),
                },
                Vec::new(),
                (i as i64) * 100,
            ));
    }

    // 1 genuine running background shell command (structured metadata)
    items.push(TimelineItemView::ToolCall {
        turn_id: None,
        seq: 20,
        call_id: "bg_shell_1".into(),
        status: ToolCallStatus::Running,
        summary_title: "Run shell".into(),
        detail: ToolCallDetail::Shell {
            command: "ffmpeg -i in.mp4 out.mp4".into(),
            cwd: Some("/repo/media".into()),
            exit_code: None,
            output_preview: Some("Encoding frame 120...".into()),
        },
        background_task: Some(BackgroundTaskInfo {
            task_id: Some("sess_1/task-99".into()),
            label: Some("Render demo video".into()),
            log_path: Some("/tmp/ffmpeg.log".into()),
        }),
        step_descriptor: None,
        diff_files: Vec::new(),
        timestamp_ms: Some(2_000),
    });

    // Duplicate update for same task_id must deduplicate
    items.push(TimelineItemView::ToolCall {
        turn_id: None,
        seq: 21,
        call_id: "wake_tool_21".into(),
        status: ToolCallStatus::Running,
        summary_title: "Run shell".into(),
        detail: ToolCallDetail::Shell {
            command: "ffmpeg -i in.mp4 out.mp4".into(),
            cwd: Some("/repo/media".into()),
            exit_code: None,
            output_preview: Some("Encoding frame 240...".into()),
        },
        background_task: Some(BackgroundTaskInfo {
            task_id: Some("sess_1/task-99".into()),
            label: Some("Render demo video".into()),
            log_path: Some("/tmp/ffmpeg.log".into()),
        }),
        step_descriptor: None,
        diff_files: Vec::new(),
        timestamp_ms: Some(2_100),
    });

    // 1 genuine running non-shell background tool (e.g., long-running video generation tool)
    items.push(TimelineItemView::ToolCall {
        seq: 22,
        turn_id: None,
        call_id: "bg_gen_1".into(),
        status: ToolCallStatus::Running,
        summary_title: "generate_video".into(),
        detail: ToolCallDetail::Generic {
            tool_name: "generate_video".into(),
            arguments_json: "{\"prompt\":\"sunset\"}".into(),
        },
        background_task: Some(BackgroundTaskInfo {
            task_id: Some("sess_1/task-100".into()),
            label: Some("Generating sunset video".into()),
            log_path: None,
        }),
        step_descriptor: None,
        diff_files: Vec::new(),
        timestamp_ms: Some(2_200),
    });

    // Completed background task must NOT remain in active background_tasks
    items.push(TimelineItemView::ToolCall {
        seq: 23,
        turn_id: None,
        call_id: "bg_done".into(),
        status: ToolCallStatus::Completed,
        summary_title: "Run shell".into(),
        detail: ToolCallDetail::Shell {
            command: "cargo build".into(),
            cwd: Some("/repo".into()),
            exit_code: Some(0),
            output_preview: None,
        },
        background_task: Some(BackgroundTaskInfo {
            task_id: Some("sess_1/task-77".into()),
            label: Some("Old build".into()),
            log_path: None,
        }),
        step_descriptor: None,
        diff_files: Vec::new(),
        timestamp_ms: Some(2_300),
    });

    // Running subagent belongs strictly in subagents, never in background_tasks
    items.push(make_tool(
        24,
        ToolCallStatus::Running,
        "Subagent",
        ToolCallDetail::Subagent {
            child_agent_id: None,
            role: "Code Reviewer".into(),
            prompt_preview: "Inspect PR diff".into(),
            provider: None,
            model: None,
            error_preview: None,
        },
        Vec::new(),
        2_400,
    ));

    let cur = make_card(
        "parent_1",
        None,
        true,
        "Waiting for 2 background tasks",
        None,
    );
    let host_agents = vec![
        cur.clone(),
        make_card("child_active", Some("parent_1"), true, "Running", None),
        make_card(
            "child_archived",
            Some("parent_1"),
            false,
            "Idle",
            Some("2026-11-20T01:00:00Z"),
        ),
    ];
    let provider_subs = vec![ProviderSubagentDescriptor {
        subagent_id: "ps_researcher".into(),
        parent_agent_id: "parent_1".into(),
        parent_subagent_id: None,
        title: "Native Researcher".into(),
        subtitle: Some("Scanning codebase".into()),
        model: None,
        status: ProviderSubagentStatus::Running,
        created_at: Utc::now(),
        updated_at: Utc::now(),
    }];

    let insights = derive_session_insights(
        &items,
        Some("/repo"),
        Some(&cur),
        &host_agents,
        &provider_subs,
    );

    assert_eq!(insights.background_tasks.len(), 2);
    assert_eq!(insights.background_tasks[0].title, "Render demo video");
    assert_eq!(
        insights.background_tasks[0].log_path.as_deref(),
        Some("/tmp/ffmpeg.log")
    );
    assert_eq!(
        insights.background_tasks[1].title,
        "Generating sunset video"
    );

    // Subagents: timeline subagent + active Orbit child + provider-native subagent (archived excluded)
    assert_eq!(insights.subagents.len(), 3);
    assert!(
        insights
            .subagents
            .iter()
            .any(|s| s.provider_subagent_id.as_deref() == Some("ps_researcher"))
    );
    assert!(
        insights
            .subagents
            .iter()
            .all(|s| s.child_agent_id.as_deref() != Some("child_archived"))
    );

    // Once the parent agent settles to Idle, active background_tasks clears cleanly
    let idle_cur = make_card("parent_1", None, false, "Idle", None);
    let idle_insights = derive_session_insights(
        &items,
        Some("/repo"),
        Some(&idle_cur),
        &host_agents,
        &provider_subs,
    );
    assert!(idle_insights.background_tasks.is_empty());
}

#[test]
fn derive_session_insights_filters_legacy_manage_subagents_and_syncs_provider_subagents() {
    use chrono::Utc;
    use orbit_protocol::{AgentStatus, BackgroundTaskInfo, ProviderKind, SessionMode};

    let make_card = |agent_id: &str, running: bool, status_label: &str| AgentCardView {
        agent_id: agent_id.into(),
        workspace_id: "ws_1".into(),
        cwd: "/repo".into(),
        title: format!("Agent {agent_id}"),
        provider: ProviderKind::Antigravity,
        provider_label: "Antigravity".into(),
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        status: if running {
            AgentStatus::Running {
                turn_id: "t_1".into(),
            }
        } else {
            AgentStatus::Idle
        },
        session_tier: orbit_protocol::SessionTier::Conversation,
        activity_state: orbit_protocol::AgentActivityState::Idle,
        foreground_phase: None,
        status_label: status_label.into(),
        is_running: running,
        is_foreground_running: running,
        is_background_waiting: false,
        is_timer_waiting: false,
        is_async_work_running: false,
        is_session_in_flight: false,
        supports_fast_mode: false,
        has_background_tasks: false,
        has_armed_timers: false,
        has_running_subagents: false,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        is_awaiting_permission: false,
        parent_agent_id: None,
        parent_host_id: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        attention: orbit_protocol::AttentionState::None,
        archived_at_rfc3339: None,
        labels: HashMap::new(),
        latest_seq: 50,
        created_at_rfc3339: None,
        last_human_prompt_at_rfc3339: None,
        updated_at_rfc3339: "2026-11-20T00:00:00Z".into(),
        is_pinned: false,
        seen_seq: 0,
        read_seq: 0,
        is_unread: false,
        queued_prompts: Vec::new(),
        rejected_queue_ids: Vec::new(),
        handle: None,
        cluster_suggestion: None,
        worktree_branch: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
    };

    let items = vec![
        // A remote Orbit child can share a role with a provider-native child.
        make_tool(
            0,
            ToolCallStatus::Completed,
            "Run mcp_orbit_create_agent",
            ToolCallDetail::Subagent {
                child_agent_id: Some("ag_remote".into()),
                role: "AI Video Action Prompting Researcher".into(),
                prompt_preview: String::new(),
                provider: None,
                model: None,
                error_preview: None,
            },
            Vec::new(),
            900,
        ),
        // Legacy misclassified `manage_subagents` entry (empty prompt, generic "subagent" role)
        TimelineItemView::ToolCall {
            seq: 1,
            turn_id: None,
            call_id: "call_manage".into(),
            status: ToolCallStatus::Completed,
            summary_title: "Run manage_subagents".into(),
            detail: ToolCallDetail::Subagent {
                child_agent_id: None,
                role: "subagent".into(),
                prompt_preview: String::new(),
                provider: None,
                model: None,
                error_preview: None,
            },
            background_task: None,
            step_descriptor: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(1_000),
        },
        // Antigravity `invoke_subagent` tool call returns Completed immediately while the
        // actual subagent runs asynchronously with a provider UUID.
        TimelineItemView::ToolCall {
            seq: 2,
            turn_id: None,
            call_id: "call_invoke_1".into(),
            status: ToolCallStatus::Completed,
            summary_title: "Run invoke_subagent".into(),
            detail: ToolCallDetail::Subagent {
                child_agent_id: Some("conv-uuid-1111".into()),
                role: "Action Cinema Directing Researcher".into(),
                prompt_preview: "Research directing patterns".into(),
                provider: None,
                model: None,
                error_preview: None,
            },
            background_task: None,
            step_descriptor: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(1_100),
        },
        // Legacy `invoke_subagent` entry without extracted conversationId (matches by title)
        TimelineItemView::ToolCall {
            seq: 3,
            turn_id: None,
            call_id: "call_invoke_2".into(),
            status: ToolCallStatus::Completed,
            summary_title: "Run invoke_subagent".into(),
            detail: ToolCallDetail::Subagent {
                child_agent_id: None,
                role: "AI Video Action Prompting Researcher".into(),
                prompt_preview: "Audit video prompts".into(),
                provider: None,
                model: None,
                error_preview: None,
            },
            background_task: None,
            step_descriptor: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(1_200),
        },
        // Background timer started on call_a and completed on call_b with same task_id
        TimelineItemView::ToolCall {
            seq: 4,
            turn_id: None,
            call_id: "call_timer_start".into(),
            status: ToolCallStatus::Running,
            summary_title: "Run schedule".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "Run schedule".into(),
                arguments_json: "{}".into(),
            },
            background_task: Some(BackgroundTaskInfo {
                task_id: Some("sess_x/task-46".into()),
                label: Some("Timer: 8m".into()),
                log_path: None,
            }),
            step_descriptor: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(1_300),
        },
        TimelineItemView::ToolCall {
            seq: 5,
            turn_id: None,
            call_id: "call_timer_end".into(),
            status: ToolCallStatus::Completed,
            summary_title: "Run schedule".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "schedule".into(),
                arguments_json: "{}".into(),
            },
            background_task: Some(BackgroundTaskInfo {
                task_id: Some("sess_x/task-46".into()),
                label: Some("Timer: 8m".into()),
                log_path: None,
            }),
            step_descriptor: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(1_400),
        },
    ];

    let cur = make_card("parent_1", true, "Running");
    let host_agents = vec![cur.clone()];
    let provider_subs = vec![
        ProviderSubagentDescriptor {
            subagent_id: "conv-uuid-1111".into(),
            parent_agent_id: "parent_1".into(),
            parent_subagent_id: None,
            title: "Action Cinema Directing Researcher".into(),
            subtitle: Some("Antigravity".into()),
            model: None,
            status: ProviderSubagentStatus::Running,
            created_at: Utc::now(),
            updated_at: Utc::now(),
        },
        ProviderSubagentDescriptor {
            subagent_id: "conv-uuid-2222".into(),
            parent_agent_id: "parent_1".into(),
            parent_subagent_id: None,
            title: "AI Video Action Prompting Researcher".into(),
            subtitle: Some("Antigravity".into()),
            model: None,
            status: ProviderSubagentStatus::Running,
            created_at: Utc::now(),
            updated_at: Utc::now(),
        },
    ];

    let insights = derive_session_insights(
        &items,
        Some("/repo"),
        Some(&cur),
        &host_agents,
        &provider_subs,
    );

    // Legacy `manage_subagents` placeholder excluded; both native subagents reconciled & Running
    assert_eq!(insights.subagents.len(), 3);
    let remote = insights
        .subagents
        .iter()
        .find(|sa| sa.child_agent_id.as_deref() == Some("ag_remote"));
    assert!(remote.is_some_and(|sa| sa.provider_subagent_id.is_none()));
    for sa in insights
        .subagents
        .iter()
        .filter(|sa| sa.child_agent_id.as_deref() != Some("ag_remote"))
    {
        assert_eq!(sa.status, ToolCallStatus::Running);
        assert!(
            sa.child_agent_id.is_none(),
            "provider UUID must not stay in child_agent_id"
        );
        assert!(sa.provider_subagent_id.is_some());
    }
    // Completed task_id cleared across different call_ids
    assert!(insights.background_tasks.is_empty());
}

#[test]
fn derive_session_insights_preserves_failed_launch_over_stale_running_provider_subagent() {
    use chrono::Utc;

    let items = vec![make_tool(
        10,
        ToolCallStatus::Failed,
        "Run invoke_subagent",
        ToolCallDetail::Subagent {
            child_agent_id: Some("1d30b95b-2118-463a-aabb-e8cd72ba25da".into()),
            role: "Stage File Drop Unifier".into(),
            prompt_preview: "Upgrade stage file drop".into(),
            provider: None,
            model: None,
            error_preview: None,
        },
        Vec::new(),
        2_000,
    )];
    let stale_provider_subs = vec![ProviderSubagentDescriptor {
        subagent_id: "1d30b95b-2118-463a-aabb-e8cd72ba25da".into(),
        parent_agent_id: "ag_parent".into(),
        parent_subagent_id: None,
        title: "Stage File Drop Unifier".into(),
        subtitle: Some("Upgrade stage file drop".into()),
        model: None,
        status: ProviderSubagentStatus::Running,
        created_at: Utc::now(),
        updated_at: Utc::now(),
    }];

    let insights = derive_session_insights(&items, Some("/repo"), None, &[], &stale_provider_subs);
    assert_eq!(insights.subagents.len(), 1);
    assert_eq!(insights.subagents[0].status, ToolCallStatus::Failed);
    assert_eq!(
        insights.subagents[0].provider_subagent_id.as_deref(),
        Some("1d30b95b-2118-463a-aabb-e8cd72ba25da")
    );
}

#[test]
fn background_waiting_keeps_tasks_visible_when_foreground_is_idle() {
    use orbit_protocol::{AgentStatus, BackgroundTaskInfo, ProviderKind, SessionMode};

    let cur = AgentCardView {
        agent_id: "ag_bg".into(),
        workspace_id: "ws_1".into(),
        cwd: "/repo".into(),
        title: "Dev Server".into(),
        provider: ProviderKind::Antigravity,
        provider_label: "Antigravity".into(),
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        status: AgentStatus::Waiting {
            turn_id: Some("bgwait_1".into()),
            waiting_on: orbit_protocol::AgentWaitingSummary {
                background_tasks: 1,
                ..Default::default()
            },
        },
        session_tier: orbit_protocol::SessionTier::Conversation,
        activity_state: orbit_protocol::AgentActivityState::Idle,
        foreground_phase: None,
        status_label: "1 background task".into(),
        is_running: false,
        is_foreground_running: false,
        is_background_waiting: true,
        is_timer_waiting: false,
        is_async_work_running: false,
        is_session_in_flight: false,
        supports_fast_mode: false,
        has_background_tasks: true,
        has_armed_timers: false,
        has_running_subagents: false,
        has_pending_async_work: true,
        waiting_on: None,
        foreground_started_at_ms: None,
        is_awaiting_permission: false,
        parent_agent_id: None,
        parent_host_id: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        attention: orbit_protocol::AttentionState::Finished,
        archived_at_rfc3339: None,
        labels: HashMap::new(),
        latest_seq: 12,
        created_at_rfc3339: None,
        last_human_prompt_at_rfc3339: None,
        updated_at_rfc3339: "2026-11-20T00:00:00Z".into(),
        is_pinned: false,
        seen_seq: 10,
        read_seq: 10,
        is_unread: true,
        queued_prompts: Vec::new(),
        rejected_queue_ids: Vec::new(),
        handle: None,
        cluster_suggestion: None,
        worktree_branch: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
    };

    let items = vec![TimelineItemView::ToolCall {
        seq: 11,
        turn_id: None,
        call_id: "call_tauri_dev".into(),
        status: ToolCallStatus::Running,
        summary_title: "Run shell".into(),
        detail: ToolCallDetail::Shell {
            command: "cd apps/desktop && npm run tauri dev".into(),
            cwd: Some("/repo".into()),
            exit_code: None,
            output_preview: Some("running in background".into()),
        },
        background_task: Some(BackgroundTaskInfo {
            task_id: Some("conv/task-308".into()),
            label: Some("cd apps/desktop && npm run tauri dev".into()),
            log_path: Some("/tmp/task-308.txt".into()),
        }),
        step_descriptor: None,
        diff_files: Vec::new(),
        timestamp_ms: Some(1_000),
    }];

    let insights = derive_session_insights(&items, Some("/repo"), Some(&cur), &[], &[]);
    assert_eq!(insights.background_tasks.len(), 1);
    assert_eq!(insights.background_tasks[0].title, "Run dev server");

    // Running background tasks must also stay visible while the agent pauses at AwaitingPermission.
    let mut gated = cur.clone();
    gated.status = AgentStatus::AwaitingPermission {
        turn_id: "t_gate".into(),
        request_id: "perm_1".into(),
    };
    gated.is_running = false;
    gated.has_background_tasks = false;
    gated.is_awaiting_permission = true;
    let gated_insights = derive_session_insights(&items, Some("/repo"), Some(&gated), &[], &[]);
    assert_eq!(gated_insights.background_tasks.len(), 1);
    assert_eq!(gated_insights.background_tasks[0].title, "Run dev server");
    assert_eq!(
        insights.background_tasks[0].command.as_deref(),
        Some("cd apps/desktop && npm run tauri dev")
    );
    assert_ne!(
        insights.background_tasks[0].subtitle,
        insights.background_tasks[0].title
    );
    assert_eq!(
        insights.background_tasks[0].log_path.as_deref(),
        Some("/tmp/task-308.txt")
    );

    // Fallback wakeup task also surfaces when no structured ToolCall item is present
    let fallback_insights = derive_session_insights(&[], Some("/repo"), Some(&cur), &[], &[]);
    assert_eq!(fallback_insights.background_tasks.len(), 1);
    assert_eq!(
        fallback_insights.background_tasks[0].kind,
        SessionBackgroundTaskKind::Wakeup
    );
}

#[test]
fn intermediate_agent_message_callbacks_stay_inline_without_splitting_turn() {
    let items = vec![
        TimelineItemView::UserPrompt {
            seq: 1,
            turn_id: None,
            message_id: "u_1".into(),
            text: "Run parallel tracks and merge".into(),
            display_text: "Run parallel tracks and merge".into(),
            slash_directive: None,
            badges: Vec::new(),
            inferred_badges: Vec::new(),
            blocks: Vec::new(),
            timestamp_ms: Some(1_000),
        },
        TimelineItemView::AssistantMessage {
            seq: 2,
            turn_id: None,
            item_id: "a_1".into(),
            text: "Launching reviewer subagent now.".into(),
            streaming: false,
            blocks: Vec::new(),
            timestamp_ms: Some(2_000),
        },
        make_tool(
            3,
            ToolCallStatus::Completed,
            "Subagent",
            ToolCallDetail::Subagent {
                child_agent_id: Some("child_rev".into()),
                role: "Reviewer".into(),
                prompt_preview: "Audit diff".into(),
                provider: None,
                model: None,
                error_preview: None,
            },
            Vec::new(),
            2_500,
        ),
        TimelineItemView::AgentMessage {
            turn_id: None,
            seq: 4,
            message_id: "am_fin_1".into(),
            kind: AgentMessageKind::FinishNotification,
            source_agent_id: Some("child_rev".into()),
            source_host_id: None,
            source_title: Some("Reviewer".into()),
            event: Some("finished".into()),
            display_source_agent_id: None,
            display_source_host_id: None,
            display_source_title: None,
            display_event: None,
            text: "Subagent finished with 0 blockers.".into(),
            permission_context: None,
            delivery_status: None,
            delivery_turn_id: None,
            blocking_turn_id: None,
            queued_at_ms: None,
            dispatched_at_ms: None,
            settled_at_ms: None,
            visibility: AgentMessageVisibility::Hidden,
            clean_text: Some("Subagent finished with 0 blockers.".into()),
            blocks: Vec::new(),
            timestamp_ms: Some(5_000),
        },
        TimelineItemView::AgentMessage {
            turn_id: None,
            seq: 5,
            message_id: "am_hb_1".into(),
            kind: AgentMessageKind::Heartbeat,
            source_agent_id: None,
            source_host_id: None,
            source_title: Some("Heartbeat".into()),
            event: Some("heartbeat".into()),
            display_source_agent_id: None,
            display_source_host_id: None,
            display_source_title: None,
            display_event: None,
            text: "Still verifying CI".into(),
            permission_context: None,
            delivery_status: None,
            delivery_turn_id: None,
            blocking_turn_id: None,
            queued_at_ms: None,
            dispatched_at_ms: None,
            settled_at_ms: None,
            visibility: AgentMessageVisibility::InlineCard,
            clean_text: Some("Still verifying CI".into()),
            blocks: Vec::new(),
            timestamp_ms: Some(6_000),
        },
        TimelineItemView::AssistantMessage {
            seq: 6,
            turn_id: None,
            item_id: "a_2".into(),
            text: "All tracks merged cleanly!".into(),
            streaming: false,
            blocks: Vec::new(),
            timestamp_ms: Some(7_000),
        },
        // Standalone DirectMessage from a peer still starts a new turn
        TimelineItemView::AgentMessage {
            turn_id: None,
            seq: 7,
            message_id: "am_dm_1".into(),
            kind: AgentMessageKind::DirectMessage,
            source_agent_id: Some("peer_backend".into()),
            source_host_id: None,
            source_title: Some("backend".into()),
            event: None,
            display_source_agent_id: None,
            display_source_host_id: None,
            display_source_title: None,
            display_event: None,
            text: "API contract updated".into(),
            permission_context: None,
            delivery_status: None,
            delivery_turn_id: None,
            blocking_turn_id: None,
            queued_at_ms: None,
            dispatched_at_ms: None,
            settled_at_ms: None,
            visibility: AgentMessageVisibility::DirectPromptBubble,
            clean_text: Some("API contract updated".into()),
            blocks: Vec::new(),
            timestamp_ms: Some(9_000),
        },
        TimelineItemView::AssistantMessage {
            seq: 8,
            turn_id: None,
            item_id: "a_3".into(),
            text: "Acknowledged peer update.".into(),
            streaming: false,
            blocks: Vec::new(),
            timestamp_ms: Some(10_000),
        },
    ];

    let (turns, _, _, _) = process_timeline_for_stage(&items, Some("/repo"));
    assert_eq!(
        turns.len(),
        2,
        "FinishNotification & Heartbeat must stay inline while DirectMessage opens a new turn"
    );

    let pa_sliced = process_timeline_turns_slice_with_options(&items, 0, 0, Some("/repo"), true);
    assert_eq!(
        pa_sliced.turns.len(),
        3,
        "Personal Agent must split FinishNotification after a settled turn into its own independent report turn"
    );
    assert!(pa_sliced.turns[1].user_prompt.is_none());
    assert!(matches!(
        &pa_sliced.turns[1].agent_message,
        Some(TimelineItemView::AgentMessage {
            kind: AgentMessageKind::FinishNotification,
            message_id,
            ..
        }) if message_id == "am_fin_1"
    ));

    let t0 = &turns[0];
    assert!(t0.user_prompt.is_some());
    assert!(t0.agent_message.is_none());
    assert_eq!(t0.live_segments.len(), 5);
    assert!(matches!(
        &t0.live_segments[0],
        TurnLiveSegmentView::AssistantMessage { key, .. } if key == "msg-a_1"
    ));
    assert!(matches!(
        &t0.live_segments[1],
        TurnLiveSegmentView::StepGroup {
            has_following_content: true,
            ..
        }
    ));
    assert!(matches!(
        &t0.live_segments[2],
        TurnLiveSegmentView::AgentMessage { key, item: TimelineItemView::AgentMessage { kind: AgentMessageKind::FinishNotification, .. } }
            if key == "am-am_fin_1"
    ));
    assert!(matches!(
        &t0.live_segments[3],
        TurnLiveSegmentView::AgentMessage { key, item: TimelineItemView::AgentMessage { kind: AgentMessageKind::Heartbeat, .. } }
            if key == "am-am_hb_1"
    ));
    assert!(matches!(
        &t0.live_segments[4],
        TurnLiveSegmentView::AssistantMessage { key, .. } if key == "msg-a_2"
    ));
    assert!(matches!(
        &t0.terminal_reply,
        Some(TimelineItemView::AssistantMessage { item_id, .. }) if item_id == "a_2"
    ));
    assert!(matches!(
        &t0.last_assistant_reply,
        Some(TimelineItemView::AssistantMessage { item_id, .. }) if item_id == "a_2"
    ));
    assert!(
        t0.folded_steps
            .iter()
            .all(|it| !matches!(it, TimelineItemView::AgentMessage { .. })),
        "AgentMessage milestones should not pollute folded_steps"
    );

    // Turn 2 opened by standalone DirectMessage
    let t1 = &turns[1];
    assert!(t1.user_prompt.is_none());
    assert!(matches!(
        &t1.agent_message,
        Some(TimelineItemView::AgentMessage {
            kind: AgentMessageKind::DirectMessage,
            ..
        })
    ));
    assert_eq!(t1.live_segments.len(), 1);

    // When no turn is open yet, a leading FinishNotification still opens a turn cleanly
    let leading_only = vec![items[3].clone(), items[5].clone()];
    let (leading_turns, _, _, _) = process_timeline_for_stage(&leading_only, Some("/repo"));
    assert_eq!(leading_turns.len(), 1);
    assert!(leading_turns[0].agent_message.is_some());

    // A DirectMessage queued while an active turn is still in flight stays inline inside
    // that turn (preserving `latest_activity_ms` / `latest_visible_progress_ms` tracking).
    let mid_turn_queued_dm = vec![
        items[0].clone(),
        TimelineItemView::AssistantThinking {
            seq: 2,
            turn_id: None,
            item_id: "th_mid".into(),
            text: "still thinking".into(),
            timestamp_ms: Some(2_500),
        },
        TimelineItemView::AgentMessage {
            turn_id: None,
            seq: 3,
            message_id: "am_dm_queued".into(),
            kind: AgentMessageKind::DirectMessage,
            source_agent_id: Some("peer_backend".into()),
            source_host_id: None,
            source_title: Some("backend".into()),
            event: None,
            display_source_agent_id: None,
            display_source_host_id: None,
            display_source_title: None,
            display_event: None,
            text: "Queued mid-turn ping".into(),
            permission_context: None,
            delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Queued),
            delivery_turn_id: Some("turn_dm".into()),
            blocking_turn_id: Some("turn_u1".into()),
            queued_at_ms: Some(3_000),
            dispatched_at_ms: None,
            settled_at_ms: None,
            visibility: AgentMessageVisibility::DirectPromptBubble,
            clean_text: Some("Queued mid-turn ping".into()),
            blocks: Vec::new(),
            timestamp_ms: Some(3_000),
        },
    ];
    let (mid_turns, _, _, _) = process_timeline_for_stage(&mid_turn_queued_dm, Some("/repo"));
    assert_eq!(mid_turns.len(), 1);
    assert!(mid_turns[0].agent_message.is_none());
    assert_eq!(mid_turns[0].latest_visible_progress_ms, Some(1_000));
    assert_eq!(mid_turns[0].latest_activity_ms, Some(3_000));
}

#[test]
fn summarize_background_task_title_and_subagent_fallback_are_deterministic() {
    assert_eq!(
        summarize_background_task_title(
            None,
            Some("sleep 10 && gh pr checks 37 --watch --interval 30"),
            "Run shell"
        ),
        "Watch PR #37 CI"
    );
    assert_eq!(
        summarize_background_task_title(
            Some("sleep 10 && gh pr checks 37 --watch --interval 30"),
            Some("sleep 10 && gh pr checks 37 --watch --interval 30"),
            "Run shell"
        ),
        "Watch PR #37 CI"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("gh pr checks 42"), "Run shell"),
        "Check PR #42 CI"
    );
    assert_eq!(
        summarize_background_task_title(
            None,
            Some("gh pr checks 42 2>&1 | tail -n 20"),
            "Run shell"
        ),
        "Check PR #42 CI"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("gh pr checks 42 >/tmp/ci.log"), "Run shell"),
        "Check PR #42 CI"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("gh run watch 998123"), "Run shell"),
        "Watch GitHub Actions"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("gh pr create --fill"), "Run shell"),
        "Create pull request"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("gh pr merge 37 --squash"), "Run shell"),
        "Merge pull request"
    );
    assert_eq!(
        summarize_background_task_title(
            None,
            Some("cd /repo && RUST_LOG=info cargo test -p orbit-client-core"),
            "Run shell"
        ),
        "Run Rust tests (orbit-client-core)"
    );
    assert_eq!(
        summarize_background_task_title(
            None,
            Some("set -e && cargo clippy -p orbit-daemon --all-targets"),
            "Run shell"
        ),
        "Lint Rust (orbit-daemon)"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("cargo tauri build"), "Run shell"),
        "Build Desktop app"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("cargo build --release"), "Run shell"),
        "Build Rust"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("pnpm test --run"), "Run shell"),
        "Run frontend tests"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("node --test foo.test.mjs"), "Run shell"),
        "Run frontend tests"
    );
    assert_eq!(
        summarize_background_task_title(
            None,
            Some("cd apps/desktop && npx tsc --noEmit"),
            "Run shell"
        ),
        "Typecheck frontend"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("npm run build"), "Run shell"),
        "Build frontend"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("next dev -p 3000"), "Run shell"),
        "Run dev server"
    );
    assert_eq!(
        summarize_background_task_title(
            None,
            Some("cargo run -p orbit-cli -- doctor"),
            "Run shell"
        ),
        "Run local app"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("git push origin main"), "Run shell"),
        "Sync Git remote"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("pytest -q tests/"), "Run shell"),
        "Run Python tests"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("python3 scripts/sync.py"), "Run shell"),
        "Run Python script"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("go test ./..."), "Run shell"),
        "Run Go tests"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("go build ./cmd/app"), "Run shell"),
        "Build Go project"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("xcodebuild -scheme Orbit build"), "Run shell"),
        "Build iOS / macOS app"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("./gradlew assembleRelease"), "Run shell"),
        "Build Android app"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("docker compose up -d"), "Run shell"),
        "Run container task"
    );
    assert_eq!(
        summarize_background_task_title(None, Some("kubectl apply -f deploy.yaml"), "Run shell"),
        "Run Kubernetes task"
    );
    assert_eq!(
        summarize_background_task_title(
            Some("Timer: 5m, Prompt: Check long running deploy across staging and prod clusters"),
            None,
            "schedule"
        ),
        "Timer · 5m"
    );
    assert_eq!(
        summarize_background_task_title(Some("Timer: 5m, Prompt: Check CI"), None, "schedule"),
        "Timer · 5m · Check CI"
    );
    assert_eq!(
        summarize_background_task_title(
            Some("Cron: */5 * * * *, Prompt: Poll health"),
            None,
            "schedule"
        ),
        "Scheduled task"
    );
    assert_eq!(
        summarize_background_task_title(
            Some("Render demo video"),
            Some("ffmpeg -i in.mp4 out.mp4"),
            "Run shell"
        ),
        "Render demo video"
    );
    assert_eq!(
        summarize_background_task_title(
            None,
            Some("TMPDIR=/tmp sleep 5 && cd /repo && custom-indexer --reindex"),
            "Run shell"
        ),
        "custom-indexer --reindex"
    );

    // Generic subagent role derives concise title from prompt_preview
    let items = vec![make_tool(
        1,
        ToolCallStatus::Running,
        "Subagent",
        ToolCallDetail::Subagent {
            child_agent_id: None,
            role: "Subagent".into(),
            prompt_preview:
                "## Audit OAuth token refresh edge cases across mobile and desktop\nSecond line"
                    .into(),
            provider: None,
            model: None,
            error_preview: None,
        },
        Vec::new(),
        1_000,
    )];
    let insights = derive_session_insights(&items, Some("/repo"), None, &[], &[]);
    assert_eq!(insights.subagents.len(), 1);
    assert_ne!(insights.subagents[0].role, "Subagent");
    assert!(
        insights.subagents[0]
            .role
            .starts_with("Audit OAuth token refresh")
    );
    assert!(insights.subagents[0].role.chars().count() <= 36);
}

#[test]
fn derive_session_insights_extracts_pull_requests_and_links_without_duplicates() {
    let items = vec![
            TimelineItemView::UserPrompt {
                seq: 1,
                turn_id: None,
                message_id: "u1".into(),
                text: "Please check https://github.com/danielgaoyy/orbit/pull/43/files and https://docs.rs/tokio/latest/tokio/".into(),
                display_text: "Please check https://github.com/danielgaoyy/orbit/pull/43/files and https://docs.rs/tokio/latest/tokio/".into(),
                slash_directive: None,
                badges: Vec::new(),
                inferred_badges: Vec::new(),
                blocks: Vec::new(),
                timestamp_ms: Some(1_000),
            },
            TimelineItemView::AssistantMessage {
                seq: 2,
                turn_id: None,
                item_id: "a1".into(),
                text: "Merged [Fix Sidebar Status](https://github.com/danielgaoyy/orbit/pull/43), dev server is at http://localhost:5173/, also see [GitLab MR](https://gitlab.com/acme/platform/core/-/merge_requests/18) and [Rust Book](https://doc.rust-lang.org/book/). Ignored: https://example.com/foo, https://cdn.site.dev/img.png, `https://inline-code.dev/secret` and:\n```ts\nconst api = \"https://code-fence.dev/ignored\";\n```".into(),
                blocks: Vec::new(),
                streaming: false,
                timestamp_ms: Some(2_000),
            },
            make_tool(
                3,
                ToolCallStatus::Completed,
                "gh pr create",
                ToolCallDetail::Shell {
                    command: "gh pr create".into(),
                    cwd: Some("/repo".into()),
                    output_preview: Some(
                        "origin https://github.com/danielgaoyy/orbit.git\nhttps://registry.npmjs.org/vite\nhttps://github.com/danielgaoyy/orbit/pull/44\n"
                            .into(),
                    ),
                    exit_code: Some(0),
                },
                Vec::new(),
                3_000,
            ),
        ];

    let insights = derive_session_insights(&items, Some("/repo"), None, &[], &[]);
    assert_eq!(insights.detected_local_urls, vec!["http://localhost:5173/"]);

    assert_eq!(insights.pull_requests.len(), 3);
    assert_eq!(insights.pull_requests[0].number, 44);
    assert_eq!(insights.pull_requests[0].repo, "danielgaoyy/orbit");
    assert_eq!(
        insights.pull_requests[0].url,
        "https://github.com/danielgaoyy/orbit/pull/44"
    );
    // PR #43 canonicalized from `/files` and enriched with Markdown title
    let pr43 = insights
        .pull_requests
        .iter()
        .find(|pr| pr.number == 43)
        .expect("PR #43 should be extracted");
    assert_eq!(pr43.url, "https://github.com/danielgaoyy/orbit/pull/43");
    assert_eq!(pr43.title.as_deref(), Some("Fix Sidebar Status"));

    let mr18 = insights
        .pull_requests
        .iter()
        .find(|pr| pr.number == 18)
        .expect("GitLab MR !18 should be extracted");
    assert_eq!(mr18.repo, "platform/core");

    // External links exclude PRs, localhost, example.com, and static image assets
    assert_eq!(insights.detected_links.len(), 2);
    assert!(
        insights
            .detected_links
            .iter()
            .any(|l| l.label == "Rust Book")
    );
    assert!(insights.detected_links.iter().any(|l| l.host == "docs.rs"));
}

#[test]
fn turn_progress_timestamps_distinguish_thinking_stall_from_visible_progress_and_silence() {
    let opener = TimelineItemView::UserPrompt {
        seq: 1,
        turn_id: None,
        message_id: "u1".into(),
        text: "Do the thing".into(),
        display_text: "Do the thing".into(),
        slash_directive: None,
        badges: Vec::new(),
        inferred_badges: Vec::new(),
        blocks: Vec::new(),
        timestamp_ms: Some(1_000),
    };
    // 1. Complete silence: only opener -> latest_activity_ms == latest_visible_progress_ms == 1_000
    let (silent_turns, _, _, _) =
        process_timeline_for_stage(std::slice::from_ref(&opener), Some("/repo"));
    assert_eq!(silent_turns[0].latest_activity_ms, Some(1_000));
    assert_eq!(silent_turns[0].latest_visible_progress_ms, Some(1_000));

    // 2. Thinking-only updates advance latest_activity_ms, NOT latest_visible_progress_ms
    let thinking = TimelineItemView::AssistantThinking {
        turn_id: None,
        seq: 2,
        item_id: "th_1".into(),
        text: "Analyzing options continuously...".into(),
        timestamp_ms: Some(65_000),
    };
    let (thinking_turns, _, _, _) =
        process_timeline_for_stage(&[opener.clone(), thinking.clone()], Some("/repo"));
    assert_eq!(thinking_turns[0].latest_activity_ms, Some(65_000));
    assert_eq!(thinking_turns[0].latest_visible_progress_ms, Some(1_000));
    assert!(
        thinking_turns[0].latest_visible_progress_ms < thinking_turns[0].latest_activity_ms,
        "continuous thinking without tool/reply progress must keep visible_progress behind activity"
    );

    // 3. Emitting a ToolCall or AssistantMessage advances latest_visible_progress_ms
    let tool = make_tool(
        3,
        ToolCallStatus::Completed,
        "check",
        ToolCallDetail::Shell {
            command: "echo ok".into(),
            cwd: Some("/repo".into()),
            exit_code: Some(0),
            output_preview: Some("ok".into()),
        },
        Vec::new(),
        70_000,
    );
    let (progressed_turns, _, _, _) =
        process_timeline_for_stage(&[opener, thinking, tool], Some("/repo"));
    assert_eq!(progressed_turns[0].latest_activity_ms, Some(70_000));
    assert_eq!(progressed_turns[0].latest_visible_progress_ms, Some(70_000));
}

#[test]
fn collects_pending_plan_approval_strictly_from_typed_payload() {
    let typed_exit = TimelineItemView::PermissionRequest {
        seq: 10,
        turn_id: None,
        request_id: "clp_plan_typed".into(),
        title: "Migration Plan".into(),
        detail: ToolCallDetail::Generic {
            tool_name: "ExitPlanMode".into(),
            arguments_json: r##"{"plan":"# Migration Plan\n\n1. Schema\n2. Rollout"}"##.into(),
        },
        allowed_decisions: vec!["allow".into(), "deny".into()],
        resolved_decision: None,
        guardian_assessment: None,
        plan_approval: Some(orbit_protocol::PlanApprovalPayload {
            plan_markdown: "# Migration Plan\n\n1. Schema\n2. Rollout".into(),
            plan_title: Some("Migration Plan".into()),
            plan_file_path: Some("/repo/implementation_plan.md".into()),
            summary: Some("Review schema changes".into()),
            plan_file_backed: true,
            allowed_prompts: vec!["Bash: cargo test".into()],
            source: Some("exit_plan_mode".into()),
        }),
        human_only: true,
        batch_eligible: false,
        safety_risk_level: None,
        diff_files: Vec::new(),
        timestamp_ms: Some(12_000),
    };
    let (perms, _, pending_plan, _, _) = collect_stage_auxiliary_state(
        std::slice::from_ref(&typed_exit),
        Some("/repo"),
        None,
        &[],
        &[],
    );
    assert_eq!(perms.len(), 1);
    let plan = pending_plan.expect("expected pending plan approval from typed payload");
    assert_eq!(plan.request_id, "clp_plan_typed");
    assert_eq!(plan.plan_title.as_deref(), Some("Migration Plan"));
    assert_eq!(plan.summary.as_deref(), Some("Review schema changes"));
    assert!(!plan.blocks.is_empty());

    // Untyped raw permission without `plan_approval` must NOT be synthesized heuristically
    let untyped = TimelineItemView::PermissionRequest {
        seq: 11,
        turn_id: None,
        request_id: "clp_untyped".into(),
        title: "Claude wants to use ExitPlanMode".into(),
        detail: ToolCallDetail::Generic {
            tool_name: "ExitPlanMode".into(),
            arguments_json: r##"{"plan":"# Raw"}"##.into(),
        },
        allowed_decisions: vec!["allow".into(), "deny".into()],
        resolved_decision: None,
        guardian_assessment: None,
        plan_approval: None,
        human_only: false,
        batch_eligible: false,
        safety_risk_level: None,
        diff_files: Vec::new(),
        timestamp_ms: Some(12_500),
    };
    let (_, _, untyped_plan, _, _) =
        collect_stage_auxiliary_state(&[untyped], Some("/repo"), None, &[], &[]);
    assert!(untyped_plan.is_none());

    // Once resolved, pending_plan_approval clears cleanly
    let resolved_exit = TimelineItemView::PermissionRequest {
        seq: 10,
        turn_id: None,
        request_id: "clp_plan_typed".into(),
        title: "Migration Plan".into(),
        detail: ToolCallDetail::Generic {
            tool_name: "ExitPlanMode".into(),
            arguments_json: "{}".into(),
        },
        allowed_decisions: vec!["allow".into(), "deny".into()],
        resolved_decision: Some("approve_and_build".into()),
        guardian_assessment: None,
        plan_approval: None,
        human_only: false,
        batch_eligible: false,
        safety_risk_level: None,
        diff_files: Vec::new(),
        timestamp_ms: Some(12_000),
    };
    let (perms_after, _, pending_plan_after, _, _) =
        collect_stage_auxiliary_state(&[resolved_exit], Some("/repo"), None, &[], &[]);
    assert!(perms_after.is_empty());
    assert!(pending_plan_after.is_none());
}

#[test]
fn live_compaction_notice_projects_as_live_then_yields_to_completed_boundary() {
    let prompt = TimelineItemView::UserPrompt {
        seq: 1,
        turn_id: None,
        message_id: "m1".into(),
        text: "Continue refactoring".into(),
        display_text: "Continue refactoring".into(),
        slash_directive: None,
        badges: Vec::new(),
        inferred_badges: Vec::new(),
        blocks: Vec::new(),
        timestamp_ms: Some(1_000),
    };
    let live_notice = TimelineItemView::Notice {
        seq: 2,
        turn_id: None,
        level: "compaction_live".into(),
        message: "Compacting context…".into(),
        retry: None,
        timestamp_ms: Some(2_000),
    };
    let completed_notice = TimelineItemView::Notice {
        seq: 3,
        turn_id: None,
        level: "compaction".into(),
        message: "Context compacted automatically (from 142k tokens)".into(),
        retry: None,
        timestamp_ms: Some(5_000),
    };
    let dup_completed = TimelineItemView::Notice {
        seq: 4,
        turn_id: None,
        level: "compaction".into(),
        message: "Context compacted automatically (from 142k tokens)".into(),
        retry: None,
        timestamp_ms: Some(5_050),
    };

    // 1. While compaction is running, live segment uses `compact-live-*` and `compactions` stays empty
    let (turns_live, _, _, _) =
        process_timeline_for_stage(&[prompt.clone(), live_notice.clone()], Some("/repo"));
    let t_live = &turns_live[0];
    assert!(t_live.compactions.is_empty());
    assert!(matches!(
        t_live.live_segments.as_slice(),
        [TurnLiveSegmentView::Compaction { key, .. }] if key == "compact-live-2"
    ));

    // 2. Once completed compaction arrives, superseded live notice disappears and duplicates collapse
    let (turns_done, _, _, _) = process_timeline_for_stage(
        &[prompt, live_notice, completed_notice, dup_completed],
        Some("/repo"),
    );
    let t_done = &turns_done[0];
    assert_eq!(t_done.compactions.len(), 1);
    assert_eq!(
        t_done.compactions[0].label,
        "Context compacted automatically (from 142k tokens)"
    );
    assert_eq!(t_done.live_segments.len(), 1);
    assert!(matches!(
        t_done.live_segments.as_slice(),
        [TurnLiveSegmentView::Compaction { key, label }]
            if key == "compact-3" && label == "Context compacted automatically (from 142k tokens)"
    ));
}

#[test]
fn manual_compact_turn_normalizes_auto_compaction_label_and_preserves_tokens() {
    let manual_prompt = TimelineItemView::UserPrompt {
        seq: 10,
        turn_id: None,
        message_id: "m10".into(),
        text: "/compact".into(),
        display_text: String::new(),
        slash_directive: Some("/compact".into()),
        badges: Vec::new(),
        inferred_badges: Vec::new(),
        blocks: Vec::new(),
        timestamp_ms: Some(10_000),
    };
    let legacy_auto_notice = TimelineItemView::Notice {
        seq: 11,
        turn_id: None,
        level: "info".into(),
        message: "Context compacted automatically (from 367k tokens)".into(),
        retry: None,
        timestamp_ms: Some(12_000),
    };
    let (turns, _, _, _) =
        process_timeline_for_stage(&[manual_prompt, legacy_auto_notice], Some("/repo"));
    let t = &turns[0];
    assert!(t.is_compaction_command);
    assert_eq!(t.compactions.len(), 1);
    assert_eq!(
        t.compactions[0].label,
        "Context compacted (from 367k tokens)"
    );
    assert!(matches!(
        t.live_segments.as_slice(),
        [TurnLiveSegmentView::Compaction { key, label }]
            if key == "compact-11" && label == "Context compacted (from 367k tokens)"
    ));
}

#[test]
fn finalize_turn_skips_trailing_empty_finalized_assistant_message() {
    let prompt = TimelineItemView::UserPrompt {
        seq: 1,
        turn_id: None,
        message_id: "u1".into(),
        text: "Investigate folding".into(),
        display_text: "Investigate folding".into(),
        slash_directive: None,
        badges: Vec::new(),
        inferred_badges: Vec::new(),
        blocks: Vec::new(),
        timestamp_ms: Some(1_000),
    };
    let tool = TimelineItemView::ToolCall {
        seq: 2,
        turn_id: None,
        call_id: "c1".into(),
        summary_title: "Read stage.rs".into(),
        status: ToolCallStatus::Completed,
        detail: ToolCallDetail::FileRead {
            path: "/repo/stage.rs".into(),
            start_line: None,
            end_line: None,
        },
        diff_files: Vec::new(),
        background_task: None,
        step_descriptor: None,
        timestamp_ms: Some(2_000),
    };
    let real_reply = TimelineItemView::AssistantMessage {
        seq: 3,
        turn_id: None,
        item_id: "m1".into(),
        text: "Here are the root causes.".into(),
        blocks: Vec::new(),
        streaming: false,
        timestamp_ms: Some(3_000),
    };
    let empty_trailing = TimelineItemView::AssistantMessage {
        seq: 4,
        turn_id: None,
        item_id: "m2".into(),
        text: "   \n\t  ".into(),
        blocks: Vec::new(),
        streaming: false,
        timestamp_ms: Some(4_000),
    };

    let (turns, _, _, _) =
        process_timeline_for_stage(&[prompt, tool, real_reply, empty_trailing], Some("/repo"));
    assert_eq!(turns.len(), 1);
    let t = &turns[0];
    assert!(matches!(
        t.terminal_reply,
        Some(TimelineItemView::AssistantMessage { ref item_id, ref text, .. })
            if item_id == "m1" && text == "Here are the root causes."
    ));
    assert_eq!(t.folded_steps.len(), 1);
    assert!(matches!(
        t.folded_steps.first(),
        Some(TimelineItemView::ToolCall { call_id, .. }) if call_id == "c1"
    ));
    assert_eq!(t.live_segments.len(), 2);
    assert!(matches!(
        t.live_segments.last(),
        Some(TurnLiveSegmentView::AssistantMessage {
            item: TimelineItemView::AssistantMessage { item_id, .. },
            ..
        }) if item_id == "m1"
    ));
}

#[test]
fn idle_queued_direct_message_opens_new_turn_and_populates_outline_without_protocol_noise() {
    let items = vec![
            TimelineItemView::UserPrompt {
                seq: 1,
                turn_id: None,
                message_id: "u1".into(),
                text: "First task".into(),
                display_text: "First task".into(),
                slash_directive: None,
                badges: Vec::new(),
                inferred_badges: Vec::new(),
                blocks: Vec::new(),
                timestamp_ms: Some(1_000),
            },
            TimelineItemView::AssistantMessage {
                seq: 2,
                turn_id: None,
                item_id: "a1".into(),
                text: "First task complete.".into(),
                blocks: Vec::new(),
                streaming: false,
                timestamp_ms: Some(2_000),
            },
            TimelineItemView::AgentMessage {
                turn_id: None,
                seq: 3,
                message_id: "am_follow".into(),
                kind: AgentMessageKind::DirectMessage,
                source_agent_id: Some("ag_router".into()),
                source_host_id: Some("host_a".into()),
                source_title: Some("Personal Router".into()),
                event: None,
                display_source_agent_id: None,
                display_source_host_id: None,
                display_source_title: None,
                display_event: None,
                text: "<orbit-system version=\"1\" kind=\"agent-message\" source-agent-id=\"ag_router\">\nRun phase 2 verification\n</orbit-system>".into(),
                permission_context: None,
                delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Queued),
                delivery_turn_id: Some("turn_2".into()),
                blocking_turn_id: None,
                queued_at_ms: Some(3_000),
                dispatched_at_ms: None,
                settled_at_ms: None,
                visibility: AgentMessageVisibility::DirectPromptBubble,
                clean_text: Some("Run phase 2 verification".into()),
                blocks: Vec::new(),
                timestamp_ms: Some(3_000),
            },
            TimelineItemView::AgentMessage {
                turn_id: None,
                seq: 4,
                message_id: "am_noise".into(),
                kind: AgentMessageKind::DirectMessage,
                source_agent_id: Some("ag_router".into()),
                source_host_id: Some("host_a".into()),
                source_title: Some("Personal Router".into()),
                event: None,
                display_source_agent_id: None,
                display_source_host_id: None,
                display_source_title: None,
                display_event: None,
                text: "<orbit-fleet-delta rev=\"2\">\n- w1 idle\n</orbit-fleet-delta>".into(),
                permission_context: None,
                delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Settled),
                delivery_turn_id: None,
                blocking_turn_id: None,
                queued_at_ms: None,
                dispatched_at_ms: None,
                settled_at_ms: None,
                visibility: AgentMessageVisibility::Hidden,
                clean_text: None,
                blocks: Vec::new(),
                timestamp_ms: Some(4_000),
            },
        ];

    let (turns, _, _, _) = process_timeline_for_stage(&items, Some("/repo"));
    assert!(turns.len() >= 2);
    assert!(matches!(
        &turns[1].agent_message,
        Some(TimelineItemView::AgentMessage { message_id, .. }) if message_id == "am_follow"
    ));

    let insights = derive_session_insights(&items, None, None, &[], &[]);
    assert_eq!(insights.outline_prompts.len(), 2);
    assert_eq!(insights.outline_prompts[0].seq, 1);
    assert_eq!(insights.outline_prompts[1].seq, 3);
    assert_eq!(
        insights.outline_prompts[1].preview,
        "Run phase 2 verification"
    );
}

fn make_simple_prompt(seq: u64, text: &str) -> TimelineItemView {
    let (display_text, slash_directive) = clean_user_prompt_presentation(text, &[]);
    TimelineItemView::UserPrompt {
        turn_id: None,
        seq,
        message_id: format!("u_{seq}"),
        text: text.into(),
        display_text,
        slash_directive,
        badges: Vec::new(),
        inferred_badges: Vec::new(),
        blocks: Vec::new(),
        timestamp_ms: Some(seq as i64 * 1_000),
    }
}

fn make_simple_reply(seq: u64, text: &str, streaming: bool) -> TimelineItemView {
    TimelineItemView::AssistantMessage {
        turn_id: None,
        seq,
        item_id: format!("a_{seq}"),
        text: text.into(),
        streaming,
        blocks: Vec::new(),
        timestamp_ms: Some(seq as i64 * 1_000),
    }
}

fn make_read_tool_step(seq: u64) -> TimelineItemView {
    make_tool(
        seq,
        ToolCallStatus::Completed,
        &format!("Read file_{seq}.rs"),
        ToolCallDetail::FileRead {
            path: format!("/repo/file_{seq}.rs"),
            start_line: None,
            end_line: None,
        },
        Vec::new(),
        seq as i64 * 1_000,
    )
}

fn make_shell_tool_step(seq: u64, status: ToolCallStatus) -> TimelineItemView {
    make_tool(
        seq,
        status,
        &format!("cmd_{seq}"),
        ToolCallDetail::Shell {
            command: format!("cmd_{seq}"),
            cwd: None,
            exit_code: Some(if status == ToolCallStatus::Completed {
                0
            } else {
                1
            }),
            output_preview: None,
        },
        Vec::new(),
        seq as i64 * 1_000,
    )
}

fn make_agent_msg(
    seq: u64,
    kind: AgentMessageKind,
    text: &str,
    event: Option<&str>,
    with_perm: bool,
) -> TimelineItemView {
    let (visibility, clean_text) = classify_agent_message(kind, text, event, with_perm);
    TimelineItemView::AgentMessage {
        turn_id: None,
        seq,
        message_id: format!("am_{seq}"),
        kind,
        source_agent_id: Some("ag_src".into()),
        source_host_id: Some("host_a".into()),
        source_title: Some("Worker".into()),
        event: event.map(str::to_string),
        display_source_agent_id: None,
        display_source_host_id: None,
        display_source_title: None,
        display_event: None,
        text: text.into(),
        permission_context: with_perm.then(|| orbit_protocol::PermissionCheckpointRef {
            agent_id: "ag_src".into(),
            host_id: Some("host_a".into()),
            request_id: "req_1".into(),
            title: "Approve".into(),
            detail: ToolCallDetail::FileRead {
                path: "a.rs".into(),
                start_line: None,
                end_line: None,
            },
            allowed_decisions: vec!["allow_once".into()],
        }),
        delivery_status: None,
        delivery_turn_id: None,
        blocking_turn_id: None,
        queued_at_ms: None,
        dispatched_at_ms: None,
        settled_at_ms: None,
        visibility,
        clean_text,
        blocks: Vec::new(),
        timestamp_ms: Some(seq as i64 * 1_000),
    }
}

#[test]
fn fold_hint_respects_threshold_12_and_recent_visible_8_boundaries() {
    for (step_count, expected_hidden) in [(11usize, 0u32), (12, 0), (13, 5), (25, 17)] {
        let mut items = vec![make_simple_prompt(1, "Work")];
        for i in 0..step_count {
            items.push(make_read_tool_step((i + 2) as u64));
        }
        items.push(make_simple_reply((step_count + 2) as u64, "Done.", false));

        let (turns, _, _, _) = process_timeline_for_stage(&items, Some("/repo"));
        assert_eq!(turns.len(), 1);
        let hint = turns[0]
            .fold_hint
            .as_ref()
            .expect("fold_hint should be populated");
        assert_eq!(hint.threshold, 12);
        assert_eq!(hint.recent_visible, 8);
        assert_eq!(
            hint.hidden_count, expected_hidden,
            "step_count={step_count}"
        );
        assert!(hint.is_worked_only_foldable);
        assert_eq!(hint.trailing_failure_start, None);
    }
}

#[test]
fn fold_hint_worked_only_foldable_truth_table() {
    // 1. Pure tool steps + final settled reply -> true
    let pure_tools = vec![
        make_simple_prompt(1, "Do work"),
        make_read_tool_step(2),
        make_shell_tool_step(3, ToolCallStatus::Completed),
        make_simple_reply(4, "All done.", false),
    ];
    let (turns, _, _, _) = process_timeline_for_stage(&pure_tools, Some("/repo"));
    assert!(
        turns[0]
            .fold_hint
            .as_ref()
            .expect("hint")
            .is_worked_only_foldable
    );

    // 2. Pure thinking-only (no action steps) -> false
    let thinking_only = vec![
        make_simple_prompt(1, "Think"),
        TimelineItemView::AssistantThinking {
            turn_id: None,
            seq: 2,
            item_id: "th1".into(),
            text: "Reasoning...".into(),
            timestamp_ms: Some(2_000),
        },
        make_simple_reply(3, "Answer.", false),
    ];
    let (turns, _, _, _) = process_timeline_for_stage(&thinking_only, Some("/repo"));
    assert!(
        !turns[0]
            .fold_hint
            .as_ref()
            .expect("hint")
            .is_worked_only_foldable
    );

    // 3. With earlier assistant prose -> false
    let with_prose = vec![
        make_simple_prompt(1, "Multi-message"),
        make_read_tool_step(2),
        make_simple_reply(3, "Interim analysis.", false),
        make_read_tool_step(4),
        make_simple_reply(5, "Final conclusion.", false),
    ];
    let (turns, _, _, _) = process_timeline_for_stage(&with_prose, Some("/repo"));
    assert!(
        !turns[0]
            .fold_hint
            .as_ref()
            .expect("hint")
            .is_worked_only_foldable
    );

    // 4. With notice -> false
    let with_notice = vec![
        make_simple_prompt(1, "With notice"),
        make_read_tool_step(2),
        TimelineItemView::Notice {
            seq: 3,
            turn_id: None,
            level: "warning".into(),
            message: "API retry".into(),
            retry: None,
            timestamp_ms: Some(3_000),
        },
        make_simple_reply(4, "Final.", false),
    ];
    let (turns, _, _, _) = process_timeline_for_stage(&with_notice, Some("/repo"));
    assert!(
        !turns[0]
            .fold_hint
            .as_ref()
            .expect("hint")
            .is_worked_only_foldable
    );

    // 5. With compaction -> false
    let with_compaction = vec![
        make_simple_prompt(1, "With compaction"),
        make_read_tool_step(2),
        TimelineItemView::Notice {
            seq: 3,
            turn_id: None,
            level: "compaction".into(),
            message: "Context compacted".into(),
            retry: None,
            timestamp_ms: Some(3_000),
        },
        make_simple_reply(4, "Final.", false),
    ];
    let (turns, _, _, _) = process_timeline_for_stage(&with_compaction, Some("/repo"));
    assert!(
        !turns[0]
            .fold_hint
            .as_ref()
            .expect("hint")
            .is_worked_only_foldable
    );

    // 6. With visible agent_message (failed finish notification) -> false
    let with_visible_am = vec![
        make_simple_prompt(1, "With failed worker"),
        make_read_tool_step(2),
        make_agent_msg(
            3,
            AgentMessageKind::FinishNotification,
            "Worker crashed",
            Some("failed"),
            false,
        ),
        make_simple_reply(4, "Final.", false),
    ];
    let (turns, _, _, _) = process_timeline_for_stage(&with_visible_am, Some("/repo"));
    assert!(
        !turns[0]
            .fold_hint
            .as_ref()
            .expect("hint")
            .is_worked_only_foldable
    );

    // 6b. With hidden agent_message (routine finished notification) -> rejoins -> true
    let with_hidden_am = vec![
        make_simple_prompt(1, "With routine worker"),
        make_read_tool_step(2),
        make_agent_msg(
            3,
            AgentMessageKind::FinishNotification,
            "Worker done",
            Some("finished"),
            false,
        ),
        make_read_tool_step(4),
        make_simple_reply(5, "Final.", false),
    ];
    let (turns, _, _, _) = process_timeline_for_stage(&with_hidden_am, Some("/repo"));
    assert!(
        turns[0]
            .fold_hint
            .as_ref()
            .expect("hint")
            .is_worked_only_foldable
    );

    // 7. Timers stay folded inside step groups -> `is_worked_only_foldable == true`,
    //    while promoted `handoff_worktree` milestones keep -> false.
    let with_timer = vec![
        make_simple_prompt(1, "Arm timer"),
        make_read_tool_step(2),
        make_tool(
            3,
            ToolCallStatus::Completed,
            "Schedule timer",
            ToolCallDetail::Generic {
                tool_name: "mcp_orbit_orbit_timer".into(),
                arguments_json: r#"{"action":"create","duration_seconds":60}"#.into(),
            },
            Vec::new(),
            3_000,
        ),
        make_simple_reply(4, "Armed.", false),
    ];
    let (turns, _, _, _) = process_timeline_for_stage(&with_timer, Some("/repo"));
    assert!(
        turns[0]
            .fold_hint
            .as_ref()
            .expect("hint")
            .is_worked_only_foldable
    );

    let with_handoff = vec![
        make_simple_prompt(1, "Handoff"),
        make_tool(
            2,
            ToolCallStatus::Completed,
            "Handoff worktree",
            ToolCallDetail::Generic {
                tool_name: "mcp_orbit_handoff_worktree".into(),
                arguments_json: r#"{"direction":"worktree_to_local"}"#.into(),
            },
            Vec::new(),
            2_000,
        ),
        make_simple_reply(3, "Done.", false),
    ];
    let (turns, _, _, _) = process_timeline_for_stage(&with_handoff, Some("/repo"));
    assert!(
        !turns[0]
            .fold_hint
            .as_ref()
            .expect("hint")
            .is_worked_only_foldable
    );
}

#[test]
fn fold_hint_trailing_failure_start_matches_desktop_semantics() {
    // 1. All failed/denied -> Some(0)
    let all_failed = vec![
        make_shell_tool_step(1, ToolCallStatus::Failed),
        make_shell_tool_step(2, ToolCallStatus::Denied),
    ];
    assert_eq!(
        find_trailing_unrecovered_failure_start(&all_failed),
        Some(0)
    );

    // 2. All recovered by later completed tool -> None
    let all_recovered = vec![
        make_read_tool_step(1),
        make_shell_tool_step(2, ToolCallStatus::Failed),
        make_read_tool_step(3),
    ];
    assert_eq!(
        find_trailing_unrecovered_failure_start(&all_recovered),
        None
    );

    // 3. Mid-recovery followed by trailing failure + trailing thinking -> Some(2)
    let mid_recovered = vec![
        make_shell_tool_step(1, ToolCallStatus::Failed),
        make_read_tool_step(2),
        make_shell_tool_step(3, ToolCallStatus::Failed),
        TimelineItemView::AssistantThinking {
            seq: 4,
            turn_id: None,
            item_id: "th4".into(),
            text: "analyzing failure".into(),
            timestamp_ms: Some(4_000),
        },
    ];
    assert_eq!(
        find_trailing_unrecovered_failure_start(&mid_recovered),
        Some(2)
    );

    // 4. No tool calls at all -> None
    let no_tools = vec![TimelineItemView::AssistantThinking {
        seq: 1,
        turn_id: None,
        item_id: "th1".into(),
        text: "just thinking".into(),
        timestamp_ms: Some(1_000),
    }];
    assert_eq!(find_trailing_unrecovered_failure_start(&no_tools), None);

    // 5. Verified through StageTurnView::fold_hint end-to-end
    let mut turn_items = vec![make_simple_prompt(1, "Run checks")];
    turn_items.extend(mid_recovered);
    let (turns, _, _, _) = process_timeline_for_stage(&turn_items, Some("/repo"));
    assert_eq!(
        turns[0]
            .fold_hint
            .as_ref()
            .expect("hint")
            .trailing_failure_start,
        Some(2)
    );
}

#[test]
fn agent_message_visibility_three_states_match_desktop_rules() {
    type VisibilityCase<'a> = (
        AgentMessageKind,
        &'a str,
        Option<&'a str>,
        bool,
        AgentMessageVisibility,
        Option<&'a str>,
    );
    let cases: &[VisibilityCase<'_>] = &[
        // Direct messages -> DirectPromptBubble
        (
            AgentMessageKind::DirectMessage,
            "Please inspect stage.rs",
            None,
            false,
            AgentMessageVisibility::DirectPromptBubble,
            Some("Please inspect stage.rs"),
        ),
        (
            AgentMessageKind::DirectMessage,
            "<orbit-system version=\"1\" kind=\"agent-message\" source-agent-id=\"ag_be\">\nSchema &amp; tests updated\n</orbit-system>",
            None,
            false,
            AgentMessageVisibility::DirectPromptBubble,
            Some("Schema & tests updated"),
        ),
        (
            AgentMessageKind::DirectMessage,
            "<orbit-fleet-delta rev=\"4\">\n- @w1 running\n</orbit-fleet-delta>\n\nCheck `<orbit-fleet-delta>` handling.",
            None,
            false,
            AgentMessageVisibility::DirectPromptBubble,
            Some("Check `<orbit-fleet-delta>` handling."),
        ),
        // Direct messages that are pure protocol/system noise -> Hidden
        (
            AgentMessageKind::DirectMessage,
            "",
            None,
            false,
            AgentMessageVisibility::Hidden,
            None,
        ),
        (
            AgentMessageKind::DirectMessage,
            "<orbit-fleet-state rev=\"1\">\n- a\n</orbit-fleet-state>",
            None,
            false,
            AgentMessageVisibility::Hidden,
            None,
        ),
        (
            AgentMessageKind::DirectMessage,
            "<orbit-fleet-delta rev=\"2\">\n- a\n</orbit-fleet-delta>",
            None,
            false,
            AgentMessageVisibility::Hidden,
            None,
        ),
        (
            AgentMessageKind::DirectMessage,
            "<orbit-system version=\"1\" kind=\"agent-notification\" event=\"finished\">\nDone\n</orbit-system>",
            None,
            false,
            AgentMessageVisibility::Hidden,
            None,
        ),
        (
            AgentMessageKind::DirectMessage,
            "<orbit-system version=\"1\" kind=\"heartbeat\">\nCheck timers\n</orbit-system>",
            None,
            false,
            AgentMessageVisibility::Hidden,
            None,
        ),
        // Conditional timer heartbeats (internal wakeups) -> Hidden unless carrying permission context
        (
            AgentMessageKind::Heartbeat,
            "[Conditional Timer timer_1 resolved: all_subagents]\n\nAll subagents settled.",
            Some("conditional_timer"),
            false,
            AgentMessageVisibility::Hidden,
            Some("[Conditional Timer timer_1 resolved: all_subagents]\n\nAll subagents settled."),
        ),
        (
            AgentMessageKind::Heartbeat,
            "[Conditional Timer timer_2 fired]",
            None,
            false,
            AgentMessageVisibility::Hidden,
            Some("[Conditional Timer timer_2 fired]"),
        ),
        (
            AgentMessageKind::Heartbeat,
            "[Conditional Timer timer_3 needs approval]",
            Some("conditional_timer"),
            true,
            AgentMessageVisibility::InlineCard,
            Some("[Conditional Timer timer_3 needs approval]"),
        ),
        // Heartbeat & permission_context -> InlineCard
        (
            AgentMessageKind::Heartbeat,
            "Checking background build",
            Some("heartbeat"),
            false,
            AgentMessageVisibility::InlineCard,
            Some("Checking background build"),
        ),
        (
            AgentMessageKind::DirectMessage,
            "Approve command",
            None,
            true,
            AgentMessageVisibility::InlineCard,
            Some("Approve command"),
        ),
        (
            AgentMessageKind::FinishNotification,
            "Needs permission",
            Some("finished"),
            true,
            AgentMessageVisibility::InlineCard,
            Some("Needs permission"),
        ),
        // Routine / canceled finish_notification -> Hidden
        (
            AgentMessageKind::FinishNotification,
            "Agent ag_w1 finished.\n\n<agent-response>All green</agent-response>",
            Some("finished"),
            false,
            AgentMessageVisibility::Hidden,
            Some("All green"),
        ),
        (
            AgentMessageKind::FinishNotification,
            "Stopped by user",
            Some("canceled"),
            false,
            AgentMessageVisibility::Hidden,
            Some("Stopped by user"),
        ),
        // Failed finish_notification (by event, header, or Error: line) -> InlineCard
        (
            AgentMessageKind::FinishNotification,
            "Worker crashed",
            Some("failed"),
            false,
            AgentMessageVisibility::InlineCard,
            Some("Worker crashed"),
        ),
        (
            AgentMessageKind::FinishNotification,
            "Agent ag_reporter (Reviewer) failed.\n\n<agent-response>Details</agent-response>",
            None,
            false,
            AgentMessageVisibility::InlineCard,
            Some("Details"),
        ),
        (
            AgentMessageKind::FinishNotification,
            "Agent ag_reporter (Reviewer) finished.\n\nError: disconnected\n<agent-response>Details</agent-response>",
            Some("finished"),
            false,
            AgentMessageVisibility::InlineCard,
            Some("Error: disconnected\n\nDetails"),
        ),
    ];
    assert!(cases.len() >= 12);

    for (idx, (kind, text, event, with_perm, expected_vis, expected_clean)) in
        cases.iter().enumerate()
    {
        let (vis, clean) = classify_agent_message(*kind, text, *event, *with_perm);
        assert_eq!(vis, *expected_vis, "case #{idx} visibility mismatch");
        assert_eq!(
            clean.as_deref(),
            *expected_clean,
            "case #{idx} clean_text mismatch"
        );
    }

    // UserPrompt display_text & slash_directive extraction
    let (disp, dir) = clean_user_prompt_presentation(
        "<WORKFLOW_INSTRUCTION command=\"/plan\">steps</WORKFLOW_INSTRUCTION>\n<USER_REQUEST>Build PR-3</USER_REQUEST>",
        &[],
    );
    assert_eq!(disp, "Build PR-3");
    assert_eq!(dir.as_deref(), Some("/plan"));

    let (disp_raw, dir_raw) = clean_user_prompt_presentation("/review check diff", &[]);
    assert_eq!(disp_raw, "check diff");
    assert_eq!(dir_raw.as_deref(), Some("/review"));

    let (disp_esc, dir_esc) = clean_user_prompt_presentation("\\/goal literal text", &[]);
    assert_eq!(disp_esc, "/goal literal text");
    assert_eq!(dir_esc, None);

    let (disp_path, dir_path) = clean_user_prompt_presentation("/usr/local/bin/orbit", &[]);
    assert_eq!(disp_path, "/usr/local/bin/orbit");
    assert_eq!(dir_path, None);

    // P1-18: ordinary markdown blockquote + fenced code block must never be swallowed
    let user_md = "> Guidelines:\n```ts\nconst x = 1;\n```";
    let (disp_md, dir_md) = clean_user_prompt_presentation(user_md, &[]);
    assert_eq!(disp_md, user_md);
    assert_eq!(dir_md, None);
}

#[test]
fn turn_fold_hint_deserializes_partial_json_with_canonical_defaults() {
    let empty: TurnFoldHintView = serde_json::from_str("{}").expect("empty object");
    assert_eq!(empty.threshold, LONG_STEP_LIST_THRESHOLD);
    assert_eq!(empty.recent_visible, RECENT_VISIBLE_STEP_COUNT);
    assert_eq!(empty.hidden_count, 0);
    assert!(!empty.is_worked_only_foldable);
    assert_eq!(empty.trailing_failure_start, None);

    let partial: TurnFoldHintView =
        serde_json::from_str(r#"{"hidden_count": 3}"#).expect("partial object");
    assert_eq!(partial.threshold, 12);
    assert_eq!(partial.recent_visible, 8);
    assert_eq!(partial.hidden_count, 3);
    assert!(!partial.is_worked_only_foldable);
}

#[test]
fn display_segments_merges_hidden_separators_and_assigns_per_group_fold_hints() {
    // Case 1: two StepGroups (7 + 6 = 13) separated only by a hidden routine finish notification
    let mut items_merged = vec![make_simple_prompt(1, "Run all checks")];
    let mut seq = 2u64;
    for _ in 0..7 {
        items_merged.push(make_read_tool_step(seq));
        seq += 1;
    }
    items_merged.push(TimelineItemView::AgentMessage {
        turn_id: None,
        seq,
        message_id: "hidden-fin".into(),
        kind: AgentMessageKind::FinishNotification,
        source_agent_id: Some("ag_w1".into()),
        source_host_id: Some("h1".into()),
        source_title: Some("Worker".into()),
        event: Some("finished".into()),
        display_source_agent_id: None,
        display_source_host_id: None,
        display_source_title: None,
        display_event: None,
        text: "Agent ag_w1 finished.\n\n<agent-response>ok</agent-response>".into(),
        permission_context: None,
        delivery_status: None,
        delivery_turn_id: None,
        blocking_turn_id: None,
        queued_at_ms: None,
        dispatched_at_ms: None,
        settled_at_ms: None,
        visibility: AgentMessageVisibility::Hidden,
        clean_text: Some("ok".into()),
        blocks: Vec::new(),
        timestamp_ms: Some(seq as i64 * 1_000),
    });
    seq += 1;
    for _ in 0..6 {
        items_merged.push(make_read_tool_step(seq));
        seq += 1;
    }
    items_merged.push(make_simple_reply(seq, "All green.", false));

    let (turns, _, _, _) = process_timeline_for_stage(&items_merged, Some("/repo"));
    assert_eq!(turns.len(), 1);
    let merged_turn = &turns[0];
    let disp = merged_turn
        .display_segments
        .as_ref()
        .expect("display_segments populated when hidden AgentMessage splits groups");
    assert_eq!(disp.len(), 2);
    match &disp[0] {
        TurnLiveSegmentView::StepGroup {
            items,
            work_ordinal,
            fold_hint,
            ..
        } => {
            assert_eq!(items.len(), 13);
            assert_eq!(*work_ordinal, 0);
            let fh = fold_hint.as_ref().expect("segment fold hint");
            assert_eq!(fh.hidden_count, 5);
            assert!(!fh.is_worked_only_foldable);
        }
        other => panic!("expected merged StepGroup, got {other:?}"),
    }
    assert!(
        merged_turn
            .fold_hint
            .as_ref()
            .expect("turn fold hint")
            .is_worked_only_foldable
    );

    // Case 2: two 13-step StepGroups separated by a visible InlineCard -> independent work_ordinal 0 and 1
    let mut items_split = vec![make_simple_prompt(1, "Two stages")];
    let mut s2 = 2u64;
    for _ in 0..13 {
        items_split.push(make_read_tool_step(s2));
        s2 += 1;
    }
    items_split.push(TimelineItemView::AgentMessage {
        turn_id: None,
        seq: s2,
        message_id: "visible-err".into(),
        kind: AgentMessageKind::FinishNotification,
        source_agent_id: Some("ag_w2".into()),
        source_host_id: Some("h1".into()),
        source_title: Some("Worker 2".into()),
        event: Some("failed".into()),
        display_source_agent_id: None,
        display_source_host_id: None,
        display_source_title: None,
        display_event: None,
        text: "Worker failed".into(),
        permission_context: None,
        delivery_status: None,
        delivery_turn_id: None,
        blocking_turn_id: None,
        queued_at_ms: None,
        dispatched_at_ms: None,
        settled_at_ms: None,
        visibility: AgentMessageVisibility::InlineCard,
        clean_text: Some("Worker failed".into()),
        blocks: Vec::new(),
        timestamp_ms: Some(s2 as i64 * 1_000),
    });
    s2 += 1;
    for _ in 0..12 {
        items_split.push(make_read_tool_step(s2));
        s2 += 1;
    }
    items_split.push(make_shell_tool_step(s2, ToolCallStatus::Failed));
    s2 += 1;
    items_split.push(make_simple_reply(s2, "Done with error.", false));

    let (split_turns, _, _, _) = process_timeline_for_stage(&items_split, Some("/repo"));
    let st = &split_turns[0];
    assert!(st.display_segments.is_none());
    assert!(
        !st.fold_hint
            .as_ref()
            .expect("turn fold hint")
            .is_worked_only_foldable
    );
    let step_groups: Vec<_> = st
        .live_segments
        .iter()
        .filter_map(|seg| match seg {
            TurnLiveSegmentView::StepGroup {
                work_ordinal,
                fold_hint,
                items,
                ..
            } => Some((*work_ordinal, fold_hint.as_ref(), items.len())),
            _ => None,
        })
        .collect();
    assert_eq!(step_groups.len(), 2);
    assert_eq!(step_groups[0].0, 0);
    assert_eq!(step_groups[0].2, 13);
    assert_eq!(step_groups[0].1.expect("fh0").hidden_count, 5);
    assert_eq!(step_groups[0].1.expect("fh0").trailing_failure_start, None);
    assert_eq!(step_groups[1].0, 1);
    assert_eq!(step_groups[1].2, 13);
    assert_eq!(step_groups[1].1.expect("fh1").hidden_count, 5);
    assert_eq!(
        step_groups[1].1.expect("fh1").trailing_failure_start,
        Some(12)
    );
}

#[test]
fn personal_agent_finish_reports_split_after_busy_dispatch_idle_queue_and_coalesce_batches() {
    use chrono::Utc;
    use orbit_protocol::{AgentMessageDeliveryStatus, TimelineEvent, TimelinePayload};

    // 1. REAL daemon mid-turn order: User asks PA -> PA runs a tool call -> Worker finishes
    //    WHILE Turn 1 is still running (`seq 3`, `blocking_turn_id = Some("turn_1")`) ->
    //    Turn 1 finishes with its assistant reply (`seq 4`) -> `Dispatched` (`seq 5`) ->
    //    PA summarizes worker (`seq 6`). Turn 0 MUST keep `seq 4` (never stolen!) and Turn 1
    //    MUST open cleanly for `fin_busy` + `seq 6`!
    let now = Utc::now();
    let events = vec![
        TimelineEvent {
            seq: 1,
            epoch: 1,
            agent_id: "ag_pa".into(),
            turn_id: Some("turn_1".into()),
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: "u_1".into(),
                text: "Check git status".into(),
                badges: Vec::new(),
            },
        },
        TimelineEvent {
            seq: 2,
            epoch: 1,
            agent_id: "ag_pa".into(),
            turn_id: Some("turn_1".into()),
            timestamp: now,
            payload: TimelinePayload::AssistantThinking {
                item_id: "th_1".into(),
                text: "Checking git status...".into(),
            },
        },
        TimelineEvent {
            seq: 3,
            epoch: 1,
            agent_id: "ag_pa".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::AgentMessage {
                message_id: "fin_busy".into(),
                kind: AgentMessageKind::FinishNotification,
                source_agent_id: Some("ag_w1".into()),
                source_host_id: Some("host_mac".into()),
                source_title: Some("Fix Login".into()),
                event: Some("finished".into()),
                text: "Fixed login bug.".into(),
                permission_context: None,
                delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                delivery_turn_id: None,
                blocking_turn_id: Some("turn_1".into()),
                queued_at_ms: Some(1_000),
                dispatched_at_ms: None,
                settled_at_ms: None,
            },
        },
        TimelineEvent {
            seq: 4,
            epoch: 1,
            agent_id: "ag_pa".into(),
            turn_id: Some("turn_1".into()),
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: "a_1".into(),
                text: "Your git status is clean.".into(),
                streaming: false,
            },
        },
        TimelineEvent {
            seq: 5,
            epoch: 1,
            agent_id: "ag_pa".into(),
            turn_id: Some("turn_2".into()),
            timestamp: now,
            payload: TimelinePayload::AgentMessageDeliveryUpdated {
                message_id: "fin_busy".into(),
                status: AgentMessageDeliveryStatus::Dispatched,
                delivery_turn_id: Some("turn_2".into()),
                blocking_turn_id: None,
                timestamp_ms: 1_500,
            },
        },
        TimelineEvent {
            seq: 6,
            epoch: 1,
            agent_id: "ag_pa".into(),
            turn_id: Some("turn_2".into()),
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: "a_2".into(),
                text: "Fix Login finished successfully.".into(),
                streaming: false,
            },
        },
        // 2. Idle PA receives coalesced 2-worker batch (`Queued` with `blocking_turn_id: None`)
        //    -> W2 must split IMMEDIATELY (no idle flicker), and W3 must stay in the SAME report turn!
        TimelineEvent {
            seq: 7,
            epoch: 1,
            agent_id: "ag_pa".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::AgentMessage {
                message_id: "fin_batch_a".into(),
                kind: AgentMessageKind::FinishNotification,
                source_agent_id: Some("ag_w2".into()),
                source_host_id: Some("host_mac".into()),
                source_title: Some("Build iOS".into()),
                event: Some("finished".into()),
                text: "iOS build succeeded.".into(),
                permission_context: None,
                delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                delivery_turn_id: None,
                blocking_turn_id: None,
                queued_at_ms: Some(2_000),
                dispatched_at_ms: None,
                settled_at_ms: None,
            },
        },
        TimelineEvent {
            seq: 8,
            epoch: 1,
            agent_id: "ag_pa".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::AgentMessage {
                message_id: "fin_batch_b".into(),
                kind: AgentMessageKind::FinishNotification,
                source_agent_id: Some("ag_w3".into()),
                source_host_id: Some("host_linux".into()),
                source_title: Some("Run E2E".into()),
                event: Some("finished".into()),
                text: "E2E green.".into(),
                permission_context: None,
                delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                delivery_turn_id: None,
                blocking_turn_id: None,
                queued_at_ms: Some(2_050),
                dispatched_at_ms: None,
                settled_at_ms: None,
            },
        },
        TimelineEvent {
            seq: 9,
            epoch: 1,
            agent_id: "ag_pa".into(),
            turn_id: Some("turn_3".into()),
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: "a_3".into(),
                text: "Both iOS build and E2E passed.".into(),
                streaming: false,
            },
        },
    ];

    let delivery_updates = crate::viewmodel::collect_delivery_updates(&events);
    assert!(
        delivery_updates["fin_busy"].blocking_turn_cleared,
        "Dispatched update must clear blocking_turn_id"
    );
    let empty_perms = std::collections::HashMap::new();
    let empty_qs = std::collections::HashMap::new();
    let mut md_cache = crate::viewmodel::SettledMarkdownCache::new();
    let mut stream_md_cache = crate::viewmodel::StreamingMarkdownCache::new();
    let items: Vec<TimelineItemView> = events
        .iter()
        .filter_map(|ev| {
            crate::viewmodel::render_timeline_event_view(
                "ag_pa",
                Some("/repo"),
                ev,
                &empty_perms,
                &empty_qs,
                &delivery_updates,
                false,
                &mut md_cache,
                &mut stream_md_cache,
            )
        })
        .collect();

    let pa = process_timeline_turns_slice_with_options(&items, 0, 0, Some("/repo"), true);
    assert_eq!(
        pa.turns.len(),
        3,
        "Expected Turn 0 (chat), Turn 1 (dispatched busy finish), Turn 2 (coalesced 2-worker finish)"
    );
    // Critical regression check: Turn 0 MUST retain its own assistant reply ("Your git status is clean.")
    assert!(
        matches!(
            &pa.turns[0].terminal_reply,
            Some(TimelineItemView::AssistantMessage { text, .. }) if text.contains("git status is clean")
        ),
        "Mid-turn finish notification must NEVER steal Turn 0's assistant reply"
    );
    assert!(pa.turns[1].user_prompt.is_none());
    assert!(matches!(
        &pa.turns[1].agent_message,
        Some(TimelineItemView::AgentMessage { message_id, blocking_turn_id, .. })
            if message_id == "fin_busy" && blocking_turn_id.is_none()
    ));
    assert!(
        matches!(
            &pa.turns[1].terminal_reply,
            Some(TimelineItemView::AssistantMessage { text, .. }) if text.contains("Fix Login finished")
        ),
        "Turn 1 must contain only the finish report's assistant summary"
    );
    assert!(pa.turns[2].user_prompt.is_none());
    assert!(matches!(
        &pa.turns[2].agent_message,
        Some(TimelineItemView::AgentMessage { message_id, .. }) if message_id == "fin_batch_a"
    ));
    assert!(
        pa.turns[2].live_segments.iter().any(|seg| matches!(
            seg,
            TurnLiveSegmentView::AgentMessage {
                item: TimelineItemView::AgentMessage { message_id, .. },
                ..
            } if message_id == "fin_batch_b"
        )),
        "Second coalesced finish must remain inside Turn 2 rather than spawning an empty turn"
    );

    // 3. Incremental live streaming delta on Turn 1 (idx 4) must walk back shared interleaved
    //    starts (`turn_item_starts[1] == turn_item_starts[0]`) and NEVER duplicate Turn 0's reply!
    assert_eq!(pa.turn_item_starts[0], pa.turn_item_starts[1]);
    let base_item_idx = 4usize; // Turn 1's AssistantMessage item
    let mut replace_from_turn_idx = pa
        .turn_item_starts
        .partition_point(|&start| start <= base_item_idx)
        .saturating_sub(1);
    while replace_from_turn_idx > 0
        && pa.turn_item_starts[replace_from_turn_idx]
            == pa.turn_item_starts[replace_from_turn_idx - 1]
    {
        replace_from_turn_idx -= 1;
    }
    assert_eq!(replace_from_turn_idx, 0);
    let inc = process_timeline_turns_slice_with_options(
        &items[..5],
        pa.turn_item_starts[replace_from_turn_idx],
        replace_from_turn_idx as u32,
        Some("/repo"),
        true,
    );
    assert_eq!(inc.turns.len(), 2);
    assert!(
        !inc.turns[1].live_segments.iter().any(|seg| matches!(
            seg,
            TurnLiveSegmentView::AssistantMessage {
                item: TimelineItemView::AssistantMessage { text, .. },
                ..
            } if text.contains("git status is clean")
        )),
        "Incremental streaming rebuild on Turn 1 must NEVER duplicate Turn 0's assistant reply"
    );
}

#[test]
fn p1_2_agent_message_clean_envelope_meta_and_timer_milestone_parity() {
    // 1. Whitespace around `=` in kind = "agent-notification" must still classify as Hidden
    let (vis, clean) = classify_agent_message(
        AgentMessageKind::DirectMessage,
        "<orbit-system version = \"1\" kind = \"agent-notification\" event = \"finished\">\nAll done\n</orbit-system>",
        None,
        false,
    );
    assert_eq!(vis, AgentMessageVisibility::Hidden);
    assert_eq!(clean, None);

    // 2. Literal `<permission-requested>` must NOT be truncated
    let literal = "Please keep <permission-requested> in this example.";
    let (vis_lit, clean_lit) =
        classify_agent_message(AgentMessageKind::DirectMessage, literal, None, false);
    assert_eq!(vis_lit, AgentMessageVisibility::DirectPromptBubble);
    assert_eq!(clean_lit.as_deref(), Some(literal));

    // 3. Envelope source metadata extraction for cross-host navigation
    let meta = parse_orbit_system_envelope_meta(
            "<orbit-system version=\"1\" kind=\"agent-message\" source-agent-id=\"ag_remote\" source-host-id=\"host_eu\" source-agent-title=\"Reviewer\" event=\"review\">\nLGTM\n</orbit-system>",
        )
        .expect("envelope meta");
    assert_eq!(meta.source_agent_id.as_deref(), Some("ag_remote"));
    assert_eq!(meta.source_host_id.as_deref(), Some("host_eu"));
    assert_eq!(meta.source_title.as_deref(), Some("Reviewer"));
    assert_eq!(meta.event.as_deref(), Some("review"));

    // 4. Timers stay folded inside step groups (no longer promoted as external milestones),
    //    while worktree handoff remains a promoted milestone.
    let timer_tool = make_tool(
        2,
        ToolCallStatus::Completed,
        "Orbit timer",
        ToolCallDetail::Generic {
            tool_name: "mcp_orbit_orbit_timer".into(),
            arguments_json: r#"{"action":null,"duration_seconds":5}"#.into(),
        },
        Vec::new(),
        2_000,
    );
    assert!(!is_promoted_state_change_milestone(&timer_tool));

    let handoff_tool = make_tool(
        3,
        ToolCallStatus::Completed,
        "Handoff worktree",
        ToolCallDetail::Generic {
            tool_name: "mcp_orbit_handoff_worktree".into(),
            arguments_json: r#"{"direction":"worktree_to_local"}"#.into(),
        },
        Vec::new(),
        3_000,
    );
    assert!(is_promoted_state_change_milestone(&handoff_tool));
}

#[test]
fn derive_session_insights_classifies_schedule_timer_background_task_as_timer_kind() {
    let make_timer_card = |is_bg_waiting: bool, status_label: &str| AgentCardView {
        agent_id: "ag_timer".into(),
        workspace_id: "ws_1".into(),
        cwd: "/repo".into(),
        title: "Timer session".into(),
        provider: orbit_protocol::ProviderKind::Antigravity,
        provider_label: "Antigravity".into(),
        model: None,
        effort: None,
        fast_mode: false,
        mode: orbit_protocol::SessionMode::Default,
        status: if is_bg_waiting {
            orbit_protocol::AgentStatus::Waiting {
                turn_id: Some("bgwait_timer".into()),
                waiting_on: orbit_protocol::AgentWaitingSummary {
                    timers: 1,
                    ..Default::default()
                },
            }
        } else {
            orbit_protocol::AgentStatus::Idle
        },
        session_tier: orbit_protocol::SessionTier::Conversation,
        activity_state: orbit_protocol::AgentActivityState::Idle,
        foreground_phase: None,
        status_label: status_label.into(),
        is_running: false,
        is_foreground_running: false,
        is_background_waiting: is_bg_waiting,
        is_timer_waiting: false,
        is_async_work_running: false,
        is_session_in_flight: false,
        supports_fast_mode: false,
        is_awaiting_permission: false,
        has_background_tasks: false,
        has_armed_timers: is_bg_waiting,
        has_running_subagents: false,
        has_pending_async_work: is_bg_waiting,
        waiting_on: None,
        foreground_started_at_ms: None,
        attention: orbit_protocol::AttentionState::None,
        latest_seq: 11,
        seen_seq: 11,
        read_seq: 11,
        is_unread: false,
        is_pinned: false,
        archived_at_rfc3339: None,
        created_at_rfc3339: None,
        last_human_prompt_at_rfc3339: None,
        updated_at_rfc3339: "2026-12-01T00:00:00Z".into(),
        parent_agent_id: None,
        parent_host_id: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        labels: HashMap::new(),
        queued_prompts: Vec::new(),
        rejected_queue_ids: Vec::new(),
        handle: None,
        cluster_suggestion: None,
        worktree_branch: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
    };

    let cur = make_timer_card(true, "Waiting for 1 timer");
    let running_timer = vec![TimelineItemView::ToolCall {
        seq: 10,
        turn_id: None,
        call_id: "call_sched_1".into(),
        status: ToolCallStatus::Running,
        summary_title: "Run schedule".into(),
        detail: ToolCallDetail::Generic {
            tool_name: "Run schedule".into(),
            arguments_json:
                r#"{"DurationSeconds":300,"Prompt":"Check CI pipeline","TimerCondition":"any"}"#
                    .into(),
        },
        background_task: Some(orbit_protocol::BackgroundTaskInfo {
            task_id: Some("sess/task-5357".into()),
            label: Some("Timer: 5m, Prompt: Check CI pipeline".into()),
            log_path: None,
        }),
        step_descriptor: None,
        diff_files: Vec::new(),
        timestamp_ms: Some(1_000),
    }];

    let insights = derive_session_insights(&running_timer, Some("/repo"), Some(&cur), &[], &[]);
    assert_eq!(insights.background_tasks.len(), 1);
    let task = &insights.background_tasks[0];
    assert_eq!(task.kind, SessionBackgroundTaskKind::Timer);
    assert_eq!(task.title, "Timer · 5m · Check CI pipeline");
    assert_eq!(task.output_preview.as_deref(), Some("Check CI pipeline"));
    assert_eq!(task.subtitle, "5m · any");

    // When the timer completes, it clears cleanly from active background_tasks.
    let mut completed_timer = running_timer;
    completed_timer.push(TimelineItemView::ToolCall {
        seq: 11,
        turn_id: None,
        call_id: "call_sched_1".into(),
        status: ToolCallStatus::Completed,
        summary_title: "Run schedule".into(),
        detail: ToolCallDetail::Generic {
            tool_name: "schedule".into(),
            arguments_json: "{}".into(),
        },
        background_task: Some(orbit_protocol::BackgroundTaskInfo {
            task_id: Some("sess/task-5357".into()),
            label: Some("Timer: 5m".into()),
            log_path: None,
        }),
        step_descriptor: None,
        diff_files: Vec::new(),
        timestamp_ms: Some(301_000),
    });
    let idle = make_timer_card(false, "Idle");
    let settled_insights =
        derive_session_insights(&completed_timer, Some("/repo"), Some(&idle), &[], &[]);
    assert!(settled_insights.background_tasks.is_empty());
}

#[test]
fn closed_or_archived_agent_suppresses_stale_unresolved_permission_and_question_cards() {
    let mut items = vec![
        TimelineItemView::PermissionRequest {
            turn_id: None,
            seq: 1,
            request_id: "perm_stale".into(),
            title: "ls -la".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "shell".into(),
                arguments_json: "{}".into(),
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            resolved_decision: None,
            guardian_assessment: None,
            plan_approval: None,
            human_only: false,
            batch_eligible: false,
            safety_risk_level: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(1_000),
        },
        TimelineItemView::QuestionRequest {
            turn_id: None,
            seq: 2,
            request_id: "q_stale".into(),
            questions: vec![],
            resolved_answers: None,
            timestamp_ms: Some(1_100),
        },
    ];

    let closed_card = AgentCardView {
        agent_id: "ag_closed".into(),
        workspace_id: "ws_1".into(),
        cwd: "/repo".into(),
        title: "Closed".into(),
        provider: orbit_protocol::ProviderKind::Antigravity,
        provider_label: "Antigravity".into(),
        model: None,
        effort: None,
        fast_mode: false,
        mode: orbit_protocol::SessionMode::Default,
        status: orbit_protocol::AgentStatus::Closed,
        session_tier: orbit_protocol::SessionTier::Conversation,
        activity_state: orbit_protocol::AgentActivityState::Idle,
        foreground_phase: None,
        status_label: "Closed".into(),
        is_running: false,
        is_foreground_running: false,
        is_background_waiting: false,
        is_timer_waiting: false,
        is_async_work_running: false,
        is_session_in_flight: false,
        supports_fast_mode: false,
        is_awaiting_permission: false,
        has_background_tasks: false,
        has_armed_timers: false,
        has_running_subagents: false,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        attention: orbit_protocol::AttentionState::None,
        latest_seq: 2,
        seen_seq: 2,
        read_seq: 2,
        is_unread: false,
        created_at_rfc3339: None,
        last_human_prompt_at_rfc3339: None,
        updated_at_rfc3339: "2026-11-30T00:00:00Z".into(),
        parent_agent_id: None,
        parent_host_id: None,
        archived_at_rfc3339: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        queued_prompts: vec![],
        rejected_queue_ids: vec![],
        handle: Some("closed".into()),
        cluster_suggestion: None,
        worktree_branch: None,
        task_summary: None,
        labels: std::collections::HashMap::new(),
        is_pinned: false,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
    };

    let (perms, qs, plan, _, _) =
        collect_stage_auxiliary_state(&items, Some("/repo"), Some(&closed_card), &[], &[]);
    assert!(
        perms.is_empty(),
        "Closed session must not show stale pending permissions"
    );
    assert!(
        qs.is_empty(),
        "Closed session must not show stale pending questions"
    );
    assert!(plan.is_none());

    settle_timeline_items_for_finished_session(&mut items, ToolCallStatus::Failed);
    assert!(matches!(
        &items[0],
        TimelineItemView::PermissionRequest {
            resolved_decision: Some(dec),
            ..
        } if dec == "cancelled"
    ));
    assert!(matches!(
        &items[1],
        TimelineItemView::QuestionRequest {
            resolved_answers: Some(ans),
            ..
        } if ans.is_empty()
    ));
}

#[test]
fn tool_icon_kind_and_stage_turn_precomputed_verdicts_match_cross_platform_rules() {
    let mcp = describe_tool_detail(
        ToolCallStatus::Completed,
        "Query DB",
        &ToolCallDetail::Generic {
            tool_name: "mcp_ninedata_query".into(),
            arguments_json: "{\"sql\":\"select 1\"}".into(),
        },
        &[],
        None,
    );
    assert_eq!(mcp.icon_kind, ToolIconKind::Mcp);
    assert!(mcp.has_expandable_detail);

    let web = describe_tool_detail(
        ToolCallStatus::Completed,
        "search_web",
        &ToolCallDetail::Search {
            query: "rust napi".into(),
            scope: None,
        },
        &[],
        None,
    );
    assert_eq!(web.icon_kind, ToolIconKind::Web);

    let items = vec![
        TimelineItemView::UserPrompt {
            seq: 10,
            turn_id: Some("t1".into()),
            message_id: "u1".into(),
            text: "Hello".into(),
            display_text: "Hello".into(),
            slash_directive: None,
            badges: vec![],
            inferred_badges: vec![],
            blocks: vec![],
            timestamp_ms: Some(1_000),
        },
        TimelineItemView::AssistantMessage {
            seq: 12,
            turn_id: Some("t1".into()),
            item_id: "a1".into(),
            text: "  Final reply text  ".into(),
            streaming: false,
            blocks: vec![],
            timestamp_ms: Some(4_500),
        },
    ];
    let mut turns = process_timeline_turns_slice(&items, 0, 0, Some("/repo")).turns;
    assert_eq!(turns.len(), 1);
    let turn = turns.remove(0);
    assert!(turn.has_visible_body);
    assert_eq!(turn.fork_up_to_seq, Some(12));
    assert_eq!(turn.footer_reply_text.as_deref(), Some("Final reply text"));
    assert_eq!(turn.effective_work_duration_ms, Some(3_500));
    assert_eq!(resolve_active_turn_key(&[turn], None, &[], &[]), None);
}

#[test]
fn strip_workspace_prefix_handles_windows_paths_and_worktrees() {
    assert_eq!(
        strip_workspace_prefix(
            r"C:\Users\alice\workspace\my-app\src\main.rs",
            Some(r"C:\Users\alice\workspace\my-app"),
        ),
        "src/main.rs"
    );
    assert_eq!(
        strip_workspace_prefix(
            r"\\?\C:\Users\alice\workspace\my-app\src\lib.rs",
            Some(r"C:\Users\alice\workspace\my-app\"),
        ),
        "src/lib.rs"
    );
    assert_eq!(
        strip_workspace_prefix(
            r"C:\Users\alice\.orbit\worktrees\my-app-feat\apps\desktop\src\App.tsx",
            Some(r"C:\Users\alice\.orbit\worktrees\my-app-feat"),
        ),
        "apps/desktop/src/App.tsx"
    );
    assert_eq!(
        strip_workspace_prefix(
            r"src\components\App.tsx",
            Some(r"C:\Users\alice\workspace\my-app"),
        ),
        "src/components/App.tsx"
    );
}

#[test]
fn derive_session_insights_ignores_running_provider_subagents_when_parent_archived_closed_or_errored()
 {
    use chrono::Utc;
    use orbit_protocol::{AgentStatus, ProviderKind, SessionMode};

    let now = Utc::now();
    let ps_running = vec![ProviderSubagentDescriptor {
        subagent_id: "ps_stale_1".into(),
        parent_agent_id: "ag_parent".into(),
        parent_subagent_id: None,
        title: "Stale Researcher".into(),
        subtitle: Some("Investigating".into()),
        model: None,
        status: ProviderSubagentStatus::Running,
        created_at: now,
        updated_at: now,
    }];

    let make_parent = |status: AgentStatus, archived: bool| AgentCardView {
        agent_id: "ag_parent".into(),
        workspace_id: "ws_1".into(),
        cwd: r"C:\Users\alice\workspace\my-app".into(),
        title: "Parent".into(),
        provider: ProviderKind::Antigravity,
        provider_label: "Antigravity".into(),
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        status,
        session_tier: orbit_protocol::SessionTier::Conversation,
        activity_state: orbit_protocol::AgentActivityState::Idle,
        foreground_phase: None,
        status_label: "Idle".into(),
        is_running: false,
        is_foreground_running: false,
        is_background_waiting: false,
        is_timer_waiting: false,
        is_async_work_running: false,
        is_session_in_flight: false,
        supports_fast_mode: false,
        has_background_tasks: false,
        has_armed_timers: false,
        has_running_subagents: false,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        is_awaiting_permission: false,
        parent_agent_id: None,
        parent_host_id: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        attention: orbit_protocol::AttentionState::None,
        archived_at_rfc3339: archived.then(|| "2026-12-03T00:00:00Z".to_string()),
        labels: HashMap::new(),
        latest_seq: 10,
        created_at_rfc3339: None,
        last_human_prompt_at_rfc3339: None,
        updated_at_rfc3339: "2026-12-03T00:00:00Z".into(),
        is_pinned: false,
        seen_seq: 0,
        read_seq: 0,
        is_unread: false,
        queued_prompts: Vec::new(),
        rejected_queue_ids: Vec::new(),
        handle: None,
        cluster_suggestion: None,
        worktree_branch: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
    };

    for parent in [
        make_parent(AgentStatus::Idle, true),
        make_parent(AgentStatus::Closed, false),
        make_parent(
            AgentStatus::Error {
                message: "boom".into(),
                recoverable: true,
            },
            false,
        ),
    ] {
        let insights = derive_session_insights_borrowed::<TimelineItemView>(
            &[],
            Some(&parent.cwd),
            Some(&parent),
            &[],
            &ps_running,
        );
        assert!(
            insights
                .subagents
                .iter()
                .all(|s| s.status != ToolCallStatus::Running),
            "stale Running provider subagent must not spin when parent is archived/closed/errored"
        );
    }
}

#[test]
fn coalesces_consecutive_api_retry_notices_in_place_and_marks_recovery() {
    let mk_retry = |seq: u64, attempt: u32, level: &str| {
        crate::viewmodel::build_projected_notice_item(
            seq,
            None,
            level.to_string(),
            format!(
                "API error (attempt {attempt}): transport error (Unavailable, HTTP 503): No capacity available for model gemini-4-neon-xhigh on the server: UNAVAILABLE (code 503): No capacity available for model gemini-4-neon-xhigh on the server"
            ),
            Some((seq * 1000) as i64),
        )
    };

    // 1. Active unrecovered burst (legacy pre-upgrade history starting at attempt 4..8)
    let active_items = vec![
        make_simple_prompt(1, "Run repair"),
        make_read_tool_step(2),
        mk_retry(16, 4, "warning"),
        mk_retry(17, 5, "warning"),
        mk_retry(20, 6, "warning"),
        mk_retry(21, 7, "warning"),
        mk_retry(24, 8, "error"),
    ];
    let (turns_active, _, _, _) = process_timeline_for_stage(&active_items, Some("/repo"));
    let t_active = &turns_active[0];
    assert_eq!(t_active.notices.len(), 1);
    assert_eq!(t_active.fork_up_to_seq, Some(24));
    let notice_segs: Vec<_> = t_active
        .live_segments
        .iter()
        .filter_map(|s| match s {
            TurnLiveSegmentView::Notice { key, item } => Some((key.as_str(), item)),
            _ => None,
        })
        .collect();
    assert_eq!(notice_segs.len(), 1);
    assert_eq!(notice_segs[0].0, "notice-16");
    match notice_segs[0].1 {
        TimelineItemView::Notice {
            level,
            message,
            retry: Some(meta),
            ..
        } => {
            assert_eq!(level, "error");
            assert_eq!(meta.attempt, 8);
            assert_eq!(meta.merged_count, 5);
            assert!(!meta.recovered);
            assert_eq!(
                message,
                "API error (attempt 8): transport error (Unavailable, HTTP 503): No capacity available for model gemini-4-neon-xhigh on the server"
            );
        }
        other => panic!("expected coalesced retry notice, got {other:?}"),
    }

    // 2. Once forward progress follows, key stays `notice-16`, tone softens to warning, and `recovered = true`
    let mut recovered_items = active_items.clone();
    recovered_items.push(make_simple_reply(30, "Completed iteration.", false));
    let (turns_rec, _, _, _) = process_timeline_for_stage(&recovered_items, Some("/repo"));
    let t_rec = &turns_rec[0];
    assert_eq!(t_rec.notices.len(), 1);
    let rec_seg = t_rec
        .live_segments
        .iter()
        .find_map(|s| match s {
            TurnLiveSegmentView::Notice { key, item } => Some((key.as_str(), item)),
            _ => None,
        })
        .expect("recovered notice segment");
    assert_eq!(rec_seg.0, "notice-16");
    match rec_seg.1 {
        TimelineItemView::Notice {
            level,
            message,
            retry: Some(meta),
            ..
        } => {
            assert_eq!(level, "warning");
            assert!(meta.recovered);
            assert_eq!(meta.attempt, 8);
            assert!(message.starts_with("API error (recovered after 8 retries): "));
        }
        other => panic!("expected recovered retry notice, got {other:?}"),
    }

    // 3. Two distinct bursts separated by real tool work remain two distinct segments
    let two_bursts = vec![
        make_simple_prompt(1, "Two bursts"),
        mk_retry(2, 1, "warning"),
        mk_retry(3, 2, "warning"),
        make_read_tool_step(4),
        mk_retry(5, 1, "warning"),
    ];
    let (turns_two, _, _, _) = process_timeline_for_stage(&two_bursts, Some("/repo"));
    assert_eq!(turns_two[0].notices.len(), 2);
}

#[test]
fn display_segments_suppress_hidden_wakeups_dedup_consecutive_and_rejoin_step_groups() {
    let items = vec![
        make_simple_prompt(1, "Run checks"),
        make_read_tool_step(2),
        TimelineItemView::Notice {
            seq: 3,
            turn_id: None,
            level: "wakeup".into(),
            message: "Waiting for background task".into(),
            retry: None,
            timestamp_ms: Some(1_100),
        },
        TimelineItemView::Notice {
            seq: 4,
            turn_id: None,
            level: "wakeup".into(),
            message: "Resumed from background task".into(),
            retry: None,
            timestamp_ms: Some(1_200),
        },
        make_read_tool_step(5),
        TimelineItemView::Notice {
            seq: 6,
            turn_id: None,
            level: "wakeup".into(),
            message: "Waking up from schedule".into(),
            retry: None,
            timestamp_ms: Some(1_800),
        },
        TimelineItemView::Notice {
            seq: 7,
            turn_id: None,
            level: "wakeup".into(),
            message: "Waking up from schedule".into(),
            retry: None,
            timestamp_ms: Some(1_900),
        },
        TimelineItemView::AssistantMessage {
            seq: 8,
            turn_id: None,
            item_id: "m1".into(),
            text: "All green.".into(),
            streaming: false,
            blocks: Vec::new(),
            timestamp_ms: Some(2_500),
        },
    ];
    let (turns, _, _, _) = process_timeline_for_stage(&items, Some("/repo"));
    assert_eq!(turns.len(), 1);
    let disp = turns[0]
        .display_segments
        .as_ref()
        .expect("display_segments populated when hidden wakeups stripped");
    assert_eq!(
        disp.len(),
        3,
        "adjacent step groups rejoined across hidden wakeups and duplicate visible wakeups collapsed"
    );
    assert!(matches!(&disp[0], TurnLiveSegmentView::StepGroup { items, .. } if items.len() == 2));
    assert!(matches!(
        &disp[1],
        TurnLiveSegmentView::Wakeup { label, .. } if label == "Waking up from schedule"
    ));
    assert!(matches!(
        &disp[2],
        TurnLiveSegmentView::AssistantMessage { .. }
    ));
    // A turn with ONLY hidden wakeups between step groups becomes worked-only foldable.
    let hidden_only_items = vec![
        make_simple_prompt(10, "Hidden only"),
        make_read_tool_step(11),
        TimelineItemView::Notice {
            seq: 12,
            turn_id: None,
            level: "wakeup".into(),
            message: "Resumed from background task".into(),
            retry: None,
            timestamp_ms: Some(1_200),
        },
        make_read_tool_step(13),
        TimelineItemView::AssistantMessage {
            seq: 14,
            turn_id: None,
            item_id: "m2".into(),
            text: "Done.".into(),
            streaming: false,
            blocks: Vec::new(),
            timestamp_ms: Some(2_500),
        },
    ];
    let (turns_hidden, _, _, _) = process_timeline_for_stage(&hidden_only_items, Some("/repo"));
    assert!(
        turns_hidden[0]
            .fold_hint
            .as_ref()
            .is_some_and(|h| h.is_worked_only_foldable),
        "fold_hint reflects hidden-wakeup removal"
    );
    assert!(is_hidden_wakeup_label("已从后台任务恢复 (build)"));
    assert!(is_hidden_wakeup_label("バックグラウンドタスクから再開"));
    assert!(is_waiting_wakeup_label("Waiting for: build"));
    assert!(is_waiting_wakeup_label("Waiting for..."));
    assert!(!is_waiting_wakeup_label("Waiting forever"));
    assert!(!is_hidden_wakeup_label("Waking up from schedule"));

    // Verify assign_subagent_entry_avatars is invariant under status reordering
    // even when entries share colliding seeds.
    let mk_entry = |id: &str| SessionSubagentEntryView {
        id: id.into(),
        role: "Worker".into(),
        prompt_preview: String::new(),
        status: ToolCallStatus::Running,
        child_agent_id: Some("hello".into()),
        provider_subagent_id: None,
        last_seq: 1,
        host_id: None,
        host_name: None,
        parent_agent_id: None,
        parent_host_id: None,
        depth: 1,
        lineage: Vec::new(),
        avatar_slug: None,
        provider: None,
        model: None,
        updated_at_ms: None,
    };
    let mut order_ab = vec![mk_entry("call_a"), mk_entry("call_b")];
    assign_subagent_entry_avatars(&mut order_ab);
    let mut order_ba = vec![mk_entry("call_b"), mk_entry("call_a")];
    assign_subagent_entry_avatars(&mut order_ba);
    assert_eq!(order_ab[0].avatar_slug, order_ba[1].avatar_slug);
    assert_eq!(order_ab[1].avatar_slug, order_ba[0].avatar_slug);
    assert_ne!(order_ab[0].avatar_slug, order_ab[1].avatar_slug);
}

#[test]
fn stage_stall_level_uses_unified_30s_and_90s_thresholds() {
    let now = 200_000;
    assert_eq!(
        compute_stage_stall_level(false, false, Some(now - 100_000), Some(now - 100_000), now),
        StageStallLevel::None
    );
    assert_eq!(
        compute_stage_stall_level(true, true, Some(now - 100_000), Some(now - 100_000), now),
        StageStallLevel::None
    );
    assert_eq!(
        compute_stage_stall_level(true, false, Some(now - 29_999), Some(now - 29_999), now),
        StageStallLevel::None
    );
    assert_eq!(
        compute_stage_stall_level(true, false, Some(now - 30_000), Some(now - 30_000), now),
        StageStallLevel::Soft
    );
    assert_eq!(
        compute_stage_stall_level(true, false, Some(now - 90_000), Some(now - 90_000), now),
        StageStallLevel::Hard
    );
    // Active thinking pings keep latest_activity fresh while visible progress lags >= 90s.
    assert_eq!(
        compute_stage_stall_level(true, false, Some(now - 1_000), Some(now - 95_000), now),
        StageStallLevel::Hard
    );
}

#[test]
fn managed_subagents_with_pending_async_work_stay_running_in_session_insights() {
    use orbit_protocol::AgentStatus;
    let mk_card = |agent_id: &str,
                   parent_id: Option<&str>,
                   status: AgentStatus,
                   status_label: &str| AgentCardView {
        agent_id: agent_id.into(),
        workspace_id: "ws_1".into(),
        cwd: "/repo".into(),
        title: agent_id.into(),
        provider: orbit_protocol::ProviderKind::ClaudeCode,
        provider_label: "Claude Code".into(),
        model: None,
        effort: None,
        fast_mode: false,
        mode: orbit_protocol::SessionMode::AcceptEdits,
        status,
        session_tier: orbit_protocol::SessionTier::Conversation,
        activity_state: orbit_protocol::AgentActivityState::Idle,
        foreground_phase: None,
        status_label: status_label.into(),
        is_running: false,
        is_foreground_running: false,
        is_background_waiting: false,
        is_timer_waiting: false,
        is_async_work_running: false,
        is_session_in_flight: false,
        supports_fast_mode: false,
        has_background_tasks: false,
        has_armed_timers: false,
        has_running_subagents: false,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        is_awaiting_permission: false,
        parent_agent_id: parent_id.map(ToOwned::to_owned),
        parent_host_id: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        attention: orbit_protocol::AttentionState::None,
        archived_at_rfc3339: None,
        labels: std::collections::HashMap::new(),
        latest_seq: 12,
        created_at_rfc3339: None,
        last_human_prompt_at_rfc3339: None,
        updated_at_rfc3339: "2026-12-03T00:00:00Z".into(),
        is_pinned: false,
        seen_seq: 0,
        read_seq: 0,
        is_unread: false,
        queued_prompts: Vec::new(),
        rejected_queue_ids: Vec::new(),
        handle: None,
        cluster_suggestion: None,
        worktree_branch: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
    };

    let mut parent = mk_card("ag_parent", None, AgentStatus::Idle, "Idle");
    parent.has_running_subagents = true;
    parent.has_pending_async_work = true;

    let mut bg_child = mk_card(
        "ag_child_bg",
        Some("ag_parent"),
        AgentStatus::Waiting {
            turn_id: Some("t_bg".into()),
            waiting_on: orbit_protocol::AgentWaitingSummary {
                background_tasks: 1,
                ..Default::default()
            },
        },
        "Waiting (cargo test fail_fast)",
    );
    bg_child.is_background_waiting = true;
    bg_child.has_background_tasks = true;
    bg_child.has_pending_async_work = true;

    let mut timer_child = mk_card(
        "ag_child_timer",
        Some("ag_parent"),
        AgentStatus::Idle,
        "Idle",
    );
    timer_child.has_armed_timers = true;
    timer_child.has_pending_async_work = true;

    let mut grace_child = mk_card(
        "ag_child_grace",
        Some("ag_parent"),
        AgentStatus::Idle,
        "Idle",
    );
    grace_child.has_pending_async_work = true;

    let mut err_timer_child = mk_card(
        "ag_child_err",
        Some("ag_parent"),
        AgentStatus::Error {
            message: "boom".into(),
            recoverable: true,
        },
        "Error",
    );
    err_timer_child.has_armed_timers = true;

    let settled_child = mk_card(
        "ag_child_done",
        Some("ag_parent"),
        AgentStatus::Idle,
        "Idle",
    );

    let host_agents = vec![
        parent.clone(),
        bg_child,
        timer_child,
        grace_child,
        err_timer_child,
        settled_child,
    ];
    let mut insights = derive_session_insights_borrowed::<TimelineItemView>(
        &[],
        Some(&parent.cwd),
        Some(&parent),
        &host_agents,
        &[],
    );
    let fleet_nodes: Vec<FleetAgentNodeRef> = host_agents
        .iter()
        .cloned()
        .map(|agent| FleetAgentNodeRef {
            host_id: "h1".into(),
            host_name: "Host 1".into(),
            agent,
        })
        .collect();
    insights.apply_fleet_subagent_lineage("h1", "ag_parent", "Parent", &fleet_nodes);

    let by_id: std::collections::HashMap<String, ToolCallStatus> = insights
        .subagents
        .into_iter()
        .map(|s| (s.id, s.status))
        .collect();
    assert_eq!(by_id.get("ag_child_bg"), Some(&ToolCallStatus::Running));
    assert_eq!(by_id.get("ag_child_timer"), Some(&ToolCallStatus::Running));
    assert_eq!(by_id.get("ag_child_grace"), Some(&ToolCallStatus::Running));
    assert_eq!(by_id.get("ag_child_err"), Some(&ToolCallStatus::Failed));
    assert_eq!(by_id.get("ag_child_done"), Some(&ToolCallStatus::Completed));
}

#[test]
fn duplicate_call_id_upgrade_and_timer_waiting_parent_settle_unbound_subagents() {
    let mut parent = AgentCardView {
        agent_id: "ag_parent".into(),
        workspace_id: "ws_1".into(),
        cwd: "/repo".into(),
        title: "Parent".into(),
        provider: orbit_protocol::ProviderKind::Antigravity,
        provider_label: "Antigravity".into(),
        model: None,
        effort: None,
        fast_mode: false,
        mode: orbit_protocol::SessionMode::Default,
        status: orbit_protocol::AgentStatus::Waiting {
            turn_id: Some("bgwait_timer".into()),
            waiting_on: orbit_protocol::AgentWaitingSummary {
                timers: 1,
                ..Default::default()
            },
        },
        session_tier: orbit_protocol::SessionTier::Conversation,
        activity_state: orbit_protocol::AgentActivityState::Idle,
        foreground_phase: None,
        status_label: "Waiting".into(),
        is_running: true,
        is_foreground_running: false,
        is_background_waiting: true,
        is_timer_waiting: false,
        is_async_work_running: false,
        is_session_in_flight: false,
        supports_fast_mode: false,
        has_background_tasks: false,
        has_armed_timers: true,
        has_running_subagents: false,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        is_awaiting_permission: false,
        parent_agent_id: None,
        parent_host_id: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        attention: orbit_protocol::AttentionState::None,
        archived_at_rfc3339: None,
        labels: std::collections::HashMap::new(),
        latest_seq: 10,
        created_at_rfc3339: None,
        last_human_prompt_at_rfc3339: None,
        updated_at_rfc3339: "2026-01-01T00:00:00Z".into(),
        is_pinned: false,
        seen_seq: 0,
        read_seq: 0,
        is_unread: false,
        queued_prompts: Vec::new(),
        rejected_queue_ids: Vec::new(),
        handle: None,
        cluster_suggestion: None,
        worktree_branch: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
    };
    let child_archived = AgentCardView {
        agent_id: "ag_r2".into(),
        status: orbit_protocol::AgentStatus::Idle,
        session_tier: orbit_protocol::SessionTier::Conversation,
        activity_state: orbit_protocol::AgentActivityState::Idle,
        foreground_phase: None,
        status_label: "Idle".into(),
        is_running: false,
        is_background_waiting: false,
        is_timer_waiting: false,
        is_async_work_running: false,
        is_session_in_flight: false,
        has_armed_timers: false,
        parent_agent_id: Some("ag_parent".into()),
        archived_at_rfc3339: Some("2026-01-01T00:01:00Z".into()),
        ..parent.clone()
    };
    let mut t1 = make_tool(
        1,
        ToolCallStatus::Running,
        "Debate R2",
        ToolCallDetail::Subagent {
            role: "Codex Debate R2".into(),
            prompt_preview: "Run R2".into(),
            child_agent_id: None,
            provider: None,
            model: None,
            error_preview: None,
        },
        Vec::new(),
        1_000,
    );
    if let TimelineItemView::ToolCall {
        ref mut call_id, ..
    } = t1
    {
        *call_id = "call_r2".into();
    }
    let mut t2 = make_tool(
        2,
        ToolCallStatus::Completed,
        "Debate R2",
        ToolCallDetail::Subagent {
            role: "Codex Debate R2".into(),
            prompt_preview: "Run R2".into(),
            child_agent_id: Some("ag_r2".into()),
            provider: None,
            model: None,
            error_preview: None,
        },
        Vec::new(),
        2_000,
    );
    if let TimelineItemView::ToolCall {
        ref mut call_id, ..
    } = t2
    {
        *call_id = "call_r2".into();
    }
    let mut t_orphan = make_tool(
        3,
        ToolCallStatus::Running,
        "Ghost call",
        ToolCallDetail::Subagent {
            role: "Ghost".into(),
            prompt_preview: "Orphan".into(),
            child_agent_id: None,
            provider: None,
            model: None,
            error_preview: None,
        },
        Vec::new(),
        3_000,
    );
    if let TimelineItemView::ToolCall {
        ref mut call_id, ..
    } = t_orphan
    {
        *call_id = "call_orphan".into();
    }
    let norm_items = vec![t1, t2, t_orphan];

    let mut insights = derive_session_insights_borrowed::<TimelineItemView>(
        &norm_items,
        Some("/repo"),
        Some(&parent),
        &[parent.clone(), child_archived.clone()],
        &[],
    );
    // Duplicate call_r2 collapsed to 1 entry + orphan `call_orphan` settled to Completed
    assert_eq!(insights.subagents.len(), 2);
    assert!(
        insights
            .subagents
            .iter()
            .all(|s| s.status == ToolCallStatus::Completed)
    );

    parent.has_running_subagents = false;
    let fleet_nodes = vec![
        FleetAgentNodeRef {
            host_id: "h1".into(),
            host_name: "Host".into(),
            agent: parent.clone(),
        },
        FleetAgentNodeRef {
            host_id: "h1".into(),
            host_name: "Host".into(),
            agent: child_archived,
        },
    ];
    insights.apply_fleet_subagent_lineage("h1", "ag_parent", "Parent", &fleet_nodes);
    assert!(
        insights
            .subagents
            .iter()
            .all(|s| s.status != ToolCallStatus::Running)
    );
}

#[test]
fn barrier_wait_step_descriptor_and_turn_fold_hint() {
    let single = make_tool(
        1,
        ToolCallStatus::Running,
        "Orbit agent",
        ToolCallDetail::Generic {
            tool_name: "mcp__orbit__orbit_agent".into(),
            arguments_json: r#"{"action":"wait","agent_ids":["ag_1"]}"#.into(),
        },
        Vec::new(),
        1_000,
    );
    let desc_single = describe_tool_step(&single, None).expect("descriptor");
    assert_eq!(desc_single.verb, "Waiting for subagent");
    assert_eq!(desc_single.icon_kind, ToolIconKind::Subagent);

    let multi = make_tool(
        2,
        ToolCallStatus::Completed,
        "Orbit agent",
        ToolCallDetail::Generic {
            tool_name: "mcp__orbit__orbit_agent".into(),
            arguments_json: r#"{"action":"wait","agent_ids":["ag_1","ag_2","ag_3"]}"#.into(),
        },
        Vec::new(),
        2_000,
    );
    let desc_multi = describe_tool_step(&multi, None).expect("descriptor");
    assert_eq!(desc_multi.verb, "Waited for 3 subagents");
    assert_eq!(desc_multi.icon_kind, ToolIconKind::Subagent);

    let turn = vec![
        make_simple_prompt(1, "Analyze in parallel"),
        multi,
        TimelineItemView::AssistantMessage {
            seq: 3,
            turn_id: None,
            item_id: "am_3".into(),
            text: "All 3 workers agreed on the plan.".into(),
            blocks: Vec::new(),
            streaming: false,
            timestamp_ms: Some(3_000),
        },
    ];
    let (turns, _, _, _) = process_timeline_for_stage(&turn, Some("/repo"));
    assert!(
        turns[0]
            .fold_hint
            .as_ref()
            .expect("fold hint")
            .is_worked_only_foldable
    );
}

#[test]
fn trailing_activity_started_at_ms_never_anchors_to_19h_old_tail_slice_or_prior_wakeup() {
    let t_19h_ago = 1_700_000_000_000i64;
    let t_now = t_19h_ago + 19 * 3600 * 1000 + 25 * 60 * 1000;

    // 1. Tail-window sliced turn (NO user_prompt / agent_message opener): first body item is
    //    19h ago, latest reply is now -> trailing_activity_started_at_ms MUST anchor to `t_now`,
    //    NOT `t_19h_ago`!
    let sliced_items = vec![
        TimelineItemView::AssistantMessage {
            seq: 500,
            turn_id: Some("t_old".into()),
            item_id: "am_old".into(),
            text: "19 hours ago".into(),
            blocks: Vec::new(),
            streaming: false,
            timestamp_ms: Some(t_19h_ago),
        },
        TimelineItemView::AssistantMessage {
            seq: 800,
            turn_id: Some("t_now".into()),
            item_id: "am_now".into(),
            text: "Latest patrol report".into(),
            blocks: Vec::new(),
            streaming: false,
            timestamp_ms: Some(t_now),
        },
    ];
    let (sliced_turns, _, _, _) = process_timeline_for_stage(&sliced_items, Some("/repo"));
    assert_eq!(sliced_turns.len(), 1);
    assert_eq!(sliced_turns[0].started_at_ms, Some(t_19h_ago));
    assert_eq!(
        sliced_turns[0].trailing_activity_started_at_ms,
        Some(t_now),
        "tail-sliced turn without prompt opener MUST NOT anchor trailing Thinking… to 19h-old first item"
    );

    // 2. Prompted turn with prior settled reply -> trailing anchor advances to latest activity.
    let mut p1 = make_simple_prompt(1, "Start patrol");
    if let TimelineItemView::UserPrompt {
        ref mut timestamp_ms,
        ..
    } = p1
    {
        *timestamp_ms = Some(t_19h_ago);
    }
    let multi_reply = vec![
        p1,
        TimelineItemView::AssistantMessage {
            seq: 2,
            turn_id: Some("t1".into()),
            item_id: "am_1".into(),
            text: "First update".into(),
            blocks: Vec::new(),
            streaming: false,
            timestamp_ms: Some(t_now),
        },
    ];
    let (multi_turns, _, _, _) = process_timeline_for_stage(&multi_reply, Some("/repo"));
    assert_eq!(multi_turns[0].trailing_activity_started_at_ms, Some(t_now));

    // 3. Clean fresh prompt turn (no prior settled reply/wakeup) -> preserves exact prompt start!
    let mut p_fresh = make_simple_prompt(1, "Analyze now");
    if let TimelineItemView::UserPrompt {
        ref mut timestamp_ms,
        ..
    } = p_fresh
    {
        *timestamp_ms = Some(t_now);
    }
    let fresh_prompt = vec![p_fresh];
    let (fresh_turns, _, _, _) = process_timeline_for_stage(&fresh_prompt, Some("/repo"));
    assert_eq!(fresh_turns[0].trailing_activity_started_at_ms, Some(t_now));
}

#[test]
fn failed_subagent_tool_call_projects_target_provider_model_and_timestamp_into_insights() {
    let ts_ms: i64 = 1_796_892_000_000;
    let items = vec![make_tool(
        10,
        ToolCallStatus::Failed,
        "[Codex-Astra] FLUX 3 Audit",
        ToolCallDetail::Subagent {
            child_agent_id: None,
            role: "[Codex-Astra] FLUX 3 Audit".into(),
            prompt_preview: String::new(),
            provider: Some(orbit_protocol::ProviderKind::Codex),
            model: Some("gpt-5.4".into()),
            error_preview: Some("remote host offline".into()),
        },
        Vec::new(),
        ts_ms,
    )];
    let insights = derive_session_insights(&items, Some("/repo"), None, &[], &[]);
    assert_eq!(insights.subagents.len(), 1);
    let entry = &insights.subagents[0];
    assert_eq!(entry.provider, Some(orbit_protocol::ProviderKind::Codex));
    assert_eq!(entry.model.as_deref(), Some("gpt-5.4"));
    assert_eq!(entry.updated_at_ms, Some(ts_ms));
    assert_eq!(entry.prompt_preview, "remote host offline");
}

#[test]
fn coalesced_display_segments_clear_has_following_content_after_trailing_hidden_agent_message() {
    let items = vec![
        make_simple_prompt(1, "Run multiple subagents"),
        make_tool(
            2,
            ToolCallStatus::Running,
            "Spawn worker",
            ToolCallDetail::Subagent {
                child_agent_id: Some("ag_child_1".into()),
                role: "Auditor".into(),
                prompt_preview: "Inspect".into(),
                provider: None,
                model: None,
                error_preview: None,
            },
            Vec::new(),
            2_000,
        ),
        TimelineItemView::AgentMessage {
            turn_id: None,
            seq: 3,
            message_id: "am_finish_1".into(),
            kind: AgentMessageKind::FinishNotification,
            source_agent_id: Some("ag_child_1".into()),
            source_host_id: None,
            source_title: Some("Auditor".into()),
            event: Some("finished".into()),
            display_source_agent_id: None,
            display_source_host_id: None,
            display_source_title: None,
            display_event: None,
            text: "Child finished".into(),
            permission_context: None,
            delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Settled),
            delivery_turn_id: None,
            blocking_turn_id: None,
            queued_at_ms: None,
            dispatched_at_ms: None,
            settled_at_ms: Some(3_000),
            visibility: AgentMessageVisibility::Hidden,
            clean_text: None,
            blocks: Vec::new(),
            timestamp_ms: Some(3_000),
        },
    ];

    let (turns, _, _, _) = process_timeline_for_stage(&items, Some("/repo"));
    assert_eq!(turns.len(), 1);
    let display = turns[0]
        .display_segments
        .as_ref()
        .expect("hidden AgentMessage must produce coalesced display_segments");
    assert_eq!(display.len(), 1);
    match &display[0] {
        TurnLiveSegmentView::StepGroup {
            has_following_content,
            ..
        } => {
            assert!(
                !*has_following_content,
                "trailing StepGroup after stripped hidden AgentMessage must have has_following_content=false"
            );
        }
        other => panic!("expected trailing StepGroup, got {other:?}"),
    }
}

#[test]
fn resolved_permission_at_step_group_tail_does_not_regress_live_status_to_working() {
    let items = vec![
        make_tool(
            1,
            ToolCallStatus::Completed,
            "Read Cargo.toml",
            ToolCallDetail::FileRead {
                path: "/repo/Cargo.toml".into(),
                start_line: None,
                end_line: None,
            },
            Vec::new(),
            1_000,
        ),
        TimelineItemView::PermissionRequest {
            seq: 2,
            turn_id: None,
            request_id: "perm_1".into(),
            title: "Run cargo test".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test".into(),
                cwd: Some("/repo".into()),
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            guardian_assessment: None,
            plan_approval: None,
            human_only: false,
            batch_eligible: false,
            safety_risk_level: None,
            resolved_decision: Some("allow".into()),
            diff_files: Vec::new(),
            timestamp_ms: Some(2_000),
        },
    ];
    let summary = super::tool_describe::summarize_work_items(&items, None);
    assert_eq!(summary.live_label, "Reading Cargo.toml…");
    assert_ne!(summary.live_label, "Working…");

    // Standalone resolved permission falls back to Thinking… instead of generic Working…
    let standalone = super::tool_describe::summarize_work_items(&items[1..], None);
    assert_eq!(standalone.live_label, "Thinking…");
}

#[test]
fn primary_conversation_hides_peer_messages_inline_and_coalesces_adjacent_work() {
    let primary_ctx = super::AgentMessageRenderContext {
        session_kind: orbit_protocol::AgentMessageSessionKind::PrimaryConversation,
        routed_by_agent_id: Some("ag_router".into()),
        personal_router_ids: vec!["ag_router".into()],
    };
    let delegated_ctx = super::AgentMessageRenderContext::delegated();

    // 1. Primary conversation suppresses peer_message and non-router follow-ups, while keeping
    //    initial_prompt, workspace_broadcast, external triggers, and Personal Router directives.
    let (peer_vis, peer_clean) = super::classify_agent_message_in_session(
        AgentMessageKind::DirectMessage,
        "后端对齐：PlatformBridge.V3Repo",
        Some("peer_message"),
        Some("ag_p2_backend"),
        Some("@p2-backend"),
        false,
        &primary_ctx,
    );
    assert_eq!(peer_vis, AgentMessageVisibility::Hidden);
    assert_eq!(
        peer_clean.as_deref(),
        Some("后端对齐：PlatformBridge.V3Repo")
    );

    let (non_router_vis, _) = super::classify_agent_message_in_session(
        AgentMessageKind::DirectMessage,
        "Worker ping",
        None,
        Some("ag_p2_worker"),
        Some("@p2-worker"),
        false,
        &primary_ctx,
    );
    assert_eq!(non_router_vis, AgentMessageVisibility::Hidden);

    for (event, src_id, src_title) in [
        (
            Some("initial_prompt"),
            Some("ag_router"),
            Some("Personal Router"),
        ),
        (
            Some("workspace_broadcast"),
            Some("ag_lead"),
            Some("Workspace @all"),
        ),
        (Some("push"), None, Some("GitHub Trigger: CI")),
        (None, Some("ag_router"), Some("Custom Router Title")),
    ] {
        let (vis, _) = super::classify_agent_message_in_session(
            AgentMessageKind::DirectMessage,
            "Important directive",
            event,
            src_id,
            src_title,
            false,
            &primary_ctx,
        );
        assert_eq!(
            vis,
            AgentMessageVisibility::DirectPromptBubble,
            "primary conversation must preserve ({event:?}, {src_id:?}, {src_title:?})"
        );
    }

    // Delegated subagent keeps peer_message visible when inspecting the worker.
    let (sub_peer_vis, _) = super::classify_agent_message_in_session(
        AgentMessageKind::DirectMessage,
        "Please fix go.mod",
        Some("peer_message"),
        Some("ag_p2_backend"),
        Some("@p2-backend"),
        false,
        &delegated_ctx,
    );
    assert_eq!(sub_peer_vis, AgentMessageVisibility::DirectPromptBubble);

    // 2. Hidden peer messages arriving after a settled human turn stay inline inside the open turn,
    //    vanish from display_segments, rejoin split StepGroups, and omit outline prompts.
    let items = vec![
        TimelineItemView::UserPrompt {
            seq: 1,
            turn_id: Some("t1".into()),
            message_id: "u1".into(),
            text: "Build Foundry V3".into(),
            display_text: "Build Foundry V3".into(),
            slash_directive: None,
            badges: Vec::new(),
            inferred_badges: Vec::new(),
            blocks: Vec::new(),
            timestamp_ms: Some(1_000),
        },
        make_tool(
            2,
            ToolCallStatus::Completed,
            "Read repo",
            ToolCallDetail::FileRead {
                path: "/repo/a.go".into(),
                start_line: None,
                end_line: None,
            },
            Vec::new(),
            2_000,
        ),
        TimelineItemView::AgentMessage {
            seq: 3,
            turn_id: Some("t_peer_1".into()),
            message_id: "pm_1".into(),
            kind: AgentMessageKind::DirectMessage,
            source_agent_id: Some("ag_p2_backend".into()),
            source_host_id: Some("devbox".into()),
            source_title: Some("@p2-backend".into()),
            event: Some("peer_message".into()),
            display_source_agent_id: Some("ag_p2_backend".into()),
            display_source_host_id: Some("devbox".into()),
            display_source_title: Some("@p2-backend".into()),
            display_event: Some("peer_message".into()),
            text: "后端对齐：V3Repo".into(),
            permission_context: None,
            delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Settled),
            delivery_turn_id: Some("t_peer_1".into()),
            blocking_turn_id: None,
            queued_at_ms: None,
            dispatched_at_ms: Some(3_000),
            settled_at_ms: Some(3_100),
            visibility: AgentMessageVisibility::Hidden,
            clean_text: Some("后端对齐：V3Repo".into()),
            blocks: Vec::new(),
            timestamp_ms: Some(3_000),
        },
        make_tool(
            4,
            ToolCallStatus::Completed,
            "Edit repo",
            ToolCallDetail::FileEdit {
                path: "/repo/b.go".into(),
                unified_diff: Some(String::new()),
            },
            Vec::new(),
            4_000,
        ),
        TimelineItemView::AssistantMessage {
            seq: 5,
            turn_id: Some("t_peer_1".into()),
            item_id: "a1".into(),
            text: "All aligned.".into(),
            streaming: false,
            blocks: Vec::new(),
            timestamp_ms: Some(5_000),
        },
    ];

    let (turns, _, _, _) = process_timeline_for_stage(&items, Some("/repo"));
    let insights = derive_session_insights(&items, Some("/repo"), None, &[], &[]);
    assert_eq!(
        turns.len(),
        1,
        "hidden peer_message must stay inline instead of splitting into a new turn"
    );
    let display = turns[0]
        .display_segments
        .as_deref()
        .expect("display_segments should strip hidden peer_message");
    assert_eq!(
        display.len(),
        2,
        "adjacent StepGroups must coalesce across hidden peer_message"
    );
    assert!(matches!(
        &display[0],
        TurnLiveSegmentView::StepGroup { items, .. } if items.len() == 2
    ));
    assert!(matches!(
        &display[1],
        TurnLiveSegmentView::AssistantMessage { .. }
    ));
    assert_eq!(
        insights
            .outline_prompts
            .iter()
            .map(|p| p.seq)
            .collect::<Vec<_>>(),
        vec![1],
        "hidden peer_message must not create an outline rail anchor"
    );
}

#[test]
fn stage_turn_clone_modes_strip_redundant_projections_without_losing_metadata() {
    let items = vec![
        TimelineItemView::UserPrompt {
            seq: 1,
            turn_id: Some("t1".into()),
            message_id: "p1".into(),
            text: "Explain the build".into(),
            display_text: "Explain the build".into(),
            slash_directive: None,
            badges: Vec::new(),
            inferred_badges: Vec::new(),
            blocks: Vec::new(),
            timestamp_ms: Some(1_000),
        },
        make_tool(
            2,
            ToolCallStatus::Completed,
            "Ran cargo check",
            ToolCallDetail::Shell {
                command: "cargo check".into(),
                cwd: Some("/repo".into()),
                exit_code: Some(0),
                output_preview: Some("Finished".into()),
            },
            Vec::new(),
            2_000,
        ),
        TimelineItemView::AssistantMessage {
            seq: 3,
            turn_id: Some("t1".into()),
            item_id: "a1".into(),
            text: "Build succeeded.".into(),
            streaming: false,
            blocks: crate::render::parse_markdown_blocks("Build **succeeded**.", false),
            timestamp_ms: Some(3_500),
        },
    ];

    let (turns, _, _, _) = process_timeline_for_stage(&items, Some("/repo"));
    assert_eq!(turns.len(), 1);
    let base = &turns[0];
    assert_eq!(base.folded_steps.len(), 1);
    assert!(base.terminal_reply.is_some());

    let full = base.clone_indexed_with_mode(7, StageTurnCloneMode::Full);
    assert_eq!(full.turn_index, 7);
    assert_eq!(full.folded_steps.len(), 1);
    assert!(matches!(
        full.terminal_reply.as_ref(),
        Some(TimelineItemView::AssistantMessage { blocks, .. }) if !blocks.is_empty()
    ));

    let desktop = base.clone_indexed_with_mode(7, StageTurnCloneMode::DesktopSegmented);
    assert_eq!(desktop.turn_index, 7);
    assert!(
        desktop.folded_steps.is_empty(),
        "DesktopSegmented must omit duplicate folded_steps"
    );
    match desktop.terminal_reply.as_ref() {
        Some(TimelineItemView::AssistantMessage {
            seq,
            text,
            blocks,
            timestamp_ms,
            ..
        }) => {
            assert_eq!(*seq, 3);
            assert_eq!(text, "Build succeeded.");
            assert_eq!(*timestamp_ms, Some(3_500));
            assert!(
                blocks.is_empty(),
                "DesktopSegmented must strip duplicate RichBlockView AST from terminal_reply"
            );
        }
        other => panic!("expected metadata-only terminal_reply, got {other:?}"),
    }
    assert_eq!(desktop.live_segments.len(), 2);

    let mobile = base.clone_indexed_with_mode(7, StageTurnCloneMode::MobileSegmented);
    assert_eq!(mobile.turn_index, 7);
    assert!(mobile.folded_steps.is_empty());
    assert!(mobile.terminal_reply.is_none());
    assert_eq!(mobile.live_segments.len(), 2);

    // Tail-patched deltas must respect mode-specific terminal_reply preservation too.
    let patched_desktop =
        base.clone_tail_patched_with_mode(7, 1, None, true, StageTurnCloneMode::DesktopSegmented);
    assert!(matches!(
        patched_desktop.terminal_reply.as_ref(),
        Some(TimelineItemView::AssistantMessage { seq: 3, blocks, .. }) if blocks.is_empty()
    ));
    let patched_full =
        base.clone_tail_patched_with_mode(7, 1, None, true, StageTurnCloneMode::Full);
    assert!(matches!(
        patched_full.terminal_reply.as_ref(),
        Some(TimelineItemView::AssistantMessage { blocks, .. }) if !blocks.is_empty()
    ));
    let patched_mobile =
        base.clone_tail_patched_with_mode(7, 1, None, true, StageTurnCloneMode::MobileSegmented);
    assert!(patched_mobile.terminal_reply.is_none());
}

#[test]
fn single_tool_failure_marks_work_summary_clause_failed() {
    let failed_shell = make_tool(
        1,
        ToolCallStatus::Failed,
        "Run command",
        ToolCallDetail::Shell {
            command: "cargo test".into(),
            cwd: Some("/repo".into()),
            exit_code: Some(1),
            output_preview: Some("failed".into()),
        },
        Vec::new(),
        1_000,
    );
    let summary = summarize_work_items(&[failed_shell], None);
    assert_eq!(summary.label, "Command failed");
    assert!(summary.label_includes_failure);
    assert_eq!(summary.clauses.len(), 1);
    assert_eq!(summary.clauses[0].kind, WorkSummaryClauseKind::RanCommands);
    assert!(summary.clauses[0].failed);

    let failed_read = make_tool(
        2,
        ToolCallStatus::Failed,
        "Read file",
        ToolCallDetail::FileRead {
            path: "/repo/src/lib.rs".into(),
            start_line: None,
            end_line: None,
        },
        Vec::new(),
        2_000,
    );
    let read_summary = summarize_work_items(&[failed_read], None);
    assert_eq!(read_summary.label, "Read lib.rs (failed)");
    assert!(read_summary.label_includes_failure);
    assert_eq!(read_summary.clauses.len(), 1);
    assert_eq!(
        read_summary.clauses[0].kind,
        WorkSummaryClauseKind::ReadFiles
    );
    assert_eq!(read_summary.clauses[0].target.as_deref(), Some("lib.rs"));
    assert!(read_summary.clauses[0].failed);
}
