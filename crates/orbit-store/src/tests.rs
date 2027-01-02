use std::collections::HashMap;

use chrono::Utc;
use orbit_protocol::{
    AgentStatus, AgentSummary, AttentionState, BackgroundTaskInfo, PromptBadge, ProviderKind,
    ReasoningEffort, SessionMode, TimelineOutlinePrompt, TimelinePayload, ToolCallDetail,
    ToolCallStatus, WorkspaceSetupStatus, WorkspaceSummary,
};
use rusqlite::{Connection, params};

use super::*;
use crate::migrations::{LEGACY_HUMAN_PROMPT_BACKFILL_KV_KEY, table_has_column};

#[test]
fn composer_draft_roundtrip_and_delete() {
    let path = std::env::temp_dir().join(format!("orbit-drafts-{}.db", uuid::Uuid::new_v4()));
    let key = "host-a::agent";
    let other = "host-b::agent";
    let draft = serde_json::json!({"text": "长草稿".repeat(50_000)}).to_string();
    {
        let store = OrbitStore::open(&path).expect("open");
        store.set_composer_draft(key, "{}", 1).expect("seed");
        store
            .set_composer_draft(other, "{}", 1)
            .expect("other host");
        store.set_composer_draft(key, &draft, 2).expect("overwrite");
    }
    let store = OrbitStore::open(&path).expect("reopen");
    assert_eq!(store.get_composer_draft(key).expect("get"), Some(draft));
    store.delete_composer_draft(key).expect("delete");
    assert_eq!(store.get_composer_draft(key).expect("deleted"), None);
    assert_eq!(
        store
            .get_composer_draft(other)
            .expect("other host")
            .as_deref(),
        Some("{}")
    );
    drop(store);
    std::fs::remove_file(path).expect("remove test database");
}

#[test]
fn sqlite_wal_timeline_cursor_catchup_and_coalescing() {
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
                agent_id: "ag_1".into(),
                workspace_id: "ws_1".into(),
                cwd: "/workspace/orbit".into(),
                title: "Build Daemon".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: Some(ReasoningEffort::High),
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
            Some("session_abc"),
        )
        .expect("upsert agent");

    let e1 = store
        .append_timeline_event(
            "ag_1",
            1,
            Some("turn_1"),
            TimelinePayload::UserPrompt {
                message_id: "m1".into(),
                text: "Hello Orbit".into(),
                badges: Vec::new(),
            },
        )
        .expect("append e1");
    let e2 = store
        .append_timeline_event(
            "ag_1",
            1,
            Some("turn_1"),
            TimelinePayload::AssistantMessage {
                item_id: "a1".into(),
                text: "Ready".into(),
                streaming: true,
            },
        )
        .expect("append e2");
    let e3 = store
        .append_timeline_event(
            "ag_1",
            1,
            Some("turn_1"),
            TimelinePayload::AssistantMessage {
                item_id: "a1".into(),
                text: "Ready in Rust!".into(),
                streaming: false,
            },
        )
        .expect("append e3");

    assert!(e3.seq > e2.seq && e2.seq > e1.seq);

    let (all, _) = store.fetch_timeline_since("ag_1", 0, 50).expect("catchup");
    // Partial streaming row e2 was superseded by e3!
    assert_eq!(all.len(), 2);
    assert_eq!(all[1].seq, e3.seq);
}

#[test]
fn orchestration_tables_soft_archive_detach_and_receipts() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();
    let ws = WorkspaceSummary {
        workspace_id: "ws_orch".into(),
        title: "orch".into(),
        cwd: "/tmp/orch".into(),
        git_branch: Some("feat/orch".into()),
        is_worktree: true,
        updated_at: now,
        source_cwd: Some("/tmp/src".into()),
        base_ref: Some("origin/main".into()),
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
    };
    store.upsert_workspace(&ws).expect("upsert ws");

    let mut parent = AgentSummary {
        agent_id: "ag_parent".into(),
        workspace_id: "ws_orch".into(),
        cwd: "/tmp/orch".into(),
        title: "Parent Lead".into(),
        provider: ProviderKind::ClaudeCode,
        model: Some("claude-opus".into()),
        effort: Some(ReasoningEffort::High),
        fast_mode: false,
        mode: SessionMode::AcceptEdits,
        status: AgentStatus::Running {
            turn_id: "t1".into(),
        },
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
        attention: AttentionState::Finished,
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
    };
    store.upsert_agent(&parent, Some("ref_p")).expect("parent");

    let mut child = parent.clone();
    child.agent_id = "ag_child".into();
    child.title = "Child Worker".into();
    child.parent_agent_id = Some("ag_parent".into());
    child
        .labels
        .insert("orbit.open_tab.desktop".into(), "true".into());
    store.upsert_agent(&child, Some("ref_c")).expect("child");

    // Detach strips parent & open_tab labels
    store.detach_agent("ag_child").expect("detach");
    let detached = store.get_agent("ag_child").expect("get").expect("some");
    assert!(detached.parent_agent_id.is_none());
    assert!(!detached.labels.contains_key("orbit.open_tab.desktop"));

    // Soft archive normalizes running -> closed, hides from default list, and preserves events
    store.archive_agent_soft("ag_parent").expect("soft archive");
    let archived = store.get_agent("ag_parent").expect("get").expect("some");
    assert!(archived.archived_at.is_some());
    assert_eq!(archived.status, AgentStatus::Closed);
    assert_eq!(archived.attention, AttentionState::None);
    assert_eq!(store.list_agents(None).expect("active").len(), 1);
    assert_eq!(
        store
            .list_agents_filtered(None, true, true, None)
            .expect("all")
            .len(),
        2
    );
    store.unarchive_agent("ag_parent").expect("unarchive");
    assert_eq!(store.list_agents(None).expect("active again").len(), 2);

    // Finish subscriptions
    let sub = StoredFinishSubscription {
        id: "fs_1".into(),
        caller_agent_id: "ag_parent".into(),
        child_agent_id: "ag_child".into(),
        target_host_id: Some("host_b".into()),
        require_parent_owner: true,
        delivered_perm_ids: Vec::new(),
        created_at: now,
        min_settled_seq: Some(42),
    };
    store.upsert_finish_subscription(&sub).expect("upsert sub");
    assert!(
        store
            .has_finish_subscriptions_for_caller("ag_parent")
            .expect("has sub")
    );
    store
        .mark_finish_subscription_perm_delivered("fs_1", "perm_42")
        .expect("mark perm");
    let subs = store.list_finish_subscriptions().expect("list subs");
    assert_eq!(subs[0].delivered_perm_ids, vec!["perm_42".to_string()]);
    assert_eq!(subs[0].min_settled_seq, Some(42));

    // Profiles
    let profile = orbit_protocol::AgentProfile {
        profile_id: "prof_rev".into(),
        name: "Independent Reviewer".into(),
        provider: ProviderKind::Codex,
        acp_agent_id: None,
        model: Some("gpt-5.4".into()),
        effort: Some(ReasoningEffort::Xhigh),
        fast_mode: true,
        mode: SessionMode::Plan,
        when_to_use: "Review diffs independently without editing files".into(),
        system_prompt_append: Some("Never edit files.".into()),
        mcp_policy: orbit_protocol::McpToolPolicy {
            enabled: true,
            disabled_tools: vec!["create_agent".into()],
            ..orbit_protocol::McpToolPolicy::default()
        },
        created_at: now,
        updated_at: now,
    };
    store.upsert_profile(&profile).expect("upsert profile");
    assert_eq!(
        store
            .get_profile(&profile.profile_id)
            .expect("by id")
            .as_ref(),
        Some(&profile)
    );
    assert_eq!(store.list_profiles().expect("profiles"), [profile]);
    assert_eq!(
        store
            .get_profile_by_name("independent reviewer")
            .expect("by name")
            .expect("found")
            .profile_id,
        "prof_rev"
    );

    // Idempotency receipts
    assert_eq!(
        store
            .check_or_reserve_receipt("create_agent", "k1", "hash_a")
            .expect("reserve"),
        ReceiptOutcome::Reserved
    );
    assert_eq!(
        store
            .check_or_reserve_receipt("create_agent", "k1", "hash_b")
            .expect("conflict"),
        ReceiptOutcome::Conflict
    );
    assert_eq!(
        store
            .check_or_reserve_receipt("create_agent", "k1", "hash_a")
            .expect("pending"),
        ReceiptOutcome::PendingInFlight
    );
    store
        .commit_receipt("create_agent", "k1", "{\"agent_id\":\"ag_99\"}")
        .expect("commit");
    assert_eq!(
        store
            .check_or_reserve_receipt("create_agent", "k1", "hash_a")
            .expect("committed"),
        ReceiptOutcome::Committed("{\"agent_id\":\"ag_99\"}".into())
    );

    // Provider subagents
    let psub = orbit_protocol::ProviderSubagentDescriptor {
        subagent_id: "task_1".into(),
        parent_agent_id: "ag_parent".into(),
        parent_subagent_id: None,
        title: "Codebase Explorer".into(),
        subtitle: Some("Claude Sonnet · high".into()),
        model: Some("claude-sonnet-4-6".into()),
        status: orbit_protocol::ProviderSubagentStatus::Running,
        created_at: now,
        updated_at: now,
    };
    store.upsert_provider_subagent(&psub).expect("upsert psub");
    let ev = store
        .append_provider_subagent_event(
            "ag_parent",
            "task_1",
            TimelinePayload::AssistantMessage {
                item_id: "m1".into(),
                text: "Scanning files...".into(),
                streaming: false,
            },
        )
        .expect("append psub ev");
    let (evs, more) = store
        .fetch_provider_subagent_events_since("ag_parent", "task_1", 0, 50)
        .expect("fetch psub");
    assert!(!more);
    assert_eq!(evs.len(), 1);
    assert_eq!(evs[0].seq, ev.seq);

    parent.title = "Updated".into();
    let _ = parent;
}

#[test]
fn rewind_timeline_truncates_events_checkpoints_and_clears_persistence_ref() {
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
                agent_id: "ag_rw".into(),
                workspace_id: "ws_1".into(),
                cwd: "/workspace/orbit".into(),
                title: "Rewind Test".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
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
            Some("prov_sess_1"),
        )
        .expect("upsert agent");

    let p1 = store
        .append_timeline_event(
            "ag_rw",
            1,
            Some("t1"),
            TimelinePayload::UserPrompt {
                message_id: "m1".into(),
                text: "Turn 1".into(),
                badges: Vec::new(),
            },
        )
        .expect("p1");
    store
        .save_turn_checkpoint("ag_rw", p1.seq, Some("t1"), "tree_aaa")
        .expect("cp1");
    let a1 = store
        .append_timeline_event(
            "ag_rw",
            1,
            Some("t1"),
            TimelinePayload::AssistantMessage {
                item_id: "a1".into(),
                text: "Done 1".into(),
                streaming: false,
            },
        )
        .expect("a1");
    let p2 = store
        .append_timeline_event(
            "ag_rw",
            1,
            Some("t2"),
            TimelinePayload::UserPrompt {
                message_id: "m2".into(),
                text: "Turn 2".into(),
                badges: Vec::new(),
            },
        )
        .expect("p2");
    store
        .save_turn_checkpoint("ag_rw", p2.seq, Some("t2"), "tree_bbb")
        .expect("cp2");
    let _a2 = store
        .append_timeline_event(
            "ag_rw",
            1,
            Some("t2"),
            TimelinePayload::AssistantMessage {
                item_id: "a2".into(),
                text: "Done 2".into(),
                streaming: false,
            },
        )
        .expect("a2");

    // Verify replica replacement too
    store.upsert_replica_timeline_event(&p1).expect("rep p1");
    store.upsert_replica_timeline_event(&p2).expect("rep p2");

    let rewound = store
        .rewind_agent_timeline("ag_rw", p2.seq)
        .expect("rewind")
        .expect("agent exists");
    let updated_agent = rewound.agent;
    let remaining = rewound.events;
    let restored_prompt = rewound.restored_prompt;
    assert_eq!(restored_prompt.as_deref(), Some("Turn 2"));
    assert_eq!(remaining.len(), 2);
    assert_eq!(remaining[0].seq, p1.seq);
    assert_eq!(remaining[1].seq, a1.seq);
    assert_eq!(updated_agent.latest_seq, a1.seq);
    assert_eq!(updated_agent.timeline_epoch, 1);
    assert_eq!(
        store.get_persistence_ref("ag_rw").expect("pref"),
        None,
        "persistence_ref must be cleared after rewind"
    );
    assert_eq!(
        store
            .get_turn_checkpoint("ag_rw", p1.seq)
            .expect("cp1")
            .as_deref(),
        Some("tree_aaa")
    );
    assert_eq!(
        store.get_turn_checkpoint("ag_rw", p2.seq).expect("cp2"),
        None
    );

    store
        .replace_replica_timeline("ag_rw", &remaining)
        .expect("replace replica");
    let rep = store
        .fetch_replica_timeline("ag_rw", 50)
        .expect("fetch replica");
    assert_eq!(rep.len(), 2);
    assert_eq!(rep[1].seq, a1.seq);
}

#[test]
fn purge_legacy_client_timeline_events_preserves_replica_rows() {
    let store = OrbitStore::open_in_memory().expect("mem db");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_leg".into(),
            title: "demo".into(),
            cwd: "/tmp/demo".into(),
            git_branch: None,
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
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_leg".into(),
                workspace_id: "ws_leg".into(),
                cwd: "/tmp/demo".into(),
                title: "Legacy".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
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
        .expect("ag");

    let ev = store
        .append_timeline_event(
            "ag_leg",
            1,
            None,
            TimelinePayload::UserPrompt {
                message_id: "m1".into(),
                text: "legacy row".into(),
                badges: vec![],
            },
        )
        .expect("append");
    store.upsert_replica_timeline_event(&ev).expect("replica");

    let purged = store.purge_legacy_client_timeline_events().expect("purge");
    assert_eq!(purged, 1);
    assert!(
        store
            .fetch_timeline_from("ag_leg", 0)
            .expect("fetch")
            .is_empty()
    );
    assert_eq!(
        store
            .fetch_replica_timeline("ag_leg", 50)
            .expect("replica")
            .len(),
        1
    );
}

#[test]
fn budgeted_timeline_pagination_and_replica_cursor_reset() {
    let store = OrbitStore::open_in_memory().expect("in-memory store");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_pg".into(),
            title: "ws".into(),
            cwd: "/tmp/pg".into(),
            git_branch: None,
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
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_pg".into(),
                workspace_id: "ws_pg".into(),
                cwd: "/tmp/pg".into(),
                title: "Big".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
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
        .expect("ag");

    let big_text = "x".repeat(2000);
    let mut seqs = Vec::new();
    for idx in 0..5 {
        let ev = store
            .append_timeline_event(
                "ag_pg",
                1,
                None,
                TimelinePayload::AssistantMessage {
                    item_id: format!("m_{idx}"),
                    text: big_text.clone(),
                    streaming: false,
                },
            )
            .expect("append");
        seqs.push(ev.seq);
    }

    // Budget of 5000 bytes (~2 events per page) must paginate across multiple chunks
    let (p1, more1) = store
        .fetch_timeline_since_budgeted("ag_pg", 0, 100, 5000)
        .expect("p1");
    assert!(more1);
    assert_eq!(p1.len(), 2);

    let (p2, more2) = store
        .fetch_timeline_since_budgeted("ag_pg", p1[1].seq, 100, 5000)
        .expect("p2");
    assert!(more2);
    assert_eq!(p2.len(), 2);

    let (p3, more3) = store
        .fetch_timeline_since_budgeted("ag_pg", p2[1].seq, 100, 5000)
        .expect("p3");
    assert!(!more3);
    assert_eq!(p3.len(), 1);
    assert_eq!(p3[0].seq, seqs[4]);

    // Even if a single event exceeds max_bytes, at least 1 event is always yielded
    let (oversized, has_more) = store
        .fetch_timeline_since_budgeted("ag_pg", 0, 100, 100)
        .expect("oversized");
    assert_eq!(oversized.len(), 1);
    assert!(has_more);

    // Replica cursor tracks contiguous sync and resets on replace_replica_timeline
    assert_eq!(store.get_replica_contiguous_seq("ag_pg").expect("get"), 0);
    store
        .upsert_replica_timeline_events_batch(&p1)
        .expect("batch");
    assert!(
        store
            .advance_replica_contiguous_seq("ag_pg", p1[1].seq, true)
            .expect("advance present")
    );
    assert_eq!(
        store.get_replica_contiguous_seq("ag_pg").expect("get"),
        p1[1].seq
    );
    // Refuses to advance when target seq was not actually persisted in client_replica_events
    // and clears the cursor to 0 so the next open heals via full catchup.
    assert!(
        !store
            .advance_replica_contiguous_seq("ag_pg", p3[0].seq, true)
            .expect("advance missing")
    );
    assert_eq!(store.get_replica_contiguous_seq("ag_pg").expect("get"), 0);

    store
        .set_replica_contiguous_seq("ag_pg", p1[1].seq)
        .expect("set");
    store.replace_replica_timeline("ag_pg", &[]).expect("wipe");
    assert_eq!(store.get_replica_contiguous_seq("ag_pg").expect("get"), 0);
}

#[test]
fn client_thread_prefs_crud_monotonic_reset_and_migration() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let pref = ClientThreadPref {
        host_id: "h1".into(),
        agent_id: "opt_1".into(),
        seen_seq: 3,
        is_pinned: true,
        pinned_order: 100,
        updated_at_ms: 1000,
    };
    store.upsert_client_thread_pref(&pref).expect("upsert");

    // Monotonic seen_seq ignores smaller values unless force_reset = true
    store
        .set_client_thread_seen_seq("h1", "opt_1", 1, false, 1100)
        .expect("ignore lower seen");
    store
        .set_client_thread_seen_seq("h1", "opt_1", 7, false, 1200)
        .expect("advance seen");

    let prefs = store.list_client_thread_prefs().expect("list");
    assert_eq!(prefs.len(), 1);
    assert_eq!(prefs[0].seen_seq, 7);
    assert!(prefs[0].is_pinned);

    // Migrate opt_1 -> ag_1 merges pinned + max(seen_seq) and deletes opt_1
    store
        .set_client_thread_seen_seq("h1", "ag_1", 10, false, 1300)
        .expect("seed target");
    store
        .migrate_client_thread_pref("h1", "opt_1", "ag_1")
        .expect("migrate");
    let after = store.list_client_thread_prefs().expect("list after");
    assert_eq!(after.len(), 1);
    assert_eq!(after[0].agent_id, "ag_1");
    assert_eq!(after[0].seen_seq, 10);
    assert!(after[0].is_pinned);
    assert_eq!(after[0].pinned_order, 100);

    // force_reset allows rewind to reduce seen_seq
    store
        .set_client_thread_seen_seq("h1", "ag_1", 2, true, 1400)
        .expect("reset");
    let after_reset = store.list_client_thread_prefs().expect("list reset");
    assert_eq!(after_reset[0].seen_seq, 2);

    store
        .set_client_thread_pinned("h1", "ag_1", false, 0, 1500)
        .expect("unpin");
    let after_unpin = store.list_client_thread_prefs().expect("list unpin");
    assert!(!after_unpin[0].is_pinned);

    store
        .delete_client_thread_pref("h1", "ag_1")
        .expect("delete");
    assert!(
        store
            .list_client_thread_prefs()
            .expect("list empty")
            .is_empty()
    );

    store
        .upsert_client_thread_pref(&ClientThreadPref {
            host_id: "h2".into(),
            agent_id: "ag_2".into(),
            seen_seq: 5,
            is_pinned: false,
            pinned_order: 0,
            updated_at_ms: 1600,
        })
        .expect("insert h2");
    store
        .delete_client_thread_prefs_for_host("h2")
        .expect("delete host");
    assert!(
        store
            .list_client_thread_prefs()
            .expect("list after host wipe")
            .is_empty()
    );
}

#[test]
fn queued_prompts_persist_hydrate_fifo_pop_and_clear_on_archive() {
    let store = OrbitStore::open_in_memory().expect("open");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_q".into(),
            title: "Queue WS".into(),
            cwd: "/repo".into(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_q".into(),
                workspace_id: "ws_q".into(),
                cwd: "/repo".into(),
                title: "Queue Agent".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                status: AgentStatus::Running {
                    turn_id: "t1".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 1,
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
        .expect("agent");

    store
        .enqueue_agent_prompt("ag_q", "q1", "wire 1", "First follow-up", &[])
        .expect("enqueue 1");
    store
        .enqueue_agent_prompt("ag_q", "q2", "wire 2", "Second follow-up", &[])
        .expect("enqueue 2");
    store
        .enqueue_agent_prompt("ag_q", "q3", "wire 3", "Third follow-up", &[])
        .expect("enqueue 3");

    let ag = store.get_agent("ag_q").expect("get").expect("some");
    assert_eq!(ag.queued_prompts.len(), 3);
    assert_eq!(ag.queued_prompts[0].queue_id, "q1");
    assert_eq!(ag.queued_prompts[1].queue_id, "q2");
    assert_eq!(ag.queued_prompts[2].queue_id, "q3");

    let listed = store.list_agents(None).expect("list");
    assert_eq!(listed[0].queued_prompts.len(), 3);

    // Reorder queue: move q3 to front, q2 to back (partial list preserves remaining q2 at tail)
    let changed = store
        .reorder_queued_prompts("ag_q", &["q3".to_string(), "q1".to_string()])
        .expect("reorder");
    assert!(changed);
    let reordered = store.get_agent("ag_q").expect("get").expect("some");
    let ids: Vec<&str> = reordered
        .queued_prompts
        .iter()
        .map(|q| q.queue_id.as_str())
        .collect();
    assert_eq!(ids, vec!["q3", "q1", "q2"]);

    // Reordering with identical order is a no-op
    assert!(
        !store
            .reorder_queued_prompts(
                "ag_q",
                &["q3".to_string(), "q1".to_string(), "q2".to_string()]
            )
            .expect("noop reorder")
    );

    // Take specific item out of order (flush now)
    let taken = store
        .take_queued_prompt("ag_q", "q1")
        .expect("take")
        .expect("found q1");
    assert_eq!(taken.wire_prompt, "wire 1");

    // Sync mutations (read cursor, pin, handle, unread, move) must NEVER drop queued prompts!
    let after_read = store
        .mark_agent_read_seq("ag_q", Some(1))
        .expect("mark read")
        .expect("some");
    assert_eq!(after_read.queued_prompts.len(), 2);
    let after_pin = store
        .set_agent_pinned("ag_q", true, Some(100))
        .expect("pin")
        .expect("some");
    assert_eq!(after_pin.queued_prompts.len(), 2);
    let after_unread = store
        .mark_agent_unread("ag_q")
        .expect("unread")
        .expect("some");
    assert_eq!(after_unread.queued_prompts.len(), 2);
    let after_handle = store
        .set_agent_handle("ag_q", Some("lead"))
        .expect("handle")
        .expect("some");
    assert_eq!(after_handle.queued_prompts.len(), 2);

    // Read-only peek must NOT delete q3; take_queued_prompt claims it once atomically
    let peeked = store
        .peek_next_queued_prompt("ag_q")
        .expect("peek")
        .expect("found q3");
    assert_eq!(peeked.queue_id, "q3");
    let peeked_again = store
        .peek_next_queued_prompt("ag_q")
        .expect("peek again")
        .expect("still q3");
    assert_eq!(peeked_again.queue_id, "q3");

    let claimed = store
        .take_queued_prompt("ag_q", "q3")
        .expect("take q3")
        .expect("claimed q3");
    assert_eq!(claimed.queue_id, "q3");
    assert!(
        store
            .take_queued_prompt("ag_q", "q3")
            .expect("second take")
            .is_none(),
        "second take of same queue_id must be idempotent no-op"
    );

    // FIFO pop now gets q2 (remaining item)
    let popped = store
        .pop_next_queued_prompt("ag_q")
        .expect("pop")
        .expect("found q2");
    assert_eq!(popped.queue_id, "q2");

    // Archiving clears remaining queued prompts
    store.archive_agent_soft("ag_q").expect("archive");
    let after_archive = store.get_agent("ag_q").expect("get").expect("some");
    assert!(after_archive.queued_prompts.is_empty());
}

#[test]
fn running_background_tool_calls_list_and_settle_in_place_bump_epoch() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_bg".into(),
            title: "bg".into(),
            cwd: "/repo".into(),
            git_branch: None,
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
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_bg".into(),
                workspace_id: "ws_bg".into(),
                cwd: "/repo".into(),
                title: "BG Test".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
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
                attention: orbit_protocol::AttentionState::None,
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
            Some("sess_bg"),
        )
        .expect("agent");

    // Stale timer left `running` in Turn 1
    let ev1 = store
        .append_timeline_event(
            "ag_bg",
            1,
            None,
            TimelinePayload::ToolCall {
                call_id: "wake_tool_57_0".into(),
                status: ToolCallStatus::Running,
                detail: ToolCallDetail::Generic {
                    tool_name: "schedule".into(),
                    arguments_json: "{}".into(),
                },
                background_task: Some(BackgroundTaskInfo {
                    task_id: Some("sess_bg/task-58".into()),
                    label: Some("Timer: 4m".into()),
                    log_path: None,
                }),
            },
        )
        .expect("append stale timer");

    // Turn 2 opens with a new user prompt and launches a genuinely live task
    store
        .append_timeline_event(
            "ag_bg",
            1,
            None,
            TimelinePayload::UserPrompt {
                message_id: "u2".into(),
                text: "continue".into(),
                badges: Vec::new(),
            },
        )
        .expect("append prompt");
    let ev3 = store
        .append_timeline_event(
            "ag_bg",
            1,
            None,
            TimelinePayload::ToolCall {
                call_id: "call_live_1".into(),
                status: ToolCallStatus::Running,
                detail: ToolCallDetail::Shell {
                    command: "python run.py".into(),
                    cwd: None,
                    exit_code: None,
                    output_preview: None,
                },
                background_task: Some(BackgroundTaskInfo {
                    task_id: Some("sess_bg/task-290".into()),
                    label: Some("python run.py".into()),
                    log_path: None,
                }),
            },
        )
        .expect("append live task");

    let running = store
        .list_running_background_tool_calls("ag_bg")
        .expect("list running");
    assert_eq!(running.len(), 2);
    assert_eq!(running[0].0, "wake_tool_57_0");
    assert_eq!(running[1].0, "call_live_1");

    // Settle only the stale timer in place -> preserves original `seq`, bumps `timeline_epoch`
    let updated = store
        .settle_timeline_tool_calls_in_place(
            "ag_bg",
            &[("wake_tool_57_0".into(), ToolCallStatus::Completed)],
        )
        .expect("settle in place");
    assert_eq!(updated, 1);

    let ag_after = store.get_agent("ag_bg").expect("get").expect("some");
    assert_eq!(ag_after.timeline_epoch, 1);

    let remaining = store
        .list_running_background_tool_calls("ag_bg")
        .expect("remaining");
    assert_eq!(remaining.len(), 1);
    assert_eq!(remaining[0].0, "call_live_1");

    let all_events = store.fetch_timeline_from("ag_bg", 0).expect("fetch all");
    assert_eq!(all_events.len(), 3);
    assert_eq!(all_events[0].seq, ev1.seq);
    assert!(matches!(
        all_events[0].payload,
        TimelinePayload::ToolCall {
            status: ToolCallStatus::Completed,
            ..
        }
    ));
    assert_eq!(all_events[2].seq, ev3.seq);
    assert!(matches!(
        all_events[2].payload,
        TimelinePayload::ToolCall {
            status: ToolCallStatus::Running,
            ..
        }
    ));
}

#[test]
fn shim_cursor_max_turn_segment_step_and_recent_timeline() {
    let store = OrbitStore::open_in_memory().expect("open");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_cur".into(),
            title: "cur".into(),
            cwd: "/tmp".into(),
            git_branch: None,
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
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_cur".into(),
                workspace_id: "ws_cur".into(),
                cwd: "/tmp".into(),
                title: "Cursor test".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                status: AgentStatus::Running {
                    turn_id: "turn_abc".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                profile_id: None,
                background: false,
                auto_archive: false,
                archived_at: None,
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                task_summary: None,
                cluster_suggestion: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                labels: Default::default(),
                latest_seq: 0,
                timeline_epoch: 0,
                queued_prompts: vec![],
                created_at: now,
                updated_at: now,
            },
            None,
        )
        .expect("upsert");

    assert_eq!(store.get_agent_shim_cursor("ag_cur"), None);
    store.set_agent_shim_cursor("ag_cur", 42).expect("set");
    assert_eq!(store.get_agent_shim_cursor("ag_cur"), Some(42));
    store.set_agent_shim_cursor("ag_cur", 128).expect("update");
    assert_eq!(store.get_agent_shim_cursor("ag_cur"), Some(128));
    store.clear_agent_shim_cursor("ag_cur").expect("clear");
    assert_eq!(store.get_agent_shim_cursor("ag_cur"), None);

    for i in 1..=5 {
        store
            .append_timeline_event(
                "ag_cur",
                0,
                Some("turn_abc"),
                TimelinePayload::AssistantThinking {
                    item_id: format!("agy_th_turn_abc_{i}"),
                    text: format!("thought {i}"),
                },
            )
            .expect("append");
    }
    store
        .append_timeline_event(
            "ag_cur",
            0,
            Some("turn_abc"),
            TimelinePayload::AssistantMessage {
                item_id: "agy_msg_turn_abc_12".into(),
                text: "latest message".into(),
                streaming: false,
            },
        )
        .expect("append msg");

    assert_eq!(store.max_turn_segment_step("ag_cur", "turn_abc"), 12);
    assert_eq!(store.max_turn_segment_step("ag_cur", "turn_other"), 0);

    // Multi-provider segment tracking: `pi_msg_`, `opencode_msg_`, `gemini_cli_th_`,
    // `acp_th_`, `acp_msg_`, while ignoring unrelated turns that share a prefix.
    store
        .append_timeline_event(
            "ag_cur",
            0,
            Some("turn_pi"),
            TimelinePayload::AssistantMessage {
                item_id: "pi_msg_turn_pi_7".into(),
                text: "pi chunk".into(),
                streaming: false,
            },
        )
        .expect("append pi msg");
    store
        .append_timeline_event(
            "ag_cur",
            0,
            Some("turn_acp"),
            TimelinePayload::AssistantMessage {
                item_id: "opencode_msg_turn_acp_9".into(),
                text: "opencode chunk".into(),
                streaming: false,
            },
        )
        .expect("append opencode msg");
    store
        .append_timeline_event(
            "ag_cur",
            0,
            Some("turn_acp"),
            TimelinePayload::AssistantThinking {
                item_id: "gemini_cli_th_turn_acp_15".into(),
                text: "gemini thought".into(),
            },
        )
        .expect("append gemini th");
    store
        .append_timeline_event(
            "ag_cur",
            0,
            Some("turn_acp_extra"),
            TimelinePayload::AssistantMessage {
                item_id: "opencode_msg_turn_acp_extra_99".into(),
                text: "different turn".into(),
                streaming: false,
            },
        )
        .expect("append extra turn");
    store
        .append_timeline_event(
            "ag_cur",
            0,
            Some("turn_acp_1"),
            TimelinePayload::AssistantThinking {
                item_id: "acp_th_turn_acp_1_7".into(),
                text: "acp thought".into(),
            },
        )
        .expect("append acp th");
    store
        .append_timeline_event(
            "ag_cur",
            0,
            Some("turn_acp_1"),
            TimelinePayload::AssistantMessage {
                item_id: "acp_msg_turn_acp_1_19".into(),
                text: "acp reply".into(),
                streaming: false,
            },
        )
        .expect("append acp msg");
    store
        .append_timeline_event(
            "ag_cur",
            0,
            Some("turn_acp_10"),
            TimelinePayload::AssistantMessage {
                item_id: "acp_msg_turn_acp_10_99".into(),
                text: "other turn".into(),
                streaming: false,
            },
        )
        .expect("append other acp turn");

    assert_eq!(store.max_turn_segment_step("ag_cur", "turn_pi"), 7);
    assert_eq!(store.max_turn_segment_step("ag_cur", "turn_acp"), 15);
    assert_eq!(store.max_turn_segment_step("ag_cur", "turn_acp_extra"), 99);
    assert_eq!(store.max_turn_segment_step("ag_cur", "turn_acp_1"), 19);
    assert_eq!(store.max_turn_segment_step("ag_cur", "turn_acp_10"), 99);
    assert_eq!(store.max_turn_segment_step("ag_cur", "turn_abc"), 12);

    let recent = store.fetch_recent_timeline("ag_cur", 2).expect("recent");
    assert_eq!(recent.len(), 2);
    assert!(matches!(
        &recent[0].payload,
        TimelinePayload::AssistantMessage { item_id, .. } if item_id == "acp_msg_turn_acp_1_19"
    ));
    assert!(matches!(
        &recent[1].payload,
        TimelinePayload::AssistantMessage { item_id, .. } if item_id == "acp_msg_turn_acp_10_99"
    ));
}

#[test]
fn clone_timeline_events_up_to_truncates_strictly_and_syncs_fts5() {
    let store = OrbitStore::open_in_memory().expect("open");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_fk".into(),
            title: "fork".into(),
            cwd: "/tmp/fork".into(),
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
        .expect("ws");

    let mk_ag = |id: &str, from: Option<&str>, at_seq: Option<u64>| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_fk".into(),
        cwd: "/tmp/fork".into(),
        title: format!("Title {id}"),
        provider: ProviderKind::ClaudeCode,
        model: Some("sonnet".into()),
        effort: Some(ReasoningEffort::High),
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
        forked_from_agent_id: from.map(ToOwned::to_owned),
        forked_at_seq: at_seq,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };

    store
        .upsert_agent(&mk_ag("ag_src", None, None), Some("sess_src"))
        .expect("src");

    let e1 = store
        .append_timeline_event(
            "ag_src",
            1,
            Some("t1"),
            TimelinePayload::UserPrompt {
                message_id: "m1".into(),
                text: "AlphaTurnOneToken design question".into(),
                badges: Vec::new(),
            },
        )
        .expect("e1");
    let e2 = store
        .append_timeline_event(
            "ag_src",
            1,
            Some("t1"),
            TimelinePayload::AssistantMessage {
                item_id: "a1".into(),
                text: "AlphaReplyOneToken detailed answer".into(),
                streaming: false,
            },
        )
        .expect("e2");
    let _e3 = store
        .append_timeline_event(
            "ag_src",
            1,
            Some("t2"),
            TimelinePayload::UserPrompt {
                message_id: "m2".into(),
                text: "SecretPostForkTurnTwoToken should never appear in prefix fork".into(),
                badges: Vec::new(),
            },
        )
        .expect("e3");
    let _e4 = store
        .append_timeline_event(
            "ag_src",
            1,
            Some("t2"),
            TimelinePayload::AssistantMessage {
                item_id: "a2".into(),
                text: "SecretPostForkReplyTwoToken also excluded".into(),
                streaming: false,
            },
        )
        .expect("e4");

    // 1. Mid-thread prefix fork strictly up to e2.seq
    store
        .upsert_agent(&mk_ag("ag_mid", Some("ag_src"), Some(e2.seq)), None)
        .expect("mid");
    let mid_res = store
        .clone_timeline_events_up_to("ag_src", "ag_mid", Some(e2.seq))
        .expect("clone mid");
    assert_eq!(mid_res.copied_count, 2);
    assert!(!mid_res.cloned_full_tail);
    assert_eq!(mid_res.effective_source_seq, Some(e2.seq));
    assert!(mid_res.new_latest_seq > e2.seq);
    let mid_latest = mid_res.new_latest_seq;

    let mid_agent = store.get_agent("ag_mid").expect("get").expect("exists");
    assert_eq!(mid_agent.forked_from_agent_id.as_deref(), Some("ag_src"));
    assert_eq!(mid_agent.forked_at_seq, Some(e2.seq));
    assert_eq!(mid_agent.latest_seq, mid_latest);
    assert_eq!(mid_agent.read_seq, mid_latest);

    let (mid_events, has_more) = store.fetch_timeline_since("ag_mid", 0, 50).expect("fetch");
    assert!(!has_more);
    assert_eq!(mid_events.len(), 2);
    assert!(mid_events[0].seq < mid_events[1].seq);
    assert_eq!(mid_events[1].seq, mid_latest);
    assert!(matches!(
        &mid_events[0].payload,
        TimelinePayload::UserPrompt { text, .. } if text.contains("AlphaTurnOneToken")
    ));
    assert!(matches!(
        &mid_events[1].payload,
        TimelinePayload::AssistantMessage { text, .. } if text.contains("AlphaReplyOneToken")
    ));

    // FTS5 sync: prefix tokens searchable on ag_mid, post-fork tokens strictly NOT in ag_mid
    let alpha_hits = store
        .search_daemon_messages("AlphaReplyOneToken", 20)
        .expect("fts alpha");
    assert!(alpha_hits.iter().any(|h| h.agent_id == "ag_src"));
    assert!(alpha_hits.iter().any(|h| h.agent_id == "ag_mid"));

    let post_hits = store
        .search_daemon_messages("SecretPostForkTurnTwoToken", 20)
        .expect("fts post");
    assert!(post_hits.iter().any(|h| h.agent_id == "ag_src"));
    assert!(!post_hits.iter().any(|h| h.agent_id == "ag_mid"));

    // 2. Full fork (up_to_seq = None) copies all 4 events in exact order
    store
        .upsert_agent(&mk_ag("ag_full", Some("ag_src"), None), None)
        .expect("full");
    let full_res = store
        .clone_timeline_events_up_to("ag_src", "ag_full", None)
        .expect("clone full");
    assert_eq!(full_res.copied_count, 4);
    assert!(full_res.cloned_full_tail);
    assert_eq!(full_res.effective_source_seq, Some(_e4.seq));
    assert!(full_res.new_latest_seq > mid_latest);
    let (full_events, _) = store.fetch_timeline_since("ag_full", 0, 50).expect("fetch");
    assert_eq!(full_events.len(), 4);
    for w in full_events.windows(2) {
        assert!(w[0].seq < w[1].seq);
    }

    // Self-clone rejected cleanly
    assert!(
        store
            .clone_timeline_events_up_to("ag_src", "ag_src", Some(e1.seq))
            .is_err()
    );

    // Replica provenance roundtrip & column persistence
    store
        .upsert_single_replica_agent("host_1", &mid_agent)
        .expect("replica upsert");
    let rep = store.list_replica_agents("host_1").expect("replica list");
    assert_eq!(rep.len(), 1);
    assert_eq!(rep[0].forked_from_agent_id.as_deref(), Some("ag_src"));
    assert_eq!(rep[0].forked_at_seq, Some(e2.seq));
}

#[test]
fn clone_timeline_events_up_to_normalizes_inflight_events_and_tracks_full_tail() {
    let store = OrbitStore::open_in_memory().expect("open");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_norm".into(),
            title: "norm".into(),
            cwd: "/tmp/norm".into(),
            git_branch: None,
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
        .expect("ws");

    let mk_ag = |id: &str| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_norm".into(),
        cwd: "/tmp/norm".into(),
        title: id.into(),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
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
    };
    store
        .upsert_agent(&mk_ag("ag_live_src"), None)
        .expect("src");
    store
        .upsert_agent(&mk_ag("ag_live_fork"), None)
        .expect("fork");

    // 1. UserPrompt
    store
        .append_timeline_event(
            "ag_live_src",
            1,
            Some("t1"),
            TimelinePayload::UserPrompt {
                message_id: "u1".into(),
                text: "Run dev server and edit".into(),
                badges: Vec::new(),
            },
        )
        .expect("prompt");
    // 2. Open Running background ToolCall
    store
        .append_timeline_event(
            "ag_live_src",
            1,
            Some("t1"),
            TimelinePayload::ToolCall {
                call_id: "call_bg_1".into(),
                status: ToolCallStatus::Running,
                detail: orbit_protocol::ToolCallDetail::Shell {
                    command: "npm run dev".into(),
                    cwd: None,
                    exit_code: None,
                    output_preview: None,
                },
                background_task: Some(orbit_protocol::BackgroundTaskInfo {
                    task_id: Some("bg_99".into()),
                    label: Some("dev server".into()),
                    log_path: None,
                }),
            },
        )
        .expect("bg tool");
    // 3. Unresolved PermissionRequest
    store
        .append_timeline_event(
            "ag_live_src",
            1,
            Some("t1"),
            TimelinePayload::PermissionRequest {
                request_id: "perm_open_1".into(),
                title: "Run rm -rf".into(),
                detail: orbit_protocol::ToolCallDetail::Generic {
                    tool_name: "Bash".into(),
                    arguments_json: "{\"command\":\"rm -rf\"}".into(),
                },
                allowed_decisions: vec!["allow".into(), "deny".into()],
                guardian_assessment: None,
                plan_approval: None,
            },
        )
        .expect("perm req");
    // 4. Streaming AssistantMessage (not yet finalized!)
    store
        .append_timeline_event(
            "ag_live_src",
            1,
            Some("t1"),
            TimelinePayload::AssistantMessage {
                item_id: "msg_stream_1".into(),
                text: "StreamingPartialTokenUnique42 in progress reply".into(),
                streaming: true,
            },
        )
        .expect("streaming reply");
    // 5. Trailing transient StatusChanged::Running
    let last_ev = store
        .append_timeline_event(
            "ag_live_src",
            1,
            Some("t1"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Running {
                    turn_id: "t1".into(),
                },
            },
        )
        .expect("running status");

    // Oversized up_to_seq still reports cloned_full_tail = true and clamps effective_source_seq
    let outcome = store
        .clone_timeline_events_up_to("ag_live_src", "ag_live_fork", Some(last_ev.seq + 500))
        .expect("clone inflight");
    assert!(outcome.cloned_full_tail);
    assert_eq!(outcome.effective_source_seq, Some(last_ev.seq));
    // Unresolved PermissionRequest + trailing StatusChanged::Running were stripped -> 3 rows remain
    assert_eq!(outcome.copied_count, 3);

    let (events, _) = store
        .fetch_timeline_since("ag_live_fork", 0, 50)
        .expect("fetch normalized");
    assert_eq!(events.len(), 3);

    // Running background ToolCall was rewritten to Failed with background_task cleared
    assert!(matches!(
        &events[1].payload,
        TimelinePayload::ToolCall {
            call_id,
            status: ToolCallStatus::Failed,
            background_task: None,
            ..
        } if call_id == "call_bg_1"
    ));
    assert!(
        store
            .list_running_background_tool_calls("ag_live_fork")
            .expect("bg list")
            .is_empty(),
        "forked agent must not inherit running background tool calls"
    );

    // Streaming reply was finalized (`streaming: false`) and indexed in FTS5!
    assert!(matches!(
        &events[2].payload,
        TimelinePayload::AssistantMessage {
            item_id,
            streaming: false,
            ..
        } if item_id == "msg_stream_1"
    ));
    let fts_hits = store
        .search_daemon_messages("StreamingPartialTokenUnique42", 10)
        .expect("fts search finalized stream");
    assert!(
        fts_hits.iter().any(|h| h.agent_id == "ag_live_fork"),
        "finalized streaming reply must be indexed in FTS5 for forked agent"
    );

    // Target agent's forked_at_seq was clamped to actual source max seq inside the transaction
    let forked_ag = store
        .get_agent("ag_live_fork")
        .expect("get")
        .expect("exists");
    assert_eq!(forked_ag.forked_at_seq, Some(last_ev.seq));
}

#[test]
fn idempotent_fork_column_migration_preserves_user_version() {
    let dir = std::env::temp_dir().join(format!(
        "orbit_store_fork_mig_{}_{}",
        std::process::id(),
        Utc::now().timestamp_nanos_opt().unwrap_or(0)
    ));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let db_path = dir.join("orbit.db");

    // Open once (applies all migrations), verify user_version is unchanged (6)
    let store1 = OrbitStore::open(&db_path).expect("open 1");
    let ver1: i64 = {
        let conn = store1.conn.lock().expect("lock");
        assert!(table_has_column(&conn, "agents", "forked_from_agent_id").expect("col"));
        assert!(table_has_column(&conn, "agents", "forked_at_seq").expect("col"));
        assert!(
            table_has_column(&conn, "client_replica_agents", "forked_from_agent_id").expect("col")
        );
        assert!(table_has_column(&conn, "client_replica_agents", "forked_at_seq").expect("col"));
        conn.query_row("PRAGMA user_version", [], |r| r.get(0))
            .expect("ver")
    };
    drop(store1);

    // Re-open existing DB -> idempotent migration succeeds cleanly without bumping user_version
    let store2 = OrbitStore::open(&db_path).expect("open 2");
    let ver2: i64 = store2
        .conn
        .lock()
        .expect("lock")
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .expect("ver");
    assert_eq!(ver1, ver2);
    drop(store2);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn fast_mode_migration_idempotency_and_crud_persistence() {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .expect("time")
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "orbit_fast_mode_test_{}_{}",
        std::process::id(),
        nanos
    ));
    std::fs::create_dir_all(&dir).expect("create temp dir");
    let db_path = dir.join("orbit.sqlite");

    // 1. Seed a pre-existing database WITHOUT fast_mode columns and with user_version = 6
    {
        let raw = Connection::open(&db_path).expect("open raw");
        raw.execute_batch(
            "
            CREATE TABLE workspaces (
                workspace_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                cwd TEXT NOT NULL,
                git_branch TEXT,
                is_worktree INTEGER NOT NULL DEFAULT 0,
                updated_at TEXT NOT NULL
            );
            CREATE TABLE agents (
                agent_id TEXT PRIMARY KEY,
                workspace_id TEXT NOT NULL,
                cwd TEXT NOT NULL,
                title TEXT NOT NULL,
                provider_json TEXT NOT NULL,
                model TEXT,
                effort_json TEXT,
                mode_json TEXT NOT NULL,
                status_json TEXT NOT NULL,
                parent_agent_id TEXT,
                persistence_ref TEXT,
                latest_seq INTEGER NOT NULL DEFAULT 0,
                timeline_epoch INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );
            CREATE TABLE client_replica_agents (
                host_id TEXT NOT NULL,
                agent_id TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (host_id, agent_id)
            );
            CREATE TABLE agent_profiles (
                profile_id TEXT PRIMARY KEY,
                name TEXT NOT NULL UNIQUE,
                provider_json TEXT NOT NULL,
                model TEXT,
                effort_json TEXT,
                mode_json TEXT NOT NULL,
                when_to_use TEXT NOT NULL DEFAULT '',
                system_prompt_append TEXT,
                mcp_policy_json TEXT NOT NULL DEFAULT '{}',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );
            PRAGMA user_version = 6;
            ",
        )
        .expect("seed legacy schema");
    }

    // 2. Open with OrbitStore twice to confirm idempotent PRAGMA table_info migration
    //    and confirm PRAGMA user_version stays 6 (not bumped in parallel with other Wave 2 work).
    let store = OrbitStore::open(&db_path).expect("first open");
    drop(store);
    let store = OrbitStore::open(&db_path).expect("second idempotent open");
    {
        let conn = store.conn.lock().expect("lock");
        let ver: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .expect("user_version");
        assert_eq!(ver, 6);
        for tbl in ["agents", "client_replica_agents", "agent_profiles"] {
            let mut stmt = conn
                .prepare(&format!("PRAGMA table_info({tbl})"))
                .expect("pragma");
            let has_col = stmt
                .query_map([], |r| r.get::<_, String>(1))
                .expect("query")
                .filter_map(Result::ok)
                .any(|c| c == "fast_mode");
            assert!(has_col, "missing fast_mode column on {tbl}");
        }
    }

    // 3. Verify CRUD persistence on agents, client_replica_agents, and agent_profiles
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_fast".into(),
            title: "Fast".into(),
            cwd: "/repo".into(),
            git_branch: None,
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
        .expect("ws");

    let ag = AgentSummary {
        agent_id: "ag_fast".into(),
        workspace_id: "ws_fast".into(),
        cwd: "/repo".into(),
        title: "Fast Session".into(),
        provider: ProviderKind::Codex,
        model: Some("gpt-5.4".into()),
        effort: Some(ReasoningEffort::Medium),
        fast_mode: true,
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
    };
    store.upsert_agent(&ag, None).expect("upsert agent");
    let loaded = store.get_agent("ag_fast").expect("get").expect("some");
    assert!(loaded.fast_mode);

    store
        .update_agent_fields(
            "ag_fast",
            None,
            None,
            None,
            None,
            None,
            None,
            None,
            Some(false),
        )
        .expect("disable fast");
    let disabled = store.get_agent("ag_fast").expect("get").expect("some");
    assert!(!disabled.fast_mode);

    // Replica persistence
    store
        .upsert_replica_agents("h_fast", std::slice::from_ref(&ag))
        .expect("upsert replica batch");
    let rep1 = store.list_replica_agents("h_fast").expect("list replica");
    assert_eq!(rep1.len(), 1);
    assert!(rep1[0].fast_mode);

    let mut ag_off = ag.clone();
    ag_off.fast_mode = false;
    store
        .upsert_single_replica_agent("h_fast", &ag_off)
        .expect("upsert single replica");
    let rep2 = store.list_replica_agents("h_fast").expect("list replica 2");
    assert_eq!(rep2.len(), 1);
    assert!(!rep2[0].fast_mode);

    // Profile persistence
    let prof = orbit_protocol::AgentProfile {
        profile_id: "prof_fast".into(),
        name: "Fast Coder".into(),
        provider: ProviderKind::ClaudeCode,
        acp_agent_id: None,
        model: Some("claude-opus-4-6".into()),
        effort: Some(ReasoningEffort::High),
        fast_mode: true,
        mode: SessionMode::AcceptEdits,
        when_to_use: "Rapid iteration".into(),
        system_prompt_append: None,
        mcp_policy: orbit_protocol::McpToolPolicy::default(),
        created_at: now,
        updated_at: now,
    };
    store.upsert_profile(&prof).expect("upsert prof");
    let loaded_prof = store
        .get_profile("prof_fast")
        .expect("get prof")
        .expect("some prof");
    assert!(loaded_prof.fast_mode);

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn update_agent_fields_preserves_unrelated_runtime_columns() {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .expect("time")
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "orbit_atomic_update_test_{}_{}",
        std::process::id(),
        nanos
    ));
    std::fs::create_dir_all(&dir).expect("create temp dir");
    let db_path = dir.join("orbit.sqlite");
    let store = OrbitStore::open(&db_path).expect("open store");

    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_atomic".into(),
            title: "Atomic".into(),
            cwd: "/repo".into(),
            git_branch: None,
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
        .expect("ws");

    let mut labels = HashMap::new();
    labels.insert("env".into(), "prod".into());
    let ag = AgentSummary {
        agent_id: "ag_atomic".into(),
        workspace_id: "ws_atomic".into(),
        cwd: "/repo".into(),
        title: "Original Title".into(),
        provider: ProviderKind::ClaudeCode,
        model: Some("claude-opus-4-6".into()),
        effort: Some(ReasoningEffort::High),
        fast_mode: false,
        mode: SessionMode::AcceptEdits,
        status: AgentStatus::Running {
            turn_id: "turn_active".into(),
        },
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 9,
        timeline_epoch: 2,
        created_at: now,
        updated_at: now,
        archived_at: Some(now),
        background: false,
        auto_archive: false,
        profile_id: Some("prof_1".into()),
        labels,
        attention: AttentionState::Permission,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 5,
        is_pinned: true,
        pinned_order: 7,
        handle: Some("lead".into()),
        cluster_suggestion: None,
        task_summary: Some("Working".into()),
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    store
        .upsert_agent(&ag, Some("native_sess_atomic"))
        .expect("upsert agent");

    // Targeted update changing ONLY fast_mode must leave all other runtime columns intact
    store
        .update_agent_fields(
            "ag_atomic",
            None,
            None,
            None,
            None,
            None,
            None,
            None,
            Some(true),
        )
        .expect("targeted fast_mode update");

    let updated = store
        .get_agent("ag_atomic")
        .expect("get")
        .expect("agent exists");
    assert!(updated.fast_mode);
    assert_eq!(updated.title, "Original Title");
    assert_eq!(
        updated.status,
        AgentStatus::Running {
            turn_id: "turn_active".into()
        }
    );
    assert_eq!(updated.attention, AttentionState::Permission);
    assert!(updated.is_pinned);
    assert_eq!(updated.pinned_order, 7);
    assert!(updated.archived_at.is_some());
    assert_eq!(updated.labels.get("env").map(String::as_str), Some("prod"));
    assert_eq!(updated.handle.as_deref(), Some("lead"));
    assert_eq!(updated.task_summary.as_deref(), Some("Working"));
    assert_eq!(
        store.get_persistence_ref("ag_atomic").expect("pref"),
        Some("native_sess_atomic".to_string())
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn acp_agent_id_roundtrip_agents_replica_and_profiles() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_acp".into(),
            title: "ACP Workspace".into(),
            cwd: "/tmp/acp".into(),
            git_branch: None,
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
        .expect("ws");

    let acp_agent = AgentSummary {
        agent_id: "ag_acp_1".into(),
        workspace_id: "ws_acp".into(),
        cwd: "/tmp/acp".into(),
        title: "OpenCode ACP Session".into(),
        provider: ProviderKind::Acp,
        model: Some("default".into()),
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
        acp_agent_id: Some("opencode".into()),
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };

    store
        .upsert_agent(&acp_agent, Some("acp_sess_1"))
        .expect("upsert acp agent");
    let loaded = store
        .get_agent("ag_acp_1")
        .expect("get acp agent")
        .expect("exists");
    assert_eq!(loaded.provider, ProviderKind::Acp);
    assert_eq!(loaded.acp_agent_id.as_deref(), Some("opencode"));

    // Verify client_replica_agents roundtrip (both batch and single upsert)
    store
        .upsert_replica_agents("host_1", std::slice::from_ref(&acp_agent))
        .expect("upsert replica batch");
    let replica_list = store.list_replica_agents("host_1").expect("list replica");
    assert_eq!(replica_list.len(), 1);
    assert_eq!(replica_list[0].provider, ProviderKind::Acp);
    assert_eq!(replica_list[0].acp_agent_id.as_deref(), Some("opencode"));

    let mut updated_replica = acp_agent.clone();
    updated_replica.acp_agent_id = Some("gemini-cli".into());
    store
        .upsert_single_replica_agent("host_1", &updated_replica)
        .expect("upsert single replica");
    let replica_list2 = store.list_replica_agents("host_1").expect("list replica 2");
    assert_eq!(replica_list2[0].acp_agent_id.as_deref(), Some("gemini-cli"));

    // Verify switch_agent_provider updates acp_agent_id cleanly
    store
        .switch_agent_provider(
            "ag_acp_1",
            ProviderKind::Acp,
            None,
            None,
            false,
            Some("goose"),
        )
        .expect("switch to goose");
    let switched = store
        .get_agent("ag_acp_1")
        .expect("get switched")
        .expect("exists");
    assert_eq!(switched.acp_agent_id.as_deref(), Some("goose"));

    // Verify AgentProfile acp_agent_id roundtrip
    let profile = orbit_protocol::AgentProfile {
        profile_id: "prof_acp".into(),
        name: "OpenCode Worker".into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("opencode".into()),
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::AcceptEdits,
        when_to_use: "Use for OpenCode ACP tasks".into(),
        system_prompt_append: None,
        mcp_policy: orbit_protocol::McpToolPolicy::default(),
        created_at: now,
        updated_at: now,
    };
    store.upsert_profile(&profile).expect("upsert acp profile");
    let loaded_prof = store
        .get_profile("prof_acp")
        .expect("get profile")
        .expect("exists");
    assert_eq!(loaded_prof.provider, ProviderKind::Acp);
    assert_eq!(loaded_prof.acp_agent_id.as_deref(), Some("opencode"));

    // Ensure PRAGMA user_version remains untouched (v6 from FTS5) and ensure_table_column is idempotent
    let conn = store.conn.lock().expect("lock");
    let ver_before: i64 = conn
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .expect("user_version");
    assert_eq!(ver_before, 6);
    ensure_table_column(&conn, "agents", "acp_agent_id", "TEXT").expect("idempotent 1");
    ensure_table_column(&conn, "client_replica_agents", "acp_agent_id", "TEXT")
        .expect("idempotent 2");
    let ver_after: i64 = conn
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .expect("user_version");
    assert_eq!(ver_after, ver_before);
}

#[test]
fn provider_subagent_events_dedupe_historical_replay_and_coalesce_thinking_heartbeats() {
    let store = OrbitStore::open_in_memory().expect("open");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_sub_dedupe".into(),
            title: "Dedupe".into(),
            cwd: "/tmp".into(),
            git_branch: None,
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
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_parent_dedupe".into(),
                workspace_id: "ws_sub_dedupe".into(),
                cwd: "/tmp".into(),
                title: "Parent".into(),
                provider: ProviderKind::Antigravity,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::AcceptEdits,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                parent_host_id: None,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: None,
                last_human_prompt_at: None,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                queued_prompts: Vec::new(),
            },
            None,
        )
        .expect("agent");

    assert!(
        !store
            .has_provider_subagent_events("ag_parent_dedupe", "sub_1")
            .expect("empty check")
    );

    // 1. Streaming thinking heartbeats for the same `wake_th_5` keep row count O(1) and
    //    preserve chronological `seq` while advancing `updated_seq` so reconnecting clients
    //    with `since_seq = ev1.seq` still observe updates in their original timeline slot.
    let (ev1, m1) = store
        .append_provider_subagent_event_upsert(
            "ag_parent_dedupe",
            "sub_1",
            TimelinePayload::AssistantThinking {
                item_id: "wake_th_5".into(),
                text: "Analyzing step 1...".into(),
            },
        )
        .expect("hb1");
    assert!(m1);
    let (ev2, m2) = store
        .append_provider_subagent_event_upsert(
            "ag_parent_dedupe",
            "sub_1",
            TimelinePayload::AssistantThinking {
                item_id: "wake_th_5".into(),
                text: "Analyzing step 1... and step 2".into(),
            },
        )
        .expect("hb2");
    assert!(m2);
    assert_eq!(
        ev2.seq, ev1.seq,
        "mutated thinking heartbeat must update in place keeping original seq"
    );
    assert_eq!(
        store
            .provider_subagent_event_count("ag_parent_dedupe", "sub_1")
            .expect("count after mutated thinking"),
        1
    );
    // Client catching up with `since_seq = ev1.seq` MUST observe the mutated thinking event!
    let (caught_up, _) = store
        .fetch_provider_subagent_events_since("ag_parent_dedupe", "sub_1", ev1.seq, 50)
        .expect("catchup after mutation");
    assert_eq!(caught_up.len(), 1);
    assert_eq!(caught_up[0].seq, ev1.seq);
    assert!(matches!(
        &caught_up[0].payload,
        TimelinePayload::AssistantThinking { text, .. } if text.contains("step 2")
    ));

    let (ev3, m3) = store
        .append_provider_subagent_event_upsert(
            "ag_parent_dedupe",
            "sub_1",
            TimelinePayload::AssistantThinking {
                item_id: "wake_th_5".into(),
                text: "Analyzing step 1... and step 2".into(),
            },
        )
        .expect("hb3 identical");
    assert!(!m3, "identical heartbeat must be a zero-write no-op");
    assert_eq!(ev3.seq, ev2.seq);

    // 2. Tool call transition (Running -> Completed) keeps O(1) row and original `seq` before reply
    let (tool_run, m_tr) = store
        .append_provider_subagent_event_upsert(
            "ag_parent_dedupe",
            "sub_1",
            TimelinePayload::ToolCall {
                call_id: "wake_tool_5_0".into(),
                status: ToolCallStatus::Running,
                detail: ToolCallDetail::FileRead {
                    path: "src/lib.rs".into(),
                    start_line: None,
                    end_line: None,
                },
                background_task: None,
            },
        )
        .expect("tool run");
    assert!(m_tr);
    let msg_payload = TimelinePayload::AssistantMessage {
        item_id: "wake_msg_5".into(),
        text: "Done!".into(),
        streaming: false,
    };
    let tool_payload = TimelinePayload::ToolCall {
        call_id: "wake_tool_5_0".into(),
        status: ToolCallStatus::Completed,
        detail: ToolCallDetail::FileRead {
            path: "src/lib.rs".into(),
            start_line: None,
            end_line: None,
        },
        background_task: None,
    };
    let (tool_done, m_tool) = store
        .append_provider_subagent_event_upsert("ag_parent_dedupe", "sub_1", tool_payload.clone())
        .expect("tool");
    let (msg_ev, m_msg) = store
        .append_provider_subagent_event_upsert("ag_parent_dedupe", "sub_1", msg_payload.clone())
        .expect("msg");
    assert!(m_msg && m_tool);
    assert_eq!(
        tool_done.seq, tool_run.seq,
        "completing a subagent tool call must preserve its chronological seq"
    );
    assert!(
        tool_done.seq < msg_ev.seq,
        "completed tool card must stay above assistant reply"
    );
    assert_eq!(
        store
            .provider_subagent_event_count("ag_parent_dedupe", "sub_1")
            .expect("count"),
        3
    );

    // Replaying a stale `Running` update for an already-completed tool call must be ignored.
    let (downgrade_ev, downgrade_mut) = store
        .append_provider_subagent_event_upsert(
            "ag_parent_dedupe",
            "sub_1",
            TimelinePayload::ToolCall {
                call_id: "wake_tool_5_0".into(),
                status: ToolCallStatus::Running,
                detail: ToolCallDetail::FileRead {
                    path: "src/lib.rs".into(),
                    start_line: None,
                    end_line: None,
                },
                background_task: None,
            },
        )
        .expect("stale running downgrade replay");
    assert!(
        !downgrade_mut,
        "terminal subagent tool call must not downgrade back to Running"
    );
    assert!(matches!(
        downgrade_ev.payload,
        TimelinePayload::ToolCall {
            status: ToolCallStatus::Completed,
            ..
        }
    ));

    // Replay the entire historical sequence twice (simulating 2 daemon restarts)
    for _ in 0..2 {
        let (_, rm1) = store
            .append_provider_subagent_event_upsert(
                "ag_parent_dedupe",
                "sub_1",
                TimelinePayload::AssistantThinking {
                    item_id: "wake_th_5".into(),
                    text: "Analyzing step 1... and step 2".into(),
                },
            )
            .expect("replay th");
        let (_, rm2) = store
            .append_provider_subagent_event_upsert("ag_parent_dedupe", "sub_1", msg_payload.clone())
            .expect("replay msg");
        let (_, rm3) = store
            .append_provider_subagent_event_upsert(
                "ag_parent_dedupe",
                "sub_1",
                tool_payload.clone(),
            )
            .expect("replay tool");
        assert!(
            !rm1 && !rm2 && !rm3,
            "historical replay must not mutate or duplicate"
        );
    }
    assert_eq!(
        store
            .provider_subagent_event_count("ag_parent_dedupe", "sub_1")
            .expect("count after replay"),
        3
    );
    let (ordered, _) = store
        .fetch_provider_subagent_events_since("ag_parent_dedupe", "sub_1", 0, 50)
        .expect("ordered fetch");
    assert_eq!(ordered.len(), 3);
    assert!(matches!(
        ordered[0].payload,
        TimelinePayload::AssistantThinking { .. }
    ));
    assert!(matches!(
        ordered[1].payload,
        TimelinePayload::ToolCall {
            status: ToolCallStatus::Completed,
            ..
        }
    ));
    assert!(matches!(
        ordered[2].payload,
        TimelinePayload::AssistantMessage { .. }
    ));
    assert!(
        store
            .has_provider_subagent_events("ag_parent_dedupe", "sub_1")
            .expect("has events")
    );

    // 3. Main timeline `AssistantThinking` heartbeats advance seq on mutation (1 row) and no-op on identical
    let (t1, tm1) = store
        .append_timeline_event_deduped(
            "ag_parent_dedupe",
            1,
            None,
            TimelinePayload::AssistantThinking {
                item_id: "wake_th_main_9".into(),
                text: "Thinking part A".into(),
            },
        )
        .expect("main th1");
    assert!(tm1);
    let (t1_dup, tm1_dup) = store
        .append_timeline_event_deduped(
            "ag_parent_dedupe",
            1,
            None,
            TimelinePayload::AssistantThinking {
                item_id: "wake_th_main_9".into(),
                text: "Thinking part A".into(),
            },
        )
        .expect("main th1 dup");
    assert!(!tm1_dup);
    assert_eq!(t1_dup.seq, t1.seq);
    let (t2, tm2) = store
        .append_timeline_event_deduped(
            "ag_parent_dedupe",
            1,
            None,
            TimelinePayload::AssistantThinking {
                item_id: "wake_th_main_9".into(),
                text: "Thinking part A + B".into(),
            },
        )
        .expect("main th2");
    assert!(tm2);
    assert!(
        t2.seq > t1.seq,
        "mutated main timeline thinking must advance seq past since_seq"
    );
    let (rows, _) = store
        .fetch_timeline_since("ag_parent_dedupe", 0, 50)
        .expect("fetch main");
    assert_eq!(rows.len(), 1);
    assert!(matches!(
        &rows[0].payload,
        TimelinePayload::AssistantThinking { item_id, text }
            if item_id == "wake_th_main_9" && text == "Thinking part A + B"
    ));

    // 4. `upsert_provider_subagent` preserves existing real title when post-restart fallback passes title == subagent_id
    store
        .upsert_provider_subagent(&orbit_protocol::ProviderSubagentDescriptor {
            subagent_id: "sub_title_keep".into(),
            parent_agent_id: "ag_parent_dedupe".into(),
            parent_subagent_id: None,
            title: "Database Migration Engineer".into(),
            subtitle: None,
            model: Some("claude-opus-4-6".into()),
            status: orbit_protocol::ProviderSubagentStatus::Running,
            created_at: now,
            updated_at: now,
        })
        .expect("upsert real title");
    store
        .upsert_provider_subagent(&orbit_protocol::ProviderSubagentDescriptor {
            subagent_id: "sub_title_keep".into(),
            parent_agent_id: "ag_parent_dedupe".into(),
            parent_subagent_id: None,
            title: "sub_title_keep".into(),
            subtitle: None,
            model: None,
            status: orbit_protocol::ProviderSubagentStatus::Completed,
            created_at: now,
            updated_at: now,
        })
        .expect("upsert synthetic id title");
    let listed = store
        .list_provider_subagents("ag_parent_dedupe")
        .expect("list subagents");
    let kept = listed
        .iter()
        .find(|s| s.subagent_id == "sub_title_keep")
        .expect("found");
    assert_eq!(kept.title, "Database Migration Engineer");
    assert_eq!(kept.model.as_deref(), Some("claude-opus-4-6"));
    assert_eq!(
        kept.status,
        orbit_protocol::ProviderSubagentStatus::Completed
    );

    // Ensure PRAGMA user_version remains 6
    let conn = store.conn.lock().expect("lock");
    let ver: i64 = conn
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .expect("user_version");
    assert_eq!(ver, 6);
}

#[test]
fn latest_assistant_message_reads_newest_past_500_events() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_long".into(),
            title: "Long".into(),
            cwd: "/tmp/long".into(),
            git_branch: None,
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
                agent_id: "ag_long".into(),
                workspace_id: "ws_long".into(),
                cwd: "/tmp/long".into(),
                title: "Long Turn".into(),
                provider: ProviderKind::ClaudeCode,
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
                attention: orbit_protocol::AttentionState::None,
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
        .expect("upsert agent");

    // Append an early assistant message, then 550 tool calls, then the final assistant message.
    store
        .append_timeline_event(
            "ag_long",
            1,
            None,
            TimelinePayload::AssistantMessage {
                item_id: "m_early".into(),
                text: "Early message".into(),
                streaming: false,
            },
        )
        .expect("early msg");
    for i in 0..550 {
        store
            .append_timeline_event(
                "ag_long",
                1,
                None,
                TimelinePayload::ToolCall {
                    call_id: format!("c_{i}"),
                    status: ToolCallStatus::Completed,
                    detail: ToolCallDetail::FileRead {
                        path: format!("src/f{i}.rs"),
                        start_line: Some(1),
                        end_line: Some(10),
                    },
                    background_task: None,
                },
            )
            .expect("tool event");
    }
    store
        .append_timeline_event(
            "ag_long",
            1,
            None,
            TimelinePayload::AssistantMessage {
                item_id: "m_final".into(),
                text: "Final summary past 500 events".into(),
                streaming: false,
            },
        )
        .expect("final msg");

    let latest = store
        .latest_assistant_message("ag_long")
        .expect("query latest assistant message");
    assert_eq!(latest.as_deref(), Some("Final summary past 500 events"));
}

#[test]
fn client_and_connected_hosts_persist_pairing_secret_and_migrate_legacy_dbs() {
    let tmp = std::env::temp_dir().join(format!(
        "orbit_store_pairing_mig_{}.db",
        uuid::Uuid::new_v4()
    ));

    // Simulate a pre-auth database lacking `pairing_secret` columns
    {
        let raw = Connection::open(&tmp).expect("open raw db");
        raw.execute_batch(
            "
            CREATE TABLE client_hosts (
                host_id               TEXT PRIMARY KEY,
                display_name          TEXT NOT NULL,
                daemon_pubkey_b64     TEXT NOT NULL,
                direct_endpoints_json TEXT NOT NULL,
                relay_url             TEXT,
                meta_json             TEXT,
                updated_at            TEXT NOT NULL
            );
            INSERT INTO client_hosts (
                host_id, display_name, daemon_pubkey_b64, direct_endpoints_json, relay_url, meta_json, updated_at
            ) VALUES ('host_legacy', 'legacy-box', 'pk_legacy', '[]', NULL, NULL, '2026-01-01T00:00:00Z');

            CREATE TABLE connected_hosts (
                registration_id       TEXT PRIMARY KEY,
                host_id               TEXT,
                label                 TEXT NOT NULL,
                daemon_pubkey_b64     TEXT NOT NULL,
                direct_endpoints_json TEXT NOT NULL DEFAULT '[]',
                relay_url             TEXT,
                enabled               INTEGER NOT NULL DEFAULT 1,
                created_at            TEXT NOT NULL,
                updated_at            TEXT NOT NULL
            );
            INSERT INTO connected_hosts (
                registration_id, host_id, label, daemon_pubkey_b64, direct_endpoints_json, relay_url, enabled, created_at, updated_at
            ) VALUES ('ch_legacy', 'host_peer_legacy', 'peer', 'pk_peer', '[]', NULL, 1, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z');
            ",
        )
        .expect("seed legacy schema");
    }

    // Opening through `OrbitStore::open` must migrate cleanly without data loss
    let store = OrbitStore::open(&tmp).expect("migrate legacy db");
    let legacy_clients = store.list_client_hosts().expect("list legacy clients");
    assert_eq!(legacy_clients.len(), 1);
    assert_eq!(legacy_clients[0].host_id, "host_legacy");
    assert_eq!(legacy_clients[0].pairing_secret, "");
    assert!(legacy_clients[0].mesh_participate);

    let legacy_connected = store.list_connected_hosts().expect("list legacy connected");
    assert_eq!(legacy_connected.len(), 1);
    assert_eq!(legacy_connected[0].registration_id, "ch_legacy");
    assert_eq!(legacy_connected[0].mesh_id, DEFAULT_MESH_ID);
    assert_eq!(legacy_connected[0].pairing_secret, "");

    // Upserting with a real secret persists and updates it directly
    let mut updated = legacy_clients[0].clone();
    updated.pairing_secret = "persisted-secret-value-0123456789abcdef0123".into();
    updated.mesh_participate = false;
    updated.meta.pairing_secret_updated_at_ms = 12345;
    store.upsert_client_host(&updated).expect("upsert secret");
    let loaded = &store.list_client_hosts().expect("list")[0];
    assert_eq!(
        loaded.pairing_secret,
        "persisted-secret-value-0123456789abcdef0123"
    );
    assert!(!loaded.mesh_participate);
    assert_eq!(loaded.meta.pairing_secret_updated_at_ms, 12345);
    updated.pairing_secret = "rotated-secret-value-9876543210fedcba98765".into();
    store.upsert_client_host(&updated).expect("rotate secret");
    assert_eq!(
        store.list_client_hosts().expect("list")[0].pairing_secret,
        "rotated-secret-value-9876543210fedcba98765"
    );

    let mut peer = legacy_connected[0].clone();
    peer.pairing_secret = "peer-secret-value-0123456789abcdef01234567".into();
    store
        .upsert_connected_host(&peer)
        .expect("upsert connected secret");
    assert_eq!(
        store
            .get_connected_host("ch_legacy")
            .expect("get")
            .expect("some")
            .pairing_secret,
        "peer-secret-value-0123456789abcdef01234567"
    );

    let _ = std::fs::remove_file(&tmp);
}

#[cfg(unix)]
#[test]
fn sqlite_open_enforces_0600_permissions_on_db_and_sidecars() {
    use std::os::unix::fs::PermissionsExt;

    let base = std::env::temp_dir().join(format!("orbit_store_perm_{}", uuid::Uuid::new_v4()));
    let orbit_dir = base.join(".orbit");
    std::fs::create_dir_all(&orbit_dir).expect("mkdir .orbit");
    std::fs::set_permissions(&orbit_dir, std::fs::Permissions::from_mode(0o755)).expect("set 0755");
    let db_path = orbit_dir.join("desktop-client.sqlite");

    // 1. Fresh DB is born 0600 and `.orbit` parent dir is hardened to 0700
    let store = OrbitStore::open(&db_path).expect("open fresh store");
    let dir_mode = std::fs::metadata(&orbit_dir)
        .expect("dir meta")
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(dir_mode, 0o700);
    let db_mode = std::fs::metadata(&db_path)
        .expect("db meta")
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(db_mode, 0o600);
    drop(store);

    // 2. Pre-existing lax permissions (0644) on DB and `-wal` / `-shm` sidecars are hardened to 0600 on reopen
    let mut wal_os = db_path.as_os_str().to_os_string();
    wal_os.push("-wal");
    let wal_path = std::path::PathBuf::from(wal_os);
    let mut shm_os = db_path.as_os_str().to_os_string();
    shm_os.push("-shm");
    let shm_path = std::path::PathBuf::from(shm_os);
    std::fs::write(&wal_path, b"").expect("touch wal");
    std::fs::write(&shm_path, b"").expect("touch shm");
    for p in [&db_path, &wal_path, &shm_path] {
        std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o644)).expect("set 0644");
    }

    let _reopened = OrbitStore::open(&db_path).expect("reopen store");
    for p in [&db_path, &wal_path, &shm_path] {
        if p.exists() {
            let mode = std::fs::metadata(p).expect("meta").permissions().mode() & 0o777;
            assert_eq!(mode, 0o600, "expected 0600 on {}", p.display());
        }
    }

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn late_assistant_finalization_after_user_prompt_updates_pre_prompt_row_in_place() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();

    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_late_fin".into(),
            title: "orbit".into(),
            cwd: "/workspace/orbit".into(),
            git_branch: None,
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
                agent_id: "ag_late_fin".into(),
                workspace_id: "ws_late_fin".into(),
                cwd: "/workspace/orbit".into(),
                title: "Late Finalization Agent".into(),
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
        .expect("upsert agent");

    // Turn 1: prompt + streaming assistant reply
    let p1 = store
        .append_timeline_event(
            "ag_late_fin",
            1,
            Some("turn_1"),
            TimelinePayload::UserPrompt {
                message_id: "u1".into(),
                text: "First question".into(),
                badges: Vec::new(),
            },
        )
        .expect("p1");
    let a1_stream = store
        .append_timeline_event(
            "ag_late_fin",
            1,
            Some("turn_1"),
            TimelinePayload::AssistantMessage {
                item_id: "agy_msg_turn_1_1".into(),
                text: "DraftAnswerTokenBeforePrompt".into(),
                streaming: true,
            },
        )
        .expect("a1 stream");

    // Turn 2 prompt lands BEFORE Turn 1's `streaming: false` finalization arrives
    let p2 = store
        .append_timeline_event(
            "ag_late_fin",
            1,
            Some("turn_2"),
            TimelinePayload::UserPrompt {
                message_id: "u2".into(),
                text: "Second question".into(),
                badges: Vec::new(),
            },
        )
        .expect("p2");

    // Late finalization for Turn 1's `item_id` arrives AFTER `p2`
    let (a1_final, mutated) = store
        .append_timeline_event_deduped(
            "ag_late_fin",
            1,
            Some("turn_1"),
            TimelinePayload::AssistantMessage {
                item_id: "agy_msg_turn_1_1".into(),
                text: "FinalAnswerTokenUnique99".into(),
                streaming: false,
            },
        )
        .expect("late final");
    assert!(mutated);
    assert_eq!(
        a1_final.seq, a1_stream.seq,
        "late finalization MUST update original pre-prompt row in place"
    );

    let ag = store
        .get_agent("ag_late_fin")
        .expect("get agent")
        .expect("agent exists");
    assert_eq!(
        ag.timeline_epoch, 1,
        "in-place update must bump timeline_epoch"
    );
    assert_eq!(
        ag.latest_seq, p2.seq,
        "latest_seq must stay at p2 without inserting a duplicate row after p2"
    );

    let (events, _) = store
        .fetch_timeline_since("ag_late_fin", 0, 50)
        .expect("fetch timeline");
    assert_eq!(
        events.len(),
        3,
        "timeline must contain exactly [p1, a1_final, p2] with zero duplicate after p2"
    );
    assert_eq!(events[0].seq, p1.seq);
    assert_eq!(events[1].seq, a1_stream.seq);
    assert_eq!(events[2].seq, p2.seq);
    assert!(matches!(
        &events[1].payload,
        TimelinePayload::AssistantMessage {
            item_id,
            text,
            streaming: false,
        } if item_id == "agy_msg_turn_1_1" && text == "FinalAnswerTokenUnique99"
    ));

    // FTS5 index reflects the finalized text at the original pre-prompt seq
    let hits = store
        .search_daemon_messages("FinalAnswerTokenUnique99", 10)
        .expect("fts search");
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].seq, a1_stream.seq);

    // Re-sending the exact same finalized payload is a no-op (`mutated == false`) and does not duplicate
    let (a1_dup, mutated_dup) = store
        .append_timeline_event_deduped(
            "ag_late_fin",
            1,
            Some("turn_1"),
            TimelinePayload::AssistantMessage {
                item_id: "agy_msg_turn_1_1".into(),
                text: "FinalAnswerTokenUnique99".into(),
                streaming: false,
            },
        )
        .expect("dup final");
    assert!(!mutated_dup);
    assert_eq!(a1_dup.seq, a1_stream.seq);
    let (events_after_dup, _) = store
        .fetch_timeline_since("ag_late_fin", 0, 50)
        .expect("fetch timeline after dup");
    assert_eq!(events_after_dup.len(), 3);

    // Turn-scoped protection: a DIFFERENT turn reusing the same `item_id` MUST NOT overwrite
    // Turn 1's reply — it inserts a fresh row after `p2` instead!
    let (a2_same_id, mutated_t2) = store
        .append_timeline_event_deduped(
            "ag_late_fin",
            1,
            Some("turn_2"),
            TimelinePayload::AssistantMessage {
                item_id: "agy_msg_turn_1_1".into(),
                text: "TurnTwoDistinctAnswer".into(),
                streaming: false,
            },
        )
        .expect("turn 2 reused item_id");
    assert!(mutated_t2);
    assert!(
        a2_same_id.seq > p2.seq,
        "different turn_id must append after p2 and never clobber turn_1's row"
    );
    let (events_t2, _) = store
        .fetch_timeline_since("ag_late_fin", 0, 50)
        .expect("fetch timeline t2");
    assert_eq!(events_t2.len(), 4);
    assert!(matches!(
        &events_t2[1].payload,
        TimelinePayload::AssistantMessage { text, .. } if text == "FinalAnswerTokenUnique99"
    ));
    assert!(matches!(
        &events_t2[3].payload,
        TimelinePayload::AssistantMessage { text, .. } if text == "TurnTwoDistinctAnswer"
    ));

    // Legacy shared item IDs (e.g. `agy_msg_default`) never coalesce back across turn boundaries
    let legacy_1 = store
        .append_timeline_event(
            "ag_late_fin",
            1,
            None,
            TimelinePayload::AssistantMessage {
                item_id: "agy_msg_default".into(),
                text: "Legacy turn 2".into(),
                streaming: false,
            },
        )
        .expect("legacy 1");
    let p3 = store
        .append_timeline_event(
            "ag_late_fin",
            1,
            Some("turn_3"),
            TimelinePayload::UserPrompt {
                message_id: "u3".into(),
                text: "Third question".into(),
                badges: Vec::new(),
            },
        )
        .expect("p3");
    let (legacy_2, _) = store
        .append_timeline_event_deduped(
            "ag_late_fin",
            1,
            None,
            TimelinePayload::AssistantMessage {
                item_id: "agy_msg_default".into(),
                text: "Legacy turn 3".into(),
                streaming: false,
            },
        )
        .expect("legacy 2");
    assert!(
        legacy_2.seq > p3.seq && legacy_2.seq != legacy_1.seq,
        "legacy shared item_id must never overwrite a pre-boundary row"
    );
}

fn store_with_tail_agent() -> OrbitStore {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_1".into(),
            title: "ws".into(),
            cwd: "/tmp/tail".into(),
            git_branch: None,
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
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_tail".into(),
                workspace_id: "ws_1".into(),
                cwd: "/tmp/tail".into(),
                title: "Tail".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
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
        .expect("upsert");

    store
}

#[test]
fn deleting_an_agent_clears_its_field_versions_and_preserves_host_order() -> Result<(), StoreError>
{
    let store = store_with_tail_agent();
    let mut other = store.get_agent("ag_tail")?.expect("agent");
    other.agent_id = "other".into();
    store.upsert_agent(&other, None)?;
    let version = |id: &str| -> Result<Option<i64>, StoreError> {
        Ok(store.read_conn()?.query_row(
            "SELECT MAX(version) FROM agent_field_versions WHERE agent_id = ?1",
            [id],
            |row| row.get(0),
        )?)
    };
    store.update_agent_model("other", Some("first"), None)?;
    let first = version("other")?.expect("first version");
    store.update_agent_model("ag_tail", Some("second"), Some(true))?;
    let second = version("ag_tail")?.expect("second version");
    assert!(second > first);
    store.archive_agent_soft("ag_tail")?;
    assert_eq!(version("ag_tail")?, Some(second));
    store.delete_agent("ag_tail")?;
    assert_eq!(version("ag_tail")?, None);
    assert_eq!(version("other")?, Some(first));
    store.update_agent_model("other", Some("third"), None)?;
    assert!(version("other")?.expect("third version") > second);
    Ok(())
}

#[test]
fn deleting_an_agent_removes_only_its_provider_timelines() -> Result<(), StoreError> {
    let store = store_with_tail_agent();
    let mut other = store.get_agent("ag_tail")?.expect("parent");
    other.agent_id = "other".into();
    store.upsert_agent(&other, None)?;
    for parent in ["ag_tail", "other"] {
        for sub in ["one", "two"] {
            store.append_provider_subagent_event(
                parent,
                sub,
                TimelinePayload::AssistantThinking {
                    item_id: "step".into(),
                    text: parent.into(),
                },
            )?;
        }
    }
    store.archive_agent_soft("ag_tail")?;
    assert_eq!(store.provider_subagent_event_count("ag_tail", "one")?, 1);
    store.delete_agent("ag_tail")?;
    for sub in ["one", "two"] {
        assert_eq!(store.provider_subagent_event_count("ag_tail", sub)?, 0);
        assert_eq!(store.provider_subagent_event_count("other", sub)?, 1);
    }
    Ok(())
}

#[test]
fn status_only_updates_track_wakeups_without_appending_timeline_events() -> Result<(), StoreError> {
    let store = store_with_tail_agent();
    let agent = "ag_tail";
    store.update_agent_status(
        agent,
        &AgentStatus::Running {
            turn_id: "first".into(),
        },
    )?;
    let wakeup = AgentStatus::AutonomousWakeup {
        turn_id: "second".into(),
        source: "timer".into(),
    };
    let active = store
        .update_agent_status_without_timeline(agent, &wakeup)?
        .expect("active");
    assert_eq!(active.status, wakeup);
    assert!(active.foreground_started_at_ms.is_some());
    let settled = store
        .update_agent_status_without_timeline(agent, &AgentStatus::Idle)?
        .expect("idle");
    assert_eq!(settled.status, AgentStatus::Idle);
    assert!(settled.foreground_started_at_ms.is_none());
    assert_eq!(settled.latest_seq, 0);
    assert!(store.fetch_timeline_since(agent, 0, 10)?.0.is_empty());
    let conn = store.read_conn()?;
    for (turn, reason) in [("first", "superseded"), ("second", "idle")] {
        let ended: String = conn.query_row(
            "SELECT end_reason FROM turn_lifecycle WHERE agent_id = ?1 AND turn_id = ?2 AND state = 'ended'",
            params![agent, turn], |row| row.get(0),
        )?;
        assert_eq!(ended, reason);
    }
    Ok(())
}

#[test]
fn agent_filters_combine_parent_workspace_and_visibility() -> Result<(), StoreError> {
    let store = store_with_tail_agent();
    let mut child = store.get_agent("ag_tail")?.expect("parent");
    child.agent_id = "child".into();
    child.parent_agent_id = Some("ag_tail".into());
    child.background = true;
    store.upsert_agent(&child, None)?;
    let children = |ws, parent| store.list_agents_filtered(ws, false, true, parent);
    assert_eq!(children(None, None)?.len(), 2);
    assert_eq!(children(Some("ws_1"), None)?.len(), 2);
    assert_eq!(store.list_child_agents("ag_tail")?[0].agent_id, "child");
    assert_eq!(children(Some("ws_1"), Some("ag_tail"))?.len(), 1);
    assert!(children(Some("other"), Some("ag_tail"))?.is_empty());
    assert!(children(Some("ws_1"), Some("other"))?.is_empty());
    assert_eq!(store.list_agents(None)?.len(), 1);
    store.archive_agent_soft("child")?;
    assert!(store.list_child_agents("ag_tail")?.is_empty());
    assert_eq!(
        store
            .list_agents_filtered(Some("ws_1"), true, true, Some("ag_tail"))?
            .len(),
        1
    );
    Ok(())
}

#[test]
fn local_edits_version_only_the_requested_config_fields() -> Result<(), StoreError> {
    let store = store_with_tail_agent();
    let versions = || -> Result<Vec<(String, i64, String, String)>, StoreError> {
        let conn = store.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT field, version, updated_at, source_op_id FROM agent_field_versions
             WHERE agent_id = 'ag_tail' ORDER BY field",
        )?;
        Ok(stmt
            .query_map([], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
            })?
            .collect::<Result<_, _>>()?)
    };
    store.update_agent_fields(
        "ag_tail",
        None,
        Some(Some("model-a")),
        Some(None),
        None,
        None,
        None,
        None,
        Some(false),
    )?;
    let first = versions()?;
    assert_eq!(first.len(), 3);
    let (_, version, timestamp, _) = &first[0];
    assert!(*version > 0);
    for ((field, v, ts, op), expected) in first.iter().zip(["effort", "fast_mode", "model"]) {
        assert_eq!(field, expected);
        assert_eq!((v, ts), (version, timestamp));
        assert!(op.is_empty());
    }
    store.update_agent_fields(
        "ag_tail",
        Some("renamed"),
        None,
        None,
        None,
        None,
        None,
        None,
        None,
    )?;
    assert_eq!(versions()?, first);
    store.update_agent_model("ag_tail", None, None)?;
    let second = versions()?;
    assert_eq!(second.len(), 3);
    assert_eq!(second[..2], first[..2]);
    assert_eq!(second[2].1, version + 1);
    Ok(())
}

#[test]
fn repeated_archive_keeps_the_original_attention_until_restore() -> Result<(), StoreError> {
    let store = store_with_tail_agent();
    store.set_agent_attention("ag_tail", AttentionState::Finished)?;
    store.archive_agent_soft("ag_tail")?;
    store.archive_agent_soft("ag_tail")?;
    store.unarchive_agent("ag_tail")?;
    let restored = store.get_agent("ag_tail")?.expect("agent");
    assert_eq!(restored.attention, AttentionState::Finished);
    assert!(!restored.labels.contains_key("orbit.pre_archive_attention"));
    Ok(())
}

#[test]
fn repeated_unarchive_preserves_new_attention() -> Result<(), StoreError> {
    let store = store_with_tail_agent();
    store.archive_agent_soft("ag_tail")?;
    store.unarchive_agent("ag_tail")?;
    store.set_agent_attention("ag_tail", AttentionState::Permission)?;
    store.unarchive_agent("ag_tail")?;
    let active = store.get_agent("ag_tail")?.expect("agent");
    assert_eq!(active.attention, AttentionState::Permission);
    Ok(())
}

#[test]
fn outline_query_reads_only_this_agents_prompts_across_pages() {
    let store = store_with_tail_agent();
    let mut other = store
        .get_agent("ag_tail")
        .expect("read")
        .expect("seed agent");
    other.agent_id = "other".into();
    store.upsert_agent(&other, None).expect("second agent");
    let append = |agent: &str, text: &str, badges| {
        store
            .append_timeline_event(
                agent,
                0,
                None,
                TimelinePayload::UserPrompt {
                    message_id: text.into(),
                    text: text.into(),
                    badges,
                },
            )
            .expect("append prompt")
            .seq
    };
    let first = append(
        "ag_tail",
        "<orbit-context>hidden</orbit-context> first\n prompt",
        vec![],
    );
    append("other", "different agent", vec![]);
    append(
        "ag_tail",
        "",
        vec![PromptBadge {
            kind: "slash".into(),
            label: "/compact".into(),
            path: None,
        }],
    );
    let last = append("ag_tail", "last", vec![]);
    store
        .append_timeline_event(
            "ag_tail",
            0,
            None,
            TimelinePayload::AssistantMessage {
                item_id: "reply".into(),
                text: "tail".into(),
                streaming: false,
            },
        )
        .expect("append reply");
    assert!(
        store
            .fetch_timeline_tail_budgeted("ag_tail", 1, usize::MAX)
            .expect("tail")
            .1
    );
    assert_eq!(
        store
            .fetch_timeline_outline_prompts("ag_tail")
            .expect("outline"),
        vec![
            TimelineOutlinePrompt {
                seq: first,
                preview: "first prompt".into()
            },
            TimelineOutlinePrompt {
                seq: last,
                preview: "last".into()
            },
        ]
    );

    let all_events = store
        .fetch_timeline_since("ag_tail", 0, 100)
        .expect("all")
        .0;
    store
        .upsert_replica_timeline_events_batch_for_host("host_1", &all_events)
        .expect("replica upsert");
    let (rep_tail, rep_has_older) = store
        .fetch_replica_timeline_tail("ag_tail", 1)
        .expect("replica tail");
    assert_eq!(rep_tail.len(), 1);
    assert!(rep_has_older);
    assert_eq!(
        store
            .fetch_replica_outline_prompts("ag_tail")
            .expect("replica outline"),
        vec![
            TimelineOutlinePrompt {
                seq: first,
                preview: "first prompt".into()
            },
            TimelineOutlinePrompt {
                seq: last,
                preview: "last".into()
            },
        ]
    );
}

#[test]
fn tail_and_before_timeline_pagination_respect_limits_and_ascending_order() {
    let store = store_with_tail_agent();
    let mut seqs = Vec::new();
    for i in 1..=5 {
        let ev = store
            .append_timeline_event(
                "ag_tail",
                0,
                None,
                TimelinePayload::AssistantMessage {
                    item_id: format!("m{i}"),
                    text: format!("msg-{i}-{}", "x".repeat(400)),
                    streaming: false,
                },
            )
            .expect("append");
        seqs.push(ev.seq);
    }

    // Tail count cap returns newest 2 events in ascending order + has_older=true
    let (tail, has_older) = store
        .fetch_timeline_tail_budgeted("ag_tail", 2, usize::MAX)
        .expect("tail");
    assert!(has_older);
    assert_eq!(
        tail.iter().map(|e| e.seq).collect::<Vec<_>>(),
        vec![seqs[3], seqs[4]]
    );

    // A sync cursor narrows both the visible tail and the range checked for older events.
    let (fresh, more) = store
        .fetch_timeline_tail_since_budgeted("ag_tail", seqs[2], 2, usize::MAX)
        .expect("tail after cursor");
    assert_eq!(
        fresh.iter().map(|ev| ev.seq).collect::<Vec<_>>(),
        vec![seqs[3], seqs[4]]
    );
    assert!(!more);
    let (limited, more) = store
        .fetch_timeline_tail_since_budgeted("ag_tail", seqs[0], 5, 1)
        .expect("tail with a byte limit");
    assert_eq!(limited.len(), 1);
    assert_eq!(limited[0].seq, seqs[4]);
    assert!(more);

    // Backward page before tail[0] yields the next 2 older events in ascending order
    let (older1, more1) = store
        .fetch_timeline_before_budgeted("ag_tail", tail[0].seq, 2, usize::MAX)
        .expect("before 1");
    assert!(more1);
    assert_eq!(
        older1.iter().map(|e| e.seq).collect::<Vec<_>>(),
        vec![seqs[1], seqs[2]]
    );

    // Final backward page reaches seq[0] with has_more_older=false
    let (older2, more2) = store
        .fetch_timeline_before_budgeted("ag_tail", older1[0].seq, 10, usize::MAX)
        .expect("before 2");
    assert!(!more2);
    assert_eq!(
        older2.iter().map(|e| e.seq).collect::<Vec<_>>(),
        vec![seqs[0]]
    );

    // Replica tail & before work symmetrically
    let mut all_evs = older2;
    all_evs.extend(older1);
    all_evs.extend(tail);
    store
        .upsert_replica_timeline_events_batch(&all_evs)
        .expect("seed replica");

    let (rep_tail, rep_has_older) = store
        .fetch_replica_timeline_tail("ag_tail", 2)
        .expect("rep tail");
    assert!(rep_has_older);
    assert_eq!(
        rep_tail.iter().map(|e| e.seq).collect::<Vec<_>>(),
        vec![seqs[3], seqs[4]]
    );
    assert!(
        store
            .has_replica_timeline_before("ag_tail", rep_tail[0].seq)
            .expect("has before")
    );
    let (rep_before, rep_more) = store
        .fetch_replica_timeline_before("ag_tail", rep_tail[0].seq, 10)
        .expect("rep before");
    assert!(!rep_more);
    assert_eq!(
        rep_before.iter().map(|e| e.seq).collect::<Vec<_>>(),
        vec![seqs[0], seqs[1], seqs[2]]
    );
}

#[test]
fn agent_message_delivery_updates_patch_original_row_preserving_seq() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_1".into(),
            title: "ws".into(),
            cwd: "/tmp/w".into(),
            git_branch: None,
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
                agent_id: "ag_deliv".into(),
                workspace_id: "ws_1".into(),
                cwd: "/tmp/w".into(),
                title: "Parent".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                mode: SessionMode::AcceptEdits,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                queued_prompts: vec![],
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
            },
            None,
        )
        .expect("upsert agent");

    let ev_msg = store
        .append_timeline_event(
            "ag_deliv",
            1,
            Some("turn_fin"),
            TimelinePayload::AgentMessage {
                message_id: "fin_42".into(),
                kind: orbit_protocol::AgentMessageKind::FinishNotification,
                source_agent_id: Some("ag_child".into()),
                source_host_id: None,
                source_title: Some("Child".into()),
                event: Some("finished".into()),
                text: "Child completed".into(),
                permission_context: None,
                delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Queued),
                delivery_turn_id: Some("turn_fin".into()),
                blocking_turn_id: Some("turn_active".into()),
                queued_at_ms: Some(1_000),
                dispatched_at_ms: None,
                settled_at_ms: None,
            },
        )
        .expect("append AgentMessage");

    let ev_reply = store
        .append_timeline_event(
            "ag_deliv",
            1,
            Some("turn_active"),
            TimelinePayload::AssistantMessage {
                item_id: "msg_1".into(),
                text: "Parent active reply finished".into(),
                streaming: false,
            },
        )
        .expect("append AssistantMessage");

    let ev_disp = store
        .append_timeline_event(
            "ag_deliv",
            1,
            None,
            TimelinePayload::AgentMessageDeliveryUpdated {
                message_id: "fin_42".into(),
                status: orbit_protocol::AgentMessageDeliveryStatus::Dispatched,
                delivery_turn_id: Some("turn_fin".into()),
                blocking_turn_id: None,
                timestamp_ms: 2_500,
            },
        )
        .expect("append Dispatched");

    let ev_settled = store
        .append_timeline_event(
            "ag_deliv",
            1,
            None,
            TimelinePayload::AgentMessageDeliveryUpdated {
                message_id: "fin_42".into(),
                status: orbit_protocol::AgentMessageDeliveryStatus::Settled,
                delivery_turn_id: Some("turn_fin".into()),
                blocking_turn_id: None,
                timestamp_ms: 4_200,
            },
        )
        .expect("append Settled");

    assert!(ev_msg.seq < ev_reply.seq);
    assert!(ev_reply.seq < ev_disp.seq);
    assert!(ev_disp.seq < ev_settled.seq);

    let (events, _) = store
        .fetch_timeline_since("ag_deliv", 0, 50)
        .expect("fetch timeline");
    assert_eq!(events.len(), 4);
    assert_eq!(events[0].seq, ev_msg.seq);
    match &events[0].payload {
        TimelinePayload::AgentMessage {
            delivery_status,
            blocking_turn_id,
            queued_at_ms,
            dispatched_at_ms,
            settled_at_ms,
            ..
        } => {
            assert_eq!(
                *delivery_status,
                Some(orbit_protocol::AgentMessageDeliveryStatus::Settled)
            );
            assert!(blocking_turn_id.is_none());
            assert_eq!(*queued_at_ms, Some(1_000));
            assert_eq!(*dispatched_at_ms, Some(2_500));
            assert_eq!(*settled_at_ms, Some(4_200));
        }
        other => panic!("unexpected payload: {other:?}"),
    }

    // Verify replica table also patches in place on batch upsert
    store
        .upsert_replica_timeline_events_batch(&[
            ev_msg.clone(),
            ev_reply.clone(),
            ev_disp,
            ev_settled,
        ])
        .expect("upsert replica batch");
    let (rep_events, _) = store
        .fetch_replica_timeline_tail("ag_deliv", 10)
        .expect("fetch replica");
    match &rep_events[0].payload {
        TimelinePayload::AgentMessage {
            delivery_status,
            dispatched_at_ms,
            settled_at_ms,
            ..
        } => {
            assert_eq!(
                *delivery_status,
                Some(orbit_protocol::AgentMessageDeliveryStatus::Settled)
            );
            assert_eq!(*dispatched_at_ms, Some(2_500));
            assert_eq!(*settled_at_ms, Some(4_200));
        }
        other => panic!("unexpected replica payload: {other:?}"),
    }
}

#[test]
fn restore_queued_prompt_preserves_original_sort_order_and_created_at() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_q".into(),
            title: "Queue WS".into(),
            cwd: "/tmp/ws_q".into(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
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
                agent_id: "ag_q".into(),
                workspace_id: "ws_q".into(),
                cwd: "/tmp/ws_q".into(),
                title: "Queue Agent".into(),
                provider: ProviderKind::Codex,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Auto,
                status: AgentStatus::Running {
                    turn_id: "t1".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                queued_prompts: vec![],
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
            },
            None,
        )
        .expect("upsert agent");

    let one = store
        .enqueue_agent_prompt("ag_q", "q_one", "wire one", "one", &[])
        .expect("enqueue one");
    let two = store
        .enqueue_agent_prompt("ag_q", "q_two", "wire two", "two", &[])
        .expect("enqueue two");
    let three = store
        .enqueue_agent_prompt("ag_q", "q_three", "wire three", "three", &[])
        .expect("enqueue three");

    // Taking head (`one`) and restoring it must return it to index 0 with original created_at.
    let taken_one = store
        .take_queued_prompt("ag_q", &one.queue_id)
        .expect("take one")
        .expect("one present");
    let restored_one = store
        .restore_queued_prompt("ag_q", &taken_one)
        .expect("restore one");
    assert_eq!(restored_one.created_at, one.created_at);
    let ids: Vec<String> = store
        .get_agent("ag_q")
        .expect("get agent")
        .expect("agent")
        .queued_prompts
        .into_iter()
        .map(|q| q.queue_id)
        .collect();
    assert_eq!(ids, vec!["q_one", "q_two", "q_three"]);

    // Taking middle (`two`) and restoring it must return it between `one` and `three`.
    let taken_two = store
        .take_queued_prompt("ag_q", &two.queue_id)
        .expect("take two")
        .expect("two present");
    let restored_two = store
        .restore_queued_prompt("ag_q", &taken_two)
        .expect("restore two");
    assert_eq!(restored_two.created_at, two.created_at);
    let ids_after_mid: Vec<String> = store
        .get_agent("ag_q")
        .expect("get agent")
        .expect("agent")
        .queued_prompts
        .into_iter()
        .map(|q| q.queue_id)
        .collect();
    assert_eq!(ids_after_mid, vec!["q_one", "q_two", "q_three"]);
    assert_eq!(three.queue_id, "q_three");

    // R3-04: Taking middle (`two`), reordering remaining to `[three, one]` (sort_order 1, 2),
    // then restoring `two` (sort_order 2) MUST shift colliding `sort_order`s so all sort_orders
    // remain strictly unique (1, 2, 3) and `two` restores at slot 2 (`[three, two, one]`)!
    let taken_two_again = store
        .take_queued_prompt("ag_q", &two.queue_id)
        .expect("take two again")
        .expect("two present");
    let reordered = store
        .reorder_queued_prompts("ag_q", &["q_three".into(), "q_one".into()])
        .expect("reorder remaining");
    assert!(reordered);
    let restored_after_reorder = store
        .restore_queued_prompt("ag_q", &taken_two_again)
        .expect("restore two after concurrent reorder");
    assert_eq!(restored_after_reorder.created_at, two.created_at);
    let ids_after_reorder: Vec<String> = store
        .get_agent("ag_q")
        .expect("get agent")
        .expect("agent")
        .queued_prompts
        .into_iter()
        .map(|q| q.queue_id)
        .collect();
    assert_eq!(ids_after_reorder, vec!["q_three", "q_two", "q_one"]);
    let s_three = store
        .peek_queued_prompt("ag_q", "q_three")
        .expect("peek three")
        .expect("three")
        .sort_order;
    let s_two = store
        .peek_queued_prompt("ag_q", "q_two")
        .expect("peek two")
        .expect("two")
        .sort_order;
    let s_one = store
        .peek_queued_prompt("ag_q", "q_one")
        .expect("peek one")
        .expect("one")
        .sort_order;
    assert_eq!((s_three, s_two, s_one), (1, 2, 3));

    // R3-04 / R4-04: `rollback_unbroadcast_user_prompt` removes unbroadcast UserPrompt,
    // FTS5 search index entry, checkpoint, and restores `latest_seq` and `read_seq`.
    let ev = store
        .append_timeline_event(
            "ag_q",
            1,
            Some("t_rb"),
            TimelinePayload::UserPrompt {
                message_id: "u_q_rb".into(),
                text: "rollback_unique_fts_token".into(),
                badges: vec![],
            },
        )
        .expect("append prompt");
    assert_eq!(
        store
            .search_daemon_messages_scoped("rollback_unique_fts_token", Some("ag_q"), 10)
            .expect("fts before rollback")
            .len(),
        1
    );
    store
        .save_turn_checkpoint("ag_q", ev.seq, Some("t_rb"), "deadbeef")
        .expect("save cp");
    let _ = store.mark_agent_read_seq("ag_q", Some(ev.seq));
    store
        .rollback_unbroadcast_user_prompt("ag_q", ev.seq, 0, 0)
        .expect("rollback user prompt");
    let (evs_after_rb, _) = store
        .fetch_timeline_since("ag_q", 0, 10)
        .expect("fetch timeline");
    assert!(evs_after_rb.is_empty());
    assert!(
        store
            .search_daemon_messages_scoped("rollback_unique_fts_token", Some("ag_q"), 10)
            .expect("fts after rollback")
            .is_empty(),
        "rollback_unbroadcast_user_prompt must delete matching FTS5 row inside same tx (R4-04)"
    );
    assert!(
        store
            .get_turn_checkpoint("ag_q", ev.seq)
            .expect("get cp")
            .is_none()
    );
    let ag_rb = store.get_agent("ag_q").expect("get").expect("ag");
    assert_eq!(ag_rb.latest_seq, 0);
    assert_eq!(ag_rb.read_seq, 0);

    // R4-04: `commit_protective_queued_prompt_atomic` aborts cleanly when `on_before_commit`
    // returns Err, leaving 0 visible timeline rows, 0 FTS5 hits, 0 checkpoints, and exact
    // original queue order/timestamps; succeeding commits all mutations atomically.
    let abort_res: Result<ProtectiveQueueCommitOutcome, StoreError> = store
        .commit_protective_queued_prompt_atomic(
            ProtectiveQueueCommitRequest {
                agent_id: "ag_q",
                queue_id: "q_three",
                turn_id: "t_atomic_abort",
                message_id: "u_q_q_three",
                visible_text: "atomic_abort_unique_fts_token",
                badges: vec![],
                tree_oid: Some("cafebabe"),
            },
            |_ev| {
                Err(StoreError::InvalidArgument(
                    "simulated driver retirement".into(),
                ))
            },
        );
    assert!(abort_res.is_err());
    let (evs_after_abort, _) = store
        .fetch_timeline_since("ag_q", 0, 10)
        .expect("fetch after abort");
    assert!(evs_after_abort.is_empty());
    assert!(
        store
            .search_daemon_messages_scoped("atomic_abort_unique_fts_token", Some("ag_q"), 10)
            .expect("fts after atomic abort")
            .is_empty()
    );
    let ag_after_abort = store.get_agent("ag_q").expect("get").expect("ag");
    assert_eq!(ag_after_abort.latest_seq, 0);
    assert_eq!(ag_after_abort.read_seq, 0);
    let ids_after_abort: Vec<String> = ag_after_abort
        .queued_prompts
        .iter()
        .map(|q| q.queue_id.clone())
        .collect();
    assert_eq!(ids_after_abort, vec!["q_three", "q_two", "q_one"]);

    let commit_res: Result<ProtectiveQueueCommitOutcome, StoreError> = store
        .commit_protective_queued_prompt_atomic(
            ProtectiveQueueCommitRequest {
                agent_id: "ag_q",
                queue_id: "q_three",
                turn_id: "t_atomic_ok",
                message_id: "u_q_q_three",
                visible_text: "atomic_commit_unique_fts_token",
                badges: vec![],
                tree_oid: Some("cafebabe"),
            },
            |_ev| Ok(()),
        );
    let committed_ev = match commit_res.expect("atomic commit must succeed") {
        ProtectiveQueueCommitOutcome::Committed(ev) => *ev,
        other => panic!("expected Committed, got {other:?}"),
    };
    assert!(committed_ev.seq >= 2);
    assert_eq!(
        store
            .search_daemon_messages_scoped("atomic_commit_unique_fts_token", Some("ag_q"), 10)
            .expect("fts after atomic commit")
            .len(),
        1
    );
    let ag_after_commit = store.get_agent("ag_q").expect("get").expect("ag");
    assert_eq!(ag_after_commit.latest_seq, committed_ev.seq);
    assert_eq!(ag_after_commit.read_seq, committed_ev.seq);
    let ids_after_commit: Vec<String> = ag_after_commit
        .queued_prompts
        .iter()
        .map(|q| q.queue_id.clone())
        .collect();
    assert_eq!(ids_after_commit, vec!["q_two", "q_one"]);

    // R5-08: Distinct cross-device queue IDs created at the exact same millisecond both
    // persist cleanly without `INSERT OR REPLACE` overwriting the first device's prompt.
    let dev_a = store
        .enqueue_agent_prompt(
            "ag_q",
            "q_1234567890123_aaaa1111_1_deadbeef0001",
            "device A prompt",
            "device A prompt",
            &[],
        )
        .expect("enqueue dev A");
    let dev_b = store
        .enqueue_agent_prompt(
            "ag_q",
            "q_1234567890123_bbbb2222_1_cafebabe0002",
            "device B prompt",
            "device B prompt",
            &[],
        )
        .expect("enqueue dev B");
    assert_ne!(dev_a.queue_id, dev_b.queue_id);
    let ag_both = store.get_agent("ag_q").expect("get").expect("ag");
    assert!(
        ag_both
            .queued_prompts
            .iter()
            .any(|q| q.display_text == "device A prompt")
    );
    assert!(
        ag_both
            .queued_prompts
            .iter()
            .any(|q| q.display_text == "device B prompt")
    );
}

#[test]
fn n22_01_and_r22_06_partial_index_benchmark_and_atomic_ambiguity() {
    let uniq = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!("o_r22_store_{}_{uniq}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let db = dir.join("orbit.db");
    let store = OrbitStore::open(&db).expect("open store");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_n22".into(),
            title: "N22".into(),
            cwd: dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws");
    let mk_ag = |id: &str| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_n22".into(),
        cwd: dir.to_string_lossy().to_string(),
        title: id.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        queued_prompts: Vec::new(),
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
    };
    store.upsert_agent(&mk_ag("ag_1k"), None).expect("ag_1k");
    store.upsert_agent(&mk_ag("ag_10k"), None).expect("ag_10k");
    store
        .upsert_agent(&mk_ag("ag_r22_06"), None)
        .expect("ag_r22_06");

    // --- N22-01 Part A: Verify SQLite uses the partial index
    // `idx_timeline_events_unseq_open_assistant` for cursor-advance backfill!
    {
        let conn = store.conn.lock().expect("lock");
        let mut stmt = conn
            .prepare(
                "EXPLAIN QUERY PLAN
                 SELECT seq, payload_json
                 FROM timeline_events
                 WHERE agent_id = 'ag_10k'
                   AND event_type = 'assistant_message'
                   AND source_shim_seq = 0
                   AND json_extract(payload_json, '$.streaming') = 1",
            )
            .expect("explain");
        let details: Vec<String> = stmt
            .query_map([], |r| r.get::<_, String>(3))
            .expect("query plan")
            .flatten()
            .collect();
        assert!(
            details
                .iter()
                .any(|d| d.contains("idx_timeline_events_unseq_open_assistant")),
            "N22-01: cursor-advance backfill query must use partial index, plan={details:?}"
        );
    }

    // --- N22-01 Part B: Populate 1,000 and 10,000 finalized legacy (~1 KiB) rows and measure
    // 51 consecutive `set_agent_shim_cursor_for_generation` calls.
    let body_1k = "L".repeat(1024);
    let payload_fin = serde_json::to_string(&TimelinePayload::AssistantMessage {
        item_id: "legacy_fin".into(),
        text: body_1k.clone(),
        streaming: false,
    })
    .expect("ser");
    {
        let mut conn = store.conn.lock().expect("lock");
        let tx = conn.transaction().expect("tx");
        for (aid, seq_base, count) in [("ag_1k", 1i64, 1_000i64), ("ag_10k", 100_000i64, 10_000i64)]
        {
            let mut ins = tx
                .prepare(
                    "INSERT INTO timeline_events (agent_id, seq, epoch, turn_id, timestamp, payload_json, event_type, coalesce_key, source_shim_seq, source_shim_gen)
                     VALUES (?1, ?2, 1, 't_hist', '2026-01-01T00:00:00Z', ?3, 'assistant_message', ?4, 0, '')",
                )
                .expect("prep");
            for i in 0..count {
                ins.execute(params![
                    aid,
                    seq_base + i,
                    payload_fin,
                    format!("item_id:fin_{i}")
                ])
                .expect("ins");
            }
        }
        tx.commit().expect("commit bulk");
    }
    // Also insert 1 genuine unsequenced open legacy row on `ag_1k` to verify backfill still works!
    let _ = store
        .append_timeline_event_deduped_with_shim_source(
            "ag_1k",
            1,
            Some("t_open"),
            TimelinePayload::AssistantMessage {
                item_id: "legacy_open_1".into(),
                text: "still streaming".into(),
                streaming: true,
            },
            0,
            "",
        )
        .expect("open legacy");

    store
        .reset_agent_shim_generation("ag_1k", "gen_1k")
        .expect("reset 1k");
    store
        .reset_agent_shim_generation("ag_10k", "gen_10k")
        .expect("reset 10k");

    let bench_51 = |aid: &str, shim_gen: &str| -> u128 {
        let mut samples = Vec::with_capacity(51);
        for seq in 1..=51u64 {
            let t0 = std::time::Instant::now();
            let updated = store
                .set_agent_shim_cursor_for_generation(aid, shim_gen, seq)
                .expect("advance cursor");
            assert!(updated);
            samples.push(t0.elapsed().as_micros());
        }
        samples.sort_unstable();
        samples[samples.len() / 2]
    };
    let med_1k_us = bench_51("ag_1k", "gen_1k");
    let med_10k_us = bench_51("ag_10k", "gen_10k");
    eprintln!(
        "N22-01 cursor-advance medians (51 calls): 1k_legacy={med_1k_us}us, 10k_legacy={med_10k_us}us"
    );
    // Verify the genuine open legacy row on `ag_1k` WAS backfilled with `source_shim_seq = 1`!
    let open_after =
        store.list_open_streaming_assistant_segments_with_source("ag_1k", Some("t_open"));
    assert_eq!(open_after.len(), 1);
    assert_eq!(open_after[0].source_shim_seq, 1);
    assert_eq!(open_after[0].source_shim_gen, "gen_1k");
    // 10k finalized legacy rows must remain flat O(1) (no 10x linear degradation).
    let allowed_10k_us = (med_1k_us.saturating_mul(4)).max(1_000);
    assert!(
        med_10k_us <= allowed_10k_us,
        "N22-01: 10k legacy finalized history cursor median ({med_10k_us}us) must stay flat vs 1k ({med_1k_us}us, cap={allowed_10k_us}us)"
    );

    // --- R22-06: Atomic rollback on Notice INSERT failure + self-heal for pre-existing marker.
    {
        let conn = store.conn.lock().expect("lock");
        conn.execute_batch(
            "CREATE TRIGGER trig_r22_06_fail_notice
             BEFORE INSERT ON timeline_events
             WHEN NEW.agent_id = 'ag_r22_06' AND NEW.event_type = 'notice'
             BEGIN
                 SELECT RAISE(ABORT, 'injected_r22_06_notice_fail');
             END;",
        )
        .expect("create trigger");
    }
    let fail_res = store.commit_ambiguous_legacy_segment_atomic(
        "ag_r22_06",
        "acp_msg_t1_1",
        Some("t1"),
        "AAA-prefix",
        272,
        18,
    );
    assert!(
        fail_res.is_err(),
        "R22-06: Notice INSERT failure must propagate Err"
    );
    assert!(
        store.list_ambiguous_legacy_segments("ag_r22_06").is_empty(),
        "R22-06: failed atomic commit must roll back ambiguous_legacy_segments marker"
    );
    assert!(
        !store.has_legacy_reconcile_notice("ag_r22_06", "acp_msg_t1_1"),
        "R22-06: no Notice committed on rollback"
    );
    {
        let conn = store.conn.lock().expect("lock");
        conn.execute_batch("DROP TRIGGER trig_r22_06_fail_notice;")
            .expect("drop trigger");
    }
    let (preserved, notice) = store
        .commit_ambiguous_legacy_segment_atomic(
            "ag_r22_06",
            "acp_msg_t1_1",
            Some("t1"),
            "AAA-prefix",
            272,
            18,
        )
        .expect("atomic commit after recovery");
    assert!(preserved.is_some());
    assert!(notice.is_some());
    assert!(
        store
            .list_ambiguous_legacy_segments("ag_r22_06")
            .contains("acp_msg_t1_1")
    );
    assert!(store.has_legacy_reconcile_notice("ag_r22_06", "acp_msg_t1_1"));

    // Second commit is idempotent (no duplicate Notice).
    let (_, notice_dup) = store
        .commit_ambiguous_legacy_segment_atomic(
            "ag_r22_06",
            "acp_msg_t1_1",
            Some("t1"),
            "AAA-prefix",
            272,
            18,
        )
        .expect("idempotent commit");
    assert!(notice_dup.is_none());

    // Pre-existing half-committed marker (flag without Notice) self-heals to exactly 1 Notice!
    store
        .record_ambiguous_legacy_segment("ag_r22_06", "acp_msg_t2_1", Some("t2"), 300, 40)
        .expect("seed half-committed flag");
    assert!(!store.has_legacy_reconcile_notice("ag_r22_06", "acp_msg_t2_1"));
    let healed_1 = store
        .ensure_ambiguous_legacy_reconcile_notices("ag_r22_06")
        .expect("self-heal");
    assert_eq!(healed_1.len(), 1);
    assert!(store.has_legacy_reconcile_notice("ag_r22_06", "acp_msg_t2_1"));
    let healed_2 = store
        .ensure_ambiguous_legacy_reconcile_notices("ag_r22_06")
        .expect("self-heal idempotent");
    assert!(healed_2.is_empty());

    drop(store);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn r23_02_get_resolved_permission_decision_reads_table_and_timeline_fallback() {
    let dir = std::env::temp_dir().join(format!("orbit_r23_02_store_{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let db = dir.join("orbit.db");
    let store = OrbitStore::open(&db).expect("open store");
    let now = Utc::now();
    let ws = WorkspaceSummary {
        workspace_id: "ws_r23_02".into(),
        title: "R23-02 Store".into(),
        cwd: dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: WorkspaceSetupStatus::default(),
        mission_goal: None,
        project_root: None,
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    };
    store.upsert_workspace(&ws).expect("upsert ws");
    let agent = AgentSummary {
        agent_id: "ag_r23_02".into(),
        workspace_id: "ws_r23_02".into(),
        cwd: dir.to_string_lossy().to_string(),
        title: "R23-02 Store".into(),
        provider: ProviderKind::Acp,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        queued_prompts: Vec::new(),
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
    };
    store.upsert_agent(&agent, None).expect("upsert agent");

    assert_eq!(
        store
            .get_resolved_permission_decision("ag_r23_02", "perm_missing")
            .expect("missing"),
        None
    );

    // Primary path: `resolved_permission_requests` committed by `commit_permission_resolution_atomic`.
    let _ = store
        .commit_permission_resolution_atomic(
            "ag_r23_02",
            "perm_table",
            "deny",
            "gen_1",
            5,
            "20",
            true,
        )
        .expect("commit atomic");
    assert_eq!(
        store
            .get_resolved_permission_decision("ag_r23_02", "perm_table")
            .expect("from table")
            .as_deref(),
        Some("deny")
    );

    // Fallback path: legacy / timeline-only `permission_resolved` without a table row.
    let _ = store
        .append_timeline_event(
            "ag_r23_02",
            1,
            Some("turn_1"),
            TimelinePayload::PermissionResolved {
                request_id: "perm_timeline_only".into(),
                decision: "allow".into(),
            },
        )
        .expect("append timeline");
    assert_eq!(
        store
            .get_resolved_permission_decision("ag_r23_02", "perm_timeline_only")
            .expect("from timeline fallback")
            .as_deref(),
        Some("allow")
    );

    drop(store);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn r35_01_02_shim_rpc_id_watermarks_survive_pruning_and_rollback_on_trigger_rejection() {
    let dir =
        std::env::temp_dir().join(format!("orbit_r35_store_{}", uuid::Uuid::new_v4().simple()));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let db_path = dir.join("orbit.db");
    let store = OrbitStore::open(&db_path).expect("open store");

    let user_ver: i64 = {
        let conn = store.conn.lock().expect("lock");
        conn.query_row("PRAGMA user_version", [], |r| r.get(0))
            .expect("user_version")
    };
    assert_eq!(user_ver, 6);

    let now = Utc::now();
    let ws = WorkspaceSummary {
        workspace_id: "ws_r35_store".into(),
        title: "R35 Store".into(),
        cwd: "/tmp".into(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: WorkspaceSetupStatus::default(),
        mission_goal: None,
        project_root: None,
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    };
    store.upsert_workspace(&ws).expect("upsert ws");
    let ag = AgentSummary {
        agent_id: "ag_r35_wm".into(),
        workspace_id: "ws_r35_store".into(),
        cwd: "/tmp".into(),
        title: "R35 WM".into(),
        provider: ProviderKind::Acp,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        queued_prompts: Vec::new(),
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
    };
    store.upsert_agent(&ag, None).expect("upsert agent");
    store
        .reset_agent_shim_generation_with_instance("ag_r35_wm", "gen_1", "inst_1")
        .expect("reset gen");

    // Fresh watermark starts absent (`None`), then advances strictly monotonically:
    // 1 (init) -> 2 (session/new) -> 3 (prompt) -> reattach 100_000 -> pruned -> 100_001!
    assert_eq!(
        store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
        None
    );
    assert_eq!(
        store
            .reserve_shim_rpc_id("ag_r35_wm", "gen_1", "inst_1", 1)
            .expect("init"),
        1
    );
    assert_eq!(
        store
            .reserve_shim_rpc_id("ag_r35_wm", "gen_1", "inst_1", 2)
            .expect("sess"),
        2
    );
    let p1 = store
        .reserve_and_persist_shim_rpc_binding(
            "ag_r35_wm",
            "gen_1",
            "inst_1",
            3,
            "prompt",
            "turn_a",
            "session/prompt",
        )
        .expect("p1");
    assert_eq!(p1, 3);
    store
        .mark_shim_rpc_binding_resolved("ag_r35_wm", "gen_1", "inst_1", "n:3", 4)
        .expect("resolve 3");
    assert!(
        store
            .set_agent_shim_cursor_for_generation("ag_r35_wm", "gen_1", 4)
            .expect("cursor 4")
    );
    assert!(
        store
            .list_shim_rpc_bindings("ag_r35_wm", "gen_1", "inst_1")
            .is_empty()
    );
    assert_eq!(
        store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
        Some(4)
    );

    // Cold reattach #1 with floor 100_000 -> allocates 100_000, advances watermark to 100_001.
    let p2 = store
        .reserve_and_persist_shim_rpc_binding(
            "ag_r35_wm",
            "gen_1",
            "inst_1",
            100_000,
            "prompt",
            "turn_b",
            "session/prompt",
        )
        .expect("p2");
    assert_eq!(p2, 100_000);
    store
        .mark_shim_rpc_binding_resolved("ag_r35_wm", "gen_1", "inst_1", "n:100000", 6)
        .expect("resolve 100000");
    assert!(
        store
            .set_agent_shim_cursor_for_generation("ag_r35_wm", "gen_1", 6)
            .expect("cursor 6")
    );
    assert!(
        store
            .list_shim_rpc_bindings("ag_r35_wm", "gen_1", "inst_1")
            .is_empty()
    );
    assert_eq!(
        store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
        Some(100_001)
    );

    // Cold reattach #2 with floor 100_000 MUST allocate 100_001 (NEVER repeat 100_000!).
    let p3 = store
        .reserve_and_persist_shim_rpc_binding(
            "ag_r35_wm",
            "gen_1",
            "inst_1",
            100_000,
            "prompt",
            "turn_c",
            "session/prompt",
        )
        .expect("p3");
    assert_eq!(p3, 100_001);
    assert_eq!(
        store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
        Some(100_002)
    );

    // Trigger rejecting ONLY `method = 'session/set_model'` rolls back atomically while
    // `session/prompt` still succeeds!
    {
        let conn = store.conn.lock().expect("lock");
        conn.execute(
            "CREATE TRIGGER reject_set_model BEFORE INSERT ON shim_rpc_bindings
             WHEN NEW.method = 'session/set_model'
             BEGIN
                 SELECT RAISE(ABORT, 'blocked session/set_model');
             END;",
            [],
        )
        .expect("trigger");
    }
    assert!(
        store
            .reserve_and_persist_shim_rpc_binding(
                "ag_r35_wm",
                "gen_1",
                "inst_1",
                100_002,
                "control",
                "",
                "session/set_model",
            )
            .is_err()
    );
    assert_eq!(
        store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
        Some(100_002),
        "rejected insert must roll back watermark"
    );
    // R36-02: Atomic batch where item 1 (`session/set_mode`) is allowed and item 2
    // (`session/set_model`) is rejected MUST roll back BOTH rows AND watermark!
    assert!(
        store
            .reserve_and_persist_shim_rpc_bindings_batch(
                "ag_r35_wm",
                "gen_1",
                "inst_1",
                100_002,
                &[
                    ("control", "", "session/set_mode"),
                    ("control", "", "session/set_model"),
                ],
            )
            .is_err()
    );
    assert_eq!(
        store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
        Some(100_002),
        "R36-02: rejected batch must roll back watermark"
    );
    assert_eq!(
        store
            .list_shim_rpc_bindings("ag_r35_wm", "gen_1", "inst_1")
            .len(),
        1,
        "R36-02: rejected batch must leave 0 new bindings (only prior p3)"
    );
    // Clean batch with 2 allowed items allocates contiguous IDs atomically.
    let batch_ids = store
        .reserve_and_persist_shim_rpc_bindings_batch(
            "ag_r35_wm",
            "gen_1",
            "inst_1",
            100_002,
            &[
                ("control", "", "session/set_mode"),
                ("control", "", "session/set_config_option"),
            ],
        )
        .expect("allowed batch succeeds");
    assert_eq!(batch_ids, vec![100_002, 100_003]);
    assert_eq!(
        store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
        Some(100_004)
    );
    assert_eq!(
        store
            .list_shim_rpc_bindings("ag_r35_wm", "gen_1", "inst_1")
            .len(),
        3
    );
    let p4 = store
        .reserve_and_persist_shim_rpc_binding(
            "ag_r35_wm",
            "gen_1",
            "inst_1",
            100_002,
            "prompt",
            "turn_d",
            "session/prompt",
        )
        .expect("prompt still persists");
    assert_eq!(p4, 100_004);

    store.delete_agent("ag_r35_wm").expect("delete agent");
    assert_eq!(
        store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
        None
    );
    assert!(
        store
            .list_shim_rpc_bindings("ag_r35_wm", "gen_1", "inst_1")
            .is_empty()
    );

    drop(store);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn r37_01_02_control_operations_atomic_persist_settle_and_reconcile() {
    let dir = std::env::temp_dir().join(format!("orbit_r37_ops_{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let db = dir.join("orbit.db");
    let store = OrbitStore::open(&db).expect("open");
    let now = Utc::now();
    let ws = WorkspaceSummary {
        workspace_id: "ws_r37".into(),
        title: "R37".into(),
        cwd: dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: WorkspaceSetupStatus::default(),
        mission_goal: None,
        project_root: None,
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    };
    store.upsert_workspace(&ws).expect("ws");
    let ag = AgentSummary {
        agent_id: "ag_r37".into(),
        workspace_id: "ws_r37".into(),
        cwd: dir.to_string_lossy().to_string(),
        title: "R37".into(),
        provider: ProviderKind::Acp,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        queued_prompts: Vec::new(),
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
    };
    store.upsert_agent(&ag, None).expect("ag");

    // 1. Atomic batch persists bindings + control_operations (`reserved`) + stamped payloads!
    let plan_json = serde_json::to_string(&SessionMode::Plan).expect("ser");
    let rows = store
        .reserve_and_persist_control_op_batch_with_payloads(
            "ag_r37",
            "gen_1",
            "inst_1",
            4,
            Some("ctrl_op_1"),
            &[
                ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_mode",
                    target_field: "mode",
                    target_value: &plan_json,
                    wire_template_json:
                        r#"{"jsonrpc":"2.0","method":"session/set_mode","params":{"modeId":"plan"}}"#,
                },
                ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_model",
                    target_field: "model",
                    target_value: "new37",
                    wire_template_json:
                        r#"{"jsonrpc":"2.0","method":"session/set_model","params":{"modelId":"new37"}}"#,
                },
            ],
        )
        .expect("batch");
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0].0, 4);
    assert_eq!(rows[1].0, 5);
    assert!(rows[1].2.contains("\"id\":5"));
    let pending_init = store.list_pending_shim_control_operations("ag_r37", "gen_1", "inst_1");
    assert_eq!(pending_init.len(), 2);
    assert_eq!(pending_init[0].status, "reserved");
    assert_eq!(pending_init[1].status, "reserved");
    assert!(
        store
            .mark_shim_control_op_item_dispatched("ctrl_op_1", 0)
            .expect("dispatch 0")
    );
    // Deduplicated at-most-once guard: second mark returns false!
    assert!(
        !store
            .mark_shim_control_op_item_dispatched("ctrl_op_1", 0)
            .expect("dispatch 0 dup")
    );

    // 2. Settling item 0 (`applied`) updates `agents.mode_json` AND yields next reserved item 1!
    let s0 = store
        .settle_shim_control_op_item("ag_r37", "gen_1", "inst_1", "n:4", "applied", "", 10)
        .expect("settle 0")
        .expect("some");
    assert_eq!(s0.item.status, "applied");
    assert!(s0.applied_to_agent);
    assert_eq!(s0.next_reserved_item.as_ref().map(|n| n.sub_index), Some(1));
    assert_eq!(
        store.get_agent("ag_r37").expect("get").expect("ag").mode,
        SessionMode::Plan
    );
    assert_eq!(
        store.get_agent("ag_r37").expect("get").expect("ag").model,
        None
    );

    // Cold-reattach recovery scan finds resumable item 1 when item 0 is applied & item 1 reserved!
    let resumable = store
        .reconcile_and_list_resumable_shim_control_ops("ag_r37", "gen_1", "inst_1")
        .expect("reconcile");
    assert_eq!(resumable.len(), 1);
    assert_eq!(resumable[0].sub_index, 1);
    assert!(
        store
            .mark_shim_control_op_item_dispatched("ctrl_op_1", 1)
            .expect("dispatch 1")
    );

    // 3. Settling item 1 (`rejected`) marks op rejected and leaves `agents.model == None`!
    let s1 = store
        .settle_shim_control_op_item(
            "ag_r37",
            "gen_1",
            "inst_1",
            "n:5",
            "rejected",
            "-32602: model unavailable",
            11,
        )
        .expect("settle 1")
        .expect("some");
    assert_eq!(s1.item.status, "rejected");
    assert!(!s1.applied_to_agent);
    assert_eq!(s1.item.error_message, "-32602: model unavailable");
    assert_eq!(
        store.get_agent("ag_r37").expect("get").expect("ag").model,
        None
    );

    // 4. Lookup by op_id returns both settled rows with aggregate `partially_applied`.
    let items = store
        .get_shim_control_operation_by_op_id("ctrl_op_1")
        .expect("get op");
    assert_eq!(items.len(), 2);
    assert_eq!(items[0].status, "applied");
    assert_eq!(items[1].status, "rejected");
    assert_eq!(
        compute_control_op_aggregate_status(&items),
        "partially_applied"
    );
    assert!(
        store
            .list_pending_shim_control_operations("ag_r37", "gen_1", "inst_1")
            .is_empty()
    );

    // 4b. Rejecting step 0 atomically cancels reserved step 1 inside the SAME IMMEDIATE tx!
    let rows_rej = store
        .reserve_and_persist_control_op_batch_with_payloads(
            "ag_r37",
            "gen_1",
            "inst_1",
            6,
            Some("ctrl_op_rej_batch"),
            &[
                ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_mode",
                    target_field: "mode",
                    target_value: &plan_json,
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_mode"}"#,
                },
                ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_model",
                    target_field: "model",
                    target_value: "never-sent",
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                },
            ],
        )
        .expect("batch rej");
    assert_eq!(rows_rej[0].0, 6);
    assert_eq!(rows_rej[1].0, 7);
    assert!(
        store
            .mark_shim_control_op_item_dispatched("ctrl_op_rej_batch", 0)
            .expect("disp 0")
    );
    let sr0 = store
        .settle_shim_control_op_item(
            "ag_r37",
            "gen_1",
            "inst_1",
            "n:6",
            "rejected",
            "mode rejected",
            12,
        )
        .expect("settle rej 0")
        .expect("some");
    assert_eq!(sr0.item.status, "rejected");
    assert!(sr0.next_reserved_item.is_none());
    let rej_items = store
        .get_shim_control_operation_by_op_id("ctrl_op_rej_batch")
        .expect("get rej");
    assert_eq!(rej_items[0].status, "rejected");
    assert_eq!(rej_items[1].status, "cancelled");
    assert_eq!(compute_control_op_aggregate_status(&rej_items), "rejected");

    // 5. Out-of-order late apply for older rpc_id cannot overwrite newer applied model!
    let ids2 = store
        .reserve_and_persist_control_op_batch(
            "ag_r37",
            "gen_1",
            "inst_1",
            8,
            Some("ctrl_op_old"),
            &[("control", "", "session/set_model", "model", "older")],
        )
        .expect("old");
    let ids3 = store
        .reserve_and_persist_control_op_batch(
            "ag_r37",
            "gen_1",
            "inst_1",
            9,
            Some("ctrl_op_new"),
            &[("control", "", "session/set_model", "model", "newer")],
        )
        .expect("new");
    assert_eq!(ids2, vec![8]);
    assert_eq!(ids3, vec![9]);
    let s_new = store
        .settle_shim_control_op_item("ag_r37", "gen_1", "inst_1", "n:9", "applied", "", 20)
        .expect("settle new")
        .expect("some");
    assert!(s_new.applied_to_agent);
    assert_eq!(
        store
            .get_agent("ag_r37")
            .expect("get")
            .expect("ag")
            .model
            .as_deref(),
        Some("newer")
    );
    let s_old = store
        .settle_shim_control_op_item("ag_r37", "gen_1", "inst_1", "n:8", "applied", "", 21)
        .expect("settle old")
        .expect("some");
    assert!(!s_old.applied_to_agent);
    assert_eq!(
        store
            .get_agent("ag_r37")
            .expect("get")
            .expect("ag")
            .model
            .as_deref(),
        Some("newer"),
        "late older applied op must not overwrite newer applied model"
    );

    store.delete_agent("ag_r37").expect("delete");
    assert!(
        store
            .get_shim_control_operation_by_op_id("ctrl_op_1")
            .expect("after delete")
            .is_empty()
    );
    drop(store);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn r39_01_02_03_04_store_supersede_resend_dead_exit_and_0600_handoff() {
    let dir = std::env::temp_dir().join(format!(
        "orbit_store_r39_{}_{}",
        std::process::id(),
        Utc::now().timestamp_nanos_opt().unwrap_or(0)
    ));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let db = dir.join("r39.db");
    let store = OrbitStore::open(&db).expect("open");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r39".into(),
            title: "ws".into(),
            cwd: dir.to_string_lossy().to_string(),
            git_branch: None,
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
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_r39".into(),
                workspace_id: "ws_r39".into(),
                cwd: dir.to_string_lossy().to_string(),
                title: "R39".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                latest_seq: 0,
                created_at: now,
                updated_at: now,
                effort: None,
                parent_host_id: None,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                timeline_epoch: 0,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                fast_mode: false,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
            None,
        )
        .expect("agent");

    // R39-01: Op1 (model=old, effort=high, mode=plan) vs Op2 (model=new, effort=low).
    // When Op2 applies effort=low, claiming Op1's effort=high must atomically cancel it as
    // Superseded and return Op1's non-superseded next_reserved_item (mode=plan)!
    let high_json = serde_json::to_string(&ReasoningEffort::High).expect("high");
    let low_json = serde_json::to_string(&ReasoningEffort::Low).expect("low");
    let plan_json = serde_json::to_string(&SessionMode::Plan).expect("plan");
    store
        .reserve_and_persist_control_op_batch_with_payloads(
            "ag_r39",
            "g1",
            "i1",
            1,
            Some("op1"),
            &[
                ControlOpBatchItem {
                    kind: "control_claude",
                    turn_id: "",
                    method: "set_model",
                    target_field: "model",
                    target_value: "old",
                    wire_template_json: r#"{"type":"control_request","request":{"subtype":"set_model","model":"old"}}"#,
                },
                ControlOpBatchItem {
                    kind: "control_claude",
                    turn_id: "",
                    method: "apply_flag_settings",
                    target_field: "effort",
                    target_value: &high_json,
                    wire_template_json: r#"{"type":"control_request","request":{"subtype":"apply_flag_settings"}}"#,
                },
                ControlOpBatchItem {
                    kind: "control_claude",
                    turn_id: "",
                    method: "set_permission_mode",
                    target_field: "mode",
                    target_value: &plan_json,
                    wire_template_json: r#"{"type":"control_request","request":{"subtype":"set_permission_mode"}}"#,
                },
            ],
        )
        .expect("op1");
    store
        .reserve_and_persist_control_op_batch_with_payloads(
            "ag_r39",
            "g1",
            "i1",
            4,
            Some("op2"),
            &[
                ControlOpBatchItem {
                    kind: "control_claude",
                    turn_id: "",
                    method: "set_model",
                    target_field: "model",
                    target_value: "new",
                    wire_template_json: r#"{"type":"control_request","request":{"subtype":"set_model","model":"new"}}"#,
                },
                ControlOpBatchItem {
                    kind: "control_claude",
                    turn_id: "",
                    method: "apply_flag_settings",
                    target_field: "effort",
                    target_value: &low_json,
                    wire_template_json: r#"{"type":"control_request","request":{"subtype":"apply_flag_settings"}}"#,
                },
            ],
        )
        .expect("op2");
    assert_eq!(
        store
            .claim_shim_control_op_item_for_dispatch("op1", 0, false)
            .expect("claim op1.0"),
        ControlOpDispatchClaim::Claimed
    );
    assert_eq!(
        store
            .claim_shim_control_op_item_for_dispatch("op2", 0, false)
            .expect("claim op2.0"),
        ControlOpDispatchClaim::Claimed
    );
    store
        .settle_shim_control_op_item("ag_r39", "g1", "i1", "ctrl_4", "applied", "", 10)
        .expect("settle op2.0");
    assert_eq!(
        store
            .claim_shim_control_op_item_for_dispatch("op2", 1, false)
            .expect("claim op2.1"),
        ControlOpDispatchClaim::Claimed
    );
    store
        .settle_shim_control_op_item("ag_r39", "g1", "i1", "ctrl_5", "applied", "", 11)
        .expect("settle op2.1");

    // Now op1.0 settles (superseded on model -> applied_to_agent = false); claiming op1.1 MUST
    // return Superseded { newer_op_id: "op2", next_reserved_item: Some(op1.2 mode) }!
    let s_op1_0 = store
        .settle_shim_control_op_item("ag_r39", "g1", "i1", "ctrl_1", "applied", "", 12)
        .expect("settle op1.0")
        .expect("some");
    assert!(!s_op1_0.applied_to_agent);
    let claim_1 = store
        .claim_shim_control_op_item_for_dispatch("op1", 1, false)
        .expect("claim op1.1");
    match claim_1 {
        ControlOpDispatchClaim::Superseded {
            newer_op_id,
            reason,
            next_reserved_item,
        } => {
            assert_eq!(newer_op_id, "op2");
            assert!(reason.starts_with(CONTROL_OP_SUPERSEDED_PREFIX));
            assert_eq!(next_reserved_item.as_ref().map(|i| i.sub_index), Some(2));
        }
        other => panic!("expected Superseded, got {other:?}"),
    }
    // Reconcile scan must NOT cancel op1.2 just because op1.1 was superseded!
    let (disp, res) = store
        .reconcile_and_list_pending_shim_control_ops("ag_r39", "g1", "i1")
        .expect("reconcile");
    assert!(disp.is_empty());
    assert_eq!(res.len(), 1);
    assert_eq!(res[0].sub_index, 2);

    // R39-02: claim op1.2 -> dispatched, then allow_dispatched_resend=true permits re-send!
    assert_eq!(
        store
            .claim_shim_control_op_item_for_dispatch("op1", 2, false)
            .expect("claim op1.2"),
        ControlOpDispatchClaim::Claimed
    );
    assert_eq!(
        store
            .claim_shim_control_op_item_for_dispatch("op1", 2, false)
            .expect("dup claim"),
        ControlOpDispatchClaim::NotClaimable
    );
    assert_eq!(
        store
            .claim_shim_control_op_item_for_dispatch("op1", 2, true)
            .expect("resend claim"),
        ControlOpDispatchClaim::Claimed
    );

    // R39-04 + R39-03: persist 0600 handoff record for op1.2, prove dead-agent cleanup protects
    // it while failing unprotected op3, then replay handoff to settle + delete file!
    store
        .reserve_and_persist_control_op_batch_with_payloads(
            "ag_r39",
            "g1",
            "i1",
            6,
            Some("op3"),
            &[
                ControlOpBatchItem {
                    kind: "control_claude",
                    turn_id: "",
                    method: "set_model",
                    target_field: "model",
                    target_value: "dead-m",
                    wire_template_json: r#"{"type":"control_request"}"#,
                },
                ControlOpBatchItem {
                    kind: "control_claude",
                    turn_id: "",
                    method: "set_permission_mode",
                    target_field: "mode",
                    target_value: &plan_json,
                    wire_template_json: r#"{"type":"control_request"}"#,
                },
            ],
        )
        .expect("op3");
    assert_eq!(
        store
            .claim_shim_control_op_item_for_dispatch("op3", 0, false)
            .expect("claim op3.0"),
        ControlOpDispatchClaim::Claimed
    );
    let handoff_rec = DurableControlSettlementRecord {
        version: 1,
        agent_id: "ag_r39".into(),
        shim_generation_id: "g1".into(),
        shim_instance_id: "i1".into(),
        op_id: "op1".into(),
        sub_index: 2,
        rpc_key: "ctrl_3".into(),
        frame_seq: 19,
        target_field: "mode".into(),
        target_value: plan_json.clone(),
        status: "applied".into(),
        error_message: String::new(),
    };
    store
        .persist_control_settlement_handoff(&handoff_rec)
        .expect("persist handoff");
    let handoff_path = store.control_settlement_handoff_path().expect("path");
    assert!(handoff_path.exists());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&handoff_path)
            .expect("meta")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);
    }
    let excluded = vec![("g1".into(), "i1".into(), "ctrl_3".into())];
    let dead_changed = store
        .fail_pending_shim_control_ops_for_dead_agent(
            "ag_r39",
            None,
            &excluded,
            "shim exited offline",
        )
        .expect("dead cleanup");
    assert_eq!(dead_changed, 2);
    let op3_items = store
        .get_shim_control_operation_by_op_id("op3")
        .expect("op3 items");
    assert_eq!(op3_items[0].status, "write_failed");
    assert_eq!(op3_items[1].status, "cancelled");
    // op1.2 remained protected as dispatched until handoff replay!
    let op1_before = store
        .get_shim_control_operation_by_op_id("op1")
        .expect("op1 before");
    assert_eq!(op1_before[2].status, "dispatched");
    let (replayed, updated_aids) = store
        .replay_control_settlement_handoff(None)
        .expect("replay handoff");
    assert_eq!(replayed, 1);
    assert_eq!(updated_aids, vec!["ag_r39".to_string()]);
    assert!(
        !handoff_path.exists(),
        "handoff file must be deleted once empty"
    );
    let op1_after = store
        .get_shim_control_operation_by_op_id("op1")
        .expect("op1 after");
    assert_eq!(op1_after[0].status, "applied");
    assert_eq!(op1_after[1].status, "cancelled");
    assert_eq!(op1_after[2].status, "applied");
    assert_eq!(op1_after[2].resolved_at_shim_seq, 19);
    assert_eq!(
        compute_control_op_aggregate_status(&op1_after),
        "partially_applied"
    );
    let ag = store.get_agent("ag_r39").expect("get").expect("ag");
    assert_eq!(ag.model.as_deref(), Some("new"));
    assert_eq!(ag.effort, Some(ReasoningEffort::Low));
    assert_eq!(ag.mode, SessionMode::Plan);

    drop(store);
    let _ = std::fs::remove_dir_all(&dir);
}

#[cfg(unix)]
#[test]
fn r40_04_05_cross_instance_field_version_and_fail_closed_spill_handoff() {
    use std::os::unix::fs::PermissionsExt;

    let dir =
        std::env::temp_dir().join(format!("orbit-store-r40-{}", uuid::Uuid::new_v4().simple()));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let db = dir.join("r40.db");
    let store = OrbitStore::open(&db).expect("open db");
    let uv: i64 = store
        .conn
        .lock()
        .expect("lock")
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .expect("uv");
    assert_eq!(uv, 6, "R40-04 must NOT bump PRAGMA user_version from 6");

    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r40".into(),
            title: "R40".into(),
            cwd: dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_r40".into(),
                workspace_id: "ws_r40".into(),
                cwd: dir.to_string_lossy().to_string(),
                title: "R40".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                latest_seq: 0,
                created_at: now,
                updated_at: now,
                effort: None,
                parent_host_id: None,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                timeline_epoch: 0,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                fast_mode: false,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
            None,
        )
        .expect("ag");

    // R40-04: Old instance inst_1 reserves RPC 3 (`m-native`), goes to handoff.
    let r1 = store
        .reserve_and_persist_control_op_batch_with_payloads(
            "ag_r40",
            "g1",
            "inst_1",
            3,
            Some("op_old_inst1"),
            &[ControlOpBatchItem {
                kind: "control",
                turn_id: "",
                method: "session/set_model",
                target_field: "model",
                target_value: "m-native",
                wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
            }],
        )
        .expect("reserve old");
    assert_eq!(r1[0].0, 3);
    assert_eq!(
        store
            .claim_shim_control_op_item_for_dispatch("op_old_inst1", 0, false)
            .expect("claim old"),
        ControlOpDispatchClaim::Claimed
    );
    store
        .persist_control_settlement_handoff(&DurableControlSettlementRecord {
            version: 1,
            agent_id: "ag_r40".into(),
            shim_generation_id: "g1".into(),
            shim_instance_id: "inst_1".into(),
            op_id: "op_old_inst1".into(),
            sub_index: 0,
            rpc_key: "n:3".into(),
            frame_seq: 3,
            target_field: "model".into(),
            target_value: "m-native".into(),
            status: "applied".into(),
            error_message: String::new(),
        })
        .expect("persist old handoff");

    // New instance inst_2 ALSO allocates RPC 3 (`newer40`) and commits `applied`!
    let r2 = store
        .reserve_and_persist_control_op_batch_with_payloads(
            "ag_r40",
            "g2",
            "inst_2",
            3,
            Some("op_new_inst2"),
            &[ControlOpBatchItem {
                kind: "control",
                turn_id: "",
                method: "session/set_model",
                target_field: "model",
                target_value: "newer40",
                wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
            }],
        )
        .expect("reserve new");
    assert_eq!(r2[0].0, 3);
    assert_eq!(
        store
            .claim_shim_control_op_item_for_dispatch("op_new_inst2", 0, false)
            .expect("claim new"),
        ControlOpDispatchClaim::Claimed
    );
    let out_new = store
        .settle_shim_control_op_item("ag_r40", "g2", "inst_2", "n:3", "applied", "", 3)
        .expect("settle new")
        .expect("some");
    assert!(out_new.applied_to_agent);
    assert_eq!(
        store
            .get_agent("ag_r40")
            .expect("g")
            .expect("a")
            .model
            .as_deref(),
        Some("newer40")
    );

    // R40-05: chmod 000 primary handoff file -> inspect reports had_io_error == true!
    let primary = store.control_settlement_handoff_path().expect("primary");
    assert!(primary.exists());
    std::fs::set_permissions(&primary, std::fs::Permissions::from_mode(0o000)).expect("chmod 000");
    let insp_err = store.inspect_control_settlement_handoff(Some("ag_r40"));
    assert!(
        insp_err.had_io_error,
        "R40-05: chmod 000 primary handoff MUST report had_io_error = true"
    );

    // Persist a second handoff (`other40` on effort) while primary is chmod 000 ->
    // MUST spill into an isolated 0600 file WITHOUT touching or overwriting primary!
    store
        .reserve_and_persist_control_op_batch_with_payloads(
            "ag_r40",
            "g2",
            "inst_2",
            4,
            Some("op_other40"),
            &[ControlOpBatchItem {
                kind: "control",
                turn_id: "",
                method: "session/set_config_option",
                target_field: "effort",
                target_value: r#""high""#,
                wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_config_option"}"#,
            }],
        )
        .expect("reserve other40");
    assert_eq!(
        store
            .claim_shim_control_op_item_for_dispatch("op_other40", 0, false)
            .expect("claim other40"),
        ControlOpDispatchClaim::Claimed
    );
    store
        .persist_control_settlement_handoff(&DurableControlSettlementRecord {
            version: 1,
            agent_id: "ag_r40".into(),
            shim_generation_id: "g2".into(),
            shim_instance_id: "inst_2".into(),
            op_id: "op_other40".into(),
            sub_index: 0,
            rpc_key: "n:4".into(),
            frame_seq: 4,
            target_field: "effort".into(),
            target_value: r#""high""#.into(),
            status: "applied".into(),
            error_message: String::new(),
        })
        .expect("persist other40 spill");

    // Replay while primary is STILL chmod 000: spill settles (`other40` applied + spill deleted),
    // primary remains untouched, and report.had_io_error == true!
    let rep1 = store
        .replay_control_settlement_handoff_report(None)
        .expect("rep1");
    assert!(
        rep1.had_io_error,
        "primary chmod 000 must still report had_io_error"
    );
    assert_eq!(
        rep1.settled_count, 1,
        "spill record other40 must settle cleanly"
    );
    assert!(
        primary.exists(),
        "primary file must NOT be deleted or overwritten"
    );

    // Restore chmod 600 on primary -> replay settles old `op_old_inst1` as `applied`,
    // deletes primary (0 handoff files remain), AND `agents.model` STRICTLY STAYS `newer40`!
    std::fs::set_permissions(&primary, std::fs::Permissions::from_mode(0o600)).expect("chmod 600");
    let rep2 = store
        .replay_control_settlement_handoff_report(None)
        .expect("rep2");
    assert!(!rep2.had_io_error);
    assert_eq!(rep2.settled_count, 1);
    assert!(
        !primary.exists(),
        "primary file must be reclaimed once settled"
    );
    let old_op = store
        .get_shim_control_operation_by_op_id("op_old_inst1")
        .expect("old op");
    assert_eq!(old_op[0].status, "applied");
    assert_eq!(old_op[0].resolved_at_shim_seq, 3);
    let other_op = store
        .get_shim_control_operation_by_op_id("op_other40")
        .expect("other op");
    assert_eq!(other_op[0].status, "applied");
    let ag_final = store.get_agent("ag_r40").expect("g").expect("a");
    assert_eq!(
        ag_final.model.as_deref(),
        Some("newer40"),
        "R40-04: delayed old-instance m-native MUST NOT regress agents.model from newer40!"
    );
    assert_eq!(ag_final.effort, Some(ReasoningEffort::High));

    drop(store);
    let _ = std::fs::remove_dir_all(&dir);
}

#[cfg(unix)]
#[test]
fn r41_03_04_05_legacy_op_seq_migration_reclaim_tracking_and_sealed_handoff() {
    use std::os::unix::fs::PermissionsExt as _;

    let dir =
        std::env::temp_dir().join(format!("orbit_r41_store_{}", uuid::Uuid::new_v4().simple()));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let db = dir.join("r41.db");

    // (1) R41-03: Construct a genuine pre-R40 schema database (WITHOUT `op_seq` or
    // `agent_field_versions` or `shim_response_reclaimed`) containing TWO in-flight same-
    // instance `dispatched` model updates (RPC 4 -> first41, RPC 5 -> second41), plus a
    // cross-instance scenario!
    for reverse_order in [false, true] {
        let db_case = dir.join(if reverse_order {
            "r41_03_rev.db"
        } else {
            "r41_03_fwd.db"
        });
        {
            let seed = OrbitStore::open(&db_case).expect("seed open");
            let now = Utc::now();
            seed.upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_r41".into(),
                title: "R41".into(),
                cwd: "/tmp".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
            seed.upsert_agent(
                &AgentSummary {
                    agent_id: "ag_r41_03".into(),
                    workspace_id: "ws_r41".into(),
                    cwd: "/tmp".into(),
                    title: "R41".into(),
                    provider: ProviderKind::Acp,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                    foreground_phase: None,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    queued_prompts: Vec::new(),
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                },
                None,
            )
            .expect("ag");
        }
        // Strip `op_seq`, `shim_response_reclaimed`, and `agent_field_versions` to exact pre-R40 schema!
        {
            let conn = rusqlite::Connection::open(&db_case).expect("raw conn");
            conn.execute_batch(
                "DROP TABLE agent_field_versions;
                 DROP TABLE shim_control_operations;
                 CREATE TABLE shim_control_operations (
                     op_id                TEXT NOT NULL,
                     sub_index            INTEGER NOT NULL DEFAULT 0,
                     agent_id             TEXT NOT NULL,
                     shim_generation_id   TEXT NOT NULL,
                     shim_instance_id     TEXT NOT NULL DEFAULT '',
                     rpc_key              TEXT NOT NULL,
                     rpc_id_num           INTEGER NOT NULL DEFAULT 0,
                     method               TEXT NOT NULL DEFAULT '',
                     target_field         TEXT NOT NULL DEFAULT '',
                     target_value         TEXT NOT NULL DEFAULT '',
                     request_payload      TEXT NOT NULL DEFAULT '',
                     status               TEXT NOT NULL DEFAULT 'reserved',
                     error_message        TEXT NOT NULL DEFAULT '',
                     resolved_at_shim_seq INTEGER NOT NULL DEFAULT 0,
                     created_at           TEXT NOT NULL,
                     updated_at           TEXT NOT NULL,
                     PRIMARY KEY (op_id, sub_index)
                 );
                 INSERT INTO shim_control_operations
                 (op_id, sub_index, agent_id, shim_generation_id, shim_instance_id, rpc_key, rpc_id_num,
                  method, target_field, target_value, request_payload, status, error_message,
                  resolved_at_shim_seq, created_at, updated_at)
                 VALUES
                 ('op_old_inst', 0, 'ag_r41_03', 'g0', 'inst_0', 'n:3', 3, 'session/set_model', 'model', 'stale0', '{}', 'dispatched', '', 0, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z'),
                 ('op_rpc4', 0, 'ag_r41_03', 'g1', 'inst_1', 'n:4', 4, 'session/set_model', 'model', 'first41', '{}', 'dispatched', '', 0, '2026-01-01T00:00:01Z', '2026-01-01T00:00:01Z'),
                 ('op_rpc5', 0, 'ag_r41_03', 'g1', 'inst_1', 'n:5', 5, 'session/set_model', 'model', 'second41', '{}', 'dispatched', '', 0, '2026-01-01T00:00:02Z', '2026-01-01T00:00:02Z');",
            )
            .expect("downgrade schema");
        }
        // Upgrade via production `OrbitStore::open`!
        let store = OrbitStore::open(&db_case).expect("upgrade open");
        {
            let conn = rusqlite::Connection::open(&db_case).expect("check conn");
            let zero_cnt: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM shim_control_operations WHERE op_seq <= 0",
                    [],
                    |r| r.get(0),
                )
                .expect("cnt");
            assert_eq!(zero_cnt, 0, "R41-03: ZERO rows may retain op_seq <= 0");
        }
        if reverse_order {
            store
                .settle_shim_control_op_item("ag_r41_03", "g1", "inst_1", "n:5", "applied", "", 5)
                .expect("settle 5");
            store
                .settle_shim_control_op_item("ag_r41_03", "g1", "inst_1", "n:4", "applied", "", 6)
                .expect("settle 4");
        } else {
            store
                .settle_shim_control_op_item("ag_r41_03", "g1", "inst_1", "n:4", "applied", "", 5)
                .expect("settle 4");
            store
                .settle_shim_control_op_item("ag_r41_03", "g1", "inst_1", "n:5", "applied", "", 6)
                .expect("settle 5");
        }
        assert_eq!(
            store
                .get_agent("ag_r41_03")
                .expect("g")
                .expect("a")
                .model
                .as_deref(),
            Some("second41"),
            "R41-03 (reverse={reverse_order}): final model MUST be second41!"
        );
        // Delayed older-instance (`inst_0`, RPC 3) settles late -> MUST NOT regress `second41`!
        let old_out = store
            .settle_shim_control_op_item("ag_r41_03", "g0", "inst_0", "n:3", "applied", "", 3)
            .expect("settle old")
            .expect("some");
        assert!(!old_out.applied_to_agent);
        assert_eq!(
            store
                .get_agent("ag_r41_03")
                .expect("g")
                .expect("a")
                .model
                .as_deref(),
            Some("second41")
        );
        // R41-04: Unreclaimed settled tracking works and clears on mark_reclaimed!
        let unreclaimed = store
            .list_unreclaimed_settled_control_ops(Some("ag_r41_03"), Some("inst_1"))
            .expect("unreclaimed");
        assert_eq!(unreclaimed.len(), 2);
        let marked = store
            .mark_shim_control_responses_reclaimed(
                "ag_r41_03",
                "inst_1",
                &["n:4".into(), "n:5".into()],
            )
            .expect("mark");
        assert_eq!(marked, 2);
        assert!(
            store
                .list_unreclaimed_settled_control_ops(Some("ag_r41_03"), Some("inst_1"))
                .expect("after")
                .is_empty()
        );
    }

    // (2) R41-05: Sealed handoff detects 0-byte truncation, 1-line deletion, and missing
    // ledger with live .seal, while isolating new spill writes and reclaiming .seal cleanly!
    {
        let store = OrbitStore::open(&db).expect("open");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_r41".into(),
                title: "R41".into(),
                cwd: "/tmp".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_r41_05".into(),
                    workspace_id: "ws_r41".into(),
                    cwd: "/tmp".into(),
                    title: "R41".into(),
                    provider: ProviderKind::Acp,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                    foreground_phase: None,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    queued_prompts: Vec::new(),
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                },
                None,
            )
            .expect("ag");
        store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r41_05",
                "g1",
                "inst_1",
                3,
                Some("op_h1"),
                &[ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_model",
                    target_field: "model",
                    target_value: "m1",
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                }],
            )
            .expect("res1");
        store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r41_05",
                "g1",
                "inst_1",
                4,
                Some("op_h2"),
                &[ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_config_option",
                    target_field: "effort",
                    target_value: r#""high""#,
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_config_option"}"#,
                }],
            )
            .expect("res2");
        let _ = store.claim_shim_control_op_item_for_dispatch("op_h1", 0, false);
        let _ = store.claim_shim_control_op_item_for_dispatch("op_h2", 0, false);
        store
            .persist_control_settlement_handoff(&DurableControlSettlementRecord {
                version: 1,
                agent_id: "ag_r41_05".into(),
                shim_generation_id: "g1".into(),
                shim_instance_id: "inst_1".into(),
                op_id: "op_h1".into(),
                sub_index: 0,
                rpc_key: "n:3".into(),
                frame_seq: 3,
                target_field: "model".into(),
                target_value: "m1".into(),
                status: "applied".into(),
                error_message: String::new(),
            })
            .expect("persist h1");
        let primary = store.control_settlement_handoff_path().expect("primary");
        assert!(primary.exists());
        assert_eq!(
            std::fs::metadata(&primary).expect("m").permissions().mode() & 0o777,
            0o600
        );
        let orig_bytes = std::fs::read(&primary).expect("read");

        // Truncate existing primary to 0 bytes -> inspect MUST fail closed (had_io_error == true),
        // AND persisting h2 MUST spill to isolated file without touching primary!
        std::fs::write(&primary, b"").expect("trunc 0");
        assert!(
            store
                .inspect_control_settlement_handoff(Some("ag_r41_05"))
                .had_io_error
        );
        store
            .persist_control_settlement_handoff(&DurableControlSettlementRecord {
                version: 1,
                agent_id: "ag_r41_05".into(),
                shim_generation_id: "g1".into(),
                shim_instance_id: "inst_1".into(),
                op_id: "op_h2".into(),
                sub_index: 0,
                rpc_key: "n:4".into(),
                frame_seq: 4,
                target_field: "effort".into(),
                target_value: r#""high""#.into(),
                status: "applied".into(),
                error_message: String::new(),
            })
            .expect("persist h2 spill");
        assert_eq!(std::fs::read(&primary).expect("still 0").len(), 0);
        let rep_trunc = store
            .replay_control_settlement_handoff_report(None)
            .expect("rep trunc");
        assert!(rep_trunc.had_io_error);
        assert_eq!(rep_trunc.settled_count, 1, "spill h2 settles independently");
        assert_eq!(
            store
                .get_shim_control_operation_by_op_id("op_h1")
                .expect("h1")[0]
                .status,
            "dispatched"
        );
        assert_eq!(
            store
                .get_shim_control_operation_by_op_id("op_h2")
                .expect("h2")[0]
                .status,
            "applied"
        );

        // Restore original primary bytes -> replay settles h1 AND removes primary!
        std::fs::write(&primary, &orig_bytes).expect("restore");
        let rep_ok = store
            .replay_control_settlement_handoff_report(None)
            .expect("rep ok");
        assert!(!rep_ok.had_io_error);
        assert_eq!(rep_ok.settled_count, 1);
        assert!(!primary.exists());
        assert_eq!(
            store
                .get_shim_control_operation_by_op_id("op_h1")
                .expect("h1")[0]
                .status,
            "applied"
        );
    }

    let _ = std::fs::remove_dir_all(&dir);
}

#[cfg(unix)]
#[test]
fn r42_02_03_legacy_settled_upgrade_and_atomic_self_sealed_handoff() {
    use std::os::unix::fs::PermissionsExt as _;

    let dir = std::env::temp_dir().join(format!(
        "orbit_r42_store_{}_{}",
        std::process::id(),
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let now_ts = Utc::now();
    let seed_ws_and_agent = |store: &OrbitStore, aid: &str, model: Option<&str>| {
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_r42".into(),
                title: "R42".into(),
                cwd: "/tmp".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now_ts,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::default(),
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
                    agent_id: aid.into(),
                    workspace_id: "ws_r42".into(),
                    cwd: "/tmp".into(),
                    title: aid.into(),
                    provider: ProviderKind::Acp,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                    foreground_phase: None,
                    model: model.map(ToOwned::to_owned),
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now_ts),
                    last_human_prompt_at: None,
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    queued_prompts: Vec::new(),
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now_ts,
                    updated_at: now_ts,
                },
                None,
            )
            .expect("upsert ag");
    };

    // (1) R42-02 exact scenario: two legacy `op_seq = 0` rows (RPC 4 `first41` already
    // settled via production `settle_shim_control_op_item` producing `model.version = 1`,
    // RPC 5 `second41` still `dispatched`) -> reopen MUST map `model.version` to `1` (NOT 3)
    // so RPC 5 (`op_seq = 2`) updates `agents.model` to `second41`!
    {
        let db = dir.join("r42_02_exact.db");
        {
            let store = OrbitStore::open(&db).expect("open 1");
            seed_ws_and_agent(&store, "ag_r42_02", Some("init42"));
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r42_02",
                    "g1",
                    "inst_1",
                    4,
                    Some("op_r42_4"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "first41",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("res4");
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r42_02",
                    "g1",
                    "inst_1",
                    5,
                    Some("op_r42_5"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "second41",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("res5");
            let _ = store.claim_shim_control_op_item_for_dispatch("op_r42_4", 0, false);
            let _ = store.claim_shim_control_op_item_for_dispatch("op_r42_5", 0, false);
            // Reset both rows to pre-R40 `op_seq = 0`, clear `agent_field_versions` and
            // `host_kv` counter, then settle RPC 4 through production `settle_shim_control_op_item`
            // (leaving `source_op_id = ''` to simulate a pre-R42 binary)!
            {
                let conn = rusqlite::Connection::open(&db).expect("raw");
                conn.execute_batch(
                    "UPDATE shim_control_operations SET op_seq = 0;
                     DELETE FROM agent_field_versions;
                     DELETE FROM host_kv WHERE key = 'agent_field_version_seq';",
                )
                .expect("reset legacy");
            }
            let out4 = store
                .settle_shim_control_op_item("ag_r42_02", "g1", "inst_1", "n:4", "applied", "", 10)
                .expect("settle4")
                .expect("some4");
            assert!(out4.applied_to_agent);
            // Clear `source_op_id` to prove pre-R42 upgraded DBs without `source_op_id` work!
            {
                let conn = rusqlite::Connection::open(&db).expect("raw2");
                conn.execute(
                    "UPDATE agent_field_versions SET source_op_id = '' WHERE agent_id = 'ag_r42_02'",
                    [],
                )
                .expect("clear src");
            }
        }
        let store2 = OrbitStore::open(&db).expect("reopen upgrade");
        // Verify migrated `op_seq` are 1, 2 and `agent_field_versions.version` is 1 (NOT 3)!
        {
            let conn = rusqlite::Connection::open(&db).expect("raw3");
            let ver: i64 = conn
                .query_row(
                    "SELECT version FROM agent_field_versions WHERE agent_id = 'ag_r42_02' AND field = 'model'",
                    [],
                    |r| r.get(0),
                )
                .expect("ver");
            assert_eq!(
                ver, 1,
                "R42-02: legacy settled RPC 4 version must map to 1, not 3"
            );
        }
        let out5 = store2
            .settle_shim_control_op_item("ag_r42_02", "g1", "inst_1", "n:5", "applied", "", 11)
            .expect("settle5")
            .expect("some5");
        assert!(
            out5.applied_to_agent,
            "R42-02: in-flight RPC 5 (op_seq=2) MUST commit after upgrade"
        );
        assert_eq!(
            store2
                .get_agent("ag_r42_02")
                .expect("g")
                .expect("a")
                .model
                .as_deref(),
            Some("second41")
        );
    }

    // (2) R42-02 guard: a genuinely newer local write AFTER legacy RPC 4 settled MUST NOT be
    // overwritten by in-flight legacy RPC 5 after upgrade!
    {
        let db = dir.join("r42_02_local_newer.db");
        {
            let store = OrbitStore::open(&db).expect("open");
            seed_ws_and_agent(&store, "ag_r42_loc", Some("init42"));
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r42_loc",
                    "g1",
                    "inst_1",
                    4,
                    Some("op_loc_4"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "first41",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("res4");
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r42_loc",
                    "g1",
                    "inst_1",
                    5,
                    Some("op_loc_5"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "second41",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("res5");
            let _ = store.claim_shim_control_op_item_for_dispatch("op_loc_4", 0, false);
            let _ = store.claim_shim_control_op_item_for_dispatch("op_loc_5", 0, false);
            {
                let conn = rusqlite::Connection::open(&db).expect("raw");
                conn.execute_batch(
                    "UPDATE shim_control_operations SET op_seq = 0;
                     DELETE FROM agent_field_versions;
                     DELETE FROM host_kv WHERE key = 'agent_field_version_seq';",
                )
                .expect("reset");
            }
            let _ = store
                .settle_shim_control_op_item("ag_r42_loc", "g1", "inst_1", "n:4", "applied", "", 10)
                .expect("s4");
            // Genuine newer local write AFTER RPC 4 settled!
            store
                .update_agent_model("ag_r42_loc", Some("local_newer"), None)
                .expect("local write");
        }
        let store2 = OrbitStore::open(&db).expect("reopen");
        let out5 = store2
            .settle_shim_control_op_item("ag_r42_loc", "g1", "inst_1", "n:5", "applied", "", 11)
            .expect("s5")
            .expect("some5");
        assert!(
            !out5.applied_to_agent,
            "R42-02: genuinely newer local write MUST stay protected from older legacy RPC 5"
        );
        assert_eq!(
            store2
                .get_agent("ag_r42_loc")
                .expect("g")
                .expect("a")
                .model
                .as_deref(),
            Some("local_newer")
        );
    }

    // (3) R42-03: Single-file atomic self-sealed DB handoff — partial replay (2 -> 1) failing
    // on filesystem error MUST leave original 2-record self-sealed file 100% intact so next
    // replay settles everything cleanly with 0 bytes left on disk!
    {
        let sub = dir.join("r42_03_handoff");
        std::fs::create_dir_all(&sub).expect("mkdir sub");
        let db = sub.join("r42_03.db");
        let store = OrbitStore::open(&db).expect("open");
        seed_ws_and_agent(&store, "ag_r42_03", None);
        store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r42_03",
                "g1",
                "inst_1",
                4,
                Some("op_h42_1"),
                &[ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_model",
                    target_field: "model",
                    target_value: "m42_a",
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                }],
            )
            .expect("r1");
        store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r42_03",
                "g1",
                "inst_1",
                5,
                Some("op_h42_2"),
                &[ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_model",
                    target_field: "model",
                    target_value: "m42_b",
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                }],
            )
            .expect("r2");
        let _ = store.claim_shim_control_op_item_for_dispatch("op_h42_1", 0, false);
        let _ = store.claim_shim_control_op_item_for_dispatch("op_h42_2", 0, false);
        store
            .persist_control_settlement_handoff(&DurableControlSettlementRecord {
                version: 1,
                agent_id: "ag_r42_03".into(),
                shim_generation_id: "g1".into(),
                shim_instance_id: "inst_1".into(),
                op_id: "op_h42_1".into(),
                sub_index: 0,
                rpc_key: "n:4".into(),
                frame_seq: 4,
                target_field: "model".into(),
                target_value: "m42_a".into(),
                status: "applied".into(),
                error_message: String::new(),
            })
            .expect("p1");
        store
            .persist_control_settlement_handoff(&DurableControlSettlementRecord {
                version: 1,
                agent_id: "ag_r42_03".into(),
                shim_generation_id: "g1".into(),
                shim_instance_id: "inst_1".into(),
                op_id: "op_h42_2".into(),
                sub_index: 0,
                rpc_key: "n:5".into(),
                frame_seq: 5,
                target_field: "model".into(),
                target_value: "m42_b".into(),
                status: "applied".into(),
                error_message: String::new(),
            })
            .expect("p2");
        let primary = store.control_settlement_handoff_path().expect("primary");
        let orig_bytes = std::fs::read(&primary).expect("orig");
        let orig_lines: Vec<&str> = std::str::from_utf8(&orig_bytes)
            .expect("utf8")
            .lines()
            .collect();
        assert_eq!(orig_lines.len(), 3, "2 records + 1 trailing self-seal");

        // Check strict tamper rejection: drop 1 record OR drop seal -> had_io_error == true!
        let dropped_rec = format!("{}\n{}\n", orig_lines[0], orig_lines[2]);
        std::fs::write(&primary, dropped_rec.as_bytes()).expect("drop rec");
        assert!(
            store
                .inspect_control_settlement_handoff(Some("ag_r42_03"))
                .had_io_error
        );
        let missing_seal = format!("{}\n{}\n", orig_lines[0], orig_lines[1]);
        std::fs::write(&primary, missing_seal.as_bytes()).expect("drop seal");
        assert!(
            store
                .inspect_control_settlement_handoff(Some("ag_r42_03"))
                .had_io_error
        );
        std::fs::write(&primary, &orig_bytes).expect("restore");

        // Block RPC 5 in SQLite AND make parent dir read-only so partial rewrite (2 -> 1)
        // fails at filesystem layer!
        {
            let conn = rusqlite::Connection::open(&db).expect("raw");
            conn.execute_batch(
                "CREATE TRIGGER reject_r42_03_rpc5 BEFORE UPDATE ON shim_control_operations
                 WHEN NEW.op_id = 'op_h42_2' AND NEW.status = 'applied'
                 BEGIN
                     SELECT RAISE(ABORT, 'block-rpc5');
                 END;",
            )
            .expect("trig");
        }
        std::fs::set_permissions(&sub, std::fs::Permissions::from_mode(0o500)).expect("chmod 500");
        let rep_fail = store
            .replay_control_settlement_handoff_report(None)
            .expect("rep fail");
        assert!(
            rep_fail.had_io_error,
            "R42-03: read-only dir during partial prune must report had_io_error"
        );
        assert_eq!(rep_fail.settled_count, 1, "RPC 4 settled to SQLite");
        std::fs::set_permissions(&sub, std::fs::Permissions::from_mode(0o700)).expect("chmod 700");
        assert_eq!(
            std::fs::read(&primary).expect("intact"),
            orig_bytes,
            "R42-03: failed partial rewrite MUST leave original 2-record self-sealed file 100% intact!"
        );

        // Drop trigger & reopen -> next replay MUST read cleanly, settle RPC 5, and delete file!
        {
            let conn = rusqlite::Connection::open(&db).expect("raw");
            conn.execute("DROP TRIGGER reject_r42_03_rpc5;", [])
                .expect("drop trig");
        }
        drop(store);
        let store2 = OrbitStore::open(&db).expect("reopen 2");
        let rep_recover = store2
            .replay_control_settlement_handoff_report(None)
            .expect("rep recover");
        assert!(!rep_recover.had_io_error);
        assert_eq!(
            rep_recover.settled_count, 2,
            "R42-03: intact 2-record self-sealed handoff replays both records idempotently and clears file"
        );
        assert!(!primary.exists());
        assert_eq!(
            store2
                .get_agent("ag_r42_03")
                .expect("g")
                .expect("a")
                .model
                .as_deref(),
            Some("m42_b")
        );
    }

    let _ = std::fs::remove_dir_all(&dir);
}

#[cfg(unix)]
#[test]
fn r43_01_02_same_value_reselect_replay_and_legacy_seal_handoff_migration() {
    use std::os::unix::fs::PermissionsExt as _;

    let dir = std::env::temp_dir().join(format!(
        "orbit_r43_store_{}_{}",
        std::process::id(),
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let now_ts = Utc::now();
    let seed_ws_and_agent = |store: &OrbitStore, aid: &str, model: Option<&str>| {
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_r43".into(),
                title: "R43".into(),
                cwd: "/tmp".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now_ts,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::default(),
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
                    agent_id: aid.into(),
                    workspace_id: "ws_r43".into(),
                    cwd: "/tmp".into(),
                    title: aid.into(),
                    provider: ProviderKind::Acp,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                    foreground_phase: None,
                    model: model.map(ToOwned::to_owned),
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now_ts),
                    last_human_prompt_at: None,
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    queued_prompts: Vec::new(),
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now_ts,
                    updated_at: now_ts,
                },
                None,
            )
            .expect("upsert ag");
    };

    // (1) R43-01: Legacy `op_seq = 0` RPC 4 (`first41`) settled -> local `different-local43`
    // (ver=2) -> local re-select `first41` (ver=3) -> idempotent handoff replay of RPC 4 MUST
    // NOT refresh RPC 4's `updated_at`; AND even if a pre-upgrade binary had already bumped
    // `updated_at`, stripping `source_op_id` and upgrading MUST map `model.version` 3 -> 5
    // (NOT 1!) so RPC 5 does NOT overwrite the user's local `first41` choice!
    for simulate_pre_upgrade_ts_bump in [false, true] {
        let db = dir.join(format!("r43_01_bump_{simulate_pre_upgrade_ts_bump}.db"));
        {
            let store = OrbitStore::open(&db).expect("open 1");
            seed_ws_and_agent(&store, "ag_r43_01", Some("init43"));
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r43_01",
                    "g1",
                    "inst_1",
                    4,
                    Some("op_r43_4"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "first41",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("res4");
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r43_01",
                    "g1",
                    "inst_1",
                    5,
                    Some("op_r43_5"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "second41",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("res5");
            let _ = store.claim_shim_control_op_item_for_dispatch("op_r43_4", 0, false);
            let _ = store.claim_shim_control_op_item_for_dispatch("op_r43_5", 0, false);
            {
                let conn = rusqlite::Connection::open(&db).expect("raw");
                conn.execute_batch(
                    "UPDATE shim_control_operations SET op_seq = 0;
                     DELETE FROM agent_field_versions;
                     DELETE FROM host_kv WHERE key = 'agent_field_version_seq';",
                )
                .expect("reset legacy");
            }
            let out4 = store
                .settle_shim_control_op_item("ag_r43_01", "g1", "inst_1", "n:4", "applied", "", 10)
                .expect("settle4")
                .expect("some4");
            assert!(out4.applied_to_agent);
            let first_settled_ts: String = {
                let conn = rusqlite::Connection::open(&db).expect("raw");
                conn.query_row(
                    "SELECT updated_at FROM shim_control_operations WHERE op_id = 'op_r43_4'",
                    [],
                    |r| r.get(0),
                )
                .expect("ts")
            };

            // Local overwrite to different value (ver=2), then explicit local re-select back to `first41` (ver=3)!
            store
                .update_agent_model("ag_r43_01", Some("different-local43"), None)
                .expect("local diff");
            store
                .update_agent_model("ag_r43_01", Some("first41"), None)
                .expect("local reselect");

            // Replay RPC 4 receipt via durable handoff -> Defense 1 MUST keep `updated_at` immutable!
            std::thread::sleep(std::time::Duration::from_millis(5));
            store
                .persist_control_settlement_handoff(&DurableControlSettlementRecord {
                    version: 1,
                    agent_id: "ag_r43_01".into(),
                    shim_generation_id: "g1".into(),
                    shim_instance_id: "inst_1".into(),
                    op_id: "op_r43_4".into(),
                    sub_index: 0,
                    rpc_key: "n:4".into(),
                    frame_seq: 10,
                    target_field: "model".into(),
                    target_value: "first41".into(),
                    status: "applied".into(),
                    error_message: String::new(),
                })
                .expect("handoff rpc4");
            let rep = store
                .replay_control_settlement_handoff_report(None)
                .expect("replay rpc4");
            assert!(!rep.had_io_error);
            {
                let conn = rusqlite::Connection::open(&db).expect("raw");
                let after_replay_ts: String = conn
                    .query_row(
                        "SELECT updated_at FROM shim_control_operations WHERE op_id = 'op_r43_4'",
                        [],
                        |r| r.get(0),
                    )
                    .expect("ts2");
                assert_eq!(
                    after_replay_ts, first_settled_ts,
                    "R43-01 Defense 1: idempotent replay MUST NOT refresh terminal op updated_at!"
                );
                if simulate_pre_upgrade_ts_bump {
                    // Simulate an older pre-R43 binary that ALREADY bumped updated_at before upgrade!
                    let future_ts = (Utc::now() + chrono::Duration::seconds(60)).to_rfc3339();
                    conn.execute(
                        "UPDATE shim_control_operations SET updated_at = ?1 WHERE op_id = 'op_r43_4'",
                        params![future_ts],
                    )
                    .expect("bump ts");
                }
                // Strip `source_op_id` column to exact pre-R42 schema!
                conn.execute_batch(
                    "CREATE TABLE agent_field_versions_old (
                         agent_id TEXT NOT NULL,
                         field TEXT NOT NULL,
                         version INTEGER NOT NULL DEFAULT 0,
                         updated_at TEXT NOT NULL,
                         PRIMARY KEY (agent_id, field)
                     );
                     INSERT INTO agent_field_versions_old (agent_id, field, version, updated_at)
                         SELECT agent_id, field, version, updated_at FROM agent_field_versions;
                     DROP TABLE agent_field_versions;
                     ALTER TABLE agent_field_versions_old RENAME TO agent_field_versions;",
                )
                .expect("strip source_op_id");
            }
        }
        let store2 = OrbitStore::open(&db).expect("reopen upgrade");
        {
            let conn = rusqlite::Connection::open(&db).expect("raw");
            let ver: i64 = conn
                .query_row(
                    "SELECT version FROM agent_field_versions WHERE agent_id = 'ag_r43_01' AND field = 'model'",
                    [],
                    |r| r.get(0),
                )
                .expect("ver");
            assert_eq!(
                ver, 5,
                "R43-01 (bump={simulate_pre_upgrade_ts_bump}): ver=3 must shift to 5 (3+2), NOT 1!"
            );
        }
        let out5 = store2
            .settle_shim_control_op_item("ag_r43_01", "g1", "inst_1", "n:5", "applied", "", 11)
            .expect("settle5")
            .expect("some5");
        assert!(
            !out5.applied_to_agent,
            "R43-01: RPC 5 must NOT overwrite local same-value re-selection first41!"
        );
        assert_eq!(
            store2
                .get_agent("ag_r43_01")
                .expect("g")
                .expect("a")
                .model
                .as_deref(),
            Some("first41")
        );
    }

    // (2) R43-02: Legacy Round 42 `(raw JSONL + 0600 .seal)` DB handoff pairs:
    // (a) orphaned `.seal` fails closed; restoring data migrates atomically & settles both;
    // (b) tampered `.seal` / mismatched DB instance binding fails closed!
    {
        let db = dir.join("r43_02_handoff.db");
        let store = OrbitStore::open(&db).expect("open");
        seed_ws_and_agent(&store, "ag_r43_02", None);
        store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r43_02",
                "g1",
                "inst_43",
                4,
                Some("op_h43_1"),
                &[ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_model",
                    target_field: "model",
                    target_value: "m43_first",
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                }],
            )
            .expect("r1");
        store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r43_02",
                "g1",
                "inst_43",
                5,
                Some("op_h43_2"),
                &[ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_model",
                    target_field: "model",
                    target_value: "m43_second",
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                }],
            )
            .expect("r2");
        let _ = store.claim_shim_control_op_item_for_dispatch("op_h43_1", 0, false);
        let _ = store.claim_shim_control_op_item_for_dispatch("op_h43_2", 0, false);

        let primary = store.control_settlement_handoff_path().expect("primary");
        let seal_path = OrbitStore::legacy_control_settlement_seal_path(&primary);
        let recs = vec![
            DurableControlSettlementRecord {
                version: 1,
                agent_id: "ag_r43_02".into(),
                shim_generation_id: "g1".into(),
                shim_instance_id: "inst_43".into(),
                op_id: "op_h43_1".into(),
                sub_index: 0,
                rpc_key: "n:4".into(),
                frame_seq: 4,
                target_field: "model".into(),
                target_value: "m43_first".into(),
                status: "applied".into(),
                error_message: String::new(),
            },
            DurableControlSettlementRecord {
                version: 1,
                agent_id: "ag_r43_02".into(),
                shim_generation_id: "g1".into(),
                shim_instance_id: "inst_43".into(),
                op_id: "op_h43_2".into(),
                sub_index: 0,
                rpc_key: "n:5".into(),
                frame_seq: 5,
                target_field: "model".into(),
                target_value: "m43_second".into(),
                status: "applied".into(),
                error_message: String::new(),
            },
        ];
        let mut raw = String::new();
        for r in &recs {
            raw.push_str(&serde_json::to_string(r).expect("ser"));
            raw.push('\n');
        }
        let seal_json = serde_json::json!({
            "version": 1,
            "record_count": recs.len() as u64,
            "byte_len": raw.len() as u64,
            "sha256": OrbitStore::sha256_hex_handoff(raw.as_bytes()),
        })
        .to_string();

        // First test orphaned `.seal` ONLY (no data file) -> MUST fail closed!
        std::fs::write(&seal_path, format!("{seal_json}\n")).expect("write orphan seal");
        std::fs::set_permissions(&seal_path, std::fs::Permissions::from_mode(0o600))
            .expect("chmod 600");
        assert!(
            store
                .inspect_control_settlement_handoff(Some("ag_r43_02"))
                .had_io_error,
            "R43-02: orphaned legacy .seal MUST report had_io_error"
        );
        let rep_orphan = store
            .replay_control_settlement_handoff_report(None)
            .expect("rep orphan");
        assert!(rep_orphan.had_io_error && rep_orphan.settled_count == 0);
        assert!(seal_path.exists());

        // Next test mismatched DB instance binding -> MUST fail closed!
        let bad_rec = DurableControlSettlementRecord {
            shim_instance_id: "inst_WRONG".into(),
            ..recs[0].clone()
        };
        let bad_raw = format!("{}\n", serde_json::to_string(&bad_rec).expect("ser bad"));
        let bad_seal = serde_json::json!({
            "version": 1,
            "record_count": 1,
            "byte_len": bad_raw.len() as u64,
            "sha256": OrbitStore::sha256_hex_handoff(bad_raw.as_bytes()),
        })
        .to_string();
        std::fs::write(&primary, bad_raw.as_bytes()).expect("write bad");
        std::fs::write(&seal_path, format!("{bad_seal}\n")).expect("write bad seal");
        let rep_bad = store
            .replay_control_settlement_handoff_report(None)
            .expect("rep bad");
        assert!(
            rep_bad.had_io_error && rep_bad.settled_count == 0,
            "R43-02: mismatched DB op/instance binding must fail closed"
        );

        // Restore exact valid legacy pair -> atomically migrates, settles BOTH, deletes BOTH!
        std::fs::write(&primary, raw.as_bytes()).expect("write valid raw");
        std::fs::write(&seal_path, format!("{seal_json}\n")).expect("write valid seal");
        let rep_ok = store
            .replay_control_settlement_handoff_report(None)
            .expect("rep ok");
        assert!(!rep_ok.had_io_error);
        assert_eq!(rep_ok.settled_count, 2);
        assert!(!primary.exists() && !seal_path.exists());
        assert_eq!(
            store
                .get_agent("ag_r43_02")
                .expect("g")
                .expect("a")
                .model
                .as_deref(),
            Some("m43_second")
        );
    }

    let _ = std::fs::remove_dir_all(&dir);
}

#[cfg(unix)]
#[test]
fn r44_01_02_03_04_monotonic_ts_six_tuple_prefix_count_and_seal_first_cleanup() {
    use std::os::unix::fs::PermissionsExt as _;

    #[cfg(target_os = "macos")]
    struct UchgGuard(std::path::PathBuf);
    #[cfg(target_os = "macos")]
    impl Drop for UchgGuard {
        fn drop(&mut self) {
            let _ = std::process::Command::new("chflags")
                .args(["nouchg", &self.0.to_string_lossy()])
                .status();
        }
    }

    let dir = std::env::temp_dir().join(format!(
        "orbit_r44_store_{}_{}",
        std::process::id(),
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let now_ts = Utc::now();
    let seed_ws_and_agent = |store: &OrbitStore, aid: &str, model: Option<&str>| {
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_r44".into(),
                title: "R44".into(),
                cwd: "/tmp".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now_ts,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: aid.into(),
                    workspace_id: "ws_r44".into(),
                    cwd: "/tmp".into(),
                    title: aid.into(),
                    provider: ProviderKind::Acp,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                    foreground_phase: None,
                    model: model.map(ToOwned::to_owned),
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now_ts),
                    last_human_prompt_at: None,
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    queued_prompts: Vec::new(),
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now_ts,
                    updated_at: now_ts,
                },
                None,
            )
            .expect("ag");
    };

    // (1) R44-01: Local `mode = Plan` takes global version 1 -> RPC 4 settles `model = first41`
    // (global version 2) -> strip `source_op_id` (pre-R42 schema) -> reopen MUST map `model`
    // version to 1 (NOT 4!) while keeping `mode` version at 3 -> RPC 5 updates `model = second41`!
    {
        let db = dir.join("r44_01_mode_then_model.db");
        {
            let store = OrbitStore::open(&db).expect("open 1");
            seed_ws_and_agent(&store, "ag_r44_01", Some("init44"));
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r44_01",
                    "g1",
                    "inst_1",
                    4,
                    Some("op_r44_4"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "first41",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("res4");
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r44_01",
                    "g1",
                    "inst_1",
                    5,
                    Some("op_r44_5"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "second41",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("res5");
            let _ = store.claim_shim_control_op_item_for_dispatch("op_r44_4", 0, false);
            let _ = store.claim_shim_control_op_item_for_dispatch("op_r44_5", 0, false);
            {
                let conn = rusqlite::Connection::open(&db).expect("raw");
                conn.execute_batch(
                    "UPDATE shim_control_operations SET op_seq = 0;
                     DELETE FROM agent_field_versions;
                     DELETE FROM host_kv WHERE key = 'agent_field_version_seq';",
                )
                .expect("reset");
            }
            // Unrelated local `mode = Plan` takes global version 1!
            store
                .update_agent_mode("ag_r44_01", &SessionMode::Plan)
                .expect("local mode plan");
            // RPC 4 settles `model = first41` taking global version 2!
            let out4 = store
                .settle_shim_control_op_item("ag_r44_01", "g1", "inst_1", "n:4", "applied", "", 10)
                .expect("settle4")
                .expect("some4");
            assert!(out4.applied_to_agent);
            {
                let conn = rusqlite::Connection::open(&db).expect("raw");
                let model_ver_before: i64 = conn
                    .query_row(
                        "SELECT version FROM agent_field_versions WHERE agent_id = 'ag_r44_01' AND field = 'model'",
                        [],
                        |r| r.get(0),
                    )
                    .expect("mv");
                assert_eq!(model_ver_before, 2);
                // Strip `source_op_id` column to exact pre-R42 schema!
                conn.execute_batch(
                    "CREATE TABLE agent_field_versions_old (
                         agent_id TEXT NOT NULL,
                         field TEXT NOT NULL,
                         version INTEGER NOT NULL DEFAULT 0,
                         updated_at TEXT NOT NULL,
                         PRIMARY KEY (agent_id, field)
                     );
                     INSERT INTO agent_field_versions_old (agent_id, field, version, updated_at)
                         SELECT agent_id, field, version, updated_at FROM agent_field_versions;
                     DROP TABLE agent_field_versions;
                     ALTER TABLE agent_field_versions_old RENAME TO agent_field_versions;",
                )
                .expect("strip source_op_id");
            }
        }
        let store2 = OrbitStore::open(&db).expect("upgrade open");
        {
            let conn = rusqlite::Connection::open(&db).expect("raw");
            let model_ver: i64 = conn
                .query_row(
                    "SELECT version FROM agent_field_versions WHERE agent_id = 'ag_r44_01' AND field = 'model'",
                    [],
                    |r| r.get(0),
                )
                .expect("mv2");
            let mode_ver: i64 = conn
                .query_row(
                    "SELECT version FROM agent_field_versions WHERE agent_id = 'ag_r44_01' AND field = 'mode'",
                    [],
                    |r| r.get(0),
                )
                .expect("modev2");
            assert_eq!(
                model_ver, 1,
                "R44-01: unrelated mode write MUST NOT shift model version 2 -> 4!"
            );
            assert_eq!(mode_ver, 3, "R44-01: local mode write must shift 1 -> 3");
        }
        let out5 = store2
            .settle_shim_control_op_item("ag_r44_01", "g1", "inst_1", "n:5", "applied", "", 11)
            .expect("settle5")
            .expect("some5");
        assert!(
            out5.applied_to_agent,
            "R44-01: RPC 5 MUST update agents.model"
        );
        let ag = store2.get_agent("ag_r44_01").expect("g").expect("a");
        assert_eq!(ag.model.as_deref(), Some("second41"));
        assert_eq!(ag.mode, SessionMode::Plan);
    }

    // (2) R44-02 + R44-03 + R44-04 on DB handoff:
    {
        let db = dir.join("r44_02_03_04_handoff.db");
        let store = OrbitStore::open(&db).expect("open");
        seed_ws_and_agent(&store, "ag_r44_h", None);
        for (idx, (op_id, rpc_num, val)) in [
            ("op_h44_1", 4_i64, "m44_1"),
            ("op_h44_2", 5_i64, "m44_2"),
            ("op_h44_3", 6_i64, "m44_3"),
        ]
        .into_iter()
        .enumerate()
        {
            let _ = idx;
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r44_h",
                    "g1",
                    "inst_44",
                    rpc_num,
                    Some(op_id),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: val,
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("res");
            let _ = store.claim_shim_control_op_item_for_dispatch(op_id, 0, false);
        }

        let primary = store.control_settlement_handoff_path().expect("primary");
        let seal_path = OrbitStore::legacy_control_settlement_seal_path(&primary);
        let make_rec = |op_id: &str, sub_index: i64, rk: &str, seq: u64, val: &str| {
            DurableControlSettlementRecord {
                version: 1,
                agent_id: "ag_r44_h".into(),
                shim_generation_id: "g1".into(),
                shim_instance_id: "inst_44".into(),
                op_id: op_id.into(),
                sub_index,
                rpc_key: rk.into(),
                frame_seq: seq,
                target_field: "model".into(),
                target_value: val.into(),
                status: "applied".into(),
                error_message: String::new(),
            }
        };
        let write_legacy = |recs: &[DurableControlSettlementRecord],
                            seal_count: u64,
                            prefix_len: Option<usize>| {
            let mut raw = String::new();
            for r in recs {
                raw.push_str(&serde_json::to_string(r).expect("ser"));
                raw.push('\n');
            }
            let pfx = &raw.as_bytes()[..prefix_len.unwrap_or(raw.len())];
            let seal_json = serde_json::json!({
                "version": 1,
                "record_count": seal_count,
                "byte_len": pfx.len() as u64,
                "sha256": OrbitStore::sha256_hex_handoff(pfx),
            })
            .to_string();
            std::fs::write(&primary, raw.as_bytes()).expect("w raw");
            std::fs::set_permissions(&primary, std::fs::Permissions::from_mode(0o600))
                .expect("c600");
            std::fs::write(&seal_path, format!("{seal_json}\n")).expect("w seal");
            std::fs::set_permissions(&seal_path, std::fs::Permissions::from_mode(0o600))
                .expect("c600s");
            raw.into_bytes()
        };

        // R44-02a: Legacy pair with non-existent `sub_index = 99` MUST fail closed with 0
        // settled & 0 migration!
        let bad_sub = vec![
            make_rec("op_h44_1", 99, "n:4", 4, "m44_1"),
            make_rec("op_h44_2", 0, "n:5", 5, "m44_2"),
        ];
        let bad_sub_bytes = write_legacy(&bad_sub, 2, None);
        let rep_sub = store
            .replay_control_settlement_handoff_report(None)
            .expect("rep sub");
        assert!(
            rep_sub.had_io_error && rep_sub.settled_count == 0,
            "R44-02: nonexistent sub_index in legacy handoff MUST fail closed"
        );
        assert_eq!(std::fs::read(&primary).expect("raw"), bad_sub_bytes);
        assert!(seal_path.exists());
        assert_eq!(
            store
                .get_shim_control_operation_by_op_id("op_h44_1")
                .expect("o1")[0]
                .status,
            "dispatched"
        );
        assert_eq!(
            store
                .get_shim_control_operation_by_op_id("op_h44_2")
                .expect("o2")[0]
                .status,
            "dispatched"
        );

        // R44-02b: Current self-sealed handoff with nonexistent `sub_index = 99` OR crossed
        // `op_id` MUST ALSO fail closed with 0 settled!
        let _ = std::fs::remove_file(&seal_path);
        OrbitStore::write_control_handoff_records_unlocked(&primary, &bad_sub)
            .expect("write self-sealed bad sub");
        let rep_cur_bad = store
            .replay_control_settlement_handoff_report(None)
            .expect("rep cur bad");
        assert!(
            rep_cur_bad.had_io_error && rep_cur_bad.settled_count == 0,
            "R44-02: nonexistent sub_index in current self-sealed handoff MUST fail closed"
        );
        assert_eq!(
            store
                .get_shim_control_operation_by_op_id("op_h44_1")
                .expect("o1")[0]
                .status,
            "dispatched"
        );
        assert!(
            store
                .settle_shim_control_op_item_verified(
                    "op_h44_2", 0, "ag_r44_h", "g1", "inst_44", "n:4", "applied", "", 4
                )
                .expect("verified mismatch")
                .is_none(),
            "R44-02: verified settle MUST return None on crossed op_id/rpc_key"
        );
        let _ = std::fs::remove_file(&primary);

        // R44-03: 3-record legacy handoff with seal hashing exact 2-record prefix but
        // `record_count = 1` MUST fail closed!
        let three_h = vec![
            make_rec("op_h44_1", 0, "n:4", 4, "m44_1"),
            make_rec("op_h44_2", 0, "n:5", 5, "m44_2"),
            make_rec("op_h44_3", 0, "n:6", 6, "m44_3"),
        ];
        let pfx2_len = format!(
            "{}\n{}\n",
            serde_json::to_string(&three_h[0]).expect("s0"),
            serde_json::to_string(&three_h[1]).expect("s1")
        )
        .len();
        let raw3 = write_legacy(&three_h, 1, Some(pfx2_len));
        let rep_fa_bad = store
            .replay_control_settlement_handoff_report(None)
            .expect("rep fa bad");
        assert!(
            rep_fa_bad.had_io_error && rep_fa_bad.settled_count == 0,
            "R44-03: tampered forward-append prefix count MUST fail closed"
        );
        assert_eq!(std::fs::read(&primary).expect("raw3"), raw3);
        assert!(seal_path.exists());

        // R44-04 (macOS `chflags uchg`): lock `.seal` for 2-record legacy handoff (leaving
        // op_h44_3 unanswered) -> TWO replay attempts MUST keep self-sealed `primary` AND
        // `.seal` intact; after unlock, replay settles op1/op2, deletes BOTH files, and dead
        // cleanup converges op3 -> `write_failed`!
        #[cfg(target_os = "macos")]
        {
            let two_h = &three_h[..2];
            write_legacy(two_h, 2, None);
            let st_lock = std::process::Command::new("chflags")
                .args(["uchg", &seal_path.to_string_lossy()])
                .status()
                .expect("chflags uchg");
            assert!(st_lock.success());
            let guard = UchgGuard(seal_path.clone());

            let rep_l1 = store
                .replay_control_settlement_handoff_report(None)
                .expect("rep l1");
            assert!(rep_l1.had_io_error && rep_l1.settled_count == 0);
            assert!(primary.exists() && seal_path.exists());

            let rep_l2 = store
                .replay_control_settlement_handoff_report(None)
                .expect("rep l2");
            assert!(rep_l2.had_io_error && rep_l2.settled_count == 0);
            assert!(
                primary.exists() && seal_path.exists(),
                "R44-04: repeated replay with unremovable .seal MUST preserve data file!"
            );

            // Unlock `.seal` -> converges cleanly to applied / applied / write_failed & 0 files!
            drop(guard);
            let rep_ok = store
                .replay_control_settlement_handoff_report(None)
                .expect("rep ok");
            assert!(!rep_ok.had_io_error && rep_ok.settled_count == 2);
            assert!(!primary.exists() && !seal_path.exists());
            let failed_cnt = store
                .fail_pending_shim_control_ops_for_dead_agent(
                    "ag_r44_h",
                    None,
                    &[],
                    "dead shim exit",
                )
                .expect("dead fail");
            assert_eq!(failed_cnt, 1);
            assert_eq!(
                store
                    .get_shim_control_operation_by_op_id("op_h44_1")
                    .expect("o1")[0]
                    .status,
                "applied"
            );
            assert_eq!(
                store
                    .get_shim_control_operation_by_op_id("op_h44_2")
                    .expect("o2")[0]
                    .status,
                "applied"
            );
            assert_eq!(
                store
                    .get_shim_control_operation_by_op_id("op_h44_3")
                    .expect("o3")[0]
                    .status,
                "write_failed"
            );
        }
        #[cfg(not(target_os = "macos"))]
        {
            // Healthy forward-append control settles all 3 cleanly!
            write_legacy(&three_h, 2, Some(pfx2_len));
            let rep_ok = store
                .replay_control_settlement_handoff_report(None)
                .expect("rep ok");
            assert!(!rep_ok.had_io_error && rep_ok.settled_count == 3);
            assert!(!primary.exists() && !seal_path.exists());
        }
    }

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn unresolved_timeline_gates_tracks_open_and_resolved_requests() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();
    let ws = WorkspaceSummary {
        workspace_id: "ws_gates".into(),
        title: "Gates".into(),
        cwd: "/tmp".into(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
        archived_at: None,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        project_root: Some("/tmp".into()),
        background: false,
        setup_status: WorkspaceSetupStatus::Idle,
        is_curated: false,
        title_locked: false,
        auto_clustered: false,
        mission_goal: None,
        board_revision: 0,
    };
    store.upsert_workspace(&ws).expect("ws");
    let ag = AgentSummary {
        agent_id: "ag_gates".into(),
        workspace_id: "ws_gates".into(),
        cwd: "/tmp".into(),
        title: "Gate test".into(),
        provider: ProviderKind::Antigravity,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        attention: AttentionState::None,
        latest_seq: 0,
        read_seq: 0,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        parent_agent_id: None,
        parent_host_id: None,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        queued_prompts: Vec::new(),
        handle: Some("gate".into()),
        cluster_suggestion: None,
        task_summary: None,
        is_pinned: false,
        pinned_order: 0,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    store.upsert_agent(&ag, None).expect("ag");

    store
        .append_timeline_event(
            "ag_gates",
            1,
            None,
            TimelinePayload::PermissionRequest {
                request_id: "p1".into(),
                title: "cmd 1".into(),
                detail: ToolCallDetail::Generic {
                    tool_name: "shell".into(),
                    arguments_json: "{}".into(),
                },
                allowed_decisions: vec!["allow".into(), "deny".into()],
                guardian_assessment: None,
                plan_approval: None,
            },
        )
        .expect("p1");
    store
        .append_timeline_event(
            "ag_gates",
            1,
            None,
            TimelinePayload::PermissionRequest {
                request_id: "p2".into(),
                title: "cmd 2".into(),
                detail: ToolCallDetail::Generic {
                    tool_name: "shell".into(),
                    arguments_json: "{}".into(),
                },
                allowed_decisions: vec!["allow".into(), "deny".into()],
                guardian_assessment: None,
                plan_approval: None,
            },
        )
        .expect("p2");
    store
        .append_timeline_event(
            "ag_gates",
            1,
            None,
            TimelinePayload::QuestionRequest {
                request_id: "q1".into(),
                questions: vec![],
            },
        )
        .expect("q1");
    store
        .append_timeline_event(
            "ag_gates",
            1,
            None,
            TimelinePayload::PermissionResolved {
                request_id: "p1".into(),
                decision: "allow".into(),
            },
        )
        .expect("resolve p1");

    let (open_perms, open_qs) = store
        .list_unresolved_timeline_gates("ag_gates")
        .expect("list unresolved gates");
    assert_eq!(open_perms, vec!["p2".to_string()]);
    assert_eq!(open_qs, vec!["q1".to_string()]);

    store
        .append_timeline_event(
            "ag_gates",
            1,
            None,
            TimelinePayload::PermissionResolved {
                request_id: "p2".into(),
                decision: "cancelled".into(),
            },
        )
        .expect("cancel p2");
    store
        .append_timeline_event(
            "ag_gates",
            1,
            None,
            TimelinePayload::QuestionResolved {
                request_id: "q1".into(),
                answers: vec![],
            },
        )
        .expect("cancel q1");
    let (open_perms2, open_qs2) = store
        .list_unresolved_timeline_gates("ag_gates")
        .expect("list after settle");
    assert!(open_perms2.is_empty());
    assert!(open_qs2.is_empty());
}

#[test]
fn last_human_prompt_at_is_monotonic_isolated_from_noise_and_backfills_legacy_once() {
    let db_path = std::env::temp_dir().join(format!(
        "orbit_human_prompt_sort_{}.sqlite",
        uuid::Uuid::new_v4().simple()
    ));
    let store = OrbitStore::open(&db_path).expect("open store");
    let t0 = Utc::now() - chrono::Duration::hours(2);
    let t1 = t0 + chrono::Duration::minutes(5);
    let t2 = t0 + chrono::Duration::minutes(10);

    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_1".into(),
            title: "Group 1".into(),
            cwd: "/tmp/proj".into(),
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
            project_root: Some("/tmp/proj".into()),
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: true,
        })
        .expect("ws1");
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_2".into(),
            title: "Group 2".into(),
            cwd: "/tmp/proj".into(),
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
            project_root: Some("/tmp/proj".into()),
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: true,
        })
        .expect("ws2");

    let mk_agent = |id: &str| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_1".into(),
        cwd: "/tmp/proj".into(),
        title: id.into(),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::AcceptEdits,
        status: AgentStatus::Idle,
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
    };

    let mut ag_live = mk_agent("ag_live");
    store.upsert_agent(&ag_live, None).expect("upsert live");
    assert_eq!(
        store
            .get_agent("ag_live")
            .expect("get")
            .expect("some")
            .last_human_prompt_at,
        None
    );

    // 1. Monotonic advancement & immunity to older timestamps / upsert_agent(None)
    let eff = store
        .touch_agent_human_prompt_at("ag_live", t2)
        .expect("touch t2");
    assert_eq!(eff, t2);
    let eff_older = store
        .touch_agent_human_prompt_at("ag_live", t1)
        .expect("touch older t1");
    assert_eq!(
        eff_older, t2,
        "older timestamp must never regress last_human_prompt_at"
    );
    ag_live.last_human_prompt_at = Some(t1);
    store
        .upsert_agent(&ag_live, None)
        .expect("upsert with older ts");
    assert_eq!(
        store
            .get_agent("ag_live")
            .expect("get")
            .expect("some")
            .last_human_prompt_at,
        Some(t2),
        "upsert_agent with older timestamp must not regress last_human_prompt_at"
    );
    ag_live.last_human_prompt_at = None;
    store
        .upsert_agent(&ag_live, None)
        .expect("upsert with None");
    assert_eq!(
        store
            .get_agent("ag_live")
            .expect("get")
            .expect("some")
            .last_human_prompt_at,
        Some(t2),
        "upsert_agent with None must not clear last_human_prompt_at"
    );

    // 2. Non-human updates (streaming, status, activity, move workspace, pin, model/mode) do not alter last_human_prompt_at
    store
        .append_timeline_event(
            "ag_live",
            1,
            None,
            TimelinePayload::AssistantMessage {
                item_id: "m1".into(),
                text: "reply".into(),
                streaming: false,
            },
        )
        .expect("assistant msg");
    store
        .update_agent_status(
            "ag_live",
            &AgentStatus::Running {
                turn_id: "t1".into(),
            },
        )
        .expect("status");
    store
        .touch_agent_activity("ag_live", Utc::now())
        .expect("activity");
    store
        .move_agent_to_workspace("ag_live", "ws_2", true)
        .expect("move ws");
    store
        .set_agent_pinned("ag_live", true, Some(100))
        .expect("pin");
    store
        .update_agent_mode("ag_live", &SessionMode::Auto)
        .expect("mode");
    store
        .update_agent_model("ag_live", Some("claude-sonnet"), None)
        .expect("model");
    let after_noise = store.get_agent("ag_live").expect("get").expect("some");
    assert_eq!(after_noise.last_human_prompt_at, Some(t2));
    assert!(
        after_noise.updated_at > t2,
        "updated_at retains its normal semantics"
    );

    // 3. enqueue_agent_prompt advances last_human_prompt_at on new queue item and is idempotent on retry
    let ag_q = mk_agent("ag_q");
    store.upsert_agent(&ag_q, None).expect("upsert q");
    let q1 = store
        .enqueue_agent_prompt("ag_q", "qid_same", "follow up", "follow up", &[])
        .expect("enqueue 1");
    let ts_after_q1 = store
        .get_agent("ag_q")
        .expect("get q")
        .expect("some")
        .last_human_prompt_at
        .expect("set on enqueue");
    assert_eq!(ts_after_q1, q1.created_at);
    std::thread::sleep(std::time::Duration::from_millis(5));
    let q1_retry = store
        .enqueue_agent_prompt("ag_q", "qid_same", "follow up", "follow up", &[])
        .expect("enqueue retry");
    assert_eq!(q1_retry.created_at, q1.created_at);
    let ts_after_retry = store
        .get_agent("ag_q")
        .expect("get q retry")
        .expect("some")
        .last_human_prompt_at
        .expect("still set");
    assert_eq!(
        ts_after_retry, ts_after_q1,
        "duplicate queue_id retry must not re-advance last_human_prompt_at"
    );

    // 4. Legacy one-time backfill restores max(user_prompt, queued_prompt) and leaves non-human sessions NULL
    let ag_legacy_prompted = mk_agent("ag_legacy_prompted");
    let ag_legacy_empty = mk_agent("ag_legacy_empty");
    store
        .upsert_agent(&ag_legacy_prompted, None)
        .expect("legacy1");
    store.upsert_agent(&ag_legacy_empty, None).expect("legacy2");
    store
        .append_timeline_event(
            "ag_legacy_prompted",
            1,
            None,
            TimelinePayload::UserPrompt {
                message_id: "u_old".into(),
                text: "old prompt".into(),
                badges: vec![],
            },
        )
        .expect("old user prompt");
    store
        .append_timeline_event(
            "ag_legacy_empty",
            1,
            None,
            TimelinePayload::AssistantMessage {
                item_id: "a_only".into(),
                text: "system only".into(),
                streaming: false,
            },
        )
        .expect("assistant only");
    // Simulate pre-upgrade DB by clearing last_human_prompt_at & host_kv backfill marker, then reopen
    {
        let conn = store.conn.lock().expect("lock");
        conn.execute(
            "UPDATE agents SET last_human_prompt_at = NULL WHERE agent_id IN ('ag_legacy_prompted', 'ag_legacy_empty')",
            [],
        )
        .expect("clear col");
        conn.execute(
            "DELETE FROM host_kv WHERE key = ?1",
            params![LEGACY_HUMAN_PROMPT_BACKFILL_KV_KEY],
        )
        .expect("clear marker");
    }
    drop(store);

    let reopened = OrbitStore::open(&db_path).expect("reopen for backfill");
    let restored_prompted = reopened
        .get_agent("ag_legacy_prompted")
        .expect("get")
        .expect("some");
    let restored_empty = reopened
        .get_agent("ag_legacy_empty")
        .expect("get")
        .expect("some");
    assert!(
        restored_prompted.last_human_prompt_at.is_some(),
        "legacy session with user_prompt timeline must restore last_human_prompt_at"
    );
    assert_eq!(
        restored_empty.last_human_prompt_at, None,
        "legacy session with zero human prompts must stay None (never copy updated_at)"
    );

    // Verify backfill does NOT re-run on subsequent reopen for post-upgrade NULL sessions
    reopened
        .append_timeline_event(
            "ag_legacy_empty",
            1,
            None,
            TimelinePayload::UserPrompt {
                message_id: "u_sys_resume".into(),
                text: "auto resume".into(),
                badges: vec![],
            },
        )
        .expect("non-human user_prompt event");
    drop(reopened);

    let reopened_again = OrbitStore::open(&db_path).expect("reopen 2");
    assert_eq!(
        reopened_again
            .get_agent("ag_legacy_empty")
            .expect("get")
            .expect("some")
            .last_human_prompt_at,
        None,
        "one-time backfill must not retroactively stamp post-upgrade NULL sessions on restart"
    );
}

#[test]
fn replica_agents_preserve_monotonic_last_human_prompt_at_across_stale_writes_and_reload() {
    let db_path = std::env::temp_dir().join(format!(
        "orbit_replica_hp_{}.sqlite",
        uuid::Uuid::new_v4().simple()
    ));
    let store = OrbitStore::open(&db_path).expect("open");
    let base = Utc::now() - chrono::Duration::hours(2);
    let t1 = base + chrono::Duration::minutes(10);
    let t2 = base + chrono::Duration::minutes(20);
    let t3 = base + chrono::Duration::minutes(30);

    let mut ag = AgentSummary {
        agent_id: "ag_rep".into(),
        workspace_id: "ws_rep".into(),
        cwd: "/tmp/rep".into(),
        title: "Replica".into(),
        provider: ProviderKind::Codex,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 1,
        timeline_epoch: 0,
        created_at: base,
        updated_at: t2,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(t2),
        last_human_prompt_at: Some(t2),
        queued_prompts: vec![],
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
    };
    store
        .upsert_replica_agents("host_a", std::slice::from_ref(&ag))
        .expect("initial batch");

    // Stale single update with older timestamp must not regress persisted value
    let mut stale_older = ag.clone();
    stale_older.last_human_prompt_at = Some(t1);
    store
        .upsert_single_replica_agent("host_a", &stale_older)
        .expect("stale single older");
    assert_eq!(
        store.list_replica_agents("host_a").expect("list")[0].last_human_prompt_at,
        Some(t2)
    );

    // Stale batch snapshot from older daemon (None) must not erase persisted value
    let mut stale_none = ag.clone();
    stale_none.last_human_prompt_at = None;
    store
        .upsert_replica_agents("host_a", std::slice::from_ref(&stale_none))
        .expect("stale batch none");
    assert_eq!(
        store.list_replica_agents("host_a").expect("list")[0].last_human_prompt_at,
        Some(t2)
    );

    // Newer single update advances persisted value and survives DB reopen
    ag.last_human_prompt_at = Some(t3);
    store
        .upsert_single_replica_agent("host_a", &ag)
        .expect("newer single");
    drop(store);

    let reopened = OrbitStore::open(&db_path).expect("reopen");
    assert_eq!(
        reopened.list_replica_agents("host_a").expect("list")[0].last_human_prompt_at,
        Some(t3),
        "monotonic replica last_human_prompt_at must survive client restart"
    );
    let _ = std::fs::remove_file(&db_path);
}

#[test]
fn enqueue_agent_prompt_dedups_already_persisted_user_prompt_message_id() {
    let store = OrbitStore::open_in_memory().expect("mem");
    let base = Utc::now() - chrono::Duration::hours(1);
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_1".into(),
            title: "WS".into(),
            cwd: "/tmp".into(),
            git_branch: None,
            is_worktree: false,
            updated_at: base,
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
        .expect("ws");
    let ag = AgentSummary {
        agent_id: "ag_dedup".into(),
        workspace_id: "ws_1".into(),
        cwd: "/tmp".into(),
        title: "Dedup".into(),
        provider: ProviderKind::Codex,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: base,
        updated_at: base,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(base),
        last_human_prompt_at: Some(base),
        queued_prompts: vec![],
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
    };
    store.upsert_agent(&ag, None).expect("upsert");
    let ev = store
        .append_timeline_event(
            "ag_dedup",
            1,
            None,
            TimelinePayload::UserPrompt {
                message_id: "qid_consumed".into(),
                text: "already delivered".into(),
                badges: vec![],
            },
        )
        .expect("append user prompt");
    let t_recorded = store
        .touch_agent_human_prompt_at("ag_dedup", ev.timestamp)
        .expect("touch");

    std::thread::sleep(std::time::Duration::from_millis(10));
    let retry = store
        .enqueue_agent_prompt(
            "ag_dedup",
            "qid_consumed",
            "already delivered",
            "already delivered",
            &[],
        )
        .expect("retry after consume");
    assert_eq!(retry.queue_id, "qid_consumed");
    let ag_after = store.get_agent("ag_dedup").expect("get").expect("some");
    assert!(
        ag_after.queued_prompts.is_empty(),
        "late retry of already-consumed queue_id must not re-insert into queue"
    );
    assert_eq!(
        ag_after.last_human_prompt_at,
        Some(t_recorded),
        "late retry of already-consumed queue_id must not re-advance last_human_prompt_at"
    );
}

#[test]
fn legacy_human_prompt_backfill_excludes_synthetic_resume_plan_and_subagent_initial_prompts() {
    let db_path = std::env::temp_dir().join(format!(
        "orbit_backfill_synth_{}.sqlite",
        uuid::Uuid::new_v4().simple()
    ));
    let store = OrbitStore::open(&db_path).expect("open");
    let base = Utc::now() - chrono::Duration::hours(2);
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_1".into(),
            title: "WS".into(),
            cwd: "/tmp".into(),
            git_branch: None,
            is_worktree: false,
            updated_at: base,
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
        .expect("ws");
    let mk = |id: &str, parent: Option<&str>, bg: bool| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_1".into(),
        cwd: "/tmp".into(),
        title: id.into(),
        provider: ProviderKind::Codex,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: parent.map(ToOwned::to_owned),
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: base,
        updated_at: base,
        archived_at: None,
        background: bg,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(base),
        last_human_prompt_at: None,
        queued_prompts: vec![],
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
    };

    store
        .upsert_agent(&mk("ag_resume_only", None, false), None)
        .expect("1");
    store
        .upsert_agent(&mk("ag_human_then_synth", None, false), None)
        .expect("2");
    store
        .upsert_agent(&mk("ag_sub_only_init", Some("ag_parent"), false), None)
        .expect("3");

    // 1. Only startup auto-resume -> must remain None
    store
        .append_timeline_event(
            "ag_resume_only",
            1,
            None,
            TimelinePayload::UserPrompt {
                message_id: "u_res".into(),
                text: "Resume working.".into(),
                badges: vec![],
            },
        )
        .expect("resume only");

    // 2. Real human prompt followed by auto-resume and plan-approval follow-up -> restores real human prompt
    let real_ev = store
        .append_timeline_event(
            "ag_human_then_synth",
            1,
            None,
            TimelinePayload::UserPrompt {
                message_id: "u_real".into(),
                text: "Please fix the sorting bug".into(),
                badges: vec![],
            },
        )
        .expect("real prompt");
    std::thread::sleep(std::time::Duration::from_millis(10));
    store
        .append_timeline_event(
            "ag_human_then_synth",
            1,
            None,
            TimelinePayload::UserPrompt {
                message_id: "u_res2".into(),
                text: "Resume working.".into(),
                badges: vec![],
            },
        )
        .expect("later resume");
    store
        .append_timeline_event(
            "ag_human_then_synth",
            1,
            None,
            TimelinePayload::UserPrompt {
                message_id: "u_plan".into(),
                text: "Approved plan and started build.".into(),
                badges: vec![],
            },
        )
        .expect("later plan followup");

    // 3. Subagent with only seq == 1 initial prompt -> must remain None
    store
        .append_timeline_event(
            "ag_sub_only_init",
            1,
            None,
            TimelinePayload::UserPrompt {
                message_id: "u_sub_init".into(),
                text: "Analyze files and report back".into(),
                badges: vec![],
            },
        )
        .expect("sub init");

    // Clear backfill marker and column to trigger one-time migration on reopen
    {
        let conn = store.conn.lock().expect("lock");
        conn.execute("UPDATE agents SET last_human_prompt_at = NULL", [])
            .expect("clear");
        conn.execute(
            "DELETE FROM host_kv WHERE key = ?1",
            params![LEGACY_HUMAN_PROMPT_BACKFILL_KV_KEY],
        )
        .expect("clear marker");
    }
    drop(store);

    let reopened = OrbitStore::open(&db_path).expect("reopen");
    assert_eq!(
        reopened
            .get_agent("ag_resume_only")
            .expect("get")
            .expect("some")
            .last_human_prompt_at,
        None,
        "session with only synthetic Resume working. must stay None"
    );
    assert_eq!(
        reopened
            .get_agent("ag_human_then_synth")
            .expect("get")
            .expect("some")
            .last_human_prompt_at,
        Some(real_ev.timestamp),
        "backfill must restore real human prompt timestamp, ignoring later synthetic prompts"
    );
    assert_eq!(
        reopened
            .get_agent("ag_sub_only_init")
            .expect("get")
            .expect("some")
            .last_human_prompt_at,
        None,
        "legacy subagent with only seq=1 initial prompt must stay None"
    );
    let _ = std::fs::remove_file(&db_path);
}

#[test]
fn rewind_agent_timeline_clamps_read_seq_and_resets_attention_at_zero() {
    let store = OrbitStore::open_in_memory().expect("in-memory store");
    let now = Utc::now();
    let aid = "ag_rewind_read_seq";
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_rewind".into(),
            title: "Rewind WS".into(),
            cwd: "/tmp/rewind".into(),
            git_branch: None,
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
        .expect("upsert workspace");
    let summary = AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_rewind".into(),
        cwd: "/tmp/rewind".into(),
        title: "Rewind Test".into(),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::Finished,
        last_activity_at: None,
        last_human_prompt_at: None,
        queued_prompts: vec![],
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
    };
    store.upsert_agent(&summary, None).expect("upsert agent");

    let ev1 = store
        .append_timeline_event(
            aid,
            1,
            Some("t1"),
            TimelinePayload::UserPrompt {
                message_id: "u1".into(),
                text: "first".into(),
                badges: vec![],
            },
        )
        .expect("ev1");
    let ev2 = store
        .append_timeline_event(
            aid,
            1,
            Some("t2"),
            TimelinePayload::UserPrompt {
                message_id: "u2".into(),
                text: "second".into(),
                badges: vec![],
            },
        )
        .expect("ev2");
    store
        .mark_agent_read_seq(aid, Some(500))
        .expect("mark read 500");

    // Partial rewind before ev2: latest_seq drops to ev1.seq, read_seq clamps to ev1.seq.
    let partial = store
        .rewind_agent_timeline(aid, ev2.seq)
        .expect("partial rewind")
        .expect("agent exists");
    assert_eq!(partial.agent.latest_seq, ev1.seq);
    assert_eq!(partial.agent.read_seq, ev1.seq);

    // Full rewind before ev1: latest_seq -> 0, read_seq -> 0, attention -> None.
    let full = store
        .rewind_agent_timeline(aid, ev1.seq)
        .expect("full rewind")
        .expect("agent exists");
    assert_eq!(full.agent.latest_seq, 0);
    assert_eq!(full.agent.read_seq, 0);
    assert_eq!(full.agent.attention, AttentionState::None);
}

#[test]
fn upgrade_from_v0_11_16_legacy_schema_preserves_data_and_creates_partial_index() {
    let dir = std::env::temp_dir().join(format!(
        "orbit_store_v0_11_16_upgrade_{}",
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&dir).expect("create temp dir");
    let db_path = dir.join("desktop-client.sqlite");

    // Construct a real-world pre-v0.11.17 (v0.11.16) database on disk where
    // `timeline_events` has 8 columns (NO `source_shim_seq`, `source_shim_gen`, or
    // `first_source_shim_seq`) and `PRAGMA user_version = 6`.
    {
        let conn = Connection::open(&db_path).expect("open raw legacy db");
        conn.execute_batch(
            "
            CREATE TABLE workspaces (
                workspace_id TEXT PRIMARY KEY,
                title        TEXT NOT NULL,
                cwd          TEXT NOT NULL,
                git_branch   TEXT,
                is_worktree  INTEGER NOT NULL DEFAULT 0,
                updated_at   TEXT NOT NULL
            );
            CREATE TABLE agents (
                agent_id        TEXT PRIMARY KEY,
                workspace_id    TEXT NOT NULL REFERENCES workspaces(workspace_id) ON DELETE CASCADE,
                cwd             TEXT NOT NULL,
                title           TEXT NOT NULL,
                provider_json   TEXT NOT NULL,
                model           TEXT,
                effort_json     TEXT,
                mode_json       TEXT NOT NULL,
                status_json     TEXT NOT NULL,
                parent_agent_id TEXT,
                persistence_ref TEXT,
                latest_seq      INTEGER NOT NULL DEFAULT 0,
                timeline_epoch  INTEGER NOT NULL DEFAULT 0,
                created_at      TEXT NOT NULL,
                updated_at      TEXT NOT NULL
            );
            CREATE TABLE timeline_events (
                seq          INTEGER PRIMARY KEY AUTOINCREMENT,
                epoch        INTEGER NOT NULL,
                agent_id     TEXT NOT NULL REFERENCES agents(agent_id) ON DELETE CASCADE,
                turn_id      TEXT,
                timestamp    TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                event_type   TEXT,
                coalesce_key TEXT
            );
            CREATE TABLE client_hosts (
                host_id               TEXT PRIMARY KEY,
                display_name          TEXT NOT NULL,
                daemon_pubkey_b64     TEXT NOT NULL,
                direct_endpoints_json TEXT NOT NULL,
                relay_url             TEXT,
                pairing_secret        TEXT NOT NULL DEFAULT '',
                mesh_participate      INTEGER NOT NULL DEFAULT 1,
                meta_json             TEXT,
                updated_at            TEXT NOT NULL
            );
            CREATE TABLE client_projects (
                project_id       TEXT PRIMARY KEY,
                host_id          TEXT NOT NULL,
                name             TEXT NOT NULL,
                directories_json TEXT NOT NULL,
                updated_at_ms    INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE client_replica_workspaces (
                host_id      TEXT NOT NULL,
                workspace_id TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (host_id, workspace_id)
            );
            CREATE TABLE client_replica_agents (
                host_id      TEXT NOT NULL,
                agent_id     TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (host_id, agent_id)
            );
            CREATE TABLE client_replica_events (
                agent_id     TEXT NOT NULL,
                seq          INTEGER NOT NULL,
                epoch        INTEGER NOT NULL,
                turn_id      TEXT,
                timestamp    TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                event_type   TEXT,
                coalesce_key TEXT,
                PRIMARY KEY (agent_id, seq)
            );
            CREATE TABLE client_replica_cursors (
                agent_id       TEXT PRIMARY KEY,
                contiguous_seq INTEGER NOT NULL DEFAULT 0,
                has_older      INTEGER NOT NULL DEFAULT 0
            );
            PRAGMA user_version = 6;
            ",
        )
        .expect("seed v0.11.16 schema");

        let open_assistant_payload = serde_json::to_string(&TimelinePayload::AssistantMessage {
            item_id: "legacy_open_item".into(),
            text: "partial answer".into(),
            streaming: true,
        })
        .expect("serialize open assistant payload");

        conn.execute(
            "INSERT INTO workspaces (workspace_id, title, cwd, is_worktree, updated_at)
             VALUES ('ws_legacy', 'Legacy WS', '/tmp/legacy', 0, '2026-12-01T12:00:00Z')",
            [],
        )
        .expect("insert workspace");
        conn.execute(
            "INSERT INTO agents (
                agent_id, workspace_id, cwd, title, provider_json, mode_json, status_json,
                latest_seq, timeline_epoch, created_at, updated_at
             ) VALUES (
                'ag_legacy', 'ws_legacy', '/tmp/legacy', 'Legacy Agent',
                '\"claude_code\"', '\"default\"', '\"idle\"',
                1, 1, '2026-12-01T12:00:00Z', '2026-12-01T12:00:00Z'
             )",
            [],
        )
        .expect("insert agent");
        conn.execute(
            "INSERT INTO timeline_events (
                seq, epoch, agent_id, turn_id, timestamp, payload_json, event_type, coalesce_key
             ) VALUES (
                1, 1, 'ag_legacy', 't_legacy', '2026-12-01T12:00:01Z', ?1,
                'assistant_message', 'item_id:legacy_open_item'
             )",
            params![open_assistant_payload],
        )
        .expect("insert legacy timeline event");
        conn.execute(
            "INSERT INTO client_hosts (
                host_id, display_name, daemon_pubkey_b64, direct_endpoints_json,
                pairing_secret, mesh_participate, updated_at
             ) VALUES (
                'host_legacy_1', 'MacBook Pro', 'pk_b64', '[\"ws://127.0.0.1:6868/ws\"]',
                'secret_legacy', 1, '2026-12-01T12:00:00Z'
             )",
            [],
        )
        .expect("insert client_host");
        conn.execute(
            "INSERT INTO client_projects (project_id, host_id, name, directories_json, updated_at_ms)
             VALUES ('proj_legacy_1', 'host_legacy_1', 'orbit', '[\"/tmp/legacy\"]', 1796139268000)",
            [],
        )
        .expect("insert client_project");
    }

    // Opening the legacy DB must migrate cleanly without failing on missing `source_shim_seq`.
    let store = OrbitStore::open(&db_path).expect("upgrade v0.11.16 store");

    let hosts = store.list_client_hosts().expect("list_client_hosts");
    assert_eq!(hosts.len(), 1);
    assert_eq!(hosts[0].host_id, "host_legacy_1");
    assert_eq!(hosts[0].display_name, "MacBook Pro");

    let projects = store.list_client_projects().expect("list_client_projects");
    assert_eq!(projects.len(), 1);
    assert_eq!(projects[0].project_id, "proj_legacy_1");

    let workspaces = store.list_workspaces().expect("list_workspaces");
    assert_eq!(workspaces.len(), 1);
    assert_eq!(workspaces[0].workspace_id, "ws_legacy");

    let agents = store.list_agents(None).expect("list_agents");
    assert_eq!(agents.len(), 1);
    assert_eq!(agents[0].agent_id, "ag_legacy");

    let open_segments =
        store.list_open_streaming_assistant_segments_with_source("ag_legacy", Some("t_legacy"));
    assert_eq!(open_segments.len(), 1);
    assert_eq!(open_segments[0].item_id, "legacy_open_item");
    assert_eq!(open_segments[0].source_shim_seq, 0);

    {
        let conn = store.conn.lock().expect("lock");
        for col in [
            "source_shim_seq",
            "source_shim_gen",
            "first_source_shim_seq",
        ] {
            assert!(
                table_has_column(&conn, "timeline_events", col).expect("table_has_column"),
                "timeline_events must contain migrated column {col}"
            );
        }
        let user_ver: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .expect("user_version");
        assert_eq!(user_ver, 6);

        let mut stmt = conn
            .prepare(
                "EXPLAIN QUERY PLAN
                 SELECT seq, payload_json
                 FROM timeline_events
                 WHERE agent_id = 'ag_legacy'
                   AND event_type = 'assistant_message'
                   AND source_shim_seq = 0
                   AND json_extract(payload_json, '$.streaming') = 1",
            )
            .expect("explain");
        let details: Vec<String> = stmt
            .query_map([], |r| r.get::<_, String>(3))
            .expect("query plan")
            .flatten()
            .collect();
        assert!(
            details
                .iter()
                .any(|d| d.contains("idx_timeline_events_unseq_open_assistant")),
            "upgraded DB must build and use partial index, plan={details:?}"
        );
    }

    drop(store);
    // Second open must remain idempotent.
    let reopened = OrbitStore::open(&db_path).expect("reopen upgraded store");
    assert_eq!(
        reopened.list_client_hosts().expect("hosts on reopen").len(),
        1
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn upgrade_from_ancient_schema_without_event_type_or_fast_mode_with_legacy_op_seq() {
    let dir = std::env::temp_dir().join(format!(
        "orbit_store_ancient_upgrade_{}",
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&dir).expect("create temp dir");
    let db_path = dir.join("orbit.db");

    // Simulate a database missing both `timeline_events.event_type` / `source_shim_seq`
    // AND `agents.effort_json` / `agents.fast_mode`, while also containing a legacy
    // `shim_control_operations` row (`op_seq = 0`) that triggers `has_legacy_zero_op_seq`
    // provenance verification (`agent_current_field_matches_target_tx`).
    {
        let conn = Connection::open(&db_path).expect("open raw ancient db");
        conn.execute_batch(
            "
            CREATE TABLE workspaces (
                workspace_id TEXT PRIMARY KEY,
                title        TEXT NOT NULL,
                cwd          TEXT NOT NULL,
                git_branch   TEXT,
                is_worktree  INTEGER NOT NULL DEFAULT 0,
                updated_at   TEXT NOT NULL
            );
            CREATE TABLE agents (
                agent_id        TEXT PRIMARY KEY,
                workspace_id    TEXT NOT NULL REFERENCES workspaces(workspace_id) ON DELETE CASCADE,
                cwd             TEXT NOT NULL,
                title           TEXT NOT NULL,
                provider_json   TEXT NOT NULL,
                model           TEXT,
                mode_json       TEXT NOT NULL,
                status_json     TEXT NOT NULL,
                parent_agent_id TEXT,
                persistence_ref TEXT,
                latest_seq      INTEGER NOT NULL DEFAULT 0,
                created_at      TEXT NOT NULL,
                updated_at      TEXT NOT NULL
            );
            CREATE TABLE timeline_events (
                seq          INTEGER PRIMARY KEY AUTOINCREMENT,
                epoch        INTEGER NOT NULL,
                agent_id     TEXT NOT NULL REFERENCES agents(agent_id) ON DELETE CASCADE,
                turn_id      TEXT,
                timestamp    TEXT NOT NULL,
                payload_json TEXT NOT NULL
            );
            CREATE TABLE shim_control_operations (
                op_id                TEXT NOT NULL,
                sub_index            INTEGER NOT NULL DEFAULT 0,
                agent_id             TEXT NOT NULL,
                shim_generation_id   TEXT NOT NULL,
                shim_instance_id     TEXT NOT NULL DEFAULT '',
                rpc_key              TEXT NOT NULL,
                rpc_id_num           INTEGER NOT NULL DEFAULT 0,
                method               TEXT NOT NULL DEFAULT '',
                target_field         TEXT NOT NULL DEFAULT '',
                target_value         TEXT NOT NULL DEFAULT '',
                status               TEXT NOT NULL DEFAULT 'reserved',
                error_message        TEXT NOT NULL DEFAULT '',
                resolved_at_shim_seq INTEGER NOT NULL DEFAULT 0,
                created_at           TEXT NOT NULL,
                updated_at           TEXT NOT NULL,
                PRIMARY KEY (op_id, sub_index)
            );
            CREATE TABLE agent_field_versions (
                agent_id   TEXT NOT NULL,
                field      TEXT NOT NULL,
                version    INTEGER NOT NULL DEFAULT 0,
                updated_at TEXT NOT NULL,
                PRIMARY KEY (agent_id, field)
            );
            ",
        )
        .expect("seed ancient schema");

        conn.execute(
            "INSERT INTO workspaces (workspace_id, title, cwd, is_worktree, updated_at)
             VALUES ('ws_old', 'Old WS', '/tmp/old', 0, '2026-12-01T10:00:00Z')",
            [],
        )
        .expect("insert ws");
        conn.execute(
            "INSERT INTO agents (
                agent_id, workspace_id, cwd, title, provider_json, mode_json, status_json,
                latest_seq, created_at, updated_at
             ) VALUES (
                'ag_old', 'ws_old', '/tmp/old', 'Old Agent',
                '\"claude_code\"', '\"default\"', '\"idle\"',
                0, '2026-12-01T10:00:00Z', '2026-12-01T10:00:00Z'
             )",
            [],
        )
        .expect("insert ag");
        conn.execute(
            "INSERT INTO shim_control_operations (
                op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                rpc_key, rpc_id_num, method, target_field, target_value,
                status, error_message, resolved_at_shim_seq, created_at, updated_at
             ) VALUES (
                'op_legacy_fast', 0, 'ag_old', 'gen_1', 'inst_1',
                'n:1', 1, 'set_fast_mode', 'fast_mode', 'false',
                'applied', '', 10, '2026-12-01T10:00:01Z', '2026-12-01T10:00:01Z'
             )",
            [],
        )
        .expect("insert legacy op");
        conn.execute(
            "INSERT INTO agent_field_versions (agent_id, field, version, updated_at)
             VALUES ('ag_old', 'fast_mode', 1, '2026-12-01T10:00:01Z')",
            [],
        )
        .expect("insert legacy field version");
    }

    let store = OrbitStore::open(&db_path).expect("upgrade ancient store");
    let (op_seq, ver, source_op_id): (i64, i64, String) = {
        let conn = store.conn.lock().expect("lock");
        let op_seq: i64 = conn
            .query_row(
                "SELECT op_seq FROM shim_control_operations WHERE op_id = 'op_legacy_fast'",
                [],
                |r| r.get(0),
            )
            .expect("op_seq");
        let (ver, src): (i64, String) = conn
            .query_row(
                "SELECT version, source_op_id FROM agent_field_versions WHERE agent_id = 'ag_old' AND field = 'fast_mode'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .expect("field version");
        (op_seq, ver, src)
    };
    assert_eq!(op_seq, 1);
    assert_eq!(ver, 1);
    assert_eq!(source_op_id, "op_legacy_fast");

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn remove_queued_prompt_and_cancel_unverified_dispatch_deletes_unsent_and_protects_delivered() {
    let store = OrbitStore::open_in_memory().expect("mem");
    let base = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_qdel".into(),
            title: "WS".into(),
            cwd: "/tmp".into(),
            git_branch: None,
            is_worktree: false,
            updated_at: base,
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
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_qdel".into(),
                workspace_id: "ws_qdel".into(),
                cwd: "/tmp".into(),
                title: "QDel".into(),
                provider: ProviderKind::Codex,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Running {
                    turn_id: "t_cur".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: base,
                updated_at: base,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(base),
                last_human_prompt_at: Some(base),
                queued_prompts: vec![],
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
        .expect("agent");

    // 1. Plain unsent queued item (no pending_prompt_dispatches row): must delete cleanly.
    store
        .enqueue_agent_prompt("ag_qdel", "q_plain", "hello", "hello", &[])
        .expect("enqueue plain");
    let removed_plain = store
        .remove_queued_prompt_and_cancel_unverified_dispatch("ag_qdel", "q_plain", "u_q_q_plain")
        .expect("remove plain");
    assert!(removed_plain);
    assert!(
        store
            .peek_queued_prompt("ag_qdel", "q_plain")
            .expect("peek plain")
            .is_none()
    );

    // 2. Queued item with unverified `'prepared'` dispatch row: must delete both queue & pending row.
    store
        .enqueue_agent_prompt("ag_qdel", "q_prep", "prepared", "prepared", &[])
        .expect("enqueue prep");
    let prep_req = ProtectiveQueueCommitRequest {
        agent_id: "ag_qdel",
        queue_id: "q_prep",
        message_id: "u_q_q_prep",
        turn_id: "t_prep",
        visible_text: "prepared",
        badges: Vec::new(),
        tree_oid: None,
    };
    store
        .record_pending_prompt_dispatch(&prep_req, Some("q_prep"))
        .expect("record prepared");
    let removed_prep = store
        .remove_queued_prompt_and_cancel_unverified_dispatch("ag_qdel", "q_prep", "u_q_q_prep")
        .expect("remove prep");
    assert!(removed_prep);
    assert!(
        store
            .peek_queued_prompt("ag_qdel", "q_prep")
            .expect("peek prep")
            .is_none()
    );
    assert!(
        store
            .get_pending_prompt_dispatch("ag_qdel", "u_q_q_prep")
            .expect("pending prep")
            .is_none()
    );

    // 3. Queued item with confirmed `'delivered'` dispatch row: must refuse deletion and keep both.
    store
        .enqueue_agent_prompt("ag_qdel", "q_deliv", "delivered", "delivered", &[])
        .expect("enqueue deliv");
    let deliv_req = ProtectiveQueueCommitRequest {
        agent_id: "ag_qdel",
        queue_id: "q_deliv",
        message_id: "u_q_q_deliv",
        turn_id: "t_deliv",
        visible_text: "delivered",
        badges: Vec::new(),
        tree_oid: None,
    };
    store
        .record_pending_prompt_dispatch(&deliv_req, Some("q_deliv"))
        .expect("record deliv");
    store
        .mark_pending_prompt_dispatch_delivered("ag_qdel", "u_q_q_deliv")
        .expect("mark delivered");
    let removed_deliv = store
        .remove_queued_prompt_and_cancel_unverified_dispatch("ag_qdel", "q_deliv", "u_q_q_deliv")
        .expect("refuse deliv");
    assert!(!removed_deliv);
    assert!(
        store
            .peek_queued_prompt("ag_qdel", "q_deliv")
            .expect("peek deliv")
            .is_some()
    );
}

fn make_ssot_test_agent(agent_id: &str, workspace_id: &str, status: AgentStatus) -> AgentSummary {
    let now = Utc::now();
    AgentSummary {
        agent_id: agent_id.into(),
        workspace_id: workspace_id.into(),
        cwd: "/tmp".into(),
        title: "SSOT Test".into(),
        provider: ProviderKind::Antigravity,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status,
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
        last_human_prompt_at: Some(now),
        queued_prompts: vec![],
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
    }
}

fn seed_ssot_workspace(store: &OrbitStore, ws_id: &str) {
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: ws_id.into(),
            title: "WS SSOT".into(),
            cwd: "/tmp".into(),
            git_branch: None,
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
        .expect("ws");
}

#[test]
fn session_state_ssot_cross_turn_bg_tool_settles_all_historical_turns() {
    let store = OrbitStore::open_in_memory().expect("store");
    seed_ssot_workspace(&store, "ws_ssot_1");
    store
        .upsert_agent(
            &make_ssot_test_agent("ag_ssot_1", "ws_ssot_1", AgentStatus::Idle),
            None,
        )
        .expect("agent");

    // Reproduce the exact production incident: 19 historical turns each start a `schedule`
    // background tool in `turn_i` and complete it in a later `bgwait_i` turn.
    let mut sseq = 100u64;
    for i in 1..=19u64 {
        let tid = format!("turn_hist_{i}");
        let bg_tid = format!("bgwait_hist_{i}");
        let cid = format!("call_sched_{i}");
        store
            .append_timeline_event_deduped_with_shim_source(
                "ag_ssot_1",
                1,
                Some(&tid),
                TimelinePayload::UserPrompt {
                    message_id: format!("m_{i}"),
                    text: format!("run patrol {i}"),
                    badges: vec![],
                },
                sseq,
                "sgen_1",
            )
            .expect("prompt");
        sseq += 1;
        store
            .append_timeline_event_deduped_with_shim_source(
                "ag_ssot_1",
                1,
                Some(&tid),
                TimelinePayload::StatusChanged {
                    status: AgentStatus::Running {
                        turn_id: tid.clone(),
                    },
                },
                sseq,
                "sgen_1",
            )
            .expect("running");
        sseq += 1;
        store
            .append_timeline_event_deduped_with_shim_source(
                "ag_ssot_1",
                1,
                Some(&tid),
                TimelinePayload::ToolCall {
                    call_id: cid.clone(),
                    status: ToolCallStatus::Running,
                    detail: ToolCallDetail::Generic {
                        tool_name: "schedule".into(),
                        arguments_json: "{}".into(),
                    },
                    background_task: Some(orbit_protocol::BackgroundTaskInfo {
                        task_id: Some(format!("sched_{i}")),
                        label: Some("timer:90m".into()),
                        log_path: None,
                    }),
                },
                sseq,
                "sgen_1",
            )
            .expect("tool start");
        sseq += 1;
        // Tool completes in a DIFFERENT turn_id (`bgwait_hist_i`).
        store
            .append_timeline_event_deduped_with_shim_source(
                "ag_ssot_1",
                1,
                Some(&bg_tid),
                TimelinePayload::ToolCall {
                    call_id: cid,
                    status: ToolCallStatus::Completed,
                    detail: ToolCallDetail::Generic {
                        tool_name: "schedule".into(),
                        arguments_json: "{}".into(),
                    },
                    background_task: Some(orbit_protocol::BackgroundTaskInfo {
                        task_id: Some(format!("sched_{i}")),
                        label: Some("timer:90m".into()),
                        log_path: None,
                    }),
                },
                sseq,
                "sgen_1",
            )
            .expect("tool complete cross-turn");
        sseq += 1;
    }

    // Final foreground settlement to Idle at sseq = 4117.
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_ssot_1",
            1,
            None,
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            4117,
            "sgen_1",
        )
        .expect("idle");

    let settled = store
        .try_list_settled_turn_ids("ag_ssot_1")
        .expect("try_list_settled_turn_ids");
    for i in 1..=19u64 {
        assert!(
            settled.contains(&format!("turn_hist_{i}")),
            "historical turn_hist_{i} must be settled after cross-turn bg tool completion + Idle"
        );
    }
    assert!(
        store
            .list_open_provider_bg_tasks("ag_ssot_1")
            .expect("bg tasks")
            .is_empty(),
        "all cross-turn completed provider_bg_tasks must be closed"
    );
    assert_eq!(
        store
            .max_settled_status_shim_seq("ag_ssot_1", "sgen_1")
            .expect("max settled"),
        4117
    );

    // Cross-turn AND cross-call_id completion linked by provider `task_id` must also close
    // `provider_bg_tasks` cleanly!
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_ssot_1",
            1,
            Some("turn_xcall_1"),
            TimelinePayload::ToolCall {
                call_id: "call_start_A".into(),
                status: ToolCallStatus::Running,
                detail: ToolCallDetail::Generic {
                    tool_name: "run_command".into(),
                    arguments_json: "{}".into(),
                },
                background_task: Some(orbit_protocol::BackgroundTaskInfo {
                    task_id: Some("task_shared_T".into()),
                    label: Some("bg build".into()),
                    log_path: None,
                }),
            },
            4118,
            "sgen_1",
        )
        .expect("start A");
    assert_eq!(
        store
            .list_open_provider_bg_tasks("ag_ssot_1")
            .expect("open")
            .len(),
        1
    );
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_ssot_1",
            1,
            Some("bgwait_xcall_2"),
            TimelinePayload::ToolCall {
                call_id: "call_finish_B".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::Generic {
                    tool_name: "run_command".into(),
                    arguments_json: "{}".into(),
                },
                background_task: Some(orbit_protocol::BackgroundTaskInfo {
                    task_id: Some("task_shared_T".into()),
                    label: Some("bg build".into()),
                    log_path: None,
                }),
            },
            4119,
            "sgen_1",
        )
        .expect("finish B");
    assert!(
        store
            .list_open_provider_bg_tasks("ag_ssot_1")
            .expect("closed by task_id")
            .is_empty(),
        "completing under a different call_id with matching task_id must close provider_bg_tasks"
    );
}

#[test]
fn session_state_ssot_r19_01_stop_at_same_shim_seq_never_swallowed() {
    let store = OrbitStore::open_in_memory().expect("store");
    seed_ssot_workspace(&store, "ws_ssot_2");
    store
        .upsert_agent(
            &make_ssot_test_agent("ag_ssot_2", "ws_ssot_2", AgentStatus::Idle),
            None,
        )
        .expect("agent");

    // 1. Initial Idle at shim_seq=4117.
    let (ev1, m1) = store
        .append_timeline_event_deduped_with_shim_source(
            "ag_ssot_2",
            1,
            Some("t_old"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            4117,
            "sgen_1",
        )
        .expect("idle1");
    assert!(m1);

    // 2. Exact back-to-back duplicate Idle@4117 STILL deduplicates cleanly.
    let (ev1_dup, m1_dup) = store
        .append_timeline_event_deduped_with_shim_source(
            "ag_ssot_2",
            1,
            Some("t_old"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            4117,
            "sgen_1",
        )
        .expect("idle1 dup");
    assert!(!m1_dup);
    assert_eq!(ev1_dup.seq, ev1.seq);

    // 3. Transition to Running at the same shim_seq=4117.
    let (_, m2) = store
        .append_timeline_event_deduped_with_shim_source(
            "ag_ssot_2",
            1,
            Some("t_old"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Running {
                    turn_id: "t_old".into(),
                },
            },
            4117,
            "sgen_1",
        )
        .expect("running");
    assert!(m2);
    let ag_run = store.get_agent("ag_ssot_2").expect("get").expect("some");
    assert!(matches!(ag_run.status, AgentStatus::Running { .. }));
    assert!(
        ag_run.foreground_started_at_ms.is_some(),
        "Running status must populate foreground_started_at_ms from turn_lifecycle"
    );

    // 4. User clicks Stop -> emits Idle at the EXACT SAME shim_seq=4117!
    //    R19-01 dedup MUST NOT match the earlier pre-Running Idle@4117 row.
    let (ev3, m3) = store
        .append_timeline_event_deduped_with_shim_source(
            "ag_ssot_2",
            1,
            Some("t_old"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            4117,
            "sgen_1",
        )
        .expect("stop idle");
    assert!(
        m3,
        "Idle after Running on the same shim_seq MUST NOT be swallowed"
    );
    assert!(ev3.seq > ev1.seq);
    let ag_stopped = store.get_agent("ag_ssot_2").expect("get").expect("some");
    assert!(
        matches!(ag_stopped.status, AgentStatus::Idle),
        "agents.status_json MUST transition to Idle on same-shim_seq Stop"
    );
    assert!(
        ag_stopped.foreground_started_at_ms.is_none(),
        "foreground_started_at_ms MUST clear to None on Idle"
    );
}

#[test]
fn session_state_ssot_infer_reattach_ignores_streaming_before_settled_status() {
    let store = OrbitStore::open_in_memory().expect("store");
    seed_ssot_workspace(&store, "ws_ssot_3");
    store
        .upsert_agent(
            &make_ssot_test_agent("ag_ssot_3", "ws_ssot_3", AgentStatus::Idle),
            None,
        )
        .expect("agent");

    // Open streaming assistant message followed by settled Idle status.
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_ssot_3",
            1,
            Some("turn_stale_stream"),
            TimelinePayload::AssistantMessage {
                item_id: "m_stream_1".into(),
                text: "partial".into(),
                streaming: true,
            },
            50,
            "sgen_1",
        )
        .expect("stream");
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_ssot_3",
            1,
            Some("turn_stale_stream"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            51,
            "sgen_1",
        )
        .expect("idle");

    let empty = std::collections::HashSet::new();
    assert_eq!(
        store.infer_reattach_active_turn_id_excluding("ag_ssot_3", &AgentStatus::Idle, &empty),
        None,
        "stale streaming:true before StatusChanged(Idle) MUST NOT infer an active turn"
    );

    // Also check first-class Waiting (1 timer) counts as foreground-settled.
    let waiting_status = AgentStatus::Waiting {
        turn_id: Some("bg_1".into()),
        waiting_on: orbit_protocol::AgentWaitingSummary {
            timers: 1,
            ..Default::default()
        },
    };
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_ssot_3",
            1,
            Some("bg_1"),
            TimelinePayload::StatusChanged {
                status: waiting_status.clone(),
            },
            52,
            "sgen_1",
        )
        .expect("waiting");
    assert_eq!(
        store.infer_reattach_active_turn_id_excluding("ag_ssot_3", &waiting_status, &empty),
        None,
        "background waiting status MUST NOT resurrect older streaming turn"
    );
}

#[test]
fn unsolicited_post_settlement_streaming_never_resurrects_ended_turn_on_reattach() {
    let store = OrbitStore::open_in_memory().expect("store");
    seed_ssot_workspace(&store, "ws_hermes_unsolicited");
    store
        .upsert_agent(
            &make_ssot_test_agent("ag_hermes_1", "ws_hermes_unsolicited", AgentStatus::Idle),
            None,
        )
        .expect("agent");

    // 1. Turn 1 finishes cleanly with StatusChanged(Idle).
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_hermes_1",
            1,
            Some("turn_1"),
            TimelinePayload::UserPrompt {
                message_id: "u_1".into(),
                text: "connect gmail".into(),
                badges: vec![],
            },
            100,
            "sgen_h",
        )
        .expect("u1");
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_hermes_1",
            1,
            Some("turn_1"),
            TimelinePayload::AssistantMessage {
                item_id: "acp_msg_turn_1_1".into(),
                text: "Click link".into(),
                streaming: false,
            },
            101,
            "sgen_h",
        )
        .expect("a1");
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_hermes_1",
            1,
            Some("turn_1"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            102,
            "sgen_h",
        )
        .expect("idle1");

    // 2. Minutes later while Idle, Hermes emits an unsolicited background timeout chunk carrying
    //    the already-settled turn ID and leaving `streaming: true` without a closing Idle.
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_hermes_1",
            1,
            Some("turn_1"),
            TimelinePayload::AssistantMessage {
                item_id: "acp_msg_turn_1_2".into(),
                text: "Gmail auth wait timed out.".into(),
                streaming: true,
            },
            103,
            "sgen_h",
        )
        .expect("unsolicited");

    let empty = std::collections::HashSet::new();
    assert_eq!(
        store.infer_reattach_active_turn_id_excluding("ag_hermes_1", &AgentStatus::Idle, &empty),
        None,
        "unsolicited post-settlement streaming:true carrying an ended turn_id MUST NOT resurrect an active turn on Idle reattach"
    );

    // 3. Even after newer UserPrompts are committed after the unsolicited chunk,
    //    `finalize_all_open_streaming_assistant_messages` must still finalize the older open row.
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_hermes_1",
            1,
            Some("turn_2"),
            TimelinePayload::UserPrompt {
                message_id: "u_2".into(),
                text: "hello".into(),
                badges: vec![],
            },
            104,
            "sgen_h",
        )
        .expect("u2");
    let finalized = store
        .finalize_all_open_streaming_assistant_messages("ag_hermes_1")
        .expect("finalize all");
    assert_eq!(finalized.len(), 1);
    match &finalized[0].payload {
        TimelinePayload::AssistantMessage {
            item_id, streaming, ..
        } => {
            assert_eq!(item_id, "acp_msg_turn_1_2");
            assert!(!streaming);
        }
        other => panic!("unexpected payload: {other:?}"),
    }
    assert!(
        store
            .list_open_streaming_assistant_segments_with_source("ag_hermes_1", Some("turn_1"))
            .is_empty(),
        "open unsolicited segment must be finalized cleanly"
    );
}

#[test]
fn session_state_ssot_phantom_detector_and_healer_protects_silent_thinking() {
    let store = OrbitStore::open_in_memory().expect("store");
    seed_ssot_workspace(&store, "ws_ssot_4");
    store
        .upsert_agent(
            &make_ssot_test_agent("ag_phantom", "ws_ssot_4", AgentStatus::Idle),
            None,
        )
        .expect("phantom agent");
    store
        .upsert_agent(
            &make_ssot_test_agent("ag_silent", "ws_ssot_4", AgentStatus::Idle),
            None,
        )
        .expect("silent agent");

    // Case A: Exact pre-contaminated phantom resurrection pattern (`old_turn` existed before
    // `Idle@4117`, then `Running(old_turn)@4117` appeared with zero new prompts/activity).
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_phantom",
            1,
            Some("turn_old"),
            TimelinePayload::UserPrompt {
                message_id: "u_old".into(),
                text: "old work".into(),
                badges: vec![],
            },
            4000,
            "sgen_p",
        )
        .expect("old prompt");
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_phantom",
            1,
            Some("turn_old"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            4117,
            "sgen_p",
        )
        .expect("old idle");
    let phantom_running = AgentStatus::Running {
        turn_id: "turn_old".into(),
    };
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_phantom",
            1,
            Some("turn_old"),
            TimelinePayload::StatusChanged {
                status: phantom_running.clone(),
            },
            4117,
            "sgen_p",
        )
        .expect("phantom running");

    let detected = store
        .detect_phantom_resurrected_running_turn("ag_phantom", &phantom_running, "sgen_p")
        .expect("detect");
    assert_eq!(detected, Some(("turn_old".to_string(), 4117)));

    let healed = store
        .heal_phantom_running_turn_to_idle("ag_phantom", "turn_old", "sgen_p", 4117)
        .expect("heal")
        .expect("healed agent");
    assert!(matches!(healed.1.status, AgentStatus::Idle));
    assert!(healed.1.foreground_started_at_ms.is_none());
    assert_eq!(
        store
            .detect_phantom_resurrected_running_turn("ag_phantom", &healed.1.status, "sgen_p")
            .expect("re-detect"),
        None
    );

    // Case B: Genuine silent long-thinking turn (`Idle@4117`, then NEW UserPrompt + Running
    // with brand-new turn_id at the same shim_seq=4117 and zero model output yet).
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_silent",
            1,
            Some("turn_prev"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            4117,
            "sgen_s",
        )
        .expect("prev idle");
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_silent",
            1,
            Some("turn_new_thinking"),
            TimelinePayload::UserPrompt {
                message_id: "u_new".into(),
                text: "deep analysis".into(),
                badges: vec![],
            },
            4117,
            "sgen_s",
        )
        .expect("new prompt");
    let genuine_running = AgentStatus::Running {
        turn_id: "turn_new_thinking".into(),
    };
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_silent",
            1,
            Some("turn_new_thinking"),
            TimelinePayload::StatusChanged {
                status: genuine_running.clone(),
            },
            4117,
            "sgen_s",
        )
        .expect("genuine running");

    assert_eq!(
        store
            .detect_phantom_resurrected_running_turn("ag_silent", &genuine_running, "sgen_s")
            .expect("detect silent"),
        None,
        "genuine silent long-thinking turn MUST NEVER be misclassified as phantom"
    );
}

#[test]
fn session_state_ssot_atomic_phantom_heal_aborts_on_live_turn_and_preserves_epoch() {
    let store = OrbitStore::open_in_memory().expect("store");
    seed_ssot_workspace(&store, "ws_ssot_5");
    let mut ag = make_ssot_test_agent("ag_atomic_heal", "ws_ssot_5", AgentStatus::Idle);
    ag.timeline_epoch = 2;
    store.upsert_agent(&ag, None).expect("agent");

    // Pre-contaminated phantom sequence at epoch 2 (`old_turn` -> `Idle@77` -> `Running(old_turn)@77`).
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_atomic_heal",
            2,
            Some("turn_ep2_old"),
            TimelinePayload::UserPrompt {
                message_id: "u_ep2".into(),
                text: "old".into(),
                badges: vec![],
            },
            70,
            "sgen_e2",
        )
        .expect("old prompt");
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_atomic_heal",
            2,
            Some("turn_ep2_old"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            77,
            "sgen_e2",
        )
        .expect("old idle");
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_atomic_heal",
            2,
            Some("turn_ep2_old"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Running {
                    turn_id: "turn_ep2_old".into(),
                },
            },
            77,
            "sgen_e2",
        )
        .expect("phantom running");

    let (tid, sseq, healed_ev, healed_ag) = store
        .detect_and_heal_phantom_resurrected_running_turn("ag_atomic_heal", "sgen_e2")
        .expect("atomic heal")
        .expect("should heal phantom");
    assert_eq!(tid, "turn_ep2_old");
    assert_eq!(sseq, 77);
    assert_eq!(
        healed_ev.epoch, 2,
        "atomic phantom heal MUST preserve agent's current timeline_epoch"
    );
    assert!(matches!(healed_ag.status, AgentStatus::Idle));

    // Second call sees live DB is already Idle -> clean no-op `Ok(None)`.
    assert!(
        store
            .detect_and_heal_phantom_resurrected_running_turn("ag_atomic_heal", "sgen_e2")
            .expect("second call")
            .is_none()
    );

    // Concurrent genuine new turn arrives before atomic heal -> MUST NOT overwrite live Running(B)!
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_atomic_heal",
            2,
            Some("turn_live_b"),
            TimelinePayload::UserPrompt {
                message_id: "u_live_b".into(),
                text: "fresh prompt".into(),
                badges: vec![],
            },
            78,
            "sgen_e2",
        )
        .expect("new prompt B");
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_atomic_heal",
            2,
            Some("turn_live_b"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Running {
                    turn_id: "turn_live_b".into(),
                },
            },
            78,
            "sgen_e2",
        )
        .expect("live running B");
    assert!(
        store
            .detect_and_heal_phantom_resurrected_running_turn("ag_atomic_heal", "sgen_e2")
            .expect("heal against live B")
            .is_none(),
        "atomic heal MUST abort cleanly when live DB moved to a genuine new turn"
    );
    let live_after = store
        .get_agent("ag_atomic_heal")
        .expect("get")
        .expect("some");
    assert_eq!(
        live_after.status,
        AgentStatus::Running {
            turn_id: "turn_live_b".into()
        }
    );
}

#[test]
fn wal_read_pool_allows_concurrent_reads_while_write_lock_held() {
    use std::sync::{Arc, Barrier};

    let mem = OrbitStore::open_in_memory().expect("open in-memory");
    assert!(
        mem.read_pool.is_none(),
        "in-memory store must transparently fall back to write connection"
    );

    let dir = std::env::temp_dir().join(format!("orbit_wal_pool_{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let db_path = dir.join("orbit.sqlite");
    let store = Arc::new(OrbitStore::open(&db_path).expect("open file store"));
    assert!(
        store.read_pool.is_some(),
        "file-backed store must initialize bounded WAL ReadPool"
    );

    // Verify PRAGMA secure_delete = OFF on write connection and PRAGMA query_only = ON on read pool.
    {
        let w = store.write_conn().expect("write conn");
        let secure_del: i64 = w
            .query_row("PRAGMA secure_delete", [], |r| r.get(0))
            .expect("secure_delete pragma");
        assert_eq!(secure_del, 0, "global PRAGMA secure_delete should be OFF");
    }
    {
        let r = store.read_conn().expect("read conn");
        let query_only: i64 = r
            .query_row("PRAGMA query_only", [], |row| row.get(0))
            .expect("query_only pragma");
        assert_eq!(query_only, 1, "pooled read conn must enforce query_only=ON");
    }

    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_wal".into(),
            title: "WAL Pool".into(),
            cwd: "/tmp/wal_pool".into(),
            git_branch: None,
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
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_wal".into(),
                workspace_id: "ws_wal".into(),
                cwd: "/tmp/wal_pool".into(),
                title: "WAL Agent".into(),
                provider: ProviderKind::Codex,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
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
        .expect("agent");
    store
        .append_timeline_event(
            "ag_wal",
            0,
            Some("turn_1"),
            TimelinePayload::UserPrompt {
                message_id: "m_wal_1".into(),
                text: "hello wal".into(),
                badges: Vec::new(),
            },
        )
        .expect("ev 1");
    store
        .append_audit_event(
            "permission",
            "allow",
            "human",
            Some("ag_wal"),
            "ok",
            &serde_json::json!({"k": "v"}),
        )
        .expect("audit");

    // Hold the write mutex AND an open IMMEDIATE write transaction while 4 concurrent readers run.
    // Without a WAL ReadPool, these reader threads would deadlock waiting on `self.conn`.
    {
        let mut wconn = store.write_conn().expect("lock write conn");
        let tx = wconn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .expect("begin immediate");
        let barrier = Arc::new(Barrier::new(4));
        let mut handles = Vec::new();
        for _ in 0..4 {
            let st = Arc::clone(&store);
            let b = Arc::clone(&barrier);
            handles.push(std::thread::spawn(move || {
                b.wait();
                let ag = st.get_agent("ag_wal").expect("get_agent").expect("exists");
                assert_eq!(ag.agent_id, "ag_wal");
                let (evs, _) = st
                    .fetch_timeline_since("ag_wal", 0, 50)
                    .expect("fetch_timeline_since");
                assert_eq!(evs.len(), 1);
                let audit = st.verify_audit_chain(None).expect("verify_audit_chain");
                assert_eq!(audit.broken_seq, None);
                assert_eq!(audit.verified_entries, 1);
                let wss = st.list_workspaces().expect("list_workspaces");
                assert_eq!(wss.len(), 1);
            }));
        }
        for h in handles {
            h.join()
                .expect("reader thread must not block on write lock");
        }
        tx.commit().expect("commit empty tx");
    }

    // Verify new writes commit and are immediately visible to pooled read connections.
    store
        .append_timeline_event(
            "ag_wal",
            0,
            Some("turn_1"),
            TimelinePayload::AssistantMessage {
                item_id: "a_wal_1".into(),
                text: "world wal".into(),
                streaming: false,
            },
        )
        .expect("ev 2");
    let (evs_after, _) = store.fetch_timeline_since("ag_wal", 0, 50).expect("after");
    assert_eq!(evs_after.len(), 2);

    drop(store);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn explain_query_plan_verifies_wave2_indexes() {
    let store = OrbitStore::open_in_memory().expect("open");
    let conn = store.write_conn().expect("conn");

    let explain = |sql: &str| -> Vec<String> {
        let mut stmt = conn
            .prepare(&format!("EXPLAIN QUERY PLAN {sql}"))
            .expect("prepare explain");
        stmt.query_map([], |r| r.get::<_, String>(3))
            .expect("query explain")
            .collect::<Result<Vec<_>, _>>()
            .expect("collect explain")
    };

    // 1. query_coalesce_boundary_seq (daemon ToolCall split scalar subqueries)
    let coalesce_daemon = explain(
        "SELECT MAX(
             COALESCE((
                 SELECT seq FROM timeline_events
                 WHERE agent_id = 'ag_1' AND event_type = 'user_prompt'
                 ORDER BY seq DESC LIMIT 1
             ), 0),
             COALESCE((
                 SELECT seq FROM timeline_events
                 WHERE agent_id = 'ag_1' AND event_type = 'agent_message'
                   AND COALESCE(json_extract(payload_json, '$.delivery_status'), '') != 'queued'
                   AND json_extract(payload_json, '$.blocking_turn_id') IS NULL
                 ORDER BY seq DESC LIMIT 1
             ), 0)
         )",
    );
    let joined_daemon = coalesce_daemon.join(" | ");
    assert!(
        joined_daemon.contains("idx_timeline_agent_type_seq"),
        "expected idx_timeline_agent_type_seq, got: {joined_daemon}"
    );
    assert!(
        !joined_daemon.contains("SCAN timeline_events"),
        "unexpected full scan in coalesce daemon boundary: {joined_daemon}"
    );

    // 2. query_coalesce_boundary_seq (replica ToolCall split scalar subqueries)
    let coalesce_replica = explain(
        "SELECT MAX(
             COALESCE((
                 SELECT seq FROM client_replica_events
                 WHERE host_id = 'h1' AND agent_id = 'ag_1' AND event_type = 'user_prompt' AND seq < 10
                 ORDER BY seq DESC LIMIT 1
             ), 0),
             COALESCE((
                 SELECT seq FROM client_replica_events
                 WHERE host_id = 'h1' AND agent_id = 'ag_1' AND event_type = 'agent_message' AND seq < 10
                   AND COALESCE(json_extract(payload_json, '$.delivery_status'), '') != 'queued'
                   AND json_extract(payload_json, '$.blocking_turn_id') IS NULL
                 ORDER BY seq DESC LIMIT 1
             ), 0)
         )",
    );
    let joined_replica = coalesce_replica.join(" | ");
    assert!(
        joined_replica.contains("idx_replica_host_agent_type_seq"),
        "expected idx_replica_host_agent_type_seq, got: {joined_replica}"
    );
    assert!(
        !joined_replica.contains("SCAN client_replica_events"),
        "unexpected full scan in coalesce replica boundary: {joined_replica}"
    );

    // 3. provider_subagent_events MAX(seq) + MAX(updated_seq) scalar subqueries
    let psub_plan = explain(
        "SELECT
             COALESCE((SELECT MAX(seq) FROM provider_subagent_events), 0),
             COALESCE((SELECT MAX(updated_seq) FROM provider_subagent_events), 0)",
    );
    let joined_psub = psub_plan.join(" | ");
    assert!(
        joined_psub.contains("idx_psub_events_updated_seq"),
        "expected idx_psub_events_updated_seq, got: {joined_psub}"
    );
    assert!(
        !joined_psub.contains("SCAN provider_subagent_events"),
        "unexpected full table scan in provider_subagent_events MAX: {joined_psub}"
    );

    // 4. Shim source dedup query uses idx_timeline_agent_shim_source with no temp B-tree
    let shim_dedup = explain(
        "SELECT seq, epoch, turn_id, timestamp
         FROM timeline_events
         WHERE agent_id = 'ag_1'
           AND source_shim_gen = 'g1'
           AND source_shim_seq = 42
           AND event_type = 'notice'
           AND payload_json = '{}'
         ORDER BY seq DESC
         LIMIT 1",
    );
    let joined_shim = shim_dedup.join(" | ");
    assert!(
        joined_shim.contains("idx_timeline_agent_shim_source"),
        "expected idx_timeline_agent_shim_source, got: {joined_shim}"
    );
    assert!(
        !joined_shim.contains("USE TEMP B-TREE"),
        "unexpected temp B-tree in shim dedup: {joined_shim}"
    );

    // 5. delete_client_host -> client_projects uses idx_client_projects_host_id
    let proj_plan = explain("DELETE FROM client_projects WHERE host_id = 'h1'");
    let joined_proj = proj_plan.join(" | ");
    assert!(
        joined_proj.contains("idx_client_projects_host_id"),
        "expected idx_client_projects_host_id, got: {joined_proj}"
    );

    // 6. audit_chain timestamp lookup uses idx_audit_timestamp
    let audit_plan = explain(
        "SELECT * FROM security_audit_chain WHERE category = 'permission' AND timestamp_ms >= 100",
    );
    let joined_audit = audit_plan.join(" | ");
    assert!(
        joined_audit.contains("idx_audit_timestamp"),
        "expected idx_audit_timestamp, got: {joined_audit}"
    );

    // 7. list_open_running_tool_calls uses idx_timeline_agent_type_seq
    let tools_plan = explain(
        "SELECT seq, payload_json FROM timeline_events WHERE agent_id = 'ag_1' AND event_type = 'tool_call' ORDER BY seq ASC",
    );
    let joined_tools = tools_plan.join(" | ");
    assert!(
        joined_tools.contains("idx_timeline_agent_type_seq"),
        "expected idx_timeline_agent_type_seq for tool calls, got: {joined_tools}"
    );

    // 8. Startup legacy op_seq <= 0 check uses partial index idx_shim_control_ops_legacy_op_seq
    let op_seq_plan =
        explain("SELECT EXISTS(SELECT 1 FROM shim_control_operations WHERE op_seq <= 0)");
    let joined_op_seq = op_seq_plan.join(" | ");

    // 9. Outline prompt queries use MERGE (UNION ALL) over event_type+seq indexes without temp B-tree
    let replica_host_outline_plan = explain(
        "SELECT seq, payload_json FROM client_replica_events
         WHERE host_id = 'h1' AND agent_id = 'ag_1' AND event_type = 'user_prompt'
         UNION ALL
         SELECT seq, payload_json FROM client_replica_events
         WHERE host_id = 'h1' AND agent_id = 'ag_1' AND event_type = 'agent_message'
         ORDER BY seq ASC",
    );
    let joined_replica_outline = replica_host_outline_plan.join(" | ");
    assert!(
        joined_replica_outline.contains("idx_replica_host_agent_type_seq"),
        "expected idx_replica_host_agent_type_seq, got: {joined_replica_outline}"
    );
    assert!(
        !joined_replica_outline.contains("USE TEMP B-TREE"),
        "unexpected temp B-tree in replica host outline query: {joined_replica_outline}"
    );

    let daemon_outline_plan = explain(
        "SELECT seq, payload_json FROM timeline_events
         WHERE agent_id = 'ag_1' AND event_type = 'user_prompt'
         UNION ALL
         SELECT seq, payload_json FROM timeline_events
         WHERE agent_id = 'ag_1' AND event_type = 'agent_message'
         ORDER BY seq ASC",
    );
    let joined_daemon_outline = daemon_outline_plan.join(" | ");
    assert!(
        joined_daemon_outline.contains("idx_timeline_agent_type_seq"),
        "expected idx_timeline_agent_type_seq, got: {joined_daemon_outline}"
    );
    assert!(
        !joined_daemon_outline.contains("USE TEMP B-TREE"),
        "unexpected temp B-tree in daemon outline query: {joined_daemon_outline}"
    );
    assert!(
        joined_op_seq.contains("idx_shim_control_ops_legacy_op_seq"),
        "expected idx_shim_control_ops_legacy_op_seq, got: {joined_op_seq}"
    );
}

#[test]
fn multi_host_replica_events_and_cursors_isolate_colliding_agent_ids_and_migrate_preserving_rowids()
{
    let store = OrbitStore::open_in_memory().expect("open");
    let now = Utc::now();
    let mk_agent = |title: &str| AgentSummary {
        agent_id: "ag_shared".into(),
        workspace_id: "ws_1".into(),
        cwd: "/tmp/shared".into(),
        title: title.into(),
        provider: ProviderKind::Codex,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 2,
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
    };

    store
        .upsert_single_replica_agent("host_a", &mk_agent("Host A Agent"))
        .expect("agent a");
    store
        .upsert_single_replica_agent("host_b", &mk_agent("Host B Agent"))
        .expect("agent b");

    let ev_a1 = orbit_protocol::TimelineEvent {
        seq: 1,
        epoch: 0,
        agent_id: "ag_shared".into(),
        turn_id: Some("ta_1".into()),
        timestamp: now,
        payload: TimelinePayload::UserPrompt {
            message_id: "ma_1".into(),
            text: "alpha_unique_token_991".into(),
            badges: Vec::new(),
        },
    };
    let ev_a2 = orbit_protocol::TimelineEvent {
        seq: 2,
        epoch: 0,
        agent_id: "ag_shared".into(),
        turn_id: Some("ta_1".into()),
        timestamp: now,
        payload: TimelinePayload::AssistantMessage {
            item_id: "item_1".into(),
            text: "alpha reply".into(),
            streaming: false,
        },
    };
    let ev_b1 = orbit_protocol::TimelineEvent {
        seq: 1,
        epoch: 0,
        agent_id: "ag_shared".into(),
        turn_id: Some("tb_1".into()),
        timestamp: now,
        payload: TimelinePayload::UserPrompt {
            message_id: "mb_1".into(),
            text: "beta_unique_token_992".into(),
            badges: Vec::new(),
        },
    };
    let ev_b2 = orbit_protocol::TimelineEvent {
        seq: 2,
        epoch: 0,
        agent_id: "ag_shared".into(),
        turn_id: Some("tb_1".into()),
        timestamp: now,
        payload: TimelinePayload::AssistantMessage {
            item_id: "item_1".into(),
            text: "beta reply".into(),
            streaming: false,
        },
    };

    store
        .upsert_replica_timeline_events_batch_for_host("host_a", &[ev_a1.clone(), ev_a2.clone()])
        .expect("batch a");
    store
        .upsert_replica_timeline_events_batch_for_host("host_b", &[ev_b1.clone(), ev_b2.clone()])
        .expect("batch b");

    // Both hosts keep independent events at identical (agent_id, seq)
    let fetched_a = store
        .fetch_replica_timeline_for_host("host_a", "ag_shared", 10)
        .expect("fetch a");
    let fetched_b = store
        .fetch_replica_timeline_for_host("host_b", "ag_shared", 10)
        .expect("fetch b");
    assert_eq!(fetched_a.len(), 2);
    assert_eq!(fetched_b.len(), 2);
    assert!(matches!(
        &fetched_a[0].payload,
        TimelinePayload::UserPrompt { text, .. } if text == "alpha_unique_token_991"
    ));
    assert!(matches!(
        &fetched_b[0].payload,
        TimelinePayload::UserPrompt { text, .. } if text == "beta_unique_token_992"
    ));

    // Cursors are strictly isolated per (host_id, agent_id)
    assert!(
        store
            .advance_replica_contiguous_seq_for_host("host_a", "ag_shared", 2, true)
            .expect("adv a")
    );
    store
        .set_replica_contiguous_seq_for_host("host_b", "ag_shared", 1)
        .expect("set b");
    store
        .set_replica_has_older_for_host("host_b", "ag_shared", true)
        .expect("older b");
    assert_eq!(
        store
            .get_replica_contiguous_seq_for_host("host_a", "ag_shared")
            .expect("get a"),
        2
    );
    assert_eq!(
        store
            .get_replica_contiguous_seq_for_host("host_b", "ag_shared")
            .expect("get b"),
        1
    );
    assert!(
        !store
            .get_replica_has_older_for_host("host_a", "ag_shared")
            .expect("older a")
    );
    assert!(
        store
            .get_replica_has_older_for_host("host_b", "ag_shared")
            .expect("older b")
    );

    // replace_replica_timeline_for_host reconciles contiguous_seq to max_seq of replaced events
    // and never touches host_b!
    store
        .replace_replica_timeline_for_host("host_a", "ag_shared", std::slice::from_ref(&ev_a1))
        .expect("replace a");
    assert_eq!(
        store
            .get_replica_contiguous_seq_for_host("host_a", "ag_shared")
            .expect("reconciled a"),
        1
    );
    assert_eq!(
        store
            .fetch_replica_timeline_for_host("host_b", "ag_shared", 10)
            .expect("b intact")
            .len(),
        2
    );

    // Deleting host_a's replica agent leaves host_b's colliding agent, events, cursor, and FTS intact!
    store
        .delete_replica_agent("host_a", "ag_shared")
        .expect("delete a");
    assert!(
        store
            .fetch_replica_timeline_for_host("host_a", "ag_shared", 10)
            .expect("a empty")
            .is_empty()
    );
    assert_eq!(
        store
            .fetch_replica_timeline_for_host("host_b", "ag_shared", 10)
            .expect("b still intact")
            .len(),
        2
    );
    assert_eq!(
        store
            .get_replica_contiguous_seq_for_host("host_b", "ag_shared")
            .expect("b cursor still intact"),
        1
    );
    let b_hits = store
        .search_replica_messages_for_host("beta_unique_token_992", Some("host_b"), 5)
        .expect("b fts intact");
    assert_eq!(b_hits.len(), 1);

    // Part B: Pre-Wave-2 legacy DB upgrade preserves exact rowid alignment with client_timeline_fts
    let dir = std::env::temp_dir().join(format!("orbit_replica_mig_{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let db_path = dir.join("legacy_replica.sqlite");
    let ts_iso = "2026-06-01T12:00:00+00:00";
    {
        let raw = Connection::open(&db_path).expect("raw open");
        raw.execute_batch(
            "
            CREATE TABLE client_replica_agents (
                host_id TEXT NOT NULL,
                agent_id TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (host_id, agent_id)
            );
            CREATE TABLE client_replica_events (
                agent_id TEXT NOT NULL,
                seq INTEGER NOT NULL,
                epoch INTEGER NOT NULL,
                turn_id TEXT,
                timestamp TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                event_type TEXT,
                coalesce_key TEXT,
                PRIMARY KEY (agent_id, seq)
            );
            CREATE TABLE client_replica_cursors (
                agent_id TEXT PRIMARY KEY,
                contiguous_seq INTEGER NOT NULL DEFAULT 0,
                has_older INTEGER NOT NULL DEFAULT 0
            );
            CREATE VIRTUAL TABLE client_timeline_fts USING fts5(
                host_id UNINDEXED,
                agent_id UNINDEXED,
                seq UNINDEXED,
                role UNINDEXED,
                body,
                cjk_tokens,
                tokenize='unicode61 remove_diacritics 2'
            );
            PRAGMA user_version = 6;
            ",
        )
        .expect("seed legacy");
        raw.execute(
            "INSERT INTO client_replica_agents (host_id, agent_id, payload_json) VALUES ('host_legacy', 'ag_mig', '{}')",
            [],
        )
        .expect("ins agent");
        let payload_json = serde_json::to_string(&TimelinePayload::UserPrompt {
            message_id: "m_mig".into(),
            text: "legacy_rowid_aligned_needle".into(),
            badges: Vec::new(),
        })
        .expect("json");
        // Insert with explicit non-sequential rowid=42 to verify exact rowid preservation!
        raw.execute(
            "INSERT INTO client_replica_events (rowid, agent_id, seq, epoch, turn_id, timestamp, payload_json, event_type)
             VALUES (42, 'ag_mig', 7, 1, 'turn_mig', ?1, ?2, 'user_prompt')",
            params![ts_iso, payload_json],
        )
        .expect("ins ev");
        raw.execute(
            "INSERT INTO client_timeline_fts (rowid, host_id, agent_id, seq, role, body, cjk_tokens)
             VALUES (42, 'host_legacy', 'ag_mig', 7, 'user', 'legacy_rowid_aligned_needle', '')",
            [],
        )
        .expect("ins fts");
        raw.execute(
            "INSERT INTO client_replica_cursors (agent_id, contiguous_seq, has_older) VALUES ('ag_mig', 7, 1)",
            [],
        )
        .expect("ins cur");
    }

    let upgraded = OrbitStore::open(&db_path).expect("upgrade open");
    {
        let conn = upgraded.write_conn().expect("lock");
        let uv: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .expect("uv");
        assert_eq!(uv, 6, "user_version must stay 6 across table rebuild");
        let (rowid, host_id): (i64, String) = conn
            .query_row(
                "SELECT rowid, host_id FROM client_replica_events WHERE agent_id = 'ag_mig' AND seq = 7",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .expect("migrated row");
        assert_eq!(
            rowid, 42,
            "migration MUST preserve exact rowid for FTS join"
        );
        assert_eq!(host_id, "host_legacy");
    }
    assert_eq!(
        upgraded
            .get_replica_contiguous_seq_for_host("host_legacy", "ag_mig")
            .expect("cur seq"),
        7
    );
    assert!(
        upgraded
            .get_replica_has_older_for_host("host_legacy", "ag_mig")
            .expect("cur older")
    );
    let hits = upgraded
        .search_replica_messages_for_host("legacy_rowid_aligned_needle", Some("host_legacy"), 5)
        .expect("fts search");
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].turn_id.as_deref(), Some("turn_mig"));
    assert_eq!(hits[0].timestamp_rfc3339.as_deref(), Some(ts_iso));

    drop(upgraded);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn list_replica_agents_propagates_authoritative_fast_mode_false_and_error_propagation_never_swallows()
 {
    let store = OrbitStore::open_in_memory().expect("open");
    let now = Utc::now();

    // Part A: Authoritative `fast_mode = 0` column overrides stale `"fast_mode": true` in payload_json.
    let ag = AgentSummary {
        agent_id: "ag_fm".into(),
        workspace_id: "ws_fm".into(),
        cwd: "/tmp/fm".into(),
        title: "Fast Mode".into(),
        provider: ProviderKind::Codex,
        model: None,
        effort: None,
        fast_mode: true,
        mode: SessionMode::Default,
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
    };
    store
        .upsert_single_replica_agent("host_fm", &ag)
        .expect("upsert fast true");
    store
        .execute_raw_sql_batch(
            "UPDATE client_replica_agents SET fast_mode = 0 WHERE host_id = 'host_fm' AND agent_id = 'ag_fm'",
        )
        .expect("flip column to false");
    let listed = store.list_replica_agents("host_fm").expect("list");
    assert_eq!(listed.len(), 1);
    assert!(
        !listed[0].fast_mode,
        "list_replica_agents MUST propagate fast_mode=false from authoritative column"
    );

    // Part B: Coalescing DELETE failure on daemon timeline_events propagates Err and rolls back FTS.
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_fm".into(),
            title: "FM".into(),
            cwd: "/tmp/fm".into(),
            git_branch: None,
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
        .expect("ws");
    store.upsert_agent(&ag, None).expect("agent");
    store
        .append_timeline_event(
            "ag_fm",
            0,
            Some("t1"),
            TimelinePayload::AssistantMessage {
                item_id: "msg_err_1".into(),
                text: "initial_daemon_token_42".into(),
                streaming: true,
            },
        )
        .expect("initial daemon chunk");
    store
        .execute_raw_sql_batch(
            "CREATE TRIGGER fail_daemon_del BEFORE DELETE ON timeline_events
             BEGIN SELECT RAISE(ABORT, 'inject_daemon_delete_failure'); END;",
        )
        .expect("install daemon trigger");
    let daemon_err = store
        .append_timeline_event(
            "ag_fm",
            0,
            Some("t1"),
            TimelinePayload::AssistantMessage {
                item_id: "msg_err_1".into(),
                text: "initial_daemon_token_42 extended".into(),
                streaming: false,
            },
        )
        .expect_err("coalescing DELETE failure MUST propagate error");
    assert!(
        daemon_err
            .to_string()
            .contains("inject_daemon_delete_failure"),
        "unexpected error: {daemon_err}"
    );
    // Original row remains intact and no duplicate row was inserted!
    let (daemon_rows, _) = store.fetch_timeline_since("ag_fm", 0, 10).expect("fetch");
    assert_eq!(daemon_rows.len(), 1);

    // Part C: Coalescing DELETE failure on client_replica_events propagates Err and rolls back FTS.
    let rep_ev1 = orbit_protocol::TimelineEvent {
        seq: 1,
        epoch: 0,
        agent_id: "ag_fm".into(),
        turn_id: Some("t1".into()),
        timestamp: now,
        payload: TimelinePayload::AssistantMessage {
            item_id: "rep_err_1".into(),
            text: "initial_replica_token_88".into(),
            streaming: false,
        },
    };
    let rep_ev2 = orbit_protocol::TimelineEvent {
        seq: 2,
        epoch: 0,
        agent_id: "ag_fm".into(),
        turn_id: Some("t1".into()),
        timestamp: now,
        payload: TimelinePayload::AssistantMessage {
            item_id: "rep_err_1".into(),
            text: "initial_replica_token_88 extended".into(),
            streaming: false,
        },
    };
    store
        .upsert_replica_timeline_event_for_host("host_fm", &rep_ev1)
        .expect("rep ev1");
    store
        .execute_raw_sql_batch(
            "CREATE TRIGGER fail_replica_del BEFORE DELETE ON client_replica_events
             BEGIN SELECT RAISE(ABORT, 'inject_replica_delete_failure'); END;",
        )
        .expect("install replica trigger");
    let rep_err = store
        .upsert_replica_timeline_event_for_host("host_fm", &rep_ev2)
        .expect_err("replica coalescing DELETE failure MUST propagate error");
    assert!(
        rep_err
            .to_string()
            .contains("inject_replica_delete_failure"),
        "unexpected replica error: {rep_err}"
    );
    // Original replica row AND FTS entry remain intact after rollback!
    let rep_rows = store
        .fetch_replica_timeline_for_host("host_fm", "ag_fm", 10)
        .expect("rep rows");
    assert_eq!(rep_rows.len(), 1);
    let fts_hits = store
        .search_replica_messages_for_host("initial_replica_token_88", Some("host_fm"), 5)
        .expect("fts hits");
    assert_eq!(fts_hits.len(), 1);
}

#[test]
fn legacy_v09_schema_cold_upgrade_and_idempotent_reopen_succeed() {
    // Regression guard (PR #125 migration ordering):
    // Seed a bare minimal v0.9-era SQLite database missing newer columns (such as
    // `timeline_events.op_seq`, `agents.session_tier`, `workspaces.project_root`,
    // `client_hosts.mesh_participate`), then open `OrbitStore` TWICE to verify
    // column migrations execute strictly before partial indexes/backfills and
    // repeated opens remain idempotent without losing pre-existing rows.
    let db_path = std::env::temp_dir().join(format!(
        "orbit_store_legacy_v09_{}.db",
        uuid::Uuid::new_v4()
    ));
    {
        let conn = rusqlite::Connection::open(&db_path).expect("open raw sqlite");
        conn.execute_batch(
            "CREATE TABLE workspaces (
                workspace_id TEXT PRIMARY KEY,
                title        TEXT NOT NULL,
                cwd          TEXT NOT NULL,
                git_branch   TEXT,
                is_worktree  INTEGER NOT NULL DEFAULT 0,
                updated_at   TEXT NOT NULL
            );
            CREATE TABLE agents (
                agent_id        TEXT PRIMARY KEY,
                workspace_id    TEXT NOT NULL REFERENCES workspaces(workspace_id) ON DELETE CASCADE,
                cwd             TEXT NOT NULL,
                title           TEXT NOT NULL,
                provider_json   TEXT NOT NULL,
                model           TEXT,
                mode_json       TEXT NOT NULL,
                status_json     TEXT NOT NULL,
                parent_agent_id TEXT,
                persistence_ref TEXT,
                latest_seq      INTEGER NOT NULL DEFAULT 0,
                created_at      TEXT NOT NULL,
                updated_at      TEXT NOT NULL
            );
            CREATE TABLE timeline_events (
                seq          INTEGER PRIMARY KEY AUTOINCREMENT,
                epoch        INTEGER NOT NULL,
                agent_id     TEXT NOT NULL REFERENCES agents(agent_id) ON DELETE CASCADE,
                turn_id      TEXT,
                timestamp    TEXT NOT NULL,
                payload_json TEXT NOT NULL
            );
            INSERT INTO workspaces (workspace_id, title, cwd, git_branch, is_worktree, updated_at)
                VALUES ('ws_legacy', 'Legacy WS', '/tmp/legacy', 'main', 0, '2026-01-01T00:00:00Z');
            INSERT INTO agents (agent_id, workspace_id, cwd, title, provider_json, model, mode_json, status_json, parent_agent_id, persistence_ref, latest_seq, created_at, updated_at)
                VALUES ('ag_legacy', 'ws_legacy', '/tmp/legacy', 'Legacy Agent', '\"codex\"', NULL, '\"default\"', '{\"state\":\"idle\"}', NULL, NULL, 1, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z');
            INSERT INTO timeline_events (seq, epoch, agent_id, turn_id, timestamp, payload_json)
                VALUES (1, 0, 'ag_legacy', 't1', '2026-01-01T00:00:00Z', '{\"type\":\"user_prompt\",\"message_id\":\"m_leg\",\"text\":\"hello legacy\"}');",
        )
        .expect("seed minimal legacy schema");
    }

    // First upgrade pass from legacy schema
    {
        let store = OrbitStore::open(&db_path).expect("upgrade legacy v0.9 db");
        let agents = store.list_agents(None).expect("list agents after upgrade");
        assert!(
            agents.iter().any(|a| a.agent_id == "ag_legacy"),
            "legacy agent row must survive upgrade"
        );
        let (events, _) = store
            .fetch_timeline_since("ag_legacy", 0, 10)
            .expect("fetch legacy timeline");
        assert_eq!(events.len(), 1);
    }

    // Second open must be 100% idempotent
    let store_reopen = OrbitStore::open(&db_path).expect("idempotent second open");
    assert_eq!(
        store_reopen.list_agents(None).expect("reopen list").len(),
        1
    );
    drop(store_reopen);
    let _ = std::fs::remove_file(&db_path);
    let _ = std::fs::remove_file(db_path.with_extension("db-wal"));
    let _ = std::fs::remove_file(db_path.with_extension("db-shm"));
}

#[test]
fn outline_prompts_suppress_peer_messages_on_primary_conversation_but_preserve_subagent_dispatches()
{
    let store = OrbitStore::open_in_memory().expect("in-memory store");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_outline_peer".into(),
            title: "Foundry".into(),
            cwd: "/tmp/foundry".into(),
            git_branch: None,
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
            is_curated: true,
        })
        .expect("ws");

    let mk_agent = |id: &str, parent: Option<&str>, labels: HashMap<String, String>| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_outline_peer".into(),
        cwd: "/tmp/foundry".into(),
        title: id.into(),
        provider: ProviderKind::Codex,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        status: AgentStatus::Idle,
        parent_agent_id: parent.map(ToOwned::to_owned),
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels,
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
    };

    let main_ag = mk_agent("ag_main_conv", None, HashMap::new());
    let child_ag = mk_agent("ag_child_peer", Some("ag_main_conv"), HashMap::new());
    store.upsert_agent(&main_ag, None).expect("main");
    store.upsert_agent(&child_ag, None).expect("child");
    store
        .upsert_single_replica_agent("h_devbox", &main_ag)
        .expect("replica main");
    store
        .upsert_single_replica_agent("h_devbox", &child_ag)
        .expect("replica child");

    let human_ev = store
        .append_timeline_event(
            "ag_main_conv",
            0,
            Some("t1"),
            TimelinePayload::UserPrompt {
                message_id: "u1".into(),
                text: "Coordinate Foundry V3".into(),
                badges: Vec::new(),
            },
        )
        .expect("human");
    let peer_ev = store
        .append_timeline_event(
            "ag_main_conv",
            0,
            Some("t2"),
            TimelinePayload::AgentMessage {
                message_id: "pm1".into(),
                kind: orbit_protocol::AgentMessageKind::DirectMessage,
                source_agent_id: Some("ag_child_peer".into()),
                source_host_id: None,
                source_title: Some("@p2-backend".into()),
                event: Some("peer_message".into()),
                text: "PlatformBridge.V3Repo aligned".into(),
                permission_context: None,
                delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Settled),
                delivery_turn_id: None,
                blocking_turn_id: None,
                queued_at_ms: None,
                dispatched_at_ms: None,
                settled_at_ms: None,
            },
        )
        .expect("peer");
    let child_init_ev = store
        .append_timeline_event(
            "ag_child_peer",
            0,
            Some("ct1"),
            TimelinePayload::AgentMessage {
                message_id: "init1".into(),
                kind: orbit_protocol::AgentMessageKind::DirectMessage,
                source_agent_id: Some("ag_main_conv".into()),
                source_host_id: None,
                source_title: Some("@lead".into()),
                event: Some("initial_prompt".into()),
                text: "Implement V3Repository".into(),
                permission_context: None,
                delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Settled),
                delivery_turn_id: None,
                blocking_turn_id: None,
                queued_at_ms: None,
                dispatched_at_ms: None,
                settled_at_ms: None,
            },
        )
        .expect("child init");
    let child_peer_ev = store
        .append_timeline_event(
            "ag_child_peer",
            0,
            Some("ct2"),
            TimelinePayload::AgentMessage {
                message_id: "cpm1".into(),
                kind: orbit_protocol::AgentMessageKind::DirectMessage,
                source_agent_id: Some("ag_worker".into()),
                source_host_id: None,
                source_title: Some("@p2-worker".into()),
                event: Some("peer_message".into()),
                text: "Please check go.mod".into(),
                permission_context: None,
                delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Settled),
                delivery_turn_id: None,
                blocking_turn_id: None,
                queued_at_ms: None,
                dispatched_at_ms: None,
                settled_at_ms: None,
            },
        )
        .expect("child peer");

    store
        .upsert_replica_timeline_events_batch_for_host(
            "h_devbox",
            &[human_ev.clone(), peer_ev.clone()],
        )
        .expect("rep main evs");
    store
        .upsert_replica_timeline_events_batch_for_host(
            "h_devbox",
            &[child_init_ev.clone(), child_peer_ev.clone()],
        )
        .expect("rep child evs");

    let main_outline = store
        .fetch_timeline_outline_prompts("ag_main_conv")
        .expect("main outline");
    assert_eq!(main_outline.len(), 1);
    assert_eq!(main_outline[0].seq, human_ev.seq);

    let main_rep_outline = store
        .fetch_replica_outline_prompts_for_host("h_devbox", "ag_main_conv")
        .expect("main rep outline");
    assert_eq!(main_rep_outline.len(), 1);
    assert_eq!(main_rep_outline[0].seq, human_ev.seq);

    let child_outline = store
        .fetch_timeline_outline_prompts("ag_child_peer")
        .expect("child outline");
    assert_eq!(child_outline.len(), 2);
    assert_eq!(child_outline[0].seq, child_init_ev.seq);
    assert_eq!(child_outline[1].seq, child_peer_ev.seq);

    let child_rep_outline = store
        .fetch_replica_outline_prompts_for_host("h_devbox", "ag_child_peer")
        .expect("child rep outline");
    assert_eq!(child_rep_outline.len(), 2);
}

#[test]
fn turn_lifecycle_provider_turn_id_persists_across_active_states_and_clears_on_end() {
    let store = OrbitStore::open_in_memory().expect("store");
    seed_ssot_workspace(&store, "ws_prov_tid");
    store
        .upsert_agent(
            &make_ssot_test_agent("ag_prov_tid", "ws_prov_tid", AgentStatus::Idle),
            None,
        )
        .expect("agent");

    // 1. Running creates active turn_lifecycle row; provider_turn_id persists across AwaitingPermission -> Running.
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_prov_tid",
            1,
            Some("turn_live"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Running {
                    turn_id: "turn_live".into(),
                },
            },
            10,
            "sgen_prov_1",
        )
        .expect("running");
    assert_eq!(
        store
            .get_turn_provider_turn_id("ag_prov_tid", "turn_live")
            .expect("get empty"),
        None
    );
    assert!(
        store
            .set_turn_provider_turn_id("ag_prov_tid", "turn_live", "nat_codex_1")
            .expect("set provider_turn_id")
    );
    assert_eq!(
        store
            .get_turn_provider_turn_id("ag_prov_tid", "turn_live")
            .expect("get bound")
            .as_deref(),
        Some("nat_codex_1")
    );

    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_prov_tid",
            1,
            Some("turn_live"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::AwaitingPermission {
                    turn_id: "turn_live".into(),
                    request_id: "req_1".into(),
                },
            },
            11,
            "sgen_prov_1",
        )
        .expect("awaiting perm");
    assert_eq!(
        store
            .get_turn_provider_turn_id("ag_prov_tid", "turn_live")
            .expect("persisted across awaiting_permission")
            .as_deref(),
        Some("nat_codex_1")
    );

    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_prov_tid",
            1,
            Some("turn_live"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Running {
                    turn_id: "turn_live".into(),
                },
            },
            12,
            "sgen_prov_1",
        )
        .expect("running again");
    assert_eq!(
        store
            .get_turn_provider_turn_id("ag_prov_tid", "turn_live")
            .expect("persisted across resume running")
            .as_deref(),
        Some("nat_codex_1")
    );

    // 2. Once turn ends (Idle), lookup returns None and late set cannot resurrect ended row.
    store
        .append_timeline_event_deduped_with_shim_source(
            "ag_prov_tid",
            1,
            Some("turn_live"),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            13,
            "sgen_prov_1",
        )
        .expect("idle");
    assert_eq!(
        store
            .get_turn_provider_turn_id("ag_prov_tid", "turn_live")
            .expect("ended returns none"),
        None
    );
    assert!(
        !store
            .set_turn_provider_turn_id("ag_prov_tid", "turn_live", "nat_late")
            .expect("late set ignored on ended row")
    );

    // 3. Legacy DB fallback: active agents.status_json without a turn_lifecycle row can still bind provider_turn_id.
    store
        .upsert_agent(
            &make_ssot_test_agent(
                "ag_prov_legacy",
                "ws_prov_tid",
                AgentStatus::Running {
                    turn_id: "turn_legacy".into(),
                },
            ),
            None,
        )
        .expect("legacy agent");
    store
        .write_conn()
        .expect("conn")
        .execute(
            "DELETE FROM turn_lifecycle WHERE agent_id = 'ag_prov_legacy'",
            [],
        )
        .expect("delete lifecycle row");
    assert!(
        store
            .set_turn_provider_turn_id("ag_prov_legacy", "turn_legacy", "nat_legacy")
            .expect("backfill legacy row")
    );
    assert_eq!(
        store
            .get_turn_provider_turn_id("ag_prov_legacy", "turn_legacy")
            .expect("get legacy")
            .as_deref(),
        Some("nat_legacy")
    );
    assert!(
        store
            .clear_turn_provider_turn_id("ag_prov_legacy", "turn_legacy")
            .expect("clear")
    );
    assert_eq!(
        store
            .get_turn_provider_turn_id("ag_prov_legacy", "turn_legacy")
            .expect("get cleared"),
        None
    );
}

#[test]
fn reassign_deleted_account_slot_updates_matching_agents_and_preserves_updated_at() {
    let store = OrbitStore::open_in_memory().expect("open store");
    seed_ssot_workspace(&store, "ws_slot_del");

    let mut ag_match = make_ssot_test_agent("ag_slot_2", "ws_slot_del", AgentStatus::Idle);
    ag_match.provider = ProviderKind::Antigravity;
    ag_match.labels.insert(
        orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
        "slot_2".to_string(),
    );
    ag_match.labels.insert(
        orbit_protocol::LABEL_ACCOUNT_GENERATION.to_string(),
        "3".to_string(),
    );
    let original_updated_at = ag_match.updated_at;
    store
        .upsert_agent(&ag_match, Some("agy_session_abc"))
        .expect("upsert matching agent");

    let mut ag_other_slot = make_ssot_test_agent("ag_slot_1", "ws_slot_del", AgentStatus::Idle);
    ag_other_slot.provider = ProviderKind::Antigravity;
    ag_other_slot.labels.insert(
        orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
        "slot_1".to_string(),
    );
    store
        .upsert_agent(&ag_other_slot, Some("agy_session_keep"))
        .expect("upsert other slot agent");

    let mut ag_other_provider =
        make_ssot_test_agent("ag_codex_slot_2", "ws_slot_del", AgentStatus::Idle);
    ag_other_provider.provider = ProviderKind::Codex;
    ag_other_provider.labels.insert(
        orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
        "slot_2".to_string(),
    );
    store
        .upsert_agent(&ag_other_provider, Some("codex_thread_keep"))
        .expect("upsert other provider agent");

    let updated = store
        .reassign_deleted_account_slot(ProviderKind::Antigravity, "slot_2", Some("default"), true)
        .expect("reassign deleted slot");
    assert_eq!(updated.len(), 1);
    assert_eq!(updated[0].agent_id, "ag_slot_2");
    assert_eq!(updated[0].account_slot_id(), Some("default"));
    assert_eq!(updated[0].account_generation(), 4);
    assert_eq!(updated[0].updated_at, original_updated_at);
    assert_eq!(
        store
            .get_persistence_ref("ag_slot_2")
            .expect("get cleared pref"),
        None
    );

    // Other slots and other providers must stay untouched.
    let kept_slot = store
        .get_agent("ag_slot_1")
        .expect("get slot_1")
        .expect("slot_1 exists");
    assert_eq!(kept_slot.account_slot_id(), Some("slot_1"));
    assert_eq!(
        store
            .get_persistence_ref("ag_slot_1")
            .expect("get kept pref")
            .as_deref(),
        Some("agy_session_keep")
    );
    let kept_codex = store
        .get_agent("ag_codex_slot_2")
        .expect("get codex")
        .expect("codex exists");
    assert_eq!(kept_codex.account_slot_id(), Some("slot_2"));
}

#[test]
fn single_tx_timeline_append_with_shim_cursor_and_idle_maintenance() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_fuse".into(),
            title: "Fuse WS".into(),
            cwd: "/tmp/ws_fuse".into(),
            git_branch: None,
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
                agent_id: "ag_fuse".into(),
                workspace_id: "ws_fuse".into(),
                cwd: "/tmp/ws_fuse".into(),
                title: "Fuse Agent".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                mode: SessionMode::AcceptEdits,
                status: AgentStatus::Running {
                    turn_id: "turn_1".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                queued_prompts: vec![],
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
            },
            None,
        )
        .expect("upsert agent");
    store
        .reset_agent_shim_generation("ag_fuse", "sgen_fuse_1")
        .expect("reset shim gen");

    let (ev1, mutated1, cursor_adv1) = store
        .append_timeline_event_deduped_with_shim_source_and_cursor(
            "ag_fuse",
            1,
            Some("turn_1"),
            TimelinePayload::AssistantMessage {
                item_id: "msg_1".into(),
                text: "Hello ".into(),
                streaming: true,
            },
            7,
            "sgen_fuse_1",
            Some(7),
        )
        .expect("fused append 1");
    assert!(mutated1);
    assert!(cursor_adv1);
    assert_eq!(
        store.get_agent_latest_seq("ag_fuse").expect("latest_seq"),
        Some(ev1.seq)
    );
    assert_eq!(
        store.get_agent_shim_cursor("ag_fuse").expect("shim_cursor"),
        7
    );

    // Mismatched shim generation must never advance shim_cursor while still committing the event.
    let (ev2, mutated2, cursor_adv2) = store
        .append_timeline_event_deduped_with_shim_source_and_cursor(
            "ag_fuse",
            1,
            Some("turn_1"),
            TimelinePayload::AssistantMessage {
                item_id: "msg_1".into(),
                text: "Hello world".into(),
                streaming: false,
            },
            9,
            "sgen_stale",
            Some(9),
        )
        .expect("fused append stale gen");
    assert!(mutated2);
    assert!(!cursor_adv2);
    assert!(ev2.seq > ev1.seq);
    assert_eq!(
        store.get_agent_latest_seq("ag_fuse").expect("latest_seq 2"),
        Some(ev2.seq)
    );
    assert_eq!(
        store
            .get_agent_shim_cursor("ag_fuse")
            .expect("shim_cursor unchanged"),
        7
    );

    // Fault-injected `host_kv` abort triggers (R18-04) must roll back only the nested cursor
    // savepoint while durably committing the `timeline_events` row and its `source_shim_seq`.
    store
        .execute_raw_sql_batch(
            "CREATE TRIGGER blk_fuse_cur_u BEFORE UPDATE ON host_kv
             WHEN NEW.key = 'shim_cursor:ag_fuse'
             BEGIN SELECT RAISE(ABORT, 'block fused cursor'); END;
             CREATE TRIGGER blk_fuse_cur_i BEFORE INSERT ON host_kv
             WHEN NEW.key = 'shim_cursor:ag_fuse'
             BEGIN SELECT RAISE(ABORT, 'block fused cursor'); END;",
        )
        .expect("install cursor block triggers");
    let (ev3, mutated3, cursor_adv3) = store
        .append_timeline_event_deduped_with_shim_source_and_cursor(
            "ag_fuse",
            1,
            Some("turn_2"),
            TimelinePayload::AssistantMessage {
                item_id: "msg_2".into(),
                text: "AAA-prefix".into(),
                streaming: true,
            },
            11,
            "sgen_fuse_1",
            Some(11),
        )
        .expect("fused append survives cursor abort trigger");
    assert!(mutated3);
    assert!(!cursor_adv3);
    assert!(ev3.seq > ev2.seq);
    assert_eq!(
        store
            .get_agent_shim_cursor("ag_fuse")
            .expect("shim_cursor still 7"),
        7
    );
    assert!(
        store
            .list_open_streaming_assistant_segments_with_source("ag_fuse", None)
            .iter()
            .any(|s| s.text == "AAA-prefix" && s.source_shim_seq == 11),
        "open streaming segment must commit source_shim_seq=11 despite host_kv abort trigger"
    );
    store
        .execute_raw_sql_batch("DROP TRIGGER blk_fuse_cur_u; DROP TRIGGER blk_fuse_cur_i;")
        .expect("drop cursor block triggers");

    store.run_idle_maintenance(500);
    assert_eq!(
        store
            .search_daemon_messages_scoped("Hello world", Some("ag_fuse"), 5)
            .expect("fts hit")
            .len(),
        1
    );
}

#[test]
fn wave2_store_optimizations_recursive_subagents_fts_running_skip_and_idle_orphan_sweep() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();
    let ws = WorkspaceSummary {
        workspace_id: "ws_w2".into(),
        title: "Wave2".into(),
        cwd: "/tmp/w2".into(),
        git_branch: Some("main".into()),
        is_worktree: false,
        updated_at: now,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
        mission_goal: None,
        project_root: None,
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    };
    store.upsert_workspace(&ws).expect("upsert ws");

    let mk_ag = |id: &str, parent: Option<&str>, tier: &str| -> AgentSummary {
        let mut labels = std::collections::HashMap::new();
        labels.insert(orbit_protocol::LABEL_SESSION_TIER.into(), tier.into());
        AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_w2".into(),
            cwd: "/tmp/w2".into(),
            title: id.into(),
            provider: ProviderKind::Codex,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            status: AgentStatus::Idle,
            parent_agent_id: parent.map(str::to_string),
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels,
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
        }
    };

    // 1. Recursive CTE descendant subagents: includes sub_1 -> sub_2, excludes detached_conv -> sub_under_detached
    store
        .upsert_agent(
            &mk_ag("ag_root", None, orbit_protocol::SESSION_TIER_CONVERSATION),
            None,
        )
        .expect("root");
    store
        .upsert_agent(
            &mk_ag(
                "ag_sub_1",
                Some("ag_root"),
                orbit_protocol::SESSION_TIER_SUBAGENT,
            ),
            None,
        )
        .expect("sub1");
    store
        .upsert_agent(
            &mk_ag(
                "ag_sub_2",
                Some("ag_sub_1"),
                orbit_protocol::SESSION_TIER_SUBAGENT,
            ),
            None,
        )
        .expect("sub2");
    store
        .upsert_agent(
            &mk_ag(
                "ag_detached",
                Some("ag_root"),
                orbit_protocol::SESSION_TIER_CONVERSATION,
            ),
            None,
        )
        .expect("detached");
    store
        .upsert_agent(
            &mk_ag(
                "ag_sub_under_detached",
                Some("ag_detached"),
                orbit_protocol::SESSION_TIER_SUBAGENT,
            ),
            None,
        )
        .expect("sub_under_detached");

    let desc = store
        .list_local_descendant_subagents("ag_root")
        .expect("list descendants");
    let desc_ids: Vec<&str> = desc.iter().map(|a| a.agent_id.as_str()).collect();
    assert_eq!(desc_ids, vec!["ag_sub_1", "ag_sub_2"]);

    // 2. Running tool call skips FTS5 insertion; settling to Completed indexes cleanly once.
    let _running_ev = store
        .append_timeline_event(
            "ag_root",
            1,
            Some("t1"),
            TimelinePayload::ToolCall {
                call_id: "call_fts_opt".into(),
                status: ToolCallStatus::Running,
                detail: ToolCallDetail::Shell {
                    command: "echo unique_wave2_fts_probe".into(),
                    cwd: None,
                    exit_code: None,
                    output_preview: None,
                },
                background_task: None,
            },
        )
        .expect("append running tool");
    assert!(
        store
            .search_daemon_messages_scoped("unique_wave2_fts_probe", Some("ag_root"), 5)
            .expect("search while running")
            .is_empty(),
        "transient Running tool call must not write into FTS5"
    );
    let settled_ev = store
        .append_timeline_event(
            "ag_root",
            1,
            Some("t1"),
            TimelinePayload::ToolCall {
                call_id: "call_fts_opt".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::Shell {
                    command: "echo unique_wave2_fts_probe".into(),
                    cwd: None,
                    exit_code: Some(0),
                    output_preview: Some("done".into()),
                },
                background_task: None,
            },
        )
        .expect("settle tool");
    let hits = store
        .search_daemon_messages_scoped("unique_wave2_fts_probe", Some("ag_root"), 5)
        .expect("search after completion");
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].seq, settled_ev.seq);

    // 2b. Simulate a legacy pre-v0.16.17 Running tool call already present in `timeline_events_fts`
    // and ensure deleting/settling it cleans up FTS5 without SQLITE_CORRUPT_VTAB.
    let legacy_ev = store
        .append_timeline_event(
            "ag_root",
            1,
            Some("t1"),
            TimelinePayload::ToolCall {
                call_id: "call_legacy_running".into(),
                status: ToolCallStatus::Running,
                detail: ToolCallDetail::Shell {
                    command: "echo legacy_preindexed_running_probe".into(),
                    cwd: None,
                    exit_code: None,
                    output_preview: None,
                },
                background_task: None,
            },
        )
        .expect("append legacy running");
    store
        .execute_raw_sql_batch(&format!(
            "INSERT INTO timeline_events_fts (rowid, agent_id, body, cjk_tokens)
             VALUES ({}, 'ag_root', 'echo legacy_preindexed_running_probe', '');",
            legacy_ev.seq
        ))
        .expect("seed legacy fts entry");
    store
        .append_timeline_event(
            "ag_root",
            1,
            Some("t1"),
            TimelinePayload::ToolCall {
                call_id: "call_legacy_running".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::Shell {
                    command: "echo legacy_settled_probe".into(),
                    cwd: None,
                    exit_code: Some(0),
                    output_preview: None,
                },
                background_task: None,
            },
        )
        .expect("settle legacy running");
    assert!(
        store
            .search_daemon_messages_scoped("legacy_preindexed_running_probe", Some("ag_root"), 5)
            .expect("old legacy token removed cleanly")
            .is_empty()
    );
    assert_eq!(
        store
            .search_daemon_messages_scoped("legacy_settled_probe", Some("ag_root"), 5)
            .expect("new settled token indexed")
            .len(),
        1
    );

    // 3. `idx_psub_events_updated` range seek & orphan sweep in `run_idle_maintenance`
    store
        .append_provider_subagent_event(
            "ag_orphan_deleted",
            "ps_1",
            TimelinePayload::Notice {
                level: "info".into(),
                message: "orphan".into(),
            },
        )
        .expect("seed orphan psub event");
    assert_eq!(
        store
            .provider_subagent_event_count("ag_orphan_deleted", "ps_1")
            .expect("count before"),
        1
    );
    store.run_idle_maintenance(500);
    assert_eq!(
        store
            .provider_subagent_event_count("ag_orphan_deleted", "ps_1")
            .expect("count after idle maintenance"),
        0,
        "run_idle_maintenance must prune orphan provider_subagent_events"
    );
}

#[test]
fn idle_maintenance_loose_index_scan_preserves_archived_parents_and_batches_persistence_refs() {
    let store = OrbitStore::open_in_memory().expect("store");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_maint".into(),
            title: "maint".into(),
            cwd: "/tmp/maint".into(),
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
        .expect("ws");

    // 1. Standalone table without agents must NOT be wiped by idle maintenance.
    store
        .append_provider_subagent_event(
            "ag_standalone",
            "ps_0",
            TimelinePayload::Notice {
                level: "info".into(),
                message: "standalone".into(),
            },
        )
        .expect("seed standalone");
    store.run_idle_maintenance(100);
    assert_eq!(
        store
            .provider_subagent_event_count("ag_standalone", "ps_0")
            .expect("standalone count"),
        1,
        "standalone provider_subagent_events must be preserved when agents table is empty"
    );

    // 2. Archived parent is still in `agents` and must NOT be treated as an orphan, while real
    //    orphans are removed. Also verify `list_persisted_agent_ids` batch lookup (> 400 IDs).
    let mut live_ids = Vec::new();
    for i in 0..420usize {
        let aid = format!("ag_batch_{i:03}");
        let ag = AgentSummary {
            agent_id: aid.clone(),
            workspace_id: "ws_maint".into(),
            cwd: "/tmp/maint".into(),
            title: format!("Agent {i}"),
            provider: ProviderKind::Codex,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 1,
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
        };
        let pref = (i % 3 == 0).then(|| format!("sess_{i}"));
        store
            .upsert_agent(&ag, pref.as_deref())
            .expect("upsert agent");
        live_ids.push(aid);
    }
    store.archive_agent_soft("ag_batch_000").expect("archive");
    store
        .append_provider_subagent_event(
            "ag_batch_000",
            "ps_arch",
            TimelinePayload::Notice {
                level: "info".into(),
                message: "archived parent event".into(),
            },
        )
        .expect("archived event");

    // `ag_standalone` is now an orphan because `agents` is non-empty, whereas `ag_batch_000`
    // (archived) must be preserved.
    store.run_idle_maintenance(200);
    assert_eq!(
        store
            .provider_subagent_event_count("ag_standalone", "ps_0")
            .expect("orphan removed"),
        0
    );
    assert_eq!(
        store
            .provider_subagent_event_count("ag_batch_000", "ps_arch")
            .expect("archived parent preserved"),
        1
    );
    // Repeat maintenance on the clean (zero-orphan) path to ensure read->write handoff is safe.
    store.run_idle_maintenance(200);
    assert_eq!(
        store
            .provider_subagent_event_count("ag_batch_000", "ps_arch")
            .expect("still preserved"),
        1
    );

    let persisted = store
        .list_persisted_agent_ids(&live_ids)
        .expect("batch persisted ids");
    assert_eq!(persisted.len(), 140);
    assert!(persisted.contains("ag_batch_000"));
    assert!(!persisted.contains("ag_batch_001"));
    assert!(persisted.contains("ag_batch_417"));

    // 3. `any_agent_foreground_busy` batches status checks and fails closed on corrupt JSON.
    assert!(
        !store
            .any_agent_foreground_busy(&live_ids)
            .expect("idle batch")
    );
    store
        .update_agent_status(
            "ag_batch_419",
            &AgentStatus::AwaitingPermission {
                request_id: "perm_1".into(),
                turn_id: "turn_1".into(),
            },
        )
        .expect("set awaiting permission");
    assert!(
        store
            .any_agent_foreground_busy(&live_ids)
            .expect("awaiting permission is busy")
    );
    store
        .update_agent_status("ag_batch_419", &AgentStatus::Idle)
        .expect("restore idle");
    assert!(
        !store
            .any_agent_foreground_busy(&live_ids)
            .expect("idle again")
    );
    store
        .execute_raw_sql_batch(
            "UPDATE agents SET status_json = '{corrupt' WHERE agent_id = 'ag_batch_001'",
        )
        .expect("corrupt status json");
    assert!(
        store
            .any_agent_foreground_busy(&["ag_batch_001".to_string()])
            .expect("corrupt json fails closed as busy")
    );
}
