//! Unit and integration tests for the Antigravity native provider driver.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use chrono::Utc;
use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus, AgentWaitingSummary,
    BackgroundTaskInfo, ProviderKind, ProviderSubagentDescriptor, ProviderSubagentStatus,
    QuestionItem, ReasoningEffort, SessionMode, TimelinePayload, ToolCallDetail, ToolCallStatus,
};
use orbit_shim::ShimFrame;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
use tokio::sync::mpsc;

use crate::driver::{DriverCommand, DriverEvent, PromptOrigin, SessionLaunchConfig};

use super::*;

#[test]
fn parse_elicitation_supports_one_of_any_of_enum_names_natural_order_and_fallback() {
    let params = json!({
        "requestedSchema": {
            "type": "object",
            "required": ["q2", "q1", "q10"],
            "properties": {
                "q10": {
                    "type": "string",
                    "title": "Same text",
                    "description": "Same text",
                    "enum": ["alpha", "beta"],
                    "enumNames": ["Alpha Option", "Beta Option"]
                },
                "q1": {
                    "type": "string",
                    "title": "Layout Style",
                    "description": "Pick layout style",
                    "oneOf": [
                        { "const": "opt_a", "title": "(Recommended) Single group" },
                        { "const": "opt_b", "title": "Split groups" },
                        { "const": "__other__", "title": "Other" }
                    ]
                },
                "q1_other": {
                    "type": "string",
                    "title": "Custom answer"
                },
                "q2": {
                    "type": "array",
                    "description": "Select targets",
                    "items": {
                        "anyOf": [
                            { "const": "desktop", "title": "Desktop" },
                            { "const": "ios", "title": "iOS" },
                            { "const": "other", "title": "Other" }
                        ]
                    }
                },
                "q2_other": {
                    "type": "string"
                }
            }
        }
    });

    let (questions, fields) = parse_elicitation_request(&params, None).expect("parse ok");
    let ids: Vec<&str> = questions.iter().map(|q| q.id.as_str()).collect();
    assert_eq!(ids, vec!["q2", "q1", "q10"]);

    // Multi-select `items.anyOf` with sibling `_other` sentinel stripped from visible options
    assert!(questions[0].is_multi_select);
    assert_eq!(questions[0].options, vec!["Desktop", "iOS"]);
    assert_eq!(fields[0].other_option_value.as_deref(), Some("other"));
    assert_eq!(fields[0].other_field_key.as_deref(), Some("q2_other"));

    // Single-select `oneOf` with header != question and `__other__` stripped
    assert!(!questions[1].is_multi_select);
    assert_eq!(questions[1].header.as_deref(), Some("Layout Style"));
    assert_eq!(questions[1].question, "Pick layout style");
    assert_eq!(
        questions[1].options,
        vec!["(Recommended) Single group", "Split groups"]
    );
    assert_eq!(fields[1].other_option_value.as_deref(), Some("__other__"));

    // Identical title & description deduplicates `header`
    assert_eq!(questions[2].header, None);
    assert_eq!(questions[2].question, "Same text");
    assert_eq!(questions[2].options, vec!["Alpha Option", "Beta Option"]);

    // Fallback when schema properties omit options
    let no_opts_params = json!({
        "requestedSchema": {
            "type": "object",
            "properties": {
                "q1": { "type": "string", "title": "Choose strategy" }
            }
        }
    });
    let fb = vec![QuestionItem {
        id: "q0".into(),
        header: None,
        question: "Choose strategy".into(),
        options: vec!["Fast".into(), "Safe".into()],
        is_multi_select: false,
    }];
    let (fb_qs, _) =
        parse_elicitation_request(&no_opts_params, Some(&fb)).expect("fallback parse ok");
    assert_eq!(fb_qs[0].options, vec!["Fast", "Safe"]);

    // Natural numeric sort (`q1`, `q2`, `q10`) when `required` is absent
    let natural_params = json!({
        "requestedSchema": {
            "type": "object",
            "properties": {
                "q10": { "type": "string" },
                "q2": { "type": "string" },
                "q1": { "type": "string" }
            }
        }
    });
    let (nat_qs, _) = parse_elicitation_request(&natural_params, None).expect("natural order");
    let nat_ids: Vec<&str> = nat_qs.iter().map(|q| q.id.as_str()).collect();
    assert_eq!(nat_ids, vec!["q1", "q2", "q10"]);
}

#[test]
fn build_elicitation_response_maps_labels_and_routes_custom_other() {
    let fields = vec![
        ElicitationFieldMeta {
            key: "q1".into(),
            is_multi: false,
            options: vec![
                ElicitationOptionMapping {
                    label: "Option A".into(),
                    wire_value: "const_a".into(),
                },
                ElicitationOptionMapping {
                    label: "Option B".into(),
                    wire_value: "const_b".into(),
                },
            ],
            other_option_value: Some("__other__".into()),
            other_field_key: Some("q1_other".into()),
        },
        ElicitationFieldMeta {
            key: "q2".into(),
            is_multi: true,
            options: vec![
                ElicitationOptionMapping {
                    label: "Desktop".into(),
                    wire_value: "desktop".into(),
                },
                ElicitationOptionMapping {
                    label: "iOS".into(),
                    wire_value: "ios".into(),
                },
            ],
            other_option_value: Some("other".into()),
            other_field_key: Some("q2_other".into()),
        },
        ElicitationFieldMeta {
            key: "q3".into(),
            is_multi: false,
            options: vec![],
            other_option_value: None,
            other_field_key: None,
        },
    ];

    // Preset label maps to const `wire_value`; multi-select mixes preset + custom; plain free text
    let content_mixed = build_elicitation_response_content(
        &fields,
        &[
            vec!["Option A".into()],
            vec!["Desktop".into(), "HarmonyOS".into()],
            vec!["Keep concise".into()],
        ],
    );
    assert_eq!(content_mixed.get("q1"), Some(&json!("const_a")));
    assert!(!content_mixed.contains_key("q1_other"));
    assert_eq!(content_mixed.get("q2"), Some(&json!(["desktop", "other"])));
    assert_eq!(content_mixed.get("q2_other"), Some(&json!("HarmonyOS")));
    assert_eq!(content_mixed.get("q3"), Some(&json!("Keep concise")));

    // Single-select custom answer routes sentinel into `q1` and text into `q1_other`
    let content_custom_single = build_elicitation_response_content(
        &fields,
        &[vec!["Use custom folding".into()], vec![], vec![]],
    );
    assert_eq!(content_custom_single.get("q1"), Some(&json!("__other__")));
    assert_eq!(
        content_custom_single.get("q1_other"),
        Some(&json!("Use custom folding"))
    );
}

#[tokio::test]
async fn acp_session_update_streams_without_user_message_chunk_and_skips_wakeup_dups() {
    let mut wakeup_tools = WakeupToolRegistry::default();
    let _ = wakeup_tools.resolve_wakeup_tool(
        "call_wakeup_dup",
        ToolCallStatus::Completed,
        ToolCallDetail::Generic {
            tool_name: "Duplicate tool".into(),
            arguments_json: String::new(),
        },
    );
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "turn_test".into(),
        ..AgyStreamSegmentState::default()
    };
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(16);

    handle_acp_session_update(
        "ag_test",
        "conv_test",
        &json!({
            "sessionUpdate": "agent_thought_chunk",
            "content": { "text": "Inspecting code" }
        }),
        false,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;

    handle_acp_session_update(
        "ag_test",
        "conv_test",
        &json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_wakeup_dup",
            "title": "Duplicate tool",
            "status": "completed"
        }),
        false,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;

    handle_acp_session_update(
        "ag_test",
        "conv_test",
        &json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_live",
            "kind": "read",
            "title": "Read file",
            "status": "completed",
            "rawInput": { "Path": "src/main.rs" }
        }),
        false,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;

    handle_acp_session_update(
        "ag_test",
        "conv_test",
        &json!({
            "sessionUpdate": "agent_message_chunk",
            "content": { "text": "Done!" }
        }),
        false,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;

    let ev1 = evt_rx.try_recv().expect("thinking emitted");
    assert!(matches!(ev1, DriverEvent::ThinkingText { ref text, .. } if text == "Inspecting code"));

    let ev2 = evt_rx.try_recv().expect("live tool emitted");
    assert!(matches!(ev2, DriverEvent::ToolCall { ref call_id, .. } if call_id == "call_live"));

    let ev3 = evt_rx.try_recv().expect("assistant text emitted");
    assert!(
        matches!(ev3, DriverEvent::AssistantText { ref text, streaming: true, .. } if text == "Done!")
    );

    assert!(evt_rx.try_recv().is_err());
}

#[test]
fn compact_unified_diff_shrinks_large_file_edits_and_formats_multiline_hunks() {
    let mut lines: Vec<String> = (1..=1500).map(|i| format!("line_{i}")).collect();
    let old_doc = lines.join("\n") + "\n";
    lines[749] = "line_750_updated_a".into();
    lines.insert(750, "line_750_inserted_b".into());
    let new_doc = lines.join("\n") + "\n";

    let diff = crate::build_compact_unified_diff("crates/demo/lib.rs", &old_doc, &new_doc)
        .expect("non-empty diff");
    assert!(
        diff.len() < 1024,
        "expected compact diff, got {} bytes",
        diff.len()
    );
    assert!(diff.contains("--- a/crates/demo/lib.rs"));
    assert!(diff.contains("+++ b/crates/demo/lib.rs"));
    assert!(diff.contains("@@"));
    assert!(diff.contains("-line_750\n"));
    assert!(diff.contains("+line_750_updated_a\n+line_750_inserted_b\n"));
}

#[tokio::test]
async fn acp_runtime_warning_chunks_route_to_notice_not_assistant_text() {
    let mut wakeup_tools = WakeupToolRegistry::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "turn_net".into(),
        ..AgyStreamSegmentState::default()
    };
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(16);

    handle_acp_session_update(
        "ag_test",
        "conv_net",
        &json!({
            "sessionUpdate": "agent_message_chunk",
            "content": {
                "text": "\n⚠ API error (attempt 1): request failed: read: connection reset by peer\n\n⚠ The stream was interrupted. Please continue the task you were working on.\n"
            }
        }),
        false,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;

    let ev1 = evt_rx.try_recv().expect("first warning notice");
    assert!(matches!(
        ev1,
        DriverEvent::Notice { ref level, ref message }
            if level == "warning" && message.starts_with("API error (attempt 1):")
    ));
    let ev2 = evt_rx.try_recv().expect("second warning notice");
    assert!(matches!(
        ev2,
        DriverEvent::Notice { ref level, ref message }
            if level == "warning" && message.starts_with("The stream was interrupted")
    ));
    assert!(evt_rx.try_recv().is_err());
    assert!(seg_state.msg_accum.is_empty());
}

#[test]
fn transcript_monitor_maps_structured_wakeup_tools_and_surfaces_network_errors() {
    let dir = std::env::temp_dir().join(format!("orbit_wake_test_{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let transcript_path = dir.join("transcript.jsonl");
    let lines = [
        json!({
            "step_index": 10,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "<SYSTEM_MESSAGE>background task done</SYSTEM_MESSAGE>"
        }),
        json!({
            "step_index": 11,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "thinking": "Running check",
            "content": "",
            "tool_calls": [
                {
                    "name": "run_command",
                    "args": { "CommandLine": "\"cargo test --workspace\"" }
                },
                {
                    "name": "read_file",
                    "args": { "Path": "\"src/lib.rs\"", "StartLine": "1", "EndLine": "50" }
                }
            ]
        }),
        json!({
            "step_index": 12,
            "type": "GENERIC",
            "status": "DONE",
            "content": "Command exited with code 0.\nok"
        }),
        json!({
            "step_index": 13,
            "type": "GENERIC",
            "status": "DONE",
            "content": "Showing lines 1-50"
        }),
        json!({
            "step_index": 14,
            "type": "ERROR_MESSAGE",
            "status": "DONE",
            "error": "API error (attempt 1): dial tcp 1.2.3.4:443: i/o timeout"
        }),
    ];
    let payload = lines
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n")
        + "\n";
    std::fs::write(&transcript_path, payload).expect("write transcript");

    let mut monitor = AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), "conv_wake");
    monitor.full_path = dir.join("missing.jsonl");
    monitor.compact_path = transcript_path;

    let steps = monitor.poll_post_turn_wakeup();
    assert!(
        steps
            .iter()
            .any(|s| matches!(s, WakeupStep::Started { .. }))
    );
    assert!(steps.iter().any(|s| matches!(
        s,
        WakeupStep::Tool {
            call_id,
            status: ToolCallStatus::Completed,
            detail: ToolCallDetail::Shell { command, exit_code: Some(0), .. }
        } if call_id == "wake_tool_11_0" && command == "cargo test --workspace"
    )));
    assert!(steps.iter().any(|s| matches!(
        s,
        WakeupStep::Tool {
            call_id,
            status: ToolCallStatus::Completed,
            detail: ToolCallDetail::FileRead { path, start_line: Some(1), end_line: Some(50) }
        } if call_id == "wake_tool_11_1" && path == "src/lib.rs"
    )));
    assert!(steps.iter().any(|s| matches!(
        s,
        WakeupStep::Notice { level, message, .. }
            if level == "warning" && message.contains("i/o timeout")
    )));

    // Simulate stall past WAKEUP_ERROR_STALL_TIMEOUT -> should emit Failed and exit in_wakeup
    let mut stall_out = Vec::new();
    let future_now = Instant::now() + WAKEUP_ERROR_STALL_TIMEOUT + Duration::from_secs(1);
    monitor.check_error_stall(&mut stall_out, future_now);
    assert!(!monitor.in_wakeup);
    assert!(stall_out.iter().any(|s| matches!(
        s,
        WakeupStep::Failed { message } if message.contains("i/o timeout")
    )));

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn wakeup_tool_registry_reconciles_synthetic_wake_tool_with_native_acp_call_id() {
    let mut wakeup_tools = WakeupToolRegistry::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "turn_bg".into(),
        ..AgyStreamSegmentState::default()
    };
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(16);

    // 1. Transcript emits synthetic `wake_tool_684_0` running a background command
    let _ = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_684_0",
        ToolCallStatus::Running,
        ToolCallDetail::Shell {
            command: "cargo test -p orbit-cli --test e2e_orchestration".into(),
            cwd: None,
            exit_code: None,
            output_preview: None,
        },
    );
    let bg_meta = BackgroundTaskInfo {
        task_id: Some("conv_1/task-685".into()),
        label: Some("Run e2e tests".into()),
        log_path: Some("/tmp/task-685.log".into()),
    };
    wakeup_tools.mark_background_task("wake_tool_684_0", bg_meta.clone());
    bg_tracker.record_started(
        "conv_1/task-685".into(),
        Some("wake_tool_684_0".into()),
        Some("/tmp/task-685.log".into()),
        Some(bg_meta),
    );

    // 2. Wakeup round settles while background task is STILL running -> tool stays open!
    let closed_while_bg = wakeup_tools.settle_open_tools(&bg_tracker.active_call_ids());
    assert!(
        closed_while_bg.is_empty(),
        "Active background task tool must stay running while task executes"
    );

    // 3. Background task gets killed by signal; ACP delivers native `call_2135459364435572431` failed!
    let sig_cancel = handle_acp_session_update(
        "ag_test",
        "conv_1",
        &json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_2135459364435572431",
            "kind": "execute",
            "title": "Run tests",
            "status": "failed",
            "rawInput": { "CommandLine": "cargo test -p orbit-cli --test e2e_orchestration" },
            "rawOutput": "Command was terminated by signal or canceled."
        }),
        true,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;

    // Must converge onto the EXACT canonical `wake_tool_684_0` card (no zombie + no duplicate!)
    let ev = evt_rx.try_recv().expect("converged tool update emitted");
    assert!(matches!(
        ev,
        DriverEvent::ToolCall {
            ref call_id,
            status: ToolCallStatus::Failed,
            background_task: Some(ref bt),
            ..
        } if call_id == "wake_tool_684_0" && bt.task_id.as_deref() == Some("conv_1/task-685")
    ));
    assert!(evt_rx.try_recv().is_err());

    // Must trigger self-healing signal cancel event with tracked task_id & log_path
    let sc = sig_cancel.expect("signal cancel detected");
    assert_eq!(sc.task_id, "conv_1/task-685");
    assert_eq!(sc.log_path.as_deref(), Some("/tmp/task-685.log"));
    assert!(bg_tracker.is_empty());

    // 4. Orphan non-bg running tool is cleanly closed on Settled
    let _ = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_700_0",
        ToolCallStatus::Running,
        ToolCallDetail::FileRead {
            path: "README.md".into(),
            start_line: None,
            end_line: None,
        },
    );
    let settled = wakeup_tools.settle_open_tools(&bg_tracker.active_call_ids());
    assert_eq!(settled.len(), 1);
    assert_eq!(settled[0].0, "wake_tool_700_0");
}

#[tokio::test]
async fn wakeup_tool_registry_reconciles_acp_first_without_zombie_running_or_bg_duplicates() {
    let mut wakeup_tools = WakeupToolRegistry::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "turn_acp_first".into(),
        ..AgyStreamSegmentState::default()
    };
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(32);

    // Scenario A: Foreground shell during wakeup arrives via ACP FIRST (`call_1834`),
    // then transcript produces `wake_tool_1228_0`, then command finishes!
    handle_acp_session_update(
        "ag_test",
        "conv_1",
        &json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_1834",
            "kind": "execute",
            "title": "Run command",
            "status": "in_progress",
            "rawInput": { "CommandLine": "echo hello && git status" }
        }),
        true,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;

    let ev_start = evt_rx.try_recv().expect("acp running emitted");
    assert!(matches!(
        ev_start,
        DriverEvent::ToolCall {
            ref call_id,
            status: ToolCallStatus::Running,
            background_task: None,
            ..
        } if call_id == "call_1834"
    ));

    // Transcript poll sees `wake_tool_1228_0` Running -> must map onto `call_1834` (no duplicate!)
    let res_wake_run = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_1228_0",
        ToolCallStatus::Running,
        ToolCallDetail::Shell {
            command: "echo hello && git status".into(),
            cwd: None,
            exit_code: None,
            output_preview: None,
        },
    );
    assert!(matches!(res_wake_run, WakeupToolResolution::SkipDuplicate));

    // Transcript poll sees `wake_tool_1228_0` Completed -> must emit Completed under `call_1834`!
    let res_wake_done = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_1228_0",
        ToolCallStatus::Completed,
        ToolCallDetail::Shell {
            command: "echo hello && git status".into(),
            cwd: None,
            exit_code: Some(0),
            output_preview: Some("hello".into()),
        },
    );
    assert!(matches!(
        res_wake_done,
        WakeupToolResolution::Emit {
            ref call_id,
            status: ToolCallStatus::Completed,
            background_task: None,
            ..
        } if call_id == "call_1834"
    ));

    // Subsequent ACP Completed for `call_1834` must be suppressed as duplicate (already completed)
    handle_acp_session_update(
        "ag_test",
        "conv_1",
        &json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_1834",
            "kind": "execute",
            "status": "completed",
            "rawInput": { "CommandLine": "echo hello && git status" }
        }),
        true,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    assert!(
        evt_rx.try_recv().is_err(),
        "duplicate terminal ACP update suppressed"
    );

    // Scenario B: Fast <10ms ACP tool completes BEFORE transcript poll arrives
    handle_acp_session_update(
        "ag_test",
        "conv_1",
        &json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_fast_read",
            "kind": "read",
            "status": "completed",
            "rawInput": { "Path": "Cargo.toml" }
        }),
        true,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    let _ = evt_rx.try_recv().expect("fast read completed");

    let res_fast_wake = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_1246_0",
        ToolCallStatus::Running,
        ToolCallDetail::FileRead {
            path: "Cargo.toml".into(),
            start_line: None,
            end_line: None,
        },
    );
    assert!(
        matches!(res_fast_wake, WakeupToolResolution::SkipDuplicate),
        "late transcript Running must NOT regress fast Completed ACP tool or create duplicate"
    );

    // Scenario C: Real background task arrives ACP-first (`call_1041`), then transcript marks it
    // as background task `conv_1/task-1290` -> must stay ONE card with `background_task: Some(...)`
    handle_acp_session_update(
        "ag_test",
        "conv_1",
        &json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_1041",
            "kind": "execute",
            "status": "in_progress",
            "rawInput": { "CommandLine": "python render_video.py --hd" }
        }),
        true,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    let _ = evt_rx
        .try_recv()
        .expect("bg shell initially running foreground");

    // Transcript step starts the tool (`wake_tool_1289_0` maps to `call_1041`)
    let _ = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_1289_0",
        ToolCallStatus::Running,
        ToolCallDetail::Shell {
            command: "python render_video.py --hd".into(),
            cwd: None,
            exit_code: None,
            output_preview: None,
        },
    );
    let canon = wakeup_tools
        .canonical_id_for_wakeup("wake_tool_1289_0")
        .to_string();
    assert_eq!(canon, "call_1041");

    let bg_info = BackgroundTaskInfo {
        task_id: Some("conv_1/task-1290".into()),
        label: Some("python render_video.py --hd".into()),
        log_path: Some("/tmp/task-1290.log".into()),
    };
    wakeup_tools.mark_background_task(&canon, bg_info.clone());
    bg_tracker.record_started(
        "conv_1/task-1290".into(),
        Some(canon.clone()),
        Some("/tmp/task-1290.log".into()),
        Some(bg_info),
    );

    let res_bg_emit = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_1289_0",
        ToolCallStatus::Running,
        ToolCallDetail::Shell {
            command: "python render_video.py --hd".into(),
            cwd: None,
            exit_code: None,
            output_preview: Some(
                "Tool is running as a background task with task id: conv_1/task-1290".into(),
            ),
        },
    );
    assert!(matches!(
        res_bg_emit,
        WakeupToolResolution::Emit {
            ref call_id,
            status: ToolCallStatus::Running,
            background_task: Some(ref bt),
            ..
        } if call_id == "call_1041" && bt.task_id.as_deref() == Some("conv_1/task-1290")
    ));

    // On Settled, ONLY `call_1041` remains open (ZERO zombie foreground calls!)
    let settled = wakeup_tools.settle_open_tools(&bg_tracker.active_call_ids());
    assert!(settled.is_empty());

    // When BackgroundTaskCompleted arrives, `finish_tool` closes `call_1041` immediately
    let info = bg_tracker.remove("conv_1/task-1290").expect("tracked");
    let cid = info.call_id.expect("bound call_id");
    assert_eq!(cid, "call_1041");
    let (_, closed_bg) = wakeup_tools
        .finish_tool(&cid, ToolCallStatus::Completed)
        .expect("closed");
    assert_eq!(
        closed_bg.and_then(|b| b.task_id).as_deref(),
        Some("conv_1/task-1290")
    );
}

#[test]
fn transcript_monitor_handles_checkpoint_compaction_in_progress_thinking_and_undelivered_cancel() {
    let dir = std::env::temp_dir().join(format!("orbit_chk_test_{}", uuid::Uuid::new_v4()));
    let logs_dir = dir.join(".system_generated/logs");
    let undeliv_dir = dir.join(".system_generated/messages/undelivered");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    std::fs::create_dir_all(&undeliv_dir).expect("mkdir undelivered");

    let log_file = dir.join("task-716.log");
    std::fs::write(&log_file, "9 passed; 1 failed\nscenario_02 failed\n").expect("write log");

    let transcript_path = logs_dir.join("transcript_full.jsonl");
    let initial = [
        json!({
            "step_index": 20,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "<SYSTEM_MESSAGE>Task id \"conv_1/task-700\" finished with result: ok</SYSTEM_MESSAGE>"
        }),
        json!({
            "step_index": 21,
            "type": "CHECKPOINT",
            "status": "DONE",
            "content": "compacted"
        }),
        json!({
            "step_index": 22,
            "type": "PLANNER_RESPONSE",
            "status": "RUNNING",
            "thinking": "Analyzing compaction and running tests...",
            "content": ""
        }),
    ]
    .iter()
    .map(Value::to_string)
    .collect::<Vec<_>>()
    .join("\n")
        + "\n";
    std::fs::write(&transcript_path, &initial).expect("write initial");

    let mut monitor = AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), "conv_1");
    let steps1 = monitor.poll_post_turn_wakeup();
    // Must surface compaction divider notice AND incremental thinking while PLANNER_RESPONSE is still RUNNING!
    assert!(steps1.iter().any(|s| matches!(
        s,
        WakeupStep::Notice { level, message, .. } if level == "compaction" && message.contains("compacted")
    )));
    assert!(steps1.iter().any(|s| matches!(
        s,
        WakeupStep::Thinking { id, text } if id == "wake_th_22" && text.contains("Analyzing compaction")
    )));

    // Now agy rewrites step 22 to DONE with a background task tool call + GENERIC background start
    let updated = [
        json!({
            "step_index": 20,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "<SYSTEM_MESSAGE>Task id \"conv_1/task-700\" finished with result: ok</SYSTEM_MESSAGE>"
        }),
        json!({
            "step_index": 21,
            "type": "CHECKPOINT",
            "status": "DONE",
            "content": "compacted"
        }),
        json!({
            "step_index": 22,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "thinking": "Analyzing compaction and running tests... Done thinking.",
            "content": "Running suite",
            "tool_calls": [
                {
                    "name": "run_command",
                    "args": { "CommandLine": "\"cargo test\"" }
                }
            ]
        }),
        json!({
            "step_index": 23,
            "type": "GENERIC",
            "status": "RUNNING",
            "content": format!("Tool is running as a background task with task id: conv_1/task-716\nTask logs are available at: file://{}", log_file.display())
        }),
    ]
    .iter()
    .map(Value::to_string)
    .collect::<Vec<_>>()
    .join("\n")
        + "\n";
    std::fs::write(&transcript_path, &updated).expect("rewrite done");

    let steps2 = monitor.poll_post_turn_wakeup();
    assert!(steps2.iter().any(|s| matches!(
        s,
        WakeupStep::BackgroundTaskStarted { task_id, call_id, .. }
            if task_id == "conv_1/task-716" && call_id.as_deref() == Some("wake_tool_22_0")
    )));

    // Simulate undelivered MESSAGE_PRIORITY_LOW cancellation file
    let mut tracker = BackgroundTaskTracker::default();
    tracker.record_started(
        "conv_1/task-716".into(),
        Some("wake_tool_22_0".into()),
        Some(log_file.to_string_lossy().to_string()),
        None,
    );
    assert_eq!(
        tracker.blocking_waiting_summary(),
        AgentWaitingSummary {
            background_tasks: 1,
            ..Default::default()
        }
    );

    std::fs::write(
        undeliv_dir.join("msg_1.txt"),
        format!(
            "priority=MESSAGE_PRIORITY_LOW hideFromUser=true Task id \"conv_1/task-716\" was canceled with result: Tool execution was canceled\nLog: file://{}",
            log_file.display()
        ),
    )
    .expect("write undelivered");

    let cancels = monitor.poll_undelivered_cancellations(&tracker);
    assert_eq!(cancels.len(), 1);
    assert_eq!(cancels[0].task_id, "conv_1/task-716");
    // Second poll must NOT double-trigger the same undelivered file
    assert!(monitor.poll_undelivered_cancellations(&tracker).is_empty());

    super::transcript::pin_test_log(&log_file).expect("pin log");
    let heal = PendingSelfHeal {
        task_id: cancels[0].task_id.clone(),
        reason: cancels[0].reason.clone(),
        log_path: cancels[0].log_path.clone(),
        output_tail: cancels[0]
            .log_path
            .as_deref()
            .and_then(|p| read_log_tail(Path::new(p), 500)),
        detected_at: Instant::now(),
        transcript_step_at_detect: monitor.max_seen_step(),
    };
    let prompt = build_self_heal_prompt(&heal, 1);
    assert!(prompt.contains("conv_1/task-716"));
    assert!(prompt.contains("scenario_02 failed"));
    assert!(prompt.contains("NOT canceled by the user"));

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn bg_task_parser_rejects_source_code_completed_outputs_and_foreign_sessions() {
    // Positive: real Antigravity background-task start header belonging to current session
    let real_start = "Created At: 2026-11-20T14:56:09+08:00\n\
Tool is running as a background task with task id: sess_abc/task-1290\n\
Task Description: Render HD video\n\
Task logs are available at: file:///tmp/task-1290.log\n\
Log output:\n\
Task Description: spoofed inside log stdout\n\
Log: file:///tmp/spoofed.log\n";
    let (tid, desc, log) =
        parse_bg_task_started(real_start, "sess_abc").expect("must match own bg task");
    assert_eq!(tid, "sess_abc/task-1290");
    assert_eq!(desc.as_deref(), Some("Render HD video"));
    assert_eq!(log.as_deref(), Some("/tmp/task-1290.log"));

    // Positive: header without leading Created At
    let minimal = "Tool is running as a background task with task id: sess_abc/task-42\n\
Task logs are available at: file:///tmp/task-42.log\n";
    let (tid2, desc2, log2) =
        parse_bg_task_started(minimal, "sess_abc").expect("must match minimal header");
    assert_eq!(tid2, "sess_abc/task-42");
    assert_eq!(desc2, None);
    assert_eq!(log2.as_deref(), Some("/tmp/task-42.log"));

    // Negative 1: `read_file` reading `antigravity.rs` source code containing test literals
    let read_file_out = "Created At: 2026-11-20T15:00:00+08:00\n\
Completed At: 2026-11-20T15:00:01+08:00\n\
Showing lines 4650-4670 of 4726\n\
4667: \"content\": \"Tool is running as a background task with task id: conv_1/task-716\"\n";
    assert!(parse_bg_task_started(read_file_out, "sess_abc").is_none());
    assert!(parse_bg_task_started(read_file_out, "conv_1").is_none());

    // Negative 2: completed shell/sqlite output printing another session's (or even same session's) task ID
    let sqlite_out = "Created At: 2026-11-20T15:17:37+08:00\n\
Completed At: 2026-11-20T15:17:40+08:00\n\
Command exited with code 0.\n\n\
Command output:\n\
6205|wake_tool_1293_1|running|shell|Created At: 2026-11-20T15:13:56+08:00\n\
Tool is running as a background task with task id: sess_abc/task-1295\n";
    assert!(parse_bg_task_started(sqlite_out, "sess_abc").is_none());

    // Negative 3: foreign session ID even with valid header structure
    let foreign_start = "Created At: 2026-11-20T15:13:56+08:00\n\
Tool is running as a background task with task id: 403bd6c2-other/task-1295\n\
Task logs are available at: file:///tmp/task-1295.log\n";
    assert!(parse_bg_task_started(foreign_start, "sess_abc").is_none());

    // Negative 4: indented / quoted marker line
    let quoted = "  \"Tool is running as a background task with task id: sess_abc/task-1\"\n";
    assert!(parse_bg_task_started(quoted, "sess_abc").is_none());
}

#[test]
fn transcript_monitor_ignores_generic_done_and_embedded_system_message_in_tool_outputs() {
    let dir = std::env::temp_dir().join(format!("orbit_strict_bg_{}", uuid::Uuid::new_v4()));
    let logs_dir = dir.join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let transcript_path = logs_dir.join("transcript_full.jsonl");

    // Steps 1-4 are ordinary DONE tool outputs / planner text quoting bg markers & `<SYSTEM_MESSAGE>`
    let noisy_steps = [
        json!({
            "step_index": 1,
            "type": "GENERIC",
            "status": "DONE",
            "content": "Showing lines 4390-4680\n\"content\": \"<SYSTEM_MESSAGE>background task done</SYSTEM_MESSAGE>\"\nTool is running as a background task with task id: conv_self/task-999\n"
        }),
        json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "DONE",
            "content": "Created At: 2026-11-20T15:00:00+08:00\nTool is running as a background task with task id: conv_self/task-888\n"
        }),
        json!({
            "step_index": 3,
            "type": "GENERIC",
            "status": "RUNNING",
            "content": "Created At: 2026-11-20T15:00:01+08:00\nTool is running as a background task with task id: other_session/task-777\n"
        }),
        json!({
            "step_index": 4,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "Note: `<SYSTEM_MESSAGE>` is only for real system notifications."
        }),
    ];
    let payload1 = noisy_steps
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n")
        + "\n";
    std::fs::write(&transcript_path, &payload1).expect("write noisy");

    let mut monitor = AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), "conv_self");
    let steps1 = monitor.poll_post_turn_wakeup();
    assert!(
        steps1.is_empty(),
        "read_file/DONE/foreign/planner steps must NEVER trigger wakeup or bg tasks, got: {}",
        steps1.len()
    );
    assert!(!monitor.in_wakeup);

    // Also check silent foreground sync on noisy steps yields ZERO BgTaskDelta
    let mut silent_mon =
        AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), "conv_self");
    let silent_deltas = silent_mon.sync_silent_with_bg_tasks();
    assert!(silent_deltas.is_empty());

    // Now append a REAL self-session RUNNING background task + its real SYSTEM_MESSAGE completion
    let real_steps = [
        json!({
            "step_index": 5,
            "type": "GENERIC",
            "status": "RUNNING",
            "content": "Created At: 2026-11-20T15:10:00+08:00\nTool is running as a background task with task id: conv_self/task-500\nTask Description: Generate video\nTask logs are available at: file:///tmp/task-500.log\n"
        }),
        json!({
            "step_index": 6,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "<SYSTEM_MESSAGE>Task id \"conv_self/task-500\" finished with result: ok</SYSTEM_MESSAGE>"
        }),
    ];
    let payload2 = format!(
        "{payload1}{}\n",
        real_steps
            .iter()
            .map(Value::to_string)
            .collect::<Vec<_>>()
            .join("\n")
    );
    std::fs::write(&transcript_path, &payload2).expect("append real");

    let steps2 = monitor.poll_post_turn_wakeup();
    assert!(steps2.iter().any(|s| matches!(
        s,
        WakeupStep::BackgroundTaskStarted { task_id, description, log_path, .. }
            if task_id == "conv_self/task-500"
                && description.as_deref() == Some("Generate video")
                && log_path.as_deref() == Some("/tmp/task-500.log")
    )));
    assert!(steps2.iter().any(|s| matches!(
        s,
        WakeupStep::BackgroundTaskCompleted { task_id, canceled: false }
            if task_id == "conv_self/task-500"
    )));
    assert!(
        steps2
            .iter()
            .any(|s| matches!(s, WakeupStep::Started { .. }))
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn acp_session_update_rejects_foreign_or_completed_replayed_bg_tasks() {
    let mut wakeup_tools = WakeupToolRegistry::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    // Simulate shim reattach having already observed `conv_self/task-10` as completed on disk
    bg_tracker.mark_finished("conv_self/task-10".into());

    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "turn_reattach".into(),
        ..AgyStreamSegmentState::default()
    };
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(16);

    // 1. Replayed historical ACP frame for already-finished `conv_self/task-10` must NOT
    //    force status back to Running or re-add to `bg_tracker`!
    handle_acp_session_update(
        "ag_test",
        "conv_self",
        &json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_replayed_done",
            "kind": "execute",
            "status": "completed",
            "rawInput": { "CommandLine": "cargo test" },
            "rawOutput": "Created At: 2026-11-20T15:00:00+08:00\nTool is running as a background task with task id: conv_self/task-10\n"
        }),
        false,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    let ev1 = evt_rx.try_recv().expect("replayed frame emitted");
    assert!(matches!(
        ev1,
        DriverEvent::ToolCall {
            ref call_id,
            status: ToolCallStatus::Completed,
            background_task: None,
            ..
        } if call_id == "call_replayed_done"
    ));
    assert!(bg_tracker.is_empty());

    // 2. Completed `read_file` containing test marker for `conv_1/task-716` must stay Completed
    handle_acp_session_update(
        "ag_test",
        "conv_self",
        &json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_read_src",
            "kind": "read",
            "status": "completed",
            "rawInput": { "Path": "crates/orbit-providers/src/antigravity.rs" },
            "rawOutput": "Showing lines 4660-4670\n\"Tool is running as a background task with task id: conv_1/task-716\""
        }),
        false,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    let ev2 = evt_rx.try_recv().expect("read_file emitted");
    assert!(matches!(
        ev2,
        DriverEvent::ToolCall {
            ref call_id,
            status: ToolCallStatus::Completed,
            background_task: None,
            ..
        } if call_id == "call_read_src"
    ));
    assert!(bg_tracker.is_empty());

    // 3. Genuine live background task for `conv_self/task-20` MUST be tracked & marked Running
    handle_acp_session_update(
        "ag_test",
        "conv_self",
        &json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_live_bg",
            "kind": "execute",
            "status": "completed",
            "rawInput": { "CommandLine": "python generate_video.py" },
            "rawOutput": "Created At: 2026-11-20T15:20:00+08:00\nTool is running as a background task with task id: conv_self/task-20\nTask Description: Video generation\nTask logs are available at: file:///tmp/task-20.log\n"
        }),
        false,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    let ev3 = evt_rx.try_recv().expect("live bg emitted");
    assert!(matches!(
        ev3,
        DriverEvent::ToolCall {
            ref call_id,
            status: ToolCallStatus::Running,
            background_task: Some(ref bt),
            ..
        } if call_id == "call_live_bg"
            && bt.task_id.as_deref() == Some("conv_self/task-20")
            && bt.label.as_deref() == Some("Video generation")
    ));
    assert!(!bg_tracker.is_empty());
    assert_eq!(
        bg_tracker.blocking_waiting_summary(),
        AgentWaitingSummary {
            background_tasks: 1,
            ..Default::default()
        }
    );
}

#[test]
fn schedule_timer_completes_on_system_message_sender_while_cron_stays_active() {
    let dir = std::env::temp_dir().join(format!("orbit_timer_test_{}", uuid::Uuid::new_v4()));
    let logs = dir.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("create logs dir");
    let full_path = logs.join("transcript_full.jsonl");
    let sess = "e17d47cc-55c1-4d29-9f49-e893aa911896";

    let lines = [
        json!({
            "step_index": 1,
            "type": "GENERIC",
            "status": "RUNNING",
            "content": format!("Created At: 2026-11-20T10:10:45+08:00\nTool is running as a background task with task id: {sess}/task-46\nTask Description: Timer: 8m, Prompt: Check progress\n")
        }),
        json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "RUNNING",
            "content": format!("Created At: 2026-11-20T10:10:46+08:00\nTool is running as a background task with task id: {sess}/task-99\nTask Description: Cron: */5 * * * *, Prompt: Periodic health check\n")
        }),
        json!({
            "step_index": 3,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": format!("[Message] timestamp=2026-11-20T10:18:46Z sender={sess}/task-46 priority=MESSAGE_PRIORITY_HIGH content=Check progress")
        }),
        json!({
            "step_index": 4,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": format!("[Message] timestamp=2026-11-20T10:20:00Z sender={sess}/task-99 priority=MESSAGE_PRIORITY_HIGH content=Periodic health check")
        }),
    ];
    let body = lines
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n")
        + "\n";
    std::fs::write(&full_path, body).expect("write transcript");

    let mut mon = AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), sess);
    let deltas = mon.sync_silent_with_bg_tasks();

    // One-shot Timer (`task-46`) must emit Completed; recurring Cron (`task-99`) must NOT.
    assert!(deltas.iter().any(|d| matches!(
        d,
        BgTaskDelta::Completed { task_id, canceled: false } if task_id == &format!("{sess}/task-46")
    )));
    assert!(!deltas.iter().any(|d| matches!(
        d,
        BgTaskDelta::Completed { task_id, .. } if task_id == &format!("{sess}/task-99")
    )));

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn bg_command_still_running_notification_preserves_active_task_and_cold_reattach() {
    let dir = std::env::temp_dir().join(format!("orbit_still_running_{}", uuid::Uuid::new_v4()));
    let logs = dir.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("create logs dir");
    let full_path = logs.join("transcript_full.jsonl");
    let sess = "fea50006-1c88-49a3-a011-e891389be937";
    let cmd_tid = format!("{sess}/task-275");
    let timer_tid = format!("{sess}/task-46");
    let sibling_cond_tid = format!("{sess}/task-500");

    let append_lines = |items: &[Value]| {
        use std::io::Write;
        let mut f = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&full_path)
            .expect("open transcript");
        for it in items {
            writeln!(f, "{it}").expect("write transcript line");
        }
    };

    // 1. Start background shell command (even containing "timer" in args), a one-shot timer,
    //    and a TimerCondition: "any" watchdog timer.
    append_lines(&[
        json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [
                {
                    "name": "run_command",
                    "args": {
                        "CommandLine": "python3 timer_benchmark.py",
                        "NotificationTimeoutSeconds": 180
                    }
                },
                {
                    "name": "schedule",
                    "args": { "DurationSeconds": 600, "Prompt": "One-shot wake" }
                },
                {
                    "name": "schedule",
                    "args": {
                        "DurationSeconds": 900,
                        "Prompt": "Watchdog",
                        "TimerCondition": "\"any\""
                    }
                }
            ]
        }),
        json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "RUNNING",
            "created_at": "2026-12-03T13:51:54Z",
            "content": format!("Created At: 2026-12-03T13:51:54Z\nTool is running as a background task with task id: {cmd_tid}\nTask Description: python3 timer_benchmark.py\nTask logs are available at: file:///tmp/task-275.log\n")
        }),
        json!({
            "step_index": 3,
            "type": "GENERIC",
            "status": "RUNNING",
            "created_at": "2026-12-03T13:51:55Z",
            "content": format!("Created At: 2026-12-03T13:51:55Z\nTool is running as a background task with task id: {timer_tid}\nTask Description: Timer: 10m, Prompt: One-shot wake\n")
        }),
        json!({
            "step_index": 4,
            "type": "GENERIC",
            "status": "RUNNING",
            "created_at": "2026-12-03T13:51:56Z",
            "content": format!("Created At: 2026-12-03T13:51:56Z\nTool is running as a background task with task id: {sibling_cond_tid}\nTask Description: Timer: 15m, Prompt: Watchdog\n")
        }),
    ]);

    let mut live_mon = AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), sess);
    let init_deltas = live_mon.poll_foreground_bg_deltas();
    assert_eq!(
        init_deltas
            .iter()
            .filter(|d| matches!(d, BgTaskDelta::Started { .. }))
            .count(),
        3
    );
    assert_eq!(
        live_mon.active_bg_tasks.get(&cmd_tid).map(|t| t.kind),
        Some(TranscriptBgTaskKind::CommandOrOther)
    );
    assert_eq!(
        live_mon.active_bg_tasks.get(&timer_tid).map(|t| t.kind),
        Some(TranscriptBgTaskKind::OneShotTimer)
    );

    // 2. NotificationTimeoutSeconds triggers: "Background command is still running..."
    //    AND in a batched SYSTEM_MESSAGE, the sibling one-shot timer `task-46` fires too.
    //    - `task-275` MUST stay active (NO Completed delta)
    //    - `task-46` MUST emit Completed
    //    - `task-500` (`TimerCondition: "any"`) MUST still cancel early on the real message
    append_lines(&[json!({
        "step_index": 5,
        "type": "SYSTEM_MESSAGE",
        "status": "DONE",
        "content": format!(
            "<SYSTEM_MESSAGE>\n\
             [Message] timestamp=2026-12-03T13:57:04Z sender={cmd_tid} priority=MESSAGE_PRIORITY_HIGH content=Background command is still running after 300s: python3 timer_benchmark.py\n\
             [Message] timestamp=2026-12-03T13:57:05Z sender={timer_tid} priority=MESSAGE_PRIORITY_HIGH content=One-shot wake\n\
             </SYSTEM_MESSAGE>"
        )
    })]);

    let mid_deltas = live_mon.poll_foreground_bg_deltas();
    assert!(
        mid_deltas
            .iter()
            .any(|d| matches!(d, BgTaskDelta::WakeupActivity)),
        "progress alert must emit WakeupActivity"
    );
    assert!(
        !mid_deltas
            .iter()
            .any(|d| matches!(d, BgTaskDelta::Completed { task_id, .. } if task_id == &cmd_tid)),
        "still-running progress alert must NEVER complete running background command {cmd_tid}"
    );
    assert!(
        mid_deltas.iter().any(|d| matches!(
            d,
            BgTaskDelta::Completed { task_id, canceled: false } if task_id == &timer_tid
        )),
        "batched one-shot timer {timer_tid} must still complete"
    );
    assert!(
        mid_deltas.iter().any(|d| matches!(
            d,
            BgTaskDelta::Completed { task_id, canceled: false } if task_id == &sibling_cond_tid
        )),
        "sibling TimerCondition: any timer {sibling_cond_tid} must still cancel early on real message"
    );
    assert!(
        live_mon.active_bg_tasks.contains_key(&cmd_tid),
        "command {cmd_tid} must remain active in active_bg_tasks"
    );

    // 3. Cold reattach on the same transcript before task-275 finishes must ALSO keep it active.
    let mut reattach_mon = AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), sess);
    let reattach_deltas = reattach_mon.sync_silent_with_bg_tasks();
    assert!(
        !reattach_deltas
            .iter()
            .any(|d| matches!(d, BgTaskDelta::Completed { task_id, .. } if task_id == &cmd_tid)),
        "cold reattach must NOT infer completion from still-running alert"
    );
    assert!(reattach_mon.active_bg_tasks.contains_key(&cmd_tid));

    // 4. Genuine completion notice finally completes task-275.
    append_lines(&[json!({
        "step_index": 6,
        "type": "SYSTEM_MESSAGE",
        "status": "DONE",
        "content": format!(
            "<SYSTEM_MESSAGE>\n\
             [Message] timestamp=2026-12-03T14:02:00Z sender={cmd_tid} priority=MESSAGE_PRIORITY_HIGH content=Task id \"{cmd_tid}\" finished with result:\nCommand exited with code 0.\n\
             </SYSTEM_MESSAGE>"
        )
    })]);

    let fin_deltas = live_mon.poll_foreground_bg_deltas();
    assert!(
        fin_deltas.iter().any(|d| matches!(
            d,
            BgTaskDelta::Completed { task_id, canceled: false } if task_id == &cmd_tid
        )),
        "explicit finished message must complete {cmd_tid}"
    );
    assert!(!live_mon.active_bg_tasks.contains_key(&cmd_tid));

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn still_running_notification_without_seen_start_does_not_emit_completed() {
    let dir = std::env::temp_dir().join(format!(
        "orbit_still_running_nostart_{}",
        uuid::Uuid::new_v4()
    ));
    let logs = dir.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("create logs dir");
    let full_path = logs.join("transcript_full.jsonl");
    let sess = "sess_nostart";
    let cmd_tid = format!("{sess}/task-91");

    std::fs::write(
        &full_path,
        format!(
            "{}\n",
            json!({
                "step_index": 50,
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "content": format!(
                    "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-03T14:00:00Z sender={cmd_tid} priority=MESSAGE_PRIORITY_HIGH content=Background command is still running after 240s: cargo test\n</SYSTEM_MESSAGE>"
                )
            })
        ),
    )
    .expect("write");

    let mut mon = AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), sess);
    let deltas = mon.sync_silent_with_bg_tasks();
    assert!(
        deltas
            .iter()
            .any(|d| matches!(d, BgTaskDelta::WakeupActivity))
    );
    assert!(
        !deltas
            .iter()
            .any(|d| matches!(d, BgTaskDelta::Completed { task_id, .. } if task_id == &cmd_tid)),
        "unknown-start non-terminal still-running message must NEVER emit Completed"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn acp_schedule_dispatch_ack_and_run_prefix_reconcile_without_duplicates() {
    let mut wakeup_tools = WakeupToolRegistry::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "t1".into(),
        ..AgyStreamSegmentState::default()
    };
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(32);

    // 1. ACP starts `Run schedule` and immediately emits dispatch-ack `completed` without `rawOutput`
    handle_acp_session_update(
        "ag_p",
        "sess_sched",
        &json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_sched_1",
            "title": "Run schedule",
            "status": "in_progress",
            "rawInput": { "DurationSeconds": 480, "Prompt": "watchdog" }
        }),
        false,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    let _ = evt_rx.try_recv();

    handle_acp_session_update(
        "ag_p",
        "sess_sched",
        &json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_sched_1",
            "title": "Run schedule",
            "status": "completed"
        }),
        false,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    let _ = evt_rx.try_recv();

    // 2. Transcript discovers `Timer: 8m` background task -> must bind onto `call_sched_1`
    let matched = wakeup_tools.find_matching_call_id_for_bg_task(
        Some("Timer: 8m, Prompt: watchdog"),
        None,
        None,
    );
    assert_eq!(matched.as_deref(), Some("call_sched_1"));

    let bg_info = BackgroundTaskInfo {
        task_id: Some("sess_sched/task-46".into()),
        label: Some("Timer: 8m, Prompt: watchdog".into()),
        log_path: None,
    };
    wakeup_tools.mark_background_task("call_sched_1", bg_info.clone());
    bg_tracker.record_started(
        "sess_sched/task-46".into(),
        Some("call_sched_1".into()),
        None,
        Some(bg_info),
    );

    // 3. A subsequent ACP `completed` without exitCode/completion must keep it Running!
    handle_acp_session_update(
        "ag_p",
        "sess_sched",
        &json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_sched_1",
            "title": "Run schedule",
            "status": "completed"
        }),
        true,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    assert!(!bg_tracker.is_empty());

    // 4. Normalized signatures match `"Run mcp_orbit_get_agent_status"` with `"mcp_orbit_get_agent_status"`
    let acp_sig = normalize_tool_signature(&ToolCallDetail::Generic {
        tool_name: "Run mcp_orbit_get_agent_status".into(),
        arguments_json: "{}".into(),
    });
    let tx_sig = normalize_tool_signature(&ToolCallDetail::Generic {
        tool_name: "mcp_orbit_get_agent_status".into(),
        arguments_json: "{}".into(),
    });
    assert!(signatures_match(&acp_sig, &tx_sig));
}

#[test]
fn managed_dispatch_partial_acp_and_transcript_results_link_orbit_thread() {
    for name in [
        "create_agent",
        "mcp_orbit_create_agent",
        "mcp__orbit__create_agent",
        "spawn_workspace_peer",
        "mcp_orbit_spawn_workspace_peer",
        "mcp__orbit__spawn_workspace_peer",
        "Run mcp orbit create agent",
    ] {
        let args = json!({"title":"Review", "initial_prompt":"Check permissions"});
        let started = map_agy_tool_detail(
            &json!({"title": name, "kind":"execute", "rawInput":args}),
            None,
        );
        let result =
            json!({"content":[{"type":"text","text":"Created thread: {\"agent_id\":\"ag_one\"}"}]});
        let done = map_agy_tool_detail(&json!({"rawOutput":result}), Some(&started));
        let replay = attach_transcript_tool_result(
            map_transcript_tool_detail(name, Some(&args)),
            &result.to_string(),
        );
        for detail in [done, replay] {
            assert!(
                matches!(detail, ToolCallDetail::Subagent { child_agent_id: Some(id), role, prompt_preview, .. }
                if id == "ag_one" && role == "Review" && prompt_preview == "Check permissions")
            );
        }
    }

    // Antigravity lazy MCP wrapper `call_mcp_tool(ServerName="orbit", ToolName="create_agent", Arguments=...)`
    let lazy_create_args = json!({
        "ServerName": "orbit",
        "ToolName": "create_agent",
        "Arguments": {
            "provider": "codex",
            "model": "gpt-5.4",
            "title": "Codex Helper",
            "initial_prompt": "Inspect subagent overview"
        }
    });
    let lazy_started = map_agy_tool_detail(
        &json!({
            "title": "Run call_mcp_tool",
            "kind": "execute",
            "rawInput": lazy_create_args
        }),
        None,
    );
    let lazy_result = json!({
        "content": [{ "type": "text", "text": "{\"agent_id\":\"ag_codex_lazy\",\"provider\":\"codex\",\"model\":\"gpt-5.4\"}" }]
    });
    let lazy_done = map_agy_tool_detail(
        &json!({ "status": "completed", "rawOutput": lazy_result }),
        Some(&lazy_started),
    );
    let lazy_replay = attach_transcript_tool_result(
        map_transcript_tool_detail("call_mcp_tool", Some(&lazy_create_args)),
        &lazy_result.to_string(),
    );
    for detail in [lazy_done, lazy_replay] {
        assert!(
            matches!(
                detail,
                ToolCallDetail::Subagent {
                    child_agent_id: Some(ref id),
                    ref role,
                    ref prompt_preview,
                    provider: Some(orbit_protocol::ProviderKind::Codex),
                    model: Some(ref m),
                    ..
                } if id == "ag_codex_lazy"
                    && role == "Codex Helper"
                    && prompt_preview == "Inspect subagent overview"
                    && m == "gpt-5.4"
            ),
            "lazy call_mcp_tool create_agent must link Codex subagent cleanly, got {detail:?}"
        );
    }

    // Non-launch Orbit lazy MCP call (`send_agent_prompt`) unwraps to canonical `mcp__orbit__*`
    // and is not clobbered into Shell when an update omits `rawInput` with `kind: "execute"`.
    let lazy_msg_args = json!({
        "ServerName": "orbit",
        "ToolName": "send_agent_prompt",
        "Arguments": { "agent_id": "ag_codex_lazy", "prompt": "Continue" }
    });
    let msg_start = map_agy_tool_detail(
        &json!({
            "title": "Run call_mcp_tool",
            "kind": "execute",
            "rawInput": lazy_msg_args
        }),
        None,
    );
    let msg_update = map_agy_tool_detail(
        &json!({ "title": "Run call_mcp_tool", "kind": "execute", "status": "completed" }),
        Some(&msg_start),
    );
    assert!(matches!(
        msg_update,
        ToolCallDetail::Generic { ref tool_name, ref arguments_json }
            if tool_name == "mcp__orbit__send_agent_prompt"
                && arguments_json.contains("ag_codex_lazy")
    ));
}

#[test]
fn subagent_classification_and_text_conversation_id_and_subagent_monitor() {
    // `manage_subagents` must NOT be classified as ToolCallDetail::Subagent
    let manage_acp = map_agy_tool_detail(
        &json!({
            "title": "Run manage_subagents",
            "rawInput": { "Action": "list" }
        }),
        None,
    );
    assert!(matches!(manage_acp, ToolCallDetail::Generic { .. }));
    let manage_tx =
        map_transcript_tool_detail("manage_subagents", Some(&json!({ "Action": "list" })));
    assert!(matches!(manage_tx, ToolCallDetail::Generic { .. }));

    // `invoke_subagent` with text-wrapped JSON extracts `conversationId`
    let sub_text = "Created At: 2026-11-20T10:10:02+08:00\nCompleted At: 2026-11-20T10:10:02+08:00\nCreated the following subagent:\n{\n  \"conversationId\":  \"dbb609d7-d67b-42cb-a105-6c660888af12\",\n  \"logAbsoluteUri\":  \"file:///tmp/transcript.jsonl\"\n}";
    let start_detail = map_agy_tool_detail(
        &json!({
            "title": "Run invoke_subagent",
            "rawInput": {
                "Role": "Action Cinema Directing Researcher",
                "Prompt": "Investigate camera framing"
            }
        }),
        None,
    );
    let done_detail = map_agy_tool_detail(
        &json!({
            "title": "Run invoke_subagent",
            "rawOutput": sub_text
        }),
        Some(&start_detail),
    );
    assert!(matches!(
        done_detail,
        ToolCallDetail::Subagent {
            child_agent_id: Some(ref cid),
            ref role,
            ref prompt_preview,
            ..
        } if cid == "dbb609d7-d67b-42cb-a105-6c660888af12"
            && role == "Action Cinema Directing Researcher"
            && prompt_preview == "Investigate camera framing"
    ));

    // Subagent transcript monitor (`from_brain_dir_subagent`) streams steps & settles
    let dir = std::env::temp_dir().join(format!("orbit_submon_test_{}", uuid::Uuid::new_v4()));
    let logs = dir.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("create logs dir");
    let full_path = logs.join("transcript_full.jsonl");
    let lines = [
        json!({
            "step_index": 0,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "You are a subagent tasked with researching cinema framing."
        }),
        json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "thinking": "Searching literature",
            "content": "",
            "tool_calls": [{ "id": "tc1", "name": "search_web", "args": { "query": "action cinematography" } }]
        }),
        json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "DONE",
            "content": "Found 10 references"
        }),
        json!({
            "step_index": 3,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "Completed research and reported to parent.",
            "tool_calls": []
        }),
    ];
    std::fs::write(
        &full_path,
        lines
            .iter()
            .map(Value::to_string)
            .collect::<Vec<_>>()
            .join("\n")
            + "\n",
    )
    .expect("write subagent transcript");

    let mut sub_mon = AgyTranscriptMonitor::from_brain_dir_subagent(dir.clone(), "dbb609d7-sub");
    let events = sub_mon.poll_post_turn_wakeup();
    assert!(
        events
            .iter()
            .any(|e| matches!(e, WakeupStep::Thinking { .. }))
    );
    assert!(events.iter().any(|e| matches!(e, WakeupStep::Tool { .. })));
    assert!(
        events
            .iter()
            .any(|e| matches!(e, WakeupStep::Message { .. }))
    );
    assert!(events.iter().any(|e| matches!(e, WakeupStep::Settled)));

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn parallel_same_prefix_shells_map_distinctly_and_new_turn_never_hijacks_canceled_wake_tools()
{
    let mut wakeup_tools = WakeupToolRegistry::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "t1".into(),
        ..AgyStreamSegmentState::default()
    };
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(64);

    // Turn 1 (wakeup): creates `wake_tool_276_1` (shell) and `wake_tool_276_2` (schedule),
    // marks them as background tasks, then user interrupts & cancels both.
    wakeup_tools.begin_turn();
    let _ = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_276_1",
        ToolCallStatus::Running,
        ToolCallDetail::Shell {
            command: "set -a && source runtime.env && set +a && python exp5_gpu_ab.py".into(),
            cwd: None,
            exit_code: None,
            output_preview: None,
        },
    );
    let _ = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_276_2",
        ToolCallStatus::Running,
        ToolCallDetail::Generic {
            tool_name: "schedule".into(),
            arguments_json: "{\"DurationSeconds\":480}".into(),
        },
    );
    let _ = wakeup_tools.mark_background_task(
        "wake_tool_276_1",
        BackgroundTaskInfo {
            task_id: Some("sess_1/task-278".into()),
            label: Some("set -a && source runtime.env && set +a &&".into()),
            log_path: None,
        },
    );
    let _ = wakeup_tools.mark_background_task(
        "wake_tool_276_2",
        BackgroundTaskInfo {
            task_id: Some("sess_1/task-279".into()),
            label: Some("Timer: 8m, Prompt: old watchdog".into()),
            log_path: None,
        },
    );
    let closed = wakeup_tools.settle_open_tools(&HashSet::new());
    assert_eq!(closed.len(), 2);

    // Turn 2 (new foreground user turn): starts TWO parallel commands with the exact same
    // prefix + ONE new `Run schedule`. None of them may hijack `wake_tool_276_1` / `276_2`!
    wakeup_tools.begin_turn();
    for (cid, cmd) in [
        (
            "call_plan",
            "set -a && source runtime.env && set +a && python exp5_plan_r4.py",
        ),
        (
            "call_gpu",
            "set -a && source runtime.env && set +a && python exp5_gpu_ab.py",
        ),
    ] {
        handle_acp_session_update(
            "ag_t",
            "sess_1",
            &json!({
                "sessionUpdate": "tool_call",
                "toolCallId": cid,
                "kind": "execute",
                "status": "in_progress",
                "rawInput": { "CommandLine": cmd }
            }),
            false,
            &mut wakeup_tools,
            &mut PostWakeupAcpReplayFilter::default(),
            &mut bg_tracker,
            &mut seg_state,
            &mut tool_cache,
            &mut subagent_monitors,
            &mut last_ask_raw,
            &evt_tx,
        )
        .await;
        let ev = evt_rx.try_recv().expect("shell event");
        assert!(
            matches!(ev, DriverEvent::ToolCall { ref call_id, .. } if call_id == cid),
            "new turn ACP call `{cid}` must NOT hijack prior turn wake_tool_276_1"
        );
    }

    // New `Run schedule` starts & immediately acks completed via ACP
    handle_acp_session_update(
        "ag_t",
        "sess_1",
        &json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_sched_new",
            "title": "Run schedule",
            "status": "completed",
            "rawInput": { "DurationSeconds": 480, "Prompt": "new watchdog" }
        }),
        false,
        &mut wakeup_tools,
        &mut PostWakeupAcpReplayFilter::default(),
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    let ev_sched = evt_rx.try_recv().expect("schedule event");
    assert!(
        matches!(ev_sched, DriverEvent::ToolCall { ref call_id, .. } if call_id == "call_sched_new"),
        "new turn `Run schedule` must NOT hijack prior turn wake_tool_276_2"
    );

    // Now `apply_foreground_bg_deltas` delivers `task-290` & `task-291` with IDENTICAL truncated
    // first-line descriptions + `task-292` Timer -> must map 1-to-1 to `call_plan`, `call_gpu`,
    // and `call_sched_new` without overwriting or spawning synthetic `bg_task_*`!
    let deltas = vec![
        BgTaskDelta::Started {
            task_id: "sess_1/task-290".into(),
            call_id: None,
            description: Some("set -a && source runtime.env && set +a &&".into()),
            log_path: Some("/tmp/task-290.log".into()),
            expires_at: None,
            created_at: None,
            is_recurring: false,
            command: None,
            schedule_spec: None,
        },
        BgTaskDelta::Started {
            task_id: "sess_1/task-291".into(),
            call_id: None,
            description: Some("set -a && source runtime.env && set +a &&".into()),
            log_path: Some("/tmp/task-291.log".into()),
            expires_at: None,
            created_at: None,
            is_recurring: false,
            command: None,
            schedule_spec: None,
        },
        BgTaskDelta::Started {
            task_id: "sess_1/task-292".into(),
            call_id: None,
            description: Some("Timer: 8m, Prompt: new watchdog".into()),
            log_path: Some("/tmp/task-292.log".into()),
            expires_at: None,
            created_at: None,
            is_recurring: false,
            command: None,
            schedule_spec: None,
        },
    ];
    apply_foreground_bg_deltas(
        "ag_t",
        deltas.clone(),
        &mut wakeup_tools,
        &mut bg_tracker,
        &mut tool_cache,
        &mut subagent_monitors,
        &evt_tx,
    )
    .await;

    assert_eq!(bg_tracker.call_id_for("sess_1/task-290"), Some("call_plan"));
    assert_eq!(bg_tracker.call_id_for("sess_1/task-291"), Some("call_gpu"));
    assert_eq!(
        bg_tracker.call_id_for("sess_1/task-292"),
        Some("call_sched_new")
    );
    // Drain the 3 emitted updates
    for _ in 0..3 {
        let _ = evt_rx.try_recv().expect("bg task update emitted");
    }

    // Re-applying identical `Started` deltas (e.g. at turn end) must emit ZERO redundant ToolCall events!
    apply_foreground_bg_deltas(
        "ag_t",
        deltas,
        &mut wakeup_tools,
        &mut bg_tracker,
        &mut tool_cache,
        &mut subagent_monitors,
        &evt_tx,
    )
    .await;
    assert!(
        evt_rx.try_recv().is_err(),
        "unchanged background tasks must not be re-emitted after AssistantMessage"
    );
}

#[test]
fn force_cancellation_system_notice_cancels_active_transcript_timers() {
    let dir = std::env::temp_dir().join(format!("orbit_fcancel_test_{}", uuid::Uuid::new_v4()));
    let logs = dir.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("mkdir logs");
    let full_path = logs.join("transcript_full.jsonl");
    let sess = "sess_fc";
    let lines = [
        json!({
            "step_index": 1,
            "type": "GENERIC",
            "status": "RUNNING",
            "content": format!("Created At: 2026-11-20T20:25:13+08:00\nTool is running as a background task with task id: {sess}/task-279\nTask Description: Timer: 8m, Prompt: watchdog\n")
        }),
        json!({
            "step_index": 2,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "[Message] timestamp=2026-11-20T12:27:04Z sender=system priority=MESSAGE_PRIORITY_LOW content=[Notice] All your subagents and background tasks have been stopped due to user force cancellation."
        }),
    ];
    std::fs::write(
        &full_path,
        lines
            .iter()
            .map(Value::to_string)
            .collect::<Vec<_>>()
            .join("\n")
            + "\n",
    )
    .expect("write");

    let mut mon = AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), sess);
    let deltas = mon.sync_silent_with_bg_tasks();
    assert!(deltas.iter().any(|d| matches!(
        d,
        BgTaskDelta::Completed { task_id, canceled: true } if task_id == &format!("{sess}/task-279")
    )));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn timer_condition_any_canceled_by_system_message_not_user_input() {
    let dir = std::env::temp_dir().join(format!("orbit_tcond_test_{}", uuid::Uuid::new_v4()));
    let logs = dir.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("mkdir logs");
    let full_path = logs.join("transcript_full.jsonl");
    let sess = "sess_tc";
    let lines = [
        json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [{
                "name": "schedule",
                "args": {
                    "DurationSeconds": "420",
                    "Prompt": "\"watchdog\"",
                    "TimerCondition": "\"any\""
                }
            }]
        }),
        json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "RUNNING",
            "created_at": "2026-11-20T14:00:00Z",
            "content": format!("Created At: 2026-11-20T22:00:00+08:00\nTool is running as a background task with task id: {sess}/task-500\nTask Description: Timer: 7m, Prompt: watchdog\n")
        }),
        // USER_INPUT must NOT cancel TimerCondition: "any"
        json!({
            "step_index": 3,
            "type": "USER_INPUT",
            "status": "DONE",
            "content": "<USER_REQUEST>follow-up</USER_REQUEST>"
        }),
        // A real SYSTEM_MESSAGE from another task silently cancels task-500 in Antigravity
        json!({
            "step_index": 4,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": format!("<SYSTEM_MESSAGE>\n[Message] timestamp=2026-11-20T14:02:00Z sender={sess}/task-469 priority=MESSAGE_PRIORITY_HIGH content=Task id \"{sess}/task-469\" finished with result:\nok\n</SYSTEM_MESSAGE>")
        }),
    ];
    std::fs::write(
        &full_path,
        lines
            .iter()
            .map(Value::to_string)
            .collect::<Vec<_>>()
            .join("\n")
            + "\n",
    )
    .expect("write");

    let mut mon = AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), sess);
    let deltas = mon.sync_silent_with_bg_tasks();
    assert!(deltas.iter().any(|d| matches!(
        d,
        BgTaskDelta::Started { task_id, expires_at: Some(_), .. } if task_id == &format!("{sess}/task-500")
    )));
    assert!(deltas.iter().any(|d| matches!(
        d,
        BgTaskDelta::Completed { task_id, canceled: false } if task_id == &format!("{sess}/task-500")
    )));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn manage_task_kill_and_empty_list_settle_active_tasks() {
    let dir = std::env::temp_dir().join(format!("orbit_mtask_test_{}", uuid::Uuid::new_v4()));
    let logs = dir.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("mkdir logs");
    let full_path = logs.join("transcript_full.jsonl");
    let sess = "sess_mt";
    let lines = [
        json!({
            "step_index": 1,
            "type": "GENERIC",
            "status": "RUNNING",
            "content": format!("Created At: 2026-11-20T21:38:36+08:00\nTool is running as a background task with task id: {sess}/task-470\nTask Description: Timer: 8m, Prompt: wd1\n")
        }),
        json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "RUNNING",
            "content": format!("Created At: 2026-11-20T21:38:37+08:00\nTool is running as a background task with task id: {sess}/task-471\nTask Description: Timer: 9m, Prompt: wd2\n")
        }),
        json!({
            "step_index": 3,
            "type": "GENERIC",
            "status": "DONE",
            "content": format!("Created At: 2026-11-20T21:46:24+08:00\nCompleted At: 2026-11-20T21:46:27+08:00\nTask \"{sess}/task-470\" cancelled.\n")
        }),
        json!({
            "step_index": 4,
            "type": "GENERIC",
            "status": "DONE",
            "content": "Created At: 2026-11-20T22:43:33+08:00\nCompleted At: 2026-11-20T22:43:33+08:00\nNo background tasks are currently running.\n"
        }),
    ];
    std::fs::write(
        &full_path,
        lines
            .iter()
            .map(Value::to_string)
            .collect::<Vec<_>>()
            .join("\n")
            + "\n",
    )
    .expect("write");

    let mut mon = AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), sess);
    let deltas = mon.sync_silent_with_bg_tasks();
    assert!(deltas.iter().any(|d| matches!(
        d,
        BgTaskDelta::Completed { task_id, canceled: true } if task_id == &format!("{sess}/task-470")
    )));
    assert!(deltas.iter().any(|d| matches!(
        d,
        BgTaskDelta::Completed { task_id, canceled: false } if task_id == &format!("{sess}/task-471")
    )));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn timer_bg_task_never_hijacks_parallel_running_shell_or_prior_turn_schedule() {
    let mut reg = WakeupToolRegistry::default();
    // Turn 1: a `wake_tool_535_2` schedule left open in Running state
    reg.begin_turn();
    let _ = reg.resolve_wakeup_tool(
        "wake_tool_535_2",
        ToolCallStatus::Running,
        ToolCallDetail::Generic {
            tool_name: "schedule".into(),
            arguments_json: "{\"DurationSeconds\":420}".into(),
        },
    );
    reg.mark_background_task(
        "wake_tool_535_2",
        BackgroundTaskInfo {
            task_id: Some("sess_1/task-538".into()),
            label: Some("Timer: 7m".into()),
            log_path: None,
        },
    );

    // Turn 2: parallel `run_command` + `Run schedule` arrive via ACP
    reg.begin_turn();
    let res_sched = reg.resolve_acp_tool(
        "call_sched_625",
        ToolCallStatus::Completed,
        ToolCallDetail::Generic {
            tool_name: "Run schedule".into(),
            arguments_json: "{\"DurationSeconds\":360}".into(),
        },
        None,
        false,
        false,
    );
    assert!(
        matches!(res_sched, AcpToolResolution::Emit { ref call_id, .. } if call_id == "call_sched_625"),
        "new turn Run schedule must NOT hijack prior turn wake_tool_535_2"
    );
    let _ = reg.resolve_acp_tool(
        "call_shell_624",
        ToolCallStatus::Running,
        ToolCallDetail::Shell {
            command: "python exp6_pure_ceiling.py".into(),
            cwd: None,
            exit_code: None,
            output_preview: None,
        },
        None,
        false,
        false,
    );
    // Bind timer when no unbound schedule exists -> must return None, NEVER bind to `call_shell_624`!
    let _ = reg.mark_background_task(
        "call_sched_625",
        BackgroundTaskInfo {
            task_id: Some("sess_1/task-625".into()),
            label: Some("Timer: 6m".into()),
            log_path: None,
        },
    );
    assert_eq!(
        reg.find_matching_call_id_for_bg_task(Some("Timer: 5m, Prompt: extra"), None, None),
        None,
        "unbound Timer must NEVER hijack a parallel running Shell command"
    );
}

#[test]
fn one_shot_timer_duration_parsing_and_expiry_reaping() {
    assert_eq!(
        parse_timer_duration_secs("Timer: 6m, Prompt: check"),
        Some(360)
    );
    assert_eq!(
        parse_timer_duration_secs("Timer: 45s, Prompt: quick"),
        Some(45)
    );
    assert_eq!(
        parse_timer_duration_secs("Timer: 1h30m, Prompt: long"),
        Some(5400)
    );
    assert_eq!(
        parse_timer_duration_secs("Cron: */5 * * * *, Prompt: recurring"),
        None
    );

    let now = Utc::now();
    let mut tracker = BackgroundTaskTracker::default();
    tracker.record_started_with_expiry(
        "sess/task-expired".into(),
        Some("call_exp".into()),
        None,
        None,
        Some(now - chrono::Duration::seconds(300)),
    );
    tracker.record_started_with_expiry(
        "sess/task-live".into(),
        Some("call_live".into()),
        None,
        None,
        Some(now + chrono::Duration::seconds(300)),
    );
    tracker.record_started_with_expiry(
        "sess/task-shell".into(),
        Some("call_sh".into()),
        None,
        None,
        None,
    );
    let reaped = tracker.reap_expired_timers(now);
    assert_eq!(reaped.len(), 1);
    assert_eq!(reaped[0].task_id, "sess/task-expired");
    assert!(tracker.is_finished("sess/task-expired"));
    assert!(tracker.tasks.contains_key("sess/task-live"));
    assert!(tracker.tasks.contains_key("sess/task-shell"));
}

#[tokio::test]
async fn agy_prompt_missing_trajectory_transparently_recreates_session_with_handoff() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_agy_evicted_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock agy shim");

    let received_prompts: Arc<tokio::sync::Mutex<Vec<(String, String)>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let received_bg = Arc::clone(&received_prompts);

    // Mock ACP server over shim IPC:
    // - `initialize` -> OK
    // - `session/load` for stale UUID -> silently returns OK (matching real `agy` bug!)
    // - `session/prompt` on stale UUID -> returns `Failed to send user message: not_found: trajectory not found: ...`
    // - `session/new` -> returns fresh UUID `fresh-sess-9999`
    // - `session/prompt` on fresh UUID -> streams assistant chunk and returns `stopReason: end_turn`
    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq = 0u64;
        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, payload: Value) {
            *seq += 1;
            let frame = ShimFrame::StdoutLine {
                line: payload.to_string(),
                seq: Some(*seq),
            };
            let mut enc = serde_json::to_string(&frame).expect("encode frame");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
            let _ = wh.flush().await;
        }

        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let id = req.get("id").cloned().unwrap_or(Value::Null);
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"jsonrpc":"2.0","id":id,"result":{}}),
                    )
                    .await;
                }
                "session/load" => {
                    // Mimics real `agy`: returns OK even though trajectory file was evicted!
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "jsonrpc":"2.0",
                            "id":id,
                            "result":{
                                "sessionId":"f8c809f0-5617-41ca-b27f-63bd7019833f",
                                "models":{"currentModelId":"gemini-4-neon-xhigh"}
                            }
                        }),
                    )
                    .await;
                }
                "session/new" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "jsonrpc":"2.0",
                            "id":id,
                            "result":{
                                "sessionId":"fresh-sess-9999",
                                "models":{"currentModelId":"gemini-4-neon-xhigh"}
                            }
                        }),
                    )
                    .await;
                }
                "session/set_model" | "session/set_mode" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"jsonrpc":"2.0","id":id,"result":{}}),
                    )
                    .await;
                }
                "session/prompt" => {
                    let sid = req
                        .pointer("/params/sessionId")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    let text = req
                        .pointer("/params/prompt/0/text")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    received_bg.lock().await.push((sid.clone(), text));
                    if sid == "f8c809f0-5617-41ca-b27f-63bd7019833f" {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc":"2.0",
                                "id":id,
                                "error":{
                                    "code":-32000,
                                    "message":"Failed to send user message: not_found: trajectory not found: f8c809f0-5617-41ca-b27f-63bd7019833f: not found"
                                }
                            }),
                        )
                        .await;
                    } else {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc":"2.0",
                                "method":"session/update",
                                "params":{
                                    "sessionId":sid,
                                    "update":{
                                        "sessionUpdate":"agent_message_chunk",
                                        "content":{"type":"text","text":"Recovered seamlessly!"}
                                    }
                                }
                            }),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({"jsonrpc":"2.0","id":id,"result":{"stopReason":"end_turn"}}),
                        )
                        .await;
                        break;
                    }
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect mock");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let seq_tracker = Arc::new(AtomicU64::new(0));
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_evicted".into(),
        provider: ProviderKind::Antigravity,
        executable: PathBuf::from("/bin/true"),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("gemini-4-neon".into()),
        effort: Some(ReasoningEffort::Xhigh),
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: Some("f8c809f0-5617-41ca-b27f-63bd7019833f".into()),
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::clone(&seq_tracker),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: Some(
            "[Prior Conversation Context in this Workspace]\nUser: 设计免服登录\n\nAssistant: 已发布 v0.8.0"
                .into(),
        ),
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };

    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));

    // Wait for initial Idle
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "turn_recover_1".into(),
            prompt: "做一个友好的登录界面".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send prompt");

    let mut saw_new_session = false;
    let mut saw_notice = false;
    let mut saw_reply = false;
    let mut saw_error = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn timeout")
            .expect("ev");
        match ev {
            DriverEvent::SessionInitialized {
                persistence_ref, ..
            } if persistence_ref == "fresh-sess-9999" => {
                saw_new_session = true;
            }
            DriverEvent::Notice { level, message }
                if level == "info" && message.contains("f8c809f0") =>
            {
                saw_notice = true;
            }
            DriverEvent::AssistantText {
                text,
                streaming: false,
                ..
            } if text == "Recovered seamlessly!" => {
                saw_reply = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Error { .. }) => {
                saw_error = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => break,
            _ => {}
        }
    }

    assert!(saw_new_session, "must persist fresh sessionId");
    assert!(
        saw_notice,
        "must inform user of transparent session recreation"
    );
    assert!(saw_reply, "must deliver recovered assistant reply");
    assert!(
        !saw_error,
        "must NOT surface trajectory-not-found error to user"
    );

    let prompts = received_prompts.lock().await;
    assert_eq!(prompts.len(), 2);
    assert_eq!(prompts[0].0, "f8c809f0-5617-41ca-b27f-63bd7019833f");
    assert_eq!(prompts[1].0, "fresh-sess-9999");
    assert!(
        prompts[1]
            .1
            .contains("[Prior Conversation Context in this Workspace]")
    );
    assert!(prompts[1].1.contains("做一个友好的登录界面"));
    assert!(seq_tracker.load(Ordering::Relaxed) >= 4);

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn agy_reattach_restores_active_turn_segment_ids_and_settles_preflight_prompt() {
    use orbit_shim::ShimListener;
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::AsyncWriteExt;

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_agy_reattach_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock reattached shim");

    // Simulate frames arriving after daemon hot-restart for an in-flight turn whose
    // original `session/prompt` RPC had `id: 7` (from before restart).
    let server = tokio::spawn(async move {
        let mut stream = listener.accept().await.expect("accept");
        let frames = [
            ShimFrame::AttachAck {
                latest_seq: 500,
                earliest_buffered_seq: 0,
                dispatched_prompts: Vec::new(),
                prompt_tracking: false,
                tracking_truncated: false,
                evicted_through_seq: None,
                write_stdin_ack_supported: false,
                write_idempotency_supported: false,
                shim_instance_id: None,
                exit_ledger_path: None,
                dispatched_control_ids: Vec::new(),
                control_tracking: false,
            },
            ShimFrame::StdoutLine {
                seq: Some(501),
                line: json!({
                    "jsonrpc":"2.0",
                    "method":"session/update",
                    "params":{
                        "sessionId":"sess_live_reattach",
                        "update":{
                            "sessionUpdate":"agent_message_chunk",
                            "content":{"type":"text","text":"Continued after hot restart."}
                        }
                    }
                })
                .to_string(),
            },
            ShimFrame::StdoutLine {
                seq: Some(502),
                line: json!({
                    "jsonrpc":"2.0",
                    "id":7,
                    "result":{"stopReason":"end_turn"}
                })
                .to_string(),
            },
        ];
        for f in frames {
            let mut enc = serde_json::to_string(&f).expect("encode frame");
            enc.push('\n');
            let _ = stream.write_all(enc.as_bytes()).await;
        }
        let _ = stream.flush().await;
        tokio::time::sleep(Duration::from_millis(200)).await;
    });

    let shim = orbit_shim::connect_existing_shim_after(&sock_path, Some(500))
        .await
        .expect("reattach");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let seq_tracker = Arc::new(AtomicU64::new(500));
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_reattach".into(),
        provider: ProviderKind::Antigravity,
        executable: PathBuf::from("/bin/true"),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("gemini-4-carbon".into()),
        effort: Some(ReasoningEffort::High),
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: Some("sess_live_reattach".into()),
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: true,
        shim_after_seq: Some(500),
        shim_seq_tracker: Arc::clone(&seq_tracker),
        persisted_active_turn_id: Some("turn_cbc687".into()),
        persisted_turn_step_seq: 8,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };

    let actor = tokio::spawn(run_agy_actor(cfg, shim, true, cmd_rx, evt_tx));

    let mut finalized_id = None;
    let mut settled_idle = false;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv()).await {
        match ev {
            DriverEvent::AssistantText {
                item_id,
                text,
                streaming: false,
            } => {
                assert_eq!(text, "Continued after hot restart.");
                finalized_id = Some(item_id);
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => {
                settled_idle = true;
                break;
            }
            _ => {}
        }
    }

    assert_eq!(
        finalized_id.as_deref(),
        Some("agy_msg_turn_cbc687_9"),
        "must continue persisted turn_id + step_seq instead of falling back to `agy_msg_init_1`"
    );
    assert!(
        settled_idle,
        "must recognize pre-restart session/prompt completion (`id: 7`) and transition to Idle"
    );
    assert_eq!(seq_tracker.load(Ordering::Relaxed), 502);

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[test]
fn agy_fast_mode_launch_env_and_session_meta() {
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;

    let mut cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_fast".into(),
        provider: ProviderKind::Antigravity,
        executable: PathBuf::from("/bin/true"),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: PathBuf::from("/tmp/agy_fast.sock"),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("gemini-4-carbon".into()),
        effort: Some(ReasoningEffort::High),
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };

    let env_off = build_agy_launch_env(&cfg);
    assert!(!env_off.contains_key("AGY_FAST_MODE"));
    assert!(build_agy_session_meta(&cfg).is_none());

    cfg.fast_mode = true;
    let env_on = build_agy_launch_env(&cfg);
    assert_eq!(env_on.get("AGY_FAST_MODE").map(String::as_str), Some("1"));
    assert_eq!(
        build_agy_session_meta(&cfg),
        Some(json!({ "antigravity": { "fastMode": true } }))
    );

    cfg.system_prompt_append = Some("Keep it concise.".into());
    assert_eq!(
        build_agy_session_meta(&cfg),
        Some(json!({
            "antigravity": {
                "systemPrompt": { "append": "Keep it concise." },
                "fastMode": true
            }
        }))
    );

    let req_on = build_agy_set_fast_mode_request(42, "sess_1", true);
    assert_eq!(req_on["method"], "session/set_config_option");
    assert_eq!(req_on["params"]["sessionId"], "sess_1");
    assert_eq!(req_on["params"]["configId"], "fast_mode");
    assert_eq!(req_on["params"]["value"], "on");

    let req_off = build_agy_set_fast_mode_request(43, "sess_1", false);
    assert_eq!(req_off["params"]["value"], "off");

    // Fallback catalog must NOT advertise fake fast-mode support when `agy acp` has not
    // advertised `fast_mode` in `configOptions`.
    let catalog = fallback_antigravity_models();
    let carbon = catalog
        .models
        .iter()
        .find(|m| m.id == "gemini-4-carbon")
        .expect("carbon");
    assert!(!carbon.supports_fast_mode);
    let opus = catalog
        .models
        .iter()
        .find(|m| m.id == "claude-opus-5-5")
        .expect("opus");
    assert!(!opus.supports_fast_mode);
    let flash = catalog
        .models
        .iter()
        .find(|m| m.id == "gemini-3.8-flash")
        .expect("flash");
    assert!(!flash.supports_fast_mode);

    // When `agy acp` explicitly advertises `fast_mode`, flagship models enable it while
    // flash/orchestrator models remain excluded.
    assert!(antigravity_model_supports_fast_mode(
        "gemini-4-carbon",
        None,
        true
    ));
    assert!(antigravity_model_supports_fast_mode(
        "claude-opus-5-5",
        None,
        true
    ));
    assert!(!antigravity_model_supports_fast_mode(
        "gemini-3.8-flash",
        None,
        true
    ));
    assert!(antigravity_model_supports_fast_mode(
        "gemini-4-carbon",
        Some(&json!({ "supportsFastMode": true })),
        false
    ));
}

#[tokio::test]
async fn agy_live_fast_mode_toggle_ignores_unsupported_method_error() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_agy_fast_toggle_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let observed_fast_calls: Arc<tokio::sync::Mutex<Vec<Value>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let observed_bg = Arc::clone(&observed_fast_calls);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
            let _ = wh.flush().await;
        }

        let mut ack = serde_json::to_string(&ShimFrame::AttachAck {
            latest_seq: 0,
            earliest_buffered_seq: 0,
            dispatched_prompts: Vec::new(),
            prompt_tracking: false,
            tracking_truncated: false,
            evicted_through_seq: None,
            write_stdin_ack_supported: false,
            write_idempotency_supported: false,
            shim_instance_id: None,
            exit_ledger_path: None,
            dispatched_control_ids: Vec::new(),
            control_tracking: false,
        })
        .expect("ack");
        ack.push('\n');
        let _ = wh.write_all(ack.as_bytes()).await;
        let _ = wh.flush().await;

        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let id = rpc.get("id").cloned().unwrap_or(Value::Null);
            let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"jsonrpc":"2.0","id":id,"result":{"protocolVersion":1}}),
                    )
                    .await;
                }
                "session/new" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "jsonrpc":"2.0",
                            "id":id,
                            "result":{
                                "sessionId":"sess_fast_live",
                                "models":{
                                    "currentModelId":"gemini-4-carbon",
                                    "availableModels":[{"modelId":"gemini-4-carbon"}]
                                }
                            }
                        }),
                    )
                    .await;
                }
                "session/set_config_option" => {
                    observed_bg.lock().await.push(rpc.clone());
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "jsonrpc":"2.0",
                            "id":id,
                            "error":{"code":-32601,"message":"Method not found"}
                        }),
                    )
                    .await;
                }
                "session/prompt" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "jsonrpc":"2.0",
                            "method":"session/update",
                            "params":{
                                "sessionId":"sess_fast_live",
                                "update":{
                                    "sessionUpdate":"agent_message_chunk",
                                    "content":{"type":"text","text":"Fast mode ok"}
                                }
                            }
                        }),
                    )
                    .await;
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"jsonrpc":"2.0","id":id,"result":{"stopReason":"end_turn"}}),
                    )
                    .await;
                    break;
                }
                _ => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"jsonrpc":"2.0","id":id,"result":{}}),
                    )
                    .await;
                }
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect mock");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_fast_live".into(),
        provider: ProviderKind::Antigravity,
        executable: PathBuf::from("/bin/true"),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("gemini-4-carbon".into()),
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };

    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SetConfig {
            model: None,
            effort: None,
            fast_mode: Some(true),
            ack: None,
        })
        .await
        .expect("send fast toggle");
    // Redundant toggle to the same state must NOT send a duplicate RPC
    cmd_tx
        .send(DriverCommand::SetConfig {
            model: None,
            effort: None,
            fast_mode: Some(true),
            ack: None,
        })
        .await
        .expect("send redundant fast toggle");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "turn_fast_1".into(),
            prompt: "ping".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send prompt");

    let mut saw_error = false;
    let mut saw_reply = false;
    let mut saw_restart_notice = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn timeout")
            .expect("ev");
        match ev {
            DriverEvent::StatusChanged(AgentStatus::Error { .. }) => saw_error = true,
            DriverEvent::Notice { level, message }
                if level == "info"
                    && message.contains("takes effect on next Antigravity session restart") =>
            {
                saw_restart_notice = true;
            }
            DriverEvent::AssistantText {
                text,
                streaming: false,
                ..
            } if text == "Fast mode ok" => saw_reply = true,
            DriverEvent::StatusChanged(AgentStatus::Idle) => break,
            _ => {}
        }
    }

    assert!(
        !saw_error,
        "unsupported set_config_option must not fail session"
    );
    assert!(
        saw_restart_notice,
        "unsupported set_config_option should inform user via info notice"
    );
    assert!(saw_reply);
    let calls = observed_fast_calls.lock().await;
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0]["params"]["configId"], "fast_mode");
    assert_eq!(calls[0]["params"]["value"], "on");

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn agy_open_session_reconciles_fast_mode_config_option() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_agy_fast_reconcile_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let observed_set_opts: Arc<tokio::sync::Mutex<Vec<Value>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let observed_bg = Arc::clone(&observed_set_opts);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
            let _ = wh.flush().await;
        }

        let mut ack = serde_json::to_string(&ShimFrame::AttachAck {
            latest_seq: 0,
            earliest_buffered_seq: 0,
            dispatched_prompts: Vec::new(),
            prompt_tracking: false,
            tracking_truncated: false,
            evicted_through_seq: None,
            write_stdin_ack_supported: false,
            write_idempotency_supported: false,
            shim_instance_id: None,
            exit_ledger_path: None,
            dispatched_control_ids: Vec::new(),
            control_tracking: false,
        })
        .expect("ack");
        ack.push('\n');
        let _ = wh.write_all(ack.as_bytes()).await;
        let _ = wh.flush().await;

        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let id = rpc.get("id").cloned().unwrap_or(Value::Null);
            let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "session/load" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "jsonrpc":"2.0",
                            "id":id,
                            "result":{
                                "sessionId":"sess_resume_1",
                                "models":{
                                    "currentModelId":"gemini-4-carbon",
                                    "availableModels":[{"modelId":"gemini-4-carbon"}]
                                },
                                "configOptions":[
                                    {"id":"fast_mode","currentValue":"on"}
                                ]
                            }
                        }),
                    )
                    .await;
                }
                "session/set_config_option" => {
                    observed_bg.lock().await.push(rpc.clone());
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"jsonrpc":"2.0","id":id,"result":{}}),
                    )
                    .await;
                    break;
                }
                _ => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"jsonrpc":"2.0","id":id,"result":{}}),
                    )
                    .await;
                }
            }
        }
    });

    let mut shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect mock");
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_fast_reconcile".into(),
        provider: ProviderKind::Antigravity,
        executable: PathBuf::from("/bin/true"),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: Some("sess_resume_1".into()),
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };

    let mut next_id = 1i64;
    let mut rpc_registry = crate::driver::SessionRpcRegistry::default();
    let mut pending = HashMap::new();
    let opened = open_agy_session(
        &cfg,
        &mut shim,
        &mut next_id,
        &mut rpc_registry,
        &mut pending,
        AgySessionOpenMode::Load("sess_resume_1"),
        None,
        None,
        &SessionMode::FullAccess,
        None,
    )
    .await
    .expect("open session");
    assert_eq!(opened.session_id, "sess_resume_1");

    let opts = observed_set_opts.lock().await;
    assert_eq!(opts.len(), 1);
    assert_eq!(opts[0]["params"]["sessionId"], "sess_resume_1");
    assert_eq!(opts[0]["params"]["configId"], "fast_mode");
    assert_eq!(opts[0]["params"]["value"], "off");

    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn agy_subagent_with_running_background_task_stays_running_across_idle_settle() {
    let now = Utc::now();
    let sub_id = "sub_bg_hold_1";
    let tmp = std::env::temp_dir().join(format!(
        "orbit_agy_sub_bg_{}",
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&tmp).expect("create tmp");
    let desc = ProviderSubagentDescriptor {
        subagent_id: sub_id.into(),
        parent_agent_id: "ag_parent".into(),
        parent_subagent_id: None,
        title: "Build Runner".into(),
        subtitle: None,
        model: None,
        status: ProviderSubagentStatus::Running,
        created_at: now,
        updated_at: now,
    };
    let sub_mon = AgyTranscriptMonitor::from_brain_dir_subagent(tmp.clone(), sub_id);
    let mut entry = AgySubagentMonitorEntry::new(desc, sub_mon);

    // Turn 1 starts a background task and hits WakeupStep::Settled while bg task is active:
    // status MUST remain Running (not prematurely Completed) and bg tool must stay open!
    let (payloads1, trans1) = apply_subagent_wakeup_steps(
        &mut entry,
        vec![
            WakeupStep::Tool {
                call_id: "call_read".into(),
                status: ToolCallStatus::Running,
                detail: ToolCallDetail::FileRead {
                    path: "/repo/Cargo.toml".into(),
                    start_line: None,
                    end_line: None,
                },
            },
            WakeupStep::BackgroundTaskStarted {
                task_id: "sub_bg_hold_1/task-9".into(),
                call_id: Some("call_bg".into()),
                description: Some("cargo test".into()),
                log_path: None,
                command: Some("cargo test".into()),
                expires_at: None,
            },
            WakeupStep::Settled,
        ],
        false,
    );
    assert_eq!(entry.desc.status, ProviderSubagentStatus::Running);
    assert!(trans1.is_none());
    assert!(
        entry.open_tools.contains_key("call_bg"),
        "active background tool must remain open across intermediate idle settle"
    );
    assert!(
        !entry.open_tools.contains_key("call_read"),
        "non-background open tools must still settle cleanly"
    );
    assert!(payloads1.iter().any(|(p, _)| matches!(
        p,
        TimelinePayload::ToolCall {
            call_id,
            status: ToolCallStatus::Completed,
            ..
        } if call_id == "call_read"
    )));

    // Once the background task completes and the follow-up turn settles, status -> Completed!
    let (_, trans2) = apply_subagent_wakeup_steps(
        &mut entry,
        vec![
            WakeupStep::BackgroundTaskCompleted {
                task_id: "sub_bg_hold_1/task-9".into(),
                canceled: false,
            },
            WakeupStep::Message {
                id: "m_final".into(),
                text: "All tests passed.".into(),
            },
            WakeupStep::Settled,
        ],
        false,
    );
    assert_eq!(entry.desc.status, ProviderSubagentStatus::Completed);
    assert_eq!(trans2, Some(ProviderSubagentStatus::Completed));
    assert!(entry.bg_tasks.is_empty());
    assert!(entry.open_tools.is_empty());

    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn agy_subagent_held_bg_task_completes_without_followup_settle_and_reconciles_silent_drain() {
    let tmp = std::env::temp_dir().join(format!(
        "orbit_agy_subagent_deferred_bg_{}",
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&tmp).expect("create tmp dir");
    let now = Utc::now();
    let sub_id = "sub_bg_defer_1";
    let desc = ProviderSubagentDescriptor {
        subagent_id: sub_id.into(),
        parent_agent_id: "ag_parent".into(),
        parent_subagent_id: None,
        title: "Subagent Worker".into(),
        subtitle: None,
        model: None,
        status: ProviderSubagentStatus::Running,
        created_at: now,
        updated_at: now,
    };

    // Case A: held settle completes when BackgroundTaskCompleted arrives with NO follow-up Settled.
    let mut entry = AgySubagentMonitorEntry::new(
        desc.clone(),
        AgyTranscriptMonitor::from_brain_dir_subagent(tmp.clone(), sub_id),
    );
    let (_, trans1) = apply_subagent_wakeup_steps(
        &mut entry,
        vec![
            WakeupStep::BackgroundTaskStarted {
                task_id: "sub_bg_defer_1/task-1".into(),
                call_id: Some("call_bg_1".into()),
                description: Some("sleep 5".into()),
                log_path: None,
                command: Some("sleep 5".into()),
                expires_at: None,
            },
            WakeupStep::Settled,
        ],
        false,
    );
    assert!(trans1.is_none());
    assert!(entry.settle_deferred);
    assert_eq!(entry.desc.status, ProviderSubagentStatus::Running);

    let (payloads2, trans2) = apply_subagent_wakeup_steps(
        &mut entry,
        vec![WakeupStep::BackgroundTaskCompleted {
            task_id: "sub_bg_defer_1/task-1".into(),
            canceled: true,
        }],
        false,
    );
    assert_eq!(trans2, Some(ProviderSubagentStatus::Completed));
    assert_eq!(entry.desc.status, ProviderSubagentStatus::Completed);
    assert!(!entry.settle_deferred);
    assert!(entry.bg_tasks.is_empty());
    assert!(payloads2.iter().any(|(p, _)| matches!(
        p,
        TimelinePayload::ToolCall {
            call_id,
            status: ToolCallStatus::Failed,
            ..
        } if call_id == "call_bg_1"
    )));

    // Case B: monitor.active_bg_tasks drained silently while settle_deferred == true -> reconcile completes it.
    let mut entry_b = AgySubagentMonitorEntry::new(
        desc,
        AgyTranscriptMonitor::from_brain_dir_subagent(tmp.clone(), sub_id),
    );
    entry_b.monitor.active_bg_tasks.insert(
        "sub_bg_defer_1/task-2".into(),
        ActiveTranscriptBgTask {
            kind: TranscriptBgTaskKind::CommandOrOther,
            timer_condition: None,
        },
    );
    let (_, trans_b1) = apply_subagent_wakeup_steps(
        &mut entry_b,
        vec![
            WakeupStep::BackgroundTaskStarted {
                task_id: "sub_bg_defer_1/task-2".into(),
                call_id: Some("call_bg_2".into()),
                description: Some("build".into()),
                log_path: None,
                command: Some("build".into()),
                expires_at: None,
            },
            WakeupStep::Settled,
        ],
        false,
    );
    assert!(trans_b1.is_none());
    assert!(entry_b.settle_deferred);
    assert_eq!(entry_b.desc.status, ProviderSubagentStatus::Running);

    // Simulate silent drain in monitor.active_bg_tasks (no WakeupStep emitted on next poll).
    entry_b.monitor.active_bg_tasks.clear();
    let (reconciled_payloads, trans_b2) =
        entry_b.reconcile_bg_tasks_and_deferred_settlement(Utc::now());
    assert_eq!(trans_b2, Some(ProviderSubagentStatus::Completed));
    assert_eq!(entry_b.desc.status, ProviderSubagentStatus::Completed);
    assert!(!entry_b.settle_deferred);
    assert!(entry_b.bg_tasks.is_empty());
    assert!(reconciled_payloads.iter().any(|p| matches!(
        p,
        TimelinePayload::ToolCall {
            call_id,
            status: ToolCallStatus::Completed,
            ..
        } if call_id == "call_bg_2"
    )));

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn resumed_agy_subagent_transitions_back_to_running_and_settles_on_follow_up_turn() {
    use std::io::Write;

    let tmp = std::env::temp_dir().join(format!(
        "orbit_agy_subagent_resume_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let logs_dir = tmp.join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("create logs dir");
    let transcript = logs_dir.join("transcript.jsonl");

    // Turn 1: initial prompt + settled final assistant reply.
    {
        let mut f = std::fs::File::create(&transcript).expect("create transcript");
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 0,
                "type": "USER_INPUT",
                "status": "DONE",
                "content": "Initial audit task"
            })
        )
        .expect("write step 0");
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "model": "gemini-4-neon-high",
                "content": "Initial audit complete."
            })
        )
        .expect("write step 1");
    }

    let now = Utc::now();
    let sub_id = "sub_resume_1";
    let desc = ProviderSubagentDescriptor {
        subagent_id: sub_id.into(),
        parent_agent_id: "ag_parent".into(),
        parent_subagent_id: None,
        title: "Code Reviewer".into(),
        subtitle: None,
        model: None,
        status: ProviderSubagentStatus::Running,
        created_at: now,
        updated_at: now,
    };
    let sub_mon = AgyTranscriptMonitor::from_brain_dir_subagent(tmp.clone(), sub_id);
    let mut entry = AgySubagentMonitorEntry::new(desc, sub_mon);
    let (tx, mut rx) = mpsc::channel(64);

    // Poll Turn 1 -> settles to Completed and observes the real subagent model.
    poll_agy_subagent_monitor(sub_id, &mut entry, &tx).await;
    assert_eq!(entry.desc.status, ProviderSubagentStatus::Completed);
    assert_eq!(entry.desc.model.as_deref(), Some("gemini-4-neon-high"));
    assert!(!entry.monitor.has_unconsumed_growth());
    while rx.try_recv().is_ok() {}

    // Turn 2 arrives via parent `send_message`: new SYSTEM_MESSAGE + active tool call.
    {
        let mut f = std::fs::OpenOptions::new()
            .append(true)
            .open(&transcript)
            .expect("open transcript for append");
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 2,
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "content": "[Message] sender=ag_parent content=Please fix the P0 finding."
            })
        )
        .expect("write step 2");
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 3,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "thinking": "Inspecting the P0 finding now.",
                "tool_calls": [
                    {
                        "name": "read_file",
                        "args": { "Path": "/repo/src/lib.rs" }
                    }
                ]
            })
        )
        .expect("write step 3");
    }

    // Self-healing fallback detects growth on the previously Completed subagent.
    assert!(entry.monitor.has_unconsumed_growth());
    poll_agy_subagent_monitor(sub_id, &mut entry, &tx).await;
    assert_eq!(entry.desc.status, ProviderSubagentStatus::Running);

    let mut saw_running_upsert = false;
    let mut saw_turn2_thinking = false;
    let mut saw_turn2_tool = false;
    while let Ok(ev) = rx.try_recv() {
        match ev {
            DriverEvent::ProviderSubagentUpsert(d)
                if d.status == ProviderSubagentStatus::Running =>
            {
                assert!(
                    !saw_turn2_thinking && !saw_turn2_tool,
                    "Running upsert must precede follow-up turn timeline events"
                );
                saw_running_upsert = true;
            }
            DriverEvent::ProviderSubagentTimeline {
                payload: TimelinePayload::AssistantThinking { text, .. },
                ..
            } if text.contains("P0 finding") => {
                saw_turn2_thinking = true;
            }
            DriverEvent::ProviderSubagentTimeline {
                payload: TimelinePayload::ToolCall { .. },
                ..
            } => {
                saw_turn2_tool = true;
            }
            _ => {}
        }
    }
    assert!(saw_running_upsert);
    assert!(saw_turn2_thinking);
    assert!(saw_turn2_tool);

    // Turn 2 finishes: tool completes + final assistant reply settles back to Completed.
    {
        let mut f = std::fs::OpenOptions::new()
            .append(true)
            .open(&transcript)
            .expect("open transcript for settle");
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 4,
                "type": "GENERIC",
                "status": "DONE",
                "content": "file contents"
            })
        )
        .expect("write step 4");
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 5,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "P0 fixed and verified."
            })
        )
        .expect("write step 5");
    }

    poll_agy_subagent_monitor(sub_id, &mut entry, &tx).await;
    assert_eq!(entry.desc.status, ProviderSubagentStatus::Completed);

    let mut saw_turn2_reply = false;
    let mut saw_completed_upsert = false;
    while let Ok(ev) = rx.try_recv() {
        match ev {
            DriverEvent::ProviderSubagentTimeline {
                payload: TimelinePayload::AssistantMessage { text, .. },
                ..
            } if text.contains("P0 fixed and verified.") => {
                saw_turn2_reply = true;
            }
            DriverEvent::ProviderSubagentUpsert(d)
                if d.status == ProviderSubagentStatus::Completed =>
            {
                saw_completed_upsert = true;
            }
            _ => {}
        }
    }
    assert!(saw_turn2_reply);
    assert!(saw_completed_upsert);

    // Also verify explicit parent `send_message` resume flips Completed -> Running immediately.
    let mut monitors = HashMap::new();
    monitors.insert(sub_id.to_string(), entry);
    resume_agy_subagent_monitor(sub_id, &mut monitors, &tx).await;
    assert_eq!(
        monitors[sub_id].desc.status,
        ProviderSubagentStatus::Running
    );
    assert!(monitors[sub_id].monitor.in_wakeup);

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn manage_subagents_kill_and_kill_all_mark_running_subagents_canceled() {
    let tmp = std::env::temp_dir().join(format!(
        "orbit_agy_cancel_sub_{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let logs = tmp.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("mkdir logs");
    let transcript = logs.join("transcript_full.jsonl");

    // Parent invokes two subagents, then calls manage_subagents(kill) on sub_1, then kill_all on sub_2
    let lines = [
        json!({
            "step_index": 0,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [
                { "name": "invoke_subagent", "args": { "Role": "Worker 1", "Prompt": "Do A" } },
                { "name": "invoke_subagent", "args": { "Role": "Worker 2", "Prompt": "Do B" } }
            ]
        }),
        json!({
            "step_index": 1,
            "type": "GENERIC",
            "status": "DONE",
            "content": "Created the following subagent: {\"conversationId\": \"11111111-1111-1111-1111-111111111111\"}"
        }),
        json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "DONE",
            "content": "Created the following subagent: {\"conversationId\": \"22222222-2222-2222-2222-222222222222\"}"
        }),
        json!({
            "step_index": 3,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [
                {
                    "name": "manage_subagents",
                    "args": {
                        "Action": "kill",
                        "ConversationIds": ["11111111-1111-1111-1111-111111111111"]
                    }
                }
            ]
        }),
        json!({
            "step_index": 4,
            "type": "GENERIC",
            "status": "DONE",
            "content": "Killed subagent 11111111-1111-1111-1111-111111111111"
        }),
    ]
    .iter()
    .map(ToString::to_string)
    .collect::<Vec<_>>()
    .join("\n")
        + "\n";
    std::fs::write(&transcript, lines).expect("write transcript");

    let mut monitor = AgyTranscriptMonitor::from_brain_dir_with_session(tmp.clone(), "sess_c");
    let deltas1 = monitor.poll_foreground_bg_deltas();
    assert!(deltas1.iter().any(|d| matches!(
        d,
        BgTaskDelta::SubagentsCanceled { ids: Some(ids) }
            if ids.as_slice() == ["11111111-1111-1111-1111-111111111111"]
    )));

    let mut wakeup_tools = WakeupToolRegistry::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let (evt_tx, mut evt_rx) = mpsc::channel(32);

    apply_foreground_bg_deltas(
        "ag_parent",
        deltas1,
        &mut wakeup_tools,
        &mut bg_tracker,
        &mut tool_cache,
        &mut subagent_monitors,
        &evt_tx,
    )
    .await;

    assert_eq!(
        subagent_monitors["11111111-1111-1111-1111-111111111111"]
            .desc
            .status,
        ProviderSubagentStatus::Canceled
    );
    assert_eq!(
        subagent_monitors["22222222-2222-2222-2222-222222222222"]
            .desc
            .status,
        ProviderSubagentStatus::Running
    );
    while evt_rx.try_recv().is_ok() {}

    // Now append `manage_subagents(Action: "kill_all")`
    {
        use std::io::Write;
        let mut f = std::fs::OpenOptions::new()
            .append(true)
            .open(&transcript)
            .expect("open append");
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 5,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "tool_calls": [
                    { "name": "manage_subagents", "args": { "Action": "kill_all" } }
                ]
            })
        )
        .expect("w5");
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 6,
                "type": "GENERIC",
                "status": "DONE",
                "content": "Killed all subagents"
            })
        )
        .expect("w6");
    }

    let deltas2 = monitor.poll_foreground_bg_deltas();
    apply_foreground_bg_deltas(
        "ag_parent",
        deltas2,
        &mut wakeup_tools,
        &mut bg_tracker,
        &mut tool_cache,
        &mut subagent_monitors,
        &evt_tx,
    )
    .await;

    assert_eq!(
        subagent_monitors["22222222-2222-2222-2222-222222222222"]
            .desc
            .status,
        ProviderSubagentStatus::Canceled
    );
    let mut saw_canceled_2 = false;
    while let Ok(ev) = evt_rx.try_recv() {
        if let DriverEvent::ProviderSubagentUpsert(d) = ev
            && d.subagent_id == "22222222-2222-2222-2222-222222222222"
            && d.status == ProviderSubagentStatus::Canceled
        {
            saw_canceled_2 = true;
        }
    }
    assert!(saw_canceled_2);
    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn foreground_checkpoint_emits_compaction_notice() {
    let tmp = std::env::temp_dir().join(format!(
        "orbit_agy_fg_ckpt_{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let logs = tmp.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("mkdir logs");
    let transcript = logs.join("transcript_full.jsonl");
    std::fs::write(
        &transcript,
        format!(
            "{}\n",
            json!({
                "step_index": 12,
                "type": "CHECKPOINT",
                "status": "DONE"
            })
        ),
    )
    .expect("write checkpoint");

    let mut monitor = AgyTranscriptMonitor::from_brain_dir_with_session(tmp.clone(), "sess_cp");
    let deltas = monitor.poll_foreground_bg_deltas();
    assert!(
        deltas
            .iter()
            .any(|d| matches!(d, BgTaskDelta::Compacted { manual: false }))
    );

    let mut wakeup_tools = WakeupToolRegistry::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let (evt_tx, mut evt_rx) = mpsc::channel(8);

    apply_foreground_bg_deltas(
        "ag_parent",
        deltas,
        &mut wakeup_tools,
        &mut bg_tracker,
        &mut tool_cache,
        &mut subagent_monitors,
        &evt_tx,
    )
    .await;

    let notice = evt_rx.try_recv().expect("compaction notice emitted");
    assert!(matches!(
        notice,
        DriverEvent::Notice { level, message }
            if level == "compaction" && message == "Context compacted automatically"
    ));

    // Manual `/compact` followed by `CHECKPOINT` must emit manual "Context compacted"
    let manual_append = format!(
        "{}\n{}\n",
        json!({
            "step_index": 13,
            "type": "USER_INPUT",
            "status": "DONE",
            "content": "<USER_REQUEST>\n/compact\n</USER_REQUEST>\n<ADDITIONAL_METADATA>now</ADDITIONAL_METADATA>"
        }),
        json!({
            "step_index": 14,
            "type": "CHECKPOINT",
            "status": "DONE"
        })
    );
    let mut existing = std::fs::read_to_string(&transcript).expect("read transcript");
    existing.push_str(&manual_append);
    std::fs::write(&transcript, existing).expect("append manual compact checkpoint");

    let manual_deltas = monitor.poll_foreground_bg_deltas();
    assert!(
        manual_deltas
            .iter()
            .any(|d| matches!(d, BgTaskDelta::Compacted { manual: true }))
    );
    apply_foreground_bg_deltas(
        "ag_parent",
        manual_deltas,
        &mut wakeup_tools,
        &mut bg_tracker,
        &mut tool_cache,
        &mut subagent_monitors,
        &evt_tx,
    )
    .await;
    let manual_notice = evt_rx.try_recv().expect("manual compaction notice emitted");
    assert!(matches!(
        manual_notice,
        DriverEvent::Notice { level, message }
            if level == "compaction" && message == "Context compacted"
    ));

    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn manage_subagents_name_normalization_and_output_uuid_fallback_work() {
    assert!(is_manage_subagents_tool_name("manage_subagents"));
    assert!(is_manage_subagents_tool_name(
        "default_api:manage_subagents"
    ));
    assert!(is_manage_subagents_tool_name("Run manage_subagents"));
    assert!(is_manage_subagents_tool_name(
        "mcp__orbit__manage_subagents"
    ));
    assert!(!is_manage_subagents_tool_name("invoke_subagent"));

    let fallback = extract_manage_subagents_cancel(
        Some(&json!({ "Action": "kill" })),
        Some("Terminated subagent aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee cleanly."),
    );
    assert_eq!(
        fallback,
        Some(Some(vec!["aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee".into()]))
    );
    assert_eq!(
        extract_manage_subagents_cancel(Some(&json!({ "Action": "kill_all" })), None),
        Some(None)
    );
}

#[tokio::test]
async fn failed_invoke_subagent_never_registers_running_monitor_and_acp_kill_all_cancels_from_cached_args()
 {
    let mut wakeup_tools = WakeupToolRegistry::default();
    let mut replay_filter = PostWakeupAcpReplayFilter::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState::default();
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors: HashMap<String, AgySubagentMonitorEntry> = HashMap::new();
    let mut last_ask = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(32);

    // 1. Initial `invoke_subagent` starts cleanly
    let invoke_start = json!({
        "sessionUpdate": "tool_call",
        "toolCallId": "call_sub_fail_1",
        "title": "Run invoke_subagent",
        "status": "in_progress",
        "rawInput": {
            "Role": "Stage File Drop Unifier",
            "Prompt": "Upgrade file drop"
        }
    });
    handle_acp_session_update(
        "ag_parent",
        "sess_parent",
        &invoke_start,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask,
        &evt_tx,
    )
    .await;
    let _ = evt_rx.try_recv();

    // 2. Failed `invoke_subagent` whose error text mentions an aborted cascade UUID must NOT
    // scrape that UUID into `child_agent_id` or register a stuck `Running` monitor.
    let invoke_failed = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": "call_sub_fail_1",
        "title": "Run invoke_subagent",
        "status": "failed",
        "content": [{
            "type": "content",
            "content": {
                "type": "text",
                "text": "Encountered error in step execution: failed to create subagent conversation: created trajectory for cascade 1d30b95b-2118-463a-aabb-e8cd72ba25da"
            }
        }]
    });
    handle_acp_session_update(
        "ag_parent",
        "sess_parent",
        &invoke_failed,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask,
        &evt_tx,
    )
    .await;
    assert!(
        subagent_monitors.is_empty(),
        "failed invoke_subagent must never register a Running subagent monitor"
    );
    match evt_rx.try_recv().expect("failed subagent tool call event") {
        DriverEvent::ToolCall {
            status,
            detail: ToolCallDetail::Subagent { child_agent_id, .. },
            ..
        } => {
            assert_eq!(status, ToolCallStatus::Failed);
            assert!(
                child_agent_id.is_none(),
                "failed invoke_subagent must not scrape aborted cascade UUID"
            );
        }
        other => panic!("unexpected event: {other:?}"),
    }

    // 3. Register a legitimate running subagent, then complete `manage_subagents(Action=kill_all)`
    // where ACP's `tool_call_update` omits `rawInput` (must fall back to cached `arguments_json`).
    let live_id = "aaaaaaaa-1111-2222-3333-444444444444";
    register_agy_subagent_monitor_in_dir(
        "ag_parent",
        live_id,
        "Live Worker",
        "Do work",
        false,
        false,
        None,
        &mut subagent_monitors,
        &evt_tx,
    )
    .await;
    while evt_rx.try_recv().is_ok() {}
    assert_eq!(
        subagent_monitors[live_id].desc.status,
        ProviderSubagentStatus::Running
    );

    let manage_start = json!({
        "sessionUpdate": "tool_call",
        "toolCallId": "call_kill_all",
        "title": "Run manage_subagents",
        "status": "in_progress",
        "rawInput": { "Action": "kill_all" }
    });
    handle_acp_session_update(
        "ag_parent",
        "sess_parent",
        &manage_start,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask,
        &evt_tx,
    )
    .await;
    while evt_rx.try_recv().is_ok() {}

    let manage_done_without_raw_input = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": "call_kill_all",
        "title": "Run manage_subagents",
        "status": "completed",
        "rawOutput": "All subagents killed."
    });
    handle_acp_session_update(
        "ag_parent",
        "sess_parent",
        &manage_done_without_raw_input,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask,
        &evt_tx,
    )
    .await;
    assert_eq!(
        subagent_monitors[live_id].desc.status,
        ProviderSubagentStatus::Canceled,
        "completed manage_subagents(kill_all) without rawInput must cancel via cached args"
    );

    // 4. Transcript monitor must ignore `ERROR` `GENERIC` steps for `invoke_subagent`
    let tmp =
        std::env::temp_dir().join(format!("orbit_subagent_err_step_{}", uuid::Uuid::new_v4()));
    let logs = tmp.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("create logs dir");
    let transcript = logs.join("transcript_full.jsonl");
    let lines = [
        json!({
            "step_index": 0,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [{
                "id": "tc_sub_err",
                "name": "invoke_subagent",
                "args": { "Role": "Broken Worker", "Prompt": "Try spawn" }
            }]
        }),
        json!({
            "step_index": 1,
            "type": "GENERIC",
            "status": "ERROR",
            "content": "failed to create subagent conversation: conversationId=47f25ee2-c3f4-438b-ae53-9045d89a172e"
        }),
    ]
    .iter()
    .map(Value::to_string)
    .collect::<Vec<_>>()
    .join("\n")
        + "\n";
    std::fs::write(&transcript, lines).expect("write transcript");
    let mut monitor = AgyTranscriptMonitor::from_brain_dir_with_session(tmp.clone(), "sess_e");
    let deltas = monitor.poll_foreground_bg_deltas();
    assert!(
        !deltas
            .iter()
            .any(|d| matches!(d, BgTaskDelta::SubagentSpawned { .. })),
        "ERROR invoke_subagent transcript step must never emit SubagentSpawned"
    );
    let _ = std::fs::remove_dir_all(&tmp);
}

#[cfg(unix)]
#[tokio::test]
async fn agy_interrupt_and_active_interrupt_prompt_clear_stale_queue_and_finalize_without_shift() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id: String = uuid::Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let sock_path = std::env::temp_dir().join(format!("o_agy_iq_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    let received_prompts: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let prompts_bg = Arc::clone(&received_prompts);
    let cancel_count = Arc::new(AtomicU64::new(0));
    let cancel_bg = Arc::clone(&cancel_count);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        let mut inflight_prompt_id: Option<Value> = None;

        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw_line) else {
                continue;
            };
            if let ShimFrame::WriteStdin { line, .. } = frame {
                let Ok(req) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                match method {
                    "initialize" => {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "id": req["id"],
                                "result": { "protocolVersion": 1 }
                            }),
                        )
                        .await;
                    }
                    "session/new" => {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "id": req["id"],
                                "result": {
                                    "sessionId": "sess-int-test",
                                    "models": {
                                        "currentModelId": "gemini-3.1-pro",
                                        "availableModels": [{ "modelId": "gemini-3.1-pro" }]
                                    }
                                }
                            }),
                        )
                        .await;
                    }
                    "session/prompt" => {
                        let text = req
                            .pointer("/params/prompt/0/text")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string();
                        prompts_bg.lock().await.push(text.clone());
                        if text.starts_with("SLOW_") {
                            // Emit a partial streaming chunk and hold the RPC open until `session/cancel`
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": "sess-int-test",
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": format!("partial:{text}") }
                                        }
                                    }
                                }),
                            )
                            .await;
                            inflight_prompt_id = Some(req["id"].clone());
                        } else {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": "sess-int-test",
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": format!("reply:{text}") }
                                        }
                                    }
                                }),
                            )
                            .await;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "id": req["id"],
                                    "result": { "stopReason": "end_turn" }
                                }),
                            )
                            .await;
                        }
                    }
                    "session/cancel" => {
                        cancel_bg.fetch_add(1, Ordering::SeqCst);
                        if let Some(pid) = inflight_prompt_id.take() {
                            // Emit a trailing chunk right before cancel completes to verify it is dropped!
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": "sess-int-test",
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": "TRAILING_LEAK_MUST_DROP" }
                                        }
                                    }
                                }),
                            )
                            .await;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "id": pid,
                                    "result": { "stopReason": "cancelled" }
                                }),
                            )
                            .await;
                        }
                    }
                    _ => {}
                }
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect mock shim");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let seq_tracker = Arc::new(AtomicU64::new(0));
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_int_test".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::clone(&seq_tracker),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };

    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    // Case 1: Start SLOW_1, queue STALE_QUEUED, then send DriverCommand::Interrupt ->
    // partial text must finalize immediately, STALE_QUEUED must be cleared, and trailing leak dropped!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_slow_1".into(),
            prompt: "SLOW_1".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send slow 1");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("slow 1 stream")
            .expect("ev");
        if matches!(
            ev,
            DriverEvent::AssistantText {
                ref text,
                streaming: true,
                ..
            } if text == "partial:SLOW_1"
        ) {
            break;
        }
    }
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_stale_q".into(),
            prompt: "STALE_QUEUED_MUST_NOT_RUN".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("queue stale");
    cmd_tx
        .send(DriverCommand::Interrupt)
        .await
        .expect("interrupt");

    let mut saw_partial_final = false;
    let mut saw_trailing_leak = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("interrupt settle")
            .expect("ev");
        match ev {
            DriverEvent::AssistantText {
                text,
                streaming: false,
                ..
            } if text == "partial:SLOW_1" => saw_partial_final = true,
            DriverEvent::AssistantText { text, .. } if text.contains("TRAILING_LEAK_MUST_DROP") => {
                saw_trailing_leak = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => break,
            _ => {}
        }
    }
    assert!(
        saw_partial_final,
        "Interrupt must finalize partial msg_accum"
    );
    assert!(
        !saw_trailing_leak,
        "trailing chunks during cancel teardown must be dropped"
    );

    // Case 2: Start SLOW_2, queue FIFO_PRESERVED, then preempt directly with
    // ActiveTurnBehavior::Interrupt -> REPLACEMENT_NOW must execute immediately ahead of
    // FIFO_PRESERVED, and FIFO_PRESERVED must NOT be lost (it runs right after)!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_slow_2".into(),
            prompt: "SLOW_2".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send slow 2");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("slow 2 stream")
            .expect("ev");
        if matches!(
            ev,
            DriverEvent::AssistantText {
                ref text,
                streaming: true,
                ..
            } if text == "partial:SLOW_2"
        ) {
            break;
        }
    }
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fifo_2".into(),
            prompt: "FIFO_PRESERVED".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("queue fifo 2");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_replace".into(),
            prompt: "REPLACEMENT_NOW".into(),
            behavior: ActiveTurnBehavior::Interrupt,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send interrupt replacement");

    let mut saw_slow2_final = false;
    let mut saw_replacement_reply = false;
    let mut saw_fifo_reply = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("replace settle")
            .expect("ev");
        match ev {
            DriverEvent::AssistantText {
                text,
                streaming: false,
                ..
            } if text == "partial:SLOW_2" => saw_slow2_final = true,
            DriverEvent::AssistantText {
                text,
                streaming: false,
                ..
            } if text == "reply:REPLACEMENT_NOW" => saw_replacement_reply = true,
            DriverEvent::AssistantText {
                text,
                streaming: false,
                ..
            } if text == "reply:FIFO_PRESERVED" => saw_fifo_reply = true,
            DriverEvent::AssistantText { text, .. } if text.contains("TRAILING_LEAK_MUST_DROP") => {
                panic!("trailing leak must not appear after replacement prompt");
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => break,
            _ => {}
        }
    }
    assert!(saw_slow2_final);
    assert!(saw_replacement_reply);
    assert!(
        saw_fifo_reply,
        "accepted FIFO queue entry must be preserved after Interrupt replacement"
    );

    let prompts = received_prompts.lock().await;
    assert_eq!(
        *prompts,
        vec![
            "SLOW_1".to_string(),
            "SLOW_2".to_string(),
            "REPLACEMENT_NOW".to_string(),
            "FIFO_PRESERVED".to_string(),
        ],
        "Stop clears queue; Interrupt replacement runs immediately ahead of preserved FIFO queue"
    );
    assert_eq!(cancel_count.load(Ordering::SeqCst), 2);
    assert!(is_send_message_tool_name("Send message"));
    assert!(is_send_message_tool_name("Run send message"));
    assert!(is_send_message_tool_name("send message to subagent"));

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[cfg(unix)]
#[tokio::test]
async fn agy_agent_steer_degrades_to_queue_and_interrupt_and_drain_queue_preserves_fifo() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id: String = uuid::Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let sock_path = std::env::temp_dir().join(format!("o_agy_deliv_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    let received_prompts: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let prompts_bg = Arc::clone(&received_prompts);
    let cancel_count = Arc::new(AtomicU64::new(0));
    let cancel_bg = Arc::clone(&cancel_count);
    let (release_think_tx, mut release_think_rx) = mpsc::channel::<()>(4);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        let mut inflight_prompt_id: Option<Value> = None;

        loop {
            tokio::select! {
                _ = release_think_rx.recv() => {
                    if let Some(pid) = inflight_prompt_id.take() {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": "sess-deliv-1",
                                    "update": {
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": { "type": "text", "text": "done:THINK_SLOW" }
                                    }
                                }
                            }),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "id": pid,
                                "result": { "stopReason": "end_turn" }
                            }),
                        )
                        .await;
                    }
                }
                maybe_line = lines.next_line() => {
                    let Ok(Some(raw_line)) = maybe_line else { break; };
                    let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw_line) else {
                        continue;
                    };
                    let Ok(req) = serde_json::from_str::<Value>(&line) else { continue; };
                    let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                    match method {
                        "initialize" => {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "id": req["id"],
                                    "result": { "protocolVersion": 1 }
                                }),
                            )
                            .await;
                        }
                        "session/new" => {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "id": req["id"],
                                    "result": {
                                        "sessionId": "sess-deliv-1",
                                        "models": {
                                            "currentModelId": "gemini-3.1-pro",
                                            "availableModels": [{ "modelId": "gemini-3.1-pro" }]
                                        }
                                    }
                                }),
                            )
                            .await;
                        }
                        "session/prompt" => {
                            let text = req
                                .pointer("/params/prompt/0/text")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string();
                            // Real `agy acp` completes any prior in-flight `session/prompt`
                            // immediately with `end_turn` when a concurrent steer arrives.
                            if let Some(prev_pid) = inflight_prompt_id.take() {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": prev_pid,
                                        "result": { "stopReason": "end_turn" }
                                    }),
                                )
                                .await;
                            }
                            prompts_bg.lock().await.push(text.clone());
                            if text.starts_with("THINK_") {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": "sess-deliv-1",
                                            "update": {
                                                "sessionUpdate": "agent_thought_chunk",
                                                "content": { "type": "text", "text": "thinking..." }
                                            }
                                        }
                                    }),
                                )
                                .await;
                                inflight_prompt_id = Some(req["id"].clone());
                            } else if text.starts_with("SLOW_") {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": "sess-deliv-1",
                                            "update": {
                                                "sessionUpdate": "agent_thought_chunk",
                                                "content": { "type": "text", "text": format!("thinking:{text}") }
                                            }
                                        }
                                    }),
                                )
                                .await;
                                inflight_prompt_id = Some(req["id"].clone());
                            } else {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": "sess-deliv-1",
                                            "update": {
                                                "sessionUpdate": "agent_message_chunk",
                                                "content": { "type": "text", "text": format!("reply:{text}") }
                                            }
                                        }
                                    }),
                                )
                                .await;
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "stopReason": "end_turn" }
                                    }),
                                )
                                .await;
                            }
                        }
                        "session/cancel" => {
                            cancel_bg.fetch_add(1, Ordering::SeqCst);
                            if let Some(pid) = inflight_prompt_id.take() {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": pid,
                                        "result": { "stopReason": "cancelled" }
                                    }),
                                )
                                .await;
                            }
                        }
                        _ => {
                            if let Some(id) = req.get("id") {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": id,
                                        "result": {}
                                    }),
                                )
                                .await;
                            }
                        }
                    }
                }
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect mock shim");
    let (cmd_tx, cmd_rx) = mpsc::channel(32);
    let (evt_tx, mut evt_rx) = mpsc::channel(128);
    let seq_tracker = Arc::new(AtomicU64::new(0));
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_deliv_test".into(),
        provider: ProviderKind::Antigravity,
        executable: PathBuf::from("/bin/true"),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("gemini-3.1-pro".into()),
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: seq_tracker,
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));

    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    // Phase A: Long thinking turn + Agent Queue -> 0 session/cancel, Queued -> Dispatched -> Settled
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_think".into(),
            prompt: "THINK_SLOW".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send think");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("think chunk")
            .expect("ev");
        if matches!(ev, DriverEvent::ThinkingText { .. }) {
            break;
        }
    }
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_ag_q1".into(),
            prompt: "AGENT_Q1".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["msg_ag_q1".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("queue agent msg");
    tokio::time::sleep(Duration::from_millis(60)).await;
    assert_eq!(cancel_count.load(Ordering::SeqCst), 0);
    assert_eq!(
        received_prompts.lock().await.len(),
        1,
        "queued agent msg must not dispatch while THINK_SLOW is active"
    );
    release_think_tx.send(()).await.expect("release think");

    let mut phase_a_statuses = Vec::new();
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("phase a settle")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status,
                blocking_turn_id,
                ..
            } if message_ids == vec!["msg_ag_q1".to_string()] => {
                phase_a_statuses.push((status, blocking_turn_id));
            }
            DriverEvent::StatusChanged(AgentStatus::Idle)
                if phase_a_statuses
                    .iter()
                    .any(|(s, _)| *s == AgentMessageDeliveryStatus::Settled) =>
            {
                break;
            }
            _ => {}
        }
    }
    assert_eq!(cancel_count.load(Ordering::SeqCst), 0);
    assert_eq!(
        phase_a_statuses,
        vec![
            (
                AgentMessageDeliveryStatus::Queued,
                Some("t_think".to_string())
            ),
            (AgentMessageDeliveryStatus::Dispatched, None),
            (AgentMessageDeliveryStatus::Settled, None),
        ]
    );

    // Phase B: Agent Steer degrades to Queue (0 cancel), then Human Steer preempts first!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_slow_b".into(),
            prompt: "SLOW_B".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send slow b");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("slow b thinking")
            .expect("ev");
        if matches!(ev, DriverEvent::ThinkingText { .. }) {
            break;
        }
    }
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_ag_steer".into(),
            prompt: "AGENT_DEGRADED_STEER".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Agent,
            message_ids: vec!["msg_ag_steer".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("agent steer");
    let queued_ev = loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("degraded queued")
            .expect("ev");
        if let DriverEvent::PromptDeliveryUpdated {
            message_ids,
            status,
            blocking_turn_id,
            ..
        } = ev
            && message_ids == vec!["msg_ag_steer".to_string()]
        {
            break (status, blocking_turn_id);
        }
    };
    assert_eq!(
        queued_ev,
        (
            AgentMessageDeliveryStatus::Queued,
            Some("t_slow_b".to_string())
        )
    );
    assert_eq!(
        cancel_count.load(Ordering::SeqCst),
        0,
        "PromptOrigin::Agent Steer MUST degrade to Queue with zero session/cancel"
    );

    // Now Human Steer -> native concurrent session/prompt (0 cancel!), HUMAN_NOW runs 1st,
    // AGENT_DEGRADED_STEER runs 2nd once HUMAN_NOW settles.
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_human_steer".into(),
            prompt: "HUMAN_NOW".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("human steer");
    let mut steer_statuses = Vec::new();
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("phase b settle")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status,
                ..
            } if message_ids == vec!["msg_ag_steer".to_string()] => {
                steer_statuses.push(status);
            }
            DriverEvent::StatusChanged(AgentStatus::Idle)
                if steer_statuses.contains(&AgentMessageDeliveryStatus::Settled) =>
            {
                break;
            }
            _ => {}
        }
    }
    assert_eq!(
        cancel_count.load(Ordering::SeqCst),
        0,
        "Human Steer on agy acp MUST use native concurrent session/prompt with zero session/cancel"
    );
    assert_eq!(
        steer_statuses,
        vec![
            AgentMessageDeliveryStatus::Dispatched,
            AgentMessageDeliveryStatus::Settled,
        ]
    );

    // Phase C: 2 queued agent messages + InterruptAndDrainQueue -> 1 cancel, FIFO drain
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_slow_c".into(),
            prompt: "SLOW_C".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send slow c");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("slow c thinking")
            .expect("ev");
        if matches!(ev, DriverEvent::ThinkingText { .. }) {
            break;
        }
    }
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fifo_c1".into(),
            prompt: "FIFO_C1".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["msg_c1".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("q c1");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fifo_c2".into(),
            prompt: "FIFO_C2".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["msg_c2".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("q c2");
    cmd_tx
        .send(DriverCommand::InterruptAndDrainQueue)
        .await
        .expect("interrupt and drain");

    let mut c1_states = Vec::new();
    let mut c2_states = Vec::new();
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("phase c settle")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status,
                ..
            } => {
                if message_ids == vec!["msg_c1".to_string()] {
                    c1_states.push(status);
                } else if message_ids == vec!["msg_c2".to_string()] {
                    c2_states.push(status);
                }
            }
            DriverEvent::StatusChanged(AgentStatus::Idle)
                if c2_states.contains(&AgentMessageDeliveryStatus::Settled) =>
            {
                break;
            }
            _ => {}
        }
    }
    assert_eq!(cancel_count.load(Ordering::SeqCst), 1);
    assert_eq!(
        c1_states,
        vec![
            AgentMessageDeliveryStatus::Queued,
            AgentMessageDeliveryStatus::Dispatched,
            AgentMessageDeliveryStatus::Settled,
        ]
    );
    assert_eq!(
        c2_states,
        vec![
            AgentMessageDeliveryStatus::Queued,
            AgentMessageDeliveryStatus::Dispatched,
            AgentMessageDeliveryStatus::Settled,
        ]
    );

    // Phase D: hard Interrupt drops queued messages
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_slow_d".into(),
            prompt: "SLOW_D".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send slow d");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("slow d thinking")
            .expect("ev");
        if matches!(ev, DriverEvent::ThinkingText { .. }) {
            break;
        }
    }
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_drop".into(),
            prompt: "MUST_DROP".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["msg_drop".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("queue drop");
    cmd_tx
        .send(DriverCommand::Interrupt)
        .await
        .expect("hard stop");
    let mut saw_dropped = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("phase d settle")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status,
                ..
            } if message_ids == vec!["msg_drop".to_string()]
                && status == AgentMessageDeliveryStatus::Dropped =>
            {
                saw_dropped = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_dropped => break,
            _ => {}
        }
    }
    assert!(saw_dropped);

    let prompts = received_prompts.lock().await;
    assert_eq!(
        *prompts,
        vec![
            "THINK_SLOW".to_string(),
            "AGENT_Q1".to_string(),
            "SLOW_B".to_string(),
            "HUMAN_NOW".to_string(),
            "AGENT_DEGRADED_STEER".to_string(),
            "SLOW_C".to_string(),
            "FIFO_C1".to_string(),
            "FIFO_C2".to_string(),
            "SLOW_D".to_string(),
        ]
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[test]
fn background_task_tracker_labels_timers_separately_from_bash_tasks() {
    let mut tracker = BackgroundTaskTracker::default();
    tracker.record_started_with_expiry(
        "s1/task-1".into(),
        None,
        None,
        Some(BackgroundTaskInfo {
            task_id: Some("s1/task-1".into()),
            label: Some("Timer: 5m, Prompt: Check status".into()),
            log_path: None,
        }),
        Some(Utc::now() + chrono::Duration::minutes(5)),
    );
    assert_eq!(
        tracker.blocking_waiting_summary(),
        AgentWaitingSummary {
            timers: 1,
            ..Default::default()
        }
    );

    tracker.record_started_with_expiry(
        "s1/task-2".into(),
        None,
        None,
        Some(BackgroundTaskInfo {
            task_id: Some("s1/task-2".into()),
            label: Some("Cron: */5 * * * *".into()),
            log_path: None,
        }),
        None,
    );
    assert_eq!(
        tracker.blocking_waiting_summary(),
        AgentWaitingSummary {
            timers: 2,
            ..Default::default()
        }
    );

    // Adding a non-timer background task preserves BOTH timers AND background_tasks independently
    tracker.record_started(
        "s1/task-3".into(),
        None,
        None,
        Some(BackgroundTaskInfo {
            task_id: Some("s1/task-3".into()),
            label: Some("ffmpeg render".into()),
            log_path: None,
        }),
    );
    assert_eq!(
        tracker.blocking_waiting_summary(),
        AgentWaitingSummary {
            timers: 2,
            background_tasks: 1,
            ..Default::default()
        }
    );
}

#[test]
fn wakeup_monitor_settles_idle_timer_without_trailing_done_planner_step() {
    let dir = std::env::temp_dir().join(format!(
        "orbit_wake_settle_test_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let logs = dir.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("mkdir");
    let full_path = logs.join("transcript_full.jsonl");
    let sess = "sess_wake_settle";

    let content = [
        json!({
            "step_index": 1,
            "type": "USER_INPUT",
            "status": "DONE",
            "content": "Wait 5m then check"
        }),
        json!({
            "step_index": 2,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "",
            "tool_calls": [{ "id": "call_sched_1", "name": "schedule", "args": { "DurationSeconds": 300, "Prompt": "check" } }]
        }),
    ]
    .iter()
    .map(Value::to_string)
    .collect::<Vec<_>>()
    .join("\n")
        + "\n";
    std::fs::write(&full_path, &content).expect("write");

    let mut monitor = AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), sess);
    monitor.sync_silent();
    assert!(!monitor.in_wakeup);

    // Append wakeup + schedule re-arm without trailing PLANNER_RESPONSE(DONE)
    let append = [
        json!({
            "step_index": 3,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "[SYSTEM_MESSAGE]\nTimer fired"
        }),
        json!({
            "step_index": 4,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "",
            "tool_calls": [{ "id": "call_sched_2", "name": "schedule", "args": { "DurationSeconds": 120, "Prompt": "check again" } }]
        }),
        json!({
            "step_index": 5,
            "type": "GENERIC",
            "status": "RUNNING",
            "content": format!("Tool is running as a background task with task id: {sess}/task-88\nTask Description: Timer: 2m")
        }),
    ]
    .iter()
    .map(Value::to_string)
    .collect::<Vec<_>>()
    .join("\n")
        + "\n";
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(&full_path)
        .expect("open append");
    std::io::Write::write_all(&mut f, append.as_bytes()).expect("append");

    let steps = monitor.poll_post_turn_wakeup();
    assert!(
        steps
            .iter()
            .any(|s| matches!(s, WakeupStep::Started { .. }))
    );
    assert!(monitor.in_wakeup);
    assert!(monitor.pending_tools.is_empty());
    assert!(!monitor.active_bg_tasks.is_empty());

    // Simulate idle grace elapsed -> monitor settles back to waiting:timer state
    let mut settled_out = Vec::new();
    monitor.check_wakeup_idle_settle(
        &mut settled_out,
        Instant::now() + WAKEUP_IDLE_SETTLE_GRACE + Duration::from_secs(1),
    );
    assert!(!monitor.in_wakeup);
    assert!(settled_out.iter().any(|s| matches!(s, WakeupStep::Settled)));

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn map_agy_tool_detail_preserves_explicit_shell_cwd() {
    let detail = map_agy_tool_detail(
        &json!({
            "kind": "execute",
            "title": "Run shell command",
            "rawInput": {
                "CommandLine": "cargo test",
                "Cwd": "/outside/other-repo"
            }
        }),
        None,
    );
    match detail {
        ToolCallDetail::Shell { command, cwd, .. } => {
            assert_eq!(command, "cargo test");
            assert_eq!(cwd.as_deref(), Some("/outside/other-repo"));
        }
        other => panic!("expected Shell detail, got {other:?}"),
    }
}

#[tokio::test]
async fn agy_interrupt_and_drain_queue_clears_bg_tracker_and_returns_idle_on_empty_queue() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let tmp_data = std::env::temp_dir().join(format!("o_agy_empty_iq_{short_id}"));
    let sess_id = format!("sess-empty-iq-{short_id}");
    let logs_dir = tmp_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let transcript_path = logs_dir.join("transcript_full.jsonl");
    let sock_path = std::env::temp_dir().join(format!("o_agy_empty_iq_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let prompts_seen: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let prompts_bg = Arc::clone(&prompts_seen);
    let tx_path = transcript_path.clone();
    let sess_srv = sess_id.clone();

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut inflight_prompt_id: Option<Value> = None;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) =
                serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } }),
                    )
                    .await;
                }
                "session/new" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": sess_srv } }),
                    )
                    .await;
                }
                "session/prompt" => {
                    let text = req
                        .pointer("/params/prompt/0/text")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    prompts_bg.lock().await.push(text.clone());
                    if text == "START_BG_TURN" {
                        inflight_prompt_id = Some(req["id"].clone());
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": sess_srv,
                                    "update": {
                                        "sessionUpdate": "tool_call",
                                        "toolCallId": "call_bg_empty_iq",
                                        "kind": "execute",
                                        "status": "in_progress",
                                        "rawInput": { "CommandLine": "sleep 60" }
                                    }
                                }
                            }),
                        )
                        .await;
                        tokio::time::sleep(Duration::from_millis(50)).await;
                        let lines = [
                            json!({
                                "step_index": 0,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "",
                                "tool_calls": [{
                                    "id": "t_bg_1",
                                    "name": "run_command",
                                    "args": { "CommandLine": "sleep 60" }
                                }]
                            }),
                            json!({
                                "step_index": 1,
                                "type": "GENERIC",
                                "status": "RUNNING",
                                "content": format!("Tool is running as a background task with task id: {sess_srv}/task-1\nTask Description: sleep 60")
                            }),
                        ]
                        .iter()
                        .map(Value::to_string)
                        .collect::<Vec<_>>()
                        .join("\n")
                            + "\n";
                        std::fs::write(&tx_path, lines).expect("write transcript");
                    } else {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": sess_srv,
                                    "update": {
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": { "type": "text", "text": format!("reply:{text}") }
                                    }
                                }
                            }),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "stopReason": "end_turn" } }),
                        )
                        .await;
                    }
                }
                "session/cancel" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": req["id"], "result": {} }),
                    )
                    .await;
                    if let Some(pid) = inflight_prompt_id.take() {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "jsonrpc": "2.0", "id": pid, "result": { "stopReason": "cancelled" } }),
                        )
                        .await;
                    }
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let seq_tracker = Arc::new(AtomicU64::new(0));
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        tmp_data.to_string_lossy().to_string(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_empty_iq".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: seq_tracker,
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };

    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "START_BG_TURN".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send t1");

    // Wait until transcript poller binds `sess-empty-iq/task-1` onto `call_bg_empty_iq`.
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("bg task attach timeout")
            .expect("ev");
        if matches!(
            ev,
            DriverEvent::ToolCall {
                ref call_id,
                status: ToolCallStatus::Running,
                background_task: Some(_),
                ..
            } if call_id == "call_bg_empty_iq"
        ) {
            break;
        }
    }

    // Send InterruptAndDrainQueue with an EMPTY queue: must settle to Idle, NOT bgwait!
    cmd_tx
        .send(DriverCommand::InterruptAndDrainQueue)
        .await
        .expect("send interrupt and drain");

    let mut settled_idle = false;
    let mut entered_bgwait = false;
    let mut reconciled_bg = false;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(4), evt_rx.recv()).await {
        match ev {
            DriverEvent::ReconcileBackgroundTasks(items)
                if items
                    .iter()
                    .any(|(id, st)| id == "call_bg_empty_iq" && *st == ToolCallStatus::Failed) =>
            {
                reconciled_bg = true;
            }
            DriverEvent::ToolCall {
                call_id,
                status: ToolCallStatus::Failed,
                ..
            } if call_id == "call_bg_empty_iq" => {
                reconciled_bg = true;
            }
            DriverEvent::StatusChanged(
                AgentStatus::Waiting { .. } | AgentStatus::AutonomousWakeup { .. },
            ) => {
                entered_bgwait = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => {
                settled_idle = true;
                break;
            }
            _ => {}
        }
    }
    assert!(
        settled_idle,
        "empty-queue InterruptAndDrainQueue must settle to Idle"
    );
    assert!(
        !entered_bgwait,
        "must NEVER enter waiting:* background state after cancel"
    );
    assert!(
        reconciled_bg,
        "open background shell must be settled Failed on cancel"
    );

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t2".into(),
            prompt: "FOLLOWUP_OK".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send t2");
    let mut saw_t2_reply = false;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv()).await {
        match ev {
            DriverEvent::AssistantText { text, .. } if text == "reply:FOLLOWUP_OK" => {
                saw_t2_reply = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_t2_reply => break,
            _ => {}
        }
    }
    assert!(
        saw_t2_reply,
        "follow-up prompt must succeed after interrupt"
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&tmp_data);
}

#[tokio::test]
async fn agy_human_steer_reconciles_bg_tasks_in_place_without_completed_regression_and_carries_rollback_handoff()
 {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let tmp_data = std::env::temp_dir().join(format!("o_agy_steer_h_{short_id}"));
    let sess_id = format!("sess-steer-{short_id}");
    let logs_dir = tmp_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let transcript_path = logs_dir.join("transcript_full.jsonl");
    let sock_path = std::env::temp_dir().join(format!("o_agy_steer_h_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let prompts_seen: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let prompts_bg = Arc::clone(&prompts_seen);
    let tx_path = transcript_path.clone();
    let sess_srv = sess_id.clone();

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut inflight_prompt_id: Option<Value> = None;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) =
                serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } }),
                    )
                    .await;
                }
                "session/new" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": sess_srv } }),
                    )
                    .await;
                }
                "session/prompt" => {
                    let text = req
                        .pointer("/params/prompt/0/text")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    prompts_bg.lock().await.push(text.clone());
                    if text == "TURN1_SLOW" {
                        inflight_prompt_id = Some(req["id"].clone());
                        // 1) Finished short python3 shell BEFORE bg task
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": sess_srv,
                                    "update": {
                                        "sessionUpdate": "tool_call",
                                        "toolCallId": "call_done_py",
                                        "kind": "execute",
                                        "status": "completed",
                                        "rawInput": { "CommandLine": "python3 -c \"print(1)\"" },
                                        "rawOutput": { "exitCode": 0, "stdout": "1\n" }
                                    }
                                }
                            }),
                        )
                        .await;
                        // 2) Long background python3 shell
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": sess_srv,
                                    "update": {
                                        "sessionUpdate": "tool_call",
                                        "toolCallId": "call_bg_py",
                                        "kind": "execute",
                                        "status": "in_progress",
                                        "rawInput": { "CommandLine": "python3 -c \"import time; time.sleep(60)\"" }
                                    }
                                }
                            }),
                        )
                        .await;
                        tokio::time::sleep(Duration::from_millis(50)).await;
                        let lines = [
                            json!({
                                "step_index": 0,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "",
                                "tool_calls": [
                                    { "id": "tp_1", "name": "run_command", "args": { "CommandLine": "python3 -c \"print(1)\"" } },
                                    { "id": "tp_2", "name": "run_command", "args": { "CommandLine": "python3 -c \"import time; time.sleep(60)\"" } }
                                ]
                            }),
                            json!({
                                "step_index": 1,
                                "type": "GENERIC",
                                "status": "DONE",
                                "content": "1\n"
                            }),
                            json!({
                                "step_index": 2,
                                "type": "GENERIC",
                                "status": "RUNNING",
                                "content": format!("Tool is running as a background task with task id: {sess_srv}/task-9\nTask Description: python3 -c")
                            }),
                        ]
                        .iter()
                        .map(Value::to_string)
                        .collect::<Vec<_>>()
                        .join("\n")
                            + "\n";
                        std::fs::write(&tx_path, lines).expect("write transcript");
                        // 3) Partial streamed prose NOT committed to PLANNER_RESPONSE(DONE)
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": sess_srv,
                                    "update": {
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": { "type": "text", "text": "PARTIAL_ROLLED_BACK_PROSE" }
                                    }
                                }
                            }),
                        )
                        .await;
                    } else if text.contains("HUMAN_STEER_2") {
                        // Commit this turn's text to transcript_full so Turn 3 does not re-inject it.
                        inflight_prompt_id = Some(req["id"].clone());
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": sess_srv,
                                    "update": {
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": { "type": "text", "text": "COMMITTED_TURN2_PROSE" }
                                    }
                                }
                            }),
                        )
                        .await;
                        let mut f = std::fs::OpenOptions::new()
                            .append(true)
                            .open(&tx_path)
                            .expect("open tx");
                        use std::io::Write;
                        writeln!(
                            f,
                            "{}",
                            json!({
                                "step_index": 3,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "COMMITTED_TURN2_PROSE"
                            })
                        )
                        .expect("append committed");
                    } else {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": sess_srv,
                                    "update": {
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": { "type": "text", "text": "TURN3_DONE" }
                                    }
                                }
                            }),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "stopReason": "end_turn" } }),
                        )
                        .await;
                    }
                }
                "session/cancel" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": req["id"], "result": {} }),
                    )
                    .await;
                    if let Some(pid) = inflight_prompt_id.take() {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "jsonrpc": "2.0", "id": pid, "result": { "stopReason": "cancelled" } }),
                        )
                        .await;
                    }
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        tmp_data.to_string_lossy().to_string(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_steer_handoff".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "TURN1_SLOW".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send t1");

    let mut saw_bg_attached = false;
    let mut saw_partial = false;
    while !(saw_bg_attached && saw_partial) {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("t1 stream timeout")
            .expect("ev");
        match ev {
            DriverEvent::ToolCall {
                call_id,
                status: ToolCallStatus::Running,
                ..
            } if call_id == "call_done_py" => {
                panic!("already-completed python shell regressed to Running!");
            }
            DriverEvent::ToolCall {
                call_id,
                status: ToolCallStatus::Running,
                background_task: Some(_),
                ..
            } if call_id == "call_bg_py" => {
                saw_bg_attached = true;
            }
            DriverEvent::AssistantText { text, .. }
                if text.contains("PARTIAL_ROLLED_BACK_PROSE") =>
            {
                saw_partial = true;
            }
            _ => {}
        }
    }

    // Explicit Human Interrupt cancels Turn 1 (unlike non-destructive Steer).
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t2".into(),
            prompt: "HUMAN_STEER_2".into(),
            behavior: ActiveTurnBehavior::Interrupt,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send t2 interrupt");

    let mut saw_reconcile_bg = false;
    let mut saw_t2_msg = false;
    while !(saw_reconcile_bg && saw_t2_msg) {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("t2 stream timeout")
            .expect("ev");
        match ev {
            DriverEvent::ReconcileBackgroundTasks(items)
                if items
                    .iter()
                    .any(|(id, st)| id == "call_bg_py" && *st == ToolCallStatus::Failed) =>
            {
                saw_reconcile_bg = true;
            }
            DriverEvent::ToolCall {
                call_id,
                status: ToolCallStatus::Running,
                ..
            } if call_id == "call_done_py" => {
                panic!("completed python shell regressed during interrupt!");
            }
            DriverEvent::ToolCall { call_id, .. } if saw_t2_msg && call_id == "call_bg_py" => {
                panic!("turn 1 bg tool call re-emitted into turn 2 via ToolCall!");
            }
            DriverEvent::AssistantText { text, .. } if text.contains("COMMITTED_TURN2_PROSE") => {
                saw_t2_msg = true;
            }
            _ => {}
        }
    }

    // Now interrupt Turn 2 (whose reply WAS committed to transcript_full.jsonl) with Turn 3:
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t3".into(),
            prompt: "HUMAN_STEER_3".into(),
            behavior: ActiveTurnBehavior::Interrupt,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send t3 interrupt");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("t3 settle timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    let prompts = prompts_seen.lock().await.clone();
    assert_eq!(prompts.len(), 3);
    assert!(
        prompts[1].contains("[Interrupted Prior Turn Context]")
            && prompts[1].contains("PARTIAL_ROLLED_BACK_PROSE")
            && prompts[1].contains("HUMAN_STEER_2"),
        "Turn 2 must carry rollback handoff for uncommitted Turn 1 partial prose, got: {}",
        prompts[1]
    );
    assert!(
        !prompts[2].contains("[Interrupted Prior Turn Context]"),
        "Turn 3 must NOT duplicate handoff when Turn 2 reply already committed to transcript: {}",
        prompts[2]
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&tmp_data);
}

#[test]
fn find_matching_call_id_for_bg_task_multiline_python_never_hijacks_earlier_completed_shell() {
    let mut reg = WakeupToolRegistry::default();
    reg.begin_turn();
    reg.resolve_acp_tool(
        "call_py_done",
        ToolCallStatus::Completed,
        ToolCallDetail::Shell {
            command: "python3 -c \"print('done')\"".into(),
            cwd: None,
            exit_code: Some(0),
            output_preview: Some("done".into()),
        },
        None,
        false,
        false,
    );
    reg.resolve_acp_tool(
        "call_py_bg",
        ToolCallStatus::Running,
        ToolCallDetail::Shell {
            command: "python3 -c \"import time\ntime.sleep(60)\"".into(),
            cwd: None,
            exit_code: None,
            output_preview: None,
        },
        None,
        false,
        false,
    );
    assert_eq!(
        reg.find_matching_call_id_for_bg_task(
            Some("python3 -c"),
            Some("python3 -c \"import time\ntime.sleep(60)\""),
            None,
        ),
        Some("call_py_bg".into())
    );

    // If ONLY an already-finished shell exists, an ambiguous truncated `python3 -c` must return None
    // and `mark_background_task` must refuse to regress the finished shell back to Running.
    let mut reg2 = WakeupToolRegistry::default();
    reg2.begin_turn();
    reg2.resolve_acp_tool(
        "call_py_done_only",
        ToolCallStatus::Completed,
        ToolCallDetail::Shell {
            command: "python3 -c \"print('done')\"".into(),
            cwd: None,
            exit_code: Some(0),
            output_preview: Some("done".into()),
        },
        None,
        false,
        false,
    );
    assert_eq!(
        reg2.find_matching_call_id_for_bg_task(Some("python3 -c"), None, None),
        None
    );
    assert!(
        reg2.mark_background_task(
            "call_py_done_only",
            BackgroundTaskInfo {
                task_id: Some("sess/task-999".into()),
                label: Some("python3 -c".into()),
                log_path: None,
            },
        )
        .is_none()
    );
}

#[tokio::test]
async fn agy_subagent_content_uuid_foreground_polling_cancel_and_bg_task_settlement() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let tmp_data = std::env::temp_dir().join(format!("o_agy_sub_fg_{short_id}"));
    let sess_id = format!("sess-sub-fg-{short_id}");
    let sub_id = "aaaaaaaa-1111-2222-3333-bbbbbbbbbbbb";
    let sub_logs = tmp_data
        .join("brain")
        .join(sub_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&sub_logs).expect("mkdir sub logs");
    let sub_tx_path = sub_logs.join("transcript_full.jsonl");
    let sock_path = std::env::temp_dir().join(format!("o_agy_sub_fg_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let sub_tx_srv = sub_tx_path.clone();
    let sess_srv = sess_id.clone();

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut inflight_prompt_id: Option<Value> = None;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) =
                serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } }),
                    )
                    .await;
                }
                "session/new" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": sess_srv } }),
                    )
                    .await;
                }
                "session/prompt" => {
                    inflight_prompt_id = Some(req["id"].clone());
                    // Subagent spawned with conversationId embedded in `content`, not `rawOutput`.
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": {
                                "sessionId": sess_srv,
                                "update": {
                                    "sessionUpdate": "tool_call",
                                    "toolCallId": "call_sub_content",
                                    "title": "Invoke subagent",
                                    "status": "completed",
                                    "rawInput": { "Role": "Inspector", "Prompt": "Inspect codebase" },
                                    "content": [{
                                        "type": "content",
                                        "content": {
                                            "type": "text",
                                            "text": format!("Subagent launched conversationId={sub_id}")
                                        }
                                    }]
                                }
                            }
                        }),
                    )
                    .await;
                    let sub_lines = [
                        json!({
                            "step_index": 0,
                            "type": "PLANNER_RESPONSE",
                            "status": "DONE",
                            "thinking": "Inspecting module now",
                            "content": "",
                            "tool_calls": [{
                                "id": "sub_tool_1",
                                "name": "run_command",
                                "args": { "CommandLine": "sleep 30" }
                            }]
                        }),
                        json!({
                            "step_index": 1,
                            "type": "GENERIC",
                            "status": "RUNNING",
                            "content": format!("Tool is running as a background task with task id: {sub_id}/task-1\nTask Description: sleep 30")
                        }),
                    ]
                    .iter()
                    .map(Value::to_string)
                    .collect::<Vec<_>>()
                    .join("\n")
                        + "\n";
                    std::fs::write(&sub_tx_srv, sub_lines).expect("write sub tx");
                }
                "session/cancel" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": req["id"], "result": {} }),
                    )
                    .await;
                    if let Some(pid) = inflight_prompt_id.take() {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "jsonrpc": "2.0", "id": pid, "result": { "stopReason": "cancelled" } }),
                        )
                        .await;
                    }
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        tmp_data.to_string_lossy().to_string(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_sub_fg".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "LAUNCH_SUB".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send launch");

    // Must observe live subagent Running + thinking + tool WHILE parent turn is STILL running!
    let mut saw_running_upsert = false;
    let mut saw_sub_thinking = false;
    let mut saw_sub_tool_running = false;
    while !(saw_running_upsert && saw_sub_thinking && saw_sub_tool_running) {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("foreground subagent live timeout")
            .expect("ev");
        match ev {
            DriverEvent::ProviderSubagentUpsert(d)
                if d.subagent_id == sub_id && d.status == ProviderSubagentStatus::Running =>
            {
                saw_running_upsert = true;
            }
            DriverEvent::ProviderSubagentTimeline {
                subagent_id,
                payload: TimelinePayload::AssistantThinking { text, .. },
                ..
            } if subagent_id == sub_id && text.contains("Inspecting module now") => {
                saw_sub_thinking = true;
            }
            DriverEvent::ProviderSubagentTimeline {
                subagent_id,
                payload:
                    TimelinePayload::ToolCall {
                        call_id,
                        status: ToolCallStatus::Running,
                        background_task: Some(_),
                        ..
                    },
                ..
            } if subagent_id == sub_id && call_id == "sub_tool_1" => {
                saw_sub_tool_running = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => {
                panic!("parent must still be running when subagent events arrive");
            }
            _ => {}
        }
    }

    // Now interrupt parent turn -> subagent must transition Canceled and settle open tool Failed!
    cmd_tx
        .send(DriverCommand::Interrupt)
        .await
        .expect("interrupt parent");
    let mut saw_sub_canceled = false;
    let mut saw_sub_tool_failed = false;
    let mut parent_idle = false;
    while !(saw_sub_canceled && saw_sub_tool_failed && parent_idle) {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("cancel subagent timeout")
            .expect("ev");
        match ev {
            DriverEvent::ProviderSubagentUpsert(d)
                if d.subagent_id == sub_id && d.status == ProviderSubagentStatus::Canceled =>
            {
                saw_sub_canceled = true;
            }
            DriverEvent::ProviderSubagentTimeline {
                subagent_id,
                payload:
                    TimelinePayload::ToolCall {
                        call_id,
                        status: ToolCallStatus::Failed,
                        ..
                    },
                ..
            } if subagent_id == sub_id && call_id == "sub_tool_1" => {
                saw_sub_tool_failed = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => {
                parent_idle = true;
            }
            _ => {}
        }
    }

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&tmp_data);
}

#[tokio::test]
async fn agy_stderr_disk_full_emits_error_notice_and_session_info_update_sets_title() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_stderr_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

        async fn send_frame(wh: &mut ShimWriteHalf, frame: ShimFrame) {
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) =
                serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } }).to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
                "session/new" => {
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": "sess-err-title" } }).to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
                "session/prompt" => {
                    send_frame(
                        &mut wh,
                        ShimFrame::StderrLine {
                            seq: Some(seq),
                            line: "harmless debug trace line".into(),
                        },
                    )
                    .await;
                    seq += 1;
                    send_frame(
                        &mut wh,
                        ShimFrame::StderrLine {
                            seq: Some(seq),
                            line: "FATAL: No space left on device (os error 28)".into(),
                        },
                    )
                    .await;
                    seq += 1;
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": "sess-err-title",
                                    "update": {
                                        "sessionUpdate": "session_info_update",
                                        "title": "  Fix   auth   refresh  "
                                    }
                                }
                            })
                            .to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "stopReason": "end_turn" } }).to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_err_title".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "TRIGGER".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send");

    let mut saw_disk_notice = false;
    let mut saw_title = false;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(4), evt_rx.recv()).await {
        match ev {
            DriverEvent::Notice { level, message } => {
                assert!(
                    !message.contains("harmless debug trace"),
                    "benign stderr line should not become a UI notice"
                );
                if level == "error" && message.contains("No space left on device") {
                    saw_disk_notice = true;
                }
            }
            DriverEvent::SessionTitleUpdated { title } if title == "Fix auth refresh" => {
                saw_title = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_disk_notice && saw_title => {
                break;
            }
            _ => {}
        }
    }
    assert!(saw_disk_notice, "disk full stderr must emit error Notice");
    assert!(
        saw_title,
        "session_info_update must emit SessionTitleUpdated"
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn agy_subagent_cancel_settles_multiple_open_non_bg_planner_tools() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let dir = std::env::temp_dir().join(format!("o_agy_sub_multi_open_{short_id}"));
    let logs = dir.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("mkdir logs");
    let sub_id = format!("sub-multi-open-{short_id}");
    let lines = [
        json!({
            "step_index": 0,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "Start inspection"
        }),
        json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "thinking": "Running shell and reading file",
            "content": "",
            "tool_calls": [
                { "name": "run_command", "args": { "CommandLine": "sleep 20" } },
                { "name": "read_file", "args": { "Path": "/tmp/sample.txt" } }
            ]
        }),
    ]
    .iter()
    .map(Value::to_string)
    .collect::<Vec<_>>()
    .join("\n")
        + "\n";
    std::fs::write(logs.join("transcript_full.jsonl"), lines).expect("write tx");

    let now = Utc::now();
    let desc = ProviderSubagentDescriptor {
        subagent_id: sub_id.clone(),
        parent_agent_id: "ag_p".into(),
        parent_subagent_id: None,
        title: "Workspace Reader".into(),
        subtitle: None,
        model: None,
        status: ProviderSubagentStatus::Running,
        created_at: now,
        updated_at: now,
    };
    let mon = AgyTranscriptMonitor::from_brain_dir_subagent(dir.clone(), &sub_id);
    let mut monitors = HashMap::new();
    monitors.insert(sub_id.clone(), AgySubagentMonitorEntry::new(desc, mon));
    let (evt_tx, mut evt_rx) = mpsc::channel(32);

    if let Some(entry) = monitors.get_mut(&sub_id) {
        poll_agy_subagent_monitor(&sub_id, entry, &evt_tx).await;
    }
    assert_eq!(monitors[&sub_id].open_tools.len(), 2);

    cancel_agy_subagent_monitors(None, &mut monitors, &evt_tx).await;
    assert!(monitors[&sub_id].open_tools.is_empty());
    assert_eq!(
        monitors[&sub_id].desc.status,
        ProviderSubagentStatus::Canceled
    );

    let mut failed_calls = Vec::new();
    while let Ok(ev) = evt_rx.try_recv() {
        if let DriverEvent::ProviderSubagentTimeline {
            subagent_id,
            payload:
                TimelinePayload::ToolCall {
                    call_id,
                    status: ToolCallStatus::Failed,
                    ..
                },
            ..
        } = ev
            && subagent_id == sub_id
        {
            failed_calls.push(call_id);
        }
    }
    failed_calls.sort();
    assert_eq!(
        failed_calls,
        vec!["wake_tool_1_0".to_string(), "wake_tool_1_1".to_string()],
        "both parallel open non-bg planner tools must settle Failed when subagent cancels"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn agy_open_rpc_bg_wait_finalizes_reply_transitions_to_waiting_and_wakes_on_timer() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_open_wait_{short_id}.sock"));
    let agy_data = std::env::temp_dir().join(format!("o_agy_open_wait_data_{short_id}"));
    let sess_id = format!("sess-open-wait-{short_id}");
    let logs_dir = agy_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let tx_path = logs_dir.join("transcript_full.jsonl");
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let wake_notify = Arc::new(tokio::sync::Notify::new());
    let wake_notify_srv = Arc::clone(&wake_notify);
    let sess_id_srv = sess_id.clone();
    let tx_path_srv = tx_path.clone();

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut open_prompt_id: Option<Value> = None;

        async fn send_frame(wh: &mut ShimWriteHalf, frame: ShimFrame) {
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        loop {
            tokio::select! {
                maybe_line = lines.next_line() => {
                    let Ok(Some(raw_line)) = maybe_line else {
                        break;
                    };
                    let Ok(ShimFrame::WriteStdin { line, .. }) =
                        serde_json::from_str::<ShimFrame>(&raw_line)
                    else {
                        continue;
                    };
                    let Ok(req) = serde_json::from_str::<Value>(&line) else {
                        continue;
                    };
                    let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                    match method {
                        "initialize" => {
                            send_frame(
                                &mut wh,
                                ShimFrame::StdoutLine {
                                    seq: Some(seq),
                                    line: json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "protocolVersion": 1 }
                                    })
                                    .to_string(),
                                },
                            )
                            .await;
                            seq += 1;
                        }
                        "session/new" => {
                            send_frame(
                                &mut wh,
                                ShimFrame::StdoutLine {
                                    seq: Some(seq),
                                    line: json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "sessionId": sess_id_srv }
                                    })
                                    .to_string(),
                                },
                            )
                            .await;
                            seq += 1;
                        }
                        "session/prompt" => {
                            open_prompt_id = Some(req["id"].clone());
                            send_frame(
                                &mut wh,
                                ShimFrame::StdoutLine {
                                    seq: Some(seq),
                                    line: json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": sess_id_srv,
                                            "update": {
                                                "sessionUpdate": "tool_call",
                                                "toolCallId": "call_sched_1",
                                                "title": "Schedule",
                                                "status": "completed",
                                                "rawInput": { "DurationSeconds": 1800, "Prompt": "check" }
                                            }
                                        }
                                    })
                                    .to_string(),
                                },
                            )
                            .await;
                            seq += 1;

                            let initial_steps = [
                                json!({
                                    "step_index": 0,
                                    "type": "PLANNER_RESPONSE",
                                    "status": "DONE",
                                    "content": "",
                                    "tool_calls": [{
                                        "id": "tp_sched_0",
                                        "name": "schedule",
                                        "args": { "DurationSeconds": 1800, "Prompt": "check" }
                                    }]
                                }),
                                json!({
                                    "step_index": 1,
                                    "type": "GENERIC",
                                    "status": "RUNNING",
                                    "content": format!(
                                        "Tool is running as a background task with task id: {sess_id_srv}/task-1\nTask Description: One-shot timer (30m)"
                                    )
                                }),
                                json!({
                                    "step_index": 2,
                                    "type": "PLANNER_RESPONSE",
                                    "status": "DONE",
                                    "content": "Timer armed, waiting..."
                                }),
                            ]
                            .iter()
                            .map(Value::to_string)
                            .collect::<Vec<_>>()
                            .join("\n")
                                + "\n";
                            std::fs::write(&tx_path_srv, initial_steps).expect("write tx");

                            send_frame(
                                &mut wh,
                                ShimFrame::StdoutLine {
                                    seq: Some(seq),
                                    line: json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": sess_id_srv,
                                            "update": {
                                                "sessionUpdate": "agent_message_chunk",
                                                "content": { "type": "text", "text": "Timer armed, waiting..." }
                                            }
                                        }
                                    })
                                    .to_string(),
                                },
                            )
                            .await;
                            seq += 1;
                        }
                        _ => {}
                    }
                }
                _ = wake_notify_srv.notified(), if open_prompt_id.is_some() => {
                    let prompt_id = open_prompt_id.take().expect("open prompt id");
                    let wake_steps = [
                        json!({
                            "step_index": 3,
                            "type": "SYSTEM_MESSAGE",
                            "status": "DONE",
                            "content": format!(
                                "[Message] Task id \"{sess_id_srv}/task-1\" finished.\nsender={sess_id_srv}/task-1\nTimer fired."
                            )
                        }),
                        json!({
                            "step_index": 4,
                            "type": "PLANNER_RESPONSE",
                            "status": "DONE",
                            "content": "Timer fired and finished"
                        }),
                    ]
                    .iter()
                    .map(Value::to_string)
                    .collect::<Vec<_>>()
                    .join("\n")
                        + "\n";
                    let mut existing = std::fs::read_to_string(&tx_path_srv).unwrap_or_default();
                    existing.push_str(&wake_steps);
                    std::fs::write(&tx_path_srv, existing).expect("append wake tx");

                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": sess_id_srv,
                                    "update": {
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": { "type": "text", "text": "Timer fired and finished" }
                                    }
                                }
                            })
                            .to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({
                                "jsonrpc": "2.0",
                                "id": prompt_id,
                                "result": { "stopReason": "end_turn" }
                            })
                            .to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        agy_data.to_string_lossy().into_owned(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_open_wait".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_open_wait".into(),
            prompt: "Arm timer".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send");

    let mut first_final_id = None;
    let mut saw_waiting = false;
    while !(first_final_id.is_some() && saw_waiting) {
        let ev = tokio::time::timeout(Duration::from_secs(6), evt_rx.recv())
            .await
            .expect("open rpc wait timeout")
            .expect("ev");
        match ev {
            DriverEvent::AssistantText {
                item_id,
                text,
                streaming: false,
            } if text.contains("Timer armed, waiting...") => {
                first_final_id = Some(item_id);
            }
            DriverEvent::StatusChanged(AgentStatus::Waiting { waiting_on, .. })
                if waiting_on.timers == 1 && waiting_on.background_tasks == 0 =>
            {
                saw_waiting = true;
            }
            _ => {}
        }
    }
    assert!(
        saw_waiting,
        "must enter waiting:1 timer while RPC stays open"
    );

    wake_notify.notify_one();

    let mut saw_woken_running = false;
    let mut second_final_id = None;
    let mut saw_idle = false;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv()).await {
        match ev {
            DriverEvent::StatusChanged(AgentStatus::Running { .. }) => {
                saw_woken_running = true;
            }
            DriverEvent::AssistantText {
                item_id,
                text,
                streaming: false,
            } if text.contains("Timer fired and finished") => {
                second_final_id = Some(item_id);
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => {
                saw_idle = true;
                break;
            }
            _ => {}
        }
    }
    assert!(saw_woken_running, "timer wakeup must resume Running status");
    assert!(saw_idle, "open RPC completion must return Idle");
    assert_ne!(
        first_final_id, second_final_id,
        "followup wakeup reply must have a distinct item_id after first reply settled"
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&agy_data);
}

#[tokio::test]
async fn agy_open_rpc_bg_wait_steer_does_not_emit_false_partial_rollback_notice() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_open_steer_{short_id}.sock"));
    let agy_data = std::env::temp_dir().join(format!("o_agy_open_steer_data_{short_id}"));
    let sess_id = format!("sess-open-steer-{short_id}");
    let logs_dir = agy_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let tx_path = logs_dir.join("transcript_full.jsonl");
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let received_prompts: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let received_prompts_srv = Arc::clone(&received_prompts);
    let sess_id_srv = sess_id.clone();

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut open_prompt_id: Option<Value> = None;

        async fn send_frame(wh: &mut ShimWriteHalf, frame: ShimFrame) {
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) =
                serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } }).to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
                "session/new" => {
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": sess_id_srv } }).to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
                "session/prompt" => {
                    let prompt_text = req
                        .pointer("/params/prompt")
                        .and_then(|v| v.as_array())
                        .map(|arr| {
                            arr.iter()
                                .filter_map(|b| b.get("text").and_then(|t| t.as_str()))
                                .collect::<Vec<_>>()
                                .join("\n")
                        })
                        .unwrap_or_default();
                    let turn_num = {
                        let mut guard = received_prompts_srv.lock().await;
                        guard.push(prompt_text);
                        guard.len()
                    };
                    if turn_num == 1 {
                        open_prompt_id = Some(req["id"].clone());
                        let steps = [
                            json!({
                                "step_index": 0,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "",
                                "tool_calls": [{
                                    "id": "tp_steer_sched",
                                    "name": "schedule",
                                    "args": { "DurationSeconds": 1800, "Prompt": "poll" }
                                }]
                            }),
                            json!({
                                "step_index": 1,
                                "type": "GENERIC",
                                "status": "RUNNING",
                                "content": format!(
                                    "Tool is running as a background task with task id: {sess_id_srv}/task-1\nTask Description: One-shot timer (30m)"
                                )
                            }),
                            json!({
                                "step_index": 2,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "Initial reply settled."
                            }),
                        ]
                        .iter()
                        .map(Value::to_string)
                        .collect::<Vec<_>>()
                        .join("\n")
                            + "\n";
                        std::fs::write(&tx_path, steps).expect("write tx");
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": sess_id_srv,
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": "Initial reply settled." }
                                        }
                                    }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                    } else {
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": sess_id_srv,
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": "FOLLOWUP_OK" }
                                        }
                                    }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "id": req["id"],
                                    "result": { "stopReason": "end_turn" }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                    }
                }
                "session/cancel" => {
                    if let Some(pid) = open_prompt_id.take() {
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "id": pid,
                                    "result": { "stopReason": "cancelled" }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                    }
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        agy_data.to_string_lossy().into_owned(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_open_steer".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "Start background check".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send 1");

    let mut first_settled = false;
    let mut saw_waiting = false;
    while !(first_settled && saw_waiting) {
        let ev = tokio::time::timeout(Duration::from_secs(6), evt_rx.recv())
            .await
            .expect("wait settled")
            .expect("ev");
        match ev {
            DriverEvent::AssistantText {
                text,
                streaming: false,
                ..
            } if text.contains("Initial reply settled.") => {
                first_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Waiting { waiting_on, .. })
                if waiting_on.timers == 1 && waiting_on.background_tasks == 0 =>
            {
                saw_waiting = true;
            }
            _ => {}
        }
    }

    // Phase 1: Human `Steer` during `foreground_bg_wait` injects a non-destructive concurrent
    // `session/prompt` (ZERO `session/cancel`), preserves the active 30m timer (`waiting:1 timer`),
    // and emits ZERO false partial-rollback notice or `<interrupted_previous_reply>` handoff.
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t2".into(),
            prompt: "Status check?".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send steer");

    let mut saw_followup = false;
    let mut saw_false_rollback_notice = false;
    let mut saw_preserved_waiting = false;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv()).await {
        match ev {
            DriverEvent::Notice { message, .. }
                if message.contains("Interrupted before completion") =>
            {
                saw_false_rollback_notice = true;
            }
            DriverEvent::AssistantText {
                text,
                streaming: false,
                ..
            } if text == "FOLLOWUP_OK" => {
                saw_followup = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Waiting { waiting_on, .. })
                if saw_followup && waiting_on.timers == 1 && waiting_on.background_tasks == 0 =>
            {
                saw_preserved_waiting = true;
                break;
            }
            _ => {}
        }
    }
    assert!(
        saw_followup && saw_preserved_waiting,
        "human steer during foreground_bg_wait must receive FOLLOWUP_OK and preserve waiting:1 timer (saw_followup={saw_followup}, saw_preserved_waiting={saw_preserved_waiting})"
    );
    assert!(
        !saw_false_rollback_notice,
        "steering an already-settled foreground_bg_wait turn must NOT emit partial rollback notice"
    );
    let prompts = received_prompts.lock().await;
    assert_eq!(prompts.len(), 2);
    assert_eq!(
        prompts[1], "Status check?",
        "steer prompt must NOT carry false <interrupted_previous_reply> handoff: {:?}",
        prompts[1]
    );
    drop(prompts);

    // Phase 2: Explicit `Interrupt` settles the remaining timer cleanly to Idle with zero
    // false partial-rollback notice.
    cmd_tx
        .send(DriverCommand::Interrupt)
        .await
        .expect("send interrupt");
    let mut saw_idle = false;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv()).await {
        match ev {
            DriverEvent::Notice { message, .. }
                if message.contains("Interrupted before completion") =>
            {
                saw_false_rollback_notice = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => {
                saw_idle = true;
                break;
            }
            _ => {}
        }
    }
    assert!(saw_idle, "explicit Interrupt must settle to Idle");
    assert!(
        !saw_false_rollback_notice,
        "interrupting an already-settled bgwait turn must NOT emit partial rollback notice"
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&agy_data);
}

#[tokio::test]
async fn agy_reattach_self_heals_settled_open_rpc_bg_wait() {
    use orbit_shim::ShimListener;
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::AsyncWriteExt;

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_reattach_wait_{short_id}.sock"));
    let agy_data = std::env::temp_dir().join(format!("o_agy_reattach_wait_data_{short_id}"));
    let sess_id = format!("sess-open-reattach-{short_id}");
    let logs_dir = agy_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let lines = [
        json!({
            "step_index": 0,
            "type": "USER_INPUT",
            "status": "DONE",
            "content": "Start long background run"
        }),
        json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "",
            "tool_calls": [{
                "id": "tp_re_sched",
                "name": "schedule",
                "args": { "DurationSeconds": 1800, "Prompt": "watchdog" }
            }]
        }),
        json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "RUNNING",
            "content": format!(
                "Tool is running as a background task with task id: {sess_id}/task-1\nTask Description: One-shot timer (30m)"
            )
        }),
        json!({
            "step_index": 3,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "Already waiting"
        }),
    ]
    .iter()
    .map(Value::to_string)
    .collect::<Vec<_>>()
    .join("\n")
        + "\n";
    std::fs::write(logs_dir.join("transcript_full.jsonl"), lines).expect("write tx");

    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");
    let server = tokio::spawn(async move {
        let mut stream = listener.accept().await.expect("accept");
        let ack = ShimFrame::AttachAck {
            latest_seq: 500,
            earliest_buffered_seq: 0,
            dispatched_prompts: Vec::new(),
            prompt_tracking: false,
            tracking_truncated: false,
            evicted_through_seq: None,
            write_stdin_ack_supported: false,
            write_idempotency_supported: false,
            shim_instance_id: None,
            exit_ledger_path: None,
            dispatched_control_ids: Vec::new(),
            control_tracking: false,
        };
        let mut enc = serde_json::to_string(&ack).expect("encode ack");
        enc.push('\n');
        let _ = stream.write_all(enc.as_bytes()).await;
        let _ = stream.flush().await;
        tokio::time::sleep(Duration::from_secs(6)).await;
    });

    let shim = orbit_shim::connect_existing_shim_after(&sock_path, Some(500))
        .await
        .expect("reattach");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        agy_data.to_string_lossy().into_owned(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_open_reattach".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("gemini-4-neon".into()),
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: Some(sess_id.clone()),
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: true,
        shim_after_seq: Some(500),
        shim_seq_tracker: Arc::new(AtomicU64::new(500)),
        persisted_active_turn_id: Some("turn_reattach_1".into()),
        persisted_turn_step_seq: 2,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, true, cmd_rx, evt_tx));

    let mut healed_waiting = false;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(4), evt_rx.recv()).await {
        if let DriverEvent::StatusChanged(AgentStatus::Waiting { waiting_on, .. }) = ev
            && waiting_on.timers == 1
            && waiting_on.background_tasks == 0
        {
            healed_waiting = true;
            break;
        }
    }
    assert!(
        healed_waiting,
        "reattaching while open-RPC transcript already settled must self-heal into waiting:1 timer"
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&agy_data);
}

#[test]
fn agy_foreground_bg_wait_guards_unfinished_steps_and_open_non_bg_tools() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let dir = std::env::temp_dir().join(format!("o_agy_fg_guards_{short_id}"));
    let logs = dir.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("mkdir logs");
    let sess_id = format!("sess-guards-{short_id}");
    let tx_path = logs.join("transcript_full.jsonl");

    let mut mon = AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), &sess_id);
    let step0 = json!({
        "step_index": 0,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "content": "",
        "tool_calls": [{
            "id": "tp_guard_sched",
            "name": "schedule",
            "args": { "DurationSeconds": 1800, "Prompt": "check" }
        }]
    })
    .to_string();
    let step1_running_bg = json!({
        "step_index": 1,
        "type": "GENERIC",
        "status": "RUNNING",
        "content": format!(
            "Tool is running as a background task with task id: {sess_id}/task-1\nTask Description: One-shot timer (30m)"
        )
    })
    .to_string();
    let step2_generating = json!({
        "step_index": 2,
        "type": "PLANNER_RESPONSE",
        "status": "RUNNING",
        "content": "Still streaming..."
    })
    .to_string();
    std::fs::write(
        &tx_path,
        format!("{step0}\n{step1_running_bg}\n{step2_generating}\n"),
    )
    .expect("write tx generating");

    let _ = mon.poll_foreground_bg_deltas();
    assert!(mon.has_unfinished_foreground_step);
    assert!(
        !mon.foreground_bg_wait_ready(
            Instant::now() + FOREGROUND_BG_WAIT_SETTLE_GRACE + Duration::from_secs(2),
            None,
            false,
        ),
        "unfinished PLANNER_RESPONSE(RUNNING) must block foreground_bg_wait"
    );

    // Subsequent unchanged-stat poll must NOT lose `has_unfinished_foreground_step`.
    let _ = mon.poll_foreground_bg_deltas();
    assert!(mon.has_unfinished_foreground_step);
    assert!(!mon.foreground_bg_wait_ready(
        Instant::now() + FOREGROUND_BG_WAIT_SETTLE_GRACE + Duration::from_secs(2),
        None,
        false,
    ));

    // Defer a non-bg GENERIC(PENDING) step as unfinished too.
    let step2_calls = json!({
        "step_index": 2,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "content": "",
        "tool_calls": [{ "id": "tp_read", "name": "read_file", "args": { "Path": "/tmp/a.txt" } }]
    })
    .to_string();
    let step3_pending = json!({
        "step_index": 3,
        "type": "GENERIC",
        "status": "PENDING",
        "content": ""
    })
    .to_string();
    std::fs::write(
        &tx_path,
        format!("{step0}\n{step1_running_bg}\n{step2_calls}\n{step3_pending}\n"),
    )
    .expect("write tx pending generic");
    let _ = mon.poll_foreground_bg_deltas();
    assert!(mon.has_unfinished_foreground_step);
    assert!(!mon.foreground_bg_wait_ready(
        Instant::now() + FOREGROUND_BG_WAIT_SETTLE_GRACE + Duration::from_secs(2),
        None,
        false,
    ));

    // Complete step 3 and add final settled empty-tool-calls PLANNER_RESPONSE(DONE).
    let step3_done = json!({
        "step_index": 3,
        "type": "GENERIC",
        "status": "DONE",
        "content": "file contents"
    })
    .to_string();
    let step4_settled = json!({
        "step_index": 4,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "content": "Waiting cleanly"
    })
    .to_string();
    std::fs::write(
        &tx_path,
        format!("{step0}\n{step1_running_bg}\n{step2_calls}\n{step3_done}\n{step4_settled}\n"),
    )
    .expect("write tx settled");
    let _ = mon.poll_foreground_bg_deltas();
    assert!(!mon.has_unfinished_foreground_step);
    assert!(mon.foreground_planner_settled);

    let settled_now = Instant::now();
    assert!(
        !mon.foreground_bg_wait_ready(settled_now, None, false),
        "must respect 1500ms settle grace"
    );
    let after_grace = settled_now + FOREGROUND_BG_WAIT_SETTLE_GRACE + Duration::from_millis(100);
    assert!(
        !mon.foreground_bg_wait_ready(
            after_grace,
            Some(after_grace - Duration::from_millis(200)),
            false,
        ),
        "recent ACP activity must delay foreground_bg_wait"
    );
    assert!(
        !mon.foreground_bg_wait_ready(after_grace, None, true),
        "open non-bg tool must block foreground_bg_wait"
    );
    assert!(
        mon.foreground_bg_wait_ready(after_grace, None, false),
        "settled planner + expired grace + no open non-bg tool must allow foreground_bg_wait"
    );

    let mut tools = WakeupToolRegistry::with_data_dir(dir.clone());
    let read_detail =
        map_transcript_tool_detail("read_file", Some(&json!({ "Path": "/tmp/a.txt" })));
    let sched_detail =
        map_transcript_tool_detail("schedule", Some(&json!({ "DurationSeconds": 1800 })));
    tools.resolve_acp_tool(
        "call_read",
        ToolCallStatus::Running,
        read_detail.clone(),
        None,
        false,
        false,
    );
    tools.resolve_acp_tool(
        "call_sched",
        ToolCallStatus::Running,
        sched_detail,
        Some(BackgroundTaskInfo {
            task_id: Some(format!("{sess_id}/task-1")),
            label: Some("One-shot timer (30m)".into()),
            log_path: None,
        }),
        false,
        false,
    );
    let mut active_bg_calls = HashSet::new();
    active_bg_calls.insert("call_sched".to_string());
    assert!(tools.has_open_non_bg_tools(&active_bg_calls));
    tools.resolve_acp_tool(
        "call_read",
        ToolCallStatus::Completed,
        read_detail,
        None,
        false,
        false,
    );
    assert!(!tools.has_open_non_bg_tools(&active_bg_calls));

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn sync_agy_config_options_updates_model_and_clears_effort_on_orchestrator() {
    let mut canonical = HashSet::new();
    let mut base_model = Some("gemini-4-neon".to_string());
    let mut effort = Some(ReasoningEffort::High);

    let carbon_opts = vec![
        json!({
            "id": "model",
            "currentValue": "gemini-4-carbon",
            "options": [
                { "value": "gemini-4-neon" },
                { "value": "gemini-4-carbon" },
                { "value": "gemini-pro-orchestrator-neon" }
            ]
        }),
        json!({
            "id": "thought_level",
            "currentValue": "medium"
        }),
    ];
    sync_agy_config_options(&carbon_opts, &mut canonical, &mut base_model, &mut effort);
    assert_eq!(base_model.as_deref(), Some("gemini-4-carbon"));
    assert_eq!(effort, Some(ReasoningEffort::Medium));
    assert!(canonical.contains("gemini-pro-orchestrator-neon"));

    let orch_opts = vec![json!({
        "id": "model",
        "currentValue": "gemini-pro-orchestrator-neon",
        "options": [
            { "value": "gemini-4-neon" },
            { "value": "gemini-pro-orchestrator-neon" }
        ]
    })];
    sync_agy_config_options(&orch_opts, &mut canonical, &mut base_model, &mut effort);
    assert_eq!(base_model.as_deref(), Some("gemini-pro-orchestrator-neon"));
    assert_eq!(effort, None);
}

#[tokio::test]
async fn agy_session_set_model_empty_response_preserves_orchestrator_model() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_agy_orch_empty_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let observed_set_models: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let observed_bg = Arc::clone(&observed_set_models);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
            let _ = wh.flush().await;
        }

        let mut ack = serde_json::to_string(&ShimFrame::AttachAck {
            latest_seq: 0,
            earliest_buffered_seq: 0,
            dispatched_prompts: Vec::new(),
            prompt_tracking: false,
            tracking_truncated: false,
            evicted_through_seq: None,
            write_stdin_ack_supported: false,
            write_idempotency_supported: false,
            shim_instance_id: None,
            exit_ledger_path: None,
            dispatched_control_ids: Vec::new(),
            control_tracking: false,
        })
        .expect("ack");
        ack.push('\n');
        let _ = wh.write_all(ack.as_bytes()).await;
        let _ = wh.flush().await;

        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let id = rpc.get("id").cloned().unwrap_or(Value::Null);
            let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"jsonrpc":"2.0","id":id,"result":{"protocolVersion":1}}),
                    )
                    .await;
                }
                "session/new" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "jsonrpc":"2.0",
                            "id":id,
                            "result":{
                                "sessionId":"sess_orch_1",
                                "models":{
                                    "currentModelId":"gemini-4-neon-high",
                                    "availableModels":[
                                        {"modelId":"gemini-4-neon-high"},
                                        {"modelId":"gemini-4-neon-medium"},
                                        {"modelId":"gemini-pro-orchestrator-neon"}
                                    ]
                                },
                                "configOptions":[
                                    {
                                        "id":"model",
                                        "currentValue":"gemini-4-neon",
                                        "options":[
                                            {"value":"gemini-4-neon"},
                                            {"value":"gemini-pro-orchestrator-neon"}
                                        ]
                                    },
                                    {
                                        "id":"thought_level",
                                        "currentValue":"high"
                                    }
                                ]
                            }
                        }),
                    )
                    .await;
                }
                "session/set_model" => {
                    let mid = rpc
                        .pointer("/params/modelId")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    observed_bg.lock().await.push(mid);
                    // Real `agy acp` returns `{}` and emits config_option_update asynchronously.
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"jsonrpc":"2.0","id":id,"result":{}}),
                    )
                    .await;
                }
                _ => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"jsonrpc":"2.0","id":id,"result":{}}),
                    )
                    .await;
                }
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect mock");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_orch_empty".into(),
        provider: ProviderKind::Antigravity,
        executable: PathBuf::from("/bin/true"),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("gemini-pro-orchestrator-neon".into()),
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };

    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    let mut init_model: Option<String> = None;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot timeout")
            .expect("ev");
        match ev {
            DriverEvent::SessionInitialized { model, .. } => init_model = model,
            DriverEvent::StatusChanged(AgentStatus::Idle) => break,
            _ => {}
        }
    }
    assert_eq!(
        init_model.as_deref(),
        Some("gemini-pro-orchestrator-neon"),
        "empty session/set_model result must NOT revert Orchestrator (Neon) to default gemini-4-neon"
    );
    assert_eq!(
        *observed_set_models.lock().await,
        vec!["gemini-pro-orchestrator-neon".to_string()]
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn agy_effort_none_does_not_downgrade_default_high_to_medium() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_agy_no_downgrade_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let observed_set_models: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let observed_bg = Arc::clone(&observed_set_models);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
            let _ = wh.flush().await;
        }

        let mut ack = serde_json::to_string(&ShimFrame::AttachAck {
            latest_seq: 0,
            earliest_buffered_seq: 0,
            dispatched_prompts: Vec::new(),
            prompt_tracking: false,
            tracking_truncated: false,
            evicted_through_seq: None,
            write_stdin_ack_supported: false,
            write_idempotency_supported: false,
            shim_instance_id: None,
            exit_ledger_path: None,
            dispatched_control_ids: Vec::new(),
            control_tracking: false,
        })
        .expect("ack");
        ack.push('\n');
        let _ = wh.write_all(ack.as_bytes()).await;
        let _ = wh.flush().await;

        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let id = rpc.get("id").cloned().unwrap_or(Value::Null);
            let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"jsonrpc":"2.0","id":id,"result":{"protocolVersion":1}}),
                    )
                    .await;
                }
                "session/new" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "jsonrpc":"2.0",
                            "id":id,
                            "result":{
                                "sessionId":"sess_high_1",
                                "models":{
                                    "currentModelId":"gemini-4-neon-high",
                                    "availableModels":[
                                        {"modelId":"gemini-4-neon-high"},
                                        {"modelId":"gemini-4-neon-medium"}
                                    ]
                                },
                                "configOptions":[
                                    {
                                        "id":"model",
                                        "currentValue":"gemini-4-neon",
                                        "options":[{"value":"gemini-4-neon"}]
                                    },
                                    {"id":"thought_level","currentValue":"high"}
                                ]
                            }
                        }),
                    )
                    .await;
                }
                "session/set_model" => {
                    let mid = rpc
                        .pointer("/params/modelId")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    observed_bg.lock().await.push(mid);
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"jsonrpc":"2.0","id":id,"result":{}}),
                    )
                    .await;
                }
                _ => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"jsonrpc":"2.0","id":id,"result":{}}),
                    )
                    .await;
                }
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect mock");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_no_downgrade".into(),
        provider: ProviderKind::Antigravity,
        executable: PathBuf::from("/bin/true"),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("gemini-4-neon".into()),
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };

    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    let mut init_model: Option<String> = None;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot timeout")
            .expect("ev");
        match ev {
            DriverEvent::SessionInitialized { model, .. } => init_model = model,
            DriverEvent::StatusChanged(AgentStatus::Idle) => break,
            _ => {}
        }
    }
    assert_eq!(init_model.as_deref(), Some("gemini-4-neon"));
    assert!(
        observed_set_models.lock().await.is_empty(),
        "matching base model with effort=None must NOT downgrade default High to Medium: {:?}",
        *observed_set_models.lock().await
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn agy_reattached_set_config_uses_set_config_option_for_model_and_effort() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_agy_reattach_cfg_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let observed_rpcs: Arc<tokio::sync::Mutex<Vec<Value>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let observed_bg = Arc::clone(&observed_rpcs);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
            let _ = wh.flush().await;
        }

        let mut ack = serde_json::to_string(&ShimFrame::AttachAck {
            latest_seq: 0,
            earliest_buffered_seq: 0,
            dispatched_prompts: Vec::new(),
            prompt_tracking: false,
            tracking_truncated: false,
            evicted_through_seq: None,
            write_stdin_ack_supported: false,
            write_idempotency_supported: false,
            shim_instance_id: None,
            exit_ledger_path: None,
            dispatched_control_ids: Vec::new(),
            control_tracking: false,
        })
        .expect("ack");
        ack.push('\n');
        let _ = wh.write_all(ack.as_bytes()).await;
        let _ = wh.flush().await;

        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            observed_bg.lock().await.push(rpc.clone());
            let id = rpc.get("id").cloned().unwrap_or(Value::Null);
            let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
            if method == "session/prompt" {
                send_stdout(
                    &mut wh,
                    &mut seq,
                    json!({"jsonrpc":"2.0","id":id,"result":{"stopReason":"end_turn"}}),
                )
                .await;
            } else {
                send_stdout(
                    &mut wh,
                    &mut seq,
                    json!({"jsonrpc":"2.0","id":id,"result":{}}),
                )
                .await;
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect mock");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_reattach_cfg".into(),
        provider: ProviderKind::Antigravity,
        executable: PathBuf::from("/bin/true"),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("gemini-4-neon".into()),
        effort: Some(ReasoningEffort::Medium),
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: Some("sess_reattached_1".into()),
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: true,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, true, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("init timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::SessionInitialized { .. }) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SetConfig {
            model: Some("gemini-4-carbon".into()),
            effort: Some(ReasoningEffort::High),
            fast_mode: None,
            ack: None,
        })
        .await
        .expect("send SetConfig carbon+high");
    cmd_tx
        .send(DriverCommand::SetConfig {
            model: Some("gemini-pro-orchestrator-neon".into()),
            effort: None,
            fast_mode: None,
            ack: None,
        })
        .await
        .expect("send SetConfig orchestrator");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "turn_reattach_cfg".into(),
            prompt: "ping".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send prompt");

    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    let rpcs = observed_rpcs.lock().await;
    let cfg_calls: Vec<(&str, &str)> = rpcs
        .iter()
        .filter(|r| r.get("method").and_then(|v| v.as_str()) == Some("session/set_config_option"))
        .map(|r| {
            (
                r.pointer("/params/configId")
                    .and_then(|v| v.as_str())
                    .unwrap_or(""),
                r.pointer("/params/value")
                    .and_then(|v| v.as_str())
                    .unwrap_or(""),
            )
        })
        .collect();
    assert_eq!(
        cfg_calls,
        vec![
            ("model", "gemini-4-carbon"),
            ("thought_level", "high"),
            ("model", "gemini-pro-orchestrator-neon"),
        ]
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[test]
fn wakeup_monitor_recovers_late_planner_reply_and_tools_after_idle_settle() {
    let dir = std::env::temp_dir().join(format!("orbit_late_rec_{}", uuid::Uuid::new_v4()));
    let logs = dir.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("mkdir logs");
    let path = logs.join("transcript_full.jsonl");

    let base_steps = [
        json!({
            "step_index": 0,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "[Message] sender=sess_late/task-old finished"
        }),
        json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "",
            "tool_calls": [
                { "name": "run_command", "args": { "CommandLine": "hermes --version" } }
            ]
        }),
        json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "DONE",
            "content": "v0.23.4\n"
        }),
        json!({
            "step_index": 3,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "",
            "tool_calls": [
                { "name": "run_command", "args": { "CommandLine": "hermes auth add" } }
            ]
        }),
        json!({
            "step_index": 4,
            "type": "GENERIC",
            "status": "RUNNING",
            "content": "Tool is running as a background task with task id: sess_late/task-auth\nTask Description: OpenAI OAuth login"
        }),
    ];
    let base_text = base_steps
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n")
        + "\n";
    std::fs::write(&path, &base_text).expect("write base");

    let mut mon = AgyTranscriptMonitor::from_brain_dir_with_session(dir.clone(), "sess_late");
    let init_steps = mon.poll_post_turn_wakeup();
    assert!(mon.in_wakeup);
    assert!(!mon.wakeup_idle_settled);
    assert!(init_steps
        .iter()
        .any(|s| matches!(s, WakeupStep::BackgroundTaskStarted { task_id, .. } if task_id == "sess_late/task-auth")));
    assert!(mon.next_deadline(Instant::now()).is_some());

    // Fast-forward past WAKEUP_IDLE_SETTLE_GRACE (3s): UI settles to `bgwait_*`,
    // while `wakeup_idle_settled` remains armed so late replies are NOT dropped.
    let mut settled_out = Vec::new();
    mon.check_wakeup_idle_settle(
        &mut settled_out,
        Instant::now() + WAKEUP_IDLE_SETTLE_GRACE + Duration::from_secs(1),
    );
    assert!(settled_out.iter().any(|s| matches!(s, WakeupStep::Settled)));
    assert!(!mon.in_wakeup);
    assert!(mon.wakeup_idle_settled);

    // Late in-progress PLANNER_RESPONSE(GENERATING) promotes back to active wakeup and blocks
    // premature settle until DONE arrives.
    let gen_line = json!({
        "step_index": 5,
        "type": "PLANNER_RESPONSE",
        "status": "GENERATING",
        "thinking": "Preparing OAuth instructions",
        "content": ""
    })
    .to_string();
    std::fs::write(&path, format!("{base_text}{gen_line}\n")).expect("write generating");
    let gen_steps = mon.poll_post_turn_wakeup();
    assert!(mon.in_wakeup);
    assert!(!mon.wakeup_idle_settled);
    assert!(mon.has_in_progress_planner);
    assert!(
        gen_steps
            .iter()
            .any(|s| matches!(s, WakeupStep::Started { .. }))
    );
    assert!(
        gen_steps
            .iter()
            .any(|s| matches!(s, WakeupStep::Thinking { .. }))
    );

    let mut blocked_settle = Vec::new();
    mon.check_wakeup_idle_settle(
        &mut blocked_settle,
        Instant::now() + WAKEUP_IDLE_SETTLE_GRACE + Duration::from_secs(10),
    );
    assert!(
        blocked_settle.is_empty(),
        "in-progress planner must prevent premature idle settle"
    );

    let done_line = json!({
        "step_index": 5,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "thinking": "Preparing OAuth instructions",
        "content": "Hermes 已完成升级，请完成授权",
        "tool_calls": []
    })
    .to_string();
    let after_case_a = format!("{base_text}{done_line}\n");
    std::fs::write(&path, &after_case_a).expect("write done");
    let done_steps = mon.poll_post_turn_wakeup();
    assert!(done_steps.iter().any(|s| matches!(
        s,
        WakeupStep::Message { text, .. } if text == "Hermes 已完成升级，请完成授权"
    )));
    assert!(done_steps.iter().any(|s| matches!(s, WakeupStep::Settled)));
    assert!(!mon.in_wakeup);
    assert!(!mon.wakeup_idle_settled);
    assert!(!mon.has_in_progress_planner);

    // Also test direct late PLANNER_RESPONSE(DONE) with tool calls straight from `wakeup_idle_settled`.
    let step6_to_8 = [
        json!({
            "step_index": 6,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "[Message] sender=sess_late/task-auth finished"
        }),
        json!({
            "step_index": 7,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "",
            "tool_calls": [
                { "name": "run_command", "args": { "CommandLine": "sleep 20" } }
            ]
        }),
        json!({
            "step_index": 8,
            "type": "GENERIC",
            "status": "RUNNING",
            "content": "Tool is running as a background task with task id: sess_late/task-2\nTask Description: sleep 20"
        }),
    ]
    .iter()
    .map(Value::to_string)
    .collect::<Vec<_>>()
    .join("\n")
        + "\n";
    let mid_text = format!("{after_case_a}{step6_to_8}");
    std::fs::write(&path, &mid_text).expect("write step6_to_8");
    let _ = mon.poll_post_turn_wakeup();
    let mut s2 = Vec::new();
    mon.check_wakeup_idle_settle(
        &mut s2,
        Instant::now() + WAKEUP_IDLE_SETTLE_GRACE + Duration::from_secs(1),
    );
    assert!(mon.wakeup_idle_settled);

    let late_tool_step = json!({
        "step_index": 9,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "content": "Checking final status",
        "tool_calls": [
            { "name": "run_command", "args": { "CommandLine": "echo check" } }
        ]
    })
    .to_string();
    std::fs::write(&path, format!("{mid_text}{late_tool_step}\n")).expect("write step9");
    let late_tool_steps = mon.poll_post_turn_wakeup();
    assert!(
        late_tool_steps
            .iter()
            .any(|s| matches!(s, WakeupStep::Started { .. }))
    );
    assert!(late_tool_steps.iter().any(|s| matches!(
        s,
        WakeupStep::Message { text, .. } if text == "Checking final status"
    )));
    assert!(late_tool_steps.iter().any(|s| matches!(
        s,
        WakeupStep::Tool {
            status: ToolCallStatus::Running,
            ..
        }
    )));

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn post_wakeup_acp_replay_filter_suppresses_replays_and_preserves_new_turn_output() {
    assert!(strip_normalized_prefix("OKAY let us check", "OK").is_none());
    assert!(strip_normalized_prefix("OK\n\nNext", "OK").is_some());

    let mut wakeup_tools = WakeupToolRegistry::default();
    let mut replay_filter = PostWakeupAcpReplayFilter::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState::default();
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(64);

    // Simulate post-turn wakeup activity with a settled tool + still-running bg tool + message.
    wakeup_tools.begin_turn();
    wakeup_tools.mark_wakeup_generation();
    let _ = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_1_0",
        ToolCallStatus::Running,
        ToolCallDetail::Shell {
            command: "hermes --version".into(),
            cwd: None,
            exit_code: None,
            output_preview: None,
        },
    );
    let _ = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_1_0",
        ToolCallStatus::Completed,
        ToolCallDetail::Shell {
            command: "hermes --version".into(),
            cwd: None,
            exit_code: Some(0),
            output_preview: Some("v0.23.4".into()),
        },
    );
    let _ = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_2_0",
        ToolCallStatus::Running,
        ToolCallDetail::Shell {
            command: "hermes auth add".into(),
            cwd: None,
            exit_code: None,
            output_preview: None,
        },
    );
    let bg_info = BackgroundTaskInfo {
        task_id: Some("conv_t/task-auth".into()),
        label: Some("OpenAI OAuth".into()),
        log_path: Some("/tmp/auth.log".into()),
    };
    wakeup_tools.mark_background_task("wake_tool_2_0", bg_info.clone());
    bg_tracker.record_started(
        "conv_t/task-auth".into(),
        Some("wake_tool_2_0".into()),
        Some("/tmp/auth.log".into()),
        Some(bg_info),
    );

    replay_filter.record_wakeup_thinking("wake_th_1", "Thinking…");
    replay_filter.record_wakeup_thinking("wake_th_2", "Checked\n  upgrade");
    replay_filter.record_wakeup_message("Hermes 已完成升级，并已发起 OAuth");

    // Turn 2 starts: ACP replays thinking, both tools, and split wakeup message, then new reply.
    wakeup_tools.begin_turn();
    replay_filter.begin_foreground_turn();
    seg_state.turn_tag = "turn2".into();
    assert!(replay_filter.is_active());

    for update in [
        json!({
            "sessionUpdate": "agent_thought_chunk",
            "content": { "text": "Checked upgrade" }
        }),
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_r1",
            "kind": "execute",
            "status": "in_progress",
            "rawInput": { "CommandLine": "hermes --version" }
        }),
        json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_r1",
            "kind": "execute",
            "status": "completed",
            "rawInput": { "CommandLine": "hermes --version" }
        }),
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_r2",
            "kind": "execute",
            "status": "in_progress",
            "rawInput": { "CommandLine": "hermes auth add" },
            "rawOutput": "Tool is running as a background task with task id: conv_t/task-auth\n"
        }),
        json!({
            "sessionUpdate": "agent_message_chunk",
            "content": { "text": "Hermes 已完成" }
        }),
        json!({
            "sessionUpdate": "agent_message_chunk",
            "content": { "text": "升级，并已发起 OAuth" }
        }),
    ] {
        let _ = handle_acp_session_update(
            "ag_t",
            "conv_t",
            &update,
            false,
            &mut wakeup_tools,
            &mut replay_filter,
            &mut bg_tracker,
            &mut seg_state,
            &mut tool_cache,
            &mut subagent_monitors,
            &mut last_ask_raw,
            &evt_tx,
        )
        .await;
    }
    assert!(
        evt_rx.try_recv().is_err(),
        "replayed wakeup thought, tools, running bg task, and split message must be suppressed"
    );

    // Now verify shared-prefix divergence preserves 100% of a new Turn 2 message.
    replay_filter.record_wakeup_message("Hermes 已完成升级，正在等待授权");
    replay_filter.begin_foreground_turn();
    let _ = handle_acp_session_update(
        "ag_t",
        "conv_t",
        &json!({
            "sessionUpdate": "agent_message_chunk",
            "content": { "text": "Hermes " }
        }),
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    assert!(
        evt_rx.try_recv().is_err(),
        "shared prefix should buffer briefly before diverging"
    );
    let _ = handle_acp_session_update(
        "ag_t",
        "conv_t",
        &json!({
            "sessionUpdate": "agent_message_chunk",
            "content": { "text": "service is active" }
        }),
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    assert!(!replay_filter.is_active());
    let ev = evt_rx.try_recv().expect("flushed combined new message");
    assert!(matches!(
        ev,
        DriverEvent::AssistantText { text, .. } if text == "Hermes service is active"
    ));
}

#[tokio::test]
async fn idle_session_drops_stray_acp_replay_and_keeps_session_info_update() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    assert!(!should_allow_acp_session_update(
        true,
        true,
        false,
        "agent_message_chunk"
    ));
    assert!(!should_allow_acp_session_update(
        false,
        false,
        false,
        "agent_message_chunk"
    ));
    assert!(!should_allow_acp_session_update(
        false,
        false,
        false,
        "agent_thought_chunk"
    ));
    assert!(!should_allow_acp_session_update(
        false,
        false,
        false,
        "tool_call"
    ));
    assert!(should_allow_acp_session_update(
        false,
        false,
        false,
        "session_info_update"
    ));
    assert!(should_allow_acp_session_update(
        false,
        false,
        true,
        "tool_call"
    ));
    assert!(should_allow_acp_session_update(
        false,
        false,
        true,
        "session_info_update"
    ));
    assert!(!should_allow_acp_session_update(
        false,
        false,
        true,
        "agent_message_chunk"
    ));

    let short_id = uuid::Uuid::new_v4().simple().to_string();
    let tmp_data = std::env::temp_dir().join(format!("o_agy_idle_guard_{short_id}"));
    std::fs::create_dir_all(&tmp_data).expect("mkdir tmp data");
    let sock_path = std::env::temp_dir().join(format!("o_agy_idle_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let sess_srv = format!("idle_srv_{short_id}");
    let (inject_tx, mut inject_rx) = mpsc::channel::<()>(1);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = tokio::io::BufReader::new(rh).lines();
        let mut seq = 1u64;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        loop {
            tokio::select! {
                biased;
                _ = inject_rx.recv() => {
                    for update in [
                        json!({ "sessionUpdate": "agent_thought_chunk", "content": { "text": "STRAY_THOUGHT" } }),
                        json!({ "sessionUpdate": "tool_call", "toolCallId": "call_stray", "kind": "execute", "status": "completed", "rawInput": { "CommandLine": "echo stray" } }),
                        json!({ "sessionUpdate": "agent_message_chunk", "content": { "text": "STRAY_MSG" } }),
                        json!({ "sessionUpdate": "session_info_update", "title": "Refreshed Idle Title" }),
                    ] {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": { "sessionId": sess_srv, "update": update }
                            }),
                        )
                        .await;
                    }
                }
                line_res = lines.next_line() => {
                    let Ok(Some(raw_line)) = line_res else { break; };
                    let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw_line) else { continue; };
                    let Ok(req) = serde_json::from_str::<Value>(&line) else { continue; };
                    let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                    match method {
                        "initialize" => {
                            send_stdout(&mut wh, &mut seq, json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } })).await;
                        }
                        "session/new" => {
                            send_stdout(&mut wh, &mut seq, json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": sess_srv } })).await;
                        }
                        "session/prompt" => {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": { "sessionId": sess_srv, "update": { "sessionUpdate": "agent_message_chunk", "content": { "type": "text", "text": "TURN1_OK" } } }
                                }),
                            ).await;
                            send_stdout(&mut wh, &mut seq, json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "stopReason": "end_turn" } })).await;
                        }
                        _ => {}
                    }
                }
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        tmp_data.to_string_lossy().to_string(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_idle_guard".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "hi".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send turn1");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn1 settle")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    inject_tx.send(()).await.expect("inject idle frames");
    let mut saw_title = false;
    let mut stray_events = Vec::new();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    while !saw_title && tokio::time::Instant::now() < deadline {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(200), evt_rx.recv()).await
        {
            match &ev {
                DriverEvent::SessionTitleUpdated { title } if title == "Refreshed Idle Title" => {
                    saw_title = true;
                }
                DriverEvent::AssistantText { .. }
                | DriverEvent::ThinkingText { .. }
                | DriverEvent::ToolCall { .. } => stray_events.push(ev),
                _ => {}
            }
        }
    }
    assert!(
        saw_title,
        "idle session must still apply session_info_update"
    );
    assert!(
        stray_events.is_empty(),
        "idle session must drop stray ACP text/thinking/tool updates, got: {stray_events:?}"
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&tmp_data);
}

#[tokio::test]
async fn transcript_bg_delta_arriving_before_acp_tool_call_binds_natively_without_synthetic_duplicate()
 {
    let mut wakeup_tools = WakeupToolRegistry::default();
    wakeup_tools.begin_turn();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut replay_filter = PostWakeupAcpReplayFilter::default();
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "t_race".to_string(),
        ..AgyStreamSegmentState::default()
    };
    let mut last_ask = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(32);

    // 1. OS file watcher wakes before ACP frame and delivers transcript bg delta first.
    apply_foreground_bg_deltas_with_mode(
        "ag_race",
        vec![BgTaskDelta::Started {
            task_id: "sess_race/task-s3".to_string(),
            call_id: None,
            description: Some("python3 -c".to_string()),
            log_path: Some("/tmp/task-s3.log".to_string()),
            expires_at: None,
            created_at: None,
            is_recurring: false,
            command: Some("python3 -c \"import time; time.sleep(60) # s3\"".to_string()),
            schedule_spec: None,
        }],
        false,
        false,
        true,
        &mut wakeup_tools,
        &mut bg_tracker,
        &mut tool_cache,
        &mut subagent_monitors,
        &evt_tx,
    )
    .await;

    assert!(
        evt_rx.try_recv().is_err(),
        "defer_unmatched_synth must not eagerly emit synthetic bg_task_* before ACP grace expires"
    );
    assert!(
        bg_tracker.next_unbound_synth_instant().is_some(),
        "deferred unbound task must schedule grace wakeup"
    );

    // 2. An unrelated completed shell arriving first must stay Completed and NOT hijack task-s3.
    let done_update = json!({
        "sessionUpdate": "tool_call",
        "toolCallId": "call_done_py_s3",
        "kind": "execute",
        "status": "completed",
        "rawInput": { "CommandLine": "python3 -c \"print(1)\"" },
        "rawOutput": { "exitCode": 0, "stdout": "1\n" }
    });
    handle_acp_session_update(
        "ag_race",
        "sess_race",
        &done_update,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask,
        &evt_tx,
    )
    .await;
    match evt_rx.try_recv().expect("completed shell event") {
        DriverEvent::ToolCall {
            call_id,
            status,
            background_task,
            ..
        } => {
            assert_eq!(call_id, "call_done_py_s3");
            assert_eq!(status, ToolCallStatus::Completed);
            assert!(
                background_task.is_none(),
                "completed shell must not steal deferred task-s3"
            );
        }
        other => panic!("unexpected event for done shell: {other:?}"),
    }

    // 3. Native ACP in_progress update for call_bg_py_s3 binds the deferred task in one event.
    let bg_update = json!({
        "sessionUpdate": "tool_call",
        "toolCallId": "call_bg_py_s3",
        "kind": "execute",
        "status": "in_progress",
        "rawInput": { "CommandLine": "python3 -c \"import time; time.sleep(60) # s3\"" }
    });
    handle_acp_session_update(
        "ag_race",
        "sess_race",
        &bg_update,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask,
        &evt_tx,
    )
    .await;
    match evt_rx.try_recv().expect("native bg tool event") {
        DriverEvent::ToolCall {
            call_id,
            status,
            background_task,
            ..
        } => {
            assert_eq!(call_id, "call_bg_py_s3");
            assert_eq!(status, ToolCallStatus::Running);
            let bg = background_task.expect("call_bg_py_s3 must carry bound background_task");
            assert_eq!(bg.task_id.as_deref(), Some("sess_race/task-s3"));
        }
        other => panic!("unexpected event for bg shell: {other:?}"),
    }
    assert!(evt_rx.try_recv().is_err(), "no duplicate card emitted");
    assert_eq!(
        bg_tracker.call_id_for("sess_race/task-s3"),
        Some("call_bg_py_s3")
    );
    assert!(bg_tracker.next_unbound_synth_instant().is_none());

    // 4. An ACP-less task still materializes as synthetic bg_task_* once due.
    apply_foreground_bg_deltas_with_mode(
        "ag_race",
        vec![BgTaskDelta::Started {
            task_id: "sess_race/task-orphan".to_string(),
            call_id: None,
            description: Some("sleep 30".to_string()),
            log_path: None,
            expires_at: None,
            created_at: None,
            is_recurring: false,
            command: Some("sleep 30".to_string()),
            schedule_spec: None,
        }],
        false,
        false,
        true,
        &mut wakeup_tools,
        &mut bg_tracker,
        &mut tool_cache,
        &mut subagent_monitors,
        &evt_tx,
    )
    .await;
    materialize_due_unbound_bg_tasks(
        "ag_race",
        true,
        false,
        &mut wakeup_tools,
        &mut bg_tracker,
        &mut tool_cache,
        &mut subagent_monitors,
        &evt_tx,
    )
    .await;
    match evt_rx.try_recv().expect("synthetic fallback event") {
        DriverEvent::ToolCall {
            call_id,
            status,
            background_task,
            ..
        } => {
            assert_eq!(call_id, "bg_task_sess_race_task-orphan");
            assert_eq!(status, ToolCallStatus::Running);
            assert_eq!(
                background_task.and_then(|b| b.task_id).as_deref(),
                Some("sess_race/task-orphan")
            );
        }
        other => panic!("unexpected event for orphan bg task: {other:?}"),
    }
}

#[tokio::test]
async fn agy_human_steer_preserves_active_subagents_and_background_tasks_without_cancel() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicU64, AtomicUsize};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let tmp_data = std::env::temp_dir().join(format!("o_agy_steer_keep_{short_id}"));
    let sess_id = format!("sess-steer-keep-{short_id}");
    let sub_id = "bbbbbbbb-1111-2222-3333-cccccccccccc";
    let parent_logs = tmp_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    let sub_logs = tmp_data
        .join("brain")
        .join(sub_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&parent_logs).expect("mkdir parent logs");
    std::fs::create_dir_all(&sub_logs).expect("mkdir sub logs");
    let parent_tx_path = parent_logs.join("transcript_full.jsonl");
    let sub_tx_path = sub_logs.join("transcript_full.jsonl");
    let sock_path = std::env::temp_dir().join(format!("o_agy_steer_keep_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let cancel_count = Arc::new(AtomicUsize::new(0));
    let cancel_srv = Arc::clone(&cancel_count);
    let prompts_seen: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let prompts_srv = Arc::clone(&prompts_seen);
    let parent_tx_srv = parent_tx_path.clone();
    let sub_tx_srv = sub_tx_path.clone();
    let sess_srv = sess_id.clone();

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut inflight_prompt_id: Option<Value> = None;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) =
                serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } }),
                    )
                    .await;
                }
                "session/new" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": sess_srv } }),
                    )
                    .await;
                }
                "session/prompt" => {
                    let text = req
                        .pointer("/params/prompt/0/text")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    prompts_srv.lock().await.push(text.clone());
                    // Real `agy acp` completes the prior prompt RPC immediately with
                    // `end_turn` when a concurrent steer arrives (zero force cancel).
                    if let Some(prev_pid) = inflight_prompt_id.take() {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "jsonrpc": "2.0", "id": prev_pid, "result": { "stopReason": "end_turn" } }),
                        )
                        .await;
                    }
                    if text == "LAUNCH_DAEMON_AND_SUB" {
                        inflight_prompt_id = Some(req["id"].clone());
                        // Emit a background daemon tool call + subagent spawn while turn 1 stays open.
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": sess_srv,
                                    "update": {
                                        "sessionUpdate": "tool_call",
                                        "toolCallId": "call_tauri_daemon",
                                        "kind": "execute",
                                        "status": "in_progress",
                                        "rawInput": { "CommandLine": "npm run tauri dev" }
                                    }
                                }
                            }),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": sess_srv,
                                    "update": {
                                        "sessionUpdate": "tool_call",
                                        "toolCallId": "call_sub_keep",
                                        "title": "Invoke subagent",
                                        "status": "completed",
                                        "rawInput": { "Role": "Parallel Worker", "Prompt": "Work in parallel" },
                                        "content": [{
                                            "type": "content",
                                            "content": {
                                                "type": "text",
                                                "text": format!("Subagent launched conversationId={sub_id}")
                                            }
                                        }]
                                    }
                                }
                            }),
                        )
                        .await;
                        let parent_lines = [
                            json!({
                                "step_index": 0,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "",
                                "tool_calls": [{
                                    "id": "tp_daemon",
                                    "name": "run_command",
                                    "args": { "CommandLine": "npm run tauri dev" }
                                }]
                            }),
                            json!({
                                "step_index": 1,
                                "type": "GENERIC",
                                "status": "RUNNING",
                                "content": format!("Tool is running as a background task with task id: {sess_srv}/task-152\nTask Description: npm run tauri dev")
                            }),
                        ]
                        .iter()
                        .map(Value::to_string)
                        .collect::<Vec<_>>()
                        .join("\n")
                            + "\n";
                        std::fs::write(&parent_tx_srv, parent_lines).expect("write parent tx");
                        let sub_lines = [json!({
                            "step_index": 0,
                            "type": "PLANNER_RESPONSE",
                            "status": "DONE",
                            "thinking": "Worker investigating",
                            "content": ""
                        })]
                        .iter()
                        .map(Value::to_string)
                        .collect::<Vec<_>>()
                        .join("\n")
                            + "\n";
                        std::fs::write(&sub_tx_srv, sub_lines).expect("write sub tx");
                    } else {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": sess_srv,
                                    "update": {
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": { "type": "text", "text": format!("steered:{text}") }
                                    }
                                }
                            }),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "stopReason": "end_turn" } }),
                        )
                        .await;
                    }
                }
                "session/cancel" => {
                    cancel_srv.fetch_add(1, Ordering::SeqCst);
                    if let Some(pid) = inflight_prompt_id.take() {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "jsonrpc": "2.0", "id": pid, "result": { "stopReason": "cancelled" } }),
                        )
                        .await;
                    }
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(128);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        tmp_data.to_string_lossy().to_string(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_steer_keep".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "LAUNCH_DAEMON_AND_SUB".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send t1");

    // Wait until BOTH background daemon AND running subagent are registered live.
    let mut saw_daemon_bg = false;
    let mut saw_sub_running = false;
    while !(saw_daemon_bg && saw_sub_running) {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("t1 daemon+sub timeout")
            .expect("ev");
        match ev {
            DriverEvent::ToolCall {
                call_id,
                status: ToolCallStatus::Running,
                background_task: Some(bg),
                ..
            } if call_id == "call_tauri_daemon"
                && bg.task_id.as_deref() == Some(&format!("{sess_id}/task-152")) =>
            {
                saw_daemon_bg = true;
            }
            DriverEvent::ProviderSubagentUpsert(d)
                if d.subagent_id == sub_id && d.status == ProviderSubagentStatus::Running =>
            {
                saw_sub_running = true;
            }
            _ => {}
        }
    }

    // Send a Human Steer mid-turn while both daemon and subagent are running.
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_steer".into(),
            prompt: "STEER_WITHOUT_KILLING".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send steer");

    // Steer reply must arrive cleanly AND settle into bgwait (NOT Idle, NOT Failed daemon,
    // NOT Canceled subagent, and ZERO session/cancel!).
    let mut saw_steer_reply = false;
    let mut returned_to_bgwait = false;
    while !(saw_steer_reply && returned_to_bgwait) {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("steer settle timeout")
            .expect("ev");
        match ev {
            DriverEvent::ReconcileBackgroundTasks(items)
                if items.iter().any(|(id, _)| id == "call_tauri_daemon") =>
            {
                panic!("Human Steer MUST NOT reconcile active daemon background task Failed!");
            }
            DriverEvent::ToolCall {
                call_id,
                status: ToolCallStatus::Failed,
                ..
            } if call_id == "call_tauri_daemon" => {
                panic!("Human Steer MUST NOT mark active daemon background task Failed!");
            }
            DriverEvent::ProviderSubagentUpsert(d)
                if d.subagent_id == sub_id && d.status == ProviderSubagentStatus::Canceled =>
            {
                panic!("Human Steer MUST NOT mark active subagent Canceled!");
            }
            DriverEvent::AssistantText { text, .. }
                if text.contains("steered:STEER_WITHOUT_KILLING") =>
            {
                saw_steer_reply = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Waiting { .. }) => {
                returned_to_bgwait = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => {
                panic!("must remain in waiting:* background state while daemon is still running");
            }
            _ => {}
        }
    }
    assert_eq!(
        cancel_count.load(Ordering::SeqCst),
        0,
        "Human Steer MUST emit zero session/cancel"
    );

    // Now send a follow-up prompt while `active_prompt_rpc_key == None` (waiting on bg daemon + subagent):
    // must dispatch directly with zero session/cancel and still keep daemon + subagent alive!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_followup_wait".into(),
            prompt: "FOLLOWUP_DURING_BGWAIT".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send followup during bgwait");

    let mut saw_followup_reply = false;
    let mut back_to_bgwait = false;
    while !(saw_followup_reply && back_to_bgwait) {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("followup during bgwait timeout")
            .expect("ev");
        match ev {
            DriverEvent::ReconcileBackgroundTasks(items)
                if items.iter().any(|(id, _)| id == "call_tauri_daemon") =>
            {
                panic!("follow-up during bgwait MUST NOT clear active daemon task!");
            }
            DriverEvent::ProviderSubagentUpsert(d)
                if d.subagent_id == sub_id && d.status == ProviderSubagentStatus::Canceled =>
            {
                panic!("follow-up during bgwait MUST NOT cancel active subagent!");
            }
            DriverEvent::AssistantText { text, .. }
                if text.contains("steered:FOLLOWUP_DURING_BGWAIT") =>
            {
                saw_followup_reply = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Waiting { .. }) => {
                back_to_bgwait = true;
            }
            _ => {}
        }
    }
    assert_eq!(
        cancel_count.load(Ordering::SeqCst),
        0,
        "follow-up during bgwait MUST emit zero session/cancel"
    );
    assert_eq!(
        *prompts_seen.lock().await,
        vec![
            "LAUNCH_DAEMON_AND_SUB".to_string(),
            "STEER_WITHOUT_KILLING".to_string(),
            "FOLLOWUP_DURING_BGWAIT".to_string(),
        ]
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&tmp_data);
}

#[tokio::test]
async fn agy_human_steer_falls_back_to_priority_queue_when_server_rejects_concurrent_prompt() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicU64, AtomicUsize};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_steer_fb_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let cancel_count = Arc::new(AtomicUsize::new(0));
    let cancel_srv = Arc::clone(&cancel_count);
    let completed_prompts: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let completed_srv = Arc::clone(&completed_prompts);
    let (release_tx, mut release_rx) = mpsc::channel::<()>(1);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut inflight_prompt_id: Option<Value> = None;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        loop {
            tokio::select! {
                _ = release_rx.recv() => {
                    if let Some(pid) = inflight_prompt_id.take() {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "jsonrpc": "2.0", "id": pid, "result": { "stopReason": "end_turn" } }),
                        )
                        .await;
                    }
                }
                maybe_line = lines.next_line() => {
                    let Ok(Some(raw_line)) = maybe_line else { break; };
                    let Ok(ShimFrame::WriteStdin { line, .. }) =
                        serde_json::from_str::<ShimFrame>(&raw_line)
                    else {
                        continue;
                    };
                    let Ok(req) = serde_json::from_str::<Value>(&line) else {
                        continue;
                    };
                    let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                    match method {
                        "initialize" => {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } }),
                            )
                            .await;
                        }
                        "session/new" => {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": "sess-fb" } }),
                            )
                            .await;
                        }
                        "session/prompt" => {
                            let text = req
                                .pointer("/params/prompt/0/text")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string();
                            if inflight_prompt_id.is_some() {
                                // Simulate a strict/older server rejecting concurrent prompts.
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "error": { "code": -32000, "message": "prompt already in progress" }
                                    }),
                                )
                                .await;
                            } else if text == "SLOW_STRICT" {
                                completed_srv.lock().await.push(text);
                                inflight_prompt_id = Some(req["id"].clone());
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": "sess-fb",
                                            "update": {
                                                "sessionUpdate": "agent_thought_chunk",
                                                "content": { "type": "text", "text": "strict thinking" }
                                            }
                                        }
                                    }),
                                )
                                .await;
                            } else {
                                completed_srv.lock().await.push(text.clone());
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": "sess-fb",
                                            "update": {
                                                "sessionUpdate": "agent_message_chunk",
                                                "content": { "type": "text", "text": format!("ok:{text}") }
                                            }
                                        }
                                    }),
                                )
                                .await;
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "stopReason": "end_turn" } }),
                                )
                                .await;
                            }
                        }
                        "session/cancel" => {
                            cancel_srv.fetch_add(1, Ordering::SeqCst);
                        }
                        _ => {}
                    }
                }
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_steer_fb".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "SLOW_STRICT".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("t1");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("thinking")
            .expect("ev");
        if matches!(ev, DriverEvent::ThinkingText { .. }) {
            break;
        }
    }
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_ag".into(),
            prompt: "AGENT_AFTER".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["m_ag".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("agent q");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_hu".into(),
            prompt: "HUMAN_STEER_FB".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_hu".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("human steer");

    // Wait until rejected concurrent steer transparently falls back to Queued.
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("fallback queued")
            .expect("ev");
        if matches!(
            ev,
            DriverEvent::PromptDeliveryUpdated {
                ref message_ids,
                status: AgentMessageDeliveryStatus::Queued,
                ..
            } if message_ids == &vec!["m_hu".to_string()]
        ) {
            break;
        }
    }
    release_tx.send(()).await.expect("release slow");

    let mut saw_ag_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("drain idle")
            .expect("ev");
        match ev {
            DriverEvent::StatusChanged(AgentStatus::Error { .. }) => {
                panic!("concurrent-prompt rejection must fall back silently without Error status");
            }
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["m_ag".to_string()] => {
                saw_ag_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_ag_settled => break,
            _ => {}
        }
    }
    assert_eq!(cancel_count.load(Ordering::SeqCst), 0);
    assert_eq!(
        *completed_prompts.lock().await,
        vec![
            "SLOW_STRICT".to_string(),
            "HUMAN_STEER_FB".to_string(),
            "AGENT_AFTER".to_string(),
        ]
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
}

#[cfg(unix)]
#[tokio::test]
async fn agy_steer_during_pending_permission_queues_nondestructively_and_multi_perm_waits_for_all_gates()
 {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicU64, AtomicUsize};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_opt_a_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let cancel_count = Arc::new(AtomicUsize::new(0));
    let cancel_srv = Arc::clone(&cancel_count);
    let prompts_seen: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let prompts_srv = Arc::clone(&prompts_seen);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut turn1_rpc_id: Option<Value> = None;
        let mut perm_replies = 0usize;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) =
                serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req.get("method").and_then(|v| v.as_str());
            if method.is_none() && req.get("result").is_some() {
                perm_replies += 1;
                if perm_replies == 2
                    && let Some(pid) = turn1_rpc_id.take()
                {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": pid, "result": { "stopReason": "end_turn" } }),
                    )
                    .await;
                }
                continue;
            }
            match method.unwrap_or("") {
                "initialize" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } }),
                    )
                    .await;
                }
                "session/new" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": "sess-opt-a" } }),
                    )
                    .await;
                }
                "session/prompt" => {
                    let text = req
                        .pointer("/params/prompt/0/text")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    prompts_srv.lock().await.push(text.clone());
                    if text == "TRIGGER_TWO_GATES" {
                        turn1_rpc_id = Some(req["id"].clone());
                        for (rid, cmd) in [(901, "echo gate1"), (902, "echo gate2")] {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "id": rid,
                                    "method": "session/request_permission",
                                    "params": {
                                        "sessionId": "sess-opt-a",
                                        "toolCall": {
                                            "toolCallId": format!("tc_{rid}"),
                                            "title": format!("Run {cmd}"),
                                            "kind": "execute",
                                            "rawInput": { "CommandLine": cmd }
                                        },
                                        "options": [
                                            { "optionId": "allow_once", "kind": "allow_once", "name": "Allow" },
                                            { "optionId": "reject_once", "kind": "reject_once", "name": "Deny" }
                                        ]
                                    }
                                }),
                            )
                            .await;
                        }
                    } else {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "stopReason": "end_turn" } }),
                        )
                        .await;
                    }
                }
                "session/cancel" => {
                    cancel_srv.fetch_add(1, Ordering::SeqCst);
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(128);
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_opt_a".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        if matches!(
            tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot")
                .expect("ev"),
            DriverEvent::StatusChanged(AgentStatus::Idle)
        ) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "TRIGGER_TWO_GATES".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("t1");

    let mut perm_ids = Vec::new();
    while perm_ids.len() < 2 {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("perm timeout")
            .expect("ev");
        if let DriverEvent::PermissionRequest { request_id, .. } = ev {
            perm_ids.push(request_id);
        }
    }

    // Enqueue an agent prompt and a human steer while BOTH permissions are pending.
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_agent".into(),
            prompt: "AGENT_QUEUED".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["m_agent".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("agent queue");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_steer".into(),
            prompt: "HUMAN_STEER_GATED".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_steer".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("human steer");

    let mut saw_steer_queued = false;
    while !saw_steer_queued {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("steer queued timeout")
            .expect("ev");
        if let DriverEvent::PromptDeliveryUpdated {
            message_ids,
            status,
            ..
        } = ev
            && message_ids == vec!["m_steer".to_string()]
        {
            assert_eq!(
                status,
                AgentMessageDeliveryStatus::Queued,
                "Option A: Steer during pending permission MUST queue, never Drop"
            );
            saw_steer_queued = true;
        }
    }
    assert_eq!(
        *prompts_seen.lock().await,
        vec!["TRIGGER_TWO_GATES".to_string()],
        "Steer during pending permission must NOT write a mid-gate session/prompt"
    );
    assert_eq!(cancel_count.load(Ordering::SeqCst), 0);

    // Resolving ONLY the first permission must keep status AwaitingPermission(perm_ids[1]).
    cmd_tx
        .send(DriverCommand::ResolvePermission {
            request_id: perm_ids[0].clone(),
            decision: "allow".into(),
            delivery_receipt: None,
        })
        .await
        .expect("resolve p1");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("post p1 status")
            .expect("ev");
        match ev {
            DriverEvent::StatusChanged(AgentStatus::Running { .. }) => {
                panic!("must NOT emit Running while second permission is still pending");
            }
            DriverEvent::StatusChanged(AgentStatus::AwaitingPermission { request_id, .. })
                if request_id == perm_ids[1] =>
            {
                break;
            }
            _ => {}
        }
    }

    // Resolving the second permission restores Running, settles t1, and drains HUMAN_STEER_GATED
    // AHEAD of AGENT_QUEUED.
    cmd_tx
        .send(DriverCommand::ResolvePermission {
            request_id: perm_ids[1].clone(),
            decision: "allow".into(),
            delivery_receipt: None,
        })
        .await
        .expect("resolve p2");

    let mut saw_running_after_p2 = false;
    let mut saw_agent_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("final settle")
            .expect("ev");
        match ev {
            DriverEvent::StatusChanged(AgentStatus::Running { turn_id }) if turn_id == "t1" => {
                saw_running_after_p2 = true;
            }
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["m_agent".to_string()] => {
                saw_agent_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_agent_settled => break,
            _ => {}
        }
    }
    assert!(saw_running_after_p2);
    assert_eq!(cancel_count.load(Ordering::SeqCst), 0);
    assert_eq!(
        *prompts_seen.lock().await,
        vec![
            "TRIGGER_TWO_GATES".to_string(),
            "HUMAN_STEER_GATED".to_string(),
            "AGENT_QUEUED".to_string(),
        ]
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
}

#[cfg(unix)]
#[tokio::test]
async fn agy_active_wakeup_handles_queue_permission_steer_flush_and_interrupt_and_drain() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicU64, AtomicUsize};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let tmp_data = std::env::temp_dir().join(format!("o_agy_wake_sm_{short_id}"));
    let sess_id = format!("sess-wake-sm-{short_id}");
    let logs_dir = tmp_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let tx_path = logs_dir.join("transcript.jsonl");

    let sock_path = std::env::temp_dir().join(format!("o_agy_wake_sm_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let cancel_count = Arc::new(AtomicUsize::new(0));
    let cancel_srv = Arc::clone(&cancel_count);
    let prompts_seen: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let prompts_srv = Arc::clone(&prompts_seen);
    let (trigger_perm_tx, mut trigger_perm_rx) = mpsc::channel::<()>(2);
    let sess_srv = sess_id.clone();

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

        async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
            let frame = ShimFrame::StdoutLine {
                seq: Some(*seq),
                line: v.to_string(),
            };
            *seq += 1;
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        loop {
            tokio::select! {
                Some(()) = trigger_perm_rx.recv() => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "jsonrpc": "2.0",
                            "id": 777,
                            "method": "session/request_permission",
                            "params": {
                                "sessionId": sess_srv,
                                "toolCall": {
                                    "toolCallId": "tc_wake_perm",
                                    "title": "Run wake check",
                                    "kind": "execute",
                                    "rawInput": { "CommandLine": "echo wake_perm" }
                                },
                                "options": [
                                    { "optionId": "allow_once", "kind": "allow_once", "name": "Allow" },
                                    { "optionId": "reject_once", "kind": "reject_once", "name": "Deny" }
                                ]
                            }
                        }),
                    )
                    .await;
                }
                maybe_line = lines.next_line() => {
                    let Ok(Some(raw_line)) = maybe_line else { break; };
                    let Ok(ShimFrame::WriteStdin { line, .. }) =
                        serde_json::from_str::<ShimFrame>(&raw_line)
                    else {
                        continue;
                    };
                    let Ok(req) = serde_json::from_str::<Value>(&line) else {
                        continue;
                    };
                    let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                    match method {
                        "initialize" => {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } }),
                            )
                            .await;
                        }
                        "session/new" => {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": sess_srv } }),
                            )
                            .await;
                        }
                        "session/prompt" => {
                            let text = req
                                .pointer("/params/prompt/0/text")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string();
                            prompts_srv.lock().await.push(text);
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "stopReason": "end_turn" } }),
                            )
                            .await;
                        }
                        "session/cancel" => {
                            cancel_srv.fetch_add(1, Ordering::SeqCst);
                        }
                        _ => {}
                    }
                }
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(128);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        tmp_data.to_string_lossy().to_string(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_wake_sm".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        if matches!(
            tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot")
                .expect("ev"),
            DriverEvent::StatusChanged(AgentStatus::Idle)
        ) {
            break;
        }
    }

    // Helper to append transcript lines
    let append_steps = |steps: &[Value]| {
        use std::io::Write;
        let mut fh = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&tx_path)
            .expect("open tx");
        for st in steps {
            writeln!(fh, "{st}").expect("write step");
        }
        fh.flush().expect("flush");
    };

    // 1. Trigger active wakeup_1 -> Queue during wakeup must NOT discard wakeup output and
    //    must drain cleanly when WakeupStep::Settled fires.
    append_steps(&[json!({
        "step_index": 1,
        "type": "SYSTEM_MESSAGE",
        "status": "DONE",
        "content": "<SYSTEM_MESSAGE>Background task finished</SYSTEM_MESSAGE>"
    })]);
    let wake_tid_1 = loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("wake1 start")
            .expect("ev");
        if let DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup { turn_id, source }) = ev
            && !source.starts_with("waiting:")
        {
            break turn_id;
        }
    };
    assert!(wake_tid_1.starts_with("wakeup_"));

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_after_wake1".into(),
            prompt: "QUEUED_DURING_WAKE1".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_w1".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("queue during wake1");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("m_w1 queued")
            .expect("ev");
        if let DriverEvent::PromptDeliveryUpdated {
            message_ids,
            status,
            blocking_turn_id,
            ..
        } = ev
            && message_ids == vec!["m_w1".to_string()]
        {
            assert_eq!(status, AgentMessageDeliveryStatus::Queued);
            assert_eq!(blocking_turn_id.as_deref(), Some(wake_tid_1.as_str()));
            break;
        }
    }
    assert!(
        prompts_seen.lock().await.is_empty(),
        "Queue during active wakeup must wait for wakeup settlement"
    );

    // Complete wakeup_1 in transcript -> unread wakeup reply emits, then QUEUED_DURING_WAKE1 drains!
    append_steps(&[json!({
        "step_index": 2,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "content": "WAKE1_REPORT"
    })]);
    let mut saw_wake1_text = false;
    let mut saw_w1_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("wake1 settle + drain")
            .expect("ev");
        match ev {
            DriverEvent::AssistantText { text, .. } if text.contains("WAKE1_REPORT") => {
                saw_wake1_text = true;
            }
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["m_w1".to_string()] => {
                saw_w1_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_w1_settled => break,
            _ => {}
        }
    }
    assert!(saw_wake1_text, "unread wakeup text must NOT be discarded");

    // 2. Trigger active wakeup_2 -> permission during wakeup restores AutonomousWakeup on
    //    resolve, then unread transcript step + Human Steer flushes unread wakeup text BEFORE
    //    steering with zero session/cancel.
    append_steps(&[json!({
        "step_index": 3,
        "type": "SYSTEM_MESSAGE",
        "status": "DONE",
        "content": "<SYSTEM_MESSAGE>Timer fired</SYSTEM_MESSAGE>"
    })]);
    let wake_tid_2 = loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("wake2 start")
            .expect("ev");
        if let DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup { turn_id, source }) = ev
            && !source.starts_with("waiting:")
        {
            break turn_id;
        }
    };
    trigger_perm_tx.send(()).await.expect("trigger perm");
    let wake_perm_id = loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("wake perm")
            .expect("ev");
        if let DriverEvent::PermissionRequest { request_id, .. } = ev {
            break request_id;
        }
    };
    cmd_tx
        .send(DriverCommand::ResolvePermission {
            request_id: wake_perm_id,
            decision: "allow".into(),
            delivery_receipt: None,
        })
        .await
        .expect("resolve wake perm");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("restore wakeup status")
            .expect("ev");
        if let DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup { turn_id, source }) = ev
            && turn_id == wake_tid_2
            && !source.starts_with("waiting:")
        {
            break;
        }
    }

    // Write unread mid-wakeup output (completed planner step with pending tool call so
    // wakeup_2 is still active) immediately before sending Human Steer.
    append_steps(&[json!({
        "step_index": 4,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "thinking": "WAKE2_UNREAD_THOUGHT",
        "content": "WAKE2_UNREAD_PARTIAL",
        "tool_calls": [{ "id": "tc_w2", "name": "run_command", "args": { "CommandLine": "echo hi" } }]
    })]);
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_steer_wake2".into(),
            prompt: "STEER_DURING_WAKE2".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_w2".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("steer wake2");
    let mut saw_flushed_thought = false;
    let mut saw_w2_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("steer wake2 settle")
            .expect("ev");
        match ev {
            DriverEvent::ThinkingText { text, .. } if text.contains("WAKE2_UNREAD_THOUGHT") => {
                saw_flushed_thought = true;
            }
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["m_w2".to_string()] => {
                saw_w2_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_w2_settled => break,
            _ => {}
        }
    }
    assert!(
        saw_flushed_thought,
        "Human Steer during active wakeup must flush unread wakeup transcript deltas first"
    );
    assert_eq!(cancel_count.load(Ordering::SeqCst), 0);

    // 3. Trigger active wakeup_3 -> Queue a prompt, then InterruptAndDrainQueue MUST emit
    //    session/cancel AND immediately drain the queued prompt.
    append_steps(&[json!({
        "step_index": 5,
        "type": "SYSTEM_MESSAGE",
        "status": "DONE",
        "content": "<SYSTEM_MESSAGE>Subagent completed</SYSTEM_MESSAGE>"
    })]);
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("wake3 start")
            .expect("ev");
        if let DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup { source, .. }) = ev
            && !source.starts_with("waiting:")
        {
            break;
        }
    }
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_w3_drain".into(),
            prompt: "DRAIN_AFTER_WAKE3_CANCEL".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_w3".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("queue wake3");
    cmd_tx
        .send(DriverCommand::InterruptAndDrainQueue)
        .await
        .expect("interrupt and drain wake3");
    let mut saw_w3_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("wake3 cancel drain")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["m_w3".to_string()] => {
                saw_w3_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_w3_settled => break,
            _ => {}
        }
    }
    assert_eq!(
        cancel_count.load(Ordering::SeqCst),
        1,
        "InterruptAndDrainQueue during active wakeup must send session/cancel"
    );
    assert_eq!(
        *prompts_seen.lock().await,
        vec![
            "QUEUED_DURING_WAKE1".to_string(),
            "STEER_DURING_WAKE2".to_string(),
            "DRAIN_AFTER_WAKE3_CANCEL".to_string(),
        ]
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&tmp_data);
}

#[cfg(unix)]
#[tokio::test]
async fn run_agy_actor_reattach_persisted_initializing_emits_idle() {
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;

    use orbit_shim::ShimListener;

    let short_id = uuid::Uuid::new_v4().simple().to_string();
    let tmp_data = std::env::temp_dir().join(format!("o_agy_reattach_init_{short_id}"));
    std::fs::create_dir_all(&tmp_data).expect("mkdir tmp data");
    let sock_path = std::env::temp_dir().join(format!("o_agy_ri_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let sess_srv = format!("reattach_init_{short_id}");

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = tokio::io::BufReader::new(rh).lines();
        let mut seq = 1u64;
        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) =
                serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            let resp = match method {
                "initialize" => Some(json!({
                    "jsonrpc": "2.0",
                    "id": req["id"],
                    "result": { "protocolVersion": 1 }
                })),
                "session/new" => Some(json!({
                    "jsonrpc": "2.0",
                    "id": req["id"],
                    "result": { "sessionId": sess_srv }
                })),
                _ => None,
            };
            if let Some(v) = resp {
                let frame = ShimFrame::StdoutLine {
                    seq: Some(seq),
                    line: v.to_string(),
                };
                seq += 1;
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        tmp_data.to_string_lossy().to_string(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_reattach_init".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: true,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: true,
        acp_agent_id: None,
        acp_spec: None,
    };

    let actor = tokio::spawn(run_agy_actor(cfg, shim, true, cmd_rx, evt_tx));
    let mut saw_session_init = false;
    let mut saw_idle = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while !saw_idle && tokio::time::Instant::now() < deadline {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(500), evt_rx.recv()).await
        {
            match ev {
                DriverEvent::SessionInitialized {
                    persistence_ref, ..
                } => {
                    assert!(!persistence_ref.is_empty());
                    saw_session_init = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) => {
                    saw_idle = true;
                }
                _ => {}
            }
        }
    }
    assert!(saw_session_init, "reattach must emit SessionInitialized");
    assert!(
        saw_idle,
        "reattaching a persisted Initializing session must emit StatusChanged(Idle)"
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&tmp_data);
}

#[tokio::test]
async fn acp_explicit_message_ids_finalize_in_chronological_order_and_skip_whitespace() {
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "t1".into(),
        ..AgyStreamSegmentState::default()
    };
    let (evt_tx, mut evt_rx) = mpsc::channel(32);

    // 1. Whitespace-only opening chunk should not emit a phantom streaming AssistantText.
    emit_acp_message_text_to_stream(Some("m_blank"), "  \n\t ", &mut seg_state, &evt_tx).await;
    assert!(evt_rx.try_recv().is_err());

    // 2. Switching to explicit messageId "m1" finalizes (and skips) the whitespace-only
    //    entry, tracks active_msg_id = "t1_m1", and streams "First analysis".
    emit_acp_message_text_to_stream(Some("m1"), "First analysis", &mut seg_state, &evt_tx).await;
    assert_eq!(seg_state.active_msg_id.as_deref(), Some("t1_m1"));
    let ev1 = evt_rx.try_recv().expect("m1 streaming event");
    assert!(matches!(
        ev1,
        DriverEvent::AssistantText { ref item_id, ref text, streaming: true }
            if item_id == "t1_m1" && text == "First analysis"
    ));

    // 3. Entering a thinking chunk must immediately finalize "t1_m1" in place BEFORE
    //    emitting ThinkingText so SQLite keeps "t1_m1" ahead of the thinking step.
    emit_acp_thought_text_to_stream(Some("th1"), "Double-checking", &mut seg_state, &evt_tx).await;
    assert!(seg_state.active_msg_id.is_none());
    assert_eq!(seg_state.active_thought_id.as_deref(), Some("t1_th_th1"));
    let ev2 = evt_rx.try_recv().expect("m1 finalized before thinking");
    assert!(matches!(
        ev2,
        DriverEvent::AssistantText { ref item_id, ref text, streaming: false }
            if item_id == "t1_m1" && text == "First analysis"
    ));
    let ev3 = evt_rx.try_recv().expect("thinking event");
    assert!(matches!(
        ev3,
        DriverEvent::ThinkingText { ref item_id, ref text }
            if item_id == "t1_th_th1" && text == "Double-checking"
    ));

    // 4. Subsequent explicit messageId "m2" followed by "m3" finalizes "m2" before "m3",
    //    and finalize_agy_stream_segments drains remaining entries in insertion order.
    emit_acp_message_text_to_stream(Some("m2"), "Second reply", &mut seg_state, &evt_tx).await;
    emit_acp_message_text_to_stream(Some("m3"), "Final reply", &mut seg_state, &evt_tx).await;
    finalize_agy_stream_segments(&mut seg_state, &evt_tx).await;

    let mut remaining = Vec::new();
    while let Ok(ev) = evt_rx.try_recv() {
        remaining.push(ev);
    }
    assert_eq!(remaining.len(), 4);
    assert!(matches!(
        &remaining[0],
        DriverEvent::AssistantText { item_id, text, streaming: true }
            if item_id == "t1_m2" && text == "Second reply"
    ));
    assert!(matches!(
        &remaining[1],
        DriverEvent::AssistantText { item_id, text, streaming: false }
            if item_id == "t1_m2" && text == "Second reply"
    ));
    assert!(matches!(
        &remaining[2],
        DriverEvent::AssistantText { item_id, text, streaming: true }
            if item_id == "t1_m3" && text == "Final reply"
    ));
    assert!(matches!(
        &remaining[3],
        DriverEvent::AssistantText { item_id, text, streaming: false }
            if item_id == "t1_m3" && text == "Final reply"
    ));
    assert!(seg_state.msg_accum.is_empty());
    assert!(seg_state.msg_order.is_empty());
}

#[tokio::test]
async fn bug01_cross_turn_acp_schedule_replay_does_not_leak_ghost_running_tool() {
    let dir =
        std::env::temp_dir().join(format!("orbit_agy_bug01_{}", uuid::Uuid::new_v4().simple()));
    let sess_id = "sess_bug01";
    let logs_dir = dir
        .join("brain")
        .join(sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let tx_path = logs_dir.join("transcript_full.jsonl");

    let mut wakeup_tools = WakeupToolRegistry::with_data_dir(dir.clone());
    let mut replay_filter = PostWakeupAcpReplayFilter::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "wakeup_prev".into(),
        ..AgyStreamSegmentState::default()
    };
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(32);

    // 1. Post-turn wakeup creates `schedule` timer `wake_tool_5356_0` bound to `task-5357`.
    wakeup_tools.begin_turn();
    wakeup_tools.mark_wakeup_generation();
    let sched_detail = map_transcript_tool_detail(
        "schedule",
        Some(&json!({ "DurationSeconds": 600, "TimerCondition": "any", "Prompt": "check" })),
    );
    let _ =
        wakeup_tools.resolve_wakeup_tool("wake_tool_5356_0", ToolCallStatus::Running, sched_detail);
    let task_id = format!("{sess_id}/task-5357");
    let bg_info = BackgroundTaskInfo {
        task_id: Some(task_id.clone()),
        label: Some("One-shot timer (10m)".into()),
        log_path: None,
    };
    wakeup_tools.mark_background_task("wake_tool_5356_0", bg_info.clone());
    bg_tracker.record_started_with_expiry(
        task_id,
        Some("wake_tool_5356_0".into()),
        None,
        Some(bg_info),
        Some(Utc::now() + chrono::Duration::seconds(600)),
    );
    assert_eq!(
        bg_tracker.blocking_waiting_summary(),
        AgentWaitingSummary {
            timers: 1,
            ..Default::default()
        }
    );

    // 2. New user turn starts (`begin_turn` increments `current_turn_gen`).
    wakeup_tools.begin_turn();
    replay_filter.begin_foreground_turn();
    seg_state.turn_tag = "turn_new".into();

    // 3. ACP emits text chunk first (which deactivates `replay_filter`), then 1.2ms later
    //    replays `Run schedule` (`call_6615132393139535037`, `status: completed`, no exit code).
    let text_update = json!({
        "sessionUpdate": "agent_message_chunk",
        "content": { "type": "text", "text": "Cleaning up disk space now." }
    });
    let _ = handle_acp_session_update(
        "ag_bug01",
        sess_id,
        &text_update,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    assert!(!replay_filter.is_active());

    let replay_sched = json!({
        "sessionUpdate": "tool_call",
        "toolCallId": "call_6615132393139535037",
        "title": "Run schedule",
        "kind": "other",
        "status": "completed",
        "rawInput": { "DurationSeconds": 600, "TimerCondition": "any", "Prompt": "check" },
        "rawOutput": { "scheduled": true }
    });
    let _ = handle_acp_session_update(
        "ag_bug01",
        sess_id,
        &replay_sched,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;

    let mut emitted_tools = 0usize;
    while let Ok(ev) = evt_rx.try_recv() {
        if matches!(ev, DriverEvent::ToolCall { .. }) {
            emitted_tools += 1;
        }
    }
    assert_eq!(
        emitted_tools, 0,
        "cross-turn Run schedule replay must reconcile into wake_tool_5356_0 without duplicate card"
    );
    assert_eq!(
        wakeup_tools.lookup_canonical_id("call_6615132393139535037"),
        Some("wake_tool_5356_0")
    );
    assert!(
        !wakeup_tools.has_open_non_bg_tools(&bg_tracker.active_call_ids()),
        "must NOT leak an orphan Running non-bg tool entry"
    );

    // 4. Transcript writes PLANNER_RESPONSE(DONE) -> foreground_bg_wait_ready() must pass
    //    after grace and yield `waiting:1 timer`.
    let mut mon =
        AgyTranscriptMonitor::from_brain_dir_with_session(dir.join("brain").join(sess_id), sess_id);
    std::fs::write(
        &tx_path,
        format!(
            "{}\n",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "Cleanup finished, freed 33 GiB."
            })
        ),
    )
    .expect("write planner done");
    let _ = mon.poll_foreground_bg_deltas();
    let after_grace = Instant::now() + FOREGROUND_BG_WAIT_SETTLE_GRACE + Duration::from_millis(100);
    assert!(
        mon.foreground_bg_wait_ready(
            after_grace,
            None,
            wakeup_tools.has_open_non_bg_tools(&bg_tracker.active_call_ids()),
        ),
        "settled PLANNER_RESPONSE(DONE) with no open non-bg tools must enter waiting:1 timer"
    );
    assert_eq!(
        bg_tracker.blocking_waiting_summary(),
        AgentWaitingSummary {
            timers: 1,
            ..Default::default()
        }
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn bug02_drains_queued_notification_on_bgwait_entry_and_dispatches_during_bgwait_without_cancel()
 {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, AtomicU64};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_bug02_{short_id}.sock"));
    let agy_data = std::env::temp_dir().join(format!("o_agy_bug02_data_{short_id}"));
    let sess_id = format!("sess-bug02-{short_id}");
    let logs_dir = agy_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let tx_path = logs_dir.join("transcript_full.jsonl");
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let received_prompts: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let received_prompts_srv = Arc::clone(&received_prompts);
    let saw_cancel = Arc::new(AtomicBool::new(false));
    let saw_cancel_srv = Arc::clone(&saw_cancel);
    let sess_id_srv = sess_id.clone();

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut turn1_rpc_id: Option<Value> = None;

        async fn send_frame(wh: &mut ShimWriteHalf, frame: ShimFrame) {
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) =
                serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } }).to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
                "session/new" => {
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": sess_id_srv } }).to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
                "session/cancel" => {
                    saw_cancel_srv.store(true, Ordering::SeqCst);
                }
                "session/prompt" => {
                    let prompt_text = req
                        .pointer("/params/prompt")
                        .and_then(|v| v.as_array())
                        .map(|arr| {
                            arr.iter()
                                .filter_map(|b| b.get("text").and_then(|t| t.as_str()))
                                .collect::<Vec<_>>()
                                .join("\n")
                        })
                        .unwrap_or_default();
                    let turn_num = {
                        let mut guard = received_prompts_srv.lock().await;
                        guard.push(prompt_text.clone());
                        guard.len()
                    };
                    if turn_num == 1 {
                        turn1_rpc_id = Some(req["id"].clone());
                        // Start a background task & settle foreground planner, leaving RPC open.
                        let steps = [
                            json!({
                                "step_index": 0,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "",
                                "tool_calls": [{
                                    "id": "tp_bg_1",
                                    "name": "run_command",
                                    "args": { "CommandLine": "sleep 120" }
                                }]
                            }),
                            json!({
                                "step_index": 1,
                                "type": "GENERIC",
                                "status": "RUNNING",
                                "content": format!(
                                    "Tool is running as a background task with task id: {sess_id_srv}/task-1\nTask Description: sleep 120"
                                )
                            }),
                            json!({
                                "step_index": 2,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "Turn 1 settled while bg task runs."
                            }),
                        ]
                        .iter()
                        .map(Value::to_string)
                        .collect::<Vec<_>>()
                        .join("\n")
                            + "\n";
                        std::fs::write(&tx_path, steps).expect("write tx");
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": sess_id_srv,
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": "Turn 1 settled while bg task runs." }
                                        }
                                    }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                    } else if turn_num == 2 {
                        // Notification #1 (queued before bgwait) settles into bgwait too.
                        let step3 = format!(
                            "{}\n",
                            json!({
                                "step_index": 3,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "ACK_FIN_1"
                            })
                        );
                        let mut f = std::fs::OpenOptions::new()
                            .append(true)
                            .open(&tx_path)
                            .expect("open tx");
                        std::io::Write::write_all(&mut f, step3.as_bytes()).expect("append");
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": sess_id_srv,
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": "ACK_FIN_1" }
                                        }
                                    }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                        // Keep turn 2 RPC open too so actor transitions to foreground_bg_wait!
                    } else {
                        // Notification #2 (arrived while ALREADY in foreground_bg_wait).
                        // Also resolve the superseded Turn 1 RPC first to verify it never
                        // clobbers Turn 3!
                        if let Some(old_id) = turn1_rpc_id.take() {
                            send_frame(
                                &mut wh,
                                ShimFrame::StdoutLine {
                                    seq: Some(seq),
                                    line: json!({
                                        "jsonrpc": "2.0",
                                        "id": old_id,
                                        "result": { "stopReason": "end_turn" }
                                    })
                                    .to_string(),
                                },
                            )
                            .await;
                            seq += 1;
                        }
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": sess_id_srv,
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": "ACK_FIN_2" }
                                        }
                                    }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "id": req["id"],
                                    "result": { "stopReason": "end_turn" }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                    }
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(128);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        agy_data.to_string_lossy().into_owned(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_bug02".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    // Scenario 1: Turn 1 runs, and while foreground turn is active, `fin_1` arrives with Queue.
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "Launch bg task".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["msg_t1".into()],
            message_id: Some("msg_t1".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send t1");
    // Wait until Turn 1 has dispatched and streamed its initial chunk (still before bgwait grace).
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("t1 chunk")
            .expect("ev");
        if matches!(
            ev,
            DriverEvent::AssistantText { ref text, .. } if text.contains("Turn 1 settled")
        ) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fin_1".into(),
            prompt: "Subagent 1 finished".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["fin_1".into()],
            message_id: Some("fin_1".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send fin_1");

    // Expect: fin_1 is initially Queued, then as soon as Turn 1 reaches foreground_bg_wait
    // readiness, fin_1 is immediately Dispatched (no session/cancel), gets ACK_FIN_1, and
    // Turn 2 then enters `waiting:1 background task`.
    let mut fin1_queued = false;
    let mut fin1_dispatched = false;
    let mut fin1_reply = false;
    let mut entered_bgwait = false;
    while !(fin1_queued && fin1_dispatched && fin1_reply && entered_bgwait) {
        let ev = tokio::time::timeout(Duration::from_secs(8), evt_rx.recv())
            .await
            .expect("scenario 1 progress")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Queued,
                ..
            } if message_ids == vec!["fin_1".to_string()] => {
                fin1_queued = true;
            }
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Dispatched,
                ..
            } if message_ids == vec!["fin_1".to_string()] => {
                fin1_dispatched = true;
            }
            DriverEvent::AssistantText { text, .. } if text.contains("ACK_FIN_1") => {
                fin1_reply = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Waiting { waiting_on, .. })
                if fin1_reply && waiting_on.background_tasks == 1 =>
            {
                entered_bgwait = true;
            }
            _ => {}
        }
    }
    assert!(
        !saw_cancel.load(Ordering::SeqCst),
        "draining queued notification on bgwait entry must NOT send session/cancel"
    );

    // Scenario 2: Already in `foreground_bg_wait` (`waiting:1 background task`) -> new `fin_2`
    // arrives with Queue -> must dispatch IMMEDIATELY (never Queued!) and survive superseded
    // Turn 1 RPC resolution.
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fin_2".into(),
            prompt: "Subagent 2 finished".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["fin_2".into()],
            message_id: Some("fin_2".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send fin_2");

    let mut fin2_queued = false;
    let mut fin2_dispatched = false;
    let mut fin2_reply = false;
    let mut fin2_settled = false;
    while !(fin2_dispatched && fin2_reply && fin2_settled) {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("scenario 2 progress")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Queued,
                ..
            } if message_ids == vec!["fin_2".to_string()] => {
                fin2_queued = true;
            }
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Dispatched,
                ..
            } if message_ids == vec!["fin_2".to_string()] => {
                fin2_dispatched = true;
            }
            DriverEvent::AssistantText { text, .. } if text.contains("ACK_FIN_2") => {
                fin2_reply = true;
            }
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["fin_2".to_string()] => {
                fin2_settled = true;
            }
            _ => {}
        }
    }
    assert!(
        !fin2_queued,
        "notification arriving during foreground_bg_wait must dispatch directly instead of queueing"
    );
    assert!(
        !saw_cancel.load(Ordering::SeqCst),
        "concurrent dispatch during foreground_bg_wait must NOT send session/cancel"
    );
    assert_eq!(received_prompts.lock().await.len(), 3);

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&agy_data);
}

#[tokio::test]
async fn bug03_is_daemon_and_stale_non_timer_bg_tasks_converge_to_idle() {
    let dir =
        std::env::temp_dir().join(format!("orbit_agy_bug03_{}", uuid::Uuid::new_v4().simple()));
    let sess_id = "sess_bug03";
    let logs_dir = dir
        .join("brain")
        .join(sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let tx_path = logs_dir.join("transcript_full.jsonl");

    // 1. Transcript with `run_command(IsDaemon: true)` must NOT produce BgTaskDelta::Started
    //    or WakeupStep::BackgroundTaskStarted.
    let old_ts = (Utc::now() - chrono::Duration::hours(48)).to_rfc3339();
    let lines = [
        json!({
            "step_index": 0,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": old_ts,
            "content": "",
            "tool_calls": [{
                "id": "tc_daemon",
                "name": "run_command",
                "args": { "CommandLine": "pnpm run dev:chat-widget", "IsDaemon": true }
            }]
        }),
        json!({
            "step_index": 1,
            "type": "GENERIC",
            "status": "RUNNING",
            "created_at": old_ts,
            "content": format!(
                "Tool is running as a background task with task id: {sess_id}/task-daemon\nTask Description: dev server"
            )
        }),
        json!({
            "step_index": 2,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": old_ts,
            "content": "",
            "tool_calls": [{
                "id": "tc_old_bg",
                "name": "run_command",
                "args": { "CommandLine": "sleep 9999" }
            }]
        }),
        json!({
            "step_index": 3,
            "type": "GENERIC",
            "status": "RUNNING",
            "created_at": old_ts,
            "content": format!(
                "Tool is running as a background task with task id: {sess_id}/task-stale\nTask Description: sleep 9999\nLog file: /nonexistent/orbit-stale.log"
            )
        }),
    ]
    .iter()
    .map(Value::to_string)
    .collect::<Vec<_>>()
    .join("\n")
        + "\n";
    std::fs::write(&tx_path, lines).expect("write tx");

    let mut mon =
        AgyTranscriptMonitor::from_brain_dir_with_session(dir.join("brain").join(sess_id), sess_id);
    let deltas = mon.sync_silent_with_bg_tasks();
    assert!(
        !deltas.iter().any(|d| matches!(
            d,
            BgTaskDelta::Started { task_id, .. } if task_id == &format!("{sess_id}/task-daemon")
        )),
        "IsDaemon: true run_command must not enqueue a blocking background task"
    );
    let stale_delta = deltas.iter().find_map(|d| match d {
        BgTaskDelta::Started {
            task_id,
            expires_at,
            created_at,
            is_recurring,
            description,
            log_path,
            ..
        } if task_id == &format!("{sess_id}/task-stale") => Some((
            *expires_at,
            *created_at,
            *is_recurring,
            description.clone(),
            log_path.clone(),
        )),
        _ => None,
    });
    let (expires_at, created_at, is_recurring, desc, log_path) =
        stale_delta.expect("non-daemon background task should be recorded");
    assert!(expires_at.is_none());
    assert!(created_at.is_some());
    assert!(!is_recurring);
    assert!(
        is_stale_non_timer_bg_task(
            expires_at,
            created_at,
            is_recurring,
            desc.as_deref(),
            log_path.as_deref(),
            Utc::now(),
        ),
        "48h old non-timer task without fresh log activity must be classified as stale"
    );

    // 2. Fresh (<24h) non-timer task, recurring cron task, and task with freshly written log
    //    must NOT be marked stale.
    let recent_ts = Some(Utc::now() - chrono::Duration::hours(2));
    assert!(!is_stale_non_timer_bg_task(
        None,
        recent_ts,
        false,
        Some("cargo build"),
        None,
        Utc::now()
    ));
    assert!(!is_stale_non_timer_bg_task(
        None,
        created_at,
        true,
        Some("Recurring cron"),
        None,
        Utc::now()
    ));
    let fresh_log = dir.join("active-job.log");
    std::fs::write(&fresh_log, "still logging\n").expect("write active log");
    assert!(!is_stale_non_timer_bg_task(
        None,
        created_at,
        false,
        Some("training job"),
        fresh_log.to_str(),
        Utc::now()
    ));

    // 3. ACP `tool_call` with `IsDaemon: true` must not register in `bg_tracker`.
    let mut wakeup_tools = WakeupToolRegistry::with_data_dir(dir.clone());
    let mut replay_filter = PostWakeupAcpReplayFilter::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "t_daemon".into(),
        ..AgyStreamSegmentState::default()
    };
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(16);
    let daemon_acp = json!({
        "sessionUpdate": "tool_call",
        "toolCallId": "call_daemon_1",
        "kind": "execute",
        "status": "completed",
        "rawInput": { "CommandLine": "pnpm run dev", "IsDaemon": true },
        "rawOutput": format!("Tool is running as a background task with task id: {sess_id}/task-daemon-acp\n")
    });
    let _ = handle_acp_session_update(
        "ag_bug03",
        sess_id,
        &daemon_acp,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    assert!(
        bg_tracker.is_empty(),
        "IsDaemon: true ACP tool must not register a blocking background task"
    );
    match evt_rx.try_recv().expect("daemon tool event") {
        DriverEvent::ToolCall {
            status,
            background_task,
            ..
        } => {
            assert_eq!(status, ToolCallStatus::Completed);
            assert!(background_task.is_none());
        }
        other => panic!("unexpected event: {other:?}"),
    }

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn bug01_new_turn_cron_schedule_never_hijacks_prior_turn_oneshot_timer() {
    let dir = std::env::temp_dir().join(format!(
        "orbit_agy_bug01_cron_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let sess_id = "sess_bug01_cron";
    let logs_dir = dir
        .join("brain")
        .join(sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");

    let mut wakeup_tools = WakeupToolRegistry::with_data_dir(dir.clone());
    let mut replay_filter = PostWakeupAcpReplayFilter::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "wakeup_prev".into(),
        ..AgyStreamSegmentState::default()
    };
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(32);

    // Turn 1: live 600s one-shot timer `wake_tool_5356_0`.
    wakeup_tools.begin_turn();
    wakeup_tools.mark_wakeup_generation();
    let oneshot_detail = map_transcript_tool_detail(
        "schedule",
        Some(&json!({ "DurationSeconds": 600, "Prompt": "check" })),
    );
    let _ = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_5356_0",
        ToolCallStatus::Running,
        oneshot_detail,
    );
    let task_id = format!("{sess_id}/task-5357");
    let bg_info = BackgroundTaskInfo {
        task_id: Some(task_id.clone()),
        label: Some("One-shot timer (10m)".into()),
        log_path: None,
    };
    wakeup_tools.mark_background_task("wake_tool_5356_0", bg_info.clone());
    bg_tracker.record_started_with_expiry(
        task_id,
        Some("wake_tool_5356_0".into()),
        None,
        Some(bg_info),
        Some(Utc::now() + chrono::Duration::seconds(600)),
    );

    // Turn 2: brand-new Cron schedule (`CronExpression: "0 9 * * *"`) with disjoint args.
    wakeup_tools.begin_turn();
    replay_filter.begin_foreground_turn();
    replay_filter.deactivate();
    seg_state.turn_tag = "turn_cron".into();

    let cron_update = json!({
        "sessionUpdate": "tool_call",
        "toolCallId": "call_cron_new",
        "title": "Run schedule",
        "kind": "other",
        "status": "completed",
        "rawInput": { "CronExpression": "0 9 * * *", "Prompt": "daily summary" },
        "rawOutput": { "scheduled": true }
    });
    let _ = handle_acp_session_update(
        "ag_bug01_cron",
        sess_id,
        &cron_update,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;

    let ev = evt_rx
        .try_recv()
        .expect("new-turn cron schedule must emit an independent tool event");
    match ev {
        DriverEvent::ToolCall {
            call_id, status, ..
        } => {
            assert_eq!(
                call_id, "call_cron_new",
                "new-turn cron timer must NOT hijack prior-turn one-shot wake_tool_5356_0"
            );
            assert_eq!(status, ToolCallStatus::Completed);
        }
        other => panic!("expected independent ToolCall for call_cron_new, got {other:?}"),
    }
    assert_eq!(
        wakeup_tools.lookup_canonical_id("call_cron_new"),
        Some("call_cron_new")
    );
    assert!(
        !wakeup_tools.has_open_non_bg_tools(&bg_tracker.active_call_ids()),
        "must not leave open non-bg tool"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn bug02_concurrent_notification_session_busy_after_superseded_end_turn_requeues_and_redelivers()
 {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, AtomicU64};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_bug02_busy_{short_id}.sock"));
    let agy_data = std::env::temp_dir().join(format!("o_agy_bug02_busy_data_{short_id}"));
    let sess_id = format!("sess-bug02-busy-{short_id}");
    let logs_dir = agy_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let tx_path = logs_dir.join("transcript_full.jsonl");
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let received_prompts: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let received_prompts_srv = Arc::clone(&received_prompts);
    let saw_cancel = Arc::new(AtomicBool::new(false));
    let saw_cancel_srv = Arc::clone(&saw_cancel);
    let sess_id_srv = sess_id.clone();

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut turn1_rpc_id: Option<Value> = None;

        async fn send_frame(wh: &mut ShimWriteHalf, frame: ShimFrame) {
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) =
                serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } }).to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
                "session/new" => {
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": sess_id_srv } }).to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
                "session/cancel" => {
                    saw_cancel_srv.store(true, Ordering::SeqCst);
                }
                "session/prompt" => {
                    let prompt_text = req
                        .pointer("/params/prompt")
                        .and_then(|v| v.as_array())
                        .map(|arr| {
                            arr.iter()
                                .filter_map(|b| b.get("text").and_then(|t| t.as_str()))
                                .collect::<Vec<_>>()
                                .join("\n")
                        })
                        .unwrap_or_default();
                    let turn_num = {
                        let mut guard = received_prompts_srv.lock().await;
                        guard.push(prompt_text);
                        guard.len()
                    };
                    if turn_num == 1 {
                        turn1_rpc_id = Some(req["id"].clone());
                        let steps = [
                            json!({
                                "step_index": 0,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "",
                                "tool_calls": [{
                                    "id": "tp_busy_bg",
                                    "name": "run_command",
                                    "args": { "CommandLine": "sleep 120" }
                                }]
                            }),
                            json!({
                                "step_index": 1,
                                "type": "GENERIC",
                                "status": "RUNNING",
                                "content": format!(
                                    "Tool is running as a background task with task id: {sess_id_srv}/task-busy-1\nTask Description: sleep 120"
                                )
                            }),
                            json!({
                                "step_index": 2,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "Turn 1 settled."
                            }),
                        ]
                        .iter()
                        .map(Value::to_string)
                        .collect::<Vec<_>>()
                        .join("\n")
                            + "\n";
                        std::fs::write(&tx_path, steps).expect("write tx");
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": sess_id_srv,
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": "Turn 1 settled." }
                                        }
                                    }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                    } else if turn_num == 2 {
                        // Counterexample order:
                        // 1) Old superseded Turn 1 RPC returns `end_turn` FIRST (emptying
                        //    `superseded_prompt_rpcs`).
                        // 2) Concurrent `fin_1` RPC THEN returns JSON-RPC error `session busy`.
                        if let Some(old_id) = turn1_rpc_id.take() {
                            send_frame(
                                &mut wh,
                                ShimFrame::StdoutLine {
                                    seq: Some(seq),
                                    line: json!({
                                        "jsonrpc": "2.0",
                                        "id": old_id,
                                        "result": { "stopReason": "end_turn" }
                                    })
                                    .to_string(),
                                },
                            )
                            .await;
                            seq += 1;
                        }
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "id": req["id"],
                                    "error": { "code": -32000, "message": "session busy" }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                    } else {
                        // Redelivered `fin_1` succeeds cleanly!
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": sess_id_srv,
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": "FIN_1_REDELIVERED_OK" }
                                        }
                                    }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "id": req["id"],
                                    "result": { "stopReason": "end_turn" }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                    }
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(128);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        agy_data.to_string_lossy().into_owned(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_bug02_busy".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    // Turn 1 enters `foreground_bg_wait`.
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "Start bg task".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["msg_t1".into()],
            message_id: Some("msg_t1".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send t1");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(6), evt_rx.recv())
            .await
            .expect("enter bgwait")
            .expect("ev");
        if matches!(
            ev,
            DriverEvent::StatusChanged(AgentStatus::Waiting { ref waiting_on, .. })
                if waiting_on.background_tasks == 1
        ) {
            break;
        }
    }

    // Dispatch `fin_1` during `foreground_bg_wait` -> server finishes Turn 1 FIRST then
    // rejects `fin_1` with `session busy` -> driver must requeue & redeliver WITHOUT emitting
    // a premature `Settled`!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fin_1".into(),
            prompt: "Subagent finished".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["fin_1".into()],
            message_id: Some("fin_1".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send fin_1");

    let mut fin1_statuses: Vec<AgentMessageDeliveryStatus> = Vec::new();
    let mut saw_redelivered_reply = false;
    while !(saw_redelivered_reply
        && fin1_statuses.last() == Some(&AgentMessageDeliveryStatus::Settled))
    {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("wait fin_1 redelivery")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status,
                ..
            } if message_ids == vec!["fin_1".to_string()] => {
                if status == AgentMessageDeliveryStatus::Settled && !saw_redelivered_reply {
                    panic!(
                        "fin_1 must NEVER be marked Settled before redelivered reply arrives! statuses={fin1_statuses:?}"
                    );
                }
                fin1_statuses.push(status);
            }
            DriverEvent::AssistantText { text, .. } if text.contains("FIN_1_REDELIVERED_OK") => {
                saw_redelivered_reply = true;
            }
            _ => {}
        }
    }
    assert_eq!(
        fin1_statuses,
        vec![
            AgentMessageDeliveryStatus::Dispatched,
            AgentMessageDeliveryStatus::Queued,
            AgentMessageDeliveryStatus::Dispatched,
            AgentMessageDeliveryStatus::Settled,
        ],
        "busy-rejected concurrent notification must transition Dispatched -> Queued -> Dispatched -> Settled"
    );
    assert!(
        !saw_cancel.load(Ordering::SeqCst),
        "must NOT send session/cancel during busy requeue/redelivery"
    );
    assert_eq!(received_prompts.lock().await.len(), 3);

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&agy_data);
}

#[tokio::test]
async fn bug03a_split_acp_frames_preserve_is_daemon_and_never_enter_bg_tracker() {
    let dir = std::env::temp_dir().join(format!(
        "orbit_agy_bug03a_split_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let sess_id = "sess_bug03a_split";
    std::fs::create_dir_all(&dir).expect("mkdir");

    let mut wakeup_tools = WakeupToolRegistry::with_data_dir(dir.clone());
    let mut replay_filter = PostWakeupAcpReplayFilter::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "t_split".into(),
        ..AgyStreamSegmentState::default()
    };
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(16);

    // Frame 1: `in_progress` carries `IsDaemon: true` in `rawInput` (no `rawOutput` yet).
    let frame1 = json!({
        "sessionUpdate": "tool_call",
        "toolCallId": "call_dev_split",
        "kind": "execute",
        "status": "in_progress",
        "rawInput": { "CommandLine": "pnpm run dev", "IsDaemon": true }
    });
    let _ = handle_acp_session_update(
        "ag_split",
        sess_id,
        &frame1,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    let _ = evt_rx.try_recv().expect("frame1 tool event");

    // Frame 2: `completed` omits `rawInput` (`IsDaemon` not repeated) and carries only `rawOutput`.
    let frame2 = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": "call_dev_split",
        "kind": "execute",
        "status": "completed",
        "rawOutput": format!("Tool is running as a background task with task id: {sess_id}/task-dev-split\n")
    });
    let _ = handle_acp_session_update(
        "ag_split",
        sess_id,
        &frame2,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;

    assert!(
        bg_tracker.is_empty() && !bg_tracker.has_blocking_tasks(),
        "split ACP completion frame for IsDaemon: true tool must NOT enter bg_tracker"
    );
    match evt_rx.try_recv().expect("frame2 tool event") {
        DriverEvent::ToolCall {
            call_id,
            status,
            background_task,
            ..
        } => {
            assert_eq!(call_id, "call_dev_split");
            assert_eq!(status, ToolCallStatus::Completed);
            assert!(background_task.is_none());
        }
        other => panic!("unexpected frame2 event: {other:?}"),
    }
    assert!(
        !wakeup_tools.has_open_non_bg_tools(&bg_tracker.active_call_ids()),
        "completed daemon tool must not remain open"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn bug03b_reattach_stale_non_daemon_long_build_does_not_forge_completed_and_converges_idle() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_bug03b_{short_id}.sock"));
    let agy_data = std::env::temp_dir().join(format!("o_agy_bug03b_data_{short_id}"));
    let sess_id = format!("sess-bug03b-{short_id}");
    let logs_dir = agy_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let tx_path = logs_dir.join("transcript_full.jsonl");
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let old_ts = (Utc::now() - chrono::Duration::hours(48)).to_rfc3339();
    let initial_steps = [
        json!({
            "step_index": 0,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": old_ts,
            "content": "",
            "tool_calls": [{
                "id": "tc_long_build",
                "name": "run_command",
                "args": { "CommandLine": "cargo build --release" }
            }]
        }),
        json!({
            "step_index": 1,
            "type": "GENERIC",
            "status": "RUNNING",
            "created_at": old_ts,
            "content": format!(
                "Tool is running as a background task with task id: {sess_id}/task-longbuild\nTask Description: cargo build --release\nLog file: /nonexistent/orbit-longbuild.log"
            )
        }),
    ]
    .iter()
    .map(Value::to_string)
    .collect::<Vec<_>>()
    .join("\n")
        + "\n";
    std::fs::write(&tx_path, initial_steps).expect("write tx");

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        async fn send_frame(wh: &mut ShimWriteHalf, frame: ShimFrame) {
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }
        while let Ok(Some(raw_line)) = lines.next_line().await {
            if let Ok(ShimFrame::Attach { .. }) = serde_json::from_str::<ShimFrame>(&raw_line) {
                send_frame(
                    &mut wh,
                    ShimFrame::AttachAck {
                        latest_seq: 0,
                        earliest_buffered_seq: 0,
                        dispatched_prompts: vec![],
                        dispatched_control_ids: vec![],
                        prompt_tracking: true,
                        tracking_truncated: false,
                        evicted_through_seq: None,
                        write_stdin_ack_supported: false,
                        write_idempotency_supported: false,
                        shim_instance_id: Some("inst_bug03b".into()),
                        exit_ledger_path: None,
                        control_tracking: false,
                    },
                )
                .await;
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        agy_data.to_string_lossy().into_owned(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_bug03b".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: Some(sess_id.clone()),
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: true,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![crate::driver::PersistedBackgroundTask {
            call_id: "call_longbuild".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo build --release".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            info: Some(BackgroundTaskInfo {
                task_id: Some(format!("{sess_id}/task-longbuild")),
                label: Some("cargo build --release".into()),
                log_path: Some("/nonexistent/orbit-longbuild.log".into()),
            }),
        }],
        persisted_bg_wait: true,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, true, cmd_rx, evt_tx));

    // 1. Reattach must emit Idle (NOT waiting:*) and must NOT forge ReconcileBackgroundTasks(Completed)!
    let mut saw_idle = false;
    while !saw_idle {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("reattach status")
            .expect("ev");
        match ev {
            DriverEvent::ReconcileBackgroundTasks(items) => {
                panic!(
                    "must NOT forge Completed/ReconcileBackgroundTasks for >24h silent non-daemon build: {items:?}"
                );
            }
            DriverEvent::ToolCall {
                call_id,
                status: ToolCallStatus::Completed,
                ..
            } if call_id == "call_longbuild" => {
                panic!("must NOT forge Completed ToolCall for >24h silent non-daemon build");
            }
            DriverEvent::StatusChanged(AgentStatus::Waiting { waiting_on, .. }) => {
                panic!(
                    "stale >24h non-daemon build must NOT trap session in Waiting({waiting_on:?})"
                );
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => {
                saw_idle = true;
            }
            _ => {}
        }
    }

    // 2. When the silent long build ACTUALLY finishes later in transcript_full.jsonl,
    //    the real completion still settles `call_longbuild` cleanly!
    let done_step = format!(
        "{}\n",
        json!({
            "step_index": 2,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": format!("<SYSTEM_MESSAGE>Task id \"{sess_id}/task-longbuild\" finished with result: exit 0</SYSTEM_MESSAGE>")
        })
    );
    {
        let mut f = std::fs::OpenOptions::new()
            .append(true)
            .open(&tx_path)
            .expect("open tx");
        std::io::Write::write_all(&mut f, done_step.as_bytes()).expect("append done");
    }
    let mut saw_real_completion = false;
    while !saw_real_completion {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("real completion")
            .expect("ev");
        if let DriverEvent::ToolCall {
            call_id,
            status: ToolCallStatus::Completed,
            ..
        } = ev
            && call_id == "call_longbuild"
        {
            saw_real_completion = true;
        }
    }
    assert!(saw_real_completion);

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&agy_data);
}

#[tokio::test]
async fn bug01_same_turn_gen_cron_schedule_never_hijacks_live_oneshot_timer() {
    let dir = std::env::temp_dir().join(format!(
        "orbit_agy_bug01_samegen_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let sess_id = "sess_bug01_samegen";
    std::fs::create_dir_all(&dir).expect("mkdir");

    let mut wakeup_tools = WakeupToolRegistry::with_data_dir(dir.clone());
    let mut replay_filter = PostWakeupAcpReplayFilter::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "t_samegen".into(),
        ..AgyStreamSegmentState::default()
    };
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(32);

    // Live 600s OneShot `wake_tool_5356_0` in current `turn_gen` (do NOT call `begin_turn()`
    // to simulate concurrent dispatch during `foreground_bg_wait` preserving `current_turn_gen`).
    wakeup_tools.begin_turn();
    let oneshot_detail = map_transcript_tool_detail(
        "schedule",
        Some(&json!({ "DurationSeconds": 600, "Prompt": "check" })),
    );
    let _ = wakeup_tools.resolve_wakeup_tool(
        "wake_tool_5356_0",
        ToolCallStatus::Running,
        oneshot_detail,
    );
    let task_id = format!("{sess_id}/task-5357");
    let bg_info = BackgroundTaskInfo {
        task_id: Some(task_id.clone()),
        label: Some("One-shot timer (10m)".into()),
        log_path: None,
    };
    wakeup_tools.mark_background_task("wake_tool_5356_0", bg_info.clone());
    bg_tracker.record_started_with_expiry(
        task_id,
        Some("wake_tool_5356_0".into()),
        None,
        Some(bg_info),
        Some(Utc::now() + chrono::Duration::seconds(600)),
    );

    // Same `turn_gen`: new Cron schedule (`CronExpression: "0 9 * * *"`) arrives via ACP.
    let cron_update = json!({
        "sessionUpdate": "tool_call",
        "toolCallId": "call_same_gen_cron",
        "title": "Run schedule",
        "kind": "other",
        "status": "completed",
        "rawInput": { "CronExpression": "0 9 * * *", "Prompt": "morning brief" },
        "rawOutput": { "scheduled": true }
    });
    let _ = handle_acp_session_update(
        "ag_samegen",
        sess_id,
        &cron_update,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;

    let ev = evt_rx
        .try_recv()
        .expect("same-turn_gen cron schedule must emit an independent tool event");
    match ev {
        DriverEvent::ToolCall {
            call_id, status, ..
        } => {
            assert_eq!(
                call_id, "call_same_gen_cron",
                "same-turn_gen cron timer must NOT hijack live one-shot wake_tool_5356_0"
            );
            assert_eq!(status, ToolCallStatus::Completed);
        }
        other => panic!("expected independent ToolCall for call_same_gen_cron, got {other:?}"),
    }
    assert_eq!(
        wakeup_tools.lookup_canonical_id("call_same_gen_cron"),
        Some("call_same_gen_cron")
    );
    assert!(
        !wakeup_tools.has_open_non_bg_tools(&bg_tracker.active_call_ids()),
        "must not leave open non-bg tool"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn bug02_reverse_order_busy_then_old_end_turn_uses_distinct_shim_idempotency_keys() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, AtomicU64};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_bug02_rev_{short_id}.sock"));
    let agy_data = std::env::temp_dir().join(format!("o_agy_bug02_rev_data_{short_id}"));
    let sess_id = format!("sess-bug02-rev-{short_id}");
    let logs_dir = agy_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let tx_path = logs_dir.join("transcript_full.jsonl");
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let fin1_shim_keys: Arc<tokio::sync::Mutex<Vec<Option<String>>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let fin1_shim_keys_srv = Arc::clone(&fin1_shim_keys);
    let saw_cancel = Arc::new(AtomicBool::new(false));
    let saw_cancel_srv = Arc::clone(&saw_cancel);
    let sess_id_srv = sess_id.clone();

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut turn1_rpc_id: Option<Value> = None;
        let mut prompt_count: usize = 0;

        async fn send_frame(wh: &mut ShimWriteHalf, frame: ShimFrame) {
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin {
                line,
                idempotency_key,
                ..
            }) = serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } }).to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
                "session/new" => {
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": sess_id_srv } }).to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
                "session/cancel" => {
                    saw_cancel_srv.store(true, Ordering::SeqCst);
                }
                "session/prompt" => {
                    prompt_count += 1;
                    if prompt_count == 1 {
                        turn1_rpc_id = Some(req["id"].clone());
                        let steps = [
                            json!({
                                "step_index": 0,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "",
                                "tool_calls": [{
                                    "id": "tp_rev_bg",
                                    "name": "run_command",
                                    "args": { "CommandLine": "sleep 120" }
                                }]
                            }),
                            json!({
                                "step_index": 1,
                                "type": "GENERIC",
                                "status": "RUNNING",
                                "content": format!(
                                    "Tool is running as a background task with task id: {sess_id_srv}/task-rev-1\nTask Description: sleep 120"
                                )
                            }),
                            json!({
                                "step_index": 2,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "Turn 1 settled."
                            }),
                        ]
                        .iter()
                        .map(Value::to_string)
                        .collect::<Vec<_>>()
                        .join("\n")
                            + "\n";
                        std::fs::write(&tx_path, steps).expect("write tx");
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": sess_id_srv,
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": "Turn 1 settled." }
                                        }
                                    }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                    } else if prompt_count == 2 {
                        fin1_shim_keys_srv.lock().await.push(idempotency_key);
                        // Reverse order: concurrent `fin_1` gets `session busy` FIRST,
                        // THEN old Turn 1 RPC returns `end_turn` -> triggers queued redelivery.
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "id": req["id"],
                                    "error": { "code": -32000, "message": "session busy" }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                        if let Some(old_id) = turn1_rpc_id.take() {
                            send_frame(
                                &mut wh,
                                ShimFrame::StdoutLine {
                                    seq: Some(seq),
                                    line: json!({
                                        "jsonrpc": "2.0",
                                        "id": old_id,
                                        "result": { "stopReason": "end_turn" }
                                    })
                                    .to_string(),
                                },
                            )
                            .await;
                            seq += 1;
                        }
                    } else {
                        fin1_shim_keys_srv.lock().await.push(idempotency_key);
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": sess_id_srv,
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": "FIN_1_REVERSE_OK" }
                                        }
                                    }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "id": req["id"],
                                    "result": { "stopReason": "end_turn" }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                    }
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(128);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        agy_data.to_string_lossy().into_owned(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_bug02_rev".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "Start bg task".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["msg_t1".into()],
            message_id: Some("msg_t1".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send t1");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(6), evt_rx.recv())
            .await
            .expect("enter bgwait")
            .expect("ev");
        if matches!(
            ev,
            DriverEvent::StatusChanged(AgentStatus::Waiting { ref waiting_on, .. })
                if waiting_on.background_tasks == 1
        ) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fin_1".into(),
            prompt: "Subagent finished".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["fin_1".into()],
            message_id: Some("fin_1".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send fin_1");

    let mut saw_reply = false;
    let mut saw_settled = false;
    while !(saw_reply && saw_settled) {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("reverse busy redelivery")
            .expect("ev");
        match ev {
            DriverEvent::AssistantText { text, .. } if text.contains("FIN_1_REVERSE_OK") => {
                saw_reply = true;
            }
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["fin_1".to_string()] => {
                assert!(
                    saw_reply,
                    "fin_1 must not emit Settled before redelivered reply"
                );
                saw_settled = true;
            }
            _ => {}
        }
    }
    let keys = fin1_shim_keys.lock().await.clone();
    assert_eq!(
        keys,
        vec![
            Some("fin_1".to_string()),
            Some("fin_1::retry_1".to_string())
        ],
        "queued redelivery after session busy MUST use a distinct shim idempotency key"
    );
    assert!(!saw_cancel.load(Ordering::SeqCst));

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&agy_data);
}

#[tokio::test]
async fn bug02_repeated_session_busy_exhaustion_never_emits_false_settled() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_bug02_2busy_{short_id}.sock"));
    let agy_data = std::env::temp_dir().join(format!("o_agy_bug02_2busy_data_{short_id}"));
    let sess_id = format!("sess-bug02-2busy-{short_id}");
    let logs_dir = agy_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let tx_path = logs_dir.join("transcript_full.jsonl");
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let busy_keys: Arc<tokio::sync::Mutex<Vec<Option<String>>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let busy_keys_srv = Arc::clone(&busy_keys);
    let sess_id_srv = sess_id.clone();

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut turn1_rpc_id: Option<Value> = None;
        let mut prompt_count: usize = 0;

        async fn send_frame(wh: &mut ShimWriteHalf, frame: ShimFrame) {
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }

        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin {
                line,
                idempotency_key,
                ..
            }) = serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "protocolVersion": 1 } }).to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
                "session/new" => {
                    send_frame(
                        &mut wh,
                        ShimFrame::StdoutLine {
                            seq: Some(seq),
                            line: json!({ "jsonrpc": "2.0", "id": req["id"], "result": { "sessionId": sess_id_srv } }).to_string(),
                        },
                    )
                    .await;
                    seq += 1;
                }
                "session/prompt" => {
                    prompt_count += 1;
                    if prompt_count == 1 {
                        turn1_rpc_id = Some(req["id"].clone());
                        let steps = [
                            json!({
                                "step_index": 0,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "",
                                "tool_calls": [{
                                    "id": "tp_2busy_bg",
                                    "name": "run_command",
                                    "args": { "CommandLine": "sleep 120" }
                                }]
                            }),
                            json!({
                                "step_index": 1,
                                "type": "GENERIC",
                                "status": "RUNNING",
                                "content": format!(
                                    "Tool is running as a background task with task id: {sess_id_srv}/task-2busy-1\nTask Description: sleep 120"
                                )
                            }),
                            json!({
                                "step_index": 2,
                                "type": "PLANNER_RESPONSE",
                                "status": "DONE",
                                "content": "Turn 1 settled."
                            }),
                        ]
                        .iter()
                        .map(Value::to_string)
                        .collect::<Vec<_>>()
                        .join("\n")
                            + "\n";
                        std::fs::write(&tx_path, steps).expect("write tx");
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": sess_id_srv,
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": "Turn 1 settled." }
                                        }
                                    }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                    } else {
                        busy_keys_srv.lock().await.push(idempotency_key);
                        if let Some(old_id) = turn1_rpc_id.take() {
                            send_frame(
                                &mut wh,
                                ShimFrame::StdoutLine {
                                    seq: Some(seq),
                                    line: json!({
                                        "jsonrpc": "2.0",
                                        "id": old_id,
                                        "result": { "stopReason": "end_turn" }
                                    })
                                    .to_string(),
                                },
                            )
                            .await;
                            seq += 1;
                        }
                        // Reject EVERY dispatch with `session busy`!
                        send_frame(
                            &mut wh,
                            ShimFrame::StdoutLine {
                                seq: Some(seq),
                                line: json!({
                                    "jsonrpc": "2.0",
                                    "id": req["id"],
                                    "error": { "code": -32000, "message": "session busy" }
                                })
                                .to_string(),
                            },
                        )
                        .await;
                        seq += 1;
                    }
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(128);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        agy_data.to_string_lossy().into_owned(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_bug02_2busy".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "Start bg task".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["msg_t1".into()],
            message_id: Some("msg_t1".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send t1");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(6), evt_rx.recv())
            .await
            .expect("enter bgwait")
            .expect("ev");
        if matches!(
            ev,
            DriverEvent::StatusChanged(AgentStatus::Waiting { ref waiting_on, .. })
                if waiting_on.background_tasks == 1
        ) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fin_busy".into(),
            prompt: "Subagent finished".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["fin_busy".into()],
            message_id: Some("fin_busy".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send fin_busy");

    let mut saw_error = false;
    let mut saw_false_settled = false;
    while !saw_error {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("wait busy exhaustion")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["fin_busy".to_string()] => {
                saw_false_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Error {
                recoverable: true, ..
            }) => {
                saw_error = true;
            }
            _ => {}
        }
    }
    assert!(
        !saw_false_settled,
        "repeated `session busy` rejections must NEVER emit a false Settled"
    );
    let keys = busy_keys.lock().await.clone();
    assert_eq!(
        keys,
        vec![
            Some("fin_busy".to_string()),
            Some("fin_busy::retry_1".to_string()),
            Some("fin_busy::retry_2".to_string()),
        ],
        "bounded retries must use distinct shim idempotency keys and stop after MAX_CONCURRENT_BUSY_RETRIES"
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&agy_data);
}

#[tokio::test]
async fn bug03b_reattach_missing_transcript_start_record_never_forges_completed_and_converges_idle()
{
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_bug03b_miss_{short_id}.sock"));
    let agy_data = std::env::temp_dir().join(format!("o_agy_bug03b_miss_data_{short_id}"));
    let sess_id = format!("sess-bug03b-miss-{short_id}");
    let logs_dir = agy_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let tx_path = logs_dir.join("transcript_full.jsonl");
    // Empty transcript: missing the historical startup record for `task-missing`!
    std::fs::write(&tx_path, "").expect("write empty tx");
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        async fn send_frame(wh: &mut ShimWriteHalf, frame: ShimFrame) {
            let mut enc = serde_json::to_string(&frame).expect("enc");
            enc.push('\n');
            let _ = wh.write_all(enc.as_bytes()).await;
        }
        while let Ok(Some(raw_line)) = lines.next_line().await {
            if let Ok(ShimFrame::Attach { .. }) = serde_json::from_str::<ShimFrame>(&raw_line) {
                send_frame(
                    &mut wh,
                    ShimFrame::AttachAck {
                        latest_seq: 0,
                        earliest_buffered_seq: 0,
                        dispatched_prompts: vec![],
                        dispatched_control_ids: vec![],
                        prompt_tracking: true,
                        tracking_truncated: false,
                        evicted_through_seq: None,
                        write_stdin_ack_supported: false,
                        write_idempotency_supported: false,
                        shim_instance_id: Some("inst_bug03b_miss".into()),
                        exit_ledger_path: None,
                        control_tracking: false,
                    },
                )
                .await;
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        agy_data.to_string_lossy().into_owned(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_bug03b_miss".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: Some(sess_id.clone()),
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: true,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![crate::driver::PersistedBackgroundTask {
            call_id: "call_missing_start".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test --workspace".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            info: Some(BackgroundTaskInfo {
                task_id: Some(format!("{sess_id}/task-missing")),
                label: Some("cargo test --workspace".into()),
                log_path: None,
            }),
        }],
        persisted_bg_wait: true,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, true, cmd_rx, evt_tx));

    // 1. Reattach with missing transcript start record must converge to Idle and NEVER forge
    //    ReconcileBackgroundTasks(Completed).
    let mut saw_idle = false;
    while !saw_idle {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("reattach idle")
            .expect("ev");
        match ev {
            DriverEvent::ReconcileBackgroundTasks(items) => {
                panic!("missing transcript start record must NOT forge Completed: {items:?}");
            }
            DriverEvent::ToolCall {
                call_id,
                status: ToolCallStatus::Completed,
                ..
            } if call_id == "call_missing_start" => {
                panic!("missing transcript start record must NOT forge Completed ToolCall");
            }
            DriverEvent::StatusChanged(AgentStatus::Waiting { waiting_on, .. }) => {
                panic!(
                    "missing transcript start record must NOT block session in Waiting({waiting_on:?})"
                );
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => {
                saw_idle = true;
            }
            _ => {}
        }
    }

    // 2. When a real provider completion arrives later, `call_missing_start` settles cleanly!
    let done_step = format!(
        "{}\n",
        json!({
            "step_index": 1,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": format!("<SYSTEM_MESSAGE>Task id \"{sess_id}/task-missing\" finished with result: exit 0</SYSTEM_MESSAGE>")
        })
    );
    {
        let mut f = std::fs::OpenOptions::new()
            .append(true)
            .open(&tx_path)
            .expect("open tx");
        std::io::Write::write_all(&mut f, done_step.as_bytes()).expect("append done");
    }
    let mut saw_real_completion = false;
    while !saw_real_completion {
        let ev = tokio::time::timeout(Duration::from_secs(5), evt_rx.recv())
            .await
            .expect("real completion for missing-start task")
            .expect("ev");
        if let DriverEvent::ToolCall {
            call_id,
            status: ToolCallStatus::Completed,
            ..
        } = ev
            && call_id == "call_missing_start"
        {
            saw_real_completion = true;
        }
    }
    assert!(saw_real_completion);

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&agy_data);
}

#[tokio::test]
async fn bug02_queued_retry_write_ack_timeout_recovers_without_dropping_queue() {
    use orbit_shim::{ShimListener, ShimWriteStatus, ShimWriteStatusEntry};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_bug02_ackto_{short_id}.sock"));
    let agy_data = std::env::temp_dir().join(format!("o_agy_bug02_ackto_data_{short_id}"));
    let sess_id = format!("sess-bug02-ackto-{short_id}");
    let logs_dir = agy_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let tx_path = logs_dir.join("transcript_full.jsonl");
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");

    let observed_keys: Arc<tokio::sync::Mutex<Vec<Option<String>>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let observed_keys_srv = Arc::clone(&observed_keys);
    let release_busy = Arc::new(tokio::sync::Notify::new());
    let release_busy_srv = Arc::clone(&release_busy);
    let sess_id_srv = sess_id.clone();

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let (out_tx, mut out_rx) = mpsc::channel::<ShimFrame>(64);
        let writer = tokio::spawn(async move {
            while let Some(frame) = out_rx.recv().await {
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                if wh.write_all(enc.as_bytes()).await.is_err() {
                    break;
                }
                let _ = wh.flush().await;
            }
        });

        let seq = Arc::new(AtomicU64::new(1));
        let retry_delivered_after_seq = Arc::new(AtomicU64::new(0));
        let mut turn1_rpc_id: Option<Value> = None;
        let mut prompt_count: usize = 0;

        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw_line) else {
                continue;
            };
            match frame {
                ShimFrame::Attach { .. } => {
                    let _ = out_tx
                        .send(ShimFrame::AttachAck {
                            latest_seq: 0,
                            earliest_buffered_seq: 0,
                            dispatched_prompts: vec![],
                            prompt_tracking: true,
                            tracking_truncated: false,
                            evicted_through_seq: None,
                            write_stdin_ack_supported: true,
                            write_idempotency_supported: true,
                            shim_instance_id: Some("mock_ackto".into()),
                            exit_ledger_path: None,
                            dispatched_control_ids: vec![],
                            control_tracking: false,
                        })
                        .await;
                }
                ShimFrame::QueryWriteStatus {
                    idempotency_keys,
                    query_id,
                } => {
                    let delivered_seq = retry_delivered_after_seq.load(Ordering::SeqCst);
                    let entries = idempotency_keys
                        .into_iter()
                        .map(|k| ShimWriteStatusEntry {
                            status: if k == "fin_1::retry_1" && delivered_seq > 0 {
                                ShimWriteStatus::Delivered {
                                    meta: None,
                                    dispatched_after_seq: Some(delivered_seq),
                                    dispatched_completed_after_seq: Some(delivered_seq),
                                }
                            } else {
                                ShimWriteStatus::InFlight {
                                    meta: None,
                                    terminator_started: false,
                                }
                            },
                            idempotency_key: k,
                        })
                        .collect();
                    let _ = out_tx
                        .send(ShimFrame::QueryWriteStatusAck {
                            entries,
                            supported: true,
                            query_id,
                            shim_instance_id: Some("mock_ackto".into()),
                        })
                        .await;
                }
                ShimFrame::WriteStdin {
                    line,
                    idempotency_key,
                    write_ack_id,
                    ..
                } => {
                    let Ok(req) = serde_json::from_str::<Value>(&line) else {
                        continue;
                    };
                    let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                    match method {
                        "initialize" => {
                            if let Some(ack_id) = write_ack_id {
                                let _ = out_tx
                                    .send(ShimFrame::WriteStdinAck {
                                        write_ack_id: ack_id,
                                        ok: true,
                                        error: None,
                                        already_delivered: false,
                                        confirmed_failed: false,
                                    })
                                    .await;
                            }
                            let s = seq.fetch_add(1, Ordering::SeqCst);
                            let _ = out_tx
                                .send(ShimFrame::StdoutLine {
                                    seq: Some(s),
                                    line: json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "protocolVersion": 1 }
                                    })
                                    .to_string(),
                                })
                                .await;
                        }
                        "session/new" => {
                            if let Some(ack_id) = write_ack_id {
                                let _ = out_tx
                                    .send(ShimFrame::WriteStdinAck {
                                        write_ack_id: ack_id,
                                        ok: true,
                                        error: None,
                                        already_delivered: false,
                                        confirmed_failed: false,
                                    })
                                    .await;
                            }
                            let s = seq.fetch_add(1, Ordering::SeqCst);
                            let _ = out_tx
                                .send(ShimFrame::StdoutLine {
                                    seq: Some(s),
                                    line: json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "sessionId": sess_id_srv }
                                    })
                                    .to_string(),
                                })
                                .await;
                        }
                        "session/prompt" => {
                            prompt_count += 1;
                            if prompt_count == 1 {
                                if let Some(ack_id) = write_ack_id {
                                    let _ = out_tx
                                        .send(ShimFrame::WriteStdinAck {
                                            write_ack_id: ack_id,
                                            ok: true,
                                            error: None,
                                            already_delivered: false,
                                            confirmed_failed: false,
                                        })
                                        .await;
                                }
                                turn1_rpc_id = Some(req["id"].clone());
                                let steps = [
                                    json!({
                                        "step_index": 0,
                                        "type": "PLANNER_RESPONSE",
                                        "status": "DONE",
                                        "content": "",
                                        "tool_calls": [{
                                            "id": "tp_ackto_bg",
                                            "name": "run_command",
                                            "args": { "CommandLine": "sleep 120" }
                                        }]
                                    }),
                                    json!({
                                        "step_index": 1,
                                        "type": "GENERIC",
                                        "status": "RUNNING",
                                        "content": format!(
                                            "Tool is running as a background task with task id: {sess_id_srv}/task-ackto-1\nTask Description: sleep 120"
                                        )
                                    }),
                                    json!({
                                        "step_index": 2,
                                        "type": "PLANNER_RESPONSE",
                                        "status": "DONE",
                                        "content": "Turn 1 settled."
                                    }),
                                ]
                                .iter()
                                .map(Value::to_string)
                                .collect::<Vec<_>>()
                                .join("\n")
                                    + "\n";
                                std::fs::write(&tx_path, steps).expect("write tx");
                                let s = seq.fetch_add(1, Ordering::SeqCst);
                                let _ = out_tx
                                    .send(ShimFrame::StdoutLine {
                                        seq: Some(s),
                                        line: json!({
                                            "jsonrpc": "2.0",
                                            "method": "session/update",
                                            "params": {
                                                "sessionId": sess_id_srv,
                                                "update": {
                                                    "sessionUpdate": "agent_message_chunk",
                                                    "content": { "type": "text", "text": "Turn 1 settled." }
                                                }
                                            }
                                        })
                                        .to_string(),
                                    })
                                    .await;
                            } else if prompt_count == 2 {
                                // Concurrent `fin_1`: ACK write, then wait until `fin_2` is
                                // queued behind `fin_1`, then send `session busy` followed by
                                // Turn 1's `end_turn` to trigger turn-end queued retry (L5855).
                                observed_keys_srv.lock().await.push(idempotency_key);
                                if let Some(ack_id) = write_ack_id {
                                    let _ = out_tx
                                        .send(ShimFrame::WriteStdinAck {
                                            write_ack_id: ack_id,
                                            ok: true,
                                            error: None,
                                            already_delivered: false,
                                            confirmed_failed: false,
                                        })
                                        .await;
                                }
                                let out_tx_busy = out_tx.clone();
                                let seq_busy = Arc::clone(&seq);
                                let fin1_id = req["id"].clone();
                                let old_id = turn1_rpc_id.take();
                                let notify = Arc::clone(&release_busy_srv);
                                tokio::spawn(async move {
                                    notify.notified().await;
                                    let s1 = seq_busy.fetch_add(1, Ordering::SeqCst);
                                    let _ = out_tx_busy
                                        .send(ShimFrame::StdoutLine {
                                            seq: Some(s1),
                                            line: json!({
                                                "jsonrpc": "2.0",
                                                "id": fin1_id,
                                                "error": { "code": -32000, "message": "session busy" }
                                            })
                                            .to_string(),
                                        })
                                        .await;
                                    if let Some(old_id) = old_id {
                                        let s2 = seq_busy.fetch_add(1, Ordering::SeqCst);
                                        let _ = out_tx_busy
                                            .send(ShimFrame::StdoutLine {
                                                seq: Some(s2),
                                                line: json!({
                                                    "jsonrpc": "2.0",
                                                    "id": old_id,
                                                    "result": { "stopReason": "end_turn" }
                                                })
                                                .to_string(),
                                            })
                                            .await;
                                    }
                                });
                            } else if prompt_count == 3 {
                                // Queued retry of `fin_1` (`fin_1::retry_1`): intentionally
                                // withhold `WriteStdinAck` so `write_prompt_to_shim` times out
                                // with `ShimError::WriteAckTimedOut` after 4s, then deliver
                                // RPC completion after 4.35s to verify uncertain recovery!
                                observed_keys_srv.lock().await.push(idempotency_key);
                                let out_tx_delay = out_tx.clone();
                                let seq_delay = Arc::clone(&seq);
                                let delivered_seq_delay = Arc::clone(&retry_delivered_after_seq);
                                let retry_id = req["id"].clone();
                                let sess_delay = sess_id_srv.clone();
                                tokio::spawn(async move {
                                    tokio::time::sleep(Duration::from_millis(4350)).await;
                                    let dseq = seq_delay.load(Ordering::SeqCst).saturating_sub(1);
                                    delivered_seq_delay.store(dseq, Ordering::SeqCst);
                                    let s1 = seq_delay.fetch_add(1, Ordering::SeqCst);
                                    let _ = out_tx_delay
                                        .send(ShimFrame::StdoutLine {
                                            seq: Some(s1),
                                            line: json!({
                                                "jsonrpc": "2.0",
                                                "method": "session/update",
                                                "params": {
                                                    "sessionId": sess_delay,
                                                    "update": {
                                                        "sessionUpdate": "agent_message_chunk",
                                                        "content": { "type": "text", "text": "FIN_1_UNCERTAIN_RECOVERED" }
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        })
                                        .await;
                                    let s2 = seq_delay.fetch_add(1, Ordering::SeqCst);
                                    let _ = out_tx_delay
                                        .send(ShimFrame::StdoutLine {
                                            seq: Some(s2),
                                            line: json!({
                                                "jsonrpc": "2.0",
                                                "id": retry_id,
                                                "result": { "stopReason": "end_turn" }
                                            })
                                            .to_string(),
                                        })
                                        .await;
                                });
                            } else {
                                // Subsequent queued prompt `fin_2` must survive and drain cleanly!
                                observed_keys_srv.lock().await.push(idempotency_key);
                                if let Some(ack_id) = write_ack_id {
                                    let _ = out_tx
                                        .send(ShimFrame::WriteStdinAck {
                                            write_ack_id: ack_id,
                                            ok: true,
                                            error: None,
                                            already_delivered: false,
                                            confirmed_failed: false,
                                        })
                                        .await;
                                }
                                let s1 = seq.fetch_add(1, Ordering::SeqCst);
                                let _ = out_tx
                                    .send(ShimFrame::StdoutLine {
                                        seq: Some(s1),
                                        line: json!({
                                            "jsonrpc": "2.0",
                                            "method": "session/update",
                                            "params": {
                                                "sessionId": sess_id_srv,
                                                "update": {
                                                    "sessionUpdate": "agent_message_chunk",
                                                    "content": { "type": "text", "text": "FIN_2_AFTER_RECOVERY_OK" }
                                                }
                                            }
                                        })
                                        .to_string(),
                                    })
                                    .await;
                                let s2 = seq.fetch_add(1, Ordering::SeqCst);
                                let _ = out_tx
                                    .send(ShimFrame::StdoutLine {
                                        seq: Some(s2),
                                        line: json!({
                                            "jsonrpc": "2.0",
                                            "id": req["id"],
                                            "result": { "stopReason": "end_turn" }
                                        })
                                        .to_string(),
                                    })
                                    .await;
                            }
                        }
                        _ => {}
                    }
                }
                _ => {}
            }
        }
        writer.abort();
    });

    let shim = orbit_shim::ShimClient::connect_with_cursor(&sock_path, None, false)
        .await
        .expect("connect with attach ack");
    assert!(
        shim.supports_write_stdin_ack(),
        "mock shim must advertise write_stdin_ack_supported"
    );
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(128);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".into(),
        agy_data.to_string_lossy().into_owned(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_bug02_ackto".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "Start bg task".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["msg_t1".into()],
            message_id: Some("msg_t1".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send t1");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(6), evt_rx.recv())
            .await
            .expect("enter bgwait")
            .expect("ev");
        if matches!(
            ev,
            DriverEvent::StatusChanged(AgentStatus::Waiting { ref waiting_on, .. })
                if waiting_on.background_tasks == 1
        ) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fin_1".into(),
            prompt: "Subagent 1 finished".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["fin_1".into()],
            message_id: Some("fin_1".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send fin_1");

    // Wait for `fin_1` initial concurrent dispatch, then queue `fin_2` behind it.
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("fin_1 initial dispatch")
            .expect("ev");
        if let DriverEvent::PromptDeliveryUpdated {
            message_ids,
            status: AgentMessageDeliveryStatus::Dispatched,
            ..
        } = ev
            && message_ids == vec!["fin_1".to_string()]
        {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fin_2".into(),
            prompt: "Follow-up queued prompt".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["fin_2".into()],
            message_id: Some("fin_2".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send fin_2");

    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("fin_2 queued")
            .expect("ev");
        if let DriverEvent::PromptDeliveryUpdated {
            message_ids,
            status: AgentMessageDeliveryStatus::Queued,
            ..
        } = ev
            && message_ids == vec!["fin_2".to_string()]
        {
            break;
        }
    }

    // Now release `fin_1` busy + Turn 1 `end_turn` so Turn-1 settlement drains `fin_1`
    // through the queued retry path (`L5855`) and hits `WriteAckTimedOut`.
    release_busy.notify_one();

    let mut fin1_settled = false;
    let mut fin2_dispatched = false;
    let mut fin2_settled = false;
    let mut saw_fin1_reply = false;
    let mut saw_fin2_reply = false;
    let mut saw_dropped = false;
    let mut saw_exited = false;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while !(fin1_settled && fin2_settled && saw_fin1_reply && saw_fin2_reply) {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        assert!(
            !remaining.is_zero(),
            "timed out waiting for uncertain WriteAckTimedOut recovery + queued fin_2 drain: \
             fin1_settled={fin1_settled}, fin2_dispatched={fin2_dispatched}, fin2_settled={fin2_settled}, \
             saw_fin1_reply={saw_fin1_reply}, saw_fin2_reply={saw_fin2_reply}, \
             saw_dropped={saw_dropped}, saw_exited={saw_exited}"
        );
        let ev = tokio::time::timeout(remaining, evt_rx.recv())
            .await
            .expect("event before deadline")
            .expect("actor channel open");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status,
                ..
            } => {
                if status == AgentMessageDeliveryStatus::Dropped {
                    saw_dropped = true;
                }
                if message_ids == vec!["fin_1".to_string()]
                    && status == AgentMessageDeliveryStatus::Settled
                {
                    fin1_settled = true;
                }
                if message_ids == vec!["fin_2".to_string()] {
                    if status == AgentMessageDeliveryStatus::Dispatched {
                        fin2_dispatched = true;
                    } else if status == AgentMessageDeliveryStatus::Settled {
                        fin2_settled = true;
                    }
                }
            }
            DriverEvent::AssistantText { text, .. } => {
                if text.contains("FIN_1_UNCERTAIN_RECOVERED") {
                    saw_fin1_reply = true;
                }
                if text.contains("FIN_2_AFTER_RECOVERY_OK") {
                    saw_fin2_reply = true;
                }
            }
            DriverEvent::Exited { .. } => {
                saw_exited = true;
            }
            _ => {}
        }
    }

    assert!(
        !saw_dropped,
        "WriteAckTimedOut during queued retry must NEVER emit Dropped for fin_1 or fin_2"
    );
    assert!(
        !saw_exited,
        "WriteAckTimedOut during queued retry must NEVER exit the actor loop"
    );
    assert!(
        fin2_dispatched && fin2_settled,
        "subsequent queued prompt fin_2 must stay intact and drain after fin_1 recovers"
    );
    let keys = observed_keys.lock().await.clone();
    assert_eq!(
        keys,
        vec![
            Some("fin_1".to_string()),
            Some("fin_1::retry_1".to_string()),
            Some("fin_2".to_string()),
        ],
        "expected distinct retry shim key for fin_1 and intact subsequent fin_2 key"
    );

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&agy_data);
}

#[tokio::test]
async fn agy_probe_file_lock_blocks_and_fails_closed_when_held() {
    let root = std::env::temp_dir().join(format!(
        "orbit_agy_file_lock_test_{}",
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&root).expect("mkdir root");
    let lock_path = root.join("runtime").join("agy-probe.lock");
    std::fs::create_dir_all(lock_path.parent().expect("parent")).expect("mkdir runtime");

    let holder = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(&lock_path)
        .expect("open lock holder");
    holder.try_lock().expect("acquire exclusive lock");

    let err = acquire_agy_probe_file_lock(&lock_path, Duration::from_millis(120))
        .await
        .err()
        .expect("must fail closed while another probe holds lock");
    assert!(
        err.contains("already in progress"),
        "unexpected lock error: {err}"
    );

    drop(holder);

    let guard = acquire_agy_probe_file_lock(&lock_path, Duration::from_millis(200))
        .await
        .expect("lock acquisition must succeed once holder releases");
    assert!(guard.is_some());
    drop(guard);

    let _ = std::fs::remove_dir_all(&root);
}

#[cfg(unix)]
fn write_executable_mock_agy_script(script_path: &Path, body: &str) {
    use std::io::Write;
    use std::os::unix::fs::PermissionsExt;
    {
        let mut f = std::fs::File::create(script_path).expect("create mock agy script");
        f.write_all(body.as_bytes()).expect("write mock agy script");
        f.sync_all().expect("sync mock agy script");
    }
    std::fs::set_permissions(script_path, std::fs::Permissions::from_mode(0o755))
        .expect("chmod mock agy script");
}

#[cfg(unix)]
#[tokio::test]
async fn probe_antigravity_quota_serializes_usage_credits_and_models_without_token_race() {
    let root = std::env::temp_dir().join(format!(
        "orbit_agy_probe_race_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let state_dir = root.join("state");
    let active_dir = state_dir.join("active");
    std::fs::create_dir_all(&active_dir).expect("mkdir active");

    let token_path = state_dir.join("token.json");
    let calls_path = state_dir.join("calls.log");
    let collision_path = state_dir.join("collision");
    let mode_path = state_dir.join("mode");
    let closed_marker = state_dir.join("acp_closed");
    let lock_path = root.join("runtime").join("agy-probe.lock");
    let mock_agy = root.join("agy");

    std::fs::write(
        &token_path,
        r#"{"expired":true,"refresh_count":0,"revoked":false,"refresh_token":"rt_0"}"#,
    )
    .expect("write initial token");
    std::fs::write(&mode_path, "normal").expect("write mode");

    let script = format!(
        r#"#!/usr/bin/env python3
import json, os, sys, time

STATE_DIR = {state_dir:?}
ACTIVE_DIR = {active_dir:?}
TOKEN_PATH = {token_path:?}
CALLS_PATH = {calls_path:?}
COLLISION_PATH = {collision_path:?}
MODE_PATH = {mode_path:?}
CLOSED_MARKER = {closed_marker:?}

active_file = os.path.join(ACTIVE_DIR, str(os.getpid()))
with open(active_file, "w") as f:
    f.write("1")

try:
    if len(os.listdir(ACTIVE_DIR)) >= 2:
        with open(COLLISION_PATH, "w") as f:
            f.write("concurrent_collision\n")
        with open(TOKEN_PATH, "r") as f:
            tok = json.load(f)
        tok["revoked"] = True
        with open(TOKEN_PATH, "w") as f:
            json.dump(tok, f)

    time.sleep(0.06)

    with open(TOKEN_PATH, "r") as f:
        tok = json.load(f)
    if tok.get("revoked"):
        sys.stderr.write("invalid_grant: token revoked by concurrent refresh\n")
        sys.exit(1)
    if tok.get("expired"):
        tok["refresh_count"] = tok.get("refresh_count", 0) + 1
        tok["refresh_token"] = f"rt_{{tok['refresh_count']}}"
        tok["expired"] = False
        with open(TOKEN_PATH, "w") as f:
            json.dump(tok, f)

    args = sys.argv[1:]
    with open(CALLS_PATH, "a") as f:
        f.write(" ".join(args) + "\n")

    mode = "normal"
    if os.path.exists(MODE_PATH):
        with open(MODE_PATH, "r") as f:
            mode = f.read().strip()

    if args[:2] == ["-p", "/usage"]:
        if mode == "fail":
            sys.stderr.write("usage probe simulated failure\n")
            sys.exit(1)
        data = {{
            "tier": "Pro",
            "groups": [{{
                "name": "Gemini",
                "buckets": [{{
                    "name": "5h",
                    "remaining_fraction": 0.75,
                    "reset_time": "2026-12-03T00:00:00Z"
                }}]
            }}]
        }}
        if mode == "with_credits":
            data["remaining_credits"] = 42.5
        print(json.dumps({{"status": "SUCCESS", "command": {{"data": data}}}}))
        sys.exit(0)

    if args[:2] == ["-p", "/credits"]:
        print(json.dumps({{"status": "SUCCESS", "command": {{"data": {{"remaining_credits": 123.5}}}}}}))
        sys.exit(0)

    if args[:2] == ["acp", "--stdio"]:
        for raw in sys.stdin:
            raw = raw.strip()
            if not raw:
                continue
            msg = json.loads(raw)
            mid = msg.get("id")
            method = msg.get("method")
            if method == "initialize":
                print(json.dumps({{"jsonrpc": "2.0", "id": mid, "result": {{"protocolVersion": 1}}}}), flush=True)
            elif method == "session/new":
                print(json.dumps({{
                    "jsonrpc": "2.0",
                    "id": mid,
                    "result": {{
                        "sessionId": "sess_probe_1",
                        "models": {{"availableModels": [{{"modelId": "gemini-4-neon-high"}}]}},
                        "configOptions": [
                            {{
                                "id": "model",
                                "currentValue": "gemini-4-neon",
                                "options": [{{
                                    "value": "gemini-4-neon",
                                    "name": "Gemini 4 Neon",
                                    "description": "Probe model"
                                }}]
                            }},
                            {{
                                "id": "thought_level",
                                "currentValue": "high"
                            }}
                        ]
                    }}
                }}), flush=True)
            elif method == "session/close":
                with open(CLOSED_MARKER, "w") as f:
                    f.write("closed\n")
                sys.exit(0)
        sys.exit(0)

    sys.stderr.write(f"unexpected args: {{args}}\n")
    sys.exit(2)
finally:
    try:
        os.remove(active_file)
    except FileNotFoundError:
        pass
"#,
        state_dir = state_dir.to_string_lossy(),
        active_dir = active_dir.to_string_lossy(),
        token_path = token_path.to_string_lossy(),
        calls_path = calls_path.to_string_lossy(),
        collision_path = collision_path.to_string_lossy(),
        mode_path = mode_path.to_string_lossy(),
        closed_marker = closed_marker.to_string_lossy(),
    );
    write_executable_mock_agy_script(&mock_agy, &script);

    let probe_mutex = tokio::sync::Mutex::new(());

    // Sub-case A: 3 concurrent quota probes + 1 concurrent model probe must serialize completely.
    let (q1, q2, q3, cat) = tokio::join!(
        probe_antigravity_quota_with_config(
            &mock_agy,
            &probe_mutex,
            Some(&lock_path),
            Duration::from_secs(5),
            Duration::from_secs(5),
            Duration::from_secs(10),
            None,
        ),
        probe_antigravity_quota_with_config(
            &mock_agy,
            &probe_mutex,
            Some(&lock_path),
            Duration::from_secs(5),
            Duration::from_secs(5),
            Duration::from_secs(10),
            None,
        ),
        probe_antigravity_quota_with_config(
            &mock_agy,
            &probe_mutex,
            Some(&lock_path),
            Duration::from_secs(5),
            Duration::from_secs(5),
            Duration::from_secs(10),
            None,
        ),
        probe_antigravity_models_with_config(
            Some(&mock_agy),
            &probe_mutex,
            Some(&lock_path),
            Duration::from_secs(10),
        ),
    );

    assert!(
        !collision_path.exists(),
        "mock agy observed concurrent execution across quota/model probes"
    );
    let tok_raw = std::fs::read_to_string(&token_path).expect("read token");
    let tok_val: Value = serde_json::from_str(&tok_raw).expect("parse token");
    assert_eq!(
        tok_val.get("revoked").and_then(|v| v.as_bool()),
        Some(false)
    );
    assert_eq!(
        tok_val.get("refresh_count").and_then(|v| v.as_u64()),
        Some(1),
        "expired token must be refreshed exactly once when probes are serialized"
    );

    for snap in [&q1, &q2, &q3] {
        assert_eq!(snap.error, None);
        assert_eq!(snap.account_label.as_deref(), Some("Pro"));
        assert_eq!(snap.windows.len(), 1);
        assert_eq!(snap.windows[0].used_percent, 25.0);
        assert_eq!(snap.credits_remaining, Some(123.5));
    }

    assert!(
        closed_marker.exists(),
        "model probe must close session cleanly"
    );
    assert_eq!(cat.models.len(), 1);
    assert_eq!(cat.models[0].id, "gemini-4-neon");

    let calls_raw = std::fs::read_to_string(&calls_path).expect("read calls");
    let calls: Vec<&str> = calls_raw.lines().collect();
    assert_eq!(calls.len(), 7);
    for pair_idx in 0..calls.len() {
        if calls[pair_idx].contains("/credits") {
            assert!(
                pair_idx > 0 && calls[pair_idx - 1].contains("/usage"),
                "every /credits call must strictly follow a completed /usage call: {calls:?}"
            );
        }
    }

    // Sub-case B: `/usage` already provides `remaining_credits` -> `/credits` is skipped.
    std::fs::write(&mode_path, "with_credits").expect("write with_credits mode");
    std::fs::write(&calls_path, "").expect("clear calls");
    let q_inline = probe_antigravity_quota_with_config(
        &mock_agy,
        &probe_mutex,
        Some(&lock_path),
        Duration::from_secs(5),
        Duration::from_secs(5),
        Duration::from_secs(10),
        None,
    )
    .await;
    assert_eq!(q_inline.error, None);
    assert_eq!(q_inline.credits_remaining, Some(42.5));
    let inline_calls = std::fs::read_to_string(&calls_path).expect("read inline calls");
    assert_eq!(inline_calls.lines().count(), 1);
    assert!(inline_calls.contains("/usage"));
    assert!(!inline_calls.contains("/credits"));

    // Sub-case C: `/usage` fails -> `/credits` is never invoked.
    std::fs::write(&mode_path, "fail").expect("write fail mode");
    std::fs::write(&calls_path, "").expect("clear calls");
    let q_fail = probe_antigravity_quota_with_config(
        &mock_agy,
        &probe_mutex,
        Some(&lock_path),
        Duration::from_secs(5),
        Duration::from_secs(5),
        Duration::from_secs(10),
        None,
    )
    .await;
    assert!(
        q_fail
            .error
            .as_deref()
            .is_some_and(|e| e.contains("usage probe simulated failure"))
    );
    let fail_calls = std::fs::read_to_string(&calls_path).expect("read fail calls");
    assert_eq!(fail_calls.lines().count(), 1);
    assert!(fail_calls.contains("/usage"));
    assert!(!fail_calls.contains("/credits"));

    let _ = std::fs::remove_dir_all(&root);
}

#[cfg(unix)]
#[tokio::test]
async fn probe_antigravity_quota_kills_and_reaps_child_on_timeout() {
    let root = std::env::temp_dir().join(format!(
        "orbit_agy_probe_timeout_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let state_dir = root.join("state");
    std::fs::create_dir_all(&state_dir).expect("mkdir state");

    let pid_path = state_dir.join("child.pid");
    let calls_path = state_dir.join("calls.log");
    let lock_path = root.join("runtime").join("agy-probe.lock");
    let mock_agy = root.join("agy");

    let script = format!(
        "#!/bin/sh\nprintf '%s' \"$$\" > '{pid_path}'\nprintf '%s\\n' \"$*\" >> '{calls_path}'\nexec sleep 30\n",
        pid_path = pid_path.to_string_lossy().replace('\'', "'\\''"),
        calls_path = calls_path.to_string_lossy().replace('\'', "'\\''"),
    );
    write_executable_mock_agy_script(&mock_agy, &script);

    let probe_mutex = tokio::sync::Mutex::new(());
    let snap = probe_antigravity_quota_with_config(
        &mock_agy,
        &probe_mutex,
        Some(&lock_path),
        Duration::from_millis(1200),
        Duration::from_millis(1200),
        Duration::from_secs(5),
        None,
    )
    .await;

    assert!(
        snap.error
            .as_deref()
            .is_some_and(|e| e.contains("timed out")),
        "expected timeout error, got {:?}",
        snap.error
    );
    let calls = std::fs::read_to_string(&calls_path).expect("read calls");
    assert_eq!(calls.lines().count(), 1);
    assert!(calls.contains("/usage"));
    assert!(!calls.contains("/credits"));

    let pid_str = std::fs::read_to_string(&pid_path)
        .expect("read pid")
        .trim()
        .to_string();
    let pid: u32 = pid_str.parse().expect("parse child pid");
    assert!(pid > 1);
    let alive = std::process::Command::new("/bin/kill")
        .args(["-0", "--", &pid_str])
        .status()
        .is_ok_and(|s| s.success());
    assert!(
        !alive,
        "timed out agy probe child pid={pid} must be killed and reaped before returning"
    );

    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn transcript_monitor_tracks_usage_live_context_and_compaction_reset() {
    let root = std::env::temp_dir().join(format!(
        "orbit_agy_usage_mon_test_{}_{}",
        std::process::id(),
        uuid::Uuid::new_v4().simple()
    ));
    let brain_dir = root.join("brain").join("sess_1");
    let logs_dir = brain_dir.join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("mkdir logs");
    let full_path = logs_dir.join("transcript_full.jsonl");

    // Step 1: pre-existing historical step before reattach/open.
    let hist_line = serde_json::json!({
        "step_index": 1,
        "source": "MODEL",
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "model": "gemini-3.1-pro-high",
        "input_tokens": 12000,
        "cache_read_tokens": 180000,
        "output_tokens": 800,
        "content": "Historical reply"
    });
    std::fs::write(&full_path, format!("{hist_line}\n")).expect("write hist");

    let mut mon = AgyTranscriptMonitor::from_brain_dir_with_session(brain_dir, "sess_1");
    mon.sync_silent();
    mon.discard_historical_usage();

    assert!(
        mon.take_turn_usage().is_none(),
        "historical transcript steps must not be re-billed on attach"
    );
    assert_eq!(
        mon.take_live_context_update(),
        Some(Some(192_000)),
        "initial attach must hydrate live single-call prompt occupancy (input + cache_read)"
    );

    // Live turn: step 2 (221K prompt) -> CHECKPOINT compaction (summarizer tokens counted,
    // live occupancy cleared) -> step 4 (18K post-compact prompt).
    let step2 = serde_json::json!({
        "step_index": 2,
        "source": "MODEL",
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "model": "gemini-3.1-pro-high",
        "input_tokens": 15000,
        "cache_read_tokens": 205000,
        "cache_write_tokens": 1000,
        "output_tokens": 1200,
        "content": "Working..."
    });
    let step3_ckpt = serde_json::json!({
        "step_index": 3,
        "source": "SYSTEM",
        "type": "CHECKPOINT",
        "status": "DONE",
        "input_tokens": 2000,
        "cache_read_tokens": 220000,
        "output_tokens": 4000,
        "content": "# Resuming from a compaction"
    });
    std::fs::write(&full_path, format!("{hist_line}\n{step2}\n{step3_ckpt}\n"))
        .expect("append checkpoint");
    mon.sync_silent();
    assert_eq!(
        mon.take_live_context_update(),
        Some(None),
        "CHECKPOINT auto-compaction must clear stale pre-compaction context occupancy"
    );

    let step4 = serde_json::json!({
        "step_index": 4,
        "source": "MODEL",
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "model": "gemini-3.1-pro-high",
        "input_tokens": 8000,
        "cache_read_tokens": 10000,
        "output_tokens": 500,
        "content": "Done after compaction"
    });
    std::fs::write(
        &full_path,
        format!("{hist_line}\n{step2}\n{step3_ckpt}\n{step4}\n"),
    )
    .expect("append step4");
    mon.sync_silent();
    let (evt_tx, mut evt_rx) = mpsc::channel(8);
    mon.emit_live_context_telemetry(None, &evt_tx).await;
    match evt_rx.try_recv().expect("context telemetry emitted") {
        DriverEvent::ContextTelemetry { prompt_tokens, .. } => assert_eq!(prompt_tokens, 18_000),
        other => panic!("expected ContextTelemetry, got {other:?}"),
    }
    match evt_rx.try_recv().expect("live usage progress emitted") {
        DriverEvent::TurnUsageProgress {
            input_tokens,
            output_tokens,
            cache_read_tokens,
            cache_write_tokens,
            last_call_prompt_tokens,
            inference_steps,
            last_call_cache_hit_pct,
            cache_reset_count,
            reported_cost_usd,
            model,
        } => {
            assert_eq!(input_tokens, 25_000);
            assert_eq!(output_tokens, 5_700);
            assert_eq!(cache_read_tokens, 435_000);
            assert_eq!(cache_write_tokens, 1_000);
            assert_eq!(last_call_prompt_tokens, Some(18_000));
            assert_eq!(inference_steps, Some(2));
            assert_eq!(last_call_cache_hit_pct, Some(56));
            assert_eq!(cache_reset_count, 1);
            assert!(reported_cost_usd.is_none());
            assert_eq!(model.as_deref(), Some("gemini-3.1-pro-high"));
        }
        other => panic!("expected TurnUsageProgress, got {other:?}"),
    }

    match mon.take_turn_usage().expect("turn usage emitted") {
        DriverEvent::TurnUsage {
            input_tokens,
            output_tokens,
            cache_read_tokens,
            cache_write_tokens,
            last_call_prompt_tokens,
            context_window_tokens,
            inference_steps,
            last_call_cache_hit_pct,
            cache_reset_count,
            reported_cost_usd,
            model,
        } => {
            assert_eq!(input_tokens, 25_000);
            assert_eq!(output_tokens, 5_700);
            assert_eq!(cache_read_tokens, 435_000);
            assert_eq!(cache_write_tokens, 1_000);
            assert_eq!(last_call_prompt_tokens, Some(18_000));
            assert_eq!(context_window_tokens, Some(512_000));
            assert_eq!(inference_steps, Some(2));
            assert_eq!(last_call_cache_hit_pct, Some(56));
            assert_eq!(cache_reset_count, 1);
            assert!(reported_cost_usd.is_none());
            assert_eq!(model.as_deref(), Some("gemini-3.1-pro-high"));
        }
        other => panic!("expected TurnUsage, got {other:?}"),
    }

    let _ = std::fs::remove_dir_all(&root);
}

#[cfg(unix)]
#[tokio::test]
async fn probe_antigravity_quota_marks_missing_remaining_fraction_as_unknown() {
    let root = std::env::temp_dir().join(format!(
        "orbit_agy_unknown_frac_{}",
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&root).expect("mkdir");
    let mock_agy = root.join("mock_agy");
    let script = r#"#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
if args[:2] == ["-p", "/usage"]:
    print(json.dumps({
        "status": "SUCCESS",
        "command": {
            "data": {
                "tier": "Pro",
                "groups": [{
                    "name": "Gemini",
                    "buckets": [
                        {"name": "5h", "reset_time": "2026-12-03T00:00:00Z"},
                        {"name": "weekly", "remaining_fraction": 0.4, "reset_time": "2026-12-08T00:00:00Z"}
                    ]
                }]
            }
        }
    }))
    sys.exit(0)
if args[:2] == ["-p", "/credits"]:
    print(json.dumps({"status": "SUCCESS", "command": {"data": {}}}))
    sys.exit(0)
sys.exit(1)
"#;
    write_executable_mock_agy_script(&mock_agy, script);
    let probe_mutex = tokio::sync::Mutex::new(());
    let snap = probe_antigravity_quota_with_config(
        &mock_agy,
        &probe_mutex,
        None,
        Duration::from_secs(5),
        Duration::from_secs(5),
        Duration::from_secs(5),
        None,
    )
    .await;
    assert_eq!(snap.error, None);
    assert_eq!(snap.windows.len(), 2);
    assert!(
        snap.windows[0].unknown,
        "missing remaining_fraction must be unknown"
    );
    assert!(!snap.windows[1].unknown);
    assert!((snap.windows[1].used_percent - 60.0).abs() < 0.01);
    let _ = std::fs::remove_dir_all(&root);
}

#[cfg(unix)]
#[tokio::test]
async fn probe_antigravity_quota_labels_signed_in_email_and_surfaces_exit0_errors() {
    let root = std::env::temp_dir().join(format!(
        "orbit_agy_email_label_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let data_dir = root.join("agy_data");
    std::fs::create_dir_all(&data_dir).expect("mkdir");
    std::fs::write(
        data_dir.join("antigravity-oauth-token"),
        r#"{"auth_method":"google_oauth","id_token_email":"user2@example.com"}"#,
    )
    .expect("write oauth token");

    let mode_path = root.join("mode");
    std::fs::write(&mode_path, "no_tier").expect("write mode");
    let mock_agy = root.join("mock_agy");
    let script = format!(
        r#"#!/usr/bin/env python3
import json, sys
mode = open({mode_path:?}).read().strip()
args = sys.argv[1:]
if args[:2] == ["-p", "/usage"]:
    if mode == "no_tier":
        print(json.dumps({{
            "status": "SUCCESS",
            "command": {{"data": {{
                "remaining_credits": 15.0,
                "groups": [{{"name": "Gemini", "buckets": [{{"name": "5h", "remaining_fraction": 0.9}}]}}]
            }}}}
        }}))
        sys.exit(0)
    if mode == "with_tier":
        print(json.dumps({{
            "status": "SUCCESS",
            "command": {{"data": {{
                "tier": "Pro",
                "remaining_credits": 15.0,
                "groups": [{{"name": "Gemini", "buckets": [{{"name": "5h", "remaining_fraction": 0.8}}]}}]
            }}}}
        }}))
        sys.exit(0)
    if mode == "exit0_err":
        print(json.dumps({{"status": "ERROR", "response": "Not signed in to Antigravity"}}))
        sys.exit(0)
    if mode == "http503":
        print(json.dumps({{"status": "ERROR", "response": "HTTP 503 service unavailable"}}))
        sys.exit(0)
sys.exit(1)
"#,
        mode_path = mode_path.to_string_lossy()
    );
    write_executable_mock_agy_script(&mock_agy, &script);
    let probe_mutex = tokio::sync::Mutex::new(());

    let q1 = probe_antigravity_quota_with_config(
        &mock_agy,
        &probe_mutex,
        None,
        Duration::from_secs(5),
        Duration::from_secs(5),
        Duration::from_secs(5),
        Some(&data_dir),
    )
    .await;
    assert_eq!(q1.error, None);
    assert_eq!(q1.status, Some(orbit_protocol::QuotaProbeStatus::Ready));
    assert_eq!(q1.account_label.as_deref(), Some("user2@example.com"));

    std::fs::write(&mode_path, "with_tier").expect("write with_tier");
    let q2 = probe_antigravity_quota_with_config(
        &mock_agy,
        &probe_mutex,
        None,
        Duration::from_secs(5),
        Duration::from_secs(5),
        Duration::from_secs(5),
        Some(&data_dir),
    )
    .await;
    assert_eq!(q2.error, None);
    assert_eq!(q2.status, Some(orbit_protocol::QuotaProbeStatus::Ready));
    assert_eq!(q2.account_label.as_deref(), Some("user2@example.com (Pro)"));

    std::fs::write(&mode_path, "exit0_err").expect("write exit0_err");
    let q3 = probe_antigravity_quota_with_config(
        &mock_agy,
        &probe_mutex,
        None,
        Duration::from_secs(5),
        Duration::from_secs(5),
        Duration::from_secs(5),
        Some(&data_dir),
    )
    .await;
    assert_eq!(q3.error.as_deref(), Some("Not signed in to Antigravity"));
    assert_eq!(
        q3.status,
        Some(orbit_protocol::QuotaProbeStatus::Unauthenticated)
    );

    std::fs::write(&mode_path, "http503").expect("write http503");
    let q4 = probe_antigravity_quota_with_config(
        &mock_agy,
        &probe_mutex,
        None,
        Duration::from_secs(5),
        Duration::from_secs(5),
        Duration::from_secs(5),
        Some(&data_dir),
    )
    .await;
    assert_eq!(q4.error.as_deref(), Some("HTTP 503 service unavailable"));
    assert_eq!(q4.status, Some(orbit_protocol::QuotaProbeStatus::Error));

    let _ = std::fs::remove_dir_all(&root);
}

#[cfg(unix)]
#[tokio::test]
async fn open_agy_session_never_advances_confirmed_boundary_past_unhandled_update() {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::UnixListener;

    struct OpenBoundaryCaseOutcome {
        saw_unhandled: bool,
        tracker: u64,
        last_seen: u64,
        pending_boundary: Option<u64>,
        deferred_seqs: Vec<Option<u64>>,
        consumed_order: Vec<u64>,
        flushed_boundaries: Vec<u64>,
    }

    async fn run_case(inject_unhandled_update: bool) -> OpenBoundaryCaseOutcome {
        let root = std::env::temp_dir().join(format!(
            "orbit_agy_open_boundary_{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&root).expect("mkdir");
        let sock_path = root.join("mock_shim.sock");
        let listener = UnixListener::bind(&sock_path).expect("bind");

        let server = tokio::spawn(async move {
            let Ok((stream, _)) = listener.accept().await else {
                return;
            };
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq = 9u64;

            async fn send_stdout(
                wh: &mut tokio::net::unix::OwnedWriteHalf,
                seq: &mut u64,
                val: Value,
            ) {
                *seq += 1;
                let mut enc = serde_json::to_string(&ShimFrame::StdoutLine {
                    seq: Some(*seq),
                    line: val.to_string(),
                })
                .expect("encode");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
                let _ = wh.flush().await;
            }

            let mut ack = serde_json::to_string(&ShimFrame::AttachAck {
                latest_seq: 9,
                earliest_buffered_seq: 1,
                dispatched_prompts: Vec::new(),
                prompt_tracking: false,
                tracking_truncated: false,
                evicted_through_seq: None,
                write_stdin_ack_supported: false,
                write_idempotency_supported: false,
                shim_instance_id: None,
                exit_ledger_path: None,
                dispatched_control_ids: Vec::new(),
                control_tracking: false,
            })
            .expect("ack");
            ack.push('\n');
            let _ = wh.write_all(ack.as_bytes()).await;
            let _ = wh.flush().await;

            while let Ok(Some(raw)) = lines.next_line().await {
                let Ok(ShimFrame::WriteStdin { line, .. }) =
                    serde_json::from_str::<ShimFrame>(&raw)
                else {
                    continue;
                };
                let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let id = rpc.get("id").cloned().unwrap_or(Value::Null);
                let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
                if method == "session/new" {
                    if inject_unhandled_update {
                        // Business notification at seq=10 arrives BEFORE the RPC response at seq=11!
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": "sess_prev",
                                    "update": {
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": { "type": "text", "text": "must not be skipped" }
                                    }
                                }
                            }),
                        )
                        .await;
                    }
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "jsonrpc": "2.0",
                            "id": id,
                            "result": {
                                "sessionId": "sess_fresh_1"
                            }
                        }),
                    )
                    .await;
                    if inject_unhandled_update {
                        // Follow-up business notification at seq=12 arrives right after RPC response!
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": "sess_fresh_1",
                                    "update": {
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": { "type": "text", "text": "later frame N+2" }
                                    }
                                }
                            }),
                        )
                        .await;
                    }
                    break;
                }
            }
        });

        let mut shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect");
        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_open_boundary".into(),
            provider: ProviderKind::Antigravity,
            executable: PathBuf::from("/bin/true"),
            orbit_exe: PathBuf::from("/bin/true"),
            shim_socket: sock_path.clone(),
            runtime_dir: root.clone(),
            cwd: root.clone(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: std::sync::Arc::new(std::sync::atomic::AtomicU64::new(9)),
            persisted_active_turn_id: None,
            persisted_turn_step_seq: 0,
            persisted_open_assistant_segments: vec![],
            persisted_deferred_prompts: vec![],
            persisted_settled_turn_ids: Default::default(),
            persisted_reattach_state: Default::default(),
            fallback_handoff_context: None,
            persisted_running_bg_tasks: vec![],
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: None,
            acp_spec: None,
        };
        let mut next_id = 1i64;
        let mut rpc_registry = crate::driver::SessionRpcRegistry::default();
        let mut pending = HashMap::new();
        let mut deferred_frames = std::collections::VecDeque::new();
        let opened = open_agy_session(
            &cfg,
            &mut shim,
            &mut next_id,
            &mut rpc_registry,
            &mut pending,
            AgySessionOpenMode::New,
            None,
            None,
            &SessionMode::FullAccess,
            Some(&mut deferred_frames),
        )
        .await
        .expect("open session");

        let (evt_tx, _evt_rx) = mpsc::channel(16);
        let mut last_seen = 9u64;
        let mut pending_boundary = None;
        sync_post_open_agy_session_frame_seq(
            &cfg,
            &mut last_seen,
            &mut pending_boundary,
            opened.saw_unhandled_frame,
            deferred_frames.is_empty(),
            &evt_tx,
        )
        .await;

        let tracker = cfg.shim_seq_tracker.load(Ordering::Relaxed);
        let deferred_seqs: Vec<Option<u64>> = deferred_frames.iter().map(ShimFrame::seq).collect();
        let mut consumed_order: Vec<u64> = Vec::new();
        let mut flushed_boundaries: Vec<u64> = Vec::new();
        if inject_unhandled_update {
            // Verify the main loop's boundary flush guard blocks confirming N+2 (12) while 10 is deferred.
            assert!(
                !deferred_frames
                    .iter()
                    .filter_map(ShimFrame::seq)
                    .min()
                    .is_none_or(|min_seq| 12 < min_seq),
                "boundary flush guard MUST refuse confirming seq=12 while seq=10 is deferred"
            );
            // Drain in exact main-loop priority order (`deferred_frames` strictly before `shim.rx`)
            // and verify seq=10 is always consumed and boundary-confirmed strictly BEFORE seq=12
            // regardless of `select!` scheduling.
            while consumed_order.len() < 2 {
                let next_frame = if let Some(deferred) = deferred_frames.pop_front() {
                    Some(deferred)
                } else {
                    tokio::time::timeout(Duration::from_secs(2), shim.rx.recv())
                        .await
                        .ok()
                        .flatten()
                };
                let Some(frame) = next_frame else {
                    break;
                };
                if let Some(seq) = frame.seq() {
                    consumed_order.push(seq);
                    if deferred_frames
                        .iter()
                        .filter_map(ShimFrame::seq)
                        .min()
                        .is_none_or(|min_seq| seq < min_seq)
                    {
                        flushed_boundaries.push(seq);
                    }
                }
            }
        }
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = std::fs::remove_dir_all(&root);
        OpenBoundaryCaseOutcome {
            saw_unhandled: opened.saw_unhandled_frame,
            tracker,
            last_seen,
            pending_boundary,
            deferred_seqs,
            consumed_order,
            flushed_boundaries,
        }
    }

    // Case 1: Unhandled business session/update at seq=10 before RPC response at seq=11,
    // followed by frame N+2 at seq=12:
    // - seq=10 MUST sit at the head of `deferred_frames` (seq=12 may legally remain on
    //   `shim.rx` OR also be buffered after 10 in `deferred_frames`),
    // - `shim_seq_tracker`, `last_seen`, and `pending_frame_boundary` MUST NOT jump past 9,
    // - Main-loop priority consumption processes and confirms seq=10 strictly BEFORE seq=12!
    let dirty = run_case(true).await;
    assert!(
        dirty.saw_unhandled,
        "unhandled session/update during open_agy_session MUST set saw_unhandled_frame=true"
    );
    assert!(
        dirty.deferred_seqs == vec![Some(10)] || dirty.deferred_seqs == vec![Some(10), Some(12)],
        "seq=10 MUST sit at the head of deferred_frames (got {:?})",
        dirty.deferred_seqs
    );
    assert_eq!(
        dirty.consumed_order,
        vec![10, 12],
        "main-loop drain priority MUST process seq=10 strictly before seq=12"
    );
    assert_eq!(
        dirty.flushed_boundaries,
        vec![10, 12],
        "confirmed boundary MUST advance to seq=10 strictly before seq=12"
    );
    assert_eq!(
        dirty.tracker, 9,
        "shim_seq_tracker MUST NOT jump past deferred business frame seq=10"
    );
    assert_eq!(dirty.last_seen, 9);
    assert_eq!(
        dirty.pending_boundary, None,
        "pending_frame_boundary MUST NOT confirm past deferred business frame"
    );

    // Case 2: Clean control-only RPC response at seq=10 advances cursor & boundary cleanly.
    let clean = run_case(false).await;
    assert!(!clean.saw_unhandled);
    assert!(clean.deferred_seqs.is_empty());
    assert_eq!(clean.tracker, 10);
    assert_eq!(clean.last_seen, 10);
    assert_eq!(clean.pending_boundary, Some(10));
}

#[tokio::test]
async fn agy_transcript_monitor_survives_invalid_utf8_and_incomplete_trailing_line() {
    use std::io::Write;

    let tmp = std::env::temp_dir().join(format!(
        "orbit_agy_utf8_resilience_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let logs_dir = tmp.join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("create logs dir");
    let transcript = logs_dir.join("transcript_full.jsonl");

    // Seed: valid SYSTEM_MESSAGE + line containing raw invalid UTF-8 bytes + non-JSON binary
    // garbage line + valid PLANNER_RESPONSE(DONE) + incomplete trailing line (no '\n').
    let incomplete_prefix = r#"{"step_index":4,"type":"PLANNER_RESPONSE","status":"DONE""#;
    {
        let mut f = std::fs::File::create(&transcript).expect("create transcript");
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 1,
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "content": "<SYSTEM_MESSAGE>Task id \"conv_utf8/task-1\" finished with result: ok</SYSTEM_MESSAGE>"
            })
        )
        .expect("step 1");
        f.write_all(b"{\"step_index\":2,\"type\":\"GENERIC\",\"status\":\"DONE\",\"content\":\"raw \xff\xfe binary\"}\n")
            .expect("step 2 invalid utf8 json");
        f.write_all(b"\xff\xfe\xfd not valid json or utf8\n")
            .expect("binary garbage line");
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 3,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "Recovered cleanly after non-UTF-8 bytes."
            })
        )
        .expect("step 3");
        f.write_all(incomplete_prefix.as_bytes())
            .expect("incomplete trailing line");
    }

    let expected_offset_before_incomplete =
        std::fs::metadata(&transcript).expect("meta").len() - incomplete_prefix.len() as u64;

    let mut monitor = AgyTranscriptMonitor::from_brain_dir_with_session(tmp.clone(), "conv_utf8");
    let steps = monitor.poll_post_turn_wakeup_async().await;
    assert!(
        steps.iter().any(|s| matches!(
            s,
            WakeupStep::Message { text, .. } if text.contains("Recovered cleanly after non-UTF-8 bytes")
        )),
        "invalid UTF-8 bytes must NEVER permanently brick transcript reading: {steps:?}"
    );
    assert_eq!(
        monitor.byte_offset, expected_offset_before_incomplete,
        "byte_offset must advance past invalid UTF-8 lines while stopping strictly before incomplete trailing line"
    );

    // Finish writing the incomplete trailing line and verify it parses on the next poll.
    {
        let mut f = std::fs::OpenOptions::new()
            .append(true)
            .open(&transcript)
            .expect("open append");
        writeln!(f, ",\"content\":\"Completed trailing line.\"}}").expect("complete step 4");
        // Re-enter wakeup context so step 4 emits a message.
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 5,
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "content": "<SYSTEM_MESSAGE>Task id \"conv_utf8/task-2\" finished with result: ok</SYSTEM_MESSAGE>"
            })
        )
        .expect("step 5");
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 6,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "Trailing follow-up delivered."
            })
        )
        .expect("step 6");
    }

    let steps2 = monitor.poll_post_turn_wakeup_async().await;
    assert!(
        steps2.iter().any(|s| matches!(
            s,
            WakeupStep::Message { text, .. } if text.contains("Trailing follow-up delivered")
        )),
        "subsequent lines after completed trailing line must parse cleanly: {steps2:?}"
    );
    assert_eq!(
        monitor.byte_offset,
        std::fs::metadata(&transcript).expect("meta2").len()
    );

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn agy_transcript_monitor_avoids_quadratic_reparse_on_unchanged_running_planner() {
    use std::io::Write;

    let tmp = std::env::temp_dir().join(format!(
        "orbit_agy_deferred_cache_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let logs_dir = tmp.join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("create logs dir");
    let transcript = logs_dir.join("transcript_full.jsonl");

    let step1 = json!({
        "step_index": 1,
        "type": "SYSTEM_MESSAGE",
        "status": "DONE",
        "content": "<SYSTEM_MESSAGE>Task id \"conv_q/task-1\" finished with result: ok</SYSTEM_MESSAGE>"
    });
    let step2_running = json!({
        "step_index": 2,
        "type": "PLANNER_RESPONSE",
        "status": "RUNNING",
        "thinking": "Evaluating multi-file changes..."
    });
    {
        let mut f = std::fs::File::create(&transcript).expect("create transcript");
        writeln!(f, "{step1}").expect("w1");
        writeln!(f, "{step2_running}").expect("w2");
    }

    let mut monitor = AgyTranscriptMonitor::from_brain_dir_with_session(tmp.clone(), "conv_q");
    let steps1 = monitor.poll_post_turn_wakeup_async().await;
    assert!(
        steps1
            .iter()
            .any(|s| matches!(s, WakeupStep::Thinking { .. })),
        "initial RUNNING planner response must emit thinking"
    );
    assert!(monitor.has_in_progress_planner);
    let parses_after_first = monitor.json_parse_count;
    assert_eq!(parses_after_first, 2);

    // Repeated polls while the file is unchanged MUST NOT re-read or re-parse JSON.
    for _ in 0..25 {
        let extra = monitor.poll_post_turn_wakeup_async().await;
        assert!(extra.is_empty());
        assert!(monitor.has_in_progress_planner);
    }
    assert_eq!(
        monitor.json_parse_count, parses_after_first,
        "unchanged RUNNING PLANNER_RESPONSE must perform zero redundant JSON re-parses"
    );

    // Rewrite step 2 to DONE -> must detect length/mtime change and settle cleanly.
    let step2_done = json!({
        "step_index": 2,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "thinking": "Evaluating multi-file changes... done.",
        "content": "Finished evaluating."
    });
    {
        let mut f = std::fs::File::create(&transcript).expect("rewrite transcript");
        writeln!(f, "{step1}").expect("w1");
        writeln!(f, "{step2_done}").expect("w2 done");
    }
    let steps2 = monitor.poll_post_turn_wakeup_async().await;
    assert!(steps2.iter().any(|s| matches!(
        s,
        WakeupStep::Message { text, .. } if text == "Finished evaluating."
    )));
    assert!(steps2.iter().any(|s| matches!(s, WakeupStep::Settled)));
    assert_eq!(
        monitor.byte_offset,
        std::fs::metadata(&transcript).expect("meta").len()
    );

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn agy_transcript_monitor_streaming_reset_skips_seen_steps_without_dom_reparse() {
    use std::io::Write;

    let tmp = std::env::temp_dir().join(format!(
        "orbit_agy_stream_reset_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let logs_dir = tmp.join(".system_generated/logs");
    std::fs::create_dir_all(&logs_dir).expect("create logs dir");
    let transcript = logs_dir.join("transcript_full.jsonl");

    let mut lines: Vec<String> = Vec::new();
    lines.push(
        json!({
            "step_index": 1,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "<SYSTEM_MESSAGE>Task id \"conv_r/task-1\" finished with result: ok</SYSTEM_MESSAGE>"
        })
        .to_string(),
    );
    for idx in 2..=30u64 {
        lines.push(
            json!({
                "step_index": idx,
                "type": "GENERIC",
                "status": "DONE",
                "content": format!("historical step payload {idx} {}", "x".repeat(256))
            })
            .to_string(),
        );
    }
    std::fs::write(&transcript, lines.join("\n") + "\n").expect("seed transcript");

    let mut monitor = AgyTranscriptMonitor::from_brain_dir_with_session(tmp.clone(), "conv_r");
    let _ = monitor.poll_post_turn_wakeup_async().await;
    assert_eq!(monitor.seen_steps.len(), 30);
    let parses_before_reset = monitor.json_parse_count;

    // Shift byte alignment (make line 2 shorter so `byte_offset - 1 != b'\n'`) and append step 31.
    lines[1] = json!({
        "step_index": 2,
        "type": "GENERIC",
        "status": "DONE",
        "content": "short"
    })
    .to_string();
    lines.push(
        json!({
            "step_index": 31,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "Step 31 after streaming reset."
        })
        .to_string(),
    );
    {
        let mut f = std::fs::File::create(&transcript).expect("rewrite");
        for l in &lines {
            writeln!(f, "{l}").expect("write line");
        }
    }

    let steps = monitor.poll_post_turn_wakeup_async().await;
    assert!(steps.iter().any(|s| matches!(
        s,
        WakeupStep::Message { text, .. } if text == "Step 31 after streaming reset."
    )));
    assert_eq!(
        monitor.json_parse_count - parses_before_reset,
        1,
        "streaming reset to byte 0 must skip all 30 already-seen steps without full Value DOM re-parse"
    );

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn agy_poll_undelivered_cancellations_bounded_without_infinite_reemission() {
    let tmp = std::env::temp_dir().join(format!(
        "orbit_agy_undelivered_cap_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let undeliv_dir = tmp.join(".system_generated/messages/undelivered");
    std::fs::create_dir_all(&undeliv_dir).expect("create undelivered dir");

    let mut tracker = BackgroundTaskTracker::default();
    tracker.record_started("conv_cap/task-old".into(), None, None, None);
    tracker.record_started("conv_cap/task-mid".into(), None, None, None);
    tracker.record_started("conv_cap/task-new".into(), None, None, None);

    // Seed 2,060 files (> MAX_SEEN_UNDELIVERED_FILES = 2048) in undelivered/.
    let total_files = MAX_SEEN_UNDELIVERED_FILES + 12;
    for idx in 0..total_files {
        let name = format!("msg_{idx:05}.txt");
        let body = if idx == 0 {
            "priority=MESSAGE_PRIORITY_LOW Task id \"conv_cap/task-old\" was canceled".to_string()
        } else if idx == total_files - 1 {
            "priority=MESSAGE_PRIORITY_LOW Task id \"conv_cap/task-mid\" was canceled".to_string()
        } else {
            format!("priority=MESSAGE_PRIORITY_LOW informational notice {idx}")
        };
        std::fs::write(undeliv_dir.join(name), body).expect("write undelivered file");
    }

    let mut monitor = AgyTranscriptMonitor::from_brain_dir_with_session(tmp.clone(), "conv_cap");

    let first = monitor.poll_undelivered_cancellations_async(&tracker).await;
    assert_eq!(
        first.len(),
        2,
        "initial poll must emit both historical cancellations once"
    );
    assert_eq!(
        monitor.seen_undelivered_files.len(),
        MAX_SEEN_UNDELIVERED_FILES,
        "seen_undelivered_files must stay strictly bounded at MAX_SEEN_UNDELIVERED_FILES"
    );

    // Repeated polls on the same 2,060-file directory MUST NEVER clear and re-emit cancellations!
    for round in 0..5 {
        let repeat = monitor.poll_undelivered_cancellations_async(&tracker).await;
        assert!(
            repeat.is_empty(),
            "poll round {round} must NOT re-emit historical cancellations after exceeding 2,048 cap"
        );
        assert_eq!(
            monitor.seen_undelivered_files.len(),
            MAX_SEEN_UNDELIVERED_FILES
        );
    }

    // A brand-new cancellation arriving later MUST still be detected exactly once.
    std::fs::write(
        undeliv_dir.join("msg_99999_fresh.txt"),
        "priority=MESSAGE_PRIORITY_LOW Task id \"conv_cap/task-new\" was canceled",
    )
    .expect("write fresh cancel");
    let fresh = monitor.poll_undelivered_cancellations_async(&tracker).await;
    assert_eq!(fresh.len(), 1);
    assert_eq!(fresh[0].task_id, "conv_cap/task-new");
    assert!(
        monitor
            .poll_undelivered_cancellations_async(&tracker)
            .await
            .is_empty(),
        "fresh cancellation must not re-emit on subsequent poll"
    );

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn agy_subagent_monitors_and_tool_cache_evict_terminal_entries_boundedly() {
    // Part 1: Bounded `ToolCallCache` enforces hard capacity cap AND evicts immediately on terminal status.
    let mut wakeup_tools = WakeupToolRegistry::default();
    let mut replay_filter = PostWakeupAcpReplayFilter::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState::default();
    let mut tool_cache = crate::driver::ToolCallCache::new(4);
    let mut subagent_monitors: HashMap<String, AgySubagentMonitorEntry> = HashMap::new();
    let mut last_ask_question_raw = None;
    let (evt_tx, _evt_rx) = mpsc::channel(64);

    for i in 0..6 {
        let update = json!({
            "sessionUpdate": "tool_call",
            "toolCallId": format!("call_run_{i}"),
            "status": "in_progress",
            "kind": "read",
            "title": format!("Read file {i}"),
            "rawInput": { "Path": format!("/repo/file_{i}.rs") }
        });
        let _ = handle_acp_session_update(
            "ag_1",
            "sess_1",
            &update,
            false,
            &mut wakeup_tools,
            &mut replay_filter,
            &mut bg_tracker,
            &mut seg_state,
            &mut tool_cache,
            &mut subagent_monitors,
            &mut last_ask_question_raw,
            &evt_tx,
        )
        .await;
    }
    assert_eq!(
        tool_cache.len(),
        4,
        "ToolCallCache must enforce its hard cap across in-flight tool calls"
    );
    assert!(tool_cache.get("call_run_5").is_some());

    // Terminal Completed and Failed tool updates MUST evict their entries immediately via `.complete()`.
    let complete_update = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": "call_run_5",
        "status": "completed",
        "kind": "read",
        "title": "Read file 5"
    });
    let _ = handle_acp_session_update(
        "ag_1",
        "sess_1",
        &complete_update,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_question_raw,
        &evt_tx,
    )
    .await;
    assert!(
        tool_cache.get("call_run_5").is_none(),
        "completed tool call must be evicted from ToolCallCache"
    );
    assert_eq!(tool_cache.len(), 3);

    let fail_update = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": "call_run_4",
        "status": "failed",
        "kind": "read",
        "title": "Read file 4"
    });
    let _ = handle_acp_session_update(
        "ag_1",
        "sess_1",
        &fail_update,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_question_raw,
        &evt_tx,
    )
    .await;
    assert!(
        tool_cache.get("call_run_4").is_none(),
        "failed tool call must be evicted from ToolCallCache"
    );
    assert_eq!(tool_cache.len(), 2);

    // Part 2: Bounded `subagent_monitors` eviction bounds terminal count and reaps idle terminal
    // entries while NEVER evicting active Running or settle_deferred subagents.
    let tmp = std::env::temp_dir().join(format!(
        "orbit_agy_subagent_evict_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let base_inst = Instant::now();
    let now_utc = Utc::now();
    let make_entry = |id: &str, status: ProviderSubagentStatus, settled_at: Option<Instant>| {
        let desc = ProviderSubagentDescriptor {
            subagent_id: id.to_string(),
            parent_agent_id: "ag_1".into(),
            parent_subagent_id: None,
            title: id.to_string(),
            subtitle: None,
            model: None,
            status,
            created_at: now_utc,
            updated_at: now_utc,
        };
        let mon = AgyTranscriptMonitor::from_brain_dir_subagent(tmp.join(id), id);
        let mut entry = AgySubagentMonitorEntry::new(desc, mon);
        entry.terminal_since = settled_at;
        entry
    };

    // 40 terminal subagents + 2 Running + 1 settle_deferred
    for i in 0..40usize {
        let id = format!("sub_term_{i:02}");
        let status = match i % 3 {
            0 => ProviderSubagentStatus::Completed,
            1 => ProviderSubagentStatus::Failed,
            _ => ProviderSubagentStatus::Canceled,
        };
        subagent_monitors.insert(
            id.clone(),
            make_entry(
                &id,
                status,
                Some(base_inst + Duration::from_millis(i as u64)),
            ),
        );
    }
    subagent_monitors.insert(
        "sub_running_1".into(),
        make_entry("sub_running_1", ProviderSubagentStatus::Running, None),
    );
    subagent_monitors.insert(
        "sub_running_2".into(),
        make_entry("sub_running_2", ProviderSubagentStatus::Running, None),
    );
    let mut deferred_entry = make_entry(
        "sub_deferred",
        ProviderSubagentStatus::Completed,
        Some(base_inst),
    );
    deferred_entry.settle_deferred = true;
    subagent_monitors.insert("sub_deferred".into(), deferred_entry);

    // Cap enforcement: 40 terminal -> evicted down to MAX_TERMINAL_SUBAGENT_MONITORS (32), oldest 8 dropped.
    let check_now = base_inst + Duration::from_secs(10);
    let evicted_cap = prune_terminal_subagent_monitors(
        &mut subagent_monitors,
        check_now,
        MAX_TERMINAL_SUBAGENT_MONITORS,
        TERMINAL_SUBAGENT_IDLE_TTL,
    );
    assert_eq!(evicted_cap, 40 - MAX_TERMINAL_SUBAGENT_MONITORS);
    assert_eq!(subagent_monitors.len(), MAX_TERMINAL_SUBAGENT_MONITORS + 3);
    assert!(subagent_monitors.contains_key("sub_running_1"));
    assert!(subagent_monitors.contains_key("sub_running_2"));
    assert!(subagent_monitors.contains_key("sub_deferred"));
    assert!(!subagent_monitors.contains_key("sub_term_00"));
    assert!(subagent_monitors.contains_key("sub_term_39"));

    // Idle TTL expiration: once past TERMINAL_SUBAGENT_IDLE_TTL, ALL settled terminal subagents are evicted!
    let expired_now = base_inst + TERMINAL_SUBAGENT_IDLE_TTL + Duration::from_secs(5);
    let evicted_ttl = prune_terminal_subagent_monitors(
        &mut subagent_monitors,
        expired_now,
        MAX_TERMINAL_SUBAGENT_MONITORS,
        TERMINAL_SUBAGENT_IDLE_TTL,
    );
    assert_eq!(evicted_ttl, MAX_TERMINAL_SUBAGENT_MONITORS);
    assert_eq!(subagent_monitors.len(), 3);
    assert!(subagent_monitors.contains_key("sub_running_1"));
    assert!(subagent_monitors.contains_key("sub_running_2"));
    assert!(subagent_monitors.contains_key("sub_deferred"));
}

#[test]
fn agy_model_lacks_effort_is_protocol_driven_for_orchestrator() {
    let legacy_available: HashSet<String> = [
        "gemini-4-neon-high",
        "gemini-pro-orchestrator-neon",
        "gpt-oss-120b-medium",
    ]
    .into_iter()
    .map(ToOwned::to_owned)
    .collect();
    assert!(agy_model_lacks_effort(
        "gemini-pro-orchestrator-neon",
        &legacy_available
    ));
    assert!(agy_model_lacks_effort(
        "gpt-oss-120b-medium",
        &legacy_available
    ));
    assert!(!agy_model_lacks_effort("gemini-4-neon", &legacy_available));

    // Once `agy acp` advertises suffixed Orchestrator variants, effort resolves automatically.
    let future_available: HashSet<String> = [
        "gemini-pro-orchestrator-neon",
        "gemini-pro-orchestrator-neon-medium",
        "gemini-pro-orchestrator-neon-high",
        "gemini-pro-orchestrator-neon-xhigh",
    ]
    .into_iter()
    .map(ToOwned::to_owned)
    .collect();
    assert!(!agy_model_lacks_effort(
        "gemini-pro-orchestrator-neon",
        &future_available
    ));
    let canonical: HashSet<String> = ["gemini-pro-orchestrator-neon"]
        .into_iter()
        .map(ToOwned::to_owned)
        .collect();
    assert_eq!(
        resolve_agy_wire_model_id(
            "gemini-pro-orchestrator-neon",
            Some(ReasoningEffort::Xhigh),
            &future_available,
            &canonical,
        ),
        "gemini-pro-orchestrator-neon-xhigh"
    );

    // Pre-probe empty available_ids still falls back safely to static slug heuristics.
    let empty: HashSet<String> = HashSet::new();
    assert!(agy_model_lacks_effort(
        "gemini-pro-orchestrator-neon",
        &empty
    ));
}

#[tokio::test]
async fn live_checkpoint_probe_detects_in_progress_db_checkpoint_and_dedups() {
    let tmp = std::env::temp_dir().join(format!(
        "orbit_agy_db_ckpt_{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let conv_dir = tmp.join("conversations");
    std::fs::create_dir_all(&conv_dir).expect("mkdir conv_dir");
    let sess_id = "sess_ckpt_probe";

    let mut probe = AgyLiveCheckpointProbe::new(&tmp, sess_id);
    // Missing DB returns None cleanly.
    assert_eq!(probe.poll_new_in_progress_checkpoint_async(0).await, None);

    let db_path = conv_dir.join(format!("{sess_id}.db"));
    let conn = rusqlite::Connection::open(&db_path).expect("open temp sqlite");
    conn.pragma_update(None, "journal_mode", "WAL")
        .expect("set WAL");
    conn.execute_batch(
        "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL, status INTEGER NOT NULL);",
    )
    .expect("create steps table");

    // Insert in-progress CHECKPOINT (step_type=23, status=2 RUNNING).
    conn.execute(
        "INSERT INTO steps (idx, step_type, status) VALUES (10, 23, 2)",
        [],
    )
    .expect("insert RUNNING checkpoint");
    assert_eq!(
        probe.poll_new_in_progress_checkpoint_async(0).await,
        Some(10)
    );
    // Second poll with identical DB/WAL state and already-emitted step must return None.
    assert_eq!(probe.poll_new_in_progress_checkpoint_async(0).await, None);

    // Updating the same row to DONE (status=3) yields None.
    conn.execute("UPDATE steps SET status = 3 WHERE idx = 10", [])
        .expect("update DONE checkpoint");
    assert_eq!(probe.poll_new_in_progress_checkpoint_async(0).await, None);

    // Row already covered by `max_seen_step` yields None even if GENERATING (status=8).
    conn.execute(
        "INSERT INTO steps (idx, step_type, status) VALUES (20, 23, 8)",
        [],
    )
    .expect("insert <= max_seen checkpoint");
    assert_eq!(probe.poll_new_in_progress_checkpoint_async(20).await, None);

    // New row above `max_seen_step` with GENERATING (status=8) returns Some(25).
    conn.execute(
        "INSERT INTO steps (idx, step_type, status) VALUES (25, 23, 8)",
        [],
    )
    .expect("insert new GENERATING checkpoint");
    assert_eq!(
        probe.poll_new_in_progress_checkpoint_async(20).await,
        Some(25)
    );

    drop(conn);
    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn transcript_monitor_emits_compaction_live_on_in_progress_checkpoint_then_compacted_on_done() {
    let tmp = std::env::temp_dir().join(format!(
        "orbit_agy_ckpt_live_done_{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let logs = tmp.join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("mkdir logs");
    let transcript = logs.join("transcript_full.jsonl");

    // 1. Write CHECKPOINT in RUNNING state
    std::fs::write(
        &transcript,
        format!(
            "{}\n",
            json!({
                "step_index": 30,
                "type": "CHECKPOINT",
                "status": "RUNNING"
            })
        ),
    )
    .expect("write RUNNING checkpoint");

    // Foreground silent mode emits BgTaskDelta::Compacting
    let mut fg_mon = AgyTranscriptMonitor::from_brain_dir_with_session(tmp.clone(), "sess_fg_live");
    let fg_deltas_1 = fg_mon.poll_foreground_bg_deltas();
    assert!(
        fg_deltas_1
            .iter()
            .any(|d| matches!(d, BgTaskDelta::Compacting { step_idx: 30 })),
        "foreground monitor must emit BgTaskDelta::Compacting on RUNNING checkpoint, got {fg_deltas_1:?}"
    );
    // Repeated poll while unchanged must NOT duplicate BgTaskDelta::Compacting
    assert!(fg_mon.poll_foreground_bg_deltas().is_empty());

    // Post-turn wakeup mode emits WakeupStep::Notice { level: "compaction_live" }
    let mut wake_mon = AgyTranscriptMonitor::from_brain_dir_subagent(tmp.clone(), "sess_wake_live");
    let wake_steps_1 = wake_mon.poll_post_turn_wakeup();
    assert!(wake_steps_1.iter().any(|s| matches!(
        s,
        WakeupStep::Notice { level, message, .. }
            if level == "compaction_live" && message == "Compacting context…"
    )));
    assert!(wake_mon.poll_post_turn_wakeup().is_empty());

    // 2. Rewrite CHECKPOINT to DONE with token counts
    std::fs::write(
        &transcript,
        format!(
            "{}\n",
            json!({
                "step_index": 30,
                "type": "CHECKPOINT",
                "status": "DONE",
                "input_tokens": 1200,
                "output_tokens": 350,
                "cache_read_tokens": 400
            })
        ),
    )
    .expect("rewrite DONE checkpoint");

    let fg_deltas_2 = fg_mon.poll_foreground_bg_deltas();
    assert!(
        fg_deltas_2
            .iter()
            .any(|d| matches!(d, BgTaskDelta::Compacted { manual: false }))
    );
    let fg_usage = fg_mon.pending_usage.clone();
    assert_eq!(fg_usage.input_tokens, 1200);
    assert_eq!(fg_usage.output_tokens, 350);
    assert_eq!(fg_usage.cache_read_tokens, 400);

    let wake_steps_2 = wake_mon.poll_post_turn_wakeup();
    assert!(wake_steps_2.iter().any(|s| matches!(
        s,
        WakeupStep::Notice { level, message, .. }
            if level == "compaction" && message == "Context compacted automatically"
    )));

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn failed_short_schedule_never_hijacked_by_later_long_timer_and_enters_waiting_for_timer() {
    // Exact reproduction of production incident `ag_67f4dcc428ef48d3b2808176a3d1af4f`:
    // 1. A prior `schedule(DurationSeconds=30)` call FAILED ("Wait cancelled").
    // 2. Later in the SAME turn, a new 40-minute `schedule(DurationSeconds=2400)` creates
    //    `task-776` in `transcript_full.jsonl` 44ms BEFORE ACP delivers `call_40m`.
    // 3. `task-776` MUST NOT hijack `call_30s` (Failed & mismatched duration); instead it must
    //    defer into `pending_unbound` and bind onto `call_40m` when ACP delivers `call_40m`,
    //    leaving ZERO open non-bg tools so `foreground_bg_wait` enters Waiting(timers=1) cleanly!
    let sess_id = "sess_sched_hijack";
    let mut wakeup_tools = WakeupToolRegistry::default();
    wakeup_tools.begin_turn();
    let mut replay_filter = PostWakeupAcpReplayFilter::default();
    let mut bg_tracker = BackgroundTaskTracker::default();
    let mut seg_state = AgyStreamSegmentState {
        turn_tag: "t1".into(),
        ..AgyStreamSegmentState::default()
    };
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut subagent_monitors = HashMap::new();
    let mut last_ask_raw = None;
    let (evt_tx, mut evt_rx) = mpsc::channel(32);

    // Step 1: 30s schedule starts and immediately fails ("Wait cancelled").
    let call_30s_start = json!({
        "sessionUpdate": "tool_call",
        "toolCallId": "call_30s_failed",
        "title": "Run schedule",
        "kind": "other",
        "status": "in_progress",
        "rawInput": { "DurationSeconds": 30, "Prompt": "short check" }
    });
    let _ = handle_acp_session_update(
        "ag_inc",
        sess_id,
        &call_30s_start,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    let call_30s_fail = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": "call_30s_failed",
        "title": "Run schedule",
        "status": "failed",
        "rawOutput": { "error": "Wait cancelled" }
    });
    let _ = handle_acp_session_update(
        "ag_inc",
        sess_id,
        &call_30s_fail,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;

    // Direct registry guard: mark_background_task MUST refuse to resurrect Failed call_30s_failed.
    assert!(
        wakeup_tools
            .mark_background_task(
                "call_30s_failed",
                BackgroundTaskInfo {
                    task_id: Some(format!("{sess_id}/task-776")),
                    label: Some("Timer: 40m, Prompt: 40m watchdog".into()),
                    log_path: None,
                },
            )
            .is_none(),
        "mark_background_task must NEVER resurrect a Failed tool call"
    );

    // Step 2: Transcript delivers 40m `task-776` BEFORE ACP delivers `call_40m`.
    let spec_40m = NormalizedScheduleSpec {
        kind: ScheduleTimerKind::OneShot(2400),
        prompt: Some("40m watchdog".into()),
        timer_condition: None,
    };
    apply_foreground_bg_deltas_with_mode(
        "ag_inc",
        vec![BgTaskDelta::Started {
            task_id: format!("{sess_id}/task-776"),
            call_id: None,
            description: Some("Timer: 40m, Prompt: 40m watchdog".into()),
            log_path: None,
            expires_at: Some(Utc::now() + chrono::Duration::minutes(40)),
            created_at: Some(Utc::now()),
            is_recurring: false,
            command: None,
            schedule_spec: Some(spec_40m),
        }],
        false,
        false,
        true,
        &mut wakeup_tools,
        &mut bg_tracker,
        &mut tool_cache,
        &mut subagent_monitors,
        &evt_tx,
    )
    .await;

    assert_ne!(
        bg_tracker.call_id_for(&format!("{sess_id}/task-776")),
        Some("call_30s_failed"),
        "40m timer task-776 must NEVER hijack prior Failed 30s schedule call_30s_failed"
    );
    assert!(
        bg_tracker.next_unbound_synth_instant().is_some(),
        "40m timer must wait in pending_unbound for ACP call_40m"
    );

    // Step 3: 44ms later ACP delivers `call_40m` (in_progress, then completed dispatch ack).
    let call_40m_start = json!({
        "sessionUpdate": "tool_call",
        "toolCallId": "call_40m",
        "title": "Run schedule",
        "kind": "other",
        "status": "in_progress",
        "rawInput": { "DurationSeconds": 2400, "Prompt": "40m watchdog" }
    });
    let _ = handle_acp_session_update(
        "ag_inc",
        sess_id,
        &call_40m_start,
        false,
        &mut wakeup_tools,
        &mut replay_filter,
        &mut bg_tracker,
        &mut seg_state,
        &mut tool_cache,
        &mut subagent_monitors,
        &mut last_ask_raw,
        &evt_tx,
    )
    .await;
    while evt_rx.try_recv().is_ok() {}

    assert_eq!(
        bg_tracker.call_id_for(&format!("{sess_id}/task-776")),
        Some("call_40m"),
        "ACP call_40m must bind cleanly onto pending_unbound task-776"
    );
    assert!(
        !wakeup_tools.has_open_non_bg_tools(&bg_tracker.active_call_ids()),
        "zero leaked open non-bg tools after binding call_40m"
    );
    assert_eq!(
        bg_tracker.blocking_waiting_summary(),
        AgentWaitingSummary {
            timers: 1,
            ..Default::default()
        }
    );
}

#[test]
fn stale_open_non_bg_tool_after_planner_done_triggers_liveness_guard() {
    let dir = std::env::temp_dir().join(format!(
        "orbit_stale_open_tool_guard_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let sess_id = "sess_stale_guard";
    let logs = dir
        .join("brain")
        .join(sess_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&logs).expect("mkdir logs");
    let tx_path = logs.join("transcript_full.jsonl");
    std::fs::write(
        &tx_path,
        format!(
            "{}\n",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "Watchdog armed."
            })
        ),
    )
    .expect("write planner done");

    let mut mon =
        AgyTranscriptMonitor::from_brain_dir_with_session(dir.join("brain").join(sess_id), sess_id);
    let _ = mon.poll_foreground_bg_deltas();
    let t0 = Instant::now();
    // With an orphaned open non-bg tool, normal 1.5s settle does NOT fire immediately...
    assert!(!mon.foreground_bg_wait_ready(
        t0 + FOREGROUND_BG_WAIT_SETTLE_GRACE + Duration::from_millis(100),
        None,
        true,
    ));
    assert!(!mon.foreground_bg_wait_stale_open_tools_ready(
        t0 + FOREGROUND_BG_WAIT_SETTLE_GRACE + Duration::from_millis(100),
        None,
    ));
    // ...but after the 8s quiet liveness window with zero transcript/ACP activity, it MUST fire!
    assert!(mon.foreground_bg_wait_stale_open_tools_ready(
        t0 + FOREGROUND_BG_WAIT_STALE_OPEN_TOOL_GRACE + Duration::from_millis(100),
        None,
    ));
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn native_subagent_wait_enters_waiting_for_subagent_and_dispatches_prompts() {
    // Exact reproduction of twin production incident `ag_07679a82cfcc452b8f7473385ed65ba2`:
    // Parent spawns a native Antigravity `invoke_subagent` (ZERO background shell/timer tasks),
    // writes PLANNER_RESPONSE(DONE), while ACP keeps `session/prompt` RPC open waiting on the
    // subagent. Parent MUST enter `AgentStatus::Waiting { waiting_on: { subagents: 1 } }`,
    // finalize its prose, and immediately dispatch an incoming prompt without blocking.
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::Arc;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let sock_path = std::env::temp_dir().join(format!("o_agy_subwait_{short_id}.sock"));
    let agy_data = std::env::temp_dir().join(format!("o_agy_subwait_data_{short_id}"));
    let sess_id = format!("sess_subwait_{short_id}");
    let sub_id = format!("sub_child_{short_id}");
    let parent_logs = agy_data
        .join("brain")
        .join(&sess_id)
        .join(".system_generated/logs");
    let sub_logs = agy_data
        .join("brain")
        .join(&sub_id)
        .join(".system_generated/logs");
    std::fs::create_dir_all(&parent_logs).expect("mkdir parent logs");
    std::fs::create_dir_all(&sub_logs).expect("mkdir sub logs");
    std::fs::write(sub_logs.join("transcript_full.jsonl"), "").expect("create sub tx");
    let parent_tx = parent_logs.join("transcript_full.jsonl");

    let listener = ShimListener::bind(&sock_path).await.expect("bind shim");
    let sess_for_srv = sess_id.clone();
    let sub_for_srv = sub_id.clone();
    let parent_tx_srv = parent_tx.clone();
    let prompts_seen: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let prompts_srv = prompts_seen.clone();

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (read_half, mut write_half) = stream.into_split();
        let mut reader = BufReader::new(read_half);
        let mut line = String::new();
        let mut seq = 1u64;

        let send_frame = |frame: &ShimFrame| {
            let mut s = serde_json::to_string(frame).expect("serialize frame");
            s.push('\n');
            s
        };
        let write_out = async |w: &mut ShimWriteHalf, seq: &mut u64, v: Value| {
            let cur = *seq;
            *seq += 1;
            let s = send_frame(&ShimFrame::StdoutLine {
                seq: Some(cur),
                line: v.to_string(),
            });
            w.write_all(s.as_bytes()).await.expect("write frame");
        };

        let mut turn1_req_id: Option<Value> = None;
        loop {
            line.clear();
            let n = reader.read_line(&mut line).await.expect("read line");
            if n == 0 {
                break;
            }
            let Ok(frame) = serde_json::from_str::<ShimFrame>(line.trim()) else {
                continue;
            };
            match frame {
                ShimFrame::Attach { .. } => {
                    let ack = send_frame(&ShimFrame::AttachAck {
                        latest_seq: 0,
                        earliest_buffered_seq: 0,
                        dispatched_prompts: vec![],
                        prompt_tracking: false,
                        tracking_truncated: false,
                        evicted_through_seq: None,
                        write_stdin_ack_supported: false,
                        write_idempotency_supported: false,
                        shim_instance_id: Some("inst_subwait".into()),
                        exit_ledger_path: None,
                        dispatched_control_ids: vec![],
                        control_tracking: false,
                    });
                    write_half
                        .write_all(ack.as_bytes())
                        .await
                        .expect("write attach ack");
                }
                ShimFrame::WriteStdin { line: data, .. } => {
                    let Ok(msg) = serde_json::from_str::<Value>(&data) else {
                        continue;
                    };
                    let id = msg.get("id").cloned();
                    let method = msg.get("method").and_then(|m| m.as_str()).unwrap_or("");
                    match method {
                        "initialize" => {
                            write_out(
                                &mut write_half,
                                &mut seq,
                                json!({ "jsonrpc": "2.0", "id": id, "result": { "protocolVersion": 1 } }),
                            )
                            .await;
                        }
                        "session/new" | "session/load" => {
                            write_out(
                                &mut write_half,
                                &mut seq,
                                json!({ "jsonrpc": "2.0", "id": id, "result": { "sessionId": sess_for_srv } }),
                            )
                            .await;
                        }
                        "session/prompt" => {
                            let text = msg
                                .pointer("/params/prompt/0/text")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string();
                            prompts_srv.lock().await.push(text.clone());
                            if turn1_req_id.is_none() {
                                turn1_req_id = id;
                                // Emit invoke_subagent tool call & parent's initial reply, then
                                // keep turn1 RPC open (just like real `agy acp` waiting on subagent).
                                write_out(
                                    &mut write_half,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": sess_for_srv,
                                            "update": {
                                                "sessionUpdate": "tool_call",
                                                "toolCallId": "call_sub_1",
                                                "title": "Invoke subagent",
                                                "kind": "other",
                                                "status": "completed",
                                                "rawInput": { "Role": "Worker", "TypeName": "self", "Prompt": "do work" },
                                                "rawOutput": { "conversationId": sub_for_srv }
                                            }
                                        }
                                    }),
                                )
                                .await;
                                write_out(
                                    &mut write_half,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": sess_for_srv,
                                            "update": {
                                                "sessionUpdate": "agent_message_chunk",
                                                "content": { "type": "text", "text": "Dispatched worker, waiting for report." }
                                            }
                                        }
                                    }),
                                )
                                .await;
                                std::fs::write(
                                    &parent_tx_srv,
                                    format!(
                                        "{}\n{}\n",
                                        json!({
                                            "step_index": 1,
                                            "type": "PLANNER_RESPONSE",
                                            "status": "DONE",
                                            "tool_calls": [{
                                                "id": "call_sub_1",
                                                "name": "invoke_subagent",
                                                "args": { "Role": "Worker", "TypeName": "self", "Prompt": "do work" }
                                            }]
                                        }),
                                        json!({
                                            "step_index": 2,
                                            "type": "PLANNER_RESPONSE",
                                            "status": "DONE",
                                            "content": "Dispatched worker, waiting for report."
                                        })
                                    ),
                                )
                                .expect("write parent tx");
                            } else {
                                // Concurrent peer message delivered while waiting on subagent!
                                write_out(
                                    &mut write_half,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": sess_for_srv,
                                            "update": {
                                                "sessionUpdate": "agent_message_chunk",
                                                "content": { "type": "text", "text": "PEER_DELIVERED_OK" }
                                            }
                                        }
                                    }),
                                )
                                .await;
                                write_out(
                                    &mut write_half,
                                    &mut seq,
                                    json!({ "jsonrpc": "2.0", "id": id, "result": { "stopReason": "end_turn" } }),
                                )
                                .await;
                            }
                        }
                        _ => {
                            if id.is_some() {
                                write_out(
                                    &mut write_half,
                                    &mut seq,
                                    json!({ "jsonrpc": "2.0", "id": id, "result": {} }),
                                )
                                .await;
                            }
                        }
                    }
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::connect_existing_shim_after(&sock_path, None)
        .await
        .expect("connect shim");
    let (cmd_tx, cmd_rx) = mpsc::channel(32);
    let (evt_tx, mut evt_rx) = mpsc::channel(128);
    let mut extra_env = HashMap::new();
    extra_env.insert(
        "ANTIGRAVITY_EXECUTABLE_DATA_DIR".to_string(),
        agy_data.to_string_lossy().to_string(),
    );
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_subwait".into(),
        provider: ProviderKind::Antigravity,
        orbit_exe: PathBuf::from("/bin/true"),
        executable: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: None,
        effort: Some(ReasoningEffort::High),
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env,
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(std::sync::atomic::AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: HashSet::new(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    let actor = tokio::spawn(run_agy_actor(cfg, shim, false, cmd_rx, evt_tx));

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "Spawn worker".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Human,
            message_ids: vec!["m1".into()],
            message_id: Some("m1".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send t1");

    let mut finalized_initial = false;
    let mut saw_waiting_subagent = false;
    while !(finalized_initial && saw_waiting_subagent) {
        let ev = tokio::time::timeout(Duration::from_secs(6), evt_rx.recv())
            .await
            .expect("waiting for subagent timeout")
            .expect("ev");
        match ev {
            DriverEvent::AssistantText {
                text,
                streaming: false,
                ..
            } if text.contains("Dispatched worker") => {
                finalized_initial = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Waiting { waiting_on, .. })
                if waiting_on.subagents == 1
                    && waiting_on.timers == 0
                    && waiting_on.background_tasks == 0 =>
            {
                saw_waiting_subagent = true;
            }
            _ => {}
        }
    }

    // Send a peer Queue message while waiting on the native subagent -> must dispatch immediately!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_peer".into(),
            prompt: "Peer handoff message".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["m_peer".into()],
            message_id: Some("m_peer".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send peer");

    let mut saw_peer_reply = false;
    let mut saw_back_to_waiting_subagent = false;
    while !(saw_peer_reply && saw_back_to_waiting_subagent) {
        let ev = tokio::time::timeout(Duration::from_secs(6), evt_rx.recv())
            .await
            .expect("peer reply timeout")
            .expect("ev");
        match ev {
            DriverEvent::AssistantText {
                text,
                streaming: false,
                ..
            } if text.contains("PEER_DELIVERED_OK") => {
                saw_peer_reply = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Waiting { waiting_on, .. })
                if saw_peer_reply
                    && waiting_on.subagents == 1
                    && waiting_on.background_tasks == 0 =>
            {
                saw_back_to_waiting_subagent = true;
            }
            _ => {}
        }
    }

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = actor.await;
    server.abort();
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_dir_all(&agy_data);
}

#[cfg(unix)]
#[tokio::test]
async fn isolated_agy_login_status_and_quota_support_unified_and_legacy_file_tokens() {
    let home = std::env::temp_dir().join(format!("orbit_agy_slot_{}", uuid::Uuid::new_v4()));
    let data = home.join(".gemini/antigravity-cli");
    std::fs::create_dir_all(&data).expect("create slot");
    let exe = home.join("agy");
    #[cfg(target_os = "linux")]
    let dbus_check = r#"test "$DBUS_SESSION_BUS_ADDRESS" = unix:path=/dev/null"#;
    #[cfg(not(target_os = "linux"))]
    let dbus_check = "true";
    let script = format!(
        r#"#!/bin/sh
set -eu
test "$HOME" = "$(dirname "$0")"
test "$USERPROFILE" = "$HOME"
test "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = 1
test -f "$HOME/.gemini/antigravity-cli/cache/antigravity-keyring-unavailable"
{dbus_check}
flag="$HOME/.gemini/antigravity-cli/antigravity-oauth-token-unified-session"
unified="$HOME/.gemini/antigravity-cli/antigravity-oauth-token-unified"
if test "$1" = login && test "${{2:-}}" = --status; then
    test -f "$flag"
    test -f "$unified"
    echo 'Signed in as second@example.com (Google OAuth).'
elif test "$1" = login; then
    touch "$flag"
    printf '%s' '{{"auth_method":"consumer","id_token_email":"second@example.com","token":{{"refresh_token":"r1"}}}}' > "$unified"
elif test "$1" = -p && test "$2" = /usage; then
    test -f "$flag"
    test -f "$unified"
    printf '%s' '{{"status":"SUCCESS","command":{{"data":{{"email":"second@example.com","groups":[{{"name":"Models","buckets":[{{"name":"Flash","remaining_fraction":0.75}}]}}]}}}}}}'
elif test "$1" = -p && test "$2" = /credits; then
    printf '%s' '{{"status":"SUCCESS","command":{{"data":{{}}}}}}'
else
    exit 1
fi
"#
    );
    write_executable_mock_agy_script(&exe, &script);
    assert!(
        !probe_antigravity_login_status(&exe, Some(&home))
            .await
            .logged_in
    );
    let mut login = tokio::process::Command::new(&exe);
    login
        .arg("login")
        .env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/run/user/mock/bus");
    configure_isolated_agy_command(&mut login, &home);
    assert!(login.status().await.expect("login").success());

    // Unified token file ONLY (no legacy `antigravity-oauth-token`) must verify cleanly for both
    // login status and quota probing.
    assert!(!data.join("antigravity-oauth-token").exists());
    assert!(data.join("antigravity-oauth-token-unified").is_file());
    assert!(
        data.join("antigravity-oauth-token-unified-session")
            .is_file()
    );
    let status = probe_antigravity_login_status(&exe, Some(&home)).await;
    assert!(status.logged_in);
    assert_eq!(status.email.as_deref(), Some("second@example.com"));

    let quota = probe_antigravity_quota_in_dir(&exe, &home, "slot_1").await;
    assert_eq!(quota.status, Some(orbit_protocol::QuotaProbeStatus::Ready));
    assert_eq!(quota.account_slot_id.as_deref(), Some("slot_1"));
    assert_eq!(quota.account_label.as_deref(), Some("second@example.com"));
    assert_eq!(quota.windows.len(), 1);
    std::fs::remove_dir_all(home).expect("cleanup");
}

#[cfg(unix)]
#[tokio::test]
async fn isolated_agy_login_recovers_only_with_verified_usage_and_skips_revoked_tokens() {
    let home = std::env::temp_dir().join(format!("orbit_agy_usage_{}", uuid::Uuid::new_v4()));
    let data = home.join(".gemini/antigravity-cli");
    std::fs::create_dir_all(&data).expect("create slot");
    let exe = home.join("agy");
    write_executable_mock_agy_script(
        &exe,
        r#"#!/bin/sh
set -eu
test "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = 1
if test "$1" = login && test "${2:-}" = --status; then
    if test -f "$HOME/status_msg"; then
        cat "$HOME/status_msg" >&2
    fi
    exit 1
fi
test "$1" = -p
test "$2" = /usage
touch "$HOME/usage_called"
cat "$HOME/usage"
"#,
    );
    std::fs::write(data.join("antigravity-oauth-token-unified-session"), b"").expect("flag");
    std::fs::write(
        data.join("antigravity-oauth-token-unified"),
        r#"{"id_token_email":"second@example.com"}"#,
    )
    .expect("fixture");
    for (status, email, expected) in [
        ("ERROR", "second@example.com", false),
        ("SUCCESS", "", false),
        ("SUCCESS", "default@example.com", false),
        ("SUCCESS", "second@example.com", true),
    ] {
        let usage = serde_json::json!({"status":status,"command":{"data":{"email":email}}});
        std::fs::write(home.join("usage"), usage.to_string()).expect("usage");
        let result = probe_antigravity_login_status(&exe, Some(&home)).await;
        assert_eq!(result.logged_in, expected);
        assert_eq!(result.email.as_deref(), expected.then_some(email));
    }

    // Unified token without embedded `id_token_email` still verifies via isolated `/usage`.
    std::fs::write(
        data.join("antigravity-oauth-token-unified"),
        r#"{"auth_method":"consumer","token":{"refresh_token":"1//ref"}}"#,
    )
    .expect("fixture without email");
    let usage =
        serde_json::json!({"status":"SUCCESS","command":{"data":{"email":"second@example.com"}}});
    std::fs::write(home.join("usage"), usage.to_string()).expect("usage");
    let result = probe_antigravity_login_status(&exe, Some(&home)).await;
    assert!(result.logged_in);
    assert_eq!(result.email.as_deref(), Some("second@example.com"));

    // Explicitly expired/revoked `agy login --status` must NOT spawn `/usage` (avoids 18s stall).
    let _ = std::fs::remove_file(home.join("usage_called"));
    std::fs::write(
        home.join("status_msg"),
        "Error: not signed in (saved credentials are expired or revoked); run 'agy login' to sign in\n",
    )
    .expect("status msg");
    let revoked = probe_antigravity_login_status(&exe, Some(&home)).await;
    assert!(!revoked.logged_in);
    assert!(!home.join("usage_called").exists());

    std::fs::remove_dir_all(home).expect("cleanup");
}

#[test]
fn decode_file_uri_and_bg_task_log_parsing_handle_windows_drive_unc_percent_and_quotes() {
    // 1. RFC 8089 Windows drive URIs with percent-encoding and UTF-8
    assert_eq!(
        decode_file_uri_to_path("file:///C:/Users/Alice%20Smith/log.txt").as_deref(),
        Some(r"C:\Users\Alice Smith\log.txt")
    );
    assert_eq!(
        decode_file_uri_to_path("file:///C%3A/Users/%E5%BC%A0%E4%B8%89/task.log").as_deref(),
        Some(r"C:\Users\张三\task.log")
    );
    assert_eq!(
        decode_file_uri_to_path("file://localhost/C:/Users/Alice/log.txt").as_deref(),
        Some(r"C:\Users\Alice\log.txt")
    );
    assert_eq!(
        decode_file_uri_to_path(r"file://C:\Users\Alice\log.txt").as_deref(),
        Some(r"C:\Users\Alice\log.txt")
    );

    // 2. RFC 8089 UNC network shares (2-slash and 4-slash forms)
    assert_eq!(
        decode_file_uri_to_path("file://server/share/dir/log.txt").as_deref(),
        Some(r"\\server\share\dir\log.txt")
    );
    assert_eq!(
        decode_file_uri_to_path("file:////server/share/dir%201/log.txt").as_deref(),
        Some(r"\\server\share\dir 1\log.txt")
    );

    // 3. POSIX URIs remain intact
    assert_eq!(
        decode_file_uri_to_path("file:///tmp/task-1290.log").as_deref(),
        Some("/tmp/task-1290.log")
    );
    assert_eq!(
        decode_file_uri_to_path("file://localhost/tmp/my%20task.log").as_deref(),
        Some("/tmp/my task.log")
    );

    // 4. `extract_log_path_from_text` handles percent-encoded, unencoded spaces, quoted, and UNC
    assert_eq!(
        extract_log_path_from_text(
            "Task logs are available at: file:///C:/Users/Alice%20Smith/log.txt\n"
        )
        .as_deref(),
        Some(r"C:\Users\Alice Smith\log.txt")
    );
    assert_eq!(
        extract_log_path_from_text(
            "Task logs are available at: file:///C:/Users/Alice Smith/log.txt\n"
        )
        .as_deref(),
        Some(r"C:\Users\Alice Smith\log.txt")
    );
    assert_eq!(
        extract_log_path_from_text(
            "Task logs are available at: \"file:///C:/Users/Alice Smith/log.txt\"\n"
        )
        .as_deref(),
        Some(r"C:\Users\Alice Smith\log.txt")
    );
    assert_eq!(
        extract_log_path_from_text("Log: file://fileserver/builds/task%209/out.log.\n").as_deref(),
        Some(r"\\fileserver\builds\task 9\out.log")
    );

    // 5. `parse_bg_task_started` decodes Windows drive `file://` URIs cleanly
    let win_start = "Created At: 2026-12-15T10:00:00Z\r\n\
Tool is running as a background task with task id: sess_win/task-77\r\n\
Task Description: Run Windows build\r\n\
Task logs are available at: file:///C:/Users/Alice%20Smith/task-77.log\r\n";
    let (tid, desc, log) =
        parse_bg_task_started(win_start, "sess_win").expect("parse windows bg task");
    assert_eq!(tid, "sess_win/task-77");
    assert_eq!(desc.as_deref(), Some("Run Windows build"));
    assert_eq!(log.as_deref(), Some(r"C:\Users\Alice Smith\task-77.log"));

    // 6. `read_log_tail` decodes raw `file://` URIs with percent-encoded spaces before reading
    let tmp = std::env::temp_dir().join(format!(
        "orbit agy uri {}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir");
    let log_file = tmp.join("bg task.log");
    std::fs::write(&log_file, "step 1 ok\nstep 2 done\n").expect("write log");
    let log_str = log_file
        .to_string_lossy()
        .replace('\\', "/")
        .replace(' ', "%20");
    let encoded_uri = if log_str.starts_with('/') {
        format!("file://{log_str}")
    } else {
        format!("file:///{log_str}")
    };
    assert!(encoded_uri.starts_with("file://"));
    assert!(encoded_uri.contains("%20"));
    super::transcript::pin_test_log(&log_file).expect("pin log");
    let tail = read_log_tail(Path::new(&encoded_uri), 200).expect("read log tail via file:// URI");
    assert_eq!(tail, "step 1 ok\nstep 2 done");

    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn map_agy_tool_detail_unwraps_split_call_mcp_tool_updates() {
    // Frame 1: execute-shaped wrapper with title only (no rawInput yet).
    let start = map_agy_tool_detail(
        &serde_json::json!({
            "toolCallId": "c1",
            "title": "Run call_mcp_tool",
            "kind": "execute",
            "status": "in_progress"
        }),
        None,
    );
    assert!(matches!(
        &start,
        ToolCallDetail::Shell { command, .. } if command == "Run call_mcp_tool"
    ));

    // Frame 2: omitted title, rawInput + rawOutput for Orbit create_agent.
    let done = map_agy_tool_detail(
        &serde_json::json!({
            "toolCallId": "c1",
            "status": "completed",
            "rawInput": {
                "ServerName": "orbit",
                "ToolName": "create_agent",
                "Arguments": {
                    "provider": "codex",
                    "title": "Codex Subagent",
                    "initial_prompt": "Inspect split ACP update"
                }
            },
            "rawOutput": { "agent_id": "ag_codex_split_1" }
        }),
        Some(&start),
    );
    assert!(matches!(
        done,
        ToolCallDetail::Subagent {
            child_agent_id: Some(ref cid),
            ref role,
            ref prompt_preview,
            provider: Some(ProviderKind::Codex),
            ..
        } if cid == "ag_codex_split_1"
            && role == "Codex Subagent"
            && prompt_preview == "Inspect split ACP update"
    ));

    // Non-launch split update preserving Arguments when follow-up omits Arguments.
    let msg_start = map_agy_tool_detail(
        &serde_json::json!({
            "toolCallId": "c2",
            "title": "Run call_mcp_tool",
            "kind": "execute",
            "status": "in_progress"
        }),
        None,
    );
    let msg_mid = map_agy_tool_detail(
        &serde_json::json!({
            "toolCallId": "c2",
            "status": "in_progress",
            "rawInput": {
                "ServerName": "orbit",
                "ToolName": "send_agent_prompt",
                "Arguments": { "agent_id": "ag_codex_split_1", "prompt": "Verify tests" }
            }
        }),
        Some(&msg_start),
    );
    let msg_done = map_agy_tool_detail(
        &serde_json::json!({
            "toolCallId": "c2",
            "status": "completed",
            "rawInput": {
                "ServerName": "orbit",
                "ToolName": "send_agent_prompt"
            }
        }),
        Some(&msg_mid),
    );
    assert!(matches!(
        msg_done,
        ToolCallDetail::Generic { ref tool_name, ref arguments_json }
            if tool_name == "mcp__orbit__send_agent_prompt"
                && arguments_json.contains("ag_codex_split_1")
                && arguments_json.contains("Verify tests")
    ));
}

#[cfg(unix)]
#[tokio::test]
async fn probe_antigravity_models_in_dir_passes_isolated_gemini_dir_and_env() {
    use std::os::unix::fs::PermissionsExt;

    let tmp_dir = std::env::temp_dir().join(format!(
        "orbit_agy_model_probe_iso_{}",
        uuid::Uuid::new_v4()
    ));
    let slot_dir = tmp_dir.join("slot_2");
    std::fs::create_dir_all(slot_dir.join(".gemini/antigravity-cli")).expect("mkdir slot");
    let args_out = tmp_dir.join("args.txt");
    let env_out = tmp_dir.join("env.txt");
    let mock_agy = tmp_dir.join("mock-agy.sh");
    let script = format!(
        r#"#!/bin/sh
printf '%s\n' "$@" > "{}"
printf 'FORCE=%s\nADC=%s\nKEY=%s\n' "${{AGY_CLI_FORCE_FILE_TOKEN_STORAGE:-}}" "${{AGY_ADC_AUTH:-}}" "${{GEMINI_API_KEY:-}}" > "{}"
while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":1}}}}'
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"sessionId":"probe_iso_1","models":{{"availableModels":[{{"modelId":"gemini-4-neon-high"}}]}},"configOptions":[{{"id":"model","currentValue":"gemini-4-neon","options":[{{"value":"gemini-4-neon","name":"Gemini 4 Neon","description":"Slot model"}}]}},{{"id":"thought_level","currentValue":"high","options":[]}}]}}}}'
      ;;
    *'"method":"session/close"'*)
      break
      ;;
  esac
done
"#,
        args_out.display(),
        env_out.display()
    );
    std::fs::write(&mock_agy, script).expect("write mock");
    std::fs::set_permissions(&mock_agy, std::fs::Permissions::from_mode(0o755))
        .expect("chmod mock");

    let mutex = tokio::sync::Mutex::new(());
    let lock_path = tmp_dir.join("probe.lock");
    let cat = probes::probe_antigravity_models_in_dir_with_config(
        Some(&mock_agy),
        Some(&slot_dir),
        &mutex,
        Some(&lock_path),
        Duration::from_secs(5),
    )
    .await;

    assert_eq!(cat.models.len(), 1);
    assert_eq!(cat.models[0].id, "gemini-4-neon");
    assert_eq!(cat.models[0].description, "Slot model");

    let captured_args = std::fs::read_to_string(&args_out).expect("read args");
    assert!(captured_args.contains("--gemini-dir"));
    assert!(captured_args.contains(&slot_dir.join(".gemini").to_string_lossy().to_string()));
    assert!(captured_args.contains("--app-data-dir"));
    assert!(captured_args.contains("antigravity-cli"));

    let captured_env = std::fs::read_to_string(&env_out).expect("read env");
    assert!(captured_env.contains("FORCE=1"));
    assert!(captured_env.contains("ADC=\n"));
    assert!(captured_env.contains("KEY=\n"));
    let _ = std::fs::remove_dir_all(&tmp_dir);
}

#[cfg(unix)]
#[tokio::test]
async fn probe_antigravity_quota_preflight_skips_usage_when_unauthenticated_or_revoked_and_labels_keyring_email()
 {
    let root = std::env::temp_dir().join(format!(
        "orbit_agy_quota_preflight_{}",
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&root).expect("mkdir");
    let mode_path = root.join("mode");
    let calls_path = root.join("calls.log");
    let mock_agy = root.join("agy");
    let script = format!(
        r#"#!/usr/bin/env python3
import json, sys

mode = open({mode_path:?}).read().strip()
args = sys.argv[1:]
with open({calls_path:?}, "a") as f:
    f.write(" ".join(args) + "\n")

if args == ["login", "--status"]:
    if mode == "not_signed_in":
        sys.stderr.write("Error: not signed in; run 'agy login' to sign in\n")
        sys.exit(1)
    if mode == "revoked":
        sys.stderr.write("Error: not signed in (saved credentials are expired or revoked); run 'agy login' to sign in\n")
        sys.exit(1)
    if mode == "adc_invalid":
        sys.stderr.write("W1218 21:57:33.848183 54 adc_auth.go:43] adcAuth: failed to load credentials\n")
        sys.stderr.write("Error: application default credentials (ADC) are not configured or invalid; run 'gcloud auth application-default login'\n")
        sys.exit(1)
    if mode == "signed_in":
        print("Signed in as keyring@example.com (Google OAuth).")
        sys.exit(0)
    if mode == "legacy_cli":
        sys.stderr.write("unknown flag: --status\n")
        sys.exit(2)

if args[:2] == ["-p", "/usage"]:
    print(json.dumps({{
        "status": "SUCCESS",
        "command": {{"data": {{
            "tier": "Pro",
            "remaining_credits": 12.0,
            "groups": [{{"name": "Gemini", "buckets": [{{"name": "5h", "remaining_fraction": 0.7}}]}}]
        }}}}
    }}))
    sys.exit(0)

sys.exit(1)
"#,
        mode_path = mode_path.to_string_lossy(),
        calls_path = calls_path.to_string_lossy(),
    );
    write_executable_mock_agy_script(&mock_agy, &script);
    let probe_mutex = tokio::sync::Mutex::new(());

    // A. Host default not signed in -> Unauthenticated, `/usage` never invoked.
    std::fs::write(&mode_path, "not_signed_in").expect("mode");
    std::fs::write(&calls_path, "").expect("clear");
    let snap = probe_antigravity_quota_with_options(AgyQuotaProbeOptions {
        executable: &mock_agy,
        mutex: &probe_mutex,
        lock_path: None,
        usage_timeout: Duration::from_secs(5),
        credits_timeout: Duration::from_secs(5),
        lock_wait_timeout: Duration::from_secs(5),
        agy_data_dir: None,
        preflight_login_status: true,
        uses_api_key_fallback: false,
    })
    .await;
    assert_eq!(
        snap.status,
        Some(orbit_protocol::QuotaProbeStatus::Unauthenticated)
    );
    assert!(
        snap.error
            .as_deref()
            .is_some_and(|e| e.contains("not signed in"))
    );
    assert_eq!(
        std::fs::read_to_string(&calls_path).expect("calls").trim(),
        "login --status"
    );

    // B. Host default credentials expired/revoked -> Unauthenticated, `/usage` never invoked.
    std::fs::write(&mode_path, "revoked").expect("mode");
    std::fs::write(&calls_path, "").expect("clear");
    let snap = probe_antigravity_quota_with_options(AgyQuotaProbeOptions {
        executable: &mock_agy,
        mutex: &probe_mutex,
        lock_path: None,
        usage_timeout: Duration::from_secs(5),
        credits_timeout: Duration::from_secs(5),
        lock_wait_timeout: Duration::from_secs(5),
        agy_data_dir: None,
        preflight_login_status: true,
        uses_api_key_fallback: false,
    })
    .await;
    assert_eq!(
        snap.status,
        Some(orbit_protocol::QuotaProbeStatus::Unauthenticated)
    );
    assert!(
        snap.error
            .as_deref()
            .is_some_and(|e| e.contains("expired or revoked"))
    );
    assert_eq!(
        std::fs::read_to_string(&calls_path).expect("calls").trim(),
        "login --status"
    );

    // C. Invalid ADC -> UnsupportedAuth, extracts `Error:` line, `/usage` never invoked.
    std::fs::write(&mode_path, "adc_invalid").expect("mode");
    std::fs::write(&calls_path, "").expect("clear");
    let snap = probe_antigravity_quota_with_options(AgyQuotaProbeOptions {
        executable: &mock_agy,
        mutex: &probe_mutex,
        lock_path: None,
        usage_timeout: Duration::from_secs(5),
        credits_timeout: Duration::from_secs(5),
        lock_wait_timeout: Duration::from_secs(5),
        agy_data_dir: None,
        preflight_login_status: true,
        uses_api_key_fallback: false,
    })
    .await;
    assert_eq!(
        snap.status,
        Some(orbit_protocol::QuotaProbeStatus::UnsupportedAuth)
    );
    assert!(
        snap.error
            .as_deref()
            .is_some_and(|e| e.starts_with("Error: application default credentials (ADC)"))
    );
    assert_eq!(
        std::fs::read_to_string(&calls_path).expect("calls").trim(),
        "login --status"
    );

    // D. GEMINI_API_KEY without OAuth -> UnsupportedAuth, `/usage` never invoked.
    std::fs::write(&mode_path, "not_signed_in").expect("mode");
    std::fs::write(&calls_path, "").expect("clear");
    let snap = probe_antigravity_quota_with_options(AgyQuotaProbeOptions {
        executable: &mock_agy,
        mutex: &probe_mutex,
        lock_path: None,
        usage_timeout: Duration::from_secs(5),
        credits_timeout: Duration::from_secs(5),
        lock_wait_timeout: Duration::from_secs(5),
        agy_data_dir: None,
        preflight_login_status: true,
        uses_api_key_fallback: true,
    })
    .await;
    assert_eq!(
        snap.status,
        Some(orbit_protocol::QuotaProbeStatus::UnsupportedAuth)
    );
    assert_eq!(
        std::fs::read_to_string(&calls_path).expect("calls").trim(),
        "login --status"
    );

    // E. Signed-in host keyring -> runs `/usage` and uses preflight email as label fallback.
    std::fs::write(&mode_path, "signed_in").expect("mode");
    std::fs::write(&calls_path, "").expect("clear");
    let snap = probe_antigravity_quota_with_options(AgyQuotaProbeOptions {
        executable: &mock_agy,
        mutex: &probe_mutex,
        lock_path: None,
        usage_timeout: Duration::from_secs(5),
        credits_timeout: Duration::from_secs(5),
        lock_wait_timeout: Duration::from_secs(5),
        agy_data_dir: None,
        preflight_login_status: true,
        uses_api_key_fallback: false,
    })
    .await;
    assert_eq!(snap.status, Some(orbit_protocol::QuotaProbeStatus::Ready));
    assert_eq!(
        snap.account_label.as_deref(),
        Some("keyring@example.com (Pro)")
    );
    assert_eq!(snap.windows.len(), 1);

    // F. Older `agy` without `login --status` -> indeterminate preflight falls back to `/usage`.
    std::fs::write(&mode_path, "legacy_cli").expect("mode");
    std::fs::write(&calls_path, "").expect("clear");
    let snap = probe_antigravity_quota_with_options(AgyQuotaProbeOptions {
        executable: &mock_agy,
        mutex: &probe_mutex,
        lock_path: None,
        usage_timeout: Duration::from_secs(5),
        credits_timeout: Duration::from_secs(5),
        lock_wait_timeout: Duration::from_secs(5),
        agy_data_dir: None,
        preflight_login_status: true,
        uses_api_key_fallback: false,
    })
    .await;
    assert_eq!(snap.status, Some(orbit_protocol::QuotaProbeStatus::Ready));
    assert_eq!(snap.account_label.as_deref(), Some("Pro"));

    let _ = std::fs::remove_dir_all(&root);
}

#[cfg(unix)]
#[tokio::test]
async fn probe_antigravity_quota_in_dir_skips_usage_when_isolated_slot_token_is_revoked() {
    let home = std::env::temp_dir().join(format!(
        "orbit_agy_slot_revoked_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let data = home.join(".gemini/antigravity-cli");
    std::fs::create_dir_all(&data).expect("mkdir slot");
    std::fs::write(data.join("antigravity-oauth-token-unified-session"), b"").expect("flag");
    std::fs::write(
        data.join("antigravity-oauth-token-unified"),
        r#"{"auth_method":"consumer","id_token_email":"revoked@example.com","token":{"refresh_token":"r_expired"}}"#,
    )
    .expect("token file");

    let calls_path = home.join("calls.log");
    let mock_agy = home.join("agy");
    let script = format!(
        r#"#!/bin/sh
set -eu
printf '%s\n' "$*" >> '{calls}'
if test "$1" = login && test "${{2:-}}" = --status; then
    printf '%s\n' "Error: not signed in (saved credentials are expired or revoked); run 'agy login' to sign in" >&2
    exit 1
fi
exit 99
"#,
        calls = calls_path.to_string_lossy().replace('\'', "'\\''"),
    );
    write_executable_mock_agy_script(&mock_agy, &script);

    let snap = probe_antigravity_quota_in_dir(&mock_agy, &home, "slot_2").await;
    assert_eq!(
        snap.status,
        Some(orbit_protocol::QuotaProbeStatus::Unauthenticated)
    );
    assert_eq!(snap.account_slot_id.as_deref(), Some("slot_2"));
    assert_eq!(snap.account_label.as_deref(), Some("revoked@example.com"));
    assert!(
        snap.error
            .as_deref()
            .is_some_and(|e| e.contains("expired or revoked"))
    );
    assert_eq!(
        std::fs::read_to_string(&calls_path).expect("calls").trim(),
        "login --status",
        "revoked isolated slot must never invoke `agy -p /usage`"
    );

    let _ = std::fs::remove_dir_all(&home);
}

#[cfg(unix)]
#[tokio::test]
async fn probe_antigravity_quota_headless_guard_suppresses_browser_launch_and_aborts_immediately() {
    let root = std::env::temp_dir().join(format!(
        "orbit_agy_nobrowser_{}",
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&root).expect("mkdir");
    let pid_path = root.join("child.pid");
    let mock_agy = root.join("agy");
    // Simulate `agy -p /usage` falling into interactive OAuth (`open <url>` then waiting on
    // localhost OAuth callback) after an indeterminate preflight or mid-probe revocation.
    let script = format!(
        r#"#!/bin/sh
printf '%s' "$$" > '{pid}'
open "https://accounts.google.com/o/oauth2/auth?client_id=test" || true
exec sleep 30
"#,
        pid = pid_path.to_string_lossy().replace('\'', "'\\''"),
    );
    write_executable_mock_agy_script(&mock_agy, &script);

    let probe_mutex = tokio::sync::Mutex::new(());
    let started = std::time::Instant::now();
    let snap = probe_antigravity_quota_with_options(AgyQuotaProbeOptions {
        executable: &mock_agy,
        mutex: &probe_mutex,
        lock_path: None,
        usage_timeout: Duration::from_secs(10),
        credits_timeout: Duration::from_secs(5),
        lock_wait_timeout: Duration::from_secs(5),
        agy_data_dir: None,
        preflight_login_status: false,
        uses_api_key_fallback: false,
    })
    .await;
    let elapsed = started.elapsed();

    assert!(
        elapsed < Duration::from_secs(4),
        "headless browser-suppression guard must abort promptly instead of waiting 10s (took {elapsed:?})"
    );
    assert_eq!(
        snap.status,
        Some(orbit_protocol::QuotaProbeStatus::Unauthenticated)
    );
    assert!(
        snap.error
            .as_deref()
            .is_some_and(|e| e.contains("suppressed interactive browser login")),
        "unexpected error: {:?}",
        snap.error
    );

    let pid_str = std::fs::read_to_string(&pid_path)
        .expect("read pid")
        .trim()
        .to_string();
    let alive = std::process::Command::new("/bin/kill")
        .args(["-0", "--", &pid_str])
        .status()
        .is_ok_and(|s| s.success());
    assert!(
        !alive,
        "suppressed agy child pid={pid_str} must be killed and reaped"
    );

    let _ = std::fs::remove_dir_all(&root);
}
