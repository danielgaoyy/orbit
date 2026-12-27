use super::*;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use orbit_protocol::{
    AgentMessageDeliveryStatus, AttentionState, OrchestrationConfig, ProviderKind, SessionMode,
    WorkspaceSetupStatus, WorkspaceSummary,
};
use tokio::sync::RwLock;

use crate::keep_awake::KeepAwakeManager;
use crate::workspace_runtime::WorkspaceScriptRegistry;

async fn setup_test_finish_subs(
    tag: &str,
    fail_delivery: Arc<AtomicBool>,
) -> (
    PathBuf,
    Arc<OrbitStore>,
    Arc<AgentOrchestrator>,
    Arc<FinishSubscriptionManager>,
    Arc<Mutex<Vec<(String, String)>>>,
    Arc<AtomicUsize>,
) {
    let dir = std::env::temp_dir().join(format!("orbit_fs_unit_{tag}_{}", Uuid::new_v4().simple()));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let store = Arc::new(OrbitStore::open(dir.join("orbit.db")).expect("open store"));
    let orch = AgentOrchestrator::new(
        dir.clone(),
        "host_local".into(),
        "tok_test".into(),
        Arc::new(RwLock::new(0u16)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(dir.clone()),
    )
    .await;
    orch.set_deferred_settlement_grace_for_tests(Some(Duration::from_millis(30)));

    let delivered = Arc::new(Mutex::new(Vec::<(String, String)>::new()));
    let delivered_cb = Arc::clone(&delivered);
    let dispatch_count = Arc::new(AtomicUsize::new(0));
    let dispatch_count_cb = Arc::clone(&dispatch_count);
    let delivery = AgentMessageDelivery::new(
        Duration::from_millis(10),
        Arc::new(move |batch| {
            let delivered_cb = Arc::clone(&delivered_cb);
            let dispatch_count_cb = Arc::clone(&dispatch_count_cb);
            let fail_delivery = Arc::clone(&fail_delivery);
            Box::pin(async move {
                dispatch_count_cb.fetch_add(1, Ordering::SeqCst);
                if fail_delivery.load(Ordering::SeqCst) {
                    anyhow::bail!("simulated delivery failure");
                }
                delivered_cb
                    .lock()
                    .await
                    .push((batch.recipient_id, batch.wire_prompt));
                Ok(())
            })
        }),
    );
    let connected_hosts = ConnectedHostsManager::new("host_local".into(), Arc::clone(&store));
    let finish_subs = FinishSubscriptionManager::new(
        "host_local".into(),
        Arc::clone(&store),
        Arc::clone(&orch),
        delivery,
        connected_hosts,
    );
    (dir, store, orch, finish_subs, delivered, dispatch_count)
}

fn seed_ws_and_agent(
    store: &OrbitStore,
    ws_id: &str,
    cwd: &str,
    agent_id: &str,
    status: AgentStatus,
    parent_agent_id: Option<&str>,
) -> AgentSummary {
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: ws_id.into(),
            title: "FS Test WS".into(),
            cwd: cwd.into(),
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
            project_root: Some(cwd.into()),
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");
    let mut labels = HashMap::new();
    labels.insert(
        "orbit.session_tier".into(),
        if parent_agent_id.is_some() {
            "subagent".into()
        } else {
            "conversation".into()
        },
    );
    let ag = AgentSummary {
        agent_id: agent_id.into(),
        workspace_id: ws_id.into(),
        cwd: cwd.into(),
        title: format!("Agent {agent_id}"),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        status,
        parent_agent_id: parent_agent_id.map(ToOwned::to_owned),
        parent_host_id: None,
        latest_seq: 1,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        last_activity_at: Some(now),
        last_human_prompt_at: Some(now),
        archived_at: None,
        background: false,
        auto_archive: false,
        labels,
        attention: AttentionState::None,
        queued_prompts: Vec::new(),
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: Some(agent_id.into()),
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        profile_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    store.upsert_agent(&ag, None).expect("upsert agent");
    ag
}

fn seed_completed_turn(store: &OrbitStore, agent_id: &str, reply: &str) {
    store
        .append_timeline_event(
            agent_id,
            0,
            Some("t1"),
            TimelinePayload::UserPrompt {
                text: "ping".into(),
                message_id: format!("u_{agent_id}"),
                badges: Vec::new(),
            },
        )
        .expect("append prompt");
    store
        .append_timeline_event(
            agent_id,
            0,
            Some("t1"),
            TimelinePayload::AssistantMessage {
                item_id: format!("m_{agent_id}"),
                text: reply.into(),
                streaming: false,
            },
        )
        .expect("append reply");
}

#[tokio::test]
async fn repeated_register_same_pair_replaces_row_and_settles_with_zero_orphans() {
    let fail = Arc::new(AtomicBool::new(false));
    let (dir, store, orch, finish_subs, delivered, _) =
        setup_test_finish_subs("repeat_reg", fail).await;
    let cwd = dir.to_string_lossy().to_string();

    seed_ws_and_agent(&store, "ws_1", &cwd, "ag_parent", AgentStatus::Idle, None);
    let child = seed_ws_and_agent(
        &store,
        "ws_1",
        &cwd,
        "ag_child",
        AgentStatus::Running {
            turn_id: "tc_1".into(),
        },
        Some("ag_parent"),
    );

    // Register 4 times for the same `(ag_parent, ag_child, None)` while child is Running.
    for _ in 0..4 {
        finish_subs
            .register("ag_parent".into(), "ag_child".into(), None, true)
            .await
            .expect("register");
    }
    assert_eq!(
        store.list_finish_subscriptions().expect("list").len(),
        1,
        "repeated register for the same pair must replace prior rows without leaking orphans"
    );

    // Finish child -> broadcast Idle.
    seed_completed_turn(&store, "ag_child", "CHILD_FINISHED_OK");
    let mut child_done = child.clone();
    child_done.status = AgentStatus::Idle;
    store.upsert_agent(&child_done, None).expect("update child");
    let _ = orch
        .broadcast_tx
        .send(DaemonBroadcast::AgentUpdated(child_done));

    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while tokio::time::Instant::now() < deadline {
        let parent_cleared = store
            .get_agent("ag_parent")
            .expect("get")
            .is_some_and(|p| !orch.cached_has_pending_async_work(&p));
        if store.list_finish_subscriptions().expect("list").is_empty()
            && !delivered.lock().await.is_empty()
            && parent_cleared
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(
        store.list_finish_subscriptions().expect("list").is_empty(),
        "settling the latest watch must leave zero rows in finish_subscriptions"
    );
    assert_eq!(
        delivered.lock().await.len(),
        1,
        "caller must receive exactly one finish notification"
    );
    let parent_now = store.get_agent("ag_parent").expect("get").expect("some");
    assert!(
        !orch.cached_has_pending_async_work(&parent_now),
        "parent pending async work cache must clear after subscription settles"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn mutual_peer_finish_subscriptions_settle_without_deadlock_on_recovery() {
    let fail = Arc::new(AtomicBool::new(false));
    let (dir, store, _orch, finish_subs, delivered, _) =
        setup_test_finish_subs("mutual_cycle", fail).await;
    let cwd = dir.to_string_lossy().to_string();

    // Both peers are Idle with completed turns AND mutually subscribed to each other (A <-> B).
    seed_ws_and_agent(&store, "ws_m", &cwd, "ag_a", AgentStatus::Idle, None);
    seed_ws_and_agent(&store, "ws_m", &cwd, "ag_b", AgentStatus::Idle, None);
    seed_completed_turn(&store, "ag_a", "A_DONE");
    seed_completed_turn(&store, "ag_b", "B_DONE");

    let now = Utc::now();
    store
        .upsert_finish_subscription(&StoredFinishSubscription {
            id: "fs_ab".into(),
            caller_agent_id: "ag_a".into(),
            child_agent_id: "ag_b".into(),
            target_host_id: None,
            require_parent_owner: false,
            delivered_perm_ids: Vec::new(),
            created_at: now,
            min_settled_seq: None,
        })
        .expect("fs_ab");
    store
        .upsert_finish_subscription(&StoredFinishSubscription {
            id: "fs_ba".into(),
            caller_agent_id: "ag_b".into(),
            child_agent_id: "ag_a".into(),
            target_host_id: None,
            require_parent_owner: false,
            delivered_perm_ids: Vec::new(),
            created_at: now,
            min_settled_seq: None,
        })
        .expect("fs_ba");

    finish_subs.start_recovery().await;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while tokio::time::Instant::now() < deadline {
        if store.list_finish_subscriptions().expect("list").is_empty()
            && delivered.lock().await.len() >= 2
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(
        store.list_finish_subscriptions().expect("list").is_empty(),
        "mutual A <-> B finish subscriptions must settle cleanly without deadlocking"
    );
    assert_eq!(
        delivered.lock().await.len(),
        2,
        "both A and B must receive their pending completion notifications"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn cancelled_local_watch_stays_cancelled_after_recovering_an_explicit_host_id() {
    let (dir, store, _orch, manager, _, _) =
        setup_test_finish_subs("local_host", Arc::new(AtomicBool::new(false))).await;
    let cwd = dir.to_string_lossy();
    seed_ws_and_agent(&store, "ws", &cwd, "parent", AgentStatus::Idle, None);
    seed_ws_and_agent(
        &store,
        "ws",
        &cwd,
        "child",
        AgentStatus::Running {
            turn_id: "t".into(),
        },
        Some("parent"),
    );
    let sub = StoredFinishSubscription {
        id: "local".into(),
        caller_agent_id: "parent".into(),
        child_agent_id: "child".into(),
        target_host_id: Some("host_local".into()),
        require_parent_owner: true,
        delivered_perm_ids: vec!["seen".into()],
        created_at: Utc::now(),
        min_settled_seq: Some(5),
    };
    store
        .upsert_finish_subscription(&sub)
        .expect("seed explicit local host");

    manager.start_recovery().await;
    assert!(manager.has_active_watch("parent", "child", None).await);
    assert_eq!(
        store.list_finish_subscriptions().expect("recovered row"),
        [StoredFinishSubscription {
            target_host_id: None,
            ..sub
        }]
    );
    manager.cancel_for_pair("parent", "child", None).await;
    assert!(!manager.has_active_watch("parent", "child", None).await);
    assert!(!manager.has_pending_for_caller("parent"));

    manager.start_recovery().await;
    assert!(!manager.has_active_watch("parent", "child", None).await);
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn register_rejects_self_subscription_and_recovery_purges_legacy_self_rows() {
    let fail = Arc::new(AtomicBool::new(false));
    let (dir, store, _orch, finish_subs, _, _) = setup_test_finish_subs("self_guard", fail).await;
    let cwd = dir.to_string_lossy().to_string();

    seed_ws_and_agent(&store, "ws_s", &cwd, "ag_self", AgentStatus::Idle, None);
    assert!(
        finish_subs
            .register("ag_self".into(), "ag_self".into(), None, false)
            .await
            .is_err(),
        "register must reject local self-subscription"
    );

    // Simulate a legacy pre-upgrade self-subscription persisted directly in SQLite.
    store
        .upsert_finish_subscription(&StoredFinishSubscription {
            id: "fs_legacy_self".into(),
            caller_agent_id: "ag_self".into(),
            child_agent_id: "ag_self".into(),
            target_host_id: None,
            require_parent_owner: false,
            delivered_perm_ids: Vec::new(),
            created_at: Utc::now(),
            min_settled_seq: None,
        })
        .expect("insert legacy self");
    finish_subs.start_recovery().await;
    assert!(
        store.list_finish_subscriptions().expect("list").is_empty(),
        "start_recovery must purge legacy self-subscription rows"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn failed_delivery_exhaustion_cleans_up_subscription_row_without_leaking() {
    let fail = Arc::new(AtomicBool::new(true));
    let (dir, store, orch, finish_subs, _, dispatch_count) =
        setup_test_finish_subs("fail_delivery", fail).await;
    let cwd = dir.to_string_lossy().to_string();

    seed_ws_and_agent(&store, "ws_f", &cwd, "ag_caller_f", AgentStatus::Idle, None);
    let child = seed_ws_and_agent(
        &store,
        "ws_f",
        &cwd,
        "ag_child_f",
        AgentStatus::Running {
            turn_id: "tf_1".into(),
        },
        Some("ag_caller_f"),
    );

    finish_subs
        .register("ag_caller_f".into(), "ag_child_f".into(), None, true)
        .await
        .expect("register");
    assert_eq!(store.list_finish_subscriptions().expect("list").len(), 1);

    // Archive caller right after the first failed delivery attempt so `enqueue_with_retry`
    // aborts early and returns `false` — `deliver_terminal_and_delete` must still clean up!
    let store_bg = Arc::clone(&store);
    let count_bg = Arc::clone(&dispatch_count);
    tokio::spawn(async move {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            if count_bg.load(Ordering::SeqCst) >= 1 {
                let _ = store_bg.archive_agent_soft("ag_caller_f");
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    });

    let mut child_done = child.clone();
    child_done.status = AgentStatus::Closed;
    store.upsert_agent(&child_done, None).expect("close child");
    let _ = orch
        .broadcast_tx
        .send(DaemonBroadcast::AgentUpdated(child_done));

    let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
    while tokio::time::Instant::now() < deadline {
        if store.list_finish_subscriptions().expect("list").is_empty() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(
        store.list_finish_subscriptions().expect("list").is_empty(),
        "exiting watch after failed delivery must delete its SQLite row rather than leaking a zombie"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn recovery_with_sibling_peer_and_legacy_self_host_sub_leaves_idle_peer_non_working() {
    let fail = Arc::new(AtomicBool::new(false));
    let (dir, store, orch, finish_subs, delivered, _) =
        setup_test_finish_subs("recover_sibling_peer", fail).await;
    let cwd = dir.to_string_lossy().to_string();

    // Simulate upgrading a host (like devbox v0.14.2) where an Idle top-level conversation A
    // has a persisted sibling peer subscription watching a still-Running top-level peer B,
    // plus a legacy row with `target_host_id = Some("host_local")` (self host).
    let peer_a = seed_ws_and_agent(&store, "ws_r", &cwd, "ag_peer_a", AgentStatus::Idle, None);
    let peer_b = seed_ws_and_agent(
        &store,
        "ws_r",
        &cwd,
        "ag_peer_b",
        AgentStatus::Running {
            turn_id: "tb_run".into(),
        },
        None,
    );
    let now = Utc::now();
    store
        .upsert_finish_subscription(&StoredFinishSubscription {
            id: "fs_legacy_1".into(),
            caller_agent_id: "ag_peer_a".into(),
            child_agent_id: "ag_peer_b".into(),
            target_host_id: None,
            require_parent_owner: false,
            delivered_perm_ids: Vec::new(),
            created_at: now,
            min_settled_seq: None,
        })
        .expect("insert sub 1");
    store
        .upsert_finish_subscription(&StoredFinishSubscription {
            id: "fs_legacy_selfhost".into(),
            caller_agent_id: "ag_peer_a".into(),
            child_agent_id: "ag_peer_b".into(),
            target_host_id: Some("host_local".into()),
            require_parent_owner: false,
            delivered_perm_ids: Vec::new(),
            created_at: now + chrono::Duration::seconds(1),
            min_settled_seq: None,
        })
        .expect("insert self-host dup");

    orch.recover_deferred_settlement_state().await;
    finish_subs.start_recovery().await;

    // `start_recovery` coalesces self-host + None into 1 local watch, and Idle sibling `ag_peer_a`
    // MUST NOT be marked `has_pending_async_work=true` while `ag_peer_b` runs!
    assert_eq!(
        store.list_finish_subscriptions().expect("list").len(),
        1,
        "self-host duplicate row must coalesce down to 1 local subscription on recovery"
    );
    let enriched = orch
        .enrich_agent_summaries_async_work(vec![peer_a.clone()])
        .await;
    assert!(
        !enriched[0].has_pending_async_work && !orch.cached_has_pending_async_work(&peer_a),
        "idle sibling peer must NOT report working state after restart recovery"
    );

    // Once sibling peer B finishes, the recovered watch still fires its finish notification & cleans up.
    seed_completed_turn(&store, "ag_peer_b", "PEER_B_DONE");
    let mut peer_b_done = peer_b.clone();
    peer_b_done.status = AgentStatus::Idle;
    store
        .upsert_agent(&peer_b_done, None)
        .expect("update peer b");
    let _ = orch
        .broadcast_tx
        .send(DaemonBroadcast::AgentUpdated(peer_b_done));

    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while tokio::time::Instant::now() < deadline {
        if store.list_finish_subscriptions().expect("list").is_empty()
            && !delivered.lock().await.is_empty()
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(
        store.list_finish_subscriptions().expect("list").is_empty(),
        "recovered sibling watch must delete row on completion"
    );
    assert_eq!(delivered.lock().await.len(), 1);

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn followup_watch_ignores_stale_error_until_resumed_turn_finishes() {
    let fail = Arc::new(AtomicBool::new(false));
    let (dir, store, orch, finish_subs, delivered, _) =
        setup_test_finish_subs("followup_stale_err", fail).await;
    let cwd = dir.to_string_lossy().to_string();

    seed_ws_and_agent(&store, "ws_e", &cwd, "ag_parent_e", AgentStatus::Idle, None);
    let stale_err = AgentStatus::Error {
        message: "Subagent timed out after 900s".into(),
        recoverable: true,
    };
    let mut child = seed_ws_and_agent(
        &store,
        "ws_e",
        &cwd,
        "ag_child_e",
        stale_err.clone(),
        Some("ag_parent_e"),
    );
    let err_ev = store
        .append_timeline_event(
            "ag_child_e",
            1,
            None,
            TimelinePayload::StatusChanged {
                status: stale_err.clone(),
            },
        )
        .expect("append stale error");
    let baseline = err_ev.seq;

    // Register a follow-up watch (simulating `send_agent_prompt` on a timed-out subagent).
    finish_subs
        .register_with_baseline(
            "ag_parent_e".into(),
            "ag_child_e".into(),
            None,
            false,
            Some(baseline),
            None,
        )
        .await
        .expect("register followup");

    // Simulate unrelated metadata broadcast + follow-up `AgentMessage(Queued)` landing while
    // the resuming driver has not yet transitioned out of the old `Error` status (Astra-4 order).
    child.latest_seq = baseline;
    let _ = orch
        .broadcast_tx
        .send(DaemonBroadcast::AgentUpdated(child.clone()));
    let queued_ev = store
        .append_timeline_event(
            "ag_child_e",
            1,
            Some("t_resume"),
            TimelinePayload::AgentMessage {
                message_id: "am_resume".into(),
                kind: AgentMessageKind::DirectMessage,
                source_agent_id: Some("ag_parent_e".into()),
                source_host_id: Some("host_local".into()),
                source_title: Some("Parent".into()),
                event: None,
                text: "continue finishing".into(),
                permission_context: None,
                delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                delivery_turn_id: Some("t_resume".into()),
                blocking_turn_id: None,
                queued_at_ms: Some(1),
                dispatched_at_ms: None,
                settled_at_ms: None,
            },
        )
        .expect("append queued prompt");
    child.latest_seq = queued_ev.seq;
    let _ = orch
        .broadcast_tx
        .send(DaemonBroadcast::AgentUpdated(child.clone()));

    // Wait well past delivery coalesce window (10ms in unit harness): MUST NOT fire stale error!
    tokio::time::sleep(Duration::from_millis(120)).await;
    assert!(
        delivered.lock().await.is_empty(),
        "follow-up watch must NEVER fire stale Error from prior turn: {:?}",
        delivered.lock().await
    );
    assert_eq!(
        store.list_finish_subscriptions().expect("list").len(),
        1,
        "watch row must stay armed while resuming driver boots"
    );

    // Now driver boots (Idle -> Running), dispatches message, and finishes cleanly.
    let _ = store.append_timeline_event(
        "ag_child_e",
        1,
        Some("t_resume"),
        TimelinePayload::AgentMessageDeliveryUpdated {
            message_id: "am_resume".into(),
            status: AgentMessageDeliveryStatus::Dispatched,
            delivery_turn_id: Some("t_resume".into()),
            blocking_turn_id: None,
            timestamp_ms: 2,
        },
    );
    child.status = AgentStatus::Running {
        turn_id: "t_resume".into(),
    };
    store.upsert_agent(&child, None).expect("set running");
    let _ = orch
        .broadcast_tx
        .send(DaemonBroadcast::AgentUpdated(child.clone()));

    let reply_ev = store
        .append_timeline_event(
            "ag_child_e",
            1,
            Some("t_resume"),
            TimelinePayload::AssistantMessage {
                item_id: "m_resume".into(),
                text: "ASTRA_RESUME_COMPLETE".into(),
                streaming: false,
            },
        )
        .expect("append reply");
    child.status = AgentStatus::Idle;
    child.latest_seq = reply_ev.seq;
    store.upsert_agent(&child, None).expect("set idle");
    let _ = orch.broadcast_tx.send(DaemonBroadcast::AgentUpdated(child));

    let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
    while tokio::time::Instant::now() < deadline {
        if store.list_finish_subscriptions().expect("list").is_empty()
            && !delivered.lock().await.is_empty()
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let msgs = delivered.lock().await.clone();
    assert_eq!(
        msgs.len(),
        1,
        "expected exactly 1 final notification: {msgs:?}"
    );
    assert!(
        msgs[0].1.contains("finished.") && msgs[0].1.contains("ASTRA_RESUME_COMPLETE"),
        "expected real finished reply, got: {}",
        msgs[0].1
    );
    assert!(
        !msgs[0].1.contains("Subagent timed out after 900s"),
        "stale timeout error must not leak into resumed completion: {}",
        msgs[0].1
    );
    assert!(store.list_finish_subscriptions().expect("list").is_empty());

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn followup_watch_settles_on_new_error_and_dispatch_failure_and_purges_unflushed_recovery() {
    let fail = Arc::new(AtomicBool::new(false));
    let (dir, store, orch, finish_subs, delivered, _) =
        setup_test_finish_subs("followup_err_paths", fail).await;
    let cwd = dir.to_string_lossy().to_string();

    seed_ws_and_agent(&store, "ws_ep", &cwd, "ag_p", AgentStatus::Idle, None);
    let old_err = AgentStatus::Error {
        message: "Subagent timed out after 900s".into(),
        recoverable: true,
    };
    let mut c1 = seed_ws_and_agent(
        &store,
        "ws_ep",
        &cwd,
        "ag_c1",
        old_err.clone(),
        Some("ag_p"),
    );
    let base1 = store
        .append_timeline_event(
            "ag_c1",
            1,
            None,
            TimelinePayload::StatusChanged { status: old_err },
        )
        .expect("old err")
        .seq;

    // Case A: A genuinely NEW `StatusChanged(Error)` after the follow-up prompt must settle
    // immediately even if the watch never observed an intermediate `Running` broadcast.
    finish_subs
        .register_with_baseline(
            "ag_p".into(),
            "ag_c1".into(),
            None,
            false,
            Some(base1),
            None,
        )
        .await
        .expect("reg c1");
    let _ = store.append_timeline_event(
        "ag_c1",
        1,
        Some("t2"),
        TimelinePayload::AgentMessage {
            message_id: "am_c1_2".into(),
            kind: AgentMessageKind::DirectMessage,
            source_agent_id: Some("ag_p".into()),
            source_host_id: Some("host_local".into()),
            source_title: None,
            event: None,
            text: "retry".into(),
            permission_context: None,
            delivery_status: Some(AgentMessageDeliveryStatus::Queued),
            delivery_turn_id: Some("t2".into()),
            blocking_turn_id: None,
            queued_at_ms: Some(1),
            dispatched_at_ms: None,
            settled_at_ms: None,
        },
    );
    let new_err = AgentStatus::Error {
        message: "Fresh retry error".into(),
        recoverable: true,
    };
    let new_err_ev = store
        .append_timeline_event(
            "ag_c1",
            1,
            Some("t2"),
            TimelinePayload::StatusChanged {
                status: new_err.clone(),
            },
        )
        .expect("new err");
    c1.status = new_err;
    c1.latest_seq = new_err_ev.seq;
    store.upsert_agent(&c1, None).expect("update c1");
    let _ = orch.broadcast_tx.send(DaemonBroadcast::AgentUpdated(c1));

    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while tokio::time::Instant::now() < deadline {
        if !delivered.lock().await.is_empty()
            && store.list_finish_subscriptions().expect("list").is_empty()
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!(delivered.lock().await.len(), 1);
    assert!(
        delivered.lock().await[0].1.contains("Fresh retry error"),
        "must report new error, got: {}",
        delivered.lock().await[0].1
    );

    // Case B: Dispatch failure via `delivery_ack` reports immediately instead of hanging.
    seed_ws_and_agent(
        &store,
        "ws_ep",
        &cwd,
        "ag_c2",
        AgentStatus::Closed,
        Some("ag_p"),
    );
    let (ack_tx, ack_rx) = oneshot::channel();
    finish_subs
        .register_with_baseline(
            "ag_p".into(),
            "ag_c2".into(),
            None,
            false,
            Some(5),
            Some(ack_rx),
        )
        .await
        .expect("reg c2");
    let _ = ack_tx.send(Err("driver binary missing".into()));
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while tokio::time::Instant::now() < deadline {
        if delivered.lock().await.len() >= 2
            && store.list_finish_subscriptions().expect("list").is_empty()
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!(delivered.lock().await.len(), 2);
    assert!(
        delivered.lock().await[1]
            .1
            .contains("Follow-up prompt delivery failed: driver binary missing"),
        "must report delivery failure, got: {}",
        delivered.lock().await[1].1
    );

    // Case C: Recovery of a baselined watch whose queued prompt was lost before dispatch
    // cleans up silently with zero fabricated stale error notifications.
    seed_ws_and_agent(
        &store,
        "ws_ep",
        &cwd,
        "ag_c3",
        AgentStatus::Error {
            message: "Old crash error".into(),
            recoverable: true,
        },
        Some("ag_p"),
    );
    store
        .upsert_finish_subscription(&StoredFinishSubscription {
            id: "fs_unflushed_c3".into(),
            caller_agent_id: "ag_p".into(),
            child_agent_id: "ag_c3".into(),
            target_host_id: None,
            require_parent_owner: false,
            delivered_perm_ids: Vec::new(),
            created_at: Utc::now(),
            min_settled_seq: Some(10),
        })
        .expect("seed unflushed sub");
    finish_subs.start_recovery().await;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while tokio::time::Instant::now() < deadline {
        if store.list_finish_subscriptions().expect("list").is_empty() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(
        store.list_finish_subscriptions().expect("list").is_empty(),
        "unflushed baselined watch must be purged cleanly on recovery"
    );
    assert_eq!(
        delivered.lock().await.len(),
        2,
        "purged unflushed watch must not emit a fabricated stale error notification"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn idle_snapshot_cannot_settle_a_later_failed_turn() {
    let event = |seq, payload| TimelineEvent {
        seq,
        epoch: 1,
        agent_id: "child".into(),
        turn_id: Some("t1".into()),
        timestamp: Utc::now(),
        payload,
    };
    // ListAgents saw startup Idle at 2. The separate tail read includes the failure.
    let mut tail = vec![
        event(
            3,
            TimelinePayload::StatusChanged {
                status: AgentStatus::Running {
                    turn_id: "t1".into(),
                },
            },
        ),
        event(
            4,
            TimelinePayload::AssistantMessage {
                item_id: "reply".into(),
                text: "partial output".into(),
                streaming: false,
            },
        ),
    ];
    assert!(!timeline_ready_for_idle_settlement(
        &tail, None, false, true, 2
    ));
    tail.push(event(
        5,
        TimelinePayload::StatusChanged {
            status: AgentStatus::Error {
                message: "failed".into(),
                recoverable: true,
            },
        },
    ));
    assert!(!timeline_ready_for_idle_settlement(
        &tail, None, false, true, 2
    ));
    assert!(!timeline_ready_for_idle_settlement(
        &tail,
        Some(1),
        true,
        false,
        2
    ));
    tail.push(event(
        6,
        TimelinePayload::StatusChanged {
            status: AgentStatus::Idle,
        },
    ));
    assert!(timeline_ready_for_idle_settlement(
        &tail, None, false, true, 2
    ));
}

#[test]
fn timeline_settlement_predicates_enforce_baseline_for_error_closed_and_queued_turns() {
    let mk = |seq: u64, payload: TimelinePayload| TimelineEvent {
        seq,
        epoch: 1,
        agent_id: "ag_pred".into(),
        turn_id: None,
        timestamp: Utc::now(),
        payload,
    };
    let mk_msg = |seq: u64, status: AgentMessageDeliveryStatus| {
        mk(
            seq,
            TimelinePayload::AgentMessage {
                message_id: format!("am_{seq}"),
                kind: AgentMessageKind::DirectMessage,
                source_agent_id: Some("ag_parent".into()),
                source_host_id: None,
                source_title: None,
                event: None,
                text: "follow up".into(),
                permission_context: None,
                delivery_status: Some(status),
                delivery_turn_id: None,
                blocking_turn_id: None,
                queued_at_ms: Some(1),
                dispatched_at_ms: None,
                settled_at_ms: None,
            },
        )
    };
    let old_err = mk(
        100,
        TimelinePayload::StatusChanged {
            status: AgentStatus::Error {
                message: "Subagent timed out after 900s".into(),
                recoverable: true,
            },
        },
    );

    // No baseline -> existing behavior: terminal error settles immediately.
    assert!(timeline_ready_for_terminal_settlement(
        std::slice::from_ref(&old_err),
        None,
        false,
        100,
        false
    ));

    // Baselined at 100: old Error at 100 (even after queued follow-up at 101) MUST NOT settle.
    assert!(!timeline_ready_for_terminal_settlement(
        std::slice::from_ref(&old_err),
        Some(100),
        false,
        100,
        false
    ));
    let queued_101 = mk_msg(101, AgentMessageDeliveryStatus::Queued);
    assert!(!timeline_ready_for_terminal_settlement(
        &[old_err.clone(), queued_101.clone()],
        Some(100),
        false,
        101,
        false
    ));
    // Even if saw_active was true from Turn 1 while Turn 2 is still Queued at 101:
    assert!(!timeline_ready_for_terminal_settlement(
        &[old_err.clone(), queued_101.clone()],
        Some(100),
        true,
        101,
        false
    ));

    // Torn two-RPC snapshot: stale `Error` snapshot (`latest_seq=101`) paired with timeline
    // that already advanced to `Running` at `seq=102` MUST NOT falsely settle as `Error` or `Closed`!
    let running_102 = mk(
        102,
        TimelinePayload::StatusChanged {
            status: AgentStatus::Running {
                turn_id: "t2".into(),
            },
        },
    );
    assert!(!timeline_ready_for_terminal_settlement(
        &[old_err.clone(), queued_101.clone(), running_102.clone()],
        Some(100),
        false,
        101,
        false
    ));
    assert!(!timeline_ready_for_terminal_settlement(
        &[old_err.clone(), queued_101.clone(), running_102.clone()],
        Some(100),
        false,
        101,
        true
    ));

    // Status-only `kill_agent` (`Closed` without a new `StatusChanged` row) AFTER `Running`
    // at seq 102 (`snapshot_latest_seq = 102`) MUST settle.
    assert!(timeline_ready_for_terminal_settlement(
        &[old_err.clone(), queued_101.clone(), running_102],
        Some(100),
        true,
        102,
        true
    ));

    // Brand-new `StatusChanged(Error)` at 102 > prompt 101 MUST settle even without `saw_active`.
    let new_err_102 = mk(
        102,
        TimelinePayload::StatusChanged {
            status: AgentStatus::Error {
                message: "fresh error".into(),
                recoverable: true,
            },
        },
    );
    assert!(timeline_ready_for_terminal_settlement(
        &[old_err.clone(), queued_101.clone(), new_err_102],
        Some(100),
        false,
        102,
        false
    ));

    // Queued prompt at 101 must also block `Idle` settlement even with old reply <= 100.
    let old_reply_99 = mk(
        99,
        TimelinePayload::AssistantMessage {
            item_id: "r99".into(),
            text: "old".into(),
            streaming: false,
        },
    );
    assert!(!timeline_ready_for_idle_settlement(
        &[old_reply_99.clone(), queued_101],
        Some(100),
        true,
        true,
        101
    ));
    let dispatched_101 = mk_msg(101, AgentMessageDeliveryStatus::Dispatched);
    let new_reply_103 = mk(
        103,
        TimelinePayload::AssistantMessage {
            item_id: "r103".into(),
            text: "recovered".into(),
            streaming: false,
        },
    );
    assert!(timeline_ready_for_idle_settlement(
        &[old_reply_99, dispatched_101, new_reply_103],
        Some(100),
        false,
        false,
        103
    ));
}

#[tokio::test]
async fn remote_finish_keeps_baseline_and_status_only_fallbacks() {
    let (dir, store, _, manager, _, _) =
        setup_test_finish_subs("remote_finish", Arc::new(AtomicBool::new(false))).await;
    let mut child = seed_ws_and_agent(
        &store,
        "ws",
        &dir.to_string_lossy(),
        "child",
        AgentStatus::Idle,
        None,
    );
    seed_completed_turn(&store, "child", "prior reply");
    let events = manager.local_tail_events("child");
    let base = events.last().expect("completed turn").seq;
    child.latest_seq = base;

    // Startup recovery can use an existing answer. A follow-up must wait for new evidence.
    assert_eq!(
        remote_finish_reason(&child, None, false, &events),
        Some("finished")
    );
    assert_eq!(remote_finish_reason(&child, None, false, &[]), None);
    assert_eq!(
        remote_finish_reason(&child, None, true, &[]),
        Some("finished")
    );
    assert_eq!(
        remote_finish_reason(&child, Some(base), true, &events),
        None
    );

    // The remote poll saw Idle, but the tail fetched for the notification has
    // already advanced to Error. A previous Running event cannot override it.
    let failed = AgentStatus::Error {
        message: "failed".into(),
        recoverable: true,
    };
    store
        .append_timeline_event(
            "child",
            0,
            Some("t1"),
            TimelinePayload::StatusChanged {
                status: failed.clone(),
            },
        )
        .expect("append failure");
    let failed_tail = manager.local_tail_events("child");
    assert_eq!(
        remote_finish_reason(&child, None, false, &failed_tail),
        None
    );
    assert_eq!(remote_finish_reason(&child, None, true, &failed_tail), None);

    child.status = failed;
    assert_eq!(
        remote_finish_reason(&child, None, true, &failed_tail),
        Some("errored")
    );
    assert_eq!(
        remote_finish_reason(&child, None, false, &[]),
        Some("errored")
    );
    assert_eq!(remote_finish_reason(&child, Some(base), true, &[]), None);
    child.status = AgentStatus::Closed;
    assert_eq!(
        remote_finish_reason(&child, None, false, &[]),
        Some("was closed")
    );
    assert_eq!(
        remote_finish_reason(&child, Some(base), true, &events),
        None
    );

    child.status = AgentStatus::Idle;
    child.archived_at = Some(Utc::now());
    assert_eq!(
        remote_finish_reason(&child, Some(base), false, &events),
        None
    );
    assert_eq!(
        remote_finish_reason(&child, Some(base), true, &[]),
        Some("was closed")
    );
    assert_eq!(
        remote_finish_reason(&child, Some(0), false, &events),
        Some("was closed")
    );
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn liveness_stall_warning_resets_on_progress_and_never_kills_child() {
    let fail = Arc::new(AtomicBool::new(false));
    let (dir, store, orch, finish_subs, delivered, _) =
        setup_test_finish_subs("liveness_stall_warn", fail).await;
    finish_subs.set_liveness_policy_override(Some(liveness::LivenessPolicy {
        stall_warn_after: Some(Duration::from_millis(120)),
        stall_pause_after: None,
        loop_warn_threshold: 0,
    }));

    let cwd = dir.to_string_lossy().to_string();
    seed_ws_and_agent(&store, "ws_1", &cwd, "parent", AgentStatus::Idle, None);
    let mut child = seed_ws_and_agent(
        &store,
        "ws_1",
        &cwd,
        "child_live",
        AgentStatus::Running {
            turn_id: "t1".into(),
        },
        Some("parent"),
    );

    finish_subs
        .register("parent".into(), "child_live".into(), None, true)
        .await
        .expect("register watch");

    // Emit live tool progress every 50ms for 200ms: stall timer keeps resetting -> ZERO warnings.
    for i in 1..=4u64 {
        tokio::time::sleep(Duration::from_millis(50)).await;
        let ev = store
            .append_timeline_event(
                "child_live",
                0,
                Some("t1"),
                TimelinePayload::ToolCall {
                    call_id: format!("c_{i}"),
                    status: orbit_protocol::ToolCallStatus::Running,
                    detail: orbit_protocol::ToolCallDetail::Shell {
                        command: "cargo test --workspace".into(),
                        cwd: None,
                        exit_code: None,
                        output_preview: None,
                    },
                    background_task: None,
                },
            )
            .expect("append progress");
        let _ = orch
            .broadcast_tx
            .send(DaemonBroadcast::TimelineLive(ev.into()));
    }
    assert!(
        delivered.lock().await.is_empty(),
        "actively progressing child must never emit stall warning"
    );

    // Go silent past 120ms -> soft stall advisory fires WITHOUT killing the child.
    tokio::time::sleep(Duration::from_millis(220)).await;
    {
        let msgs = delivered.lock().await;
        assert_eq!(
            msgs.len(),
            1,
            "expected exactly one soft stall advisory: {msgs:?}"
        );
        assert_eq!(msgs[0].0, "parent");
        assert!(msgs[0].1.contains("event=\"subagent_stall_warning\""));
        assert!(msgs[0].1.contains("subagent-stall-advisory"));
        assert!(msgs[0].1.contains("NOT killed"));
        assert!(msgs[0].1.contains("cargo test --workspace"));
    }
    let child_after = store.get_agent("child_live").expect("get").expect("some");
    assert!(
        matches!(child_after.status, AgentStatus::Running { .. }),
        "soft stall advisory must not kill or alter child status: {:?}",
        child_after.status
    );

    // Child eventually finishes cleanly -> parent still receives final completion notification!
    seed_completed_turn(&store, "child_live", "all tests passed");
    child.status = AgentStatus::Idle;
    child.latest_seq = 100;
    store.upsert_agent(&child, None).expect("settle child");
    let _ = orch.broadcast_tx.send(DaemonBroadcast::AgentUpdated(child));

    for _ in 0..40 {
        if delivered.lock().await.len() >= 2 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    let msgs = delivered.lock().await;
    assert_eq!(
        msgs.len(),
        2,
        "expected final finish notification after stall warning: {msgs:?}"
    );
    assert!(msgs[1].1.contains("all tests passed"));
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn liveness_exempt_states_never_trigger_stall_or_pause() {
    let fail = Arc::new(AtomicBool::new(false));
    let (dir, store, orch, finish_subs, delivered, _) =
        setup_test_finish_subs("liveness_exempt", fail).await;
    finish_subs.set_liveness_policy_override(Some(liveness::LivenessPolicy {
        stall_warn_after: Some(Duration::from_millis(60)),
        stall_pause_after: Some(Duration::from_millis(120)),
        loop_warn_threshold: 0,
    }));

    let cwd = dir.to_string_lossy().to_string();
    seed_ws_and_agent(&store, "ws_1", &cwd, "parent", AgentStatus::Idle, None);
    let mut child = seed_ws_and_agent(
        &store,
        "ws_1",
        &cwd,
        "child_perm",
        AgentStatus::AwaitingPermission {
            turn_id: "t1".into(),
            request_id: "perm_1".into(),
        },
        Some("parent"),
    );

    finish_subs
        .register("parent".into(), "child_perm".into(), None, true)
        .await
        .expect("register watch");

    tokio::time::sleep(Duration::from_millis(220)).await;
    assert!(
        delivered.lock().await.is_empty(),
        "AwaitingPermission must never trigger stall warning or pause: {:?}",
        delivered.lock().await
    );

    // Transition to Waiting (e.g., waiting on grandchild/timer): still exempt!
    child.status = AgentStatus::Waiting {
        turn_id: Some("t1".into()),
        waiting_on: orbit_protocol::AgentWaitingSummary::default(),
    };
    store.upsert_agent(&child, None).expect("waiting");
    let _ = orch.broadcast_tx.send(DaemonBroadcast::AgentUpdated(child));
    tokio::time::sleep(Duration::from_millis(220)).await;
    assert!(
        delivered.lock().await.is_empty(),
        "Waiting state must never trigger stall warning or pause: {:?}",
        delivered.lock().await
    );

    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn liveness_repeated_tool_failure_loop_emits_soft_advisory() {
    let fail = Arc::new(AtomicBool::new(false));
    let (dir, store, orch, finish_subs, delivered, _) =
        setup_test_finish_subs("liveness_loop", fail).await;
    finish_subs.set_liveness_policy_override(Some(liveness::LivenessPolicy {
        stall_warn_after: None,
        stall_pause_after: None,
        loop_warn_threshold: 3,
    }));

    let cwd = dir.to_string_lossy().to_string();
    seed_ws_and_agent(&store, "ws_1", &cwd, "parent", AgentStatus::Idle, None);
    seed_ws_and_agent(
        &store,
        "ws_1",
        &cwd,
        "child_loop",
        AgentStatus::Running {
            turn_id: "t1".into(),
        },
        Some("parent"),
    );

    finish_subs
        .register("parent".into(), "child_loop".into(), None, true)
        .await
        .expect("register watch");

    for i in 1..=3u64 {
        let ev = store
            .append_timeline_event(
                "child_loop",
                0,
                Some("t1"),
                TimelinePayload::ToolCall {
                    call_id: format!("fail_{i}"),
                    status: orbit_protocol::ToolCallStatus::Failed,
                    detail: orbit_protocol::ToolCallDetail::Shell {
                        command: "cargo check".into(),
                        cwd: None,
                        exit_code: Some(101),
                        output_preview: Some("error[E0433]".into()),
                    },
                    background_task: None,
                },
            )
            .expect("append failed tool");
        let _ = orch
            .broadcast_tx
            .send(DaemonBroadcast::TimelineLive(ev.into()));
    }

    for _ in 0..40 {
        if !delivered.lock().await.is_empty() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let msgs = delivered.lock().await;
    assert_eq!(msgs.len(), 1, "expected loop advisory: {msgs:?}");
    assert_eq!(msgs[0].0, "parent");
    assert!(msgs[0].1.contains("event=\"subagent_loop_warning\""));
    assert!(msgs[0].1.contains("subagent-loop-advisory"));
    assert!(msgs[0].1.contains("3 consecutive identical tool failures"));
    assert!(msgs[0].1.contains("cargo check"));

    let child_after = store.get_agent("child_loop").expect("get").expect("some");
    assert!(matches!(child_after.status, AgentStatus::Running { .. }));
    let _ = std::fs::remove_dir_all(dir);
}
