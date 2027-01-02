use super::super::prompt_delivery::PendingDispatchRecovery;
use super::super::spill_journal::UnfinalizedSentPrompt;
use super::super::{ControlSettlementFence, LiveAgentEntry};
#[cfg(unix)]
use super::fast_mode_orchestrator_tests::mk_spec;
use super::fast_mode_orchestrator_tests::{spawn_acking_mock_driver, test_orchestrator};
use chrono::Utc;
use orbit_protocol::{
    AgentStatus, AgentSummary, ProviderKind, SessionMode, WorkspaceSetupStatus, WorkspaceSummary,
};
use orbit_providers::driver::DriverCommand;
use orbit_store::StoredPendingPromptDispatch;
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::AtomicU64;
use std::time::Duration;

#[tokio::test]
async fn pending_dispatch_classification_allows_queued_live_agent_writer() {
    let (dir, _store, orch) = test_orchestrator("dispatch_lock").await;
    let row = StoredPendingPromptDispatch {
        agent_id: "agent".into(),
        message_id: "message".into(),
        queue_id: None,
        turn_id: "turn".into(),
        visible_text: "hello".into(),
        badges: Vec::new(),
        tree_oid: None,
        state: "prepared".into(),
        shim_generation_id: "old-generation".into(),
        shim_instance_id: "old-instance".into(),
        prepared_at_shim_seq: 0,
        already_existed: true,
    };

    let held = orch.live_agents.write().await;
    let mut classify =
        std::pin::pin!(orch.classify_pending_dispatch("agent", "message", Some(row)));
    let mut writer = std::pin::pin!(async {
        drop(orch.live_agents.write().await);
    });
    // Queue the classifier's read, then a writer. A second read while the first
    // guard is still held waits behind that writer.
    let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
    assert!(classify.as_mut().poll(&mut cx).is_pending());
    assert!(writer.as_mut().poll(&mut cx).is_pending());
    drop(held);

    let (outcome, ()) = tokio::time::timeout(Duration::from_secs(3), async {
        tokio::join!(classify, writer)
    })
    .await
    .expect("classification and the queued writer must both finish");
    assert!(matches!(
        outcome.expect("classification"),
        PendingDispatchRecovery::UncertainAfterRestart { turn_id, state }
            if turn_id == "turn" && state == "prepared"
    ));
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn close_idle_runtime_guarded_aborts_on_concurrent_followup_and_preserves_idle_status() {
    let (dir, store, orch) = test_orchestrator("hibernate_guard").await;
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_hib".into(),
            title: "Hibernate Test".into(),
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
        .expect("upsert workspace");
    let aid = "ag_codex_hib";
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: aid.into(),
                workspace_id: "ws_hib".into(),
                cwd: dir.to_string_lossy().to_string(),
                title: "Codex Child".into(),
                provider: ProviderKind::Codex,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                status: AgentStatus::Idle,
                parent_agent_id: Some("ag_agy_parent".into()),
                parent_host_id: None,
                latest_seq: 5,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: true,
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
        .expect("upsert child");

    let (cmd_tx, mut cmd_rx, driver_handle) = spawn_acking_mock_driver(8);
    let driver_gen = orch.bump_generation(aid).await;
    orch.live_agents.write().await.insert(
        aid.to_string(),
        LiveAgentEntry {
            generation: driver_gen,
            shim_generation_id: String::new(),
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: tokio::spawn(async {}).abort_handle(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // 1. Missing persistence ref must prevent resumable hibernation (M2).
    assert!(
        !orch
            .close_idle_runtime_guarded(aid, Some(driver_gen), Some(5), true)
            .await,
        "non-resumable runtime without persistence_ref must not hibernate"
    );
    assert!(orch.live_agents.read().await.contains_key(aid));

    store
        .set_persistence_ref(aid, "thr_codex_hib_1")
        .expect("set persistence ref");

    // 2. Generation or sequence mismatch must abort hibernation (H1).
    assert!(
        !orch
            .close_idle_runtime_guarded(aid, Some(driver_gen + 1), Some(5), true)
            .await,
        "stale generation must not retire a newer driver"
    );
    assert!(
        !orch
            .close_idle_runtime_guarded(aid, Some(driver_gen), Some(4), true)
            .await,
        "stale latest_seq must not retire after new timeline activity"
    );
    assert!(orch.live_agents.read().await.contains_key(aid));

    // 3. Deterministic barrier between store eligibility check and `live_agents.write()` (H1):
    // hold `live_agents.read()` while hibernation runs past the SQLite check, then record an
    // in-flight follow-up prompt in `unfinalized_prompts` before releasing the read guard.
    let read_barrier = orch.live_agents.read().await;
    let orch_bg = Arc::clone(&orch);
    let hib_task = tokio::spawn(async move {
        orch_bg
            .close_idle_runtime_guarded(aid, Some(driver_gen), Some(5), true)
            .await
    });
    // Wait until `hib_task` passes SQLite checks and queues behind `read_barrier` for write lock.
    tokio::time::sleep(Duration::from_millis(40)).await;
    orch.unfinalized_prompts.write().await.register_dispatched(
        aid,
        "msg_followup_1",
        UnfinalizedSentPrompt {
            turn_id: "turn_followup_1".into(),
            visible_text: "Follow-up prompt".into(),
            badges: Vec::new(),
            tree_oid: None,
            deferred_driver_prompt: None,
        },
        true,
    );
    drop(read_barrier);

    let retired_during_followup = tokio::time::timeout(Duration::from_secs(3), hib_task)
        .await
        .expect("hibernation task must finish")
        .expect("hibernation task join");
    assert!(
        !retired_during_followup,
        "concurrent in-flight follow-up prompt must abort idle hibernation"
    );
    assert!(
        orch.live_agents.read().await.contains_key(aid),
        "driver receiving follow-up prompt must remain live"
    );
    assert!(
        cmd_rx.try_recv().is_err(),
        "aborted hibernation must NOT send Shutdown to live driver"
    );

    // 4. Once follow-up finalizes, guarded hibernation retires the runtime while preserving
    //    `AgentStatus::Idle` (never overwriting with `Closed`) and `archived_at = None`.
    {
        let mut tracker = orch.unfinalized_prompts.write().await;
        tracker.sent.clear();
        tracker.unfinalized_turns.clear();
        tracker.active_turn_by_agent.clear();
        tracker.current_live_turn_by_agent.clear();
    }
    assert!(
        orch.close_idle_runtime_guarded(aid, Some(driver_gen), Some(5), true)
            .await,
        "settled resumable runtime with matching gen/seq must hibernate cleanly"
    );
    assert!(!orch.live_agents.read().await.contains_key(aid));
    let cmd = tokio::time::timeout(Duration::from_secs(2), cmd_rx.recv())
        .await
        .expect("shutdown cmd timeout")
        .expect("shutdown cmd");
    assert!(matches!(cmd, DriverCommand::Shutdown));
    let stored = store.get_agent(aid).expect("get agent").expect("exists");
    assert_eq!(
        stored.status,
        AgentStatus::Idle,
        "hibernation must preserve settled Idle status instead of degrading to Closed"
    );
    assert!(
        stored.archived_at.is_none(),
        "hibernation must keep archived_at unset so Overview retains the child"
    );

    driver_handle.abort();
    let _ = std::fs::remove_dir_all(dir);
}

#[cfg(unix)]
#[tokio::test]
async fn interactive_child_normalizes_background_across_direct_orchestrator_creation() {
    let (dir, store, orch) = test_orchestrator("interactive_child_bg_norm").await;
    let ws_dir = dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir repo");
    let now = Utc::now();
    // Even if targeted at a `background: true` workspace AND passing `spec.background = true`
    // (e.g., CLI `orbit run --background` or direct `CreateAgent` RPC), a child of an interactive
    // parent must remain non-background (`M1`).
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_bg_parent".into(),
            title: "Background Workspace".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: true,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert bg ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_interactive_parent".into(),
                workspace_id: "ws_bg_parent".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "Antigravity Parent".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                status: AgentStatus::Idle,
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
        .expect("upsert parent");

    let mut spec = mk_spec(&ws_dir, ProviderKind::Codex, None, None, None);
    spec.workspace_id = Some("ws_bg_parent".into());
    spec.parent_agent_id = Some("ag_interactive_parent".into());
    spec.background = true;
    spec.auto_archive = true;

    let child = orch
        .create_and_start_agent_with_labels(spec, HashMap::new())
        .await
        .expect("create interactive child");
    assert!(
        !child.background,
        "direct CreateAgent/CLI child of interactive parent must normalize background=false"
    );
    let visible = store
        .list_agents_filtered(None, true, false, None)
        .expect("list non-background agents");
    assert!(
        visible.iter().any(|a| a.agent_id == child.agent_id),
        "interactive child must remain visible in ListAgents(include_background=false)"
    );

    let _ = orch.stop_and_wait_driver(&child.agent_id).await;
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn mid_turn_steer_delivery_update_winning_ack_race_buffers_behind_user_prompt() {
    use orbit_protocol::{AgentMessageDeliveryStatus, TimelinePayload};
    use orbit_providers::driver::{DriverEvent, PromptDeliveryReceipt};

    let (dir, store, orch) = test_orchestrator("steer_delivery_race").await;
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_steer_race".into(),
            title: "Steer Race".into(),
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
        .expect("upsert workspace");
    let aid = "ag_steer_race";
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: aid.into(),
                workspace_id: "ws_steer_race".into(),
                cwd: dir.to_string_lossy().to_string(),
                title: "Codex Steer".into(),
                provider: ProviderKind::Codex,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                status: AgentStatus::Running {
                    turn_id: "turn_base".into(),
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

    let driver_gen = orch.bump_generation(aid).await;
    let (evt_tx, _evt_rx) = tokio::sync::mpsc::channel(8);
    let (receipt, _receipt_rx) = PromptDeliveryReceipt::pair_with_event_stream(
        "turn_steer".into(),
        Some("u_steer".into()),
        evt_tx.downgrade(),
    );
    let acked_flag = receipt.acked_flag();
    let barrier_emitted_flag = receipt.barrier_emitted_flag();
    {
        let mut tracker = orch.unfinalized_prompts.write().await;
        tracker
            .current_live_turn_by_agent
            .insert(aid.into(), "turn_base".into());
        tracker.begin_awaiting_ack(
            aid,
            "u_steer",
            UnfinalizedSentPrompt {
                turn_id: "turn_steer".into(),
                visible_text: "ECHO=AFTER_RESTART".into(),
                badges: Vec::new(),
                tree_oid: None,
                deferred_driver_prompt: None,
            },
            acked_flag,
            barrier_emitted_flag,
            true,
        );
    }

    // Simulate `confirm_mid_turn_injection`: sets BOTH `barrier_emitted = true` and `acked = true`
    // and emits `PromptDeliveryUpdated` under the running turn before `confirm_awaiting_ack` runs.
    receipt.acknowledge_without_activating(Some("u_steer".into()));
    assert!(
        receipt
            .barrier_emitted_flag()
            .load(std::sync::atomic::Ordering::Acquire)
    );

    orch.ingest_driver_event(
        aid,
        driver_gen,
        DriverEvent::PromptDeliveryUpdated {
            turn_id: "turn_base".into(),
            message_ids: vec!["u_steer".into()],
            status: AgentMessageDeliveryStatus::Dispatched,
            blocking_turn_id: None,
        },
    )
    .await;

    {
        let (events, _) = store
            .fetch_timeline_since(aid, 0, 50)
            .expect("fetch timeline");
        assert!(
            !events.iter().any(|e| matches!(
                e.payload,
                TimelinePayload::AgentMessageDeliveryUpdated { .. }
            )),
            "delivery update must remain buffered until UserPrompt commits; got: {events:?}"
        );
        let tracker = orch.unfinalized_prompts.read().await;
        assert_eq!(
            tracker
                .current_live_turn_by_agent
                .get(aid)
                .map(String::as_str),
            Some("turn_base"),
            "promoting mid-turn steer must not steal current_live_turn_by_agent"
        );
        assert!(
            !tracker.active_turn_by_agent.contains_key(aid),
            "promoting mid-turn steer must not overwrite active_turn_by_agent"
        );
    }

    // Commit UserPrompt and drain buffered events; delivery must strictly follow UserPrompt.
    let _ = store
        .finalize_prompt_dispatch_step_c1(orbit_store::ProtectiveQueueCommitRequest {
            agent_id: aid,
            queue_id: "",
            turn_id: "turn_steer",
            message_id: "u_steer",
            visible_text: "ECHO=AFTER_RESTART",
            badges: Vec::new(),
            tree_oid: None,
        })
        .expect("commit user prompt");
    let _ = orch
        .drain_buffered_events_strict(aid, "u_steer")
        .await
        .expect("drain buffered events");

    let (events, _) = store
        .fetch_timeline_since(aid, 0, 50)
        .expect("fetch timeline");
    let prompt_seq = events
        .iter()
        .find_map(|e| match &e.payload {
            TimelinePayload::UserPrompt { message_id, .. } if message_id == "u_steer" => {
                Some(e.seq)
            }
            _ => None,
        })
        .expect("UserPrompt seq");
    let delivery_seq = events
        .iter()
        .find_map(|e| match &e.payload {
            TimelinePayload::AgentMessageDeliveryUpdated {
                message_id,
                status: AgentMessageDeliveryStatus::Dispatched,
                delivery_turn_id,
                ..
            } if message_id == "u_steer" && delivery_turn_id.as_deref() == Some("turn_base") => {
                Some(e.seq)
            }
            _ => None,
        })
        .expect("AgentMessageDeliveryUpdated seq");
    assert!(
        delivery_seq > prompt_seq,
        "delivery ({delivery_seq}) must commit strictly after prompt ({prompt_seq})"
    );
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn restart_agent_runtime_recovers_wedged_session_preserving_history_and_persistence_ref() {
    use orbit_protocol::TimelinePayload;

    let (dir, store, orch) = test_orchestrator("restart_runtime_recovery").await;
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_restart".into(),
            title: "Restart Test".into(),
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
        .expect("upsert workspace");
    let aid = "ag_hermes_stuck";
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: aid.into(),
                workspace_id: "ws_restart".into(),
                cwd: dir.to_string_lossy().to_string(),
                title: "Personal Agent".into(),
                provider: ProviderKind::Acp,
                model: Some("google-ai-ultra:gemini-4-neon".into()),
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                status: AgentStatus::Running {
                    turn_id: "turn_wedged".into(),
                },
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
                attention: orbit_protocol::AttentionState::None,
                queued_prompts: Vec::new(),
                last_activity_at: Some(now),
                last_human_prompt_at: Some(now),
                read_seq: 0,
                is_pinned: true,
                pinned_order: 0,
                handle: Some("router".into()),
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: Some("hermes".into()),
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
            Some("hermes_sess_keep_123"),
        )
        .expect("upsert agent");

    // Seed an open streaming assistant message + subsequent user prompt + deferred driver prompt.
    store
        .append_timeline_event(
            aid,
            1,
            Some("turn_prev"),
            TimelinePayload::AssistantMessage {
                item_id: "acp_msg_stale".into(),
                text: "Timed out waiting for gmail auth".into(),
                streaming: true,
            },
        )
        .expect("stale open msg");
    store
        .append_timeline_event(
            aid,
            1,
            Some("turn_wedged"),
            TimelinePayload::UserPrompt {
                message_id: "u_stuck".into(),
                text: "hello?".into(),
                badges: vec![],
            },
        )
        .expect("stuck prompt");
    store
        .mark_pending_prompt_dispatch_delivered_atomic(
            aid,
            "u_stuck",
            Some(&orbit_store::StoredDriverDeferredPrompt {
                agent_id: aid.into(),
                message_id: "u_stuck".into(),
                turn_id: "turn_wedged".into(),
                priority_kind: "human_steer".into(),
                prompt_text: "hello?".into(),
                origin_json: "\"human\"".into(),
                behavior_json: "\"steer\"".into(),
                message_ids: vec![],
                seq_order: 1,
                created_at: now.to_rfc3339(),
            }),
        )
        .expect("seed deferred");

    let updated = orch
        .restart_agent_runtime(aid)
        .await
        .expect("restart_agent_runtime succeeds");
    assert_eq!(updated.status, AgentStatus::Idle);
    assert_eq!(
        store.get_persistence_ref(aid).expect("pref").as_deref(),
        Some("hermes_sess_keep_123"),
        "restart_agent_runtime must preserve persistence_ref for session resume"
    );
    assert!(
        store
            .list_driver_deferred_prompts(aid)
            .expect("list deferred")
            .is_empty(),
        "restart_agent_runtime must clear wedged driver_deferred_prompts"
    );
    assert!(
        store
            .list_open_streaming_assistant_segments_with_source(aid, Some("turn_prev"))
            .is_empty(),
        "restart_agent_runtime must finalize orphaned open streaming segments across turns"
    );
    let (events, _) = store
        .fetch_timeline_since(aid, 0, 50)
        .expect("fetch timeline");
    assert!(
        events.iter().any(|e| matches!(
            &e.payload,
            TimelinePayload::Notice { message, .. } if message.contains("Restarted session runtime")
        )),
        "restart_agent_runtime must emit a calm info notice"
    );
    let _ = std::fs::remove_dir_all(dir);
}
