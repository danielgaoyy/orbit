use super::*;
use orbit_protocol::{
    AgentStatus, AgentSummary, AttentionState, ProviderKind, SessionMode, WorkspaceSetupStatus,
    WorkspaceSummary,
};

#[test]
fn reconcile_failed_launch_provider_subagents_heals_only_failed_zero_event_rows() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();

    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_1".into(),
            title: "orbit".into(),
            cwd: "/workspace/orbit".into(),
            git_branch: Some("main".into()),
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");

    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_parent".into(),
                workspace_id: "ws_1".into(),
                cwd: "/workspace/orbit".into(),
                title: "Parent".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::AcceptEdits,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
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
            },
            None,
        )
        .expect("upsert parent");

    let make_desc = |id: &str| ProviderSubagentDescriptor {
        parent_agent_id: "ag_parent".into(),
        subagent_id: id.into(),
        parent_subagent_id: None,
        title: format!("Role {id}"),
        subtitle: None,
        model: None,
        status: ProviderSubagentStatus::Running,
        created_at: now,
        updated_at: now,
    };

    // 1. Failed launch with zero events -> MUST heal to Failed.
    store
        .upsert_provider_subagent(&make_desc("sub_failed_zero"))
        .expect("upsert failed_zero");
    store
        .append_timeline_event(
            "ag_parent",
            1,
            Some("turn_1"),
            TimelinePayload::ToolCall {
                call_id: "call_1".into(),
                status: ToolCallStatus::Running,
                detail: ToolCallDetail::Subagent {
                    child_agent_id: Some("sub_failed_zero".into()),
                    role: "Stage File Drop Unifier".into(),
                    prompt_preview: "Unify file drop".into(),
                    provider: None,
                    model: None,
                    error_preview: None,
                },
                background_task: None,
            },
        )
        .expect("append running launch");
    store
        .append_timeline_event(
            "ag_parent",
            1,
            Some("turn_1"),
            TimelinePayload::ToolCall {
                call_id: "call_1".into(),
                status: ToolCallStatus::Failed,
                detail: ToolCallDetail::Subagent {
                    child_agent_id: Some("sub_failed_zero".into()),
                    role: "Stage File Drop Unifier".into(),
                    prompt_preview: "Unify file drop".into(),
                    provider: None,
                    model: None,
                    error_preview: None,
                },
                background_task: None,
            },
        )
        .expect("append failed launch");

    // 2. Active healthy launch (Completed launch call, still running) -> MUST stay Running.
    store
        .upsert_provider_subagent(&make_desc("sub_active_ok"))
        .expect("upsert active_ok");
    store
        .append_timeline_event(
            "ag_parent",
            1,
            Some("turn_1"),
            TimelinePayload::ToolCall {
                call_id: "call_2".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::Subagent {
                    child_agent_id: Some("sub_active_ok".into()),
                    role: "Sidebar Worker".into(),
                    prompt_preview: "Upgrade sidebar".into(),
                    provider: None,
                    model: None,
                    error_preview: None,
                },
                background_task: None,
            },
        )
        .expect("append completed launch");

    // 3. Subagent with existing subagent events (even if launch call failed) -> MUST stay Running.
    store
        .upsert_provider_subagent(&make_desc("sub_has_events"))
        .expect("upsert has_events");
    store
        .append_timeline_event(
            "ag_parent",
            1,
            Some("turn_1"),
            TimelinePayload::ToolCall {
                call_id: "call_3".into(),
                status: ToolCallStatus::Failed,
                detail: ToolCallDetail::Subagent {
                    child_agent_id: Some("sub_has_events".into()),
                    role: "Partial Worker".into(),
                    prompt_preview: "Run task".into(),
                    provider: None,
                    model: None,
                    error_preview: None,
                },
                background_task: None,
            },
        )
        .expect("append failed launch for has_events");
    store
        .append_provider_subagent_event(
            "ag_parent",
            "sub_has_events",
            TimelinePayload::AssistantMessage {
                item_id: "m1".into(),
                text: "Started work".into(),
                streaming: false,
            },
        )
        .expect("append subagent event");

    let healed = store
        .reconcile_failed_launch_provider_subagents()
        .expect("reconcile");
    assert_eq!(healed, 1);

    let subs = store
        .list_provider_subagents("ag_parent")
        .expect("list provider subagents");
    let statuses: HashMap<String, ProviderSubagentStatus> = subs
        .into_iter()
        .map(|s| (s.subagent_id, s.status))
        .collect();
    assert_eq!(
        statuses.get("sub_failed_zero"),
        Some(&ProviderSubagentStatus::Failed)
    );
    assert_eq!(
        statuses.get("sub_active_ok"),
        Some(&ProviderSubagentStatus::Running)
    );
    assert_eq!(
        statuses.get("sub_has_events"),
        Some(&ProviderSubagentStatus::Running)
    );

    // Idempotent on subsequent daemon restarts.
    let healed_again = store
        .reconcile_failed_launch_provider_subagents()
        .expect("reconcile again");
    assert_eq!(healed_again, 0);
}

#[test]
fn settle_running_provider_subagents_updates_only_running_rows_for_parent() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let t0 = Utc::now() - chrono::Duration::minutes(5);
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_psub".into(),
            title: "Subagent Test".into(),
            cwd: "/tmp/ws_psub".into(),
            git_branch: None,
            is_worktree: false,
            updated_at: t0,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert workspace");
    for aid in ["ag_parent_1", "ag_parent_2"] {
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: aid.into(),
                    workspace_id: "ws_psub".into(),
                    cwd: "/tmp/ws_psub".into(),
                    title: aid.into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: AgentStatus::Running {
                        turn_id: "t1".into(),
                    },
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: t0,
                    updated_at: t0,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(t0),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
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
                },
                None,
            )
            .expect("upsert agent");
    }

    store
        .upsert_provider_subagent(&ProviderSubagentDescriptor {
            subagent_id: "sub_run".into(),
            parent_agent_id: "ag_parent_1".into(),
            parent_subagent_id: None,
            title: "Running worker".into(),
            subtitle: None,
            model: Some("claude-haiku-4-5".into()),
            status: ProviderSubagentStatus::Running,
            created_at: t0,
            updated_at: t0,
        })
        .expect("upsert running");
    store
        .upsert_provider_subagent(&ProviderSubagentDescriptor {
            subagent_id: "sub_done".into(),
            parent_agent_id: "ag_parent_1".into(),
            parent_subagent_id: None,
            title: "Completed worker".into(),
            subtitle: None,
            model: None,
            status: ProviderSubagentStatus::Completed,
            created_at: t0,
            updated_at: t0,
        })
        .expect("upsert completed");
    store
        .upsert_provider_subagent(&ProviderSubagentDescriptor {
            subagent_id: "sub_other".into(),
            parent_agent_id: "ag_parent_2".into(),
            parent_subagent_id: None,
            title: "Other parent worker".into(),
            subtitle: None,
            model: None,
            status: ProviderSubagentStatus::Running,
            created_at: t0,
            updated_at: t0,
        })
        .expect("upsert other");

    let settled = store
        .settle_running_provider_subagents_for_agent(
            "ag_parent_1",
            ProviderSubagentStatus::Canceled,
        )
        .expect("settle running");
    assert_eq!(settled.len(), 1);
    assert_eq!(settled[0].subagent_id, "sub_run");
    assert_eq!(settled[0].status, ProviderSubagentStatus::Canceled);
    assert!(settled[0].updated_at > t0);

    let p1_subs = store
        .list_provider_subagents("ag_parent_1")
        .expect("list p1");
    assert_eq!(p1_subs.len(), 2);
    assert_eq!(
        p1_subs
            .iter()
            .find(|s| s.subagent_id == "sub_run")
            .map(|s| s.status),
        Some(ProviderSubagentStatus::Canceled)
    );
    assert_eq!(
        p1_subs
            .iter()
            .find(|s| s.subagent_id == "sub_done")
            .map(|s| s.status),
        Some(ProviderSubagentStatus::Completed)
    );

    let p2_subs = store
        .list_provider_subagents("ag_parent_2")
        .expect("list p2");
    assert_eq!(p2_subs[0].status, ProviderSubagentStatus::Running);
}

#[test]
fn provider_subagent_retry_bursts_coalesce_in_place_without_swallowing_later_bursts() {
    let store = OrbitStore::open_in_memory().expect("open store");

    // Burst 1 (step 10): attempts 1..2 coalesce into ONE row in place.
    let (b1_a1, mut1) = store
        .append_provider_subagent_event_upsert_with_key(
            "ag_parent",
            "sub_1",
            TimelinePayload::Notice {
                level: "warning".into(),
                message: "API error (attempt 1): HTTP 503 No capacity".into(),
            },
            Some("notice:error_burst:10"),
        )
        .expect("burst 1 attempt 1");
    assert!(mut1);
    let (b1_a2, mut2) = store
        .append_provider_subagent_event_upsert_with_key(
            "ag_parent",
            "sub_1",
            TimelinePayload::Notice {
                level: "warning".into(),
                message: "API error (attempt 2): HTTP 503 No capacity".into(),
            },
            Some("notice:error_burst:10"),
        )
        .expect("burst 1 attempt 2");
    assert!(mut2);
    assert_eq!(b1_a1.seq, b1_a2.seq, "same burst must update in place");

    // Intervening work at step 12.
    let (work_ev, _) = store
        .append_provider_subagent_event_upsert(
            "ag_parent",
            "sub_1",
            TimelinePayload::AssistantThinking {
                item_id: "wake_th_12".into(),
                text: "Recovered and continuing".into(),
            },
        )
        .expect("work step");
    assert!(work_ev.seq > b1_a1.seq);

    // Burst 2 (step 20): attempt 1 MUST NOT collide with Burst 1's attempt 1!
    let (b2_a1, mut_b2_1) = store
        .append_provider_subagent_event_upsert_with_key(
            "ag_parent",
            "sub_1",
            TimelinePayload::Notice {
                level: "warning".into(),
                message: "API error (attempt 1): HTTP 503 No capacity".into(),
            },
            Some("notice:error_burst:20"),
        )
        .expect("burst 2 attempt 1");
    assert!(mut_b2_1);
    assert!(
        b2_a1.seq > work_ev.seq,
        "second burst must insert after intervening work rather than colliding with burst 1"
    );

    let (b2_a8, mut_b2_8) = store
        .append_provider_subagent_event_upsert_with_key(
            "ag_parent",
            "sub_1",
            TimelinePayload::Notice {
                level: "error".into(),
                message: "API error (attempt 8): HTTP 503 No capacity".into(),
            },
            Some("notice:error_burst:20"),
        )
        .expect("burst 2 attempt 8");
    assert!(mut_b2_8);
    assert_eq!(b2_a8.seq, b2_a1.seq);

    // Daemon restart replaying lower attempts (attempt 1..7) for Burst 2 must be a 0-write no-op!
    let (replayed_a1, mut_replay) = store
        .append_provider_subagent_event_upsert_with_key(
            "ag_parent",
            "sub_1",
            TimelinePayload::Notice {
                level: "warning".into(),
                message: "API error (attempt 1): HTTP 503 No capacity".into(),
            },
            Some("notice:error_burst:20"),
        )
        .expect("replay burst 2 attempt 1");
    assert!(!mut_replay, "lower-attempt restart replay must not mutate");
    assert!(matches!(
        replayed_a1.payload,
        TimelinePayload::Notice {
            ref level,
            ref message,
        } if level == "error" && message == "API error (attempt 8): HTTP 503 No capacity"
    ));

    let (all, _) = store
        .fetch_provider_subagent_events_since("ag_parent", "sub_1", 0, 100)
        .expect("fetch all");
    assert_eq!(all.len(), 3, "expected [burst1, thinking, burst2]");
}

#[test]
fn replayed_notices_advance_the_checkpoint_without_replacing_a_later_attempt()
-> Result<(), StoreError> {
    let store = OrbitStore::open_in_memory()?;
    let append = |index, message: &str| {
        store.append_provider_subagent_timeline_event_with_replay_checkpoint(
            "parent",
            "worker",
            TimelinePayload::Notice {
                level: "warning".into(),
                message: message.into(),
            },
            "message",
            "turn",
            index,
            10 * index,
        )
    };
    let first = "API error (attempt 1): HTTP 503 No capacity";
    let second = "API error (attempt 2): HTTP 503 No capacity";
    let (start, inserted) = append(1, first)?.expect("first attempt");
    assert!(inserted);
    let (latest, updated) = append(2, second)?.expect("second attempt");
    assert!(updated);
    assert_eq!((latest.seq, latest.timestamp), (start.seq, start.timestamp));
    for (index, replay) in [(3, first), (4, second)] {
        let (saved, changed) = append(index, replay)?.expect("replayed notice");
        assert!(!changed);
        assert_eq!(saved.seq, start.seq);
        assert!(
            matches!(saved.payload, TimelinePayload::Notice { message, .. } if message == second)
        );
        let cp = store
            .get_turn_replay_checkpoint("parent", "message")?
            .expect("checkpoint");
        assert_eq!(
            (cp.committed_spill_count, cp.committed_byte_offset),
            (index, 10 * index)
        );
        assert!(append(index, "already committed")?.is_none());
    }
    let (separator, _) = append(5, "connected")?.expect("separator");
    let (new_burst, changed) = append(6, first)?.expect("new burst");
    assert!(changed);
    assert!(new_burst.seq > separator.seq && separator.seq > start.seq);
    assert_eq!(store.provider_subagent_event_count("parent", "worker")?, 3);
    Ok(())
}

#[test]
fn catchup_counts_readable_events_across_incompatible_payloads() -> Result<(), StoreError> {
    let store = OrbitStore::open_in_memory()?;
    for id in ["a", "b", "c", "d"] {
        store.append_provider_subagent_event(
            "parent",
            "worker",
            TimelinePayload::AssistantThinking {
                item_id: id.into(),
                text: id.into(),
            },
        )?;
    }
    store.execute_raw_sql_batch(
        "UPDATE provider_subagent_events SET payload_json = '{}' WHERE seq IN (1, 2)",
    )?;
    let (page, more) = store.fetch_provider_subagent_events_since("parent", "worker", 0, 1)?;
    assert_eq!(page.iter().map(|e| e.seq).collect::<Vec<_>>(), [3]);
    assert!(more);
    let (last, more) = store.fetch_provider_subagent_events_since("parent", "worker", 3, 1)?;
    assert_eq!(last.iter().map(|e| e.seq).collect::<Vec<_>>(), [4]);
    assert!(!more);
    Ok(())
}

#[test]
fn catchup_pages_advance_past_updated_rows_and_keep_the_original_filter() -> Result<(), StoreError>
{
    let store = OrbitStore::open_in_memory()?;
    let write = |id: &str, text: &str| {
        store.append_provider_subagent_event(
            "parent",
            "worker",
            TimelinePayload::AssistantThinking {
                item_id: id.into(),
                text: text.into(),
            },
        )
    };
    let a = write("a", "old")?;
    let b = write("b", "old")?;
    let seen = write("unchanged", "cached")?;
    let tail = write("tail", "new")?;
    assert_eq!(write("b", "expanded")?.seq, b.seq);
    assert_eq!(write("a", "expanded")?.seq, a.seq);
    let mut page = orbit_protocol::ProviderSubagentPageCursor {
        since_seq: seen.seq,
        after_seq: 0,
    };
    for expected in [a.seq, b.seq, tail.seq] {
        let (events, more) = store.fetch_provider_subagent_page("parent", "worker", page, 1)?;
        assert_eq!(events.iter().map(|e| e.seq).collect::<Vec<_>>(), [expected]);
        assert_eq!(more, expected != tail.seq);
        page.after_seq = expected;
    }
    Ok(())
}
