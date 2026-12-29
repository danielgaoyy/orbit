//! Live E2E verification of Phase 1 (`orbit-os-ipc` + Zero-JSON `TimelineBinaryFrame` +
//! `rotate_pairing_secret` revocation + Zero-`ReplicaWriter` double-write for `is_local` hosts).

mod common;

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use chrono::Utc;
use orbit_client_core::app_core::{OrbitAppCore, OrbitCoreOpenOptions};
use orbit_client_core::{ClientInboundEvent, HostConnectionState, connect_local_ipc_verified};
use orbit_daemon::{read_pairing_secret, spawn_embedded_daemon};
use orbit_protocol::{
    AgentStatus, AgentSummary, AttentionState, ProviderKind, SessionMode, TimelinePayload,
    WireMessage, WorkspaceSetupStatus, WorkspaceSummary,
};
use orbit_store::OrbitStore;
use uuid::Uuid;

fn sample_workspace_summary(cwd: &str) -> WorkspaceSummary {
    WorkspaceSummary {
        workspace_id: "ws_default".to_string(),
        title: "Default Workspace".to_string(),
        cwd: cwd.to_string(),
        git_branch: Some("main".to_string()),
        is_worktree: false,
        updated_at: Utc::now(),
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: WorkspaceSetupStatus::default(),
        mission_goal: None,
        project_root: Some(cwd.to_string()),
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    }
}

fn sample_agent_summary(agent_id: &str, cwd: &str, title: &str) -> AgentSummary {
    let now = Utc::now();
    AgentSummary {
        agent_id: agent_id.to_string(),
        workspace_id: "ws_default".to_string(),
        cwd: cwd.to_string(),
        title: title.to_string(),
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
        attention: AttentionState::default(),
        last_activity_at: Some(now),
        last_human_prompt_at: Some(now),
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
}

#[tokio::test]
async fn live_daemon_local_os_ipc_streams_binary_timelines_rejects_wrong_secret_and_revokes_on_rotation()
 {
    common::init_orbit_exe_override();
    let home = common::new_temp_dir("ipc_e2e");
    let (_addr, runtime) = spawn_embedded_daemon(home.0.clone(), None)
        .await
        .expect("spawn embedded daemon");
    let host_id = runtime.host_info.host_id.clone();
    let secret = read_pairing_secret(&home).expect("read pairing-secret");

    // 1. Wrong secret under same UID must fail closed with auth rejection!
    let bad_err = connect_local_ipc_verified(
        &host_id,
        &home,
        "wrong_secret_012345678901234567890123",
        None,
        None,
    )
    .await
    .err()
    .expect("wrong secret must fail");
    assert!(
        bad_err.is_auth_error(),
        "expected auth rejection for wrong pairing_secret, got {bad_err}"
    );

    // 2. Valid secret succeeds in 1-RTT and streams `TimelineCatchup` over zero-JSON `TimelineBinaryFrame` (`0x04`)
    runtime
        .store
        .upsert_workspace(&sample_workspace_summary(&home.0.to_string_lossy()))
        .expect("upsert workspace");
    runtime
        .store
        .upsert_agent(
            &sample_agent_summary("ag_ipc_live", &home.0.to_string_lossy(), "IPC Live Test"),
            None,
        )
        .expect("upsert agent");
    runtime
        .store
        .append_timeline_event(
            "ag_ipc_live",
            1,
            Some("turn_1"),
            TimelinePayload::AssistantMessage {
                item_id: "am_1".into(),
                text: "Hello from orbit.db over zero-JSON local IPC 🚀".into(),
                streaming: false,
            },
        )
        .expect("seed daemon timeline event");

    let handle = connect_local_ipc_verified(&host_id, &home, &secret, None, None)
        .await
        .expect("connect local ipc");
    let mut rx = handle.subscribe();
    let sub_req = Uuid::new_v4();
    handle
        .send_wire(WireMessage::SubscribeTimeline {
            request_id: sub_req,
            agent_id: "ag_ipc_live".into(),
            since_seq: 0,
            tail_limit: Some(50),
        })
        .await
        .expect("send SubscribeTimeline");

    let mut got_catchup = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
    while let Ok(Ok(ev)) = tokio::time::timeout_at(deadline, rx.recv()).await {
        if let ClientInboundEvent::Wire(WireMessage::TimelineCatchup {
            request_id, events, ..
        }) = ev
            && request_id == sub_req
        {
            assert_eq!(events.len(), 1);
            if let TimelinePayload::AssistantMessage { ref text, .. } = events[0].payload {
                assert!(text.contains("zero-JSON local IPC 🚀"));
            } else {
                panic!("unexpected payload");
            }
            got_catchup = true;
            break;
        }
    }
    assert!(
        got_catchup,
        "must receive binary TimelineCatchup over orbit-os-ipc"
    );

    // 3. Rotating `pairing_secret` must actively revoke & disconnect the live local IPC session!
    let _new_secret = runtime.rotate_pairing_secret().expect("rotate secret");

    let mut saw_disconnect = false;
    let rev_deadline = tokio::time::Instant::now() + Duration::from_secs(4);
    while let Ok(res) = tokio::time::timeout_at(rev_deadline, rx.recv()).await {
        match res {
            Ok(ClientInboundEvent::Disconnected) | Err(_) => {
                saw_disconnect = true;
                break;
            }
            _ => {}
        }
    }
    assert!(
        saw_disconnect,
        "rotating pairing_secret must immediately disconnect active local IPC session"
    );
}

#[tokio::test]
async fn app_core_connects_local_daemon_with_zero_client_replica_double_write_and_full_search() {
    common::init_orbit_exe_override();
    let home = common::new_temp_dir("zero_rep");
    let (_addr, daemon_rt) = spawn_embedded_daemon(home.0.clone(), None)
        .await
        .expect("spawn daemon");
    let host_id = daemon_rt.host_info.host_id.clone();
    let cwd_str = home.0.to_string_lossy().to_string();

    // Seed two conversations in authoritative `orbit.db`:
    // 1. `ag_local_opened`: will be opened on Stage in memory
    // 2. `ag_local_unopened`: never opened on Stage, testing authoritative `orbit.db` search over IPC
    daemon_rt
        .store
        .upsert_workspace(&sample_workspace_summary(&cwd_str))
        .expect("upsert workspace");
    daemon_rt
        .store
        .upsert_agent(
            &sample_agent_summary("ag_local_opened", &cwd_str, "Opened Local Session"),
            None,
        )
        .expect("upsert opened agent");
    daemon_rt
        .store
        .append_timeline_event(
            "ag_local_opened",
            1,
            Some("t1"),
            TimelinePayload::UserPrompt {
                message_id: "m_u1".into(),
                text: "UniqueLocalSearchPhrase7788".into(),
                badges: Vec::new(),
            },
        )
        .expect("append opened prompt");
    daemon_rt
        .store
        .append_timeline_event(
            "ag_local_opened",
            1,
            Some("t1"),
            TimelinePayload::AssistantMessage {
                item_id: "m_a1".into(),
                text: "OpenedLocalReply4455".into(),
                streaming: false,
            },
        )
        .expect("append opened reply");

    daemon_rt
        .store
        .upsert_agent(
            &sample_agent_summary("ag_local_unopened", &cwd_str, "Unopened Local Session"),
            None,
        )
        .expect("upsert unopened agent");
    daemon_rt
        .store
        .append_timeline_event(
            "ag_local_unopened",
            1,
            Some("t2"),
            TimelinePayload::AssistantMessage {
                item_id: "m_a2".into(),
                text: "UnopenedLocalOnlyPhrase9911".into(),
                streaming: false,
            },
        )
        .expect("append unopened reply");

    let client_db = home.join("client-state.sqlite");
    let client_db_open = client_db.clone();
    let local_home = home.0.clone();
    let core: Arc<OrbitAppCore> = tokio::task::spawn_blocking(move || {
        OrbitAppCore::open_with_options(
            &client_db_open,
            OrbitCoreOpenOptions {
                auto_discover_local_daemon: true,
                local_orbit_home: Some(local_home),
                ..Default::default()
            },
        )
        .expect("open OrbitAppCore with local_orbit_home")
    })
    .await
    .expect("spawn_blocking open_with_options");

    assert!(
        core.is_local_host(&host_id),
        "auto-discovered daemon in local_orbit_home must be marked is_local == true"
    );
    core.connect_all_hosts();
    common::assert_wait_sync(
        Duration::from_secs(8),
        || {
            core.host_detail(&host_id)
                .is_some_and(|d| d.host.connection_state == HostConnectionState::OnlineDirect)
        },
        "OrbitAppCore must connect to local daemon over orbit-os-ipc",
    )
    .await;

    // Open `ag_local_opened` timeline and verify stage catches up over zero-JSON binary IPC
    core.open_agent_timeline(&host_id, "ag_local_opened");
    common::wait_stage_text(
        &core,
        &host_id,
        "ag_local_opened",
        "OpenedLocalReply4455",
        Duration::from_secs(6),
        "opened local timeline must hydrate over orbit-os-ipc",
    )
    .await;

    // Synchronous `search_messages` must find BOTH the opened in-memory conversation AND the
    // unopened conversation (via <0.5ms local IPC FTS5 query against authoritative `orbit.db`)!
    let core_search = Arc::clone(&core);
    let (hits_opened, hits_unopened) = tokio::task::spawn_blocking(move || {
        (
            core_search.search_messages("UniqueLocalSearchPhrase7788", 10),
            core_search.search_messages("UnopenedLocalOnlyPhrase9911", 10),
        )
    })
    .await
    .expect("search_messages blocking");
    assert!(
        hits_opened
            .iter()
            .any(|h| h.agent_id == "ag_local_opened" && h.host_id == host_id),
        "must find opened local conversation without client SQLite double-write: {hits_opened:?}"
    );
    assert!(
        hits_unopened
            .iter()
            .any(|h| h.agent_id == "ag_local_unopened" && h.host_id == host_id),
        "must find unopened local conversation via local IPC FTS5: {hits_unopened:?}"
    );

    // Exporting an UNOPENED local conversation must fetch full history on demand over local IPC
    // without polluting `state.timelines` or returning 0 messages!
    let core_export = Arc::clone(&core);
    let hid_export = host_id.clone();
    let exported = tokio::task::spawn_blocking(move || {
        core_export
            .export_agent_transcript(
                &hid_export,
                "ag_local_unopened",
                &orbit_client_core::export::ExportOptions::default(),
            )
            .expect("export unopened local transcript")
    })
    .await
    .expect("spawn_blocking export");
    assert!(
        exported.content.contains("UnopenedLocalOnlyPhrase9911"),
        "unopened local transcript export must contain authoritative message: {}",
        exported.content
    );

    // Pin `ag_local_opened` so we also verify `client_thread_prefs` AND offline sidebar summaries
    // are preserved in `client-state.sqlite` while `client_replica_events` stays 0!
    core.set_agent_pinned(&host_id, "ag_local_opened", true);
    common::drop_core(core).await;

    // Inspect `client-state.sqlite` directly:
    // 1. ZERO timeline rows were double-written to `client_replica_events`!
    // 2. Pin preference (`client_thread_prefs`) & lightweight sidebar agent summaries ARE preserved!
    let inspect_store = OrbitStore::open(&client_db).expect("inspect client db");
    let prefs = inspect_store
        .list_client_thread_prefs()
        .expect("list thread prefs");
    assert!(
        prefs
            .iter()
            .any(|p| p.host_id == host_id && p.agent_id == "ag_local_opened" && p.is_pinned),
        "local host pin prefs must never be wiped by ClearHostTimelineReplica"
    );
    let cached_agents = inspect_store
        .list_replica_agents(&host_id)
        .expect("list cached agent summaries");
    assert!(
        cached_agents.len() >= 2,
        "lightweight agent summaries must be preserved for instant offline cold launch"
    );
    let dup_opened = inspect_store
        .fetch_replica_timeline_all_for_host(&host_id, "ag_local_opened")
        .expect("query replica opened");
    let dup_unopened = inspect_store
        .fetch_replica_timeline_all_for_host(&host_id, "ag_local_unopened")
        .expect("query replica unopened");
    assert!(
        dup_opened.is_empty() && dup_unopened.is_empty(),
        "is_local == true host must write ZERO duplicate rows to client_replica_events, got opened={} unopened={}",
        dup_opened.len(),
        dup_unopened.len()
    );
}
