//! Fast, deterministic E2E pitfall regression test suite covering past production regressions:
//! 1. Claude multi-turn interrupt + queue flush-now: zero off-by-one turn misalignment
//! 2. Codex multi-turn steer + interrupt: zero off-by-one turn misalignment
//! 3. Tail-first stage pagination (`SubscribeTimeline.tail_limit`, `FetchTimelineBefore`, lazy `get_tool_call_diff`)
//! 4. Off-LAN mobile relay propagation (`apply_relay_to_fleet` -> `ConfigureHostRelay`, `OnlineRelay`, Welcome adoption)
//! 5. Mission Workspace parallel-first worktree isolation & historical handle alias resolution
//! 6. Cross-turn late assistant finalization dedup over live WebSocket & fresh catchup
//! 7. Archiving an agent kills ONLY that agent's shim/PGID without broadcast-signaling siblings (`--` before `-<pgid>`)
//! 8. Multi-agent non-interrupting subagent/peer delivery, thinking-stall progress telemetry, queue-preserving interrupt, and human preemption ordering
//! 9. Antigravity interrupt/steer rollback handoff, empty-queue InterruptAndDrainQueue, multi-command shell isolation, native subagent live foreground polling + cancel + restart seq preservation, stderr notices, session_info_update title, and preempted-turn usage ledger
//! 10. Non-blocking pruned workspace watcher + async CreateAgent + optimistic/Initializing cancel settlement
//! 11. Antigravity open-RPC background timer/task wait settles reply into `Waiting for 1 timer` and wakes cleanly on timer completion without false stall
//! 12. Antigravity event-driven brain watcher, late post-turn wakeup reply recovery past 3s idle settle, and post-wakeup ACP replay deduplication
//! 13. Antigravity brain watcher deadlock freedom under concurrent FS/watch churn, Initializing reattach recovery, and confirmed workspace archive ACK
//! 14. Cross-provider alignment: Claude bgwait_* Stage persistence + Codex synthetic plan gate Queue-Strip flush (zero deadlock) + Option A Steer during pending permission
//! 15. Stale cursor reopen tail-jump & backward pagination (`SubscribeTimeline.tail_limit` + `FetchTimelineBefore`)
//! 16. Daemon hot-upgrade restart clears wedged `AwaitingPermission` shim & stale timeline gate while keeping sibling `Idle` shim alive at original PID
//! 19. Caller-initiated archive/kill suppresses "was closed" echo, queued mid-turn AgentMessage does not split ToolCall coalescing, and timer-waiting parent settles unbound ghost subagents
//! 23. Codex cold reattach preserves native mid-turn steer placement below prompt (persisted `provider_turn_id` + rolling-upgrade `thread/turns/list` recovery + `UserPrompt.seq < AgentMessageDeliveryUpdated.seq`)

mod common;

#[cfg(unix)]
use std::collections::HashMap;
#[cfg(unix)]
use std::io::Write;
#[cfg(unix)]
use std::path::{Path, PathBuf};
#[cfg(unix)]
use std::sync::Arc;
#[cfg(unix)]
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

#[cfg(unix)]
use common::{
    app_create_agent_req, connect_direct_scoped, ensure_mock_antigravity_installed,
    ensure_mock_antigravity_with_data_dir, ensure_mock_claude_installed,
    ensure_mock_codex_installed, exec_tool_ok, find_agent_card, init_git_repo,
    init_orbit_exe_override, issue_mesh_token_rpc, member_spec_direct, revoke_mesh_token_rpc,
    stage_has_text, stage_settled_with_text, start_daemon_and_core, wait_agent_card,
    wait_first_real_agent_idle, wait_session_disconnected, wait_stage_settled, wait_until,
    wait_until_sync,
};
use common::{
    assert_wait, assert_wait_sync, direct_pairing_uri, drop_core, make_seed_agent,
    make_seed_workspace, new_temp_dir, open_and_connect_core, open_core, spawn_daemon_with_uri,
    start_allowlisted_relay, turn_reply_texts, turn_user_prompt_text, wait_stage_text,
};
#[cfg(unix)]
use orbit_client_core::app_core::{OrbitAppCore, TimelineItemView};
use orbit_client_core::contract::AgentStageDeltaRequest;
#[cfg(unix)]
use orbit_client_core::sidebar::{SidebarProjectSort, SidebarThreadFilter};
#[cfg(unix)]
use orbit_client_core::stage::TurnLiveSegmentView;
use orbit_client_core::{HostConnectionState, connect_via_relay};
use orbit_daemon::manager::DaemonBroadcast;
use orbit_daemon::{DaemonRuntime, spawn_embedded_daemon};
#[cfg(unix)]
use orbit_protocol::{
    AgentMessageDeliveryStatus, AgentStatus, AttentionState, ProviderKind, ProviderSubagentStatus,
    SessionMode, WorkspaceIsolation,
};
use orbit_protocol::{TimelinePayload, ToolCallDetail, ToolCallStatus};
#[cfg(unix)]
use orbit_store::OrbitStore;
#[cfg(unix)]
use uuid::Uuid;

// ============================================================================
// PITFALL 1: Claude Multi-Turn Interrupt + Queue Flush (No Off-By-One)
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_01_claude_no_off_by_one_on_multi_turn_interrupt_and_queue_flush() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("p1_h");
    let work = new_temp_dir("p1_w");

    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c1.db").await;

    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "ECHO=ALPHA",
        None,
    );
    let agent_id = wait_first_real_agent_idle(
        &core,
        &host_id,
        Duration::from_secs(12),
        "Turn 1 (ALPHA) must finish idle",
    )
    .await;
    wait_stage_settled(
        &core,
        &host_id,
        &agent_id,
        "REPLY=ALPHA",
        Duration::from_secs(8),
        "Turn 1 reply must contain REPLY=ALPHA",
    )
    .await;

    // Turn 2: normal sequential turn
    core.send_prompt(&host_id, &agent_id, "ECHO=BETA");
    wait_stage_settled(
        &core,
        &host_id,
        &agent_id,
        "REPLY=BETA",
        Duration::from_secs(10),
        "Turn 2 must finish with REPLY=BETA",
    )
    .await;

    // Turn 3: slow active turn -> wait until streaming chunk arrives -> explicit interrupt replacement
    core.send_prompt(&host_id, &agent_id, "ECHO=SLOW_CANCEL SLEEP_MS=4000");
    wait_stage_text(
        &core,
        &host_id,
        &agent_id,
        "STREAMING=SLOW_CANCEL",
        Duration::from_secs(10),
        "Slow turn must begin streaming before interrupt-flush",
    )
    .await;

    core.send_prompt_with_behavior(
        &host_id,
        &agent_id,
        "ECHO=FLUSH_WINNER",
        None,
        Vec::new(),
        orbit_protocol::ActiveTurnBehavior::Interrupt,
    );
    wait_stage_settled(
        &core,
        &host_id,
        &agent_id,
        "REPLY=FLUSH_WINNER",
        Duration::from_secs(12),
        "Flushed prompt must complete cleanly with REPLY=FLUSH_WINNER",
    )
    .await;

    let after_flush = core.agent_stage(&host_id, &agent_id);
    assert!(
        !after_flush.turns.iter().any(|t| turn_reply_texts(t)
            .iter()
            .any(|s| s.contains("REPLY=SLOW_CANCEL"))),
        "Interrupted SLOW_CANCEL turn must not emit REPLY=SLOW_CANCEL"
    );

    // Turn 4: subsequent turn after interrupt-flush must align 1:1 (zero off-by-one shift!)
    core.send_prompt(&host_id, &agent_id, "ECHO=POST_FLUSH_FINAL");
    wait_stage_settled(
        &core,
        &host_id,
        &agent_id,
        "REPLY=POST_FLUSH_FINAL",
        Duration::from_secs(10),
        "Final turn must complete with REPLY=POST_FLUSH_FINAL",
    )
    .await;

    let final_stage = core.agent_stage(&host_id, &agent_id);
    let last_turn = final_stage.turns.last().expect("final turn");
    assert!(
        turn_user_prompt_text(last_turn).contains("ECHO=POST_FLUSH_FINAL"),
        "Final turn user prompt must be ECHO=POST_FLUSH_FINAL, got {:?}",
        turn_user_prompt_text(last_turn)
    );
    let last_replies = turn_reply_texts(last_turn);
    assert!(
        last_replies
            .iter()
            .any(|s| s.contains("REPLY=POST_FLUSH_FINAL")),
        "Final turn reply must contain REPLY=POST_FLUSH_FINAL without 1-turn lag, got {:?}",
        last_replies
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 2: Codex Multi-Turn Steer & Interrupt (No Off-By-One)
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_02_codex_no_off_by_one_on_multi_turn_steer_and_interrupt() {
    ensure_mock_codex_installed();
    let home = new_temp_dir("p2_h");
    let work = new_temp_dir("p2_w");

    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c2.db").await;

    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Codex,
        SessionMode::AcceptEdits,
        "ECHO=CODEX_1",
        None,
    );
    let agent_id = wait_first_real_agent_idle(
        &core,
        &host_id,
        Duration::from_secs(12),
        "Codex Turn 1 must finish idle",
    )
    .await;
    wait_stage_settled(
        &core,
        &host_id,
        &agent_id,
        "REPLY=CODEX_1",
        Duration::from_secs(8),
        "Codex Turn 1 must reply with REPLY=CODEX_1",
    )
    .await;

    // Slow turn -> steer active turn mid-flight
    core.send_prompt(&host_id, &agent_id, "ECHO=CODEX_STEER_BASE SLEEP_MS=2000");
    wait_stage_text(
        &core,
        &host_id,
        &agent_id,
        "STREAMING=CODEX_STEER_BASE",
        Duration::from_secs(10),
        "Codex slow steer base turn must start streaming",
    )
    .await;
    core.send_prompt_with_behavior(
        &host_id,
        &agent_id,
        "ECHO=CODEX_STEERED",
        None,
        Vec::new(),
        orbit_protocol::ActiveTurnBehavior::Steer,
    );
    wait_stage_settled(
        &core,
        &host_id,
        &agent_id,
        "REPLY=CODEX_STEER_BASE+CODEX_STEERED",
        Duration::from_secs(10),
        "Steered Codex turn must incorporate CODEX_STEERED and settle idle",
    )
    .await;

    // Each steer starts a new visible segment of the SAME Codex turn. Check placement,
    // not just the presence of the reply somewhere in the conversation.
    core.send_prompt(
        &host_id,
        &agent_id,
        "ECHO=BASE STEER_PROGRESS=1 SLEEP_MS=3000",
    );
    for (previous, next) in [("BASE", "FIRST"), ("FIRST", "CORRECTION")] {
        wait_stage_text(
            &core,
            &host_id,
            &agent_id,
            &format!("STREAMING={previous}"),
            Duration::from_secs(10),
            "Codex must stream progress before the next steer",
        )
        .await;
        let stage = core.agent_stage(&host_id, &agent_id);
        let tail = stage.turns.last().expect("current Codex prompt");
        assert!(turn_user_prompt_text(tail).contains(&format!("ECHO={previous}")));
        assert_eq!(turn_reply_texts(tail), [format!("STREAMING={previous}")]);
        core.send_prompt_with_behavior(
            &host_id,
            &agent_id,
            &format!("ECHO={next}"),
            None,
            Vec::new(),
            orbit_protocol::ActiveTurnBehavior::Steer,
        );
    }
    let answer = "REPLY=BASE+FIRST+CORRECTION";
    wait_stage_settled(
        &core,
        &host_id,
        &agent_id,
        answer,
        Duration::from_secs(10),
        "Both steers must reach the original Codex turn",
    )
    .await;
    let steered = core.agent_stage(&host_id, &agent_id);
    let mut tail = steered.turns.iter().rev();
    let correction = tail.next().expect("correction");
    assert_eq!(turn_user_prompt_text(correction), "ECHO=CORRECTION");
    assert_eq!(turn_reply_texts(correction), [answer]);
    assert_eq!(
        turn_reply_texts(tail.next().expect("first steer")),
        ["STREAMING=FIRST"]
    );
    assert_eq!(
        turn_reply_texts(tail.next().expect("original prompt")),
        ["STREAMING=BASE"]
    );

    // Slow turn -> interrupt replacement
    core.send_prompt(&host_id, &agent_id, "ECHO=CODEX_SLOW SLEEP_MS=4000");
    wait_stage_text(
        &core,
        &host_id,
        &agent_id,
        "STREAMING=CODEX_SLOW",
        Duration::from_secs(10),
        "Codex slow turn must start streaming before interrupt",
    )
    .await;
    core.send_prompt_with_behavior(
        &host_id,
        &agent_id,
        "ECHO=CODEX_REPLACE",
        None,
        Vec::new(),
        orbit_protocol::ActiveTurnBehavior::Interrupt,
    );
    wait_stage_settled(
        &core,
        &host_id,
        &agent_id,
        "REPLY=CODEX_REPLACE",
        Duration::from_secs(12),
        "Interrupt replacement turn must finish with REPLY=CODEX_REPLACE",
    )
    .await;
    assert!(
        !stage_has_text(&core, &host_id, &agent_id, "REPLY=CODEX_SLOW"),
        "Interrupted Codex slow turn must not finish with REPLY=CODEX_SLOW"
    );

    // Final turn after steer + interrupt must align 1:1
    core.send_prompt(&host_id, &agent_id, "ECHO=CODEX_AFTER");
    wait_stage_settled(
        &core,
        &host_id,
        &agent_id,
        "REPLY=CODEX_AFTER",
        Duration::from_secs(10),
        "Post-interrupt Codex turn must finish with REPLY=CODEX_AFTER",
    )
    .await;

    let final_stage = core.agent_stage(&host_id, &agent_id);
    let last_turn = final_stage.turns.last().expect("final codex turn");
    assert!(
        turn_user_prompt_text(last_turn).contains("ECHO=CODEX_AFTER"),
        "Final turn prompt must be ECHO=CODEX_AFTER"
    );
    let last_replies = turn_reply_texts(last_turn);
    assert!(
        last_replies.iter().any(|s| s.contains("REPLY=CODEX_AFTER")),
        "Final turn reply must match ECHO=CODEX_AFTER without lag, got {:?}",
        last_replies
    );

    drop_core(core).await;
    drop(rt);
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_02_codex_native_subagent_visible_during_and_after_parent_turn() {
    ensure_mock_codex_installed();
    let home = new_temp_dir("p2_sub");
    let work = new_temp_dir("p2_work");
    let (_addr, _rt, core, host) = start_daemon_and_core(&home, "client.db").await;
    core.create_agent(
        &host,
        &work.to_string_lossy(),
        ProviderKind::Codex,
        SessionMode::AcceptEdits,
        "ECHO=PARENT NATIVE_REVIEW=1",
        None,
    );
    let parent = wait_real_agent_by_provider(
        &core,
        &host,
        ProviderKind::Codex,
        false,
        true,
        Duration::from_secs(12),
        "Codex parent",
    )
    .await;
    let child = "native_review";
    assert_wait_sync(
        Duration::from_secs(8),
        || {
            let stage = core.agent_stage(&host, &parent);
            matches!(stage.insights.subagents.as_slice(), [entry]
                if entry.provider_subagent_id.as_deref() == Some(child)
                    && entry.child_agent_id.is_none()
                    && entry.status == ToolCallStatus::Running)
        },
        "Codex activity must open a single native card while the parent is running",
    )
    .await;
    core.open_provider_subagent_timeline(&host, &parent, child);
    std::fs::write(work.join("finish-review"), "").expect("release review");
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            stage_settled_with_text(&core, &host, &parent, "REPLY=PARENT")
                && matches!(core.agent_stage(&host, &parent).insights.subagents.as_slice(), [entry]
                    if entry.provider_subagent_id.as_deref() == Some(child)
                        && entry.status == ToolCallStatus::Completed)
                && core
                    .provider_subagent_turns(&host, &parent, child, None)
                    .iter()
                    .any(|turn| {
                        turn_user_prompt_text(turn) == "Review the patch"
                            && turn_reply_texts(turn) == ["REVIEW_RESULT"]
                    })
        },
        "Codex must expose the activity-only child's result in its own timeline",
    )
    .await;
    assert!(!stage_has_text(&core, &host, &parent, "REVIEW_RESULT"));

    // V2 can also announce a thread by ancestry alone. A child failure must
    // leave the parent running even if both threads use the same message ID.
    core.send_prompt(&host, &parent, "ECHO=AFTER_CHILD NATIVE_STREAM=1");
    core.open_provider_subagent_timeline(&host, &parent, "native_stream");
    assert_wait_sync(
        Duration::from_secs(8),
        || {
            find_agent_card(&core, &host, &parent).is_some_and(|a| a.is_running)
                && core.agent_stage(&host, &parent).insights.subagents.iter().any(|s|
                    s.provider_subagent_id.as_deref() == Some("native_stream")
                        && s.status == ToolCallStatus::Failed)
                && matches!(core.provider_subagent_timeline(&host, &parent, "native_stream").as_slice(),
                    [ev] if matches!(&ev.payload, TimelinePayload::AssistantMessage {
                        text, streaming: false, ..
                    } if text == "CHILD_ONLY"))
        },
        "a failed child should have one finalized message while its parent is still running",
    ).await;
    std::fs::write(work.join("finish-parent"), "").expect("release parent");
    wait_stage_settled(
        &core,
        &host,
        &parent,
        "REPLY=AFTER_CHILD",
        Duration::from_secs(8),
        "parent reply",
    )
    .await;
    assert!(!stage_has_text(&core, &host, &parent, "CHILD_ONLY"));
    drop_core(core).await;
}

// ============================================================================
// PITFALL 3: Tail-First Stage Pagination + FetchTimelineBefore + Lazy Diff
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_03_tail_first_pagination_fetch_before_and_lazy_tool_diff() {
    let home = new_temp_dir("p3_h");
    let (_addr, rt, uri) = spawn_daemon_with_uri(&home, None).await;

    let ws_id = "ws_pag_1";
    let agent_id = "ag_pag_1";
    let cwd = home.to_string_lossy().to_string();
    rt.store
        .upsert_workspace(&make_seed_workspace(ws_id, &cwd, "Pagination Repo"))
        .expect("upsert ws");
    rt.store
        .upsert_agent(&make_seed_agent(agent_id, ws_id, &cwd, "Big Session"), None)
        .expect("upsert agent");

    let mut big_diff = String::from(
        "diff --git a/src/big.rs b/src/big.rs\n--- a/src/big.rs\n+++ b/src/big.rs\n@@ -1,0 +1,500 @@\n",
    );
    for line_no in 1..=500 {
        big_diff.push_str(&format!(
            "+pub fn big_fn_{line_no}() -> usize {{ {line_no} }}\n"
        ));
    }

    let mut diff_seq = 0_u64;
    for turn_no in 1..=210_u32 {
        rt.store
            .append_timeline_event(
                agent_id,
                1,
                Some(&format!("t_{turn_no}")),
                TimelinePayload::UserPrompt {
                    message_id: format!("u_{turn_no}"),
                    text: format!("PROMPT_{turn_no}"),
                    badges: Vec::new(),
                },
            )
            .expect("append prompt");
        if turn_no == 209 {
            let ev = rt
                .store
                .append_timeline_event(
                    agent_id,
                    1,
                    Some("t_209"),
                    TimelinePayload::ToolCall {
                        call_id: "tc_diff_209".into(),
                        status: ToolCallStatus::Completed,
                        detail: ToolCallDetail::FileEdit {
                            path: "src/big.rs".into(),
                            unified_diff: Some(big_diff.clone()),
                        },
                        background_task: None,
                    },
                )
                .expect("append tool diff");
            diff_seq = ev.seq;
        }
        rt.store
            .append_timeline_event(
                agent_id,
                1,
                Some(&format!("t_{turn_no}")),
                TimelinePayload::AssistantMessage {
                    item_id: format!("a_{turn_no}"),
                    text: format!("ANSWER_{turn_no}"),
                    streaming: false,
                },
            )
            .expect("append answer");
    }
    assert!(diff_seq > 0, "diff_seq must be recorded");

    let (core, host_id) = open_and_connect_core(home.join("c3.db"), uri).await;
    core.open_agent_timeline(&host_id, agent_id);
    let mk_req = || AgentStageDeltaRequest {
        host_id: host_id.clone(),
        agent_id: agent_id.into(),
        since_revision: 0,
        since_aux_revision: None,
        turn_limit: Some(40),
        since_window_start_turn_index: None,
        ..Default::default()
    };
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let d = core.agent_stage_delta_by_request(&mk_req());
            d.latest_seq >= 421 && !d.changed_turns.is_empty()
        },
        "Initial tail catchup must load tail turns with latest_seq >= 421",
    )
    .await;

    let initial_delta = core.agent_stage_delta_by_request(&mk_req());
    assert!(initial_delta.changed_turns.len() <= 40);
    assert!(initial_delta.has_older_turns);
    assert!(initial_delta.has_older_history);
    assert!(initial_delta.oldest_loaded_seq > 1);
    let last_turn = initial_delta.changed_turns.last().expect("tail turn");
    assert!(turn_user_prompt_text(last_turn).contains("PROMPT_210"));
    assert!(
        turn_reply_texts(last_turn)
            .iter()
            .any(|s| s.contains("ANSWER_210"))
    );

    let opts_delta = core.agent_stage_delta_with_options(&host_id, agent_id, 0, None, Some(40));
    assert!(opts_delta.has_older_history);

    let diffs = core.get_tool_call_diff(&host_id, agent_id, diff_seq);
    assert!(!diffs.is_empty());
    assert!(diffs[0].additions >= 500 || diffs.iter().map(|d| d.lines.len()).sum::<usize>() >= 400);

    let mut prev_oldest = initial_delta.oldest_loaded_seq;
    for _ in 0..10 {
        if prev_oldest <= 1 || !core.load_older_agent_timeline(&host_id, agent_id, 150) {
            break;
        }
        assert_wait_sync(
            Duration::from_secs(8),
            || {
                let d = core.agent_stage_delta_with_options(&host_id, agent_id, 0, None, Some(40));
                d.oldest_loaded_seq > 0 && d.oldest_loaded_seq < prev_oldest
            },
            &format!("FetchTimelineBefore must lower oldest_loaded_seq below {prev_oldest}"),
        )
        .await;
        prev_oldest = core
            .agent_stage_delta_with_options(&host_id, agent_id, 0, None, Some(40))
            .oldest_loaded_seq;
    }

    let full_delta = core.agent_stage_delta_with_options(&host_id, agent_id, 0, None, None);
    assert_eq!(full_delta.oldest_loaded_seq, 1);
    assert!(!full_delta.has_older_history);

    let full_stage = core.agent_stage(&host_id, agent_id);
    assert_eq!(full_stage.turns.len(), 210);
    for (idx, turn) in full_stage.turns.iter().enumerate() {
        assert_eq!(turn_user_prompt_text(turn), format!("PROMPT_{}", idx + 1));
        if idx > 0 {
            assert!(turn.anchor_seq > full_stage.turns[idx - 1].anchor_seq);
        }
    }

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 4: Off-LAN Relay Propagation & Fleet ConfigureHostRelay
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_04_off_lan_relay_propagation_and_fleet_configure_host_relay() {
    let tmp_root = new_temp_dir("p4_r");
    let home_a = tmp_root.join("ha");
    let home_b = tmp_root.join("hb");
    std::fs::create_dir_all(&home_a).expect("mkdir ha");
    std::fs::create_dir_all(&home_b).expect("mkdir hb");

    let pubkey_a = DaemonRuntime::bootstrap(&home_a)
        .await
        .expect("boot a")
        .keypair
        .public_key_b64
        .clone();
    let pubkey_b = DaemonRuntime::bootstrap(&home_b)
        .await
        .expect("boot b")
        .keypair
        .public_key_b64
        .clone();
    let (relay_url, relay_handle) = start_allowlisted_relay(&[pubkey_a, pubkey_b]).await;

    let (addr_a, rt_a) = spawn_embedded_daemon(home_a.clone(), None)
        .await
        .expect("spawn daemon a");
    let (addr_b, rt_b) = spawn_embedded_daemon(home_b.clone(), None)
        .await
        .expect("spawn daemon b");
    assert!(rt_a.effective_host_info().await.relay_url.is_none());
    assert!(rt_b.effective_host_info().await.relay_url.is_none());

    let core1 = open_core(tmp_root.join("c1.db")).await;
    let hid_a = core1
        .pair_host(&direct_pairing_uri(&rt_a, addr_a, None))
        .expect("pair a")
        .host_id;
    let hid_b = core1
        .pair_host(&direct_pairing_uri(&rt_b, addr_b, None))
        .expect("pair b")
        .host_id;

    assert_wait_sync(
        Duration::from_secs(10),
        || {
            core1
                .host_detail(&hid_a)
                .is_some_and(|d| d.host.connection_state == HostConnectionState::OnlineDirect)
                && core1
                    .host_detail(&hid_b)
                    .is_some_and(|d| d.host.connection_state == HostConnectionState::OnlineDirect)
        },
        "Desktop core1 must connect directly to both daemons",
    )
    .await;

    assert_eq!(
        core1
            .apply_relay_to_fleet(&relay_url)
            .expect("apply_relay_to_fleet"),
        2
    );

    assert_wait(
        Duration::from_secs(10),
        || async {
            rt_a.effective_host_info().await.relay_url.as_deref() == Some(relay_url.as_str())
                && rt_b.effective_host_info().await.relay_url.as_deref() == Some(relay_url.as_str())
        },
        "Both daemons must receive ConfigureHostRelay and expose effective_host_info().relay_url",
    )
    .await;

    assert_wait(
        Duration::from_secs(8),
        || async {
            connect_via_relay(
                &relay_url,
                &rt_a.keypair.public_key_b64,
                &rt_a.pairing_secret,
                None,
            )
            .await
            .is_ok()
                && connect_via_relay(
                    &relay_url,
                    &rt_b.keypair.public_key_b64,
                    &rt_b.pairing_secret,
                    None,
                )
                .await
                .is_ok()
        },
        "Both daemons must finish outbound registration on relay",
    )
    .await;

    let core2 = open_core(tmp_root.join("c2.db")).await;
    let mob_uri_a = rt_a
        .build_pairing_offer(vec!["ws://127.0.0.1:1/ws".into()], Some(relay_url.clone()))
        .expect("mob offer a")
        .to_qr_uri()
        .expect("mob uri a");
    let mob_uri_b = rt_b
        .build_pairing_offer(vec!["ws://127.0.0.1:1/ws".into()], Some(relay_url.clone()))
        .expect("mob offer b")
        .to_qr_uri()
        .expect("mob uri b");
    let mob_ha = core2.pair_host(&mob_uri_a).expect("mob pair a").host_id;
    let mob_hb = core2.pair_host(&mob_uri_b).expect("mob pair b").host_id;

    assert_wait_sync(
        Duration::from_secs(12),
        || {
            core2
                .host_detail(&mob_ha)
                .is_some_and(|d| d.host.connection_state == HostConnectionState::OnlineRelay)
                && core2
                    .host_detail(&mob_hb)
                    .is_some_and(|d| d.host.connection_state == HostConnectionState::OnlineRelay)
        },
        "Off-LAN client must reach both fleet hosts over OnlineRelay",
    )
    .await;

    let core3 = open_core(tmp_root.join("c3.db")).await;
    let w_ha = core3
        .pair_host(&direct_pairing_uri(&rt_a, addr_a, None))
        .expect("pair c3")
        .host_id;
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            core3.host_detail(&w_ha).is_some_and(|d| {
                d.host.connection_state == HostConnectionState::OnlineDirect
                    && d.host.relay_url.as_deref() == Some(relay_url.as_str())
            })
        },
        "Client pairing directly without relay_url must auto-adopt host's relay_url from Welcome",
    )
    .await;

    drop_core(core1).await;
    drop_core(core2).await;
    drop_core(core3).await;
    drop((rt_a, rt_b));
    relay_handle.abort();
}

// ============================================================================
// PITFALL 5: Mission Workspace Worktree Isolation & Historical Handle Alias
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_05_mission_workspace_parallel_worktree_isolation_and_handle_alias() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("p5_h");
    let repo = new_temp_dir("p5_repo");
    init_git_repo(&repo);

    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c5.db").await;

    let repo_s = repo.to_string_lossy().to_string();
    let mut alpha_req = app_create_agent_req(
        &host_id,
        &repo_s,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "[MOCK:FORK_WORKTREE]",
    );
    alpha_req.handle = Some("alpha".into());
    core.create_agent_with_profile(alpha_req, None);

    assert_wait_sync(
        Duration::from_secs(20),
        || {
            let Some(d) = core.host_detail(&host_id) else {
                return false;
            };
            let alpha = d.agents.iter().find(|a| !a.agent_id.starts_with("opt_") && a.handle.as_deref() == Some("alpha"));
            let beta = d.agents.iter().find(|a| !a.agent_id.starts_with("opt_") && a.handle.as_deref() == Some("beta"));
            matches!((alpha, beta), (Some(a), Some(b)) if !a.is_running && !b.is_running && a.latest_seq > 0 && b.latest_seq > 0 && a.workspace_id == b.workspace_id)
        },
        "@alpha and worktree-isolated @beta must both finish in the same Mission Workspace",
    )
    .await;

    let detail = core.host_detail(&host_id).expect("detail");
    let alpha = detail
        .agents
        .iter()
        .find(|a| a.handle.as_deref() == Some("alpha"))
        .expect("alpha");
    let beta = detail
        .agents
        .iter()
        .find(|a| a.handle.as_deref() == Some("beta"))
        .expect("beta");
    assert_eq!(alpha.workspace_id, beta.workspace_id);
    assert_ne!(
        alpha.cwd, beta.cwd,
        "@beta spawned with worktree=true must run in an isolated checkout directory"
    );
    let alpha_id = alpha.agent_id.clone();
    let beta_id = beta.agent_id.clone();

    core.open_agent_timeline(&host_id, &alpha_id);
    core.open_agent_timeline(&host_id, &beta_id);

    core.send_prompt(&host_id, &alpha_id, "[MOCK:CHECK_PEERS]");
    wait_stage_settled(
        &core,
        &host_id,
        &alpha_id,
        "SHARED_COUNT=0 BETA_ISOLATED=True",
        Duration::from_secs(12),
        "workspace_peers must report zero shared_checkout_peers and BETA_ISOLATED=True",
    )
    .await;

    core.update_agent_with_handle(
        &host_id,
        &beta_id,
        None,
        None,
        None,
        None,
        None,
        Some("beta-renamed".into()),
    );
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            rt.store.get_agent(&beta_id).ok().flatten().is_some_and(|a| {
                a.handle.as_deref() == Some("beta-renamed")
                    && a.labels
                        .get(orbit_store::LABEL_HANDLE_ALIASES)
                        .is_some_and(|raw| raw.split(',').any(|x| x.trim() == "beta"))
            })
        },
        "Updating handle via UpdateAgent must persist `beta-renamed` and preserve old handle `beta` in orbit.handle_aliases",
    )
    .await;

    core.send_prompt(
        &host_id,
        &alpha_id,
        "[MOCK:MSG_PEER] TARGET=beta TEXT=ECHO=ALIAS_PING",
    );
    wait_stage_settled(
        &core,
        &host_id,
        &alpha_id,
        "MSG_OK=True RESOLVED_VIA_ALIAS=True",
        Duration::from_secs(15),
        "message_peer with legacy handle `@beta` must succeed and report resolved_via_alias=true",
    )
    .await;
    wait_stage_settled(
        &core,
        &host_id,
        &beta_id,
        "REPLY=ALIAS_PING",
        Duration::from_secs(20),
        "@beta-renamed must receive the peer message via historical handle alias and reply with REPLY=ALIAS_PING",
    )
    .await;

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 6: Cross-Turn Late Assistant Finalization Dedup Over WS
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_06_late_assistant_finalization_cross_turn_dedup_over_ws() {
    let home = new_temp_dir("p6_h");
    let (_addr, rt, uri) = spawn_daemon_with_uri(&home, None).await;

    let ws_id = "ws_dedup_1";
    let agent_id = "ag_dedup_1";
    let cwd = home.to_string_lossy().to_string();
    rt.store
        .upsert_workspace(&make_seed_workspace(ws_id, &cwd, "Dedup Repo"))
        .expect("upsert ws");
    rt.store
        .upsert_agent(
            &make_seed_agent(agent_id, ws_id, &cwd, "Dedup Session"),
            None,
        )
        .expect("upsert agent");

    let (core1, host_id) = open_and_connect_core(home.join("c6_1.db"), uri.clone()).await;
    core1.open_agent_timeline(&host_id, agent_id);

    let ev_u1 = rt
        .store
        .append_timeline_event(
            agent_id,
            1,
            Some("t1"),
            TimelinePayload::UserPrompt {
                message_id: "u1".into(),
                text: "Question 1".into(),
                badges: Vec::new(),
            },
        )
        .expect("append u1");
    let _ = rt
        .orchestrator
        .broadcast_tx
        .send(DaemonBroadcast::TimelineLive(ev_u1.into()));

    let ev_m1_partial = rt
        .store
        .append_timeline_event(
            agent_id,
            1,
            Some("t1"),
            TimelinePayload::AssistantMessage {
                item_id: "m1".into(),
                text: "Answer 1 partial".into(),
                streaming: true,
            },
        )
        .expect("append m1 partial");
    let m1_seq = ev_m1_partial.seq;
    let _ = rt
        .orchestrator
        .broadcast_tx
        .send(DaemonBroadcast::TimelineLive(ev_m1_partial.into()));

    wait_stage_text(
        &core1,
        &host_id,
        agent_id,
        "Answer 1 partial",
        Duration::from_secs(8),
        "core1 must observe live Turn 1 partial streaming message",
    )
    .await;

    let ev_u2 = rt
        .store
        .append_timeline_event(
            agent_id,
            1,
            Some("t2"),
            TimelinePayload::UserPrompt {
                message_id: "u2".into(),
                text: "Question 2".into(),
                badges: Vec::new(),
            },
        )
        .expect("append u2");
    let _ = rt
        .orchestrator
        .broadcast_tx
        .send(DaemonBroadcast::TimelineLive(ev_u2.into()));

    let (ev_m1_final, mutated) = rt
        .store
        .append_timeline_event_deduped(
            agent_id,
            1,
            Some("t1"),
            TimelinePayload::AssistantMessage {
                item_id: "m1".into(),
                text: "Answer 1 final".into(),
                streaming: false,
            },
        )
        .expect("late finalization m1");
    assert!(mutated);
    assert_eq!(ev_m1_final.seq, m1_seq);
    let _ = rt
        .orchestrator
        .broadcast_tx
        .send(DaemonBroadcast::TimelineLive(ev_m1_final.into()));

    let ev_m2_final = rt
        .store
        .append_timeline_event(
            agent_id,
            1,
            Some("t2"),
            TimelinePayload::AssistantMessage {
                item_id: "m2".into(),
                text: "Answer 2 final".into(),
                streaming: false,
            },
        )
        .expect("append m2 final");
    let _ = rt
        .orchestrator
        .broadcast_tx
        .send(DaemonBroadcast::TimelineLive(ev_m2_final.into()));

    assert_wait_sync(
        Duration::from_secs(8),
        || {
            let st = core1.agent_stage(&host_id, agent_id);
            st.turns.len() == 2
                && turn_reply_texts(&st.turns[0])
                    .iter()
                    .any(|s| s == "Answer 1 final")
                && turn_reply_texts(&st.turns[1])
                    .iter()
                    .any(|s| s == "Answer 2 final")
        },
        "Live core1 must keep Answer 1 final inside Turn 1 and Answer 2 final inside Turn 2",
    )
    .await;

    let (core2, host_id2) = open_and_connect_core(home.join("c6_2.db"), uri).await;
    core2.open_agent_timeline(&host_id2, agent_id);
    wait_stage_text(
        &core2,
        &host_id2,
        agent_id,
        "Answer 2 final",
        Duration::from_secs(8),
        "Fresh core2 catchup must load both turns",
    )
    .await;

    for (label, st) in [
        ("core1", core1.agent_stage(&host_id, agent_id)),
        ("core2", core2.agent_stage(&host_id2, agent_id)),
    ] {
        assert_eq!(st.turns.len(), 2, "{label} must have exactly 2 turns");
        assert_eq!(turn_user_prompt_text(&st.turns[0]), "Question 1");
        assert_eq!(turn_user_prompt_text(&st.turns[1]), "Question 2");
        assert!(
            turn_reply_texts(&st.turns[0])
                .iter()
                .any(|s| s == "Answer 1 final")
        );
        let t2 = turn_reply_texts(&st.turns[1]);
        assert!(
            t2.iter().any(|s| s == "Answer 2 final") && !t2.iter().any(|s| s.contains("Answer 1"))
        );
        assert_eq!(
            st.turns[0].turn_diffs.len() + st.turns[1].turn_diffs.len(),
            0
        );
    }

    drop_core(core1).await;
    drop_core(core2).await;
    drop(rt);
}

#[cfg(unix)]
fn is_non_zombie_pid_alive(pid: u32) -> bool {
    if pid <= 1 {
        return false;
    }
    #[cfg(target_os = "linux")]
    {
        let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else {
            return false;
        };
        let Some(rparen) = stat.rfind(')') else {
            return false;
        };
        let state = stat[rparen + 1..].trim_start().chars().next();
        !matches!(state, None | Some('Z') | Some('X'))
    }
    #[cfg(all(unix, not(target_os = "linux")))]
    {
        let Ok(out) = std::process::Command::new("ps")
            .args(["-p", &pid.to_string(), "-o", "state="])
            .output()
        else {
            return false;
        };
        if !out.status.success() {
            return false;
        }
        let state = String::from_utf8_lossy(&out.stdout);
        let trimmed = state.trim();
        !trimmed.is_empty() && !trimmed.starts_with('Z') && !trimmed.starts_with('X')
    }
}

#[cfg(unix)]
fn list_shim_pid_files(shims_dir: &Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(shims_dir) else {
        return Vec::new();
    };
    let mut files: Vec<PathBuf> = entries
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| path.extension().and_then(|ext| ext.to_str()) == Some("pid"))
        .collect();
    files.sort();
    files
}

#[cfg(unix)]
fn parse_shim_pid_record(pid_path: &Path) -> Option<(u32, Option<u32>)> {
    let raw = std::fs::read_to_string(pid_path).ok()?;
    let val: serde_json::Value = serde_json::from_str(&raw).ok()?;
    let shim_pid = u32::try_from(val.get("shim_pid")?.as_u64()?).ok()?;
    let child_pid = val
        .get("child_pid")
        .and_then(|v| v.as_u64())
        .and_then(|n| u32::try_from(n).ok());
    Some((shim_pid, child_pid))
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_07_archive_agent_terminates_only_target_shim_pgid_without_signaling_siblings() {
    ensure_mock_claude_installed();

    let home = new_temp_dir("p7_h");
    let work = home.join("work");
    std::fs::create_dir_all(&work).expect("create work dir");
    let shims_dir = home.join("shims");

    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c7.db").await;

    // 1. Spawn Agent A and wait until its shim .pid file and initial turn settle.
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "ECHO=AGENT_A",
        None,
    );
    assert_wait_sync(
        Duration::from_secs(20),
        || {
            let agents_ready = core.host_detail(&host_id).is_some_and(|d| {
                let real: Vec<_> = d
                    .agents
                    .iter()
                    .filter(|a| !a.agent_id.starts_with("opt_"))
                    .collect();
                real.len() == 1 && real[0].latest_seq > 0 && !real[0].is_running
            });
            agents_ready && list_shim_pid_files(&shims_dir).len() == 1
        },
        "Agent A should spawn, write its shim .pid, and finish initial turn",
    )
    .await;

    let agent_a_id = core
        .host_detail(&host_id)
        .expect("host detail after A")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_"))
        .expect("agent A")
        .agent_id;
    let a_pid_path = list_shim_pid_files(&shims_dir)
        .into_iter()
        .next()
        .expect("agent A .pid path");
    let a_sock_path = a_pid_path.with_extension("sock");
    let (a_shim_pid, a_child_pid) =
        parse_shim_pid_record(&a_pid_path).expect("parse agent A shim pid record");
    assert!(a_shim_pid > 1);

    // 2. Spawn Agent B and wait until its distinct shim .pid file and initial turn settle.
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "ECHO=AGENT_B",
        None,
    );
    assert_wait_sync(
        Duration::from_secs(20),
        || {
            let agents_ready = core.host_detail(&host_id).is_some_and(|d| {
                let real: Vec<_> = d
                    .agents
                    .iter()
                    .filter(|a| !a.agent_id.starts_with("opt_"))
                    .collect();
                real.len() == 2 && real.iter().all(|a| a.latest_seq > 0 && !a.is_running)
            });
            agents_ready && list_shim_pid_files(&shims_dir).len() == 2
        },
        "Agent B should spawn, write its distinct shim .pid, and finish initial turn",
    )
    .await;

    let agent_b_id = core
        .host_detail(&host_id)
        .expect("host detail after B")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.agent_id != agent_a_id)
        .expect("agent B")
        .agent_id;
    let b_pid_path = list_shim_pid_files(&shims_dir)
        .into_iter()
        .find(|p| p != &a_pid_path)
        .expect("agent B .pid path");
    let b_sock_path = b_pid_path.with_extension("sock");
    let (b_shim_pid, b_child_pid) =
        parse_shim_pid_record(&b_pid_path).expect("parse agent B shim pid record");
    assert!(b_shim_pid > 1 && a_shim_pid != b_shim_pid);

    // 3. Spawn an independent sibling canary in its own PGID to guard against kill(-1, SIGTERM).
    let mut canary = tokio::process::Command::new("sleep")
        .arg("30")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .process_group(0)
        .spawn()
        .expect("spawn external sibling canary");

    // 4. Archive Agent A and verify ONLY Agent A's shim/PGID terminates.
    core.archive_agent(&host_id, &agent_a_id);
    let a_archived_and_dead = wait_until(Duration::from_secs(15), || async {
        let archived = rt
            .store
            .get_agent(&agent_a_id)
            .ok()
            .flatten()
            .is_some_and(|a| a.archived_at.is_some());
        if !archived
            || a_pid_path.exists()
            || orbit_shim::probe_existing_shim(&a_sock_path).await
            || is_non_zombie_pid_alive(a_shim_pid)
        {
            return false;
        }
        a_child_pid.is_none_or(|p| p <= 1 || !is_non_zombie_pid_alive(p))
    })
    .await;

    let canary_status = canary.try_wait();
    let _ = canary.kill().await;
    let _ = canary.wait().await;

    assert!(
        a_archived_and_dead,
        "Agent A ({agent_a_id}) should be archived with dead shim {a_shim_pid}"
    );
    assert!(
        matches!(canary_status, Ok(None)),
        "external sibling canary must remain running, got {canary_status:?}"
    );

    // 5. Verify Agent B's shim + provider remain intact and functional.
    assert!(b_pid_path.exists());
    assert!(orbit_shim::probe_existing_shim(&b_sock_path).await);
    assert!(is_non_zombie_pid_alive(b_shim_pid));
    if let Some(cpid) = b_child_pid {
        assert!(is_non_zombie_pid_alive(cpid));
    }

    core.open_agent_timeline(&host_id, &agent_b_id);
    core.send_prompt(&host_id, &agent_b_id, "ECHO=STILL_ALIVE");
    wait_stage_settled(
        &core,
        &host_id,
        &agent_b_id,
        "REPLY=STILL_ALIVE",
        Duration::from_secs(15),
        "Agent B should still process prompts cleanly after Agent A is archived",
    )
    .await;

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 8: Multi-Agent Non-Interrupting Delivery, Stall Telemetry & Preemption
// ============================================================================
#[cfg(unix)]
fn collect_stage_agent_messages(
    stage: &orbit_client_core::stage::AgentStageView,
) -> Vec<&TimelineItemView> {
    let mut out = Vec::new();
    for turn in &stage.turns {
        if let Some(item @ TimelineItemView::AgentMessage { .. }) = turn.agent_message.as_ref() {
            out.push(item);
        }
        for seg in &turn.live_segments {
            if let TurnLiveSegmentView::AgentMessage { item, .. } = seg {
                out.push(item);
            }
        }
        for item in &turn.folded_steps {
            if matches!(item, TimelineItemView::AgentMessage { .. }) {
                out.push(item);
            }
        }
    }
    out
}

#[cfg(unix)]
fn read_mock_acp_trace(trace_path: &Path) -> Vec<serde_json::Value> {
    let Ok(raw) = std::fs::read_to_string(trace_path) else {
        return Vec::new();
    };
    raw.lines()
        .filter(|line| !line.trim().is_empty())
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .collect()
}

#[cfg(unix)]
fn count_acp_cancels(trace_path: &Path) -> usize {
    read_mock_acp_trace(trace_path)
        .iter()
        .filter(|e| e.get("method").and_then(|v| v.as_str()) == Some("session/cancel"))
        .count()
}

#[cfg(unix)]
async fn wait_real_agent_by_provider(
    core: &Arc<OrbitAppCore>,
    host_id: &str,
    provider: ProviderKind,
    require_idle: bool,
    open_timeline: bool,
    timeout: Duration,
    msg: &str,
) -> String {
    assert_wait_sync(
        timeout,
        || {
            core.host_detail(host_id).is_some_and(|d| {
                d.agents.iter().any(|a| {
                    !a.agent_id.starts_with("opt_")
                        && a.provider == provider
                        && (!require_idle || (!a.is_running && a.latest_seq > 0))
                })
            })
        },
        msg,
    )
    .await;
    let agent_id = core
        .host_detail(host_id)
        .expect("host detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.provider == provider)
        .expect("provider agent card")
        .agent_id;
    if open_timeline {
        core.open_agent_timeline(host_id, &agent_id);
    }
    agent_id
}

#[cfg(unix)]
fn collect_settled_assistant_replies(
    stage: &orbit_client_core::stage::AgentStageView,
) -> Vec<(String, String)> {
    stage
        .turns
        .iter()
        .flat_map(|t| t.live_segments.iter())
        .filter_map(|seg| match seg {
            TurnLiveSegmentView::AssistantMessage {
                item:
                    TimelineItemView::AssistantMessage {
                        item_id,
                        text,
                        streaming,
                        ..
                    },
                ..
            } => {
                assert!(
                    !*streaming,
                    "all finalized segments must have streaming: false"
                );
                Some((item_id.clone(), text.clone()))
            }
            _ => None,
        })
        .collect()
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_08_multi_agent_non_interrupting_delivery_and_stall_recovery() {
    ensure_mock_antigravity_installed();
    ensure_mock_codex_installed();
    ensure_mock_claude_installed();

    let home = new_temp_dir("p8_h");
    let work = new_temp_dir("p8_w");
    let trace_path = work.join(".mock_acp_trace.jsonl");
    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c8.db").await;

    // Spawn Antigravity parent & wait until idle.
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Antigravity,
        SessionMode::AcceptEdits,
        "ECHO=PARENT_BOOT",
        None,
    );
    let parent_id = wait_real_agent_by_provider(
        &core,
        &host_id,
        ProviderKind::Antigravity,
        true,
        true,
        Duration::from_secs(15),
        "Antigravity parent must boot and finish initial turn",
    )
    .await;
    wait_stage_settled(
        &core,
        &host_id,
        &parent_id,
        "REPLY=PARENT_BOOT",
        Duration::from_secs(8),
        "Parent boot turn should render REPLY=PARENT_BOOT",
    )
    .await;

    // Verify Scenario B baseline invariant on settled turn: latest_visible_progress_ms == latest_activity_ms.
    let boot_stage = core.agent_stage(&host_id, &parent_id);
    let boot_turn = boot_stage.turns.last().expect("boot turn present");
    assert!(boot_turn.latest_activity_ms.is_some());
    assert_eq!(
        boot_turn.latest_visible_progress_ms, boot_turn.latest_activity_ms,
        "settled reply turn must keep latest_visible_progress_ms equal to latest_activity_ms"
    );

    // Spawn Claude peer & wait until idle.
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "ECHO=CLAUDE_BOOT",
        None,
    );
    let claude_id = wait_real_agent_by_provider(
        &core,
        &host_id,
        ProviderKind::ClaudeCode,
        true,
        false,
        Duration::from_secs(15),
        "Claude peer must boot and finish initial turn",
    )
    .await;

    // ------------------------------------------------------------------------
    // Scenario A: Non-interrupting multi-provider queueing & FIFO settlement
    // ------------------------------------------------------------------------
    let gate1 = work.join("gate1.flag");
    core.send_prompt(
        &host_id,
        &parent_id,
        &format!(
            "WAIT_FILE={} SPAWN_CODEX_PROMPT=ECHO=CODEX_NOTIFY ECHO=PARENT_T1",
            gate1.display()
        ),
    );

    // Wait for Codex child to finish AND its finish notification to coalesce & enter Queued state.
    assert_wait_sync(
        Duration::from_secs(20),
        || {
            let st = core.agent_stage(&host_id, &parent_id);
            collect_stage_agent_messages(&st).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::AgentMessage {
                        delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                        blocking_turn_id: Some(_),
                        ..
                    }
                )
            })
        },
        "Codex finish notification must enqueue as Queued while parent turn is active",
    )
    .await;

    // Now have Claude peer call MCP `send_agent_prompt` omitting `active_turn_behavior` (defaults to queue).
    core.send_prompt(
        &host_id,
        &claude_id,
        &format!("[MOCK:SEND_AGENT_PROMPT] TARGET_ID={parent_id} MSG=NOTIFY_TAG=CLAUDE_PEER"),
    );

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let st = core.agent_stage(&host_id, &parent_id);
            collect_stage_agent_messages(&st)
                .iter()
                .filter(|it| {
                    matches!(
                        it,
                        TimelineItemView::AgentMessage {
                            delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                            blocking_turn_id: Some(_),
                            ..
                        }
                    )
                })
                .count()
                >= 2
        },
        "Both Codex finish notification and Claude peer message must queue without interrupting parent",
    )
    .await;

    assert_eq!(
        count_acp_cancels(&trace_path),
        0,
        "agent notifications must trigger 0 session/cancel calls while parent is busy"
    );

    // Release gate1 -> parent finishes turn 1 and drains both queued items FIFO.
    std::fs::write(&gate1, "go").expect("write gate1");

    assert_wait_sync(
        Duration::from_secs(20),
        || {
            if !find_agent_card(&core, &host_id, &parent_id).is_some_and(|a| !a.is_running) {
                return false;
            }
            let st = core.agent_stage(&host_id, &parent_id);
            let msgs = collect_stage_agent_messages(&st);
            msgs.len() >= 2
                && msgs.iter().take(2).all(|it| {
                    matches!(
                        it,
                        TimelineItemView::AgentMessage {
                            delivery_status: Some(AgentMessageDeliveryStatus::Settled),
                            ..
                        }
                    )
                })
                && stage_has_text(&core, &host_id, &parent_id, "REPLY=CODEX_NOTIFY")
                && stage_has_text(&core, &host_id, &parent_id, "REPLY=CLAUDE_PEER")
        },
        "Both queued notifications must drain FIFO and settle cleanly after gate1 release",
    )
    .await;

    let st_after_a = core.agent_stage(&host_id, &parent_id);
    let msgs_a = collect_stage_agent_messages(&st_after_a);
    let mut dispatch_times_a = Vec::new();
    for msg in msgs_a.iter().take(2) {
        if let TimelineItemView::AgentMessage {
            queued_at_ms,
            dispatched_at_ms,
            settled_at_ms,
            ..
        } = msg
        {
            let q = queued_at_ms.expect("queued_at_ms");
            let d = dispatched_at_ms.expect("dispatched_at_ms");
            let s = settled_at_ms.expect("settled_at_ms");
            assert!(
                q <= d && d <= s,
                "timestamps must be monotonic: q={q} d={d} s={s}"
            );
            dispatch_times_a.push(d);
        }
    }
    assert!(
        dispatch_times_a[0] <= dispatch_times_a[1],
        "queued messages must dispatch in FIFO order: {dispatch_times_a:?}"
    );

    let trace_a = read_mock_acp_trace(&trace_path);
    assert_eq!(
        count_acp_cancels(&trace_path),
        0,
        "Scenario A must have zero session/cancel calls"
    );
    let codex_pos = trace_a
        .iter()
        .position(|e| {
            e.get("text")
                .and_then(|v| v.as_str())
                .is_some_and(|s| s.contains("CODEX_NOTIFY") && !s.contains("WAIT_FILE="))
        })
        .expect("codex notification prompt recorded");
    let claude_pos = trace_a
        .iter()
        .position(|e| {
            e.get("text")
                .and_then(|v| v.as_str())
                .is_some_and(|s| s.contains("CLAUDE_PEER"))
        })
        .expect("claude peer prompt recorded");
    assert!(
        codex_pos < claude_pos,
        "Codex notification ({codex_pos}) must dispatch before Claude peer ({claude_pos})"
    );

    // ------------------------------------------------------------------------
    // Scenario B: Thinking-stall detection + queue-preserving InterruptAndContinue
    // ------------------------------------------------------------------------
    let gate2 = work.join("gate2.flag");
    core.send_prompt(
        &host_id,
        &parent_id,
        &format!(
            "WAIT_FILE={} THINK_LOOP=1 ECHO=THINK_STALL",
            gate2.display()
        ),
    );
    core.send_prompt(
        &host_id,
        &claude_id,
        &format!("[MOCK:SEND_AGENT_PROMPT] TARGET_ID={parent_id} MSG=NOTIFY_TAG=STALL_QUEUED"),
    );

    let reached_stall = wait_until_sync(Duration::from_secs(15), || {
        let st = core.agent_stage(&host_id, &parent_id);
        let thinking_stalled = st.turns.last().is_some_and(|t| {
            matches!(
                (t.latest_activity_ms, t.latest_visible_progress_ms),
                (Some(act), Some(vis)) if act > vis
            )
        });
        let has_queued = collect_stage_agent_messages(&st).iter().any(|it| {
            matches!(
                it,
                TimelineItemView::AgentMessage {
                    text,
                    delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                    ..
                } if text.contains("STALL_QUEUED")
            )
        });
        thinking_stalled && has_queued
    })
    .await;
    if !reached_stall {
        let st_dbg = core.agent_stage(&host_id, &parent_id);
        let last_dbg = st_dbg.turns.last().map(|t| {
            (
                t.key.clone(),
                t.started_at_ms,
                t.latest_activity_ms,
                t.latest_visible_progress_ms,
                t.folded_steps.len(),
                t.live_segments.len(),
            )
        });
        let msgs_dbg: Vec<_> = collect_stage_agent_messages(&st_dbg)
            .into_iter()
            .filter_map(|it| match it {
                TimelineItemView::AgentMessage {
                    message_id,
                    delivery_status,
                    text,
                    ..
                } => Some((message_id.clone(), *delivery_status, text.clone())),
                _ => None,
            })
            .collect();
        let claude_st_dbg = core.agent_stage(&host_id, &claude_id);
        panic!(
            "Thinking loop must advance latest_activity_ms past latest_visible_progress_ms while STALL_QUEUED stays Queued; last_turn={last_dbg:?}, parent_msgs={msgs_dbg:?}, claude_turns={:?}, trace={:?}",
            claude_st_dbg
                .turns
                .iter()
                .map(turn_reply_texts)
                .collect::<Vec<_>>(),
            read_mock_acp_trace(&trace_path)
        );
    }

    core.interrupt_agent_and_continue(&host_id, &parent_id);

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            if !find_agent_card(&core, &host_id, &parent_id).is_some_and(|a| !a.is_running) {
                return false;
            }
            let st = core.agent_stage(&host_id, &parent_id);
            let settled = collect_stage_agent_messages(&st).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::AgentMessage {
                        text,
                        delivery_status: Some(AgentMessageDeliveryStatus::Settled),
                        ..
                    } if text.contains("STALL_QUEUED")
                )
            });
            settled && stage_has_text(&core, &host_id, &parent_id, "REPLY=STALL_QUEUED")
        },
        "interrupt_agent_and_continue must cancel thinking turn and deliver queued STALL_QUEUED message",
    )
    .await;

    assert_eq!(
        count_acp_cancels(&trace_path),
        1,
        "Scenario B must issue exactly 1 session/cancel via interrupt_agent_and_continue"
    );

    // ------------------------------------------------------------------------
    // Scenario C: Issue #52 exact sequence (queued notification + human preemption)
    // ------------------------------------------------------------------------
    let gate3 = work.join("gate3.flag");
    core.send_prompt(
        &host_id,
        &parent_id,
        &format!("WAIT_FILE={} ECHO=PARENT_T3", gate3.display()),
    );
    core.send_prompt(
        &host_id,
        &claude_id,
        &format!("[MOCK:SEND_AGENT_PROMPT] TARGET_ID={parent_id} MSG=NOTIFY_TAG=SUB_AFTER_HUMAN"),
    );

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let st = core.agent_stage(&host_id, &parent_id);
            collect_stage_agent_messages(&st).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::AgentMessage {
                        text,
                        delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                        ..
                    } if text.contains("SUB_AFTER_HUMAN")
                )
            })
        },
        "SUB_AFTER_HUMAN must enter Queued state without interrupting PARENT_T3",
    )
    .await;
    assert_eq!(
        count_acp_cancels(&trace_path),
        1,
        "queuing SUB_AFTER_HUMAN must not add any session/cancel"
    );

    // Now human sends preemption prompt while PARENT_T3 is still blocked and SUB_AFTER_HUMAN is queued.
    core.send_prompt(&host_id, &parent_id, "ECHO=HUMAN_PREEMPT");

    assert_wait_sync(
        Duration::from_secs(20),
        || {
            if !find_agent_card(&core, &host_id, &parent_id).is_some_and(|a| !a.is_running) {
                return false;
            }
            let st = core.agent_stage(&host_id, &parent_id);
            let sub_settled = collect_stage_agent_messages(&st).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::AgentMessage {
                        text,
                        delivery_status: Some(AgentMessageDeliveryStatus::Settled),
                        ..
                    } if text.contains("SUB_AFTER_HUMAN")
                )
            });
            sub_settled
                && stage_has_text(&core, &host_id, &parent_id, "REPLY=HUMAN_PREEMPT")
                && stage_has_text(&core, &host_id, &parent_id, "REPLY=SUB_AFTER_HUMAN")
        },
        "Human preemption must execute immediately and still deliver queued SUB_AFTER_HUMAN afterward",
    )
    .await;

    let trace_c = read_mock_acp_trace(&trace_path);
    assert_eq!(
        count_acp_cancels(&trace_path),
        1,
        "human steer must use non-destructive concurrent session/prompt with zero additional session/cancel (total stays 1 from Scenario B)"
    );
    let human_pos = trace_c
        .iter()
        .position(|e| {
            e.get("text")
                .and_then(|v| v.as_str())
                .is_some_and(|s| s.contains("ECHO=HUMAN_PREEMPT"))
        })
        .expect("HUMAN_PREEMPT prompt dispatched");
    let sub_matches: Vec<usize> = trace_c
        .iter()
        .enumerate()
        .filter_map(|(idx, e)| {
            e.get("text")
                .and_then(|v| v.as_str())
                .is_some_and(|s| s.contains("SUB_AFTER_HUMAN"))
                .then_some(idx)
        })
        .collect();
    assert_eq!(
        sub_matches.len(),
        1,
        "SUB_AFTER_HUMAN must be dispatched exactly once, got indices {sub_matches:?}"
    );
    assert!(
        human_pos < sub_matches[0],
        "Human preemption ({human_pos}) must run BEFORE queued SUB_AFTER_HUMAN ({})",
        sub_matches[0]
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 9: Antigravity Interrupt/Steer, Shell Isolation, Subagent Seq & Stderr
// ============================================================================
#[cfg(unix)]
fn collect_stage_items(stage: &orbit_client_core::stage::AgentStageView) -> Vec<&TimelineItemView> {
    let mut out = Vec::new();
    for turn in &stage.turns {
        for item in &turn.folded_steps {
            out.push(item);
        }
        for seg in &turn.live_segments {
            match seg {
                TurnLiveSegmentView::StepGroup { items, .. } => {
                    for item in items {
                        out.push(item);
                    }
                }
                TurnLiveSegmentView::AssistantMessage { item, .. }
                | TurnLiveSegmentView::AgentMessage { item, .. }
                | TurnLiveSegmentView::Notice { item, .. } => out.push(item),
                TurnLiveSegmentView::Compaction { .. } | TurnLiveSegmentView::Wakeup { .. } => {}
            }
        }
        if let Some(ref item) = turn.terminal_reply {
            out.push(item);
        }
        if let Some(ref item) = turn.agent_message {
            out.push(item);
        }
    }
    out
}

#[cfg(unix)]
fn assert_subagent_3_events(evs: &[orbit_protocol::ProviderSubagentEvent]) {
    assert!(matches!(
        evs[0].payload,
        TimelinePayload::AssistantThinking { .. }
    ));
    assert!(matches!(
        evs[1].payload,
        TimelinePayload::ToolCall {
            status: ToolCallStatus::Completed,
            ..
        }
    ));
    assert!(matches!(
        evs[2].payload,
        TimelinePayload::AssistantMessage { .. }
    ));
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_09_antigravity_interrupt_steer_bg_isolation_subagent_order_and_stderr() {
    ensure_mock_antigravity_with_data_dir();

    let home = new_temp_dir("p9_h");
    let work = new_temp_dir("p9_w");
    let trace_path = work.join(".mock_acp_trace.jsonl");
    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c9_1.db").await;

    // ------------------------------------------------------------------------
    // Scenario 1: `session_info_update` updates title + usage ledger recorded
    // ------------------------------------------------------------------------
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        "TITLE=Fix_auth_token_refresh ECHO=P9_BOOT",
        None,
    );
    let agent_id = wait_real_agent_by_provider(
        &core,
        &host_id,
        ProviderKind::Antigravity,
        true,
        true,
        Duration::from_secs(15),
        "Antigravity agent must boot and finish initial turn",
    )
    .await;

    assert_wait_sync(
        Duration::from_secs(8),
        || {
            let title_ok = find_agent_card(&core, &host_id, &agent_id)
                .is_some_and(|a| a.title == "Fix auth token refresh");
            title_ok && stage_settled_with_text(&core, &host_id, &agent_id, "REPLY=P9_BOOT")
        },
        "session_info_update must update title to 'Fix auth token refresh'",
    )
    .await;
    assert_wait_sync(
        Duration::from_secs(5),
        || {
            rt.store
                .list_usage_entries_since(0)
                .unwrap_or_default()
                .iter()
                .any(|u| u.agent_id == agent_id)
        },
        "Turn 1 fallback usage ledger entry must be recorded",
    )
    .await;

    // ------------------------------------------------------------------------
    // Scenario 2: Multi-command shell isolation + Human Steer rollback handoff
    //             + in-place bg settlement + preempted-turn usage ledger
    // ------------------------------------------------------------------------
    let gate_steer = work.join("p9_gate_steer.flag");
    let usage_before_steer = rt
        .store
        .list_usage_entries_since(0)
        .unwrap_or_default()
        .into_iter()
        .filter(|u| u.agent_id == agent_id)
        .count();
    core.send_prompt(
        &host_id,
        &agent_id,
        &format!(
            "BG_SHELL_GATE=1 BG_TAG=s2 EMIT_UNCOMMITTED_PROSE=1 WAIT_FILE={} ECHO=NEVER_COMPLETE",
            gate_steer.display()
        ),
    );
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            let st = core.agent_stage(&host_id, &agent_id);
            let items = collect_stage_items(&st);
            let done_ok = items.iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::ToolCall {
                        call_id,
                        status: ToolCallStatus::Completed,
                        background_task: None,
                        ..
                    } if call_id == "call_done_py_s2"
                )
            });
            let bg_running = items.iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::ToolCall {
                        call_id,
                        status: ToolCallStatus::Running,
                        background_task: Some(_),
                        ..
                    } if call_id == "call_bg_py_s2"
                )
            });
            let partial_ok = st.turns.iter().any(|t| {
                turn_reply_texts(t)
                    .iter()
                    .any(|txt| txt.contains("PARTIAL_P9_ROLLBACK"))
            });
            done_ok && bg_running && partial_ok
        },
        "call_done_py_s2 must stay Completed without hijack while call_bg_py_s2 binds bg task and PARTIAL_P9_ROLLBACK streams",
    )
    .await;

    // Explicit Interrupt cancels Turn 2 mid-stream (unlike non-destructive Steer).
    core.send_prompt_with_behavior(
        &host_id,
        &agent_id,
        "ECHO=AFTER_STEER_2",
        None,
        Vec::new(),
        orbit_protocol::ActiveTurnBehavior::Interrupt,
    );
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            if !stage_settled_with_text(&core, &host_id, &agent_id, "REPLY=AFTER_STEER_2") {
                return false;
            }
            let st = core.agent_stage(&host_id, &agent_id);
            st.turns
                .iter()
                .any(|t| turn_user_prompt_text(t).contains("BG_TAG=s2"))
                && st
                    .turns
                    .iter()
                    .any(|t| turn_user_prompt_text(t).contains("ECHO=AFTER_STEER_2"))
        },
        "Human steer must cancel Turn 2 and complete Turn 3 REPLY=AFTER_STEER_2",
    )
    .await;

    let st_after_steer = core.agent_stage(&host_id, &agent_id);
    let turn_idx_done = st_after_steer
        .turns
        .iter()
        .position(|t| turn_user_prompt_text(t).contains("BG_TAG=s2"))
        .expect("Turn 2 present");
    let turn_idx_steer = st_after_steer
        .turns
        .iter()
        .position(|t| turn_user_prompt_text(t).contains("ECHO=AFTER_STEER_2"))
        .expect("Turn 3 present");
    assert!(turn_idx_done < turn_idx_steer);
    let steer_turn_user_seq = st_after_steer.turns[turn_idx_steer].anchor_seq;
    let items_after_steer = collect_stage_items(&st_after_steer);
    assert!(
        items_after_steer.iter().any(|it| {
            matches!(
                it,
                TimelineItemView::ToolCall {
                    call_id,
                    status: ToolCallStatus::Completed,
                    background_task: None,
                    ..
                } if call_id == "call_done_py_s2"
            )
        }),
        "call_done_py_s2 must remain Completed (never regressed to Running or hijacked)"
    );
    let bg_item_seq = items_after_steer
        .iter()
        .find_map(|it| match it {
            TimelineItemView::ToolCall {
                seq,
                call_id,
                status: ToolCallStatus::Failed,
                ..
            } if call_id == "call_bg_py_s2" => Some(*seq),
            _ => None,
        })
        .expect("call_bg_py_s2 must be settled Failed in place");
    assert!(
        bg_item_seq < steer_turn_user_seq,
        "cancelled call_bg_py_s2 seq ({bg_item_seq}) must remain BEFORE Turn 3 UserPrompt seq ({steer_turn_user_seq})"
    );

    let trace = read_mock_acp_trace(&trace_path);
    let steer_prompt_entry = trace
        .iter()
        .filter(|e| e.get("method").and_then(|v| v.as_str()) == Some("session/prompt"))
        .find_map(|e| {
            let t = e.get("text").and_then(|v| v.as_str())?;
            t.contains("ECHO=AFTER_STEER_2").then_some(t.to_string())
        })
        .expect("steer prompt traced");
    assert!(
        steer_prompt_entry.contains("[Interrupted Prior Turn Context]")
            && steer_prompt_entry.contains("PARTIAL_P9_ROLLBACK"),
        "Steer turn must carry rollback handoff of uncommitted Turn 2 partial prose, got: {steer_prompt_entry}"
    );
    assert_wait_sync(
        Duration::from_secs(5),
        || {
            rt.store
                .list_usage_entries_since(0)
                .unwrap_or_default()
                .into_iter()
                .filter(|u| u.agent_id == agent_id)
                .count()
                >= usage_before_steer + 2
        },
        "preempted Turn 2 AND Turn 3 must both record fallback usage_ledger entries",
    )
    .await;

    // ------------------------------------------------------------------------
    // Scenario 3: Empty-queue `interrupt_agent_and_continue` settles to Idle (not bgwait)
    // ------------------------------------------------------------------------
    let gate_empty_iq = work.join("p9_gate_empty_iq.flag");
    core.send_prompt(
        &host_id,
        &agent_id,
        &format!(
            "BG_SHELL_GATE=1 BG_TAG=s3 WAIT_FILE={} ECHO=NEVER_COMPLETE",
            gate_empty_iq.display()
        ),
    );
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            let st = core.agent_stage(&host_id, &agent_id);
            collect_stage_items(&st).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::ToolCall {
                        call_id,
                        status: ToolCallStatus::Running,
                        background_task: Some(_),
                        ..
                    } if call_id == "call_bg_py_s3"
                )
            })
        },
        "call_bg_py_s3 must attach background task",
    )
    .await;
    core.interrupt_agent_and_continue(&host_id, &agent_id);
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            let card_idle = find_agent_card(&core, &host_id, &agent_id)
                .is_some_and(|a| !a.is_running && !a.has_background_tasks);
            let st = core.agent_stage(&host_id, &agent_id);
            let bg_failed = collect_stage_items(&st).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::ToolCall {
                        call_id,
                        status: ToolCallStatus::Failed,
                        ..
                    } if call_id == "call_bg_py_s3"
                )
            });
            card_idle && bg_failed
        },
        "empty-queue InterruptAndDrainQueue must settle open bg task Failed and reach Idle without phantom bgwait",
    )
    .await;

    // ------------------------------------------------------------------------
    // Scenario 4: Subagent live foreground polling + mid-flight cancel +
    //             completed subagent seq order preserved across daemon restart replay
    // ------------------------------------------------------------------------
    let sub_done_id = Uuid::new_v4().to_string();
    core.send_prompt(
        &host_id,
        &agent_id,
        &format!("SUBAGENT_DONE_ID={sub_done_id} ECHO=SUB_DONE_PARENT"),
    );
    core.list_provider_subagents(&host_id, &agent_id);
    core.open_provider_subagent_timeline(&host_id, &agent_id, &sub_done_id);
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            core.list_provider_subagents(&host_id, &agent_id);
            core.provider_subagent_timeline(&host_id, &agent_id, &sub_done_id)
                .len()
                == 3
                && stage_settled_with_text(&core, &host_id, &agent_id, "REPLY=SUB_DONE_PARENT")
        },
        "SUBAGENT_DONE_ID must record 3 events [thinking, tool(Completed), msg]",
    )
    .await;
    assert_subagent_3_events(&core.provider_subagent_timeline(&host_id, &agent_id, &sub_done_id));

    // Now launch live subagent + background shell that stay active until explicitly interrupted.
    let sub_cancel_id = Uuid::new_v4().to_string();
    let gate_sub = work.join("p9_gate_sub.flag");
    core.send_prompt(
        &host_id,
        &agent_id,
        &format!(
            "BG_SHELL_GATE=1 BG_TAG=s4 SUBAGENT_CANCEL_ID={sub_cancel_id} WAIT_FILE={} ECHO=NEVER_SUB",
            gate_sub.display()
        ),
    );
    core.open_provider_subagent_timeline(&host_id, &agent_id, &sub_cancel_id);
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            core.list_provider_subagents(&host_id, &agent_id);
            let is_running_desc = core
                .host_detail(&host_id)
                .and_then(|d| d.provider_subagents.get(&agent_id).cloned())
                .is_some_and(|list| {
                    list.iter().any(|s| {
                        s.subagent_id == sub_cancel_id
                            && s.status == ProviderSubagentStatus::Running
                    })
                });
            let evs = core.provider_subagent_timeline(&host_id, &agent_id, &sub_cancel_id);
            let has_th = evs
                .iter()
                .any(|e| matches!(e.payload, TimelinePayload::AssistantThinking { .. }));
            let has_tool = evs.iter().any(|e| {
                matches!(
                    e.payload,
                    TimelinePayload::ToolCall {
                        ref call_id,
                        status: ToolCallStatus::Running,
                        ..
                    } if call_id == "p9_sub_tool"
                )
            });
            let st = core.agent_stage(&host_id, &agent_id);
            let has_bg = collect_stage_items(&st).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::ToolCall {
                        call_id,
                        status: ToolCallStatus::Running,
                        background_task: Some(_),
                        ..
                    } if call_id == "call_bg_py_s4"
                )
            });
            is_running_desc && has_th && has_tool && has_bg
        },
        "native subagent and background task must stream live while parent is STILL running",
    )
    .await;

    // Steering via queue-strip flush (`flush_queued_prompt_now`) while subagent + bg task run
    // MUST NOT send `session/cancel` and MUST keep both subagent and bg task Running!
    let cancels_before_steer = count_acp_cancels(&trace_path);
    let gate_steer_keep = work.join("p9_gate_steer_keep.flag");
    let qid_keep = core.enqueue_prompt(
        &host_id,
        &agent_id,
        &format!(
            "WAIT_FILE={} ECHO=STEER_KEEP_SUB_BG",
            gate_steer_keep.display()
        ),
        None,
        Vec::new(),
        None,
    );
    core.flush_queued_prompt_now(&host_id, &agent_id, &qid_keep);
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            read_mock_acp_trace(&trace_path).iter().any(|e| {
                e.get("method").and_then(|v| v.as_str()) == Some("session/prompt")
                    && e.get("text")
                        .and_then(|v| v.as_str())
                        .is_some_and(|s| s.contains("STEER_KEEP_SUB_BG"))
            })
        },
        "queue-strip steer must dispatch STEER_KEEP_SUB_BG via concurrent session/prompt",
    )
    .await;
    assert_eq!(
        count_acp_cancels(&trace_path),
        cancels_before_steer,
        "queue-strip steer MUST emit zero session/cancel while subagent and bg task are running"
    );
    core.list_provider_subagents(&host_id, &agent_id);
    assert!(
        core.host_detail(&host_id)
            .and_then(|d| d.provider_subagents.get(&agent_id).cloned())
            .is_some_and(|list| {
                list.iter().any(|s| {
                    s.subagent_id == sub_cancel_id && s.status == ProviderSubagentStatus::Running
                })
            }),
        "native subagent MUST remain Running after human steer"
    );
    assert!(
        collect_stage_items(&core.agent_stage(&host_id, &agent_id))
            .iter()
            .any(|it| {
                matches!(
                    it,
                    TimelineItemView::ToolCall {
                        call_id,
                        status: ToolCallStatus::Running,
                        background_task: Some(_),
                        ..
                    } if call_id == "call_bg_py_s4"
                )
            }),
        "background task MUST remain Running after human steer"
    );

    core.interrupt_agent(&host_id, &agent_id);
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            core.list_provider_subagents(&host_id, &agent_id);
            let canceled_desc = core
                .host_detail(&host_id)
                .and_then(|d| d.provider_subagents.get(&agent_id).cloned())
                .is_some_and(|list| {
                    list.iter().any(|s| {
                        s.subagent_id == sub_cancel_id
                            && s.status == ProviderSubagentStatus::Canceled
                    })
                });
            let evs = core.provider_subagent_timeline(&host_id, &agent_id, &sub_cancel_id);
            let settled_tool = evs.iter().any(|e| {
                matches!(
                    e.payload,
                    TimelinePayload::ToolCall {
                        ref call_id,
                        status: ToolCallStatus::Failed,
                        ..
                    } if call_id == "p9_sub_tool"
                )
            });
            canceled_desc && settled_tool
        },
        "interrupting parent must cancel subagent and settle open subagent tool Failed",
    )
    .await;

    // ------------------------------------------------------------------------
    // Scenario 5: Stderr fatal error notice surfaces as Notice { level: "error" }
    // ------------------------------------------------------------------------
    core.send_prompt(
        &host_id,
        &agent_id,
        "STDERR_MSG=FATAL:_No_space_left_on_device ECHO=ERR_SURFACED",
    );
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let st = core.agent_stage(&host_id, &agent_id);
            let has_notice = collect_stage_items(&st).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::Notice { level, message, .. }
                        if level == "error" && message.contains("No space left on device")
                )
            });
            has_notice && stage_settled_with_text(&core, &host_id, &agent_id, "REPLY=ERR_SURFACED")
        },
        "stderr disk-full line must surface as error Notice in timeline",
    )
    .await;

    // Restart embedded daemon against same `home` (`orbit.db` + `agy_data` transcripts) and
    // verify `sub_done_id` replay preserves `[thinking, tool(Completed), msg]` order & zero dupes!
    drop_core(core).await;
    drop(rt);
    tokio::time::sleep(Duration::from_millis(150)).await;

    let (_addr2, rt2, core2, host_id2) = start_daemon_and_core(&home, "c9_2.db").await;
    core2.open_agent_timeline(&host_id2, &agent_id);
    core2.list_provider_subagents(&host_id2, &agent_id);
    core2.open_provider_subagent_timeline(&host_id2, &agent_id, &sub_done_id);
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            core2
                .provider_subagent_timeline(&host_id2, &agent_id, &sub_done_id)
                .len()
                >= 3
        },
        "restarted daemon + fresh client must hydrate replayed subagent timeline",
    )
    .await;
    let post_restart_evs = core2.provider_subagent_timeline(&host_id2, &agent_id, &sub_done_id);
    assert_eq!(
        post_restart_evs.len(),
        3,
        "daemon restart replay must produce zero duplicates, got: {post_restart_evs:?}"
    );
    assert_subagent_3_events(&post_restart_evs);

    drop_core(core2).await;
    drop(rt2);
}

// ============================================================================
// PITFALL 10: Non-blocking Pruned Workspace Watcher & Initializing Cancel
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_10_nonblocking_workspace_watcher_and_initializing_cancel() {
    ensure_mock_antigravity_installed();

    let home = new_temp_dir("p10_h");
    let work = new_temp_dir("p10_w");

    // Populate noisy directory subtrees that must be pruned by the watcher and never block
    // agent creation or WS responsiveness.
    std::fs::create_dir_all(work.join(".git/objects/aa/bb")).expect("mkdir git objects");
    std::fs::create_dir_all(work.join(".git/logs/refs/heads")).expect("mkdir git logs");
    std::fs::create_dir_all(work.join("node_modules/pkg/nested")).expect("mkdir node_modules");
    std::fs::create_dir_all(work.join(".venv/lib/python3.12/site-packages")).expect("mkdir venv");
    std::fs::create_dir_all(work.join("target/debug/deps")).expect("mkdir target");
    for i in 0..40 {
        std::fs::create_dir_all(work.join(format!("data_shard_{i}/sub"))).expect("mkdir shard");
    }

    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c10.db").await;

    // 1. Create a session in the large/noisy directory and confirm it replies quickly.
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        "ECHO=P10_FAST_CREATE",
        None,
    );
    let fast_agent_id = wait_real_agent_by_provider(
        &core,
        &host_id,
        ProviderKind::Antigravity,
        true,
        true,
        Duration::from_secs(12),
        "CreateAgent in noisy workspace must resolve and finish promptly",
    )
    .await;
    wait_stage_settled(
        &core,
        &host_id,
        &fast_agent_id,
        "REPLY=P10_FAST_CREATE",
        Duration::from_secs(8),
        "first agent must receive REPLY=P10_FAST_CREATE",
    )
    .await;

    // 2. Create a second session that would block on WAIT_FILE and immediately cancel while it is
    //    still optimistic (`opt_*`) / `Initializing`.
    let never_gate = work.join("p10_never_gate.flag");
    let cwd_str = work.to_string_lossy().to_string();
    let prompt = format!("WAIT_FILE={} ECHO=SHOULD_CANCEL", never_gate.display());
    let mut cancel_req = app_create_agent_req(
        &host_id,
        &cwd_str,
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        &prompt,
    );
    cancel_req.auto_cluster = None;
    let opt_id = core.create_agent_with_config(cancel_req);
    assert!(opt_id.starts_with("opt_"));

    core.interrupt_agent(&host_id, &opt_id);
    assert!(
        core.host_detail(&host_id).is_some_and(|d| {
            let effective_id = d
                .replaced_optimistic_agents
                .get(&opt_id)
                .map(String::as_str)
                .unwrap_or(opt_id.as_str());
            d.agents
                .iter()
                .find(|a| a.agent_id == effective_id)
                .is_some_and(|a| !a.is_running)
        }),
        "cancelling opt_* session must immediately exit Working/Running state locally"
    );

    // Wait until the daemon creates the real agent and settles it cleanly to Idle.
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            let db_agents = rt
                .store
                .list_agents_filtered(None, false, false, None)
                .unwrap_or_default();
            let Some(second_db) = db_agents.into_iter().find(|a| a.agent_id != fast_agent_id)
            else {
                return false;
            };
            let db_idle = second_db.status == AgentStatus::Idle;
            let ui_idle = find_agent_card(&core, &host_id, &second_db.agent_id)
                .is_some_and(|a| !a.is_running);
            db_idle && ui_idle
        },
        "daemon and client must both settle cancelled optimistic/initializing session to Idle",
    )
    .await;

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 11: Antigravity Open-RPC Background Wait Settles & Wakes Without Stall
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_11_antigravity_open_rpc_background_wait_settles_and_wakes_without_stall() {
    ensure_mock_antigravity_with_data_dir();

    let home = new_temp_dir("p11_h");
    let work = new_temp_dir("p11_w");
    let wake_file = work.join("p11_wake.flag");
    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c11.db").await;

    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        &format!("OPEN_RPC_WAKE_FILE={}", wake_file.display()),
        None,
    );
    let agent_id = wait_real_agent_by_provider(
        &core,
        &host_id,
        ProviderKind::Antigravity,
        false,
        true,
        Duration::from_secs(15),
        "Antigravity agent must be created",
    )
    .await;

    // Phase 1: While `session/prompt` stays open, Orbit must finalize the initial reply and
    // transition into `Waiting for 1 timer` (`!is_running && !has_background_tasks && has_armed_timers && has_pending_async_work`).
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let card_waiting = find_agent_card(&core, &host_id, &agent_id).is_some_and(|a| {
                !a.is_running
                    && !a.has_background_tasks
                    && a.has_armed_timers
                    && a.is_background_waiting
                    && a.has_pending_async_work
                    && !a.is_unread
                    && a.status_label == "Waiting for 1 timer"
            });
            let st = core.agent_stage(&host_id, &agent_id);
            let reply_settled = st.turns.iter().any(|t| {
                t.live_segments.iter().any(|seg| {
                    matches!(
                        seg,
                        TurnLiveSegmentView::AssistantMessage {
                            item: TimelineItemView::AssistantMessage {
                                text,
                                streaming: false,
                                ..
                            },
                            ..
                        } if text.contains("INITIAL_TIMER_ARMED")
                    )
                })
            });
            card_waiting && reply_settled
        },
        "open-RPC turn with settled reply + running timer must transition to Waiting for 1 timer with streaming: false",
    )
    .await;

    // Phase 2: Fire the timer while the original `session/prompt` RPC is still open.
    std::fs::write(&wake_file, "wake\n").expect("write wake flag");
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let idle_clean = find_agent_card(&core, &host_id, &agent_id).is_some_and(|a| {
                !a.is_running && !a.has_background_tasks && a.status_label == "Idle"
            });
            idle_clean && stage_settled_with_text(&core, &host_id, &agent_id, "WAKEUP_TIMER_DONE")
        },
        "timer wakeup over open RPC must stream WAKEUP_TIMER_DONE and settle cleanly to Idle",
    )
    .await;

    let reply_ids = collect_settled_assistant_replies(&core.agent_stage(&host_id, &agent_id));
    let initial_entry = reply_ids
        .iter()
        .find(|(_, txt)| txt.contains("INITIAL_TIMER_ARMED"))
        .expect("initial settled reply present");
    let wakeup_entry = reply_ids
        .iter()
        .find(|(_, txt)| txt.contains("WAKEUP_TIMER_DONE"))
        .expect("wakeup reply present");
    assert_ne!(
        initial_entry.0, wakeup_entry.0,
        "wakeup reply must preserve INITIAL_TIMER_ARMED as a distinct segment"
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 12: Antigravity Event-Driven Wakeup, Late Reply & ACP Replay Dedup
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_12_antigravity_event_driven_wakeup_late_reply_and_acp_replay_dedup() {
    use std::collections::HashSet;
    use std::time::Instant;

    ensure_mock_antigravity_with_data_dir();

    let home = new_temp_dir("p12_h");
    let work = new_temp_dir("p12_w");
    let marker_path = work.join(".late_reply_written");
    let _ = std::fs::remove_file(&marker_path);
    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c12.db").await;

    // 1. Turn 1 launches background upgrade task + delayed multi-step post-turn wakeup.
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        &format!(
            "WAKEUP_LATE_REPLY_MARKER={} ECHO=TURN1_STARTED",
            marker_path.to_string_lossy()
        ),
        None,
    );
    let agent_id = wait_real_agent_by_provider(
        &core,
        &host_id,
        ProviderKind::Antigravity,
        false,
        true,
        Duration::from_secs(15),
        "Antigravity agent must register",
    )
    .await;

    // 2. Wakeup runs `hermes --version` and `hermes auth add --device`, then settles into
    //    background-wait (`!is_running && has_background_tasks`) past the 3s grace BEFORE the late reply.
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            let waiting_bg = find_agent_card(&core, &host_id, &agent_id)
                .is_some_and(|a| !a.is_running && a.has_background_tasks);
            let st = core.agent_stage(&host_id, &agent_id);
            let has_oauth_tool = collect_stage_items(&st).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::ToolCall {
                        detail: ToolCallDetail::Shell { command, .. },
                        status: ToolCallStatus::Running,
                        ..
                    } if command.contains("hermes auth add --device")
                )
            });
            waiting_bg && has_oauth_tool
        },
        "wakeup should execute oauth start and settle into background waiting state",
    )
    .await;
    assert!(
        !marker_path.exists(),
        "late PLANNER_RESPONSE marker should not exist yet when wakeup settles to waiting:*"
    );

    // 3. Wait for delayed PLANNER_RESPONSE(DONE) to hit disk past WAKEUP_IDLE_SETTLE_GRACE, then
    //    verify OS-native AgyBrainWatcher flushes it BEFORE Turn 2 in < 1.3s (faster than 2s safety net).
    assert_wait_sync(
        Duration::from_secs(8),
        || marker_path.exists(),
        "delayed PLANNER_RESPONSE marker must be written",
    )
    .await;
    let marker_seen_at = Instant::now();
    assert!(
        wait_until_sync(Duration::from_millis(1300), || {
            stage_has_text(&core, &host_id, &agent_id, "WAKEUP_OAUTH_CODE=1NGP-5WS34")
        })
        .await,
        "event-driven watcher must flush late post-turn wakeup reply before Turn 2 (elapsed={:?})",
        marker_seen_at.elapsed()
    );

    // 4. Send Turn 2: mock `agy` replays wakeup thought/tools/running-bg/split-message, then emits
    //    Turn 2 thinking, `ps aux | grep hermes`, and `REPLY=TURN2_OK`.
    core.send_prompt(
        &host_id,
        &agent_id,
        "REPLAY_WAKEUP_ON_PROMPT=1 ECHO=TURN2_OK",
    );
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            let st = core.agent_stage(&host_id, &agent_id);
            let has_ps = collect_stage_items(&st).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::ToolCall {
                        detail: ToolCallDetail::Shell { command, .. },
                        status: ToolCallStatus::Completed,
                        ..
                    } if command.contains("ps aux | grep hermes")
                )
            });
            has_ps && stage_has_text(&core, &host_id, &agent_id, "REPLY=TURN2_OK")
        },
        "Turn 2 must complete new tool and new reply cleanly",
    )
    .await;

    // 5. Audit entire timeline across turns to guarantee zero duplicates for replayed items.
    let final_stage = core.agent_stage(&host_id, &agent_id);
    let mut seen_msg_ids = HashSet::new();
    let mut seen_th_ids = HashSet::new();
    let mut seen_tool_ids = HashSet::new();
    let mut msg_texts = Vec::new();
    let mut th_texts = Vec::new();
    let mut tool_rows: Vec<(ToolCallStatus, String)> = Vec::new();

    for it in collect_stage_items(&final_stage) {
        match it {
            TimelineItemView::AssistantMessage { item_id, text, .. }
                if seen_msg_ids.insert(item_id.clone()) =>
            {
                msg_texts.push(text.clone());
            }
            TimelineItemView::AssistantThinking { item_id, text, .. }
                if seen_th_ids.insert(item_id.clone()) =>
            {
                th_texts.push(text.clone());
            }
            TimelineItemView::ToolCall {
                call_id,
                status,
                detail: ToolCallDetail::Shell { command, .. },
                ..
            } if seen_tool_ids.insert(call_id.clone()) => {
                tool_rows.push((*status, command.clone()));
            }
            _ => {}
        }
    }

    assert_eq!(
        msg_texts
            .iter()
            .filter(|t| t.contains("WAKEUP_OAUTH_CODE=1NGP-5WS34"))
            .count(),
        1,
        "replayed wakeup message must appear exactly once, got: {msg_texts:?}"
    );
    assert_eq!(
        msg_texts
            .iter()
            .filter(|t| t.contains("REPLY=TURN2_OK"))
            .count(),
        1,
        "Turn 2 reply must appear exactly once, got: {msg_texts:?}"
    );
    assert_eq!(
        th_texts
            .iter()
            .filter(|t| t.contains("Finished upgrade and started OAuth."))
            .count(),
        1,
        "replayed wakeup thinking must appear exactly once, got: {th_texts:?}"
    );
    assert_eq!(
        th_texts
            .iter()
            .filter(|t| t.contains("Checking OAuth process now."))
            .count(),
        1,
        "Turn 2 thinking must appear once, got: {th_texts:?}"
    );
    assert_eq!(
        tool_rows
            .iter()
            .filter(|(_, cmd)| cmd.contains("hermes --version"))
            .count(),
        1,
        "replayed completed wakeup command must appear once, got: {tool_rows:?}"
    );
    let oauth_cards: Vec<_> = tool_rows
        .iter()
        .filter(|(_, cmd)| cmd.contains("hermes auth add --device"))
        .collect();
    assert_eq!(
        oauth_cards.len(),
        1,
        "replayed running background command must not duplicate, got: {tool_rows:?}"
    );
    assert_eq!(
        oauth_cards[0].0,
        ToolCallStatus::Running,
        "active background OAuth task must remain Running"
    );
    assert_eq!(
        tool_rows
            .iter()
            .filter(|(st, cmd)| *st == ToolCallStatus::Completed
                && cmd.contains("ps aux | grep hermes"))
            .count(),
        1,
        "genuine Turn 2 command must run and complete once, got: {tool_rows:?}"
    );

    drop_core(core).await;
    drop(rt);
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_14_cross_provider_bg_wait_synthetic_plan_gate_and_permission_steer() {
    ensure_mock_claude_installed();
    ensure_mock_codex_installed();

    let home = new_temp_dir("p11_h");
    let work = new_temp_dir("p11_w");
    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c11.db").await;

    // ------------------------------------------------------------------------
    // Scenario 1: Claude background bash task enters `bgwait_*` (`waiting:*`)
    //             when foreground turn ends, stays visible in `stage.insights.background_tasks`,
    //             and transitions cleanly to `Idle` once `task_notification` arrives.
    // ------------------------------------------------------------------------
    let bg_done_flag = work.join("p11_claude_bg_done.flag");
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::ClaudeCode,
        SessionMode::FullAccess,
        &format!("BG_WAIT_FILE={}", bg_done_flag.display()),
        None,
    );
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            core.host_detail(&host_id).is_some_and(|d| {
                d.agents.iter().any(|a| {
                    !a.agent_id.starts_with("opt_")
                        && a.provider == ProviderKind::ClaudeCode
                        && !a.is_running
                        && a.has_background_tasks
                })
            })
        },
        "Claude agent must enter waiting:* bgwait state (is_running=false, has_background_tasks=true) while bg bash runs",
    )
    .await;
    let claude_id = core
        .host_detail(&host_id)
        .expect("host detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::ClaudeCode)
        .expect("claude agent")
        .agent_id;
    core.open_agent_timeline(&host_id, &claude_id);
    assert_wait_sync(
        Duration::from_secs(8),
        || {
            let st = core.agent_stage(&host_id, &claude_id);
            st.insights.background_tasks.len() == 1
                && st.turns.iter().any(|t| {
                    turn_reply_texts(t)
                        .iter()
                        .any(|txt| txt.contains("LAUNCHED_CLAUDE_BG"))
                })
        },
        "Stage insights.background_tasks must preserve running Claude bg bash task while in bgwait_*",
    )
    .await;

    // Signal background bash completion -> must settle cleanly to Idle and clear background_tasks!
    std::fs::write(&bg_done_flag, "done").expect("write bg done flag");
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let card_idle = find_agent_card(&core, &host_id, &claude_id)
                .is_some_and(|a| !a.is_running && !a.has_background_tasks);
            let insights_empty = core
                .agent_stage(&host_id, &claude_id)
                .insights
                .background_tasks
                .is_empty();
            card_idle && insights_empty
        },
        "Claude agent must transition to Idle and clear background_tasks once last bg bash completes",
    )
    .await;

    // ------------------------------------------------------------------------
    // Scenario 2: Codex synthetic plan gate + Queue Strip `flush_queued_prompt_now`
    //             clears the synthetic plan gate and immediately dispatches the
    //             replacement turn with zero deadlock!
    // ------------------------------------------------------------------------
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Codex,
        SessionMode::Plan,
        "PROPOSE_PLAN=1 ECHO=P11_PLAN",
        None,
    );
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            core.host_detail(&host_id).is_some_and(|d| {
                d.agents.iter().any(|a| {
                    !a.agent_id.starts_with("opt_")
                        && a.provider == ProviderKind::Codex
                        && a.is_awaiting_permission
                })
            })
        },
        "Codex Plan-mode turn must open synthetic plan gate (AwaitingPermission)",
    )
    .await;
    let codex_id = core
        .host_detail(&host_id)
        .expect("host detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::Codex)
        .expect("codex agent")
        .agent_id;
    core.open_agent_timeline(&host_id, &codex_id);

    // Enqueue a follow-up prompt while synthetic plan gate is open -> stays queued (does NOT run yet).
    let qid = core.enqueue_prompt(
        &host_id,
        &codex_id,
        "ECHO=P11_UNBLOCKED_BY_FLUSH",
        Some("Unblock plan gate".into()),
        Vec::new(),
        None,
    );
    wait_agent_card(
        &core,
        &host_id,
        &codex_id,
        Duration::from_secs(8),
        |a| a.is_awaiting_permission && a.queued_prompts.iter().any(|item| item.queue_id == qid),
        "Queued prompt must remain parked in Queue Strip while Codex synthetic plan gate is open",
    )
    .await;

    // Click Send Now (`flush_queued_prompt_now`) -> cancels synthetic plan gate and immediately
    // dispatches replacement turn (`REPLY=P11_UNBLOCKED_BY_FLUSH`), settling cleanly to Idle!
    core.flush_queued_prompt_now(&host_id, &codex_id, &qid);
    wait_stage_settled(
        &core,
        &host_id,
        &codex_id,
        "REPLY=P11_UNBLOCKED_BY_FLUSH",
        Duration::from_secs(12),
        "flush_queued_prompt_now on Codex synthetic plan gate must unblock and complete replacement turn with zero deadlock",
    )
    .await;

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 13: AgyBrainWatcher Deadlock Freedom + Initializing Reattach + Archive ACK
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pitfall_13_antigravity_watcher_no_deadlock_initializing_reattach_and_archive_ack() {
    let agy_data_dir = ensure_mock_antigravity_with_data_dir();

    let home = new_temp_dir("p13_h");
    let work = new_temp_dir("p13_w");
    init_git_repo(&work);
    let work_str = work.to_string_lossy().to_string();

    // Part A: Boot Daemon #1 in an isolated Tokio runtime, start an Antigravity session,
    // wait until its detached shim is live (`Idle`), then tear down Daemon #1 cleanly
    // without killing the detached shim.
    let home_rt1 = home.to_path_buf();
    let work_rt1 = work_str.clone();
    let agent_id = tokio::task::spawn_blocking(move || -> String {
        let rt1_tokio = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("build rt1");
        let agent_id = rt1_tokio.block_on(async {
            let (_addr, rt1, core1, host_id1) = start_daemon_and_core(&home_rt1, "c13_1.db").await;

            core1.create_agent(
                &host_id1,
                &work_rt1,
                ProviderKind::Antigravity,
                SessionMode::FullAccess,
                "",
                None,
            );
            assert_wait_sync(
                Duration::from_secs(12),
                || {
                    rt1.store
                        .list_agents_filtered(None, false, false, None)
                        .unwrap_or_default()
                        .into_iter()
                        .any(|a| {
                            a.provider == ProviderKind::Antigravity && a.status == AgentStatus::Idle
                        })
                },
                "initial Antigravity agent must reach Idle with live shim",
            )
            .await;
            let aid = rt1
                .store
                .list_agents_filtered(None, false, false, None)
                .expect("list agents")
                .into_iter()
                .find(|a| a.provider == ProviderKind::Antigravity)
                .expect("agent present")
                .agent_id;

            drop_core(core1).await;
            drop(rt1);
            aid
        });
        rt1_tokio.shutdown_timeout(Duration::from_millis(200));
        agent_id
    })
    .await
    .expect("daemon 1 thread");
    tokio::time::sleep(Duration::from_millis(150)).await;

    // Simulate a daemon restart occurring mid-`Initializing` right after an initial `UserPrompt`
    // was persisted to SQLite before the driver received it.
    {
        let store = OrbitStore::open(home.join("orbit.db")).expect("open orbit.db");
        store
            .update_agent_status(&agent_id, &AgentStatus::Initializing)
            .expect("set Initializing");
        store
            .append_timeline_event(
                &agent_id,
                1,
                Some("turn_lost_init"),
                TimelinePayload::UserPrompt {
                    message_id: "u_lost_init".into(),
                    text: "LOST_INIT_PROMPT".into(),
                    badges: vec![],
                },
            )
            .expect("append unanswered user prompt");
    }

    // Boot Daemon #2 on the same `$ORBIT_HOME`: it must reattach the surviving shim, transition
    // out of `Initializing` to `Idle`, surface the recovery warning Notice, and accept prompts.
    let (_addr2, rt2, core2, host_id2) = start_daemon_and_core(&home, "c13_2.db").await;
    core2.open_agent_timeline(&host_id2, &agent_id);

    assert_wait_sync(
        Duration::from_secs(12),
        || {
            let db_idle = rt2
                .store
                .get_agent(&agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| a.status == AgentStatus::Idle);
            let stage = core2.agent_stage(&host_id2, &agent_id);
            let has_warning = collect_stage_items(&stage).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::Notice { level, message, .. }
                        if level == "warning"
                            && message.contains("Daemon restarted while this session was still initializing")
                )
            });
            db_idle && has_warning
        },
        "reattached Initializing session must recover to Idle and emit recovery Notice",
    )
    .await;

    core2.send_prompt(&host_id2, &agent_id, "ECHO=POST_REATTACH_OK");
    wait_stage_settled(
        &core2,
        &host_id2,
        &agent_id,
        "REPLY=POST_REATTACH_OK",
        Duration::from_secs(10),
        "reattached session must accept and reply to new prompts after recovery",
    )
    .await;

    let find_sidebar_ws_id = |title: &str| -> Option<String> {
        core2
            .fleet_sidebar(
                SidebarProjectSort::Recent,
                SidebarThreadFilter::All,
                "",
                Some(host_id2.as_str()),
                None,
                None,
            )
            .projects
            .into_iter()
            .flat_map(|p| p.workspaces)
            .find(|w| w.title == title)
            .map(|w| w.workspace_id)
    };

    // Part B: Curated workspace creation + confirmed Archive Group ACK & error propagation.
    core2.create_mission_workspace(
        &host_id2,
        &work_str,
        "P13 Archive Target".into(),
        Some("Verify confirmed archive RPC".into()),
        WorkspaceIsolation::Local,
        None,
        None,
    );
    assert_wait_sync(
        Duration::from_secs(10),
        || find_sidebar_ws_id("P13 Archive Target").is_some(),
        "created curated workspace must appear in sidebar",
    )
    .await;
    let ws_id = find_sidebar_ws_id("P13 Archive Target").expect("workspace present");

    core2
        .archive_workspace_confirmed(&host_id2, &ws_id, false)
        .await
        .expect("archive_workspace_confirmed must succeed with Ack");

    assert_wait_sync(
        Duration::from_secs(8),
        || {
            !core2
                .fleet_sidebar(
                    SidebarProjectSort::Recent,
                    SidebarThreadFilter::All,
                    "",
                    Some(host_id2.as_str()),
                    None,
                    None,
                )
                .projects
                .iter()
                .any(|p| p.workspaces.iter().any(|w| w.workspace_id == ws_id))
        },
        "archived curated workspace must disappear from sidebar",
    )
    .await;

    let err = core2
        .archive_workspace_confirmed(&host_id2, "ws_nonexistent_p13", false)
        .await
        .expect_err("archiving nonexistent workspace must surface RpcError");
    assert!(
        err.to_lowercase().contains("not found"),
        "expected not found error, got: {err}"
    );

    // Part C: Concurrent OS write flood in brain dir on 2-worker runtime must never deadlock
    // either Agy prompts or confirmed workspace archive RPCs.
    let stop_flood = Arc::new(AtomicBool::new(false));
    let flood_flag = Arc::clone(&stop_flood);
    let flood_brain = agy_data_dir.join("brain");
    let flood_handle = std::thread::spawn(move || {
        let mut seq = 0u64;
        while !flood_flag.load(Ordering::Relaxed) {
            let churn_dir =
                flood_brain.join(format!("p13_flood_{}/.system_generated/logs", seq % 4));
            let _ = std::fs::create_dir_all(&churn_dir);
            let file_path = churn_dir.join("transcript_full.jsonl");
            if let Ok(mut fh) = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&file_path)
            {
                let _ = writeln!(fh, "{{\"step\":{seq}}}");
            }
            if seq.is_multiple_of(20) {
                let _ = std::fs::remove_dir_all(flood_brain.join(format!("p13_flood_{}", seq % 4)));
            }
            seq = seq.saturating_add(1);
        }
    });

    let part_c_res = tokio::time::timeout(Duration::from_secs(12), async {
        core2.create_mission_workspace(
            &host_id2,
            &work_str,
            "P13 Flood Workspace".into(),
            None,
            WorkspaceIsolation::Local,
            None,
            None,
        );
        core2.send_prompt(&host_id2, &agent_id, "ECHO=UNDER_WATCH_FLOOD_OK");

        assert_wait_sync(
            Duration::from_secs(10),
            || {
                find_sidebar_ws_id("P13 Flood Workspace").is_some()
                    && stage_settled_with_text(
                        &core2,
                        &host_id2,
                        &agent_id,
                        "REPLY=UNDER_WATCH_FLOOD_OK",
                    )
            },
            "prompt and workspace creation must finish promptly during brain watcher write flood",
        )
        .await;

        let flood_ws_id = find_sidebar_ws_id("P13 Flood Workspace").expect("flood workspace");

        core2
            .archive_workspace_confirmed(&host_id2, &flood_ws_id, false)
            .await
            .expect("archive_workspace_confirmed during brain watcher flood must succeed");
    })
    .await;

    stop_flood.store(true, Ordering::Relaxed);
    let _ = flood_handle.join();
    part_c_res.expect("Part C timed out under AgyBrainWatcher concurrent flood");

    drop_core(core2).await;
    drop(rt2);
}

#[tokio::test]
async fn pitfall_15_stale_cursor_subscribe_timeline_tail_jumps_and_pages_backward() {
    let home = new_temp_dir("p15_stale_jump");
    let (_addr, rt, uri) = spawn_daemon_with_uri(&home, None).await;

    let ws_id = "ws_p15";
    let agent_id = "ag_p15";
    let cwd = home.to_string_lossy().to_string();
    rt.store
        .upsert_workspace(&make_seed_workspace(ws_id, &cwd, "Stale Jump Repo"))
        .expect("upsert ws");
    rt.store
        .upsert_agent(
            &make_seed_agent(agent_id, ws_id, &cwd, "Stale Catchup Session"),
            None,
        )
        .expect("upsert agent");

    let seed_turns = |range: std::ops::RangeInclusive<u32>, prefix: &str| {
        for turn_no in range {
            rt.store
                .append_timeline_event(
                    agent_id,
                    1,
                    Some(&format!("t_{turn_no}")),
                    TimelinePayload::UserPrompt {
                        message_id: format!("u_{turn_no}"),
                        text: format!("{prefix}_PROMPT_{turn_no}"),
                        badges: Vec::new(),
                    },
                )
                .expect("append prompt");
            rt.store
                .append_timeline_event(
                    agent_id,
                    1,
                    Some(&format!("t_{turn_no}")),
                    TimelinePayload::AssistantMessage {
                        item_id: format!("a_{turn_no}"),
                        text: format!("{prefix}_ANSWER_{turn_no}"),
                        streaming: false,
                    },
                )
                .expect("append answer");
        }
    };

    // Seed initial 5 turns (10 events) and connect client to record contiguous seq = 10.
    seed_turns(1..=5, "INITIAL");

    let client_db = home.join("c15.db");
    let (core1, host_id1) = open_and_connect_core(client_db.clone(), uri).await;
    core1.open_agent_timeline(&host_id1, agent_id);
    assert_wait_sync(
        Duration::from_secs(8),
        || {
            core1
                .agent_stage_delta_by_request(&AgentStageDeltaRequest {
                    host_id: host_id1.clone(),
                    agent_id: agent_id.into(),
                    since_revision: 0,
                    since_aux_revision: None,
                    turn_limit: Some(20),
                    since_window_start_turn_index: None,
                    ..Default::default()
                })
                .latest_seq
                >= 10
        },
        "client1 must sync initial seq 10",
    )
    .await;
    drop_core(core1).await;

    // Daemon accumulates 400 more turns (800 more events -> latest_seq = 810) while client is offline.
    seed_turns(6..=405, "LATE");

    // Reopen same client DB with stale since_seq=10: daemon tail_limit=300 must jump straight to 511..810.
    let core2 = open_core(client_db).await;
    core2.connect_host_async(host_id1.clone());
    assert_wait_sync(
        Duration::from_secs(8),
        || {
            core2
                .host_detail(&host_id1)
                .is_some_and(|d| d.host.connection_state == HostConnectionState::OnlineDirect)
        },
        "client2 reconnects",
    )
    .await;
    core2.open_agent_timeline(&host_id1, agent_id);
    assert_wait_sync(
        Duration::from_secs(8),
        || {
            let d = core2.agent_stage_delta_by_request(&AgentStageDeltaRequest {
                host_id: host_id1.clone(),
                agent_id: agent_id.into(),
                since_revision: 0,
                since_aux_revision: None,
                turn_limit: Some(50),
                since_window_start_turn_index: None,
                ..Default::default()
            });
            d.latest_seq == 810 && d.has_older_history && d.oldest_loaded_seq >= 500
        },
        "stale cursor reopen must tail-jump to 511..810 with has_older_history=true",
    )
    .await;

    let before_oldest = core2
        .agent_stage_delta_by_request(&AgentStageDeltaRequest {
            host_id: host_id1.clone(),
            agent_id: agent_id.into(),
            since_revision: 0,
            since_aux_revision: None,
            turn_limit: Some(200),
            since_window_start_turn_index: None,
            ..Default::default()
        })
        .oldest_loaded_seq;
    assert!(
        before_oldest >= 500,
        "tail-jumped window starts at >=500, got {before_oldest}"
    );
    assert!(core2.load_older_agent_timeline(&host_id1, agent_id, 200));
    assert_wait_sync(
        Duration::from_secs(8),
        || {
            let d = core2.agent_stage_delta_by_request(&AgentStageDeltaRequest {
                host_id: host_id1.clone(),
                agent_id: agent_id.into(),
                since_revision: 0,
                since_aux_revision: None,
                turn_limit: Some(400),
                since_window_start_turn_index: None,
                ..Default::default()
            });
            d.oldest_loaded_seq > 0 && d.oldest_loaded_seq < before_oldest
        },
        "load_older_agent_timeline must paginate backwards cleanly from tail-jumped cursor",
    )
    .await;

    drop_core(core2).await;
    drop(rt);
}

// ============================================================================
// PITFALL 16: Daemon Restart Clears Wedged AwaitingPermission Shim (Preserving
//             Sibling Live Shims)
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pitfall_16_daemon_restart_clears_wedged_awaiting_permission_shim_and_preserves_siblings() {
    ensure_mock_antigravity_with_data_dir();

    let home = new_temp_dir("p16_h");
    let work = new_temp_dir("p16_w");
    init_git_repo(&work);
    let work_str = work.to_string_lossy().to_string();

    // Daemon #1: create two Antigravity agents with live detached `orbit shim`s:
    //   1) `perm_agent_id`: paused inside its live shim waiting for human approval (`AwaitingPermission`)
    //   2) `idle_agent_id`: healthy `Idle` sibling whose shim MUST stay alive & reattach across restart
    let home_rt1 = home.to_path_buf();
    let work_rt1 = work_str.clone();
    let (perm_agent_id, idle_pid_path, idle_shim_pid_before, perm_shim_pid) =
        tokio::task::spawn_blocking(move || -> (String, PathBuf, u32, u32) {
            let rt1_tokio = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .expect("build rt1");
            let out = rt1_tokio.block_on(async {
                let shims_rt1 = home_rt1.join("shims");
                let (_addr, rt1, core1, host_id1) =
                    start_daemon_and_core(&home_rt1, "c16_1.db").await;

                // 1) Sibling healthy Idle agent
                core1.create_agent(
                    &host_id1,
                    &work_rt1,
                    ProviderKind::Antigravity,
                    SessionMode::FullAccess,
                    "ECHO=P16_SIBLING_ALIVE",
                    None,
                );
                assert_wait_sync(
                    Duration::from_secs(15),
                    || {
                        let settled = rt1
                            .store
                            .list_agents_filtered(None, false, false, None)
                            .unwrap_or_default()
                            .into_iter()
                            .any(|a| {
                                a.provider == ProviderKind::Antigravity
                                    && a.status == AgentStatus::Idle
                                    && a.latest_seq >= 2
                            });
                        settled && list_shim_pid_files(&shims_rt1).len() == 1
                    },
                    "sibling agent must settle to Idle with live shim",
                )
                .await;
                let idle_id = rt1
                    .store
                    .list_agents_filtered(None, false, false, None)
                    .expect("list agents")
                    .into_iter()
                    .find(|a| a.status == AgentStatus::Idle)
                    .expect("idle sibling")
                    .agent_id;
                let idle_pid_file = list_shim_pid_files(&shims_rt1)
                    .into_iter()
                    .next()
                    .expect("idle sibling shim pid file");
                let (idle_pid, _) =
                    parse_shim_pid_record(&idle_pid_file).expect("parse idle sibling shim pid");

                // 2) Agent paused in real `AwaitingPermission` inside a live detached shim
                core1.create_agent(
                    &host_id1,
                    &work_rt1,
                    ProviderKind::Antigravity,
                    SessionMode::Default,
                    "HOLD_PERM=ls_protected_dir",
                    None,
                );
                assert_wait(
                    Duration::from_secs(15),
                    || async {
                        let awaiting_in_db = rt1
                            .store
                            .list_agents_filtered(None, false, false, None)
                            .unwrap_or_default()
                            .into_iter()
                            .any(|a| {
                                a.agent_id != idle_id
                                    && matches!(a.status, AgentStatus::AwaitingPermission { .. })
                            });
                        let has_live_perm = !rt1
                            .orchestrator
                            .list_pending_permissions(None)
                            .await
                            .is_empty();
                        awaiting_in_db
                            && has_live_perm
                            && list_shim_pid_files(&shims_rt1).len() == 2
                    },
                    "permission agent must pause in AwaitingPermission with live pending gate",
                )
                .await;
                let perm_id = rt1
                    .store
                    .list_agents_filtered(None, false, false, None)
                    .expect("list agents")
                    .into_iter()
                    .find(|a| matches!(a.status, AgentStatus::AwaitingPermission { .. }))
                    .expect("perm agent")
                    .agent_id;
                let perm_pid_file = list_shim_pid_files(&shims_rt1)
                    .into_iter()
                    .find(|p| *p != idle_pid_file)
                    .expect("perm agent shim pid file");
                let (perm_pid, _) =
                    parse_shim_pid_record(&perm_pid_file).expect("parse perm agent shim pid");

                // Tear down Daemon #1 WITHOUT killing detached shims (simulates hot-upgrade restart)
                drop_core(core1).await;
                drop(rt1);
                (perm_id, idle_pid_file, idle_pid, perm_pid)
            });
            rt1_tokio.shutdown_timeout(Duration::from_millis(200));
            out
        })
        .await
        .expect("daemon 1 thread");
    tokio::time::sleep(Duration::from_millis(150)).await;

    // Simulate a legacy / unroutable wedged `AwaitingPermission` shim (no durable SQLite
    // `pending_permission_requests` route, e.g., upgraded from a pre-durable-route daemon).
    // Modern durable routes are reattached and remain answerable (covered by R20-03/R21-04/R22-04);
    // here we verify `#116`'s isolation & cleanup for unroutable wedged shims.
    {
        let store = OrbitStore::open(home.join("orbit.db")).expect("open orbit.db");
        store
            .clear_pending_permission_requests_for_agent(&perm_agent_id)
            .expect("clear durable permission route to simulate legacy wedged shim");
    }

    // Daemon #2 starts on the same `$ORBIT_HOME`:
    // - Must NOT reattach the wedged `AwaitingPermission` shim into a ghost-approval deadlock.
    // - Must settle its status -> `Closed`, clear `AttentionState::Permission`, resolve the open
    //   timeline `PermissionRequest` as `"cancelled"`, emit recovery warning notice, keep
    //   `needs_you == 0`, AND allow a follow-up prompt to resume cleanly.
    // - Must KEEP the sibling `Idle` shim alive with the exact same PID (zero hot-upgrade impact).
    let (_addr2, rt2, core2, host_id2) = start_daemon_and_core(&home, "c16_2.db").await;
    core2.open_agent_timeline(&host_id2, &perm_agent_id);

    assert_wait_sync(
        Duration::from_secs(12),
        || {
            let db_ok = rt2
                .store
                .get_agent(&perm_agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| {
                    a.status == AgentStatus::Closed && a.attention == AttentionState::None
                });
            let open_gates_cleared = rt2
                .store
                .list_unresolved_timeline_gates(&perm_agent_id)
                .ok()
                .is_some_and(|(p, q)| p.is_empty() && q.is_empty());
            let stage = core2.agent_stage(&host_id2, &perm_agent_id);
            let has_notice = collect_stage_items(&stage).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::Notice { level, message, .. }
                        if level == "warning"
                            && message.contains("Daemon restarted while awaiting approval")
                )
            });
            let briefing = core2.personal_agent_briefing(None);
            db_ok
                && open_gates_cleared
                && has_notice
                && stage.pending_permissions.is_empty()
                && briefing.counts.needs_you == 0
        },
        "Daemon #2 must clear wedged AwaitingPermission shim, settle open timeline gate, and drop needs_you to 0",
    )
    .await;

    // Verify wedged shim exited while healthy sibling Idle shim survived with the exact same PID
    assert!(
        wait_until_sync(Duration::from_secs(5), || !is_non_zombie_pid_alive(
            perm_shim_pid
        ))
        .await,
        "Wedged AwaitingPermission shim (pid={perm_shim_pid}) must be stopped on restart"
    );
    let (idle_pid_after, _) =
        parse_shim_pid_record(&idle_pid_path).expect("sibling shim pid file still exists");
    assert_eq!(
        idle_pid_after, idle_shim_pid_before,
        "Healthy sibling Idle shim MUST survive daemon hot-upgrade untouched"
    );
    assert!(
        is_non_zombie_pid_alive(idle_shim_pid_before),
        "Healthy sibling Idle shim process must remain alive across restart"
    );

    // Follow-up prompt on the recovered agent must seamlessly resume and reply!
    core2.send_prompt(&host_id2, &perm_agent_id, "ECHO=P16_RESUMED_OK");
    wait_stage_settled(
        &core2,
        &host_id2,
        &perm_agent_id,
        "REPLY=P16_RESUMED_OK",
        Duration::from_secs(12),
        "recovered session must resume cleanly and complete follow-up prompt",
    )
    .await;

    drop_core(core2).await;
    drop(rt2);
}

/// Pitfall 17: Shared Devbox multi-user mesh isolation & Scoped Mesh Token revocation disconnect.
/// Prevents user A on a shared server from seeing user B's colliding host labels or agents,
/// blocks host-wide RPCs on mesh-token sessions, blocks cross-mesh token revocation, and
/// closes live mesh-token connections immediately upon revocation.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pitfall_17_shared_devbox_mesh_isolation_and_token_revocation() {
    use orbit_protocol::{MeshScope, WireMessage};

    init_orbit_exe_override();
    ensure_mock_claude_installed();

    let home_dev = new_temp_dir("p17_dev");
    let home_a = new_temp_dir("p17_a");
    let home_b = new_temp_dir("p17_b");
    let repo = new_temp_dir("p17_repo");
    init_git_repo(&repo);

    let (dev_addr, rt_dev) = spawn_embedded_daemon(home_dev.to_path_buf(), None)
        .await
        .expect("spawn dev");
    let (a_addr, rt_a) = spawn_embedded_daemon(home_a.to_path_buf(), None)
        .await
        .expect("spawn a");
    let (b_addr, rt_b) = spawn_embedded_daemon(home_b.to_path_buf(), None)
        .await
        .expect("spawn b");

    rt_dev
        .connected_hosts
        .sync_mesh_members(
            "mesh_a",
            vec![member_spec_direct(&rt_a, a_addr, "MacBook Pro", 1_000)],
            HashMap::new(),
        )
        .await
        .expect("sync a");
    rt_dev
        .connected_hosts
        .sync_mesh_members(
            "mesh_b",
            vec![member_spec_direct(&rt_b, b_addr, "MacBook Pro", 1_000)],
            HashMap::new(),
        )
        .await
        .expect("sync b");

    let dev_sec = rt_dev.active_pairing_secret().expect("dev sec");
    let master_a = connect_direct_scoped(&rt_dev, dev_addr, &dev_sec, Some("mesh_a")).await;
    let master_b = connect_direct_scoped(&rt_dev, dev_addr, &dev_sec, Some("mesh_b")).await;

    // Issue mesh tokens for mesh_a and mesh_b
    let (tok_a, tok_a_sec) = issue_mesh_token_rpc(
        &master_a,
        "mesh_a",
        &rt_a.host_info.host_id,
        Some("A".into()),
        Some(600),
    )
    .await;
    let (tok_b, _tok_b_sec) = issue_mesh_token_rpc(
        &master_b,
        "mesh_b",
        &rt_b.host_info.host_id,
        Some("B".into()),
        Some(600),
    )
    .await;

    let sess_a = connect_direct_scoped(&rt_dev, dev_addr, &tok_a_sec, Some("mesh_a")).await;
    let rx_a = sess_a.subscribe();

    // Host-wide RPCs blocked on tok_a
    let lreq = Uuid::new_v4();
    let lres = sess_a
        .request(
            WireMessage::ListConnectedHosts {
                request_id: lreq,
                mesh_id: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::RpcError { request_id: Some(r), .. } if *r == lreq),
        )
        .await
        .expect("ListConnectedHosts on mesh token");
    assert!(matches!(
        lres,
        WireMessage::RpcError { code, .. } if code == "mesh_token_forbidden"
    ));

    // Agent inside mesh_a sees only rt_a via discover_fleet_router_hosts_for_scope
    let hosts_a = rt_dev
        .personal_router
        .discover_fleet_router_hosts_for_scope(
            MeshScope::new("mesh_a", Vec::<String>::new()).as_ref(),
        )
        .await;
    assert!(hosts_a.iter().any(|h| h.host_id == rt_a.host_info.host_id));
    assert!(!hosts_a.iter().any(|h| h.host_id == rt_b.host_info.host_id));

    // Cross-mesh revoke by master_a (mesh_id omitted) MUST NOT revoke tok_b
    revoke_mesh_token_rpc(&master_a, Some(tok_b.token_id.clone()), None).await;
    assert!(
        rt_dev
            .store
            .list_active_mesh_tokens(chrono::Utc::now())
            .expect("active tokens")
            .iter()
            .any(|t| t.token_id == tok_b.token_id)
    );

    // Revoking tok_a disconnects sess_a immediately
    revoke_mesh_token_rpc(&master_a, Some(tok_a.token_id), Some("mesh_a".into())).await;
    assert!(
        wait_session_disconnected(rx_a, Duration::from_secs(6)).await,
        "revoking mesh token A must immediately close session"
    );

    drop((sess_a, master_a, master_b));
}

// ============================================================================
// PITFALL 18: Antigravity Background Command `NotificationTimeoutSeconds`
//             ("still running") Must Preserve Background Wait & Settle Prose
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_18_antigravity_bg_still_running_notification_preserves_bg_wait() {
    ensure_mock_antigravity_with_data_dir();

    let home = new_temp_dir("p18_h");
    let work = new_temp_dir("p18_w");
    let still_running_file = work.join("p18_still_running.flag");
    let finish_file = work.join("p18_finish.flag");
    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c18.db").await;

    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        &format!(
            "OPEN_RPC_BG_STILL_RUNNING_FILE={} OPEN_RPC_BG_FINISH_FILE={}",
            still_running_file.display(),
            finish_file.display()
        ),
        None,
    );
    let agent_id = wait_real_agent_by_provider(
        &core,
        &host_id,
        ProviderKind::Antigravity,
        false,
        true,
        Duration::from_secs(15),
        "Antigravity agent must be created",
    )
    .await;

    let is_waiting_bg_cmd = |reply_needle: &str| {
        let card_waiting = find_agent_card(&core, &host_id, &agent_id).is_some_and(|a| {
            !a.is_running
                && a.has_background_tasks
                && !a.has_armed_timers
                && a.is_background_waiting
                && a.has_pending_async_work
                && !a.is_unread
                && a.status_label == "Waiting for 1 background task"
        });
        let st = core.agent_stage(&host_id, &agent_id);
        let bg_running = collect_stage_items(&st).iter().any(|it| {
            matches!(
                it,
                TimelineItemView::ToolCall {
                    call_id,
                    status: ToolCallStatus::Running,
                    background_task: Some(_),
                    ..
                } if call_id.starts_with("call_bg_cmd_")
            )
        });
        card_waiting
            && bg_running
            && stage_settled_with_text(&core, &host_id, &agent_id, reply_needle)
    };

    // Phase 1: Background command launched; session settles reply and enters `Waiting for 1 background task`.
    assert_wait_sync(
        Duration::from_secs(15),
        || is_waiting_bg_cmd("BG_CMD_STARTED"),
        "Phase 1: background shell command must settle reply and enter Waiting for 1 background task",
    )
    .await;

    // Phase 2: Trigger `NotificationTimeoutSeconds` ("Background command is still running...").
    // Orbit must wake, keep the background shell tool Running, finalize `STILL_RUNNING_CHECKED`
    // (`streaming: false`), and re-enter `Waiting for 1 background task` (NOT get stuck Working...).
    std::fs::write(&still_running_file, "still_running\n").expect("write still_running flag");
    assert_wait_sync(
        Duration::from_secs(15),
        || is_waiting_bg_cmd("STILL_RUNNING_CHECKED"),
        "Phase 2: after NotificationTimeoutSeconds alert, background shell tool must remain Running, STILL_RUNNING_CHECKED must finalize, and session must re-enter Waiting for 1 background task",
    )
    .await;

    // Phase 3: Genuine completion arrives -> background shell tool completes and session settles Idle.
    std::fs::write(&finish_file, "finish\n").expect("write finish flag");
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let idle_clean = find_agent_card(&core, &host_id, &agent_id).is_some_and(|a| {
                !a.is_running
                    && !a.has_background_tasks
                    && !a.has_armed_timers
                    && !a.is_background_waiting
                    && !a.has_pending_async_work
                    && a.status_label == "Idle"
            });
            let st = core.agent_stage(&host_id, &agent_id);
            let bg_completed = collect_stage_items(&st).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::ToolCall {
                        call_id,
                        status: ToolCallStatus::Completed,
                        background_task: Some(_),
                        ..
                    } if call_id.starts_with("call_bg_cmd_")
                )
            });
            idle_clean
                && bg_completed
                && stage_settled_with_text(&core, &host_id, &agent_id, "BG_CMD_FINISHED")
        },
        "Phase 3: genuine finish must complete background shell tool and settle cleanly to Idle",
    )
    .await;

    let reply_ids = collect_settled_assistant_replies(&core.agent_stage(&host_id, &agent_id));
    let started_entry = reply_ids
        .iter()
        .find(|(_, txt)| txt.contains("BG_CMD_STARTED"))
        .expect("BG_CMD_STARTED present");
    let checked_entry = reply_ids
        .iter()
        .find(|(_, txt)| txt.contains("STILL_RUNNING_CHECKED"))
        .expect("STILL_RUNNING_CHECKED present");
    let finished_entry = reply_ids
        .iter()
        .find(|(_, txt)| txt.contains("BG_CMD_FINISHED"))
        .expect("BG_CMD_FINISHED present");
    assert_ne!(started_entry.0, checked_entry.0);
    assert_ne!(checked_entry.0, finished_entry.0);
    assert_ne!(started_entry.0, finished_entry.0);

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 19: Ghost Subagent & Mid-Turn Coalesce Split Regression
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_19_archive_while_spawning_no_ghost_subagent_and_no_close_echo() {
    init_orbit_exe_override();
    ensure_mock_claude_installed();
    let home = new_temp_dir("p19_h");
    let work = new_temp_dir("p19_w");
    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c19.db").await;

    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "ECHO=PARENT_P19_READY",
        None,
    );
    let parent_id = wait_real_agent_by_provider(
        &core,
        &host_id,
        ProviderKind::ClaudeCode,
        false,
        true,
        Duration::from_secs(12),
        "parent agent must be created",
    )
    .await;
    wait_stage_settled(
        &core,
        &host_id,
        &parent_id,
        "REPLY=PARENT_P19_READY",
        Duration::from_secs(12),
        "parent must finish initial turn",
    )
    .await;

    // Phase A: Caller spawns R1 (notify_on_finish=true), archives R1 mid-flight, and spawns R2 (wait=true).
    // Assert zero "was closed" echo lands in parent's timeline and no dangling finish subscription remains.
    let spawn_r1 = exec_tool_ok(
        &rt,
        Some(&parent_id),
        "create_agent",
        serde_json::json!({
            "provider": "claude_code",
            "cwd": work.to_string_lossy(),
            "title": "Debate R1",
            "initial_prompt": "SLEEP_MS=600 ECHO=R1_DONE",
            "notify_on_finish": true
        }),
    )
    .await;
    let r1_id = spawn_r1.structured["agent_id"]
        .as_str()
        .expect("r1 agent_id")
        .to_string();

    exec_tool_ok(
        &rt,
        Some(&parent_id),
        "orbit_agent",
        serde_json::json!({ "action": "archive", "agent_id": r1_id }),
    )
    .await;

    let spawn_r2 = exec_tool_ok(
        &rt,
        Some(&parent_id),
        "create_agent",
        serde_json::json!({
            "provider": "claude_code",
            "cwd": work.to_string_lossy(),
            "title": "Debate R2",
            "initial_prompt": "ECHO=R2_DONE",
            "notify_on_finish": false,
            "wait": true,
            "timeout_seconds": 20
        }),
    )
    .await;
    assert_eq!(spawn_r2.structured["outcome"], "completed");
    assert!(
        spawn_r2.structured["last_assistant_message"]
            .as_str()
            .is_some_and(|s| s.contains("REPLY=R2_DONE")),
        "expected R2 reply in barrier result, got: {}",
        spawn_r2.structured
    );
    let r2_id = spawn_r2.structured["agent_id"]
        .as_str()
        .expect("r2 agent_id")
        .to_string();

    // Give any would-be background finish watch plenty of time to misfire; confirm zero close echoes.
    tokio::time::sleep(Duration::from_millis(800)).await;
    assert!(
        !rt.store
            .has_finish_subscriptions_for_caller(&parent_id)
            .expect("check subs"),
        "caller-initiated archive of R1 + barrier wait on R2 must leave zero dangling finish subscriptions"
    );
    let (events_a, _) = rt
        .store
        .fetch_timeline_since(&parent_id, 0, 500)
        .expect("timeline A");
    let has_close_echo = events_a.iter().any(|ev| match &ev.payload {
        TimelinePayload::AgentMessage { text, event, .. } => {
            text.contains("was closed")
                || text.contains("was archived")
                || event.as_deref() == Some("was closed")
        }
        _ => false,
    });
    assert!(
        !has_close_echo,
        "archiving child R1 from parent must never inject 'was closed' echo into parent timeline"
    );

    // Phase B: Replay the exact production coalesce-split + orphan-timer scenario:
    // Active turn starts -> Subagent ToolCall(call_r2_split, child=None, Running) ->
    // Queued mid-turn AgentMessage(blocking_turn_id=Some(...)) ->
    // Subagent ToolCall(call_r2_split, child=Some(r2_id), Completed) ->
    // Parent archives R2 and arms conditional timer (waiting:1 timer).
    core.send_prompt(&host_id, &parent_id, "SLEEP_MS=800 ECHO=ACTIVE_P19_SPLIT");
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            rt.store
                .get_agent(&parent_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Running { .. }))
                && rt
                    .store
                    .fetch_timeline_tail_budgeted(&parent_id, 4, usize::MAX)
                    .ok()
                    .is_some_and(|(evs, _)| {
                        evs.iter().any(|e| {
                            matches!(
                                &e.payload,
                                TimelinePayload::UserPrompt { text, .. }
                                    if text.contains("ACTIVE_P19_SPLIT")
                            )
                        })
                    })
        },
        "parent must enter running turn with ACTIVE_P19_SPLIT UserPrompt persisted",
    )
    .await;

    let parent_now = rt
        .store
        .get_agent(&parent_id)
        .expect("get parent")
        .expect("parent exists");
    let epoch = parent_now.timeline_epoch as u32;
    let active_turn_id = match &parent_now.status {
        AgentStatus::Running { turn_id } => Some(turn_id.clone()),
        _ => None,
    };

    for payload in [
        TimelinePayload::ToolCall {
            call_id: "call_r2_split".into(),
            status: ToolCallStatus::Running,
            detail: ToolCallDetail::Subagent {
                child_agent_id: None,
                role: "Debate R2 Split".into(),
                prompt_preview: "Run R2".into(),
                provider: None,
                model: None,
                error_preview: None,
            },
            background_task: None,
        },
        TimelinePayload::AgentMessage {
            message_id: "am_queued_split_mid".into(),
            kind: orbit_protocol::AgentMessageKind::FinishNotification,
            source_agent_id: Some(r1_id.clone()),
            source_host_id: None,
            source_title: Some("Debate R1".into()),
            event: Some("finished".into()),
            text: "queued mid turn".into(),
            permission_context: None,
            delivery_status: Some(AgentMessageDeliveryStatus::Queued),
            delivery_turn_id: None,
            blocking_turn_id: Some(active_turn_id.clone().unwrap_or_else(|| "turn_mid".into())),
            queued_at_ms: Some(1_700_000_000_000),
            dispatched_at_ms: None,
            settled_at_ms: None,
        },
        TimelinePayload::ToolCall {
            call_id: "call_r2_split".into(),
            status: ToolCallStatus::Completed,
            detail: ToolCallDetail::Subagent {
                child_agent_id: Some(r2_id.clone()),
                role: "Debate R2 Split".into(),
                prompt_preview: "Run R2".into(),
                provider: None,
                model: None,
                error_preview: None,
            },
            background_task: None,
        },
    ] {
        let ev = rt
            .store
            .append_timeline_event(&parent_id, epoch, active_turn_id.as_deref(), payload)
            .expect("append live event");
        let _ = rt
            .orchestrator
            .broadcast_tx
            .send(DaemonBroadcast::TimelineLive(ev.into()));
    }

    let _ = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&parent_id),
        "orbit_agent",
        serde_json::json!({ "action": "archive", "agent_id": r2_id }),
    )
    .await;

    let settled_split = wait_until_sync(Duration::from_secs(12), || {
        stage_settled_with_text(&core, &host_id, &parent_id, "STREAMING=ACTIVE_P19_SPLIT")
    })
    .await;
    if !settled_split {
        let detail_dbg = find_agent_card(&core, &host_id, &parent_id).map(|a| {
            (
                a.status,
                a.is_running,
                a.is_foreground_running,
                a.latest_seq,
            )
        });
        let store_evs = rt.store.fetch_timeline_since(&parent_id, 0, 500).ok();
        let stage_dbg = core.agent_stage(&host_id, &parent_id);
        panic!(
            "parent active turn must settle: detail={detail_dbg:?}, turns={}, store_tail={:?}",
            stage_dbg.turns.len(),
            store_evs.map(|(v, _)| v.into_iter().rev().take(6).collect::<Vec<_>>())
        );
    }

    // Arm conditional timer so parent enters `AutonomousWakeup { source: "waiting:1 timer" }`
    exec_tool_ok(
        &rt,
        Some(&parent_id),
        "orbit_timer",
        serde_json::json!({
            "action": "create",
            "duration_seconds": 60,
            "condition": "never",
            "prompt": "check"
        }),
    )
    .await;

    wait_agent_card(
        &core,
        &host_id,
        &parent_id,
        Duration::from_secs(10),
        |a| a.has_armed_timers && !a.has_running_subagents && !a.is_foreground_running,
        "parent waiting on timer must report has_armed_timers=true and has_running_subagents=false",
    )
    .await;

    // 1. Daemon store coalescing must have collapsed `call_r2_split` across the queued AgentMessage!
    let (events_b, _) = rt
        .store
        .fetch_timeline_since(&parent_id, 0, 500)
        .expect("timeline B");
    let matching_calls: Vec<_> = events_b
        .iter()
        .filter(|ev| {
            matches!(
                &ev.payload,
                TimelinePayload::ToolCall { call_id, .. } if call_id == "call_r2_split"
            )
        })
        .collect();
    assert_eq!(
        matching_calls.len(),
        1,
        "queued mid-turn AgentMessage must NOT split call_r2_split coalescing: {matching_calls:?}"
    );
    assert!(
        matches!(
            &matching_calls[0].payload,
            TimelinePayload::ToolCall {
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::Subagent { child_agent_id: Some(cid), .. },
                ..
            } if cid == &r2_id
        ),
        "coalesced ToolCall must hold final Completed state with child_agent_id"
    );

    // 2. OrbitAppCore stage insights + fleet lineage must show 0 running/ghost subagents!
    let final_stage = core.agent_stage(&host_id, &parent_id);
    let running_subs: Vec<_> = final_stage
        .insights
        .subagents
        .iter()
        .filter(|s| s.status == ToolCallStatus::Running)
        .collect();
    assert!(
        running_subs.is_empty(),
        "must have zero running ghost subagents when timer-waiting parent has no active children: {running_subs:?}"
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 20: FinishSubscription Orphan Leak, Mutual Peer Cycle Deadlock &
//             False "Working" State on Idle Sibling Peers
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_20_message_peer_no_orphan_sub_no_cycle_deadlock_and_no_false_working() {
    init_orbit_exe_override();
    ensure_mock_claude_installed();
    let home = new_temp_dir("p20_h");
    let work = new_temp_dir("p20_w");
    let cwd_str = work.to_string_lossy().to_string();
    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c20.db").await;

    // 1. Create two independent top-level sibling conversations (@alpha and @beta) in the same workspace.
    let mut alpha_req = app_create_agent_req(
        &host_id,
        &cwd_str,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "ECHO=ALPHA_P20_READY",
    );
    alpha_req.handle = Some("alpha".into());
    core.create_agent_with_profile(alpha_req, None);
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            core.host_detail(&host_id).is_some_and(|d| {
                d.agents.iter().any(|a| {
                    !a.agent_id.starts_with("opt_")
                        && a.handle.as_deref() == Some("alpha")
                        && !a.is_running
                        && a.latest_seq > 0
                })
            })
        },
        "@alpha must finish initial turn",
    )
    .await;
    let alpha_card = core
        .host_detail(&host_id)
        .expect("detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.handle.as_deref() == Some("alpha"))
        .expect("alpha card");
    let alpha_id = alpha_card.agent_id.clone();
    let ws_id = alpha_card.workspace_id.clone();

    let mut beta_req = app_create_agent_req(
        &host_id,
        &cwd_str,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "ECHO=BETA_P20_READY",
    );
    beta_req.workspace_id = Some(&ws_id);
    beta_req.handle = Some("beta".into());
    core.create_agent_with_profile(beta_req, None);
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            core.host_detail(&host_id).is_some_and(|d| {
                d.agents.iter().any(|a| {
                    !a.agent_id.starts_with("opt_")
                        && a.handle.as_deref() == Some("beta")
                        && !a.is_running
                        && a.latest_seq > 0
                })
            })
        },
        "@beta must finish initial turn in same workspace",
    )
    .await;
    let beta_card = core
        .host_detail(&host_id)
        .expect("detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.handle.as_deref() == Some("beta"))
        .expect("beta card");
    let beta_id = beta_card.agent_id.clone();
    assert_eq!(beta_card.workspace_id, ws_id);
    core.open_agent_timeline(&host_id, &alpha_id);
    core.open_agent_timeline(&host_id, &beta_id);

    // Phase A: `message_peer` without explicit `notify_on_finish` defaults to `false` -> 0 subs,
    // no working spinner on idle @alpha while @beta runs.
    let msg_default = exec_tool_ok(
        &rt,
        Some(&alpha_id),
        "message_peer",
        serde_json::json!({
            "workspace_id": ws_id,
            "handle": "beta",
            "message": "SLEEP_MS=600 ECHO=BETA_DEFAULT_PING"
        }),
    )
    .await;
    assert_eq!(
        msg_default.structured["notify_on_finish"],
        serde_json::json!(false),
        "message_peer must default notify_on_finish to false"
    );
    assert!(
        rt.store
            .list_finish_subscriptions()
            .expect("list subs")
            .is_empty(),
        "default message_peer must not register a finish subscription"
    );
    let beta_default_settled = wait_until_sync(Duration::from_secs(15), || {
        stage_settled_with_text(&core, &host_id, &beta_id, "BETA_DEFAULT_PING")
    })
    .await;
    if !beta_default_settled {
        let evs = rt.store.fetch_timeline_since(&beta_id, 0, 200).ok();
        let detail = core.host_detail(&host_id);
        panic!("@beta must settle default message_peer turn; detail={detail:?}, beta_evs={evs:?}");
    }
    let alpha_after_default = find_agent_card(&core, &host_id, &alpha_id).expect("alpha");
    assert!(
        !alpha_after_default.is_running && !alpha_after_default.has_pending_async_work,
        "idle @alpha must not show working state after default message_peer"
    );

    // Phase B: Exact devbox repro — 4 repeated `message_peer(notify_on_finish=true)` calls to
    // a busy sibling peer must leave strictly 1 SQLite row (0 orphans), MUST NOT mark idle
    // @alpha as `has_pending_async_work=true` while @beta is running, and MUST still deliver
    // the async wakeup and drain to 0 rows when @beta finishes!
    exec_tool_ok(
        &rt,
        Some(&alpha_id),
        "message_peer",
        serde_json::json!({
            "workspace_id": ws_id,
            "handle": "beta",
            "message": "SLEEP_MS=1000 ECHO=BETA_SLOW_1",
            "notify_on_finish": true
        }),
    )
    .await;
    for idx in 2..=4u32 {
        exec_tool_ok(
            &rt,
            Some(&alpha_id),
            "message_peer",
            serde_json::json!({
                "workspace_id": ws_id,
                "handle": "beta",
                "message": format!("ECHO=BETA_SLOW_{idx}"),
                "notify_on_finish": true
            }),
        )
        .await;
    }

    // Confirm strictly 1 active subscription row for `(alpha, beta)` — zero orphan leak!
    let alpha_subs = rt
        .store
        .list_finish_subscriptions_for_caller(&alpha_id)
        .expect("list alpha subs");
    assert_eq!(
        alpha_subs.len(),
        1,
        "4 repeated message_peer(notify_on_finish=true) calls must replace in place with 1 row, got: {alpha_subs:?}"
    );

    // Wait until @beta is observed running, and assert idle @alpha stays non-working!
    wait_agent_card(
        &core,
        &host_id,
        &beta_id,
        Duration::from_secs(6),
        |a| a.is_running,
        "@beta should enter Running while processing slow peer turn",
    )
    .await;
    let alpha_summary_raw = rt.store.get_agent(&alpha_id).expect("get").expect("alpha");
    let enriched_alpha = rt
        .orchestrator
        .enrich_agent_summaries_async_work(vec![alpha_summary_raw])
        .await;
    assert!(
        !enriched_alpha[0].has_pending_async_work,
        "idle sibling @alpha waiting on visible peer @beta must report has_pending_async_work=false"
    );
    let alpha_card_mid = find_agent_card(&core, &host_id, &alpha_id).expect("alpha card mid");
    assert!(
        !alpha_card_mid.is_running && !alpha_card_mid.has_pending_async_work,
        "OrbitAppCore sidebar card for idle sibling @alpha must not spin while @beta runs"
    );

    let both_idle_no_subs = || {
        let subs_empty = rt
            .store
            .list_finish_subscriptions()
            .map(|v| v.is_empty())
            .unwrap_or(false);
        let a_ok = find_agent_card(&core, &host_id, &alpha_id)
            .is_some_and(|a| !a.is_running && !a.has_pending_async_work);
        let b_ok = find_agent_card(&core, &host_id, &beta_id)
            .is_some_and(|a| !a.is_running && !a.has_pending_async_work);
        subs_empty && a_ok && b_ok
    };

    // Wait for @beta to finish and @alpha's finish subscription to deliver & clear to 0 rows.
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            if !both_idle_no_subs() {
                return false;
            }
            rt.store
                .fetch_timeline_since(&alpha_id, 0, 500)
                .map(|(evs, _)| {
                    evs.iter().any(|ev| {
                        matches!(
                            &ev.payload,
                            TimelinePayload::AgentMessage {
                                kind: orbit_protocol::AgentMessageKind::FinishNotification,
                                source_agent_id: Some(src),
                                event: Some(evt),
                                ..
                            } if src == &beta_id && evt == "finished"
                        )
                    })
                })
                .unwrap_or(false)
        },
        "Phase B must deliver @beta finish notification to @alpha and clear all finish_subscriptions to 0",
    )
    .await;

    // Phase C: Mutual `message_peer(notify_on_finish=true)` cycle (@alpha <-> @beta) must settle
    // cleanly with 0 rows left and without deadlocking `orbit_agent(action="wait")`.
    let _ = tokio::join!(
        exec_tool_ok(
            &rt,
            Some(&alpha_id),
            "message_peer",
            serde_json::json!({
                "workspace_id": ws_id,
                "handle": "beta",
                "message": "SLEEP_MS=400 ECHO=MUTUAL_BETA",
                "notify_on_finish": true
            }),
        ),
        exec_tool_ok(
            &rt,
            Some(&beta_id),
            "message_peer",
            serde_json::json!({
                "workspace_id": ws_id,
                "handle": "alpha",
                "message": "SLEEP_MS=400 ECHO=MUTUAL_ALPHA",
                "notify_on_finish": true
            }),
        )
    );

    assert_wait_sync(
        Duration::from_secs(20),
        both_idle_no_subs,
        "mutual @alpha <-> @beta finish subscriptions must settle cleanly with zero deadlock",
    )
    .await;

    // Also verify `orbit_agent(action="wait")` from @alpha on @beta does not deadlock when
    // @beta holds a reverse FinishSubscription pointing back at @alpha.
    rt.store
        .upsert_finish_subscription(&orbit_store::StoredFinishSubscription {
            id: "fs_wait_cycle_ba".into(),
            caller_agent_id: beta_id.clone(),
            child_agent_id: alpha_id.clone(),
            target_host_id: None,
            require_parent_owner: false,
            delivered_perm_ids: Vec::new(),
            created_at: chrono::Utc::now(),
            min_settled_seq: None,
        })
        .expect("seed reverse sub");
    let wait_res = exec_tool_ok(
        &rt,
        Some(&alpha_id),
        "orbit_agent",
        serde_json::json!({
            "action": "wait",
            "agent_id": beta_id,
            "timeout_seconds": 5
        }),
    )
    .await;
    assert_eq!(
        wait_res.structured["timed_out"],
        serde_json::json!(false),
        "orbit_agent(wait) must not deadlock on a reverse peer subscription: {}",
        wait_res.structured
    );
    let _ = rt.store.delete_finish_subscription("fs_wait_cycle_ba");

    // Phase D: Owned hidden subagent parity + repeated `send_agent_prompt` zero orphans!
    let spawn_sub = exec_tool_ok(
        &rt,
        Some(&alpha_id),
        "create_agent",
        serde_json::json!({
            "provider": "claude_code",
            "cwd": work.to_string_lossy(),
            "title": "Hidden Sub P20",
            "initial_prompt": "SLEEP_MS=900 ECHO=SUB_P20_1",
            "notify_on_finish": true
        }),
    )
    .await;
    let sub_id = spawn_sub.structured["agent_id"]
        .as_str()
        .expect("sub agent_id")
        .to_string();

    // Send a second follow-up prompt with notify_on_finish=true while subagent is still running.
    exec_tool_ok(
        &rt,
        Some(&alpha_id),
        "send_agent_prompt",
        serde_json::json!({
            "agent_id": sub_id,
            "prompt": "ECHO=SUB_P20_2",
            "notify_on_finish": true
        }),
    )
    .await;
    assert_eq!(
        rt.store
            .list_finish_subscriptions_for_caller(&alpha_id)
            .expect("list alpha sub")
            .len(),
        1,
        "create_agent + send_agent_prompt on same child must keep strictly 1 subscription row"
    );

    // While owned hidden subagent runs, parent @alpha MUST report `has_pending_async_work=true`!
    wait_agent_card(
        &core,
        &host_id,
        &alpha_id,
        Duration::from_secs(6),
        |a| a.has_pending_async_work,
        "parent @alpha MUST retain has_pending_async_work=true while owned hidden subagent runs",
    )
    .await;

    // Once owned subagent completes and @alpha processes the wakeup, everything clears cleanly.
    assert_wait_sync(
        Duration::from_secs(20),
        || {
            let subs_empty = rt
                .store
                .list_finish_subscriptions()
                .map(|v| v.is_empty())
                .unwrap_or(false);
            let alpha_clean = find_agent_card(&core, &host_id, &alpha_id)
                .is_some_and(|a| !a.is_running && !a.has_pending_async_work);
            subs_empty && alpha_clean
        },
        "parent @alpha must settle with 0 subscriptions and has_pending_async_work=false after owned subagent finishes",
    )
    .await;

    drop_core(core).await;
    drop(rt);
}

/// Pitfall 21: Session State Consistency SSOT across daemon hot-restart:
/// 1. Cross-turn background tool (`schedule` started in Turn 1, completed in `bgwait_*`) settled to
///    `Idle` MUST NEVER resurrect as phantom `Running` on cold reattach;
/// 2. Pre-contaminated phantom `Running { old_turn }` left by an older daemon at the exact same
///    `(source_shim_gen, source_shim_seq)` as the preceding `Idle` MUST self-heal cleanly to `Idle`;
/// 3. A genuine silent long-thinking turn (`WAIT_FILE` with zero model output frames) MUST survive
///    daemon hot-restart as `Running` (never falsely dropped to `Idle`) and complete cleanly once
///    unblocked;
/// 4. Clicking Stop (`interrupt_agent`) on a silent turn settles cleanly to `Idle` with
///    `foreground_started_at_ms == None`.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pitfall_21_session_state_ssot_no_phantom_resurrection_self_heal_and_silent_thinking() {
    ensure_mock_antigravity_with_data_dir();

    let home = new_temp_dir("p21_h");
    let work = new_temp_dir("p21_w");
    init_git_repo(&work);
    let work_str = work.to_string_lossy().to_string();

    let wake_file = home.join("p21_bg_wake.flag");
    let silent_gate = home.join("p21_silent_gate.flag");
    let stop_gate = home.join("p21_stop_gate.flag");

    // Daemon #1: spawn 3 Antigravity sessions backed by live detached `orbit shim` processes.
    let home_rt1 = home.to_path_buf();
    let work_rt1 = work_str.clone();
    let wake_rt1 = wake_file.clone();
    let silent_gate_rt1 = silent_gate.clone();
    let (idle_bg_id, contaminated_id, silent_id) =
        tokio::task::spawn_blocking(move || -> (String, String, String) {
            let rt1_tokio = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .expect("build rt1");
            let out = rt1_tokio.block_on(async {
                let (_addr, rt1, core1, host_id1) =
                    start_daemon_and_core(&home_rt1, "c21_1.db").await;

                // 1) Agent that runs a real cross-turn `schedule` timer (`OPEN_RPC_WAKE_FILE`)
                //    and settles to `Idle` once the timer fires.
                core1.create_agent(
                    &host_id1,
                    &work_rt1,
                    ProviderKind::Antigravity,
                    SessionMode::FullAccess,
                    &format!("OPEN_RPC_WAKE_FILE={}", wake_rt1.display()),
                    None,
                );
                assert_wait_sync(
                    Duration::from_secs(12),
                    || {
                        rt1.store
                            .list_agents_filtered(None, false, false, None)
                            .unwrap_or_default()
                            .into_iter()
                            .any(|a| a.status.is_waiting())
                    },
                    "idle_bg agent must enter waiting:* after scheduling timer",
                )
                .await;
                let idle_bg_id = rt1
                    .store
                    .list_agents_filtered(None, false, false, None)
                    .expect("list")
                    .into_iter()
                    .find(|a| a.status.is_waiting())
                    .expect("bg waiting agent")
                    .agent_id;
                std::fs::write(&wake_rt1, "go").expect("trigger timer wake");
                assert_wait_sync(
                    Duration::from_secs(15),
                    || {
                        rt1.store
                            .get_agent(&idle_bg_id)
                            .ok()
                            .flatten()
                            .is_some_and(|a| a.status == AgentStatus::Idle)
                    },
                    "idle_bg agent must settle to Idle after cross-turn schedule completion",
                )
                .await;

                // 2) Agent that settles cleanly to Idle (will be pre-contaminated with a phantom
                //    `Running { old_turn }` before Daemon #2 starts).
                core1.create_agent(
                    &host_id1,
                    &work_rt1,
                    ProviderKind::Antigravity,
                    SessionMode::FullAccess,
                    "ECHO=P21_CONTAMINATED",
                    None,
                );
                assert_wait_sync(
                    Duration::from_secs(12),
                    || {
                        rt1.store
                            .list_agents_filtered(None, false, false, None)
                            .unwrap_or_default()
                            .into_iter()
                            .any(|a| {
                                a.agent_id != idle_bg_id
                                    && a.status == AgentStatus::Idle
                                    && a.latest_seq >= 2
                            })
                    },
                    "contaminated agent must settle to Idle",
                )
                .await;
                let contaminated_id = rt1
                    .store
                    .list_agents_filtered(None, false, false, None)
                    .expect("list")
                    .into_iter()
                    .find(|a| a.agent_id != idle_bg_id && a.status == AgentStatus::Idle)
                    .expect("contaminated agent")
                    .agent_id;

                // 3) Agent running a genuine silent long-thinking turn (zero output frames yet).
                core1.create_agent(
                    &host_id1,
                    &work_rt1,
                    ProviderKind::Antigravity,
                    SessionMode::FullAccess,
                    &format!(
                        "WAIT_FILE={} ECHO=P21_SILENT_DONE",
                        silent_gate_rt1.display()
                    ),
                    None,
                );
                assert_wait_sync(
                    Duration::from_secs(12),
                    || {
                        rt1.store
                            .list_agents_filtered(None, false, false, None)
                            .unwrap_or_default()
                            .into_iter()
                            .any(|a| {
                                a.agent_id != idle_bg_id
                                    && a.agent_id != contaminated_id
                                    && matches!(a.status, AgentStatus::Running { .. })
                            })
                    },
                    "silent thinking agent must enter Running while waiting on WAIT_FILE",
                )
                .await;
                let silent_id = rt1
                    .store
                    .list_agents_filtered(None, false, false, None)
                    .expect("list")
                    .into_iter()
                    .find(|a| a.agent_id != idle_bg_id && a.agent_id != contaminated_id)
                    .expect("silent agent")
                    .agent_id;

                // Give shim cursor boundaries a brief beat to flush before simulated hot-restart.
                tokio::time::sleep(Duration::from_millis(250)).await;
                drop_core(core1).await;
                drop(rt1);
                (idle_bg_id, contaminated_id, silent_id)
            });
            drop(rt1_tokio);
            out
        })
        .await
        .expect("rt1 join");

    // Pre-contaminate `contaminated_id` with the exact old-daemon phantom Running pattern:
    // `Running { old_turn }` appended at the EXACT SAME `(source_shim_gen, source_shim_seq)`
    // as the preceding `Idle` row, with zero new prompt/activity!
    {
        let store = OrbitStore::open(home.join("orbit.db")).expect("open orbit.db");
        let (events, _) = store
            .fetch_timeline_since(&contaminated_id, 0, 200)
            .expect("fetch contaminated events");
        let old_turn_id = events
            .iter()
            .find_map(|e| e.turn_id.clone())
            .expect("contaminated agent must have prior turn_id");
        let (cursor_opt, sgen) = store
            .ensure_agent_shim_generation(&contaminated_id, "fallback")
            .expect("shim gen");
        let sseq = store
            .max_settled_status_shim_seq(&contaminated_id, &sgen)
            .expect("max settled")
            .max(cursor_opt.unwrap_or(0));
        assert!(
            sseq > 0,
            "contaminated agent must have persisted shim seq > 0"
        );
        store
            .append_timeline_event_deduped_with_shim_source(
                &contaminated_id,
                1,
                Some(&old_turn_id),
                TimelinePayload::StatusChanged {
                    status: AgentStatus::Running {
                        turn_id: old_turn_id.clone(),
                    },
                },
                sseq,
                &sgen,
            )
            .expect("inject phantom Running");
        assert!(matches!(
            store
                .get_agent(&contaminated_id)
                .expect("get")
                .expect("some")
                .status,
            AgentStatus::Running { .. }
        ));
    }

    // Daemon #2 hot-restarts on the exact same `$ORBIT_HOME`, reattaching all 3 live shims.
    let (_addr2, rt2, core2, host_id2) = start_daemon_and_core(&home, "c21_2.db").await;
    core2.open_agent_timeline(&host_id2, &silent_id);
    core2.open_agent_timeline(&host_id2, &contaminated_id);
    core2.open_agent_timeline(&host_id2, &idle_bg_id);

    let is_db_and_card_idle = |id: &str| {
        let db_idle =
            rt2.store.get_agent(id).ok().flatten().is_some_and(|a| {
                a.status == AgentStatus::Idle && a.foreground_started_at_ms.is_none()
            });
        let card_idle = find_agent_card(&core2, &host_id2, id)
            .is_some_and(|a| !a.is_running && !a.is_foreground_running);
        db_idle && card_idle
    };

    // 1. Pre-contaminated session MUST self-heal to Idle cleanly on automatic boot cold reattach!
    assert_wait_sync(
        Duration::from_secs(10),
        || is_db_and_card_idle(&contaminated_id),
        "pre-contaminated phantom Running session MUST self-heal to Idle on cold reattach",
    )
    .await;

    // 2. Idle cross-turn background-tool session MUST remain Idle (ZERO phantom resurrection)!
    tokio::time::sleep(Duration::from_millis(500)).await;
    let idle_bg_after = rt2
        .store
        .get_agent(&idle_bg_id)
        .expect("get idle_bg")
        .expect("some");
    assert_eq!(
        idle_bg_after.status,
        AgentStatus::Idle,
        "cross-turn schedule Idle session MUST NEVER resurrect into Running across hot-restart"
    );
    assert!(idle_bg_after.foreground_started_at_ms.is_none());

    // 3. Genuine silent long-thinking session MUST remain Running across hot-restart,
    //    preserve `foreground_started_at_ms`, and settle cleanly once unblocked!
    let silent_mid = rt2
        .store
        .get_agent(&silent_id)
        .expect("get silent")
        .expect("some");
    assert!(
        matches!(silent_mid.status, AgentStatus::Running { .. }),
        "genuine silent long-thinking turn MUST NOT falsely drop to Idle on cold reattach, got {:?}",
        silent_mid.status
    );
    assert!(
        silent_mid.foreground_started_at_ms.is_some(),
        "genuine silent Running turn must preserve foreground_started_at_ms"
    );

    std::fs::write(&silent_gate, "release").expect("unblock silent thinking turn");
    wait_stage_settled(
        &core2,
        &host_id2,
        &silent_id,
        "REPLY=P21_SILENT_DONE",
        Duration::from_secs(15),
        "genuine silent long-thinking turn must finish and settle to Idle once unblocked",
    )
    .await;

    // 4. Stop (`interrupt_agent`) on a silent Running turn MUST always settle to Idle!
    core2.send_prompt(
        &host_id2,
        &idle_bg_id,
        &format!("WAIT_FILE={} ECHO=P21_SHOULD_STOP", stop_gate.display()),
    );
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            rt2.store
                .get_agent(&idle_bg_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Running { .. }))
        },
        "idle_bg agent must enter Running for Stop test",
    )
    .await;
    core2.interrupt_agent(&host_id2, &idle_bg_id);
    assert_wait_sync(
        Duration::from_secs(15),
        || is_db_and_card_idle(&idle_bg_id),
        "clicking Stop on a silent Running turn MUST reliably settle back to Idle",
    )
    .await;

    // Cleanly archive all 3 test agents so detached shims exit without leaking processes.
    for aid in [&idle_bg_id, &contaminated_id, &silent_id] {
        let _ = rt2.orchestrator.archive_agent(aid).await;
    }
    drop_core(core2).await;
    drop(rt2);
}

// ============================================================================
// PITFALL 22: Activity State Machine Orthogonality — Schedule Hijack Fix,
// Native Subagent Wait Without Background-Task Contamination, Thinking vs Working
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_22_activity_state_machine_schedule_hijack_and_native_subagent_wait() {
    ensure_mock_antigravity_with_data_dir();

    let home = new_temp_dir("p22_h");
    let work = new_temp_dir("p22_w");
    let work_str = work.to_string_lossy().to_string();
    let timer_gate = work.join("p22_timer_gate.flag");
    let subagent_gate = work.join("p22_subagent_gate.flag");
    let think_gate = work.join("p22_think_gate.flag");
    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "c22.db").await;

    // Scenario A: Exact reproduction of the 40-min watchdog schedule hijack incident
    // (`Failed` 30s schedule + 40m `task` written in transcript before ACP `call_40m`).
    // Must enter `AgentStatus::Waiting { waiting_on: { timers: 1 } }` -> `WaitingForTimer`
    // (NEVER stuck in `Running` / `Thinking`) and immediately deliver a concurrent prompt!
    core.create_agent(
        &host_id,
        &work_str,
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        &format!(
            "OPEN_RPC_FAILED_THEN_LONG_TIMER_FILE={}",
            timer_gate.display()
        ),
        None,
    );
    let timer_ag_id = wait_real_agent_by_provider(
        &core,
        &host_id,
        ProviderKind::Antigravity,
        false,
        true,
        Duration::from_secs(15),
        "p22 timer agent must be created",
    )
    .await;

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let db_ok = rt
                .store
                .get_agent(&timer_ag_id)
                .ok()
                .flatten()
                .is_some_and(|a| {
                    matches!(
                        a.status,
                        AgentStatus::Waiting { waiting_on, .. }
                            if waiting_on.timers == 1
                                && waiting_on.background_tasks == 0
                                && waiting_on.subagents == 0
                    )
                });
            let card_ok = find_agent_card(&core, &host_id, &timer_ag_id).is_some_and(|c| {
                c.activity_state == orbit_protocol::AgentActivityState::WaitingForTimer
                    && c.foreground_phase.is_none()
                    && !c.is_running
                    && !c.is_foreground_running
                    && c.has_armed_timers
                    && !c.has_background_tasks
            });
            db_ok && card_ok
        },
        "40m schedule after failed 30s schedule must enter WaitingForTimer without sticking in Running",
    )
    .await;

    // Deliver a concurrent prompt while the 40m timer RPC is still open -> must NOT stay queued!
    core.send_prompt(&host_id, &timer_ag_id, "ECHO=PEER_UNBLOCKED_40M");
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let stage = core.agent_stage(&host_id, &timer_ag_id);
            let replied = stage.turns.iter().any(|t| {
                t.live_segments.iter().any(|s| {
                    matches!(
                        s,
                        orbit_client_core::stage::TurnLiveSegmentView::AssistantMessage {
                            item: TimelineItemView::AssistantMessage { text, streaming: false, .. },
                            ..
                        } if text.contains("REPLY=PEER_UNBLOCKED_40M")
                    )
                })
            });
            let back_waiting = find_agent_card(&core, &host_id, &timer_ag_id).is_some_and(|c| {
                c.activity_state == orbit_protocol::AgentActivityState::WaitingForTimer
            });
            replied && back_waiting
        },
        "concurrent prompt during WaitingForTimer must deliver immediately and return to WaitingForTimer",
    )
    .await;

    // Scenario B: Native `invoke_subagent` wait with ZERO background tasks -> must enter
    // `WaitingForSubagent` (`is_background_waiting == false`, `has_background_tasks == false`,
    // ZERO synthetic background task card in `insights.background_tasks`) and accept prompts!
    core.create_agent(
        &host_id,
        &work_str,
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        &format!(
            "OPEN_RPC_SUBAGENT_WAIT_FILE={} SUBAGENT_WAIT_ID=sub_p22_native",
            subagent_gate.display()
        ),
        None,
    );
    let mut sub_ag_id_opt: Option<String> = None;
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            sub_ag_id_opt = rt
                .store
                .list_agents_filtered(None, false, false, None)
                .unwrap_or_default()
                .into_iter()
                .find(|a| a.agent_id != timer_ag_id)
                .map(|a| a.agent_id);
            sub_ag_id_opt.is_some()
        },
        "p22 subagent-wait agent must be created",
    )
    .await;
    let sub_ag_id = sub_ag_id_opt.expect("sub_ag_id populated");
    core.open_agent_timeline(&host_id, &sub_ag_id);

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let db_ok = rt
                .store
                .get_agent(&sub_ag_id)
                .ok()
                .flatten()
                .is_some_and(|a| {
                    matches!(
                        a.status,
                        AgentStatus::Waiting { waiting_on, .. }
                            if waiting_on.subagents >= 1
                                && waiting_on.background_tasks == 0
                                && waiting_on.timers == 0
                    )
                });
            let card_ok = find_agent_card(&core, &host_id, &sub_ag_id).is_some_and(|c| {
                c.activity_state == orbit_protocol::AgentActivityState::WaitingForSubagent
                    && c.foreground_phase.is_none()
                    && !c.is_running
                    && !c.is_foreground_running
                    && c.has_running_subagents
                    && !c.has_background_tasks
                    && !c.is_background_waiting
            });
            let stage = core.agent_stage(&host_id, &sub_ag_id);
            let insights_clean =
                stage.insights.background_tasks.is_empty() && !stage.insights.subagents.is_empty();
            db_ok && card_ok && insights_clean
        },
        "native subagent wait must project WaitingForSubagent with ZERO fake background tasks",
    )
    .await;

    // Concurrent prompt during native subagent wait must deliver immediately!
    core.send_prompt(&host_id, &sub_ag_id, "ECHO=PEER_DURING_SUBAGENT");
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let stage = core.agent_stage(&host_id, &sub_ag_id);
            stage.turns.iter().any(|t| {
                t.live_segments.iter().any(|s| {
                    matches!(
                        s,
                        orbit_client_core::stage::TurnLiveSegmentView::AssistantMessage {
                            item: TimelineItemView::AssistantMessage { text, streaming: false, .. },
                            ..
                        } if text.contains("REPLY=PEER_DURING_SUBAGENT")
                    )
                })
            })
        },
        "concurrent prompt during WaitingForSubagent must deliver immediately",
    )
    .await;

    // Scenario C: Live `Thinking` foreground_phase while thinking, settling cleanly to `Idle`!
    core.create_agent(
        &host_id,
        &work_str,
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        &format!(
            "WAIT_FILE={} THINK_LOOP=1 ECHO=P22_THOUGHT_DONE",
            think_gate.display()
        ),
        None,
    );
    let mut think_ag_id_opt: Option<String> = None;
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            think_ag_id_opt = rt
                .store
                .list_agents_filtered(None, false, false, None)
                .unwrap_or_default()
                .into_iter()
                .find(|a| a.agent_id != timer_ag_id && a.agent_id != sub_ag_id)
                .map(|a| a.agent_id);
            think_ag_id_opt.is_some()
        },
        "p22 thinking agent must be created",
    )
    .await;
    let think_ag_id = think_ag_id_opt.expect("think_ag_id populated");

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            find_agent_card(&core, &host_id, &think_ag_id).is_some_and(|c| {
                c.activity_state == orbit_protocol::AgentActivityState::Thinking
                    && c.foreground_phase == Some(orbit_protocol::ForegroundTurnPhase::Thinking)
                    && c.is_foreground_running
            })
        },
        "live thinking turn must project activity_state=Thinking and foreground_phase=Thinking",
    )
    .await;

    std::fs::write(&think_gate, "done").expect("release thinking gate");
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            find_agent_card(&core, &host_id, &think_ag_id).is_some_and(|c| {
                c.activity_state == orbit_protocol::AgentActivityState::Idle
                    && c.foreground_phase.is_none()
                    && !c.is_foreground_running
            })
        },
        "completed thinking turn must settle cleanly to Idle with foreground_phase=None",
    )
    .await;

    std::fs::write(&timer_gate, "done").expect("release timer gate");
    std::fs::write(&subagent_gate, "done").expect("release subagent gate");
    for aid in [&timer_ag_id, &sub_ag_id, &think_ag_id] {
        let _ = rt.orchestrator.archive_agent(aid).await;
    }
    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 23: Codex cold reattach preserves native mid-turn steer placement below prompt
//   1) Hot-restart with persisted `turn_lifecycle.provider_turn_id` -> immediate `turn/steer`
//   2) Rolling-upgrade hot-restart with empty `provider_turn_id` on quiet turn -> on-demand
//      `thread/turns/list` recovery promotes steer to `turn/steer` and clears `driver_deferred_prompts`
//   3) `UserPrompt.seq < AgentMessageDeliveryUpdated.seq` strictly preserved for every native steer
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_23_codex_reattach_preserves_native_steer_below_prompt() {
    ensure_mock_codex_installed();
    let home = new_temp_dir("p23_h");
    let work = new_temp_dir("p23_w");
    let gate_file = work.join("p23_release_codex.gate");

    // Helper: assert every UserPrompt containing `needle` has a strictly later
    // `AgentMessageDeliveryUpdated(Dispatched)` targeting `expected_turn_id`.
    let assert_steer_delivery_after_prompt =
        |store: &OrbitStore, aid: &str, needle: &str, expected_turn_id: &str| {
            let (events, _) = store
                .fetch_timeline_since(aid, 0, 500)
                .expect("fetch timeline events");
            let prompt_ev = events
                .iter()
                .find_map(|ev| match &ev.payload {
                    TimelinePayload::UserPrompt {
                        message_id, text, ..
                    } if text.contains(needle) => Some((ev.seq, message_id.clone())),
                    _ => None,
                })
                .unwrap_or_else(|| panic!("missing UserPrompt containing `{needle}`"));
            let delivery_seq = events
                .iter()
                .find_map(|ev| match &ev.payload {
                    TimelinePayload::AgentMessageDeliveryUpdated {
                        message_id,
                        status: orbit_protocol::AgentMessageDeliveryStatus::Dispatched,
                        delivery_turn_id,
                        ..
                    } if message_id == &prompt_ev.1
                        && delivery_turn_id.as_deref() == Some(expected_turn_id) =>
                    {
                        Some(ev.seq)
                    }
                    _ => None,
                })
                .unwrap_or_else(|| {
                    panic!(
                        "missing AgentMessageDeliveryUpdated(Dispatched, turn={expected_turn_id}) for `{needle}` (msg={})",
                        prompt_ev.1
                    )
                });
            assert!(
                delivery_seq > prompt_ev.0,
                "AgentMessageDeliveryUpdated (seq={delivery_seq}) MUST commit strictly after UserPrompt (seq={}) for `{needle}`",
                prompt_ev.0
            );
        };

    // --- Phase 1: Daemon #1 starts a long-running Codex turn and persists `provider_turn_id` ---
    let home_rt1 = home.0.clone();
    let work_str = work.to_string_lossy().to_string();
    let gate_str = gate_file.to_string_lossy().to_string();
    let (agent_id, base_turn_id) = tokio::task::spawn_blocking(move || {
        let rt1_tokio = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("rt1 tokio");
        let out = rt1_tokio.block_on(async move {
            let (_addr1, rt1, core1, host1) = start_daemon_and_core(&home_rt1, "c23_1.db").await;
            core1.create_agent(
                &host1,
                &work_str,
                ProviderKind::Codex,
                SessionMode::FullAccess,
                &format!("ECHO=BASE STEER_PROGRESS=1 WAIT_FILE={gate_str}"),
                None,
            );
            let mut aid_opt = None;
            assert_wait_sync(
                Duration::from_secs(12),
                || {
                    aid_opt = rt1
                        .store
                        .list_agents_filtered(None, false, false, None)
                        .unwrap_or_default()
                        .into_iter()
                        .find(|a| a.provider == ProviderKind::Codex)
                        .map(|a| a.agent_id);
                    aid_opt.is_some()
                },
                "p23 codex agent must be created",
            )
            .await;
            let aid = aid_opt.expect("aid");
            wait_stage_text(
                &core1,
                &host1,
                &aid,
                "STREAMING=BASE",
                Duration::from_secs(12),
                "p23 initial Codex turn must stream STREAMING=BASE",
            )
            .await;

            // Confirm `turn_lifecycle.provider_turn_id` is persisted before hot-restart.
            let mut base_tid_opt = None;
            assert_wait_sync(
                Duration::from_secs(8),
                || {
                    let ag = rt1.store.get_agent(&aid).ok().flatten();
                    let active_tid = ag.and_then(|a| match a.status {
                        AgentStatus::Running { turn_id } => Some(turn_id),
                        _ => None,
                    });
                    if let Some(tid) = active_tid
                        && rt1
                            .store
                            .get_turn_provider_turn_id(&aid, &tid)
                            .ok()
                            .flatten()
                            .as_deref()
                            == Some("nt_1")
                    {
                        base_tid_opt = Some(tid);
                        true
                    } else {
                        false
                    }
                },
                "p23 Daemon #1 must persist provider_turn_id=nt_1 in turn_lifecycle",
            )
            .await;
            let base_tid = base_tid_opt.expect("base_tid");

            // Tear down Daemon #1 WITHOUT killing detached Codex shim.
            drop_core(core1).await;
            drop(rt1);
            (aid, base_tid)
        });
        rt1_tokio.shutdown_timeout(Duration::from_millis(200));
        out
    })
    .await
    .expect("daemon 1 thread");
    tokio::time::sleep(Duration::from_millis(150)).await;

    // --- Phase 2: Daemon #2 cold-reattaches with persisted `provider_turn_id`, steers mid-turn ---
    let home_rt2 = home.0.clone();
    let aid_rt2 = agent_id.clone();
    let base_tid_rt2 = base_turn_id.clone();
    tokio::task::spawn_blocking(move || {
        let rt2_tokio = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("rt2 tokio");
        rt2_tokio.block_on(async move {
            let (_addr2, rt2, core2, host2) = start_daemon_and_core(&home_rt2, "c23_2.db").await;
            core2.open_agent_timeline(&host2, &aid_rt2);
            wait_stage_text(
                &core2,
                &host2,
                &aid_rt2,
                "STREAMING=BASE",
                Duration::from_secs(12),
                "p23 Daemon #2 must hydrate STREAMING=BASE after cold reattach",
            )
            .await;

            // Ensure reattached Codex driver is live before sending steer.
            assert_wait_sync(
                Duration::from_secs(8),
                || {
                    find_agent_card(&core2, &host2, &aid_rt2).is_some_and(|c| c.is_foreground_running)
                },
                "p23 agent must remain running after Daemon #2 reattach",
            )
            .await;

            core2.send_prompt_with_behavior(
                &host2,
                &aid_rt2,
                "ECHO=AFTER_RESTART",
                None,
                Vec::new(),
                orbit_protocol::ActiveTurnBehavior::Steer,
            );

            // Progress MUST render BELOW the `ECHO=AFTER_RESTART` prompt bubble, never above it!
            assert_wait_sync(
                Duration::from_secs(12),
                || {
                    let stage = core2.agent_stage(&host2, &aid_rt2);
                    stage.turns.len() >= 2
                        && stage.turns.last().is_some_and(|t| {
                            turn_user_prompt_text(t) == "ECHO=AFTER_RESTART"
                                && turn_reply_texts(t) == ["STREAMING=AFTER_RESTART"]
                        })
                },
                "p23 steer after persisted-id reattach must render STREAMING=AFTER_RESTART below ECHO=AFTER_RESTART",
            )
            .await;
            let stage2 = core2.agent_stage(&host2, &aid_rt2);
            assert_eq!(
                turn_reply_texts(&stage2.turns[stage2.turns.len() - 2]),
                ["STREAMING=BASE"],
                "original turn above steer must stay frozen at STREAMING=BASE"
            );
            assert!(
                rt2.store
                    .list_driver_deferred_prompts(&aid_rt2)
                    .expect("deferred")
                    .is_empty(),
                "native steer after persisted-id reattach must leave zero driver_deferred_prompts"
            );
            assert_steer_delivery_after_prompt(
                &rt2.store,
                &aid_rt2,
                "ECHO=AFTER_RESTART",
                &base_tid_rt2,
            );

            // Tear down Daemon #2 WITHOUT killing detached Codex shim.
            drop_core(core2).await;
            drop(rt2);
        });
        rt2_tokio.shutdown_timeout(Duration::from_millis(200));
    })
    .await
    .expect("daemon 2 thread");
    tokio::time::sleep(Duration::from_millis(150)).await;

    // Simulate rolling upgrade from pre-fix daemon: wipe persisted `provider_turn_id` while
    // the Codex shim stays quiet waiting on `gate_file`!
    {
        let store = OrbitStore::open(home.join("orbit.db")).expect("open orbit.db");
        assert!(
            store
                .clear_turn_provider_turn_id(&agent_id, &base_turn_id)
                .expect("clear provider_turn_id")
        );
        assert_eq!(
            store
                .get_turn_provider_turn_id(&agent_id, &base_turn_id)
                .expect("verify cleared"),
            None
        );
    }

    // --- Phase 3: Daemon #3 reattaches with empty `provider_turn_id` on a quiet turn,
    // steers via on-demand `thread/turns/list` recovery, then finishes the turn ---
    let (_addr3, rt3, core3, host3) = start_daemon_and_core(&home, "c23_3.db").await;
    core3.open_agent_timeline(&host3, &agent_id);
    wait_stage_text(
        &core3,
        &host3,
        &agent_id,
        "STREAMING=AFTER_RESTART",
        Duration::from_secs(12),
        "p23 Daemon #3 must hydrate STREAMING=AFTER_RESTART",
    )
    .await;

    core3.send_prompt_with_behavior(
        &host3,
        &agent_id,
        "ECHO=LEGACY_UPGRADE",
        None,
        Vec::new(),
        orbit_protocol::ActiveTurnBehavior::Steer,
    );

    assert_wait_sync(
        Duration::from_secs(12),
        || {
            let stage = core3.agent_stage(&host3, &agent_id);
            stage.turns.len() >= 3
                && stage.turns.last().is_some_and(|t| {
                    turn_user_prompt_text(t) == "ECHO=LEGACY_UPGRADE"
                        && turn_reply_texts(t) == ["STREAMING=LEGACY_UPGRADE"]
                })
        },
        "p23 quiet rolling-upgrade steer must recover native turn via thread/turns/list and render below ECHO=LEGACY_UPGRADE",
    )
    .await;

    assert_wait_sync(
        Duration::from_secs(8),
        || {
            rt3.store
                .get_turn_provider_turn_id(&agent_id, &base_turn_id)
                .ok()
                .flatten()
                .as_deref()
                == Some("nt_1")
                && rt3
                    .store
                    .list_driver_deferred_prompts(&agent_id)
                    .ok()
                    .is_some_and(|v| v.is_empty())
        },
        "p23 promoted steer must persist recovered provider_turn_id=nt_1 and clear driver_deferred_prompts",
    )
    .await;
    assert_steer_delivery_after_prompt(&rt3.store, &agent_id, "ECHO=LEGACY_UPGRADE", &base_turn_id);

    // Release gate file and verify final combined reply renders cleanly under the last steer!
    std::fs::write(&gate_file, "release").expect("release codex gate");
    let final_reply = "REPLY=BASE+AFTER_RESTART+LEGACY_UPGRADE";
    wait_stage_settled(
        &core3,
        &host3,
        &agent_id,
        final_reply,
        Duration::from_secs(12),
        "p23 steered Codex turn must finish with all three tokens combined",
    )
    .await;

    let final_stage = core3.agent_stage(&host3, &agent_id);
    let mut rev = final_stage.turns.iter().rev();
    let t_legacy = rev.next().expect("legacy upgrade steer turn");
    let t_restart = rev.next().expect("after restart steer turn");
    let t_base = rev.next().expect("base turn");
    assert_eq!(turn_user_prompt_text(t_legacy), "ECHO=LEGACY_UPGRADE");
    assert_eq!(turn_reply_texts(t_legacy), [final_reply]);
    assert_eq!(turn_user_prompt_text(t_restart), "ECHO=AFTER_RESTART");
    assert_eq!(turn_reply_texts(t_restart), ["STREAMING=AFTER_RESTART"]);
    assert!(turn_user_prompt_text(t_base).contains("ECHO=BASE"));
    assert_eq!(turn_reply_texts(t_base), ["STREAMING=BASE"]);

    assert_eq!(
        rt3.store
            .get_turn_provider_turn_id(&agent_id, &base_turn_id)
            .expect("ended provider_turn_id"),
        None,
        "completed turn must no longer expose an active provider_turn_id"
    );

    let _ = rt3.orchestrator.archive_agent(&agent_id).await;
    drop_core(core3).await;
    drop(rt3);
}
