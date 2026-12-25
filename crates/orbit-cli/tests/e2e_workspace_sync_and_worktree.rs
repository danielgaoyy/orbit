#![cfg(unix)]
//! Comprehensive End-to-End Integration Tests for Orbit v0.6.0:
//! 1. Non-Git Worktree Guard + Nested Git Repo Discovery & Sidebar Worktree Folding
//! 2. Dual-Client Real-Time Multi-Device Sync (Read/Unread, ManualUnread, Pin, Rename, Projects, Manual Reorder, Offline Queue)
//! 3. Mission Workspace Collaboration (`<orbit-workspace>` roster XML, `BOARD.md`, MCP Peer Tools, `@all` Broadcast, File Conflict Radar)
//! 4. Two-Stage Auto-Clustering (High-Confidence Auto-Group + Reversible Undo, Medium-Confidence Suggestion, Merge, Unrelated Isolation)

mod common;

use std::path::Path;
use std::process::Command;
use std::time::Duration;

use common::{
    app_create_agent_req, assert_wait_sync, connect_direct_daemon, create_agent_rpc_result,
    default_create_agent_request, drop_core, ensure_mock_claude_installed, find_agent_card,
    git_cmd, init_git_repo_on_branch, new_temp_dir, open_and_connect_core, spawn_daemon_with_uri,
    spawn_peer_req, start_daemon_and_core, wait_agent_card,
};
use orbit_client_core::app_core::OrbitAppCore;
use orbit_client_core::sidebar::{SidebarProjectSort, SidebarThreadFilter};
use orbit_protocol::{
    AttentionState, ProviderKind, SessionMode, WorkspaceEventKind, WorkspaceIsolation,
    WorktreeCreateMode,
};

// ============================================================================
// TEST 1: Non-Git Worktree Guard + Nested Git Repo Discovery & Sidebar Folding
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_01_non_git_worktree_guard_and_nested_git_repo_folding() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("ng_home");
    let plain_dir = new_temp_dir("ng_plain");
    let parent_dir = new_temp_dir("ng_parent");
    let backend_repo = parent_dir.join("backend-api");
    let web_repo = parent_dir.join("web-app");
    init_git_repo_on_branch(&backend_repo, "main");
    init_git_repo_on_branch(&web_repo, "feat/ui");

    let (addr, rt, core, host_id) = start_daemon_and_core(&home, "client1.db").await;

    // 1. Pure non-git directory -> InspectGitRepos returns is_git_repo=false & 0 nested repos
    let plain_insp = core
        .inspect_git_repos_on_host(&host_id, &plain_dir.to_string_lossy(), Vec::new())
        .await
        .expect("inspect plain dir");
    assert!(!plain_insp.is_git_repo, "plain_dir must not be a git repo");
    assert!(
        plain_insp.nested_git_repos.is_empty(),
        "plain_dir must have 0 nested git repos"
    );

    // 2. Defense-in-depth: daemon rejects worktree=true on pure non-git directory with structured error
    let raw_client = connect_direct_daemon(addr, &rt).await;
    let mut bad_req = default_create_agent_request(
        plain_dir.to_string_lossy(),
        ProviderKind::ClaudeCode,
        "hello",
    );
    bad_req.title = Some("Should Fail WT".into());
    bad_req.worktree = true;
    bad_req.branch = Some("feat/bad".into());
    let (_, message) = create_agent_rpc_result(&raw_client, bad_req, Duration::from_secs(10))
        .await
        .expect_err("expected RpcError for worktree on non-git dir");
    assert!(
        message.contains("not_a_git_repo"),
        "expected structured not_a_git_repo error, got: {message}"
    );

    // 3. Non-git parent containing 2 nested Git repos -> discovers both with branches
    let parent_str = parent_dir.to_string_lossy().to_string();
    let parent_insp = core
        .inspect_git_repos_on_host(&host_id, &parent_str, Vec::new())
        .await
        .expect("inspect parent");
    assert!(
        !parent_insp.is_git_repo,
        "parent_dir itself is not a git repo"
    );
    assert_eq!(
        parent_insp.nested_git_repos.len(),
        2,
        "must discover 2 nested repos"
    );
    let names: Vec<&str> = parent_insp
        .nested_git_repos
        .iter()
        .map(|r| r.name.as_str())
        .collect();
    assert!(names.contains(&"backend-api"));
    assert!(names.contains(&"web-app"));

    // Register parent_dir as a saved project in OrbitAppCore
    core.upsert_project(None, &host_id, "Monorepo Parent", vec![parent_str.clone()])
        .expect("upsert parent project");

    // 4. Create a worktree agent from nested repo `backend-api`, passing parent_dir in extra_dirs
    let backend_str = backend_repo.to_string_lossy().to_string();
    let mut req = app_create_agent_req(
        &host_id,
        &backend_str,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "Check nested repo worktree folding",
    );
    req.extra_dirs = vec![parent_str.clone()];
    req.worktree_branch = Some("feat/nested-wt");
    req.handle = Some("nested-worker".into());
    core.create_agent_with_profile(req, None);

    // Wait for real worktree agent to finish its turn and appear in client core
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let sb = core.fleet_sidebar(
                SidebarProjectSort::Recent,
                SidebarThreadFilter::All,
                "",
                Some(host_id.as_str()),
                None,
                Some(parent_str.as_str()),
            );
            sb.projects.iter().any(|p| {
                p.primary_cwd == parent_str
                    && !p.is_git_repo
                    && p.nested_git_repos.len() == 2
                    && p.conversations
                        .iter()
                        .any(|conv| !conv.agent.agent_id.starts_with("opt_") && conv.is_worktree)
            })
        },
        "Worktree created from nested Git repo must fold cleanly under parent non-git project in sidebar",
    )
    .await;

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// TEST 2: Dual-Client Real-Time Multi-Device Sync (Read/Unread/Pin/Rename/Projects/Manual Order)
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_02_dual_client_realtime_multi_device_sync() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("sync_home");
    let repo_alpha = new_temp_dir("sync_alpha");
    let repo_beta = new_temp_dir("sync_beta");
    init_git_repo_on_branch(&repo_alpha, "main");
    init_git_repo_on_branch(&repo_beta, "main");

    let (_addr, rt, uri) = spawn_daemon_with_uri(&home, None).await;
    let (client_a, host_id) = open_and_connect_core(home.join("device_a.db"), uri.clone()).await;
    let (client_b, _) = open_and_connect_core(home.join("device_b.db"), uri.clone()).await;

    // Create a conversation from Client A
    let alpha_str = repo_alpha.to_string_lossy().to_string();
    client_a.create_agent_with_profile(
        app_create_agent_req(
            &host_id,
            &alpha_str,
            ProviderKind::ClaudeCode,
            SessionMode::AcceptEdits,
            "Test cross-device sync reply",
        ),
        None,
    );

    // Wait for real agent to finish its turn on daemon and appear unread on BOTH Client A and Client B
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let Some(da) = client_a.host_detail(&host_id) else {
                return false;
            };
            let Some(db) = client_b.host_detail(&host_id) else {
                return false;
            };
            let ag_a = da.agents.iter().find(|x| !x.agent_id.starts_with("opt_"));
            let ag_b = db.agents.iter().find(|x| !x.agent_id.starts_with("opt_"));
            matches!(
                (ag_a, ag_b),
                (Some(x), Some(y))
                    if !x.is_running
                        && !y.is_running
                        && x.latest_seq > 0
                        && x.latest_seq == y.latest_seq
                        && x.attention == AttentionState::Finished
                        && y.attention == AttentionState::Finished
                        && x.is_unread
                        && y.is_unread
            )
        },
        "Both Device A and Device B must observe finished thread as unread",
    )
    .await;

    let (agent_id, latest_seq) = {
        let d = client_a.host_detail(&host_id).expect("detail A");
        let ag = d
            .agents
            .iter()
            .find(|x| !x.agent_id.starts_with("opt_"))
            .expect("agent");
        (ag.agent_id.clone(), ag.latest_seq)
    };

    // 1. Device A reads the thread -> Device B must clear unread in real time!
    client_a.mark_agent_seen(&host_id, &agent_id, latest_seq);
    wait_agent_card(
        &client_b,
        &host_id,
        &agent_id,
        Duration::from_secs(10),
        |ag| !ag.is_unread && ag.read_seq >= latest_seq,
        "Reading on Device A must clear unread on Device B in real time",
    )
    .await;

    // 2. Device B marks thread ManualUnread -> Device A must show unread + ManualUnread in real time!
    client_b.mark_agent_unread(&host_id, &agent_id);
    wait_agent_card(
        &client_a,
        &host_id,
        &agent_id,
        Duration::from_secs(10),
        |ag| ag.is_unread && ag.attention == AttentionState::ManualUnread,
        "Mark Unread on Device B must sync ManualUnread to Device A in real time",
    )
    .await;

    // 3. Device A marks read again -> clears ManualUnread on BOTH devices!
    client_a.mark_agent_seen(&host_id, &agent_id, latest_seq);
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let ca = find_agent_card(&client_a, &host_id, &agent_id)
                .is_some_and(|ag| !ag.is_unread && ag.attention == AttentionState::None);
            let cb = find_agent_card(&client_b, &host_id, &agent_id)
                .is_some_and(|ag| !ag.is_unread && ag.attention == AttentionState::None);
            ca && cb
        },
        "Clearing ManualUnread on Device A must sync to Device B",
    )
    .await;

    // 4. Pin on Device A -> synced to Device B; Unpin on Device B -> synced to Device A
    client_a.set_agent_pinned(&host_id, &agent_id, true);
    wait_agent_card(
        &client_b,
        &host_id,
        &agent_id,
        Duration::from_secs(10),
        |ag| ag.is_pinned,
        "Pin on Device A must sync to Device B",
    )
    .await;

    client_b.set_agent_pinned(&host_id, &agent_id, false);
    wait_agent_card(
        &client_a,
        &host_id,
        &agent_id,
        Duration::from_secs(10),
        |ag| !ag.is_pinned,
        "Unpin on Device B must sync to Device A",
    )
    .await;

    // 5. Thread Rename on Device A -> synced to Device B
    client_a.update_agent(
        &host_id,
        &agent_id,
        Some("Cross-Device Renamed Thread".into()),
        None,
        None,
        None,
        None,
    );
    wait_agent_card(
        &client_b,
        &host_id,
        &agent_id,
        Duration::from_secs(10),
        |ag| ag.title == "Cross-Device Renamed Thread",
        "Thread rename on Device A must sync to Device B",
    )
    .await;

    // 6. Projects & Manual Drag-and-Drop Reorder sync from Device A -> Device B
    let p_alpha = client_a
        .upsert_project(None, &host_id, "Alpha Project", vec![alpha_str])
        .expect("upsert alpha");
    let p_beta = client_a
        .upsert_project(
            None,
            &host_id,
            "Beta Project",
            vec![repo_beta.to_string_lossy().to_string()],
        )
        .expect("upsert beta");
    client_a
        .reorder_projects(vec![p_beta.project_id.clone(), p_alpha.project_id.clone()])
        .expect("reorder projects");

    let beta_before_alpha = |core: &OrbitAppCore| {
        let sb = core.fleet_sidebar(
            SidebarProjectSort::Manual,
            SidebarThreadFilter::All,
            "",
            Some(host_id.as_str()),
            None,
            None,
        );
        let names: Vec<&str> = sb.projects.iter().map(|p| p.name.as_str()).collect();
        matches!(
            (
                names.iter().position(|n| *n == "Beta Project"),
                names.iter().position(|n| *n == "Alpha Project"),
            ),
            (Some(pb), Some(pa)) if pb < pa
        )
    };

    assert_wait_sync(
        Duration::from_secs(10),
        || beta_before_alpha(&client_b),
        "Saved projects and Manual drag-and-drop sort order must sync from Device A to Device B",
    )
    .await;

    // 7. Offline Device C boots fresh, connects later -> inherits full daemon SSOT state!
    let (client_c, _) = open_and_connect_core(home.join("device_c.db"), uri).await;
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let detail_ok = find_agent_card(&client_c, &host_id, &agent_id)
                .is_some_and(|ag| !ag.is_unread && ag.title == "Cross-Device Renamed Thread");
            detail_ok && beta_before_alpha(&client_c)
        },
        "Freshly connected Device C must converge to daemon read state, title, and project order",
    )
    .await;

    drop_core(client_a).await;
    drop_core(client_b).await;
    drop_core(client_c).await;
    drop(rt);
}

// ============================================================================
// TEST 3: Mission Workspace Peers, Roster XML, BOARD.md, @all Broadcast & Conflict Radar
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_03_mission_workspace_peers_board_mentions_and_conflict_radar() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("mw_home");
    let repo = new_temp_dir("mw_repo");
    init_git_repo_on_branch(&repo, "main");
    let repo_str = repo.to_string_lossy().to_string();

    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "mw_client.db").await;

    // 1. Create @lead in a Mission Workspace & write initial spec to BOARD.md via MCP
    let mut lead_req = app_create_agent_req(
        &host_id,
        &repo_str,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "[MOCK:BOARD_WRITE] SECTION=Spec BODY=Shared_Blackboard_Spec_Ready",
    );
    lead_req.handle = Some("lead".into());
    core.create_agent_with_profile(lead_req, None);

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            core.host_detail(&host_id)
                .and_then(|d| {
                    d.agents.into_iter().find(|a| {
                        !a.agent_id.starts_with("opt_") && a.handle.as_deref() == Some("lead")
                    })
                })
                .is_some_and(|a| !a.is_running && a.latest_seq > 0)
        },
        "@lead must finish initial turn",
    )
    .await;

    let (lead_id, ws_id) = {
        let d = core.host_detail(&host_id).expect("detail");
        let lead = d
            .agents
            .iter()
            .find(|a| a.handle.as_deref() == Some("lead"))
            .expect("lead");
        (lead.agent_id.clone(), lead.workspace_id.clone())
    };

    // Verify BOARD.md on disk + synced to client core
    core.fetch_workspace_board(&host_id, &ws_id);
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            core.workspace_board(&host_id, &ws_id).is_some_and(|b| {
                b.revision >= 1 && b.content.contains("Shared Blackboard Spec Ready")
            })
        },
        "BOARD.md update via MCP must persist and sync to client",
    )
    .await;
    let board_file = home.join("workspaces").join(&ws_id).join("BOARD.md");
    assert!(
        board_file.is_file(),
        "BOARD.md must be written to disk at {}",
        board_file.display()
    );

    // 2. Spawn @worker inside the SAME Mission Workspace (in an isolated Git worktree!)
    core.spawn_workspace_peer(spawn_peer_req(
        &host_id,
        &ws_id,
        &repo,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "[MOCK:CHECK_WS_XML] [MOCK:PEER_COLLAB] TARGET=lead",
        Some("worker"),
        Some("feat/worker-peer"),
    ));

    assert_wait_sync(
        Duration::from_secs(20),
        || {
            let Ok(peers) = rt.store.list_agents_filtered(Some(&ws_id), false, false, None) else {
                return false;
            };
            let Some(worker) = peers.iter().find(|p| p.handle.as_deref() == Some("worker")) else {
                return false;
            };
            let worker_reply = rt
                .store
                .last_assistant_message_text(&worker.agent_id)
                .ok()
                .flatten()
                .unwrap_or_default();
            let lead_received_ping = rt
                .store
                .fetch_timeline_since(&lead_id, 0, 200)
                .ok()
                .is_some_and(|(evs, _)| {
                    evs.iter().any(|e| {
                        matches!(
                            &e.payload,
                            orbit_protocol::TimelinePayload::AgentMessage { text, .. }
                                if text.contains("PEER_PING_FROM_WORKER")
                        )
                    })
                });
            worker_reply.contains("HAS_WS_XML=True")
                && worker_reply.contains("CTX_OK=True")
                && worker_reply.contains("MSG_OK=True")
                && worker_reply.contains("lead,worker")
                && lead_received_ping
        },
        "Worktree peer in Mission Workspace must receive <orbit-workspace> XML, read board & peer context, and deliver message_peer to @lead",
    )
    .await;

    // 3. Human `@all` broadcast from @lead must reach @worker too!
    core.send_prompt(&host_id, &lead_id, "@all BROADCAST_MARKER_42 sync check");
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let Ok(peers) = rt
                .store
                .list_agents_filtered(Some(&ws_id), false, false, None)
            else {
                return false;
            };
            let Some(worker) = peers.iter().find(|p| p.handle.as_deref() == Some("worker")) else {
                return false;
            };
            rt.store
                .fetch_timeline_since(&worker.agent_id, 0, 200)
                .ok()
                .is_some_and(|(evs, _)| {
                    evs.iter().any(|e| {
                        matches!(
                            &e.payload,
                            orbit_protocol::TimelinePayload::AgentMessage { text, .. }
                                if text.contains("BROADCAST_MARKER_42")
                        )
                    })
                })
        },
        "Human @all message must broadcast to sibling peers in workspace",
    )
    .await;

    // 4. Live File Conflict Radar: spawn @editor2 in the SAME cwd as @lead, both edit `src/shared.rs`
    core.spawn_workspace_peer(spawn_peer_req(
        &host_id,
        &ws_id,
        &repo,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "[MOCK:EDIT_FILE] FILE=src/shared.rs",
        Some("editor2"),
        None,
    ));
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            rt.store
                .list_workspace_events(&ws_id, 50)
                .ok()
                .is_some_and(|evs| {
                    evs.iter().any(|e| {
                        e.kind == WorkspaceEventKind::FileEdited
                            && e.file_path.as_deref() == Some("src/shared.rs")
                    })
                })
        },
        "@editor2 edit must record FileEdited event",
    )
    .await;

    core.send_prompt(&host_id, &lead_id, "[MOCK:EDIT_FILE] FILE=src/shared.rs");

    assert_wait_sync(
        Duration::from_secs(12),
        || {
            core.fetch_workspace_events(&host_id, &ws_id, Some(50));
            let has_warn = core.workspace_events(&host_id, &ws_id).iter().any(|e| {
                e.kind == WorkspaceEventKind::ConflictWarning
                    && e.file_path.as_deref() == Some("src/shared.rs")
            });
            let sb = core.fleet_sidebar(
                SidebarProjectSort::Recent,
                SidebarThreadFilter::All,
                "",
                Some(host_id.as_str()),
                None,
                None,
            );
            let ws_promoted = sb.projects.iter().any(|p| {
                p.workspaces.iter().any(|w| {
                    w.workspace_id == ws_id && w.is_multi_agent && w.peer_count >= 3 && w.has_conflict
                })
            });
            has_warn && ws_promoted
        },
        "Conflict Radar must emit ConflictWarning and surface has_conflict=true on multi-agent sidebar workspace card",
    )
    .await;

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// TEST 4: Auto-Clustering (High Auto-Group + Reversible Undo, Medium Suggest, Merge, Unrelated)
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_04_auto_clustering_high_medium_unrelated_and_reversible_undo() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("ac_home");
    let repo = new_temp_dir("ac_repo");
    init_git_repo_on_branch(&repo, "main");
    let repo_str = repo.to_string_lossy().to_string();

    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "ac_client.db").await;

    // 1. Seed initial workspace with clear topic + edited file `crates/orbit-client-core/src/app_core.rs`
    let mut seed_req = app_create_agent_req(
        &host_id,
        &repo_str,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "[MOCK:EDIT_FILE] FILE=crates/orbit-client-core/src/app_core.rs Refactor Noise handshake and cross-device read_seq sync in app_core.rs",
    );
    seed_req.handle = Some("seed".into());
    core.create_agent_with_profile(seed_req, None);

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let Ok(agents) = rt.store.list_agents_filtered(None, false, false, None) else {
                return false;
            };
            let Some(seed) = agents.iter().find(|a| a.handle.as_deref() == Some("seed")) else {
                return false;
            };
            rt.store
                .list_workspace_events(&seed.workspace_id, 20)
                .ok()
                .is_some_and(|evs| evs.iter().any(|e| e.kind == WorkspaceEventKind::FileEdited))
        },
        "seed agent must finish and record FileEdited",
    )
    .await;

    let ws1_id = rt
        .store
        .list_agents_filtered(None, false, false, None)
        .expect("agents")
        .into_iter()
        .find(|a| a.handle.as_deref() == Some("seed"))
        .expect("seed")
        .workspace_id;
    rt.orchestrator
        .update_workspace_goal(
            &ws1_id,
            Some("Noise Handshake & ReadSeq Sync".to_string()),
            Some(
                "Refactor Noise handshake and cross-device read_seq sync in app_core.rs"
                    .to_string(),
            ),
        )
        .expect("set mission goal");

    // 2. High-confidence follow-up mentioning `@seed` & same file -> AUTO-CLUSTERS into ws1 with reversible Undo!
    let mut auto_req = app_create_agent_req(
        &host_id,
        &repo_str,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "Coordinate with @seed on crates/orbit-client-core/src/app_core.rs read_seq sync tests",
    );
    auto_req.handle = Some("auto-joined".into());
    auto_req.auto_cluster = Some(true);
    core.create_agent_with_profile(auto_req, None);

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            rt.store
                .list_agents_filtered(None, false, false, None)
                .ok()
                .and_then(|list| {
                    list.into_iter()
                        .find(|a| a.handle.as_deref() == Some("auto-joined"))
                })
                .is_some_and(|a| {
                    a.workspace_id == ws1_id
                        && a.cluster_suggestion.as_ref().is_some_and(|s| s.auto_applied)
                })
        },
        "High-confidence related prompt must auto-cluster into existing Mission Workspace with auto_applied=true",
    )
    .await;

    let auto_agent_id = rt
        .store
        .list_agents_filtered(None, false, false, None)
        .expect("agents")
        .into_iter()
        .find(|a| a.handle.as_deref() == Some("auto-joined"))
        .expect("auto-joined")
        .agent_id;

    // 3. Reversible Undo via move_agent_to_workspace(None) -> splits cleanly into standalone workspace!
    core.move_agent_to_workspace(&host_id, &auto_agent_id, None);
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            rt.store
                .get_agent(&auto_agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| a.workspace_id != ws1_id)
        },
        "Undo must split auto-clustered agent into its own workspace",
    )
    .await;

    let split_ws_id = rt
        .store
        .get_agent(&auto_agent_id)
        .expect("get")
        .expect("agent")
        .workspace_id;

    // 4. Unrelated prompt -> stays completely separate with NO cluster_suggestion
    let mut unrelated_req = app_create_agent_req(
        &host_id,
        &repo_str,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "Adjust marketing footer button color and typography padding",
    );
    unrelated_req.handle = Some("unrelated".into());
    unrelated_req.auto_cluster = Some(true);
    core.create_agent_with_profile(unrelated_req, None);

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            rt.store
                .list_agents_filtered(None, false, false, None)
                .ok()
                .and_then(|list| {
                    list.into_iter()
                        .find(|a| a.handle.as_deref() == Some("unrelated"))
                })
                .is_some_and(|a| a.workspace_id != ws1_id && a.cluster_suggestion.is_none())
        },
        "Unrelated prompt must remain standalone without spurious cluster suggestion",
    )
    .await;

    // 5. Merge workspaces (`split_ws_id` -> `ws1_id`) consolidates peers and logs WorkspaceMerged
    core.merge_workspaces(&host_id, &split_ws_id, &ws1_id);
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let moved = rt
                .store
                .get_agent(&auto_agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| a.workspace_id == ws1_id);
            let logged = rt
                .store
                .list_workspace_events(&ws1_id, 40)
                .ok()
                .is_some_and(|evs| {
                    evs.iter()
                        .any(|e| e.kind == WorkspaceEventKind::WorkspaceMerged)
                });
            moved && logged
        },
        "merge_workspaces must move peers and record WorkspaceMerged event",
    )
    .await;

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// TEST 5: First-Class Workspace CRUD, Unclassified (`待归类`) Inbox, AI Auto-Triage,
//         Disband-to-Inbox, and Semantic Editable/Locked Tab Handles
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_05_workspace_management_unclassified_inbox_ai_triage_and_tab_rename() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("ux_home");
    let repo = new_temp_dir("ux_repo");
    init_git_repo_on_branch(&repo, "main");
    let repo_str = repo.to_string_lossy().to_string();

    let (_addr, rt, uri) = spawn_daemon_with_uri(&home, None).await;
    let (client_a, host_id) = open_and_connect_core(home.join("ux_a.db"), uri.clone()).await;
    let (client_b, _) = open_and_connect_core(home.join("ux_b.db"), uri).await;

    // 1. Manually create an EMPTY curated Mission Workspace -> visible on BOTH clients with peer_count == 0
    client_a.create_mission_workspace(
        &host_id,
        &repo_str,
        "支付网关重构".into(),
        Some("统一 Stripe 与 Alipay 回调幂等逻辑".into()),
        WorkspaceIsolation::Local,
        None,
        None,
    );

    assert_wait_sync(
        Duration::from_secs(12),
        || {
            let check = |core: &OrbitAppCore| {
                let sb = core.fleet_sidebar(
                    SidebarProjectSort::Recent,
                    SidebarThreadFilter::All,
                    "",
                    Some(host_id.as_str()),
                    None,
                    None,
                );
                sb.projects.iter().any(|p| {
                    p.workspaces
                        .iter()
                        .any(|w| w.title == "支付网关重构" && w.is_curated && w.peer_count == 0)
                })
            };
            check(&client_a) && check(&client_b)
        },
        "Manually created empty curated Workspace must sync and appear in both Client A & Client B sidebars",
    )
    .await;

    let manual_ws_id = rt
        .store
        .list_workspaces_filtered(false, false)
        .expect("ws list")
        .into_iter()
        .find(|w| w.title == "支付网关重构")
        .expect("manual ws")
        .workspace_id;

    // 2. Rename Workspace -> syncs across devices
    client_a.rename_workspace(&host_id, &manual_ws_id, "支付中心 v2");
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            client_b
                .host_detail(&host_id)
                .and_then(|d| {
                    d.workspaces
                        .into_iter()
                        .find(|w| w.workspace_id == manual_ws_id)
                })
                .is_some_and(|w| w.title == "支付中心 v2" && w.is_curated && w.title_locked)
        },
        "Renamed workspace must sync to Client B",
    )
    .await;

    // 3. Create 2 unclassified conversations sharing a distinct topic ("剪贴板图片上传") with auto_cluster=false
    for prompt in [
        "请帮我排查剪贴板图片上传失败导致 clipboard_upload.rs 超时的问题",
        "继续补齐 clipboard_upload.rs 剪贴板图片上传的单元测试与重试逻辑",
    ] {
        client_a.create_agent_with_profile(
            app_create_agent_req(
                &host_id,
                &repo_str,
                ProviderKind::ClaudeCode,
                SessionMode::AcceptEdits,
                prompt,
            ),
            None,
        );
    }

    assert_wait_sync(
        Duration::from_secs(35),
        || {
            let sb = client_a.fleet_sidebar(
                SidebarProjectSort::Recent,
                SidebarThreadFilter::All,
                "",
                Some(host_id.as_str()),
                None,
                None,
            );
            sb.projects.iter().any(|p| {
                p.unclassified_conversations.len() == 2
                    && p.unclassified_conversations
                        .iter()
                        .all(|c| !c.agent.is_running)
            })
        },
        "New standalone conversations must appear in `unclassified_conversations` (`待归类`)",
    )
    .await;

    let unclassified_agents = rt
        .store
        .list_agents_filtered(None, false, false, None)
        .expect("agents");
    assert_eq!(unclassified_agents.len(), 2);
    for ag in &unclassified_agents {
        let h = ag.handle.as_deref().unwrap_or("");
        assert!(
            !orbit_daemon::workspace_cluster::is_generic_harness_handle(h),
            "New session handle must be semantic, not generic harness name: got `{h}`"
        );
        let ws = rt
            .store
            .get_workspace(&ag.workspace_id)
            .expect("get ws")
            .expect("ws");
        assert!(
            !ws.is_curated,
            "Unclassified session container must have is_curated=false"
        );
        let reply = rt
            .store
            .last_assistant_message_text(&ag.agent_id)
            .ok()
            .flatten()
            .unwrap_or_default();
        assert!(
            !reply.contains("<orbit-workspace"),
            "Unclassified conversations must NEVER inject <orbit-workspace> XML"
        );
    }

    // 4. Trigger AI Auto-Triage (`organize_project_workspaces`) on the project
    client_a.organize_project_workspaces(&host_id, &repo_str, Vec::new(), true);
    assert_wait_sync(
        Duration::from_secs(35),
        || {
            let Some(detail) = client_b.host_detail(&host_id) else {
                return false;
            };
            let phase_done = detail
                .workspace_organize_status
                .get(&repo_str)
                .is_some_and(|ev| ev.phase == orbit_protocol::WorkspaceOrganizePhase::Completed);
            let sb = client_b.fleet_sidebar(
                SidebarProjectSort::Recent,
                SidebarThreadFilter::All,
                "",
                Some(host_id.as_str()),
                None,
                None,
            );
            let grouped = sb.projects.iter().any(|p| {
                p.unclassified_conversations.is_empty()
                    && p.workspaces
                        .iter()
                        .any(|w| w.is_curated && w.peer_count == 2)
            });
            phase_done && grouped
        },
        "AI Auto-Triage must group both related unclassified conversations into one curated Workspace and clear `待归类`",
    )
    .await;

    let ag1_id = unclassified_agents[0].agent_id.clone();
    let ag2_id = unclassified_agents[1].agent_id.clone();
    let ag1_after_org = rt.store.get_agent(&ag1_id).expect("get").expect("ag1");
    let grouped_ws_id = ag1_after_org.workspace_id.clone();
    assert!(
        ag1_after_org
            .task_summary
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty()),
        "AI Organizer must populate 1-line `task_summary`"
    );

    // 5. Manually switch ag1 into the manually created Workspace (`支付中心 v2`)
    client_a.move_agent_to_workspace_v2(&host_id, &ag1_id, Some(manual_ws_id.clone()), None, false);
    wait_agent_card(
        &client_b,
        &host_id,
        &ag1_id,
        Duration::from_secs(10),
        |a| a.workspace_id == manual_ws_id,
        "Manual workspace switch must sync to Client B",
    )
    .await;

    // 6. Move ag1 back to `待归类` (`make_unclassified = true`)
    client_a.move_agent_to_workspace_v2(&host_id, &ag1_id, None, None, true);
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let sb = client_b.fleet_sidebar(
                SidebarProjectSort::Recent,
                SidebarThreadFilter::All,
                "",
                Some(host_id.as_str()),
                None,
                None,
            );
            sb.projects.iter().any(|p| {
                p.unclassified_conversations
                    .iter()
                    .any(|c| c.agent.agent_id == ag1_id)
            })
        },
        "Moving agent with make_unclassified=true must return it cleanly to `待归类`",
    )
    .await;

    // 7. Disband `grouped_ws_id` (`keep_agents_unclassified = true`) -> ag2 returns to `待归类` without archiving!
    client_a.archive_workspace_v2(&host_id, &grouped_ws_id, true);
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let sb = client_b.fleet_sidebar(
                SidebarProjectSort::Recent,
                SidebarThreadFilter::All,
                "",
                Some(host_id.as_str()),
                None,
                None,
            );
            sb.projects.iter().any(|p| {
                !p.workspaces.iter().any(|w| w.workspace_id == grouped_ws_id)
                    && p.unclassified_conversations
                        .iter()
                        .any(|c| c.agent.agent_id == ag2_id)
            })
        },
        "Disbanding a Workspace must archive the Workspace while keeping its sessions alive in `待归类`",
    )
    .await;

    // 8. Manual Tab Handle Rename + Lock (`orbit.handle_locked=1`) must survive subsequent `summarize_agent`!
    client_a.update_agent_identity(
        &host_id,
        &ag1_id,
        Some("剪贴板修复".into()),
        None,
        None,
        true,
        false,
    );
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            rt.store.get_agent(&ag1_id).ok().flatten().is_some_and(|a| {
                a.handle.as_deref() == Some("剪贴板修复")
                    && a.labels.get("orbit.handle_locked").map(String::as_str) == Some("1")
            })
        },
        "Manual CJK tab handle rename must persist with lock label",
    )
    .await;

    client_a.summarize_agent(&host_id, &ag1_id);
    tokio::time::sleep(Duration::from_millis(600)).await;
    let after_resum = rt.store.get_agent(&ag1_id).expect("get").expect("ag1");
    assert_eq!(
        after_resum.handle.as_deref(),
        Some("剪贴板修复"),
        "User-locked tab handle must NEVER be overwritten by AI summarize"
    );
    assert!(
        after_resum
            .task_summary
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty()),
        "AI summarize must maintain live task_summary"
    );

    drop_core(client_a).await;
    drop_core(client_b).await;
    drop(rt);
}

// ============================================================================
// TEST 5: Trailing-Space POSIX Directory Isolation (Browse -> Upsert -> Diff -> Stage)
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_05_upsert_project_and_git_stage_preserve_trailing_space_directories() {
    let home = new_temp_dir("ts_home");
    let repos_root = new_temp_dir("ts_repos");
    let plain_repo = repos_root.join("project");
    let space_repo = repos_root.join("project ");
    init_git_repo_on_branch(&plain_repo, "main");
    init_git_repo_on_branch(&space_repo, "main");

    let stage_and_modify = |dir: &Path, filename: &str| {
        std::fs::write(dir.join(filename), "v1\n").expect("write v1");
        git_cmd(dir, &["add", filename]);
        git_cmd(dir, &["commit", "-m", "add unique file"]);
        std::fs::write(dir.join(filename), "v2\n").expect("write v2");
    };
    stage_and_modify(&plain_repo, "plain-only.txt");
    stage_and_modify(&space_repo, "space-only.txt");

    let plain_canon = std::fs::canonicalize(&plain_repo).expect("canon plain");
    let space_canon = std::fs::canonicalize(&space_repo).expect("canon space");
    let plain_str = plain_canon.to_string_lossy().to_string();
    let space_str = space_canon.to_string_lossy().to_string();
    assert_ne!(plain_str, space_str);
    assert!(space_str.ends_with("project "));

    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "client_space.db").await;

    // 1. Directory browser RPC on `project ` MUST return `current_path` ending in `project `.
    core.list_directory(&host_id, Some(space_str.clone()));
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            core.host_detail(&host_id)
                .and_then(|d| d.directory_listing)
                .is_some_and(|l| l.current_path == space_str)
        },
        "list_directory must preserve trailing space in current_path",
    )
    .await;

    // 2. Register ONLY `project ` via real `OrbitAppCore::upsert_project`
    let saved = core
        .upsert_project(None, &host_id, "project", vec![space_str.clone()])
        .expect("upsert_project");
    assert_eq!(saved.directories, vec![space_str.clone()]);

    assert_wait_sync(
        Duration::from_secs(10),
        || {
            rt.store.get_host_sync_state().ok().is_some_and(|st| {
                st.projects
                    .iter()
                    .any(|p| p.directories == vec![space_str.clone()])
            })
        },
        "daemon must persist exact trailing-space directory from UpsertHostProject",
    )
    .await;

    let sidebar = core.fleet_sidebar(
        SidebarProjectSort::Recent,
        SidebarThreadFilter::All,
        "",
        Some(&host_id),
        None,
        Some(&space_str),
    );
    assert!(
        sidebar.projects.iter().any(|g| g.primary_cwd == space_str),
        "sidebar project primary_cwd must preserve trailing space"
    );

    // 3. Git status & diff on `project ` MUST return ONLY `space-only.txt` (never `plain-only.txt`).
    core.fetch_git_status(&host_id, &space_str);
    core.fetch_git_diff(&host_id, &space_str, None, false);
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let gr = core.git_review(&host_id, &space_str, None);
            gr.status.is_some() && !gr.diff_files.is_empty()
        },
        "git review for `project ` must hydrate",
    )
    .await;
    let space_review = core.git_review(&host_id, &space_str, None);
    let space_status_files: Vec<&str> = space_review
        .status
        .as_ref()
        .expect("status")
        .files
        .iter()
        .map(|f| f.path.as_str())
        .collect();
    assert_eq!(space_status_files, vec!["space-only.txt"]);
    let space_diff_files: Vec<&str> = space_review
        .diff_files
        .iter()
        .map(|f| f.path.as_str())
        .collect();
    assert_eq!(space_diff_files, vec!["space-only.txt"]);

    // 4. Real `git_stage_files_on_host` on `project ` MUST succeed and leave `project` untouched
    core.git_stage_files_on_host(&host_id, &space_str, vec!["space-only.txt".into()], false)
        .await
        .expect("staging space-only.txt in registered `project ` must succeed");

    let git_out = |dir: &Path, args: &[&str]| -> String {
        let out = Command::new("git")
            .args(args)
            .current_dir(dir)
            .output()
            .expect("git cmd");
        assert!(out.status.success());
        String::from_utf8_lossy(&out.stdout).trim().to_string()
    };
    assert_eq!(
        git_out(&space_canon, &["diff", "--cached", "--name-only"]),
        "space-only.txt"
    );
    assert_eq!(git_out(&space_canon, &["diff", "--name-only"]), "");
    assert_eq!(
        git_out(&plain_canon, &["diff", "--cached", "--name-only"]),
        ""
    );
    assert_eq!(
        git_out(&plain_canon, &["diff", "--name-only"]),
        "plain-only.txt"
    );

    let sibling_err = core
        .git_stage_files_on_host(&host_id, &plain_str, vec!["plain-only.txt".into()], false)
        .await
        .expect_err("unregistered sibling `project` must remain denied");
    assert!(
        sibling_err.contains("git_mutation_denied") || sibling_err.contains("not a registered"),
        "unexpected error for unregistered sibling repo: {sibling_err}"
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// TEST 6: Server-Side Board CAS (Two Clients, rev 0 + conflict + force None) & Explicit Terminal Slot
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_06_board_server_side_cas_and_explicit_terminal_slot() {
    let home = new_temp_dir("cas_home");
    let repo = new_temp_dir("cas_repo");
    init_git_repo_on_branch(&repo, "main");
    let repo_canon = std::fs::canonicalize(&*repo).expect("canon repo");
    let repo_str = repo_canon.to_string_lossy().to_string();

    let (_addr, rt, uri) = spawn_daemon_with_uri(&home, None).await;
    let (core_a, host_a) = open_and_connect_core(home.join("client_a.db"), uri.clone()).await;
    let (core_b, host_b) = open_and_connect_core(home.join("client_b.db"), uri.clone()).await;

    // Create a workspace via Client A and wait until both clients see it.
    core_a.create_workspace_v2(
        &host_a,
        &repo_str,
        Some("CAS Mission".into()),
        WorkspaceIsolation::Local,
        WorktreeCreateMode::BranchOff,
        None,
        None,
        None,
    );
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let a_has = core_a
                .host_detail(&host_a)
                .is_some_and(|d| d.workspaces.iter().any(|w| w.title == "CAS Mission"));
            let b_has = core_b
                .host_detail(&host_b)
                .is_some_and(|d| d.workspaces.iter().any(|w| w.title == "CAS Mission"));
            a_has && b_has
        },
        "both clients must observe CAS Mission workspace",
    )
    .await;
    let ws_id = core_a
        .host_detail(&host_a)
        .expect("host_a detail")
        .workspaces
        .into_iter()
        .find(|w| w.title == "CAS Mission")
        .expect("CAS Mission workspace")
        .workspace_id;

    // 1. Rev 0 CAS: Client A saves with expected_revision = Some(0) -> succeeds (rev 1).
    let save_a0 = core_a
        .update_workspace_board_cas_on_host(
            &host_a,
            &ws_id,
            "alpha".into(),
            None,
            Some(0),
            Some("client-a".into()),
        )
        .await
        .expect("client A save from rev 0");
    assert!(save_a0.ok && !save_a0.conflict);
    assert_eq!(save_a0.board.revision, 1);
    assert_eq!(save_a0.board.content, "alpha");

    // 2. Rev 0 CAS conflict: Client B also tries expected_revision = Some(0) -> conflicts with rev 1 ("alpha").
    let save_b0 = core_b
        .update_workspace_board_cas_on_host(
            &host_b,
            &ws_id,
            "beta".into(),
            None,
            Some(0),
            Some("client-b".into()),
        )
        .await
        .expect("client B conflict from rev 0");
    assert!(!save_b0.ok && save_b0.conflict);
    assert_eq!(save_b0.board.revision, 1);
    assert_eq!(save_b0.board.content, "alpha");

    // 3. Normal CAS from rev 1: Client B succeeds -> rev 2; Client A with stale rev 1 conflicts!
    let save_b1 = core_b
        .update_workspace_board_cas_on_host(
            &host_b,
            &ws_id,
            "beta-v2".into(),
            None,
            Some(1),
            Some("client-b".into()),
        )
        .await
        .expect("client B save from rev 1");
    assert!(save_b1.ok && !save_b1.conflict);
    assert_eq!(save_b1.board.revision, 2);
    assert_eq!(save_b1.board.content, "beta-v2");

    let save_a1 = core_a
        .update_workspace_board_cas_on_host(
            &host_a,
            &ws_id,
            "alpha-stale".into(),
            None,
            Some(1),
            Some("client-a".into()),
        )
        .await
        .expect("client A stale save from rev 1");
    assert!(!save_a1.ok && save_a1.conflict);
    assert_eq!(save_a1.board.revision, 2);
    assert_eq!(save_a1.board.content, "beta-v2");

    // 4. Explicit force overwrite (`expected_revision: None`) succeeds -> rev 3.
    let force_a = core_a
        .update_workspace_board_cas_on_host(
            &host_a,
            &ws_id,
            "forced-v3".into(),
            None,
            None,
            Some("client-a".into()),
        )
        .await
        .expect("client A force overwrite");
    assert!(force_a.ok && !force_a.conflict);
    assert_eq!(force_a.board.revision, 3);
    assert_eq!(force_a.board.content, "forced-v3");

    // 5. Explicit terminal target slot (`start_terminal_slot` targeting slot 2)
    let slot1_init = core_a
        .terminal_screen_delta_slot(&host_a, 1, 0)
        .expect("slot 1 init");
    core_a.start_terminal_slot(&host_a, &repo_str, 96, 28, 2);
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let has_term = core_a
                .host_detail(&host_a)
                .is_some_and(|d| !d.terminals.is_empty());
            let slot2_resized = core_a
                .terminal_screen_delta_slot(&host_a, 2, 0)
                .is_some_and(|d| d.cols == 96 && d.rows == 28);
            has_term && slot2_resized
        },
        "start_terminal_slot(2) must attach PTY on slot 2",
    )
    .await;
    let slot1_after = core_a
        .terminal_screen_delta_slot(&host_a, 1, slot1_init.revision)
        .expect("slot 1 after");
    assert!(!slot1_after.reset);
    assert!(slot1_after.changed_rows.is_empty());

    // 6. Candidate daemon advertises `board_cas_supported = true`; legacy daemon defaults to false.
    assert!(
        core_a
            .host_detail(&host_a)
            .expect("host detail")
            .host
            .board_cas_supported,
        "candidate daemon must advertise board_cas_supported=true"
    );
    let legacy_host_info: orbit_protocol::HostInfo = serde_json::from_value(serde_json::json!({
        "host_id": host_b,
        "hostname": "legacy-daemon",
        "os": "linux",
        "arch": "x86_64",
        "public_key_b64": "pk",
        "protocol_version": orbit_protocol::PROTOCOL_VERSION,
        "daemon_version": "0.11.0-baseline",
        "available_providers": []
    }))
    .expect("legacy HostInfo deser");
    assert!(
        !legacy_host_info.board_cas_supported,
        "legacy HostInfo omitting board_cas_supported must default to false"
    );
    {
        let (core_legacy, host_legacy) =
            open_and_connect_core(home.join("client_legacy.db"), uri).await;
        let offline_core = OrbitAppCore::open_in_memory().expect("offline core");
        for rev in [0, 3] {
            let err = offline_core
                .update_workspace_board_cas_on_host(
                    &host_legacy,
                    &ws_id,
                    format!("legacy-attempt-{rev}"),
                    None,
                    Some(rev),
                    Some("legacy-ui".into()),
                )
                .await
                .expect_err("non-CAS host must reject guarded CAS locally");
            assert!(
                err.contains("board_cas_unsupported"),
                "expected board_cas_unsupported, got: {err}"
            );
        }
        drop_core(offline_core).await;
        drop_core(core_legacy).await;
    }

    // 7. Authoritative confirmed workspace rename / archive / unarchive RPCs
    assert!(
        core_a
            .rename_workspace_confirmed(&host_a, "ws_nonexistent_r2", "Ghost")
            .await
            .is_err()
    );
    assert!(
        core_a
            .archive_workspace_confirmed(&host_a, "ws_nonexistent_r2", false)
            .await
            .is_err()
    );
    assert!(
        core_a
            .unarchive_workspace_confirmed(&host_a, "ws_nonexistent_r2")
            .await
            .is_err()
    );
    core_a
        .rename_workspace_confirmed(&host_a, &ws_id, "CAS Mission Renamed")
        .await
        .expect("rename real workspace");
    core_a
        .archive_workspace_confirmed(&host_a, &ws_id, true)
        .await
        .expect("archive real workspace");
    core_a
        .unarchive_workspace_confirmed(&host_a, &ws_id)
        .await
        .expect("unarchive real workspace");

    // 8. Replacing an existing PTY on slot 3 MUST NOT leak early input into old directory's shell.
    #[cfg(unix)]
    {
        let dir_a = home.join("pty_dir_a");
        let dir_b = home.join("pty_dir_b");
        std::fs::create_dir_all(&dir_a).expect("mkdir dir_a");
        std::fs::create_dir_all(&dir_b).expect("mkdir dir_b");
        let dir_a_str = dir_a.to_string_lossy().to_string();
        let dir_b_str = dir_b.to_string_lossy().to_string();

        core_a.start_terminal_slot(&host_a, &dir_a_str, 96, 28, 3);
        assert_wait_sync(
            Duration::from_secs(10),
            || {
                core_a
                    .host_detail(&host_a)
                    .is_some_and(|d| d.terminals.iter().any(|t| t.cwd == dir_a_str))
            },
            "initial slot 3 PTY in dir_a must attach",
        )
        .await;
        core_a.send_terminal_input_slot(&host_a, 3, b"echo READY_A > ready_a.txt\n".to_vec());
        assert_wait_sync(
            Duration::from_secs(10),
            || dir_a.join("ready_a.txt").exists(),
            "initial dir_a PTY must execute commands",
        )
        .await;

        core_a.start_terminal_slot(&host_a, &dir_b_str, 96, 28, 3);
        core_a.send_terminal_input_slot(&host_a, 3, b"pwd > early_r2_marker.txt\n".to_vec());
        assert_wait_sync(
            Duration::from_secs(10),
            || dir_b.join("early_r2_marker.txt").exists(),
            "buffered early input must flush into the new dir_b PTY once TerminalAttached binds",
        )
        .await;
        assert!(
            !dir_a.join("early_r2_marker.txt").exists(),
            "early input sent during slot 3 replacement MUST NEVER leak into old dir_a PTY"
        );
    }

    drop_core(core_a).await;
    drop_core(core_b).await;
    drop(rt);
}

// ============================================================================
// TEST 7: Conflict Radar Self-Resolution, Post-Resolution Fence & Auto-Clear
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_07_conflict_radar_self_resolution_and_auto_clear_e2e() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("cr_home");
    let repo = new_temp_dir("cr_repo");
    init_git_repo_on_branch(&repo, "main");
    let repo_canon = std::fs::canonicalize(&*repo).expect("canon repo");
    let repo_str = repo_canon.to_string_lossy().to_string();

    let (_addr, rt, uri) = spawn_daemon_with_uri(&home, None).await;
    let (client_a, host_id) = open_and_connect_core(home.join("client_a.db"), uri.clone()).await;
    let (client_b, _) = open_and_connect_core(home.join("client_b.db"), uri.clone()).await;

    // 1. Create a curated Mission Workspace via Client A and wait until both clients observe it.
    client_a.create_workspace_v2(
        &host_id,
        &repo_str,
        Some("Conflict Radar E2E".into()),
        WorkspaceIsolation::Local,
        WorktreeCreateMode::BranchOff,
        None,
        None,
        None,
    );
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            client_a
                .host_detail(&host_id)
                .is_some_and(|d| d.workspaces.iter().any(|w| w.title == "Conflict Radar E2E"))
        },
        "Client A must observe Conflict Radar E2E workspace",
    )
    .await;
    let ws_id = client_a
        .host_detail(&host_id)
        .expect("host detail")
        .workspaces
        .into_iter()
        .find(|w| w.title == "Conflict Radar E2E")
        .expect("workspace")
        .workspace_id;

    // Spawn two sibling peers in the same checkout inside the workspace.
    client_a.spawn_workspace_peer(spawn_peer_req(
        &host_id,
        &ws_id,
        &repo_canon,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "Peer alpha",
        Some("alpha"),
        None,
    ));
    client_a.spawn_workspace_peer(spawn_peer_req(
        &host_id,
        &ws_id,
        &repo_canon,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "Peer beta",
        Some("beta"),
        None,
    ));
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            rt.store
                .list_agents_filtered(Some(&ws_id), false, false, None)
                .is_ok_and(|agents| agents.len() >= 2)
        },
        "Both peers must register in the workspace",
    )
    .await;
    let peers = rt
        .store
        .list_agents_filtered(Some(&ws_id), false, false, None)
        .expect("list peers");
    let ag1_id = peers[0].agent_id.clone();
    let ag2_id = peers[1].agent_id.clone();

    // 2. Both peers edit `src/main.rs` -> triggers Conflict Radar warning & sidebar `has_conflict = true`.
    rt.orchestrator
        .record_file_edit_and_check_conflict(&ag1_id, "src/main.rs")
        .await;
    rt.orchestrator
        .record_file_edit_and_check_conflict(&ag2_id, "src/main.rs")
        .await;

    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let sb = client_b.fleet_sidebar(
                SidebarProjectSort::Recent,
                SidebarThreadFilter::All,
                "",
                Some(host_id.as_str()),
                None,
                None,
            );
            sb.projects.iter().any(|p| {
                p.workspaces
                    .iter()
                    .any(|w| w.workspace_id == ws_id && w.has_conflict)
            })
        },
        "Sidebar must show has_conflict=true after concurrent peer edits",
    )
    .await;

    // 3. Resolve conflict via Client A RPC (confirmed) -> ConflictResolved syncs to Client B & clears badge!
    client_a
        .resolve_workspace_conflict_confirmed(
            &host_id,
            &ws_id,
            Some("./src/main.rs".into()),
            Some("Merged changes cleanly".into()),
        )
        .await
        .expect("resolve workspace conflict");

    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let sb = client_b.fleet_sidebar(
                SidebarProjectSort::Recent,
                SidebarThreadFilter::All,
                "",
                Some(host_id.as_str()),
                None,
                None,
            );
            sb.projects.iter().any(|p| {
                p.workspaces
                    .iter()
                    .any(|w| w.workspace_id == ws_id && !w.has_conflict)
            })
        },
        "Sidebar has_conflict must immediately clear on Client B after ConflictResolved",
    )
    .await;

    // 4. Single follow-up edit by ag2 alone must NOT falsely re-trigger Conflict Radar!
    rt.orchestrator
        .record_file_edit_and_check_conflict(&ag2_id, "src/main.rs")
        .await;
    tokio::time::sleep(Duration::from_millis(250)).await;
    let events_after_single = rt
        .store
        .list_workspace_events(&ws_id, 50)
        .expect("list events");
    assert!(
        orbit_protocol::compute_active_workspace_conflicts(&events_after_single, 0, None, false)
            .is_empty(),
        "Single follow-up edit after resolution must not re-trigger Conflict Radar"
    );

    // 5. New concurrent edit by ag1 DOES re-trigger Conflict Radar -> archiving ag2 auto-resolves!
    rt.orchestrator
        .record_file_edit_and_check_conflict(&ag1_id, "src/main.rs")
        .await;
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let sb = client_b.fleet_sidebar(
                SidebarProjectSort::Recent,
                SidebarThreadFilter::All,
                "",
                Some(host_id.as_str()),
                None,
                None,
            );
            sb.projects.iter().any(|p| {
                p.workspaces
                    .iter()
                    .any(|w| w.workspace_id == ws_id && w.has_conflict)
            })
        },
        "Subsequent concurrent edits by both peers must re-trigger Conflict Radar",
    )
    .await;

    client_a.archive_agent(&host_id, &ag2_id);
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let sb = client_b.fleet_sidebar(
                SidebarProjectSort::Recent,
                SidebarThreadFilter::All,
                "",
                Some(host_id.as_str()),
                None,
                None,
            );
            sb.projects.iter().any(|p| {
                p.workspaces
                    .iter()
                    .any(|w| w.workspace_id == ws_id && !w.has_conflict)
            })
        },
        "Archiving conflicting peer down to 1 active peer must auto-resolve stale Conflict Radar",
    )
    .await;

    drop_core(client_a).await;
    drop_core(client_b).await;
    drop(rt);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_local_new_conversation_never_auto_clusters_into_curated_worktree() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("ac_no_wt_home");
    let repo = new_temp_dir("ac_no_wt_repo");
    init_git_repo_on_branch(&repo, "main");
    let repo_str = repo.to_string_lossy().to_string();

    let (_addr, rt, core, host_id) = start_daemon_and_core(&home, "ac_no_wt_client.db").await;

    // 1. Create an isolated Worktree conversation that edits a file and becomes a curated workspace.
    let mut wt_req = app_create_agent_req(
        &host_id,
        &repo_str,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "[MOCK:EDIT_FILE] FILE=crates/orbit-client-core/src/app_core.rs Refactor worktree sync in app_core.rs",
    );
    wt_req.handle = Some("wt-seed".into());
    wt_req.worktree_branch = Some("feat/wt-isolated");
    core.create_agent_with_profile(wt_req, None);

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let Ok(agents) = rt.store.list_agents_filtered(None, false, false, None) else {
                return false;
            };
            let Some(seed) = agents
                .iter()
                .find(|a| a.handle.as_deref() == Some("wt-seed"))
            else {
                return false;
            };
            rt.store
                .list_workspace_events(&seed.workspace_id, 20)
                .ok()
                .is_some_and(|evs| evs.iter().any(|e| e.kind == WorkspaceEventKind::FileEdited))
        },
        "wt-seed must finish editing in worktree",
    )
    .await;

    let wt_ws_id = rt
        .store
        .list_agents_filtered(None, false, false, None)
        .expect("agents")
        .into_iter()
        .find(|a| a.handle.as_deref() == Some("wt-seed"))
        .expect("wt-seed")
        .workspace_id;
    let wt_ws = rt
        .store
        .get_workspace(&wt_ws_id)
        .expect("get wt ws")
        .expect("wt ws exists");
    assert!(wt_ws.is_worktree, "seed workspace must be a worktree");
    rt.orchestrator
        .update_workspace_goal(
            &wt_ws_id,
            Some("Worktree Sync Feature".into()),
            Some("Refactor worktree sync in app_core.rs".into()),
        )
        .expect("curate wt ws");

    // 2. Create a LOCAL conversation (`worktree_branch = None`, `auto_cluster = Some(true)`) that
    //    strongly overlaps the curated Worktree workspace's handle, title, and edited file.
    let mut local_req = app_create_agent_req(
        &host_id,
        &repo_str,
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "Coordinate with @wt-seed on Worktree Sync Feature in crates/orbit-client-core/src/app_core.rs",
    );
    local_req.handle = Some("local-explicit".into());
    local_req.auto_cluster = Some(true);
    core.create_agent_with_profile(local_req, None);

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            rt.store
                .list_agents_filtered(None, false, false, None)
                .ok()
                .is_some_and(|list| {
                    list.iter()
                        .any(|a| a.handle.as_deref() == Some("local-explicit"))
                })
        },
        "local-explicit agent must be created",
    )
    .await;

    let local_agent = rt
        .store
        .list_agents_filtered(None, false, false, None)
        .expect("agents")
        .into_iter()
        .find(|a| a.handle.as_deref() == Some("local-explicit"))
        .expect("local-explicit exists");
    let local_ws = rt
        .store
        .get_workspace(&local_agent.workspace_id)
        .expect("get local ws")
        .expect("local ws exists");

    assert_ne!(
        local_agent.workspace_id, wt_ws_id,
        "local conversation must NOT be auto-clustered into curated worktree workspace"
    );
    assert!(
        !local_ws.is_worktree,
        "local conversation must stay in a local non-worktree workspace"
    );
    assert_eq!(
        orbit_daemon::workspace_cluster::normalize_root_path(&local_agent.cwd),
        orbit_daemon::workspace_cluster::normalize_root_path(&repo_str),
        "local conversation cwd must remain in the main checkout, not a worktree path"
    );

    drop_core(core).await;
    drop(rt);
}
