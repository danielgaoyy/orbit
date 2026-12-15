use super::*;

#[tokio::test]
async fn claude_post_restart_hydrates_bg_bash_and_settles_undeclared_subagent() {
    let mut tool_cache = crate::driver::ToolCallCache::default();
    let mut bg_bash_tasks = HashMap::new();
    let mut bg_tool_use_to_task = HashMap::new();
    let mut bg_tool_uses = HashMap::new();
    let mut declared_tasks = HashMap::new();
    let mut tool_use_to_task = HashMap::new();
    let (evt_tx, mut evt_rx) = mpsc::channel(16);

    // 1. Hydrate a persisted running background bash task after daemon hot-restart
    let persisted = vec![crate::PersistedBackgroundTask {
        call_id: "toolu_bg_1".into(),
        detail: ToolCallDetail::Shell {
            command: "cargo test --workspace".into(),
            cwd: None,
            exit_code: None,
            output_preview: None,
        },
        info: Some(BackgroundTaskInfo {
            task_id: Some("bash_task_42".into()),
            label: Some("Run workspace tests".into()),
            log_path: Some("/tmp/bash_42.log".into()),
        }),
    }];
    hydrate_reattached_claude_bg_tasks(
        &persisted,
        &mut tool_cache,
        &mut bg_bash_tasks,
        &mut bg_tool_use_to_task,
        &mut bg_tool_uses,
    );

    let bg_notif = json!({
        "type": "system",
        "subtype": "task_notification",
        "task_id": "bash_task_42",
        "status": "completed",
        "summary": "All 500 tests passed"
    });
    handle_claude_task_notification(
        "ag_claude_parent",
        true,
        &bg_notif,
        &mut bg_bash_tasks,
        &mut bg_tool_use_to_task,
        &mut bg_tool_uses,
        &mut tool_cache,
        &mut declared_tasks,
        &mut tool_use_to_task,
        &evt_tx,
    )
    .await;

    let ev1 = evt_rx.try_recv().expect("bg tool call settlement");
    match ev1 {
        DriverEvent::ToolCall {
            call_id,
            status,
            detail:
                ToolCallDetail::Shell {
                    exit_code,
                    output_preview,
                    ..
                },
            ..
        } => {
            assert_eq!(call_id, "toolu_bg_1");
            assert_eq!(status, ToolCallStatus::Completed);
            assert_eq!(exit_code, Some(0));
            assert!(
                output_preview
                    .as_deref()
                    .unwrap_or("")
                    .contains("All 500 tests passed")
            );
        }
        other => panic!("expected settled Shell ToolCall, got {other:?}"),
    }

    // 2. Fresh session (`is_reattached = false`) MUST NOT synthesize undeclared subagents,
    // and `local_bash` / `skip_transcript` MUST NOT synthesize fake subagents even on reattach.
    for (reattached, payload) in [
        (
            false,
            json!({
                "type": "system",
                "subtype": "task_notification",
                "task_id": "sub_fresh_ignored",
                "status": "completed"
            }),
        ),
        (
            true,
            json!({
                "type": "system",
                "subtype": "task_notification",
                "task_id": "bash_untracked",
                "task_type": "local_bash",
                "status": "completed"
            }),
        ),
        (
            true,
            json!({
                "type": "system",
                "subtype": "task_notification",
                "task_id": "internal_hook_task",
                "skip_transcript": true,
                "status": "completed"
            }),
        ),
    ] {
        handle_claude_task_notification(
            "ag_claude_parent",
            reattached,
            &payload,
            &mut bg_bash_tasks,
            &mut bg_tool_use_to_task,
            &mut bg_tool_uses,
            &mut tool_cache,
            &mut declared_tasks,
            &mut tool_use_to_task,
            &evt_tx,
        )
        .await;
        assert!(
            evt_rx.try_recv().is_err(),
            "must not synthesize fake subagent for {payload}"
        );
    }

    // 3. Post-restart (`is_reattached = true`) `task_notification` for an undeclared pre-restart subagent MUST emit terminal upsert
    let sub_notif = json!({
        "type": "system",
        "subtype": "task_notification",
        "task_id": "sub_pre_restart_99",
        "description": "Code Reviewer Subagent",
        "model": "claude-sonnet-4-6",
        "status": "completed",
        "summary": "Review complete with 0 issues."
    });
    handle_claude_task_notification(
        "ag_claude_parent",
        true,
        &sub_notif,
        &mut bg_bash_tasks,
        &mut bg_tool_use_to_task,
        &mut bg_tool_uses,
        &mut tool_cache,
        &mut declared_tasks,
        &mut tool_use_to_task,
        &evt_tx,
    )
    .await;

    let ev2 = evt_rx.try_recv().expect("subagent upsert");
    match ev2 {
        DriverEvent::ProviderSubagentUpsert(desc) => {
            assert_eq!(desc.subagent_id, "sub_pre_restart_99");
            assert_eq!(desc.parent_agent_id, "ag_claude_parent");
            assert_eq!(desc.title, "Code Reviewer Subagent");
            assert_eq!(desc.model.as_deref(), Some("claude-sonnet-4-6"));
            assert_eq!(desc.subtitle, None);
            assert_eq!(desc.status, ProviderSubagentStatus::Completed);
        }
        other => panic!("expected ProviderSubagentUpsert, got {other:?}"),
    }
    let ev3 = evt_rx.try_recv().expect("subagent summary message");
    assert!(matches!(
        ev3,
        DriverEvent::ProviderSubagentTimeline {
            subagent_id,
            payload: TimelinePayload::AssistantMessage { text, .. },
            ..
        } if subagent_id == "sub_pre_restart_99" && text.contains("Review complete")
    ));
}

#[test]
fn classify_claude_background_task_types_separates_timers_and_monitors_from_subagents() {
    assert_eq!(
        classify_claude_background_task_type("local_bash"),
        Some(ClaudeBgTaskKind::Shell)
    );
    for timer_type in [
        "local_timer",
        "timer",
        "cron",
        "schedule",
        "monitor",
        "local_monitor",
    ] {
        assert_eq!(
            classify_claude_background_task_type(timer_type),
            Some(ClaudeBgTaskKind::Timer),
            "{timer_type} must not be classified as a running subagent"
        );
    }
    assert_eq!(classify_claude_background_task_type("local_agent"), None);
    assert_eq!(classify_claude_background_task_type("local_workflow"), None);
}

#[test]
fn claude_prune_completed_declared_tasks_bounds_map_and_preserves_running_tasks() {
    let mut declared_tasks: HashMap<String, ProviderSubagentDescriptor> = HashMap::new();
    let mut tool_use_to_task: HashMap<String, String> = HashMap::new();
    let base = Utc::now();

    for i in 0..300usize {
        let tid = format!("done_{i:03}");
        let ts = base + chrono::Duration::seconds(i as i64);
        declared_tasks.insert(
            tid.clone(),
            ProviderSubagentDescriptor {
                subagent_id: tid.clone(),
                parent_agent_id: "ag_p".into(),
                parent_subagent_id: None,
                title: format!("Completed {i}"),
                subtitle: None,
                model: None,
                status: ProviderSubagentStatus::Completed,
                created_at: ts,
                updated_at: ts,
            },
        );
        tool_use_to_task.insert(format!("tu_done_{i:03}"), tid);
    }
    for i in 0..5usize {
        let tid = format!("run_{i}");
        let ts = base - chrono::Duration::seconds(1000 + i as i64);
        declared_tasks.insert(
            tid.clone(),
            ProviderSubagentDescriptor {
                subagent_id: tid.clone(),
                parent_agent_id: "ag_p".into(),
                parent_subagent_id: None,
                title: format!("Running {i}"),
                subtitle: None,
                model: None,
                status: ProviderSubagentStatus::Running,
                created_at: ts,
                updated_at: ts,
            },
        );
        tool_use_to_task.insert(format!("tu_run_{i}"), tid);
    }

    prune_completed_declared_tasks(
        &mut declared_tasks,
        &mut tool_use_to_task,
        MAX_DECLARED_CLAUDE_TASKS,
    );
    assert_eq!(declared_tasks.len(), MAX_DECLARED_CLAUDE_TASKS);
    // All 5 still-Running tasks survive even though their timestamps are older.
    for i in 0..5usize {
        assert!(declared_tasks.contains_key(&format!("run_{i}")));
        assert!(tool_use_to_task.contains_key(&format!("tu_run_{i}")));
    }
    // Oldest completed tasks were evicted from both maps; newest remain.
    assert!(!declared_tasks.contains_key("done_000"));
    assert!(!tool_use_to_task.contains_key("tu_done_000"));
    assert!(declared_tasks.contains_key("done_299"));
    assert!(tool_use_to_task.contains_key("tu_done_299"));
}

#[test]
fn claude_waiting_summary_preserves_mixed_timers_bg_tasks_and_subagents() {
    let mut bg = HashMap::new();
    bg.insert(
        "t1".to_string(),
        (
            "call_timer".to_string(),
            ToolCallDetail::Generic {
                tool_name: "CronCreate".to_string(),
                arguments_json: "{}".to_string(),
            },
            BackgroundTaskInfo {
                task_id: Some("t1".to_string()),
                label: Some("Timer: 2m".to_string()),
                log_path: None,
            },
        ),
    );
    bg.insert(
        "t2".to_string(),
        (
            "call_render".to_string(),
            ToolCallDetail::Shell {
                command: "ffmpeg -i a.mp4 out.mp4".to_string(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            BackgroundTaskInfo {
                task_id: Some("t2".to_string()),
                label: Some("ffmpeg render".to_string()),
                log_path: None,
            },
        ),
    );
    let now = Utc::now();
    let mut declared = HashMap::new();
    declared.insert(
        "sub_running".to_string(),
        ProviderSubagentDescriptor {
            subagent_id: "sub_running".to_string(),
            parent_agent_id: "ag_parent".to_string(),
            parent_subagent_id: None,
            title: "Researcher".to_string(),
            subtitle: None,
            model: None,
            status: ProviderSubagentStatus::Running,
            created_at: now,
            updated_at: now,
        },
    );
    declared.insert(
        "sub_done".to_string(),
        ProviderSubagentDescriptor {
            subagent_id: "sub_done".to_string(),
            parent_agent_id: "ag_parent".to_string(),
            parent_subagent_id: None,
            title: "Done".to_string(),
            subtitle: None,
            model: None,
            status: ProviderSubagentStatus::Completed,
            created_at: now,
            updated_at: now,
        },
    );

    let summary = claude_waiting_summary(&bg, &declared);
    assert_eq!(
        summary,
        orbit_protocol::AgentWaitingSummary {
            timers: 1,
            subagents: 1,
            background_tasks: 1,
            goals: 0,
        }
    );
}
