//! Targeted unit & integration tests for Wave 4B P1 primitives:
//! - [`ControlSettlementFence`] multi-failure watermark & reference-counted clearing
//! - [`BoundedKeyRing`] FIFO single-entry eviction (no cache-cliff wipes)
//! - [`WeakLockMap`] zero-leak drop cleanup & mutual exclusion
//! - [`AgentSlots`] + [`AgentOrchestrator::delete_agent`] zero-leak cleanup

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use chrono::Utc;
use orbit_protocol::{
    AgentStatus, AgentSummary, AttentionState, PendingPermissionSummary, ProviderKind, SessionMode,
};

use super::super::*;
use super::fast_mode_orchestrator_tests::test_orchestrator;
use crate::manager::async_work::DeferredFinishState;
use crate::manager::slots::{BoundedKeyRing, ControlSettlementFence, WeakLockMap};

#[test]
fn control_settlement_fence_multi_failure_watermark_and_refcount() {
    let fence = ControlSettlementFence::new();
    assert_eq!(fence.min_seq(), 0);
    assert!(!fence.blocks_cursor(10));
    assert_eq!(fence.clamp_cursor(25), 25);

    // Two distinct control settlements fail at seq 10 and seq 20.
    fence.record_failure(10);
    fence.record_failure(20);
    assert_eq!(fence.min_seq(), 10);
    assert!(fence.blocks_cursor(10));
    assert!(fence.blocks_cursor(20));
    assert!(!fence.blocks_cursor(9));
    assert_eq!(fence.clamp_cursor(25), 9);

    // Clearing seq 10 MUST keep the fence at 20 (NOT reset to 0!).
    assert!(fence.clear_failure(10));
    assert_eq!(fence.min_seq(), 20);
    assert!(fence.blocks_cursor(20));
    assert!(!fence.blocks_cursor(19));
    assert_eq!(fence.clamp_cursor(25), 19);

    // Duplicate failure on seq 20 plus a higher failure at seq 30.
    fence.record_failure(20);
    fence.record_failure(30);
    assert_eq!(fence.min_seq(), 20);

    // First clear on seq 20 decrements refcount without relaxing the watermark.
    assert!(!fence.clear_failure(20));
    assert_eq!(fence.min_seq(), 20);

    // Second clear on seq 20 advances watermark to 30.
    assert!(fence.clear_failure(20));
    assert_eq!(fence.min_seq(), 30);
    assert_eq!(fence.clamp_cursor(50), 29);

    // Clearing seq 30 finally clears the fence completely to 0.
    assert!(fence.clear_failure(30));
    assert_eq!(fence.min_seq(), 0);
    assert!(!fence.blocks_cursor(30));
    assert_eq!(fence.clamp_cursor(50), 50);

    // Seq 0 normalizes to 1 so an active fence at seq 0 is distinguishable from unfenced (0).
    fence.record_failure(0);
    assert_eq!(fence.min_seq(), 1);
    assert!(fence.blocks_cursor(1));
    assert_eq!(fence.clamp_cursor(10), 0);
    assert!(fence.clear_failure(0));
    assert_eq!(fence.min_seq(), 0);
}

#[test]
fn bounded_key_ring_fifo_eviction_preserves_recent_keys_without_cliff() {
    let mut ring: BoundedKeyRing<String> = BoundedKeyRing::new(512);
    for i in 0..512 {
        assert!(ring.insert(format!("k_{i}")));
    }
    assert_eq!(ring.len(), 512);

    // Inserting entry #513 evicts ONLY the single oldest entry (`k_0`) and retains `k_1..=k_512`.
    assert!(ring.insert("k_512".to_string()));
    assert_eq!(ring.len(), 512);
    assert!(!ring.contains("k_0"));
    for i in 1..=512 {
        assert!(
            ring.contains(&format!("k_{i}")),
            "entry k_{i} must remain present after FIFO single-entry eviction"
        );
    }

    // Re-inserting an already-present key is a no-op and does not evict `k_1`.
    assert!(!ring.insert("k_100".to_string()));
    assert_eq!(ring.len(), 512);
    assert!(ring.contains("k_1"));

    // Targeted removal and prefix retain keep ring consistent.
    assert!(ring.remove("k_250"));
    assert!(!ring.contains("k_250"));
    assert_eq!(ring.len(), 511);

    ring.retain(|k| !k.starts_with("k_3"));
    assert!(!ring.contains("k_3"));
    assert!(!ring.contains("k_300"));
    assert!(ring.contains("k_1"));
    assert!(ring.contains("k_512"));
}

#[tokio::test]
async fn weak_lock_map_auto_cleans_on_drop_and_enforces_mutual_exclusion() {
    let locks: Arc<WeakLockMap<(String, String)>> = Arc::new(WeakLockMap::new());

    // 1,000 sequential prompt locks leave zero entries behind once handles drop.
    for i in 0..1_000 {
        let handle = locks.get_or_create(("ag_1".to_string(), format!("msg_{i}")));
        let _guard = handle.lock().await;
    }
    assert_eq!(
        locks.len(),
        0,
        "dropped WeakLockHandle must leave 0 entries"
    );

    // Concurrent holders for the same key share the exact same mutex and serialize access.
    let key = ("ag_1".to_string(), "shared".to_string());
    let h1 = locks.get_or_create(key.clone());
    let h2 = locks.get_or_create(key.clone());
    assert_eq!(locks.len(), 1);

    let phase = Arc::new(AtomicUsize::new(0));
    let g1 = h1.lock().await;
    let phase_bg = Arc::clone(&phase);
    let waiter = tokio::spawn(async move {
        let _g2 = h2.lock().await;
        phase_bg.store(2, Ordering::SeqCst);
    });
    tokio::time::sleep(Duration::from_millis(25)).await;
    assert_eq!(
        phase.load(Ordering::SeqCst),
        0,
        "second holder must block while first holder owns mutex"
    );
    drop(g1);
    drop(h1);
    waiter.await.expect("waiter join");
    assert_eq!(phase.load(Ordering::SeqCst), 2);
    assert_eq!(
        locks.len(),
        0,
        "entry must be removed as soon as the final concurrent handle drops"
    );

    // `remove_matching` purges entries matching predicate while keeping unrelated live keys.
    let keep_a = locks.get_or_create(("ag_keep".to_string(), "m1".to_string()));
    let drop_v = locks.get_or_create(("ag_drop".to_string(), "m2".to_string()));
    assert_eq!(locks.len(), 2);
    locks.remove_matching(|(aid, _)| aid == "ag_drop");
    assert_eq!(locks.len(), 1);
    drop(drop_v);
    drop(keep_a);
    assert_eq!(locks.len(), 0);
}

#[tokio::test]
async fn delete_agent_purges_agent_slots_and_all_per_agent_orchestrator_state() {
    let (dir, store, orch) = test_orchestrator("p1_delete_zero_leak").await;
    let now = Utc::now();
    let now_ms = now.timestamp_millis();
    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.to_string(),
        workspace_id: "ws_p1_leak".to_string(),
        cwd: dir.to_string_lossy().to_string(),
        title: aid.to_string(),
        provider: ProviderKind::ClaudeCode,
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
        queued_prompts: vec![],
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
    };

    let victim = "ag_victim";
    let survivor = "ag_survivor";
    store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_p1_leak".to_string(),
            title: "P1 Leak Test".to_string(),
            cwd: dir.to_string_lossy().to_string(),
            git_branch: None,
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
        })
        .expect("upsert ws_p1_leak");
    let victim_summary = mk_agent(victim);
    let survivor_summary = mk_agent(survivor);
    store
        .upsert_agent(&victim_summary, None)
        .expect("upsert victim");
    store
        .upsert_agent(&survivor_summary, None)
        .expect("upsert survivor");

    // Populate every per-agent state structure for BOTH `victim` and `survivor`.
    let origin = Uuid::new_v4();
    for aid in [victim, survivor] {
        let _ = orch.bump_generation(aid).await;
        let _ = orch.agent_gate_lock(aid).await;
        let _ = orch.agent_queue_lock(aid).await;
        orch.slots.with_state_mut(aid, |st| {
            st.live_shim_instance = Some((1, format!("inst_{aid}")));
            st.pre_plan_mode = Some(SessionMode::AcceptEdits);
            st.injected_rule_hashes
                .insert("rule_path".to_string(), "rule_hash_1".to_string());
            st.failed_persist_turns.insert("turn_err".to_string());
            st.gap_incomplete_turns.insert("turn_gap".to_string());
            st.suppress_auto_drain = true;
            st.pending_initial_prompt = true;
            st.turn_usage_recorded = true;
            st.last_call_prompt_occupancy = Some(orbit_store::AgentContextTelemetry {
                prompt_tokens: 1234,
                context_window_tokens: Some(200_000),
                recorded_at_ms: now_ms,
            });
            st.deferred_finish = Some(DeferredFinishState {
                generation: 1,
                grace_abort: None,
            });
        });
        let _ = orch.sync_live_composer_draft(
            origin,
            &format!("agent:{aid}"),
            "draft text".to_string(),
            None,
            "client_1".to_string(),
            1,
            now_ms,
        );
        orch.sync_async_work_cache(aid, true, None);
        orch.guardian_auto_resolved_requests
            .write()
            .await
            .insert((aid.to_string(), "req_1".to_string()));
        orch.post_tool_hook_dispatched
            .write()
            .await
            .insert((aid.to_string(), "call_1".to_string()));
        orch.pre_tool_hook_evaluated.write().await.insert(
            (aid.to_string(), "Bash".to_string(), "hash_1".to_string()),
            Instant::now(),
        );
        orch.pending_permissions.write().await.insert(
            (aid.to_string(), "perm_1".to_string()),
            PendingPermissionSummary {
                agent_id: aid.to_string(),
                agent_title: aid.to_string(),
                workspace_id: "ws_p1_leak".to_string(),
                request_id: "perm_1".to_string(),
                title: "Bash".to_string(),
                detail: orbit_protocol::ToolCallDetail::Shell {
                    command: "ls".to_string(),
                    cwd: None,
                    exit_code: None,
                    output_preview: None,
                },
                allowed_decisions: vec!["allow".to_string(), "deny".to_string()],
                guardian_assessment: None,
                plan_approval: None,
                human_only: false,
                router_recommendation: None,
                created_at: now,
            },
        );
    }
    let victim_pf_hold = orch
        .prompt_finalize_locks
        .get_or_create((victim.to_string(), "m_live".to_string()));
    let survivor_pf_hold = orch
        .prompt_finalize_locks
        .get_or_create((survivor.to_string(), "m_live".to_string()));

    assert!(orch.slots.contains_agent(victim));
    assert!(orch.slots.contains_agent(survivor));

    orch.delete_agent(victim)
        .await
        .expect("delete victim succeeds");

    // Victim's consolidated slot & every auxiliary per-agent map entry must be purged.
    assert!(
        !orch.slots.contains_agent(victim),
        "victim AgentRuntimeSlot must be removed on delete_agent"
    );
    assert!(
        orch.slots.contains_agent(survivor),
        "survivor AgentRuntimeSlot must remain intact"
    );
    assert!(
        !orch
            .guardian_auto_resolved_requests
            .read()
            .await
            .contains(&(victim.to_string(), "req_1".to_string()))
    );
    assert!(
        orch.guardian_auto_resolved_requests
            .read()
            .await
            .contains(&(survivor.to_string(), "req_1".to_string()))
    );
    assert!(
        !orch
            .post_tool_hook_dispatched
            .read()
            .await
            .contains(&(victim.to_string(), "call_1".to_string()))
    );
    assert!(
        orch.post_tool_hook_dispatched
            .read()
            .await
            .contains(&(survivor.to_string(), "call_1".to_string()))
    );
    assert!(!orch.pre_tool_hook_evaluated.read().await.contains_key(&(
        victim.to_string(),
        "Bash".to_string(),
        "hash_1".to_string()
    )));
    assert!(orch.pre_tool_hook_evaluated.read().await.contains_key(&(
        survivor.to_string(),
        "Bash".to_string(),
        "hash_1".to_string()
    )));
    assert!(
        !orch
            .pending_permissions
            .read()
            .await
            .contains_key(&(victim.to_string(), "perm_1".to_string()))
    );
    assert!(
        orch.pending_permissions
            .read()
            .await
            .contains_key(&(survivor.to_string(), "perm_1".to_string()))
    );
    let drafts = orch.snapshot_live_composer_drafts();
    assert!(
        !drafts
            .iter()
            .any(|d| d.scope_key == format!("agent:{victim}"))
    );
    assert!(
        drafts
            .iter()
            .any(|d| d.scope_key == format!("agent:{survivor}"))
    );
    assert_eq!(orch.prompt_finalize_locks.len(), 1);
    drop(victim_pf_hold);
    drop(survivor_pf_hold);
    assert_eq!(orch.prompt_finalize_locks.len(), 0);
    assert!(!orch.cached_has_pending_async_work(&victim_summary));
    assert!(orch.cached_has_pending_async_work(&survivor_summary));

    let _ = std::fs::remove_dir_all(&dir);
}
