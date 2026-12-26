#![cfg(unix)]
//! Comprehensive Multi-User Shared-Devbox Scoped Fleet Mesh & Chaos Stress E2E Test Suite.
//!
//! Covers:
//! 1. 3-user shared Devbox 6-daemon + 1-relay topology with colliding `"MacBook Pro"` labels across
//!    `orbit_control`, `PersonalRouterManager` scoped APIs, and `FinishSubscriptionManager`.
//! 2. Multi-hop `MeshScope` inheritance, narrowing, widening/cross-mesh rejection, and immutable
//!    `UpdateAgent` security labels.
//! 3. `SyncMeshMembers` LWW tombstones, stale resurrection defense, `OrbitAppCore`
//!    `set_host_mesh_participate` opt-out / re-enable isolation, and Cloud Vault canonical `fleet_id`.
//! 4. Phase 2 Scoped Mesh Token E2EE (Direct `/ws` + Noise NK E2EE Relay), `mesh_token_forbidden`
//!    and `mesh_scope_forbidden` walls, cross-mesh `RevokeMeshToken`, zero cross-mesh broadcasts,
//!    and immediate disconnect on revocation or `rotate_pairing_secret`.
//! 5. Fail-closed unscoped RPCs (`mesh_id_required`) and `CreateSchedule` / `RunScheduleOnce`
//!    `mesh_scope` propagation & cross-mesh `ExistingAgent` block.
//! 6. Concurrent brute-force chaos across 3 meshes on a single shared Devbox asserting zero panics,
//!    zero deadlocks, zero cross-mesh leaks, and deterministic LWW convergence.
//! 7. Legacy `"default"` compatibility across multi-mesh daemons, explicit MCP `mesh_id` routing &
//!    non-escalation, fail-closed pure multi-user isolation without `"default"`, and human prompt
//!    thread scope adoption.

mod common;

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use common::{
    assert_wait, assert_wait_sync, connect_direct_scoped, connect_relay_scoped,
    create_agent_rpc_result, create_workspace_rpc_result, default_create_agent_request,
    default_create_workspace_request, direct_pairing_uri, drop_core, ensure_mock_claude_installed,
    exec_tool_ok, init_git_repo_with_files, issue_mesh_token_rpc, list_agents_rpc,
    member_spec_direct, member_spec_relay, new_temp_dir, open_core, revoke_mesh_token_rpc,
    send_prompt_rpc, start_allowlisted_relay, wait_session_disconnected, wait_until,
};
use orbit_client_core::cloud_sync::{
    CloudSyncLocalMeta, CloudVaultPayload, LocalHostSyncRecord, SyncedFleetNetwork,
    SyncedHostEntry, merge_cloud_vault_with_network,
};
use orbit_client_core::{ClientInboundEvent, HostConnectionState, HostSessionHandle};
use orbit_daemon::connected_hosts::RemoteHostEvent;
use orbit_daemon::{DaemonRuntime, spawn_embedded_daemon};
use orbit_protocol::{
    AgentStatus, AgentSummary, ConnectedHostStatus, HostProjectEntry, LABEL_MESH_HOSTS,
    LABEL_MESH_ID, MeshScope, OrchestrationConfig, ProviderKind, ScheduleNewAgentConfig,
    ScheduleTarget, SessionMode, WireMessage,
};
use orbit_store::{StoredHostMeta, StoredHostProfile};
use serde_json::json;
use uuid::Uuid;

fn init_scoped_git_repo(dir: &Path, secret_marker: &str) {
    let readme = format!("# {secret_marker}\n");
    let agents = format!("# Marker {secret_marker}\nRules for {secret_marker}.\n");
    init_git_repo_with_files(
        dir,
        "main",
        &[("README.md", &readme), ("AGENTS.md", &agents)],
        "initial commit",
    );
}

async fn register_host_project(
    rt: &Arc<DaemonRuntime>,
    addr: std::net::SocketAddr,
    name: &str,
    repo: &Path,
) {
    rt.store
        .upsert_host_project(&HostProjectEntry {
            project_id: format!("proj_{name}_{}", &Uuid::new_v4().simple().to_string()[..6]),
            name: name.to_string(),
            directories: vec![repo.to_string_lossy().to_string()],
            sort_order: 0,
            hidden: false,
            updated_at_ms: 1_000,
        })
        .expect("upsert host project");
    let secret = rt.active_pairing_secret().expect("sec");
    let client = connect_direct_scoped(rt, addr, &secret, None).await;
    let mut ws_req = default_create_workspace_request(repo.to_string_lossy(), Some(name.into()));
    ws_req.is_curated = Some(false);
    create_workspace_rpc_result(&client, ws_req, Duration::from_secs(5))
        .await
        .expect("seed host project workspace");
    drop(client);
}

async fn create_scoped_agent_via_wire(
    client: &HostSessionHandle,
    cwd: &Path,
    title: &str,
    parent_agent_id: Option<String>,
    mesh_scope: Option<MeshScope>,
) -> Result<AgentSummary, (String, String)> {
    let mut req = default_create_agent_request(
        cwd.to_string_lossy(),
        ProviderKind::ClaudeCode,
        "[MOCK:QUICK]",
    );
    req.title = Some(title.to_string());
    req.parent_agent_id = parent_agent_id;
    req.mesh_scope = mesh_scope;
    create_agent_rpc_result(client, req, Duration::from_secs(10)).await
}

async fn expect_rpc_err(
    client: &HostSessionHandle,
    msg: WireMessage,
    expected_code: &str,
) -> String {
    let req_id = Uuid::new_v4();
    let msg = inject_request_id(msg, req_id);
    let reply = client
        .request(msg, Duration::from_secs(6), |w| {
            matches!(
                w,
                WireMessage::RpcError { request_id: Some(r), .. }
                    | WireMessage::Ack { request_id: r }
                    | WireMessage::AgentCreated { request_id: r, .. }
                    | WireMessage::ConnectedHostsSnapshot { request_id: r, .. }
                    | WireMessage::ConnectedHostAdded { request_id: r, .. }
                    | WireMessage::MeshScopeMigrated { request_id: r, .. }
                    | WireMessage::MeshTokensSnapshot { request_id: r, .. }
                    | WireMessage::MeshTokenIssued { request_id: r, .. }
                    | WireMessage::ScheduleCreated { request_id: r, .. }
                    | WireMessage::TerminalAttached { request_id: r, .. }
                    | WireMessage::HostRelayConfigured { request_id: r, .. }
                    | WireMessage::OrchestrationConfigSnapshot { request_id: r, .. }
                    if *r == req_id
            )
        })
        .await
        .expect("wire rpc response");
    match reply {
        WireMessage::RpcError { code, message, .. } => {
            assert_eq!(
                code, expected_code,
                "expected RpcError code `{expected_code}`, got `{code}` ({message})"
            );
            message
        }
        other => panic!("expected RpcError `{expected_code}`, got {other:?}"),
    }
}

fn inject_request_id(msg: WireMessage, req_id: Uuid) -> WireMessage {
    match msg {
        WireMessage::IssueMeshToken {
            mesh_id,
            peer_host_id,
            label,
            allowed_host_ids,
            ttl_secs,
            ..
        } => WireMessage::IssueMeshToken {
            request_id: req_id,
            mesh_id,
            peer_host_id,
            label,
            allowed_host_ids,
            ttl_secs,
        },
        WireMessage::ListMeshTokens { mesh_id, .. } => WireMessage::ListMeshTokens {
            request_id: req_id,
            mesh_id,
        },
        WireMessage::AddConnectedHost {
            label,
            pairing_uri,
            ssh_alias,
            remote_daemon_port,
            mesh_id,
            token_id,
            ..
        } => WireMessage::AddConnectedHost {
            request_id: req_id,
            label,
            pairing_uri,
            ssh_alias,
            remote_daemon_port,
            mesh_id,
            token_id,
        },
        WireMessage::SyncMeshMembers {
            mesh_id,
            members,
            removed_hosts,
            ..
        } => WireMessage::SyncMeshMembers {
            request_id: req_id,
            mesh_id,
            members,
            removed_hosts,
        },
        WireMessage::MigrateMeshScope {
            from_mesh_id,
            to_mesh_id,
            ..
        } => WireMessage::MigrateMeshScope {
            request_id: req_id,
            from_mesh_id,
            to_mesh_id,
        },
        WireMessage::ListConnectedHosts { mesh_id, .. } => WireMessage::ListConnectedHosts {
            request_id: req_id,
            mesh_id,
        },
        WireMessage::UpdateOrchestrationConfig { config, .. } => {
            WireMessage::UpdateOrchestrationConfig {
                request_id: req_id,
                config,
            }
        }
        WireMessage::CreateTerminal {
            cwd,
            title,
            cols,
            rows,
            slot,
            ..
        } => WireMessage::CreateTerminal {
            request_id: req_id,
            cwd,
            title,
            cols,
            rows,
            slot,
        },
        WireMessage::ConfigureHostRelay { relay_url, .. } => WireMessage::ConfigureHostRelay {
            request_id: req_id,
            relay_url,
        },
        WireMessage::CreateSchedule(mut req) => {
            req.request_id = req_id;
            WireMessage::CreateSchedule(req)
        }
        other => other,
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn scoped_mesh_three_user_shared_devbox_full_isolation() {
    ensure_mock_claude_installed();

    let d_dev = new_temp_dir("s1_dev");
    let d_mac_a = new_temp_dir("s1_ma");
    let d_spk_a = new_temp_dir("s1_sa");
    let d_mac_b = new_temp_dir("s1_mb");
    let d_gpu_b = new_temp_dir("s1_gb");
    let d_mac_c = new_temp_dir("s1_mc");
    let repo_root = new_temp_dir("s1_repos");

    let repo_dev = repo_root.join("dev-shared");
    let repo_mac_a = repo_root.join("alice-mac-proj");
    let repo_spark_a = repo_root.join("alice-spark-proj");
    let repo_mac_b = repo_root.join("bob-mac-proj");
    let repo_gpu_b = repo_root.join("bob-gpu-proj");
    let repo_mac_c = repo_root.join("carol-mac-proj");
    init_scoped_git_repo(&repo_dev, "DEVBOX_SHARED");
    init_scoped_git_repo(&repo_mac_a, "ALICE_MAC_ONLY_SECRET");
    init_scoped_git_repo(&repo_spark_a, "ALICE_SPARK_ONLY_SECRET");
    init_scoped_git_repo(&repo_mac_b, "BOB_MAC_ONLY_SECRET");
    init_scoped_git_repo(&repo_gpu_b, "BOB_GPU_ONLY_SECRET");
    init_scoped_git_repo(&repo_mac_c, "CAROL_MAC_ONLY_SECRET");

    let pre_dev = DaemonRuntime::bootstrap(&d_dev).await.expect("boot dev");
    let pre_ma = DaemonRuntime::bootstrap(&d_mac_a).await.expect("boot ma");
    let pre_gb = DaemonRuntime::bootstrap(&d_gpu_b).await.expect("boot gb");
    let (relay_url, relay_handle) = start_allowlisted_relay(&[
        pre_dev.keypair.public_key_b64.clone(),
        pre_ma.keypair.public_key_b64.clone(),
        pre_gb.keypair.public_key_b64.clone(),
    ])
    .await;
    drop((pre_dev, pre_ma, pre_gb));

    let (dev_addr, dev_rt) = spawn_embedded_daemon(d_dev.to_path_buf(), Some(relay_url.clone()))
        .await
        .expect("spawn devbox");
    let (ma_addr, ma_rt) = spawn_embedded_daemon(d_mac_a.to_path_buf(), Some(relay_url.clone()))
        .await
        .expect("spawn mac_a");
    let (sa_addr, sa_rt) = spawn_embedded_daemon(d_spk_a.to_path_buf(), None)
        .await
        .expect("spawn spark_a");
    let (mb_addr, mb_rt) = spawn_embedded_daemon(d_mac_b.to_path_buf(), None)
        .await
        .expect("spawn mac_b");
    let (gb_addr, gb_rt) = spawn_embedded_daemon(d_gpu_b.to_path_buf(), Some(relay_url.clone()))
        .await
        .expect("spawn gpu_b");
    let (mc_addr, mc_rt) = spawn_embedded_daemon(d_mac_c.to_path_buf(), None)
        .await
        .expect("spawn mac_c");

    register_host_project(&dev_rt, dev_addr, "dev-shared", &repo_dev).await;
    register_host_project(&ma_rt, ma_addr, "alice-mac-proj", &repo_mac_a).await;
    register_host_project(&sa_rt, sa_addr, "alice-spark-proj", &repo_spark_a).await;
    register_host_project(&mb_rt, mb_addr, "bob-mac-proj", &repo_mac_b).await;
    register_host_project(&gb_rt, gb_addr, "bob-gpu-proj", &repo_gpu_b).await;
    register_host_project(&mc_rt, mc_addr, "carol-mac-proj", &repo_mac_c).await;

    tokio::time::sleep(Duration::from_millis(180)).await;

    // Register all 3 users onto the SAME shared Devbox with colliding "MacBook Pro" labels!
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_alice",
            vec![
                member_spec_relay(&ma_rt, &relay_url, "MacBook Pro", 1000),
                member_spec_direct(&sa_rt, sa_addr, "Spark", 1000),
            ],
            HashMap::new(),
        )
        .await
        .expect("sync mesh_alice");
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_bob",
            vec![
                member_spec_direct(&mb_rt, mb_addr, "MacBook Pro", 1000),
                member_spec_relay(&gb_rt, &relay_url, "GPU-Node", 1000),
            ],
            HashMap::new(),
        )
        .await
        .expect("sync mesh_bob");
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_carol",
            vec![member_spec_direct(&mc_rt, mc_addr, "MacBook Pro", 1000)],
            HashMap::new(),
        )
        .await
        .expect("sync mesh_carol");

    assert_wait(
        Duration::from_secs(12),
        || async {
            let a = dev_rt
                .connected_hosts
                .list_summaries_for_mesh("mesh_alice")
                .await;
            let b = dev_rt
                .connected_hosts
                .list_summaries_for_mesh("mesh_bob")
                .await;
            let c = dev_rt
                .connected_hosts
                .list_summaries_for_mesh("mesh_carol")
                .await;
            a.len() == 2
                && b.len() == 2
                && c.len() == 1
                && a.iter().all(|h| h.status == ConnectedHostStatus::Online)
                && b.iter().all(|h| h.status == ConnectedHostStatus::Online)
                && c.iter().all(|h| h.status == ConnectedHostStatus::Online)
        },
        "all 3 isolated meshes must come online on shared Devbox",
    )
    .await;

    let dev_secret = dev_rt.active_pairing_secret().expect("dev secret");
    let master = connect_direct_scoped(&dev_rt, dev_addr, &dev_secret, None).await;
    let alice_ag = create_scoped_agent_via_wire(
        &master,
        &repo_dev,
        "Alice Agent",
        None,
        MeshScope::new("mesh_alice", Vec::<String>::new()),
    )
    .await
    .expect("create alice agent");
    let bob_ag = create_scoped_agent_via_wire(
        &master,
        &repo_dev,
        "Bob Agent",
        None,
        MeshScope::new("mesh_bob", Vec::<String>::new()),
    )
    .await
    .expect("create bob agent");
    let carol_ag = create_scoped_agent_via_wire(
        &master,
        &repo_dev,
        "Carol Agent",
        None,
        MeshScope::new("mesh_carol", Vec::<String>::new()),
    )
    .await
    .expect("create carol agent");

    for (agent, expected_hosts, forbidden_hosts, expected_proj, forbidden_projs) in [
        (
            &alice_ag,
            vec![
                ma_rt.host_info.host_id.clone(),
                sa_rt.host_info.host_id.clone(),
            ],
            vec![
                mb_rt.host_info.host_id.clone(),
                gb_rt.host_info.host_id.clone(),
                mc_rt.host_info.host_id.clone(),
            ],
            "alice-mac-proj",
            vec!["bob-mac-proj", "bob-gpu-proj", "carol-mac-proj"],
        ),
        (
            &bob_ag,
            vec![
                mb_rt.host_info.host_id.clone(),
                gb_rt.host_info.host_id.clone(),
            ],
            vec![
                ma_rt.host_info.host_id.clone(),
                sa_rt.host_info.host_id.clone(),
                mc_rt.host_info.host_id.clone(),
            ],
            "bob-gpu-proj",
            vec!["alice-mac-proj", "alice-spark-proj", "carol-mac-proj"],
        ),
        (
            &carol_ag,
            vec![mc_rt.host_info.host_id.clone()],
            vec![
                ma_rt.host_info.host_id.clone(),
                sa_rt.host_info.host_id.clone(),
                mb_rt.host_info.host_id.clone(),
                gb_rt.host_info.host_id.clone(),
            ],
            "carol-mac-proj",
            vec!["alice-mac-proj", "bob-mac-proj", "bob-gpu-proj"],
        ),
    ] {
        let hosts_res = exec_tool_ok(
            &dev_rt,
            Some(&agent.agent_id),
            "orbit_control",
            json!({"action": "list_hosts"}),
        )
        .await;
        for exp in &expected_hosts {
            assert!(
                hosts_res.text.contains(exp),
                "{} missing expected host {exp}: {}",
                agent.title,
                hosts_res.text
            );
        }
        for forbid in &forbidden_hosts {
            assert!(
                !hosts_res.text.contains(forbid),
                "CROSS-MESH LEAK in {} list_hosts ({forbid}): {}",
                agent.title,
                hosts_res.text
            );
        }

        let proj_res = exec_tool_ok(
            &dev_rt,
            Some(&agent.agent_id),
            "orbit_control",
            json!({"action": "list_projects", "host_id": "all"}),
        )
        .await;
        assert!(
            proj_res.text.contains(expected_proj),
            "{} missing {expected_proj}: {}",
            agent.title,
            proj_res.text
        );
        for forbid_p in &forbidden_projs {
            assert!(
                !proj_res.text.contains(forbid_p),
                "CROSS-MESH PROJECT LEAK in {} ({forbid_p}): {}",
                agent.title,
                proj_res.text
            );
        }
    }

    // Colliding "MacBook Pro" label resolves strictly to EACH user's own Mac!
    for (agent, cwd, expected_secret, forbidden_secret) in [
        (
            &alice_ag,
            &repo_mac_a,
            "ALICE_MAC_ONLY_SECRET",
            "BOB_MAC_ONLY_SECRET",
        ),
        (
            &bob_ag,
            &repo_mac_b,
            "BOB_MAC_ONLY_SECRET",
            "ALICE_MAC_ONLY_SECRET",
        ),
        (
            &carol_ag,
            &repo_mac_c,
            "CAROL_MAC_ONLY_SECRET",
            "BOB_MAC_ONLY_SECRET",
        ),
    ] {
        let ctx_res = exec_tool_ok(
            &dev_rt,
            Some(&agent.agent_id),
            "orbit_control",
            json!({
                "action": "inspect_project_context",
                "host_id": "MacBook Pro",
                "cwd": cwd.to_string_lossy().to_string(),
            }),
        )
        .await;
        assert!(ctx_res.text.contains(expected_secret));
        assert!(!ctx_res.text.contains(forbidden_secret));
    }

    // Cross-user explicit host_id MUST be rejected by orbit_control & PersonalRouterManager!
    let cross_res = orbit_daemon::tools::execute_tool(
        &dev_rt,
        Some(&alice_ag.agent_id),
        "orbit_control",
        json!({
            "action": "inspect_project_context",
            "host_id": mb_rt.host_info.host_id,
            "cwd": repo_mac_b.to_string_lossy().to_string(),
        }),
    )
    .await;
    assert!(
        cross_res.is_error,
        "Alice must NOT inspect Bob's Mac-B: {}",
        cross_res.text
    );

    let alice_scope = alice_ag.mesh_scope().expect("alice scope");
    let bob_scope = bob_ag.mesh_scope().expect("bob scope");
    let pr_alice_hosts = dev_rt
        .personal_router
        .discover_fleet_router_hosts_for_scope(Some(&alice_scope))
        .await;
    assert!(
        pr_alice_hosts
            .iter()
            .any(|h| h.host_id == ma_rt.host_info.host_id)
            && !pr_alice_hosts
                .iter()
                .any(|h| h.host_id == mb_rt.host_info.host_id)
            && !pr_alice_hosts
                .iter()
                .any(|h| h.host_id == mc_rt.host_info.host_id),
        "PersonalRouter discover_fleet_router_hosts_for_scope leaked cross-mesh hosts"
    );
    let pr_bob_projects = dev_rt
        .personal_router
        .list_fleet_projects_for_scope(Some(&bob_scope), Some("all"))
        .await;
    assert!(
        pr_bob_projects.iter().any(|p| p.name == "bob-gpu-proj")
            && !pr_bob_projects.iter().any(|p| p.name == "alice-mac-proj")
            && !pr_bob_projects.iter().any(|p| p.name == "carol-mac-proj"),
        "PersonalRouter list_fleet_projects_for_scope leaked cross-mesh projects"
    );
    assert!(
        dev_rt
            .personal_router
            .inspect_project_context_for_scope(
                Some(&alice_scope),
                Some(&mb_rt.host_info.host_id),
                &repo_mac_b.to_string_lossy(),
            )
            .await
            .is_err(),
        "PersonalRouter inspect_project_context_for_scope must deny cross-mesh host_id"
    );

    // FinishSubscriptionManager ignores RemoteHostEvent from other meshes even on same target host_id
    let fake_remote_child_id = format!("remote_child_{}", Uuid::new_v4().simple());
    dev_rt
        .finish_subs
        .register(
            alice_ag.agent_id.clone(),
            fake_remote_child_id.clone(),
            Some(ma_rt.host_info.host_id.clone()),
            false,
        )
        .await
        .expect("register finish sub");

    let mut wrong_mesh_summary = alice_ag.clone();
    wrong_mesh_summary.agent_id = fake_remote_child_id.clone();
    wrong_mesh_summary.status = AgentStatus::Closed;

    let _ = dev_rt
        .connected_hosts
        .remote_events_tx
        .send(RemoteHostEvent::AgentUpdated {
            mesh_id: "mesh_bob".to_string(),
            host_id: ma_rt.host_info.host_id.clone(),
            agent: Box::new(wrong_mesh_summary.clone()),
        });
    tokio::time::sleep(Duration::from_millis(250)).await;
    assert!(
        dev_rt
            .store
            .list_finish_subscriptions()
            .expect("list finish subs")
            .iter()
            .any(|s| s.child_agent_id == fake_remote_child_id),
        "FinishSubscriptionManager MUST ignore RemoteHostEvent emitted under `mesh_bob`"
    );

    let _ = dev_rt
        .connected_hosts
        .remote_events_tx
        .send(RemoteHostEvent::AgentUpdated {
            mesh_id: "mesh_alice".to_string(),
            host_id: ma_rt.host_info.host_id.clone(),
            agent: Box::new(wrong_mesh_summary),
        });
    assert_wait_sync(
        Duration::from_secs(5),
        || {
            !dev_rt
                .store
                .list_finish_subscriptions()
                .expect("list finish subs")
                .iter()
                .any(|s| s.child_agent_id == fake_remote_child_id)
        },
        "FinishSubscriptionManager must settle on matching mesh_id",
    )
    .await;

    drop(master);
    relay_handle.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scoped_mesh_multihop_inheritance_narrowing_and_immutable_labels() {
    ensure_mock_claude_installed();

    let d_dev = new_temp_dir("s2_dev");
    let d_ma = new_temp_dir("s2_ma");
    let d_sa = new_temp_dir("s2_sa");
    let d_mb = new_temp_dir("s2_mb");
    let repo_dir = new_temp_dir("s2_repo");
    init_scoped_git_repo(&repo_dir, "S2_REPO");

    let (dev_addr, dev_rt) = spawn_embedded_daemon(d_dev.to_path_buf(), None)
        .await
        .expect("spawn dev");
    let (ma_addr, ma_rt) = spawn_embedded_daemon(d_ma.to_path_buf(), None)
        .await
        .expect("spawn ma");
    let (sa_addr, sa_rt) = spawn_embedded_daemon(d_sa.to_path_buf(), None)
        .await
        .expect("spawn sa");
    let (mb_addr, mb_rt) = spawn_embedded_daemon(d_mb.to_path_buf(), None)
        .await
        .expect("spawn mb");

    let ma_id = ma_rt.host_info.host_id.clone();
    let sa_id = sa_rt.host_info.host_id.clone();
    let mb_id = mb_rt.host_info.host_id.clone();

    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_alice",
            vec![
                member_spec_direct(&ma_rt, ma_addr, "Mac-A", 1000),
                member_spec_direct(&sa_rt, sa_addr, "Spark-A", 1000),
            ],
            HashMap::new(),
        )
        .await
        .expect("sync mesh_alice");
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_bob",
            vec![member_spec_direct(&mb_rt, mb_addr, "Mac-B", 1000)],
            HashMap::new(),
        )
        .await
        .expect("sync mesh_bob");

    let secret = dev_rt.active_pairing_secret().expect("secret");
    let client = connect_direct_scoped(&dev_rt, dev_addr, &secret, Some("mesh_alice")).await;

    // 1. Parent scoped to [Mac-A, Spark-A] in mesh_alice
    let parent = create_scoped_agent_via_wire(
        &client,
        &repo_dir,
        "Parent MultiHop",
        None,
        MeshScope::new("mesh_alice", vec![ma_id.clone(), sa_id.clone()]),
    )
    .await
    .expect("create parent");
    assert_eq!(
        parent.mesh_scope(),
        MeshScope::new("mesh_alice", vec![ma_id.clone(), sa_id.clone()])
    );

    // 2. Child omits mesh_scope -> inherits [Mac-A, Spark-A]
    let child = create_scoped_agent_via_wire(
        &client,
        &repo_dir,
        "Child Inherit",
        Some(parent.agent_id.clone()),
        None,
    )
    .await
    .expect("create child");
    assert_eq!(child.mesh_scope(), parent.mesh_scope());

    // 3. Grandchild narrows to [Spark-A] only
    let grandchild = create_scoped_agent_via_wire(
        &client,
        &repo_dir,
        "Grandchild Narrow",
        Some(child.agent_id.clone()),
        MeshScope::new("mesh_alice", vec![sa_id.clone()]),
    )
    .await
    .expect("create grandchild");
    assert_eq!(
        grandchild.mesh_scope(),
        MeshScope::new("mesh_alice", vec![sa_id.clone()])
    );

    // 4. Attenuation, disjoint rejection, and cross-mesh escape rejection
    let widened_attempt = create_scoped_agent_via_wire(
        &client,
        &repo_dir,
        "GG Widened Attenuated",
        Some(grandchild.agent_id.clone()),
        MeshScope::new("mesh_alice", vec![ma_id.clone(), sa_id.clone()]),
    )
    .await
    .expect("intersection retains [Spark-A] only");
    assert_eq!(
        widened_attempt.mesh_scope(),
        MeshScope::new("mesh_alice", vec![sa_id.clone()]),
        "attenuation must NEVER widen parent scope back to include Mac-A"
    );

    let (disjoint_code, disjoint_msg) = create_scoped_agent_via_wire(
        &client,
        &repo_dir,
        "Disjoint Escape",
        Some(grandchild.agent_id.clone()),
        MeshScope::new("mesh_alice", vec![ma_id.clone()]),
    )
    .await
    .expect_err("disjoint host must fail");
    assert_eq!(disjoint_code, "create_agent_failed");
    assert!(disjoint_msg.contains("mesh_scope violation"));

    let (jump_code, _) = create_scoped_agent_via_wire(
        &client,
        &repo_dir,
        "CrossMesh Escape",
        Some(grandchild.agent_id.clone()),
        MeshScope::new("mesh_bob", Vec::<String>::new()),
    )
    .await
    .expect_err("cross-mesh escape must fail");
    assert_eq!(jump_code, "mesh_scope_forbidden");

    let gc_hosts = exec_tool_ok(
        &dev_rt,
        Some(&grandchild.agent_id),
        "orbit_control",
        json!({"action": "list_hosts"}),
    )
    .await;
    assert!(gc_hosts.text.contains(&sa_id));
    assert!(!gc_hosts.text.contains(&ma_id));
    assert!(!gc_hosts.text.contains(&mb_id));

    let mac_a_dispatch = orbit_daemon::tools::execute_tool(
        &dev_rt,
        Some(&grandchild.agent_id),
        "create_agent",
        json!({
            "host_id": ma_id,
            "cwd": repo_dir.to_string_lossy().to_string(),
            "provider": "claude_code",
            "initial_prompt": "[MOCK:QUICK]"
        }),
    )
    .await;
    assert!(
        mac_a_dispatch.is_error,
        "grandchild narrowed to [Spark-A] must NOT dispatch onto Mac-A"
    );

    // 5. UpdateAgent attempting to overwrite/strip orbit.mesh_id or orbit.mesh_hosts preserves original scope
    let mut poisoned_labels = grandchild.labels.clone();
    poisoned_labels.insert(LABEL_MESH_ID.to_string(), "mesh_bob".to_string());
    poisoned_labels.insert(LABEL_MESH_HOSTS.to_string(), mb_id.clone());
    poisoned_labels.insert("custom_note".to_string(), "kept".to_string());
    let upd_req = Uuid::new_v4();
    let upd_reply = client
        .request(
            WireMessage::UpdateAgent(Box::new(orbit_protocol::UpdateAgentRequest {
                request_id: upd_req,
                agent_id: grandchild.agent_id.clone(),
                title: Some("Updated Safely".to_string()),
                model: None,
                effort: None,
                mode: None,
                labels: Some(poisoned_labels),
                handle: None,
                task_summary: None,
                fast_mode: None,
            })),
            Duration::from_secs(5),
            |w| {
                matches!(
                    w,
                    WireMessage::AgentUpdated { agent }
                        if agent.agent_id == grandchild.agent_id && agent.title == "Updated Safely"
                )
            },
        )
        .await
        .expect("UpdateAgent response");
    match upd_reply {
        WireMessage::AgentUpdated { agent } => {
            assert_eq!(agent.title, "Updated Safely");
            assert_eq!(
                agent.labels.get("custom_note").map(String::as_str),
                Some("kept")
            );
            assert_eq!(
                agent.mesh_scope(),
                MeshScope::new("mesh_alice", vec![sa_id]),
                "orbit.mesh_id & orbit.mesh_hosts MUST remain immutable after UpdateAgent"
            );
        }
        other => panic!("expected AgentUpdated, got {other:?}"),
    }

    drop(client);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scoped_mesh_lww_tombstones_opt_out_and_reenable() {
    ensure_mock_claude_installed();

    let d_dev = new_temp_dir("s3_dev");
    let d_ma = new_temp_dir("s3_ma");
    let d_sa = new_temp_dir("s3_sa");
    let d_mb = new_temp_dir("s3_mb");

    let (dev_addr, dev_rt) = spawn_embedded_daemon(d_dev.to_path_buf(), None)
        .await
        .expect("spawn dev");
    let (ma_addr, ma_rt) = spawn_embedded_daemon(d_ma.to_path_buf(), None)
        .await
        .expect("spawn ma");
    let (sa_addr, sa_rt) = spawn_embedded_daemon(d_sa.to_path_buf(), None)
        .await
        .expect("spawn sa");
    let (mb_addr, mb_rt) = spawn_embedded_daemon(d_mb.to_path_buf(), None)
        .await
        .expect("spawn mb");

    let ma_id = ma_rt.host_info.host_id.clone();
    let sa_id = sa_rt.host_info.host_id.clone();
    let mb_id = mb_rt.host_info.host_id.clone();

    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_lww",
            vec![
                member_spec_direct(&ma_rt, ma_addr, "Mac-A", 1_000),
                member_spec_direct(&sa_rt, sa_addr, "Spark-A", 1_000),
            ],
            HashMap::new(),
        )
        .await
        .expect("initial lww sync");
    assert_eq!(
        dev_rt
            .connected_hosts
            .list_summaries_for_mesh("mesh_lww")
            .await
            .len(),
        2
    );

    // Delete Spark-A with tombstone at t=2000
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_lww",
            vec![member_spec_direct(&ma_rt, ma_addr, "Mac-A", 2_000)],
            HashMap::from([(sa_id.clone(), 2_000)]),
        )
        .await
        .expect("tombstone sync");
    let after_tomb = dev_rt
        .connected_hosts
        .list_summaries_for_mesh("mesh_lww")
        .await;
    assert_eq!(after_tomb.len(), 1);
    assert_eq!(after_tomb[0].host_id.as_deref(), Some(ma_id.as_str()));

    // Stale offline device pushes Spark-A at t=1500 (< 2000) -> MUST NOT resurrect Spark-A
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_lww",
            vec![
                member_spec_direct(&ma_rt, ma_addr, "Mac-A", 1_500),
                member_spec_direct(&sa_rt, sa_addr, "Spark-A", 1_500),
            ],
            HashMap::new(),
        )
        .await
        .expect("stale sync");
    assert_eq!(
        dev_rt
            .connected_hosts
            .list_summaries_for_mesh("mesh_lww")
            .await
            .len(),
        1,
        "stale SyncMeshMembers must NOT override tombstone"
    );

    // Newer re-enable at t=2500 (> 2000) -> DOES restore Spark-A
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_lww",
            vec![
                member_spec_direct(&ma_rt, ma_addr, "Mac-A", 2_500),
                member_spec_direct(&sa_rt, sa_addr, "Spark-A", 2_500),
            ],
            HashMap::new(),
        )
        .await
        .expect("reenable sync");
    assert_eq!(
        dev_rt
            .connected_hosts
            .list_summaries_for_mesh("mesh_lww")
            .await
            .len(),
        2
    );

    // 2. OrbitAppCore mesh_participate opt-out & re-enable isolates User A without touching User B!
    let core = open_core(d_dev.join("core_alice.db")).await;
    let dev_card = core
        .pair_host(&direct_pairing_uri(&dev_rt, dev_addr, None))
        .expect("pair dev");
    core.pair_host(&direct_pairing_uri(&ma_rt, ma_addr, None))
        .expect("pair ma");
    core.pair_host(&direct_pairing_uri(&sa_rt, sa_addr, None))
        .expect("pair sa");
    core.connect_host_async(dev_card.host_id.clone());
    core.connect_host_async(ma_id.clone());
    core.connect_host_async(sa_id.clone());

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            [dev_card.host_id.as_str(), ma_id.as_str(), sa_id.as_str()]
                .into_iter()
                .all(|hid| {
                    core.host_detail(hid).is_some_and(|d| {
                        d.host.connection_state == HostConnectionState::OnlineDirect
                    })
                })
        },
        "OrbitAppCore must connect to shared Devbox and Alice's mesh peers (Mac-A, Spark-A)",
    )
    .await;

    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_bob_independent",
            vec![member_spec_direct(&mb_rt, mb_addr, "Bob-Mac", 1_000)],
            HashMap::new(),
        )
        .await
        .expect("seed bob mesh");

    let alice_mesh_id = core.active_mesh_id();
    core.sync_fleet_connected_hosts(&dev_card.host_id);
    assert_wait(
        Duration::from_secs(8),
        || async {
            let list = dev_rt
                .connected_hosts
                .list_summaries_for_mesh(&alice_mesh_id)
                .await;
            list.iter()
                .any(|h| h.host_id.as_deref() == Some(ma_id.as_str()))
                && list
                    .iter()
                    .any(|h| h.host_id.as_deref() == Some(sa_id.as_str()))
        },
        "Devbox must receive Alice's auto-synced mesh members",
    )
    .await;

    let updated_off = core
        .set_host_mesh_participate(&ma_id, false)
        .expect("opt out Mac-A");
    assert!(!updated_off.mesh_participate);
    core.sync_fleet_connected_hosts(&dev_card.host_id);
    assert_wait(
        Duration::from_secs(8),
        || async {
            let list = dev_rt
                .connected_hosts
                .list_summaries_for_mesh(&alice_mesh_id)
                .await;
            !list
                .iter()
                .any(|h| h.host_id.as_deref() == Some(ma_id.as_str()))
                && list
                    .iter()
                    .any(|h| h.host_id.as_deref() == Some(sa_id.as_str()))
        },
        "Mac-A must be removed from Alice's mesh when opted out",
    )
    .await;

    let bob_still_intact = dev_rt
        .connected_hosts
        .list_summaries_for_mesh("mesh_bob_independent")
        .await;
    assert_eq!(bob_still_intact.len(), 1);
    assert_eq!(bob_still_intact[0].host_id.as_deref(), Some(mb_id.as_str()));

    let updated_on = core
        .set_host_mesh_participate(&ma_id, true)
        .expect("re-enable Mac-A");
    assert!(updated_on.mesh_participate);
    core.sync_fleet_connected_hosts(&dev_card.host_id);
    assert_wait(
        Duration::from_secs(8),
        || async {
            dev_rt
                .connected_hosts
                .list_summaries_for_mesh(&alice_mesh_id)
                .await
                .iter()
                .any(|h| h.host_id.as_deref() == Some(ma_id.as_str()))
        },
        "Mac-A must rejoin Alice's mesh when re-enabled",
    )
    .await;

    // 3. Cloud Sync canonical `fleet_id` protection
    let remote_vault = CloudVaultPayload {
        schema_version: 2,
        revision: 4,
        updated_at_ms: 1_000,
        hosts: HashMap::from([(
            ma_id.clone(),
            SyncedHostEntry {
                host_id: ma_id.clone(),
                hostname: "Mac-A".into(),
                daemon_pubkey_b64: ma_rt.keypair.public_key_b64.clone(),
                direct_endpoints: vec![format!("ws://{ma_addr}/ws")],
                relay_url: None,
                pairing_secret: ma_rt.active_pairing_secret().expect("ma sec"),
                pairing_secret_updated_at_ms: 1_000,
                custom_name: None,
                ssh_alias: None,
                route_mode: None,
                remote_daemon_port: None,
                custom_direct_endpoint: None,
                os_arch: None,
                bridge_host_ids: Vec::new(),
                mesh_participate: false,
                updated_at_ms: 2_000,
                deleted_at_ms: None,
            },
        )]),
        projects: HashMap::new(),
        project_order: Vec::new(),
        project_order_updated_at_ms: 0,
        preferences: HashMap::new(),
        fleet_network: Some(SyncedFleetNetwork {
            fleet_id: Some("mesh_canonical_account".into()),
            primary_relay_url: Some("wss://relay.example.com".into()),
            relay_urls: vec!["wss://relay.example.com".into()],
            primary_relay_host_id: None,
            updated_at_ms: 1_000,
            primary_relay_cleared_at_ms: 0,
        }),
        require_manual_passphrase: false,
        require_manual_passphrase_updated_at_ms: 0,
    };
    let local_rec = LocalHostSyncRecord {
        profile: StoredHostProfile {
            host_id: ma_id.clone(),
            display_name: "Mac-A".into(),
            daemon_pubkey_b64: ma_rt.keypair.public_key_b64.clone(),
            direct_endpoints: vec![format!("ws://{ma_addr}/ws")],
            relay_url: None,
            pairing_secret: ma_rt.active_pairing_secret().expect("ma sec"),
            mesh_participate: true,
            meta: StoredHostMeta::default(),
        },
        os_arch: None,
        updated_at_ms: 1_500,
    };
    let local_net = SyncedFleetNetwork {
        fleet_id: Some("mesh_new_device_local".into()),
        primary_relay_url: None,
        relay_urls: Vec::new(),
        primary_relay_host_id: None,
        updated_at_ms: 9_999,
        primary_relay_cleared_at_ms: 0,
    };
    let merged = merge_cloud_vault_with_network(
        Some(&remote_vault),
        &[local_rec],
        &[],
        &[],
        &HashMap::new(),
        &CloudSyncLocalMeta::default(),
        Some(&local_net),
        10_000,
    );
    assert_eq!(
        merged
            .merged
            .fleet_network
            .as_ref()
            .and_then(|n| n.fleet_id.as_deref()),
        Some("mesh_canonical_account"),
        "remote canonical fleet_id MUST win over newer local bootstrap fleet_id"
    );
    assert!(
        merged
            .hosts_to_upsert
            .iter()
            .any(|h| h.host_id == ma_id && !h.mesh_participate),
        "remote newer mesh_participate=false must win in VaultMergeOutcome"
    );

    drop_core(core).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn scoped_mesh_phase2_token_e2ee_least_privilege_and_instant_revocation() {
    ensure_mock_claude_installed();

    let d_dev = new_temp_dir("s4_dev");
    let repo_dir = new_temp_dir("s4_repo");
    init_scoped_git_repo(&repo_dir, "S4_TOKEN_WALL");

    let pre_dev = DaemonRuntime::bootstrap(&d_dev).await.expect("boot dev");
    let (relay_url, relay_handle) =
        start_allowlisted_relay(std::slice::from_ref(&pre_dev.keypair.public_key_b64)).await;
    drop(pre_dev);

    let (dev_addr, dev_rt) = spawn_embedded_daemon(d_dev.to_path_buf(), Some(relay_url.clone()))
        .await
        .expect("spawn dev");
    tokio::time::sleep(Duration::from_millis(160)).await;

    let master_secret = dev_rt.active_pairing_secret().expect("master secret");
    let master_alice =
        connect_direct_scoped(&dev_rt, dev_addr, &master_secret, Some("mesh_alice")).await;
    let master_bob =
        connect_direct_scoped(&dev_rt, dev_addr, &master_secret, Some("mesh_bob")).await;

    let alice_ag = create_scoped_agent_via_wire(
        &master_alice,
        &repo_dir,
        "Alice Seed",
        None,
        MeshScope::new("mesh_alice", Vec::<String>::new()),
    )
    .await
    .expect("create alice seed");
    let bob_ag = create_scoped_agent_via_wire(
        &master_bob,
        &repo_dir,
        "Bob Seed",
        None,
        MeshScope::new("mesh_bob", Vec::<String>::new()),
    )
    .await
    .expect("create bob seed");

    let (tok_a_summary, tok_a_secret) = issue_mesh_token_rpc(
        &master_alice,
        "mesh_alice",
        "host_alice_peer",
        Some("Alice Token".into()),
        Some(3600),
    )
    .await;
    let (tok_b_summary, tok_b_secret) = issue_mesh_token_rpc(
        &master_bob,
        "mesh_bob",
        "host_bob_peer",
        Some("Bob Token".into()),
        Some(3600),
    )
    .await;

    let tok_a_direct =
        connect_direct_scoped(&dev_rt, dev_addr, &tok_a_secret, Some("mesh_alice")).await;
    let tok_a_relay =
        connect_relay_scoped(&dev_rt, &relay_url, &tok_a_secret, Some("mesh_alice")).await;
    let tok_b_direct =
        connect_direct_scoped(&dev_rt, dev_addr, &tok_b_secret, Some("mesh_bob")).await;

    let mut sub_a_direct = tok_a_direct.subscribe();
    let mut sub_a_relay = tok_a_relay.subscribe();
    let mut sub_b_direct = tok_b_direct.subscribe();

    // 1. Least-Privilege: MeshToken sessions MUST be blocked from host-wide & admin RPCs
    let offer_self = direct_pairing_uri(&dev_rt, dev_addr, None);
    for sess in [&tok_a_direct, &tok_a_relay] {
        for forbidden_msg in [
            WireMessage::IssueMeshToken {
                request_id: Uuid::new_v4(),
                mesh_id: "mesh_alice".into(),
                peer_host_id: "x".into(),
                label: None,
                allowed_host_ids: Vec::new(),
                ttl_secs: None,
            },
            WireMessage::AddConnectedHost {
                request_id: Uuid::new_v4(),
                label: Some("x".into()),
                pairing_uri: offer_self.clone(),
                ssh_alias: None,
                remote_daemon_port: None,
                mesh_id: Some("mesh_alice".into()),
                token_id: None,
            },
            WireMessage::SyncMeshMembers {
                request_id: Uuid::new_v4(),
                mesh_id: "mesh_alice".into(),
                members: Vec::new(),
                removed_hosts: HashMap::new(),
            },
            WireMessage::UpdateOrchestrationConfig {
                request_id: Uuid::new_v4(),
                config: OrchestrationConfig::default(),
            },
            WireMessage::CreateTerminal {
                request_id: Uuid::new_v4(),
                cwd: repo_dir.to_string_lossy().to_string(),
                title: None,
                cols: 80,
                rows: 24,
                slot: None,
            },
            WireMessage::ListMeshTokens {
                request_id: Uuid::new_v4(),
                mesh_id: Some("mesh_alice".into()),
            },
            WireMessage::ConfigureHostRelay {
                request_id: Uuid::new_v4(),
                relay_url: None,
            },
        ] {
            expect_rpc_err(sess, forbidden_msg, "mesh_token_forbidden").await;
        }
    }

    // 2. Cross-Mesh Wall: tok_a ListAgents sees ONLY Alice; cannot create in mesh_bob
    let agents = list_agents_rpc(&tok_a_relay, true, true).await;
    assert!(agents.iter().any(|a| a.agent_id == alice_ag.agent_id));
    assert!(
        !agents.iter().any(|a| a.agent_id == bob_ag.agent_id),
        "tok_a MUST NOT see bob_ag"
    );

    let (cross_create_code, _) = create_scoped_agent_via_wire(
        &tok_a_direct,
        &repo_dir,
        "Cross Escape",
        None,
        MeshScope::new("mesh_bob", Vec::<String>::new()),
    )
    .await
    .expect_err("tok_a creating in mesh_bob must fail");
    assert_eq!(cross_create_code, "mesh_scope_forbidden");

    // Cross-mesh RevokeMeshToken by token_id from master_alice (omitting mesh_id) MUST NOT revoke tok_b!
    revoke_mesh_token_rpc(&master_alice, Some(tok_b_summary.token_id.clone()), None).await;
    assert!(
        dev_rt
            .store
            .list_active_mesh_tokens(chrono::Utc::now())
            .expect("list tokens")
            .iter()
            .any(|t| t.token_id == tok_b_summary.token_id && t.revoked_at.is_none()),
        "master_alice omitting mesh_id MUST NOT revoke Bob's token!"
    );

    // 3. Zero cross-mesh broadcasts
    while sub_a_direct.try_recv().is_ok() {}
    while sub_a_relay.try_recv().is_ok() {}

    let bob_live_ag = create_scoped_agent_via_wire(
        &master_bob,
        &repo_dir,
        "Bob Broadcast Check",
        None,
        MeshScope::new("mesh_bob", Vec::<String>::new()),
    )
    .await
    .expect("create bob live agent");
    tokio::time::sleep(Duration::from_millis(300)).await;

    for sub in [&mut sub_a_direct, &mut sub_a_relay] {
        while let Ok(ev) = sub.try_recv() {
            if let ClientInboundEvent::Wire(msg) = ev {
                match &msg {
                    WireMessage::AgentUpdated { agent } => {
                        assert_ne!(
                            agent.agent_id, bob_live_ag.agent_id,
                            "tok_a received cross-mesh AgentUpdated for Bob!"
                        );
                    }
                    WireMessage::TimelineLive { event } => {
                        assert_ne!(
                            event.agent_id, bob_live_ag.agent_id,
                            "tok_a received cross-mesh TimelineLive for Bob!"
                        );
                    }
                    _ => {}
                }
            }
        }
    }

    // 4. Instant Disconnect on RevokeMeshToken
    revoke_mesh_token_rpc(
        &master_alice,
        Some(tok_a_summary.token_id.clone()),
        Some("mesh_alice".into()),
    )
    .await;

    assert!(
        wait_session_disconnected(sub_a_direct, Duration::from_secs(6)).await,
        "revoking tok_a MUST immediately disconnect live Direct WS session"
    );
    assert!(
        wait_session_disconnected(sub_a_relay, Duration::from_secs(6)).await,
        "revoking tok_a MUST immediately disconnect live Noise NK E2EE Relay session"
    );

    // tok_b MUST STILL be alive & able to Ping
    let ping_b = tok_b_direct
        .request(
            WireMessage::Ping { ts_ms: 99_111 },
            Duration::from_secs(3),
            |w| matches!(w, WireMessage::Pong { ts_ms: 99_111 }),
        )
        .await
        .expect("tok_b must remain connected when tok_a is revoked");
    assert!(matches!(ping_b, WireMessage::Pong { ts_ms: 99_111 }));

    // 5. Rotating pairing_secret disconnects master sessions immediately
    let sub_master_bob = master_bob.subscribe();
    let _new_secret = dev_rt
        .rotate_pairing_secret()
        .expect("rotate master secret");
    assert!(
        wait_session_disconnected(sub_master_bob, Duration::from_secs(6)).await,
        "rotate_pairing_secret MUST disconnect active master sessions immediately"
    );

    let _ = &mut sub_b_direct;
    drop((
        tok_a_direct,
        tok_a_relay,
        tok_b_direct,
        master_alice,
        master_bob,
    ));
    relay_handle.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scoped_mesh_fail_closed_unscoped_rpcs_and_schedule_propagation() {
    ensure_mock_claude_installed();

    let d_dev = new_temp_dir("s5_dev");
    let d_ma = new_temp_dir("s5_ma");
    let d_mb = new_temp_dir("s5_mb");
    let repo_dir = new_temp_dir("s5_repo");
    init_scoped_git_repo(&repo_dir, "S5_FAIL_CLOSED");

    let (dev_addr, dev_rt) = spawn_embedded_daemon(d_dev.to_path_buf(), None)
        .await
        .expect("spawn dev");
    let (ma_addr, ma_rt) = spawn_embedded_daemon(d_ma.to_path_buf(), None)
        .await
        .expect("spawn ma");
    let (mb_addr, mb_rt) = spawn_embedded_daemon(d_mb.to_path_buf(), None)
        .await
        .expect("spawn mb");

    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_alice",
            vec![member_spec_direct(&ma_rt, ma_addr, "Mac-A", 1_000)],
            HashMap::new(),
        )
        .await
        .expect("sync alice");
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_bob",
            vec![member_spec_direct(&mb_rt, mb_addr, "Mac-B", 1_000)],
            HashMap::new(),
        )
        .await
        .expect("sync bob");

    let secret = dev_rt.active_pairing_secret().expect("secret");
    let unscoped = connect_direct_scoped(&dev_rt, dev_addr, &secret, None).await;
    expect_rpc_err(
        &unscoped,
        WireMessage::ListConnectedHosts {
            request_id: Uuid::new_v4(),
            mesh_id: None,
        },
        "mesh_id_required",
    )
    .await;
    expect_rpc_err(
        &unscoped,
        WireMessage::AddConnectedHost {
            request_id: Uuid::new_v4(),
            label: Some("FailClosed".into()),
            pairing_uri: direct_pairing_uri(&ma_rt, ma_addr, None),
            ssh_alias: None,
            remote_daemon_port: None,
            mesh_id: None,
            token_id: None,
        },
        "mesh_id_required",
    )
    .await;

    let alice_master = connect_direct_scoped(&dev_rt, dev_addr, &secret, Some("mesh_alice")).await;
    let bob_master = connect_direct_scoped(&dev_rt, dev_addr, &secret, Some("mesh_bob")).await;
    let bob_agent = create_scoped_agent_via_wire(
        &bob_master,
        &repo_dir,
        "Bob Scheduled Target",
        None,
        MeshScope::new("mesh_bob", Vec::<String>::new()),
    )
    .await
    .expect("bob agent");

    let cross_sched_msg = expect_rpc_err(
        &alice_master,
        WireMessage::CreateSchedule(Box::new(orbit_protocol::CreateScheduleRequest {
            request_id: Uuid::new_v4(),
            name: "Cross-Mesh ExistingAgent".into(),
            cron_expr: "0 * * * *".into(),
            timezone: None,
            prompt: "[MOCK:QUICK]".into(),
            target: ScheduleTarget::ExistingAgent {
                agent_id: bob_agent.agent_id.clone(),
            },
            max_runs: Some(1),
            expires_at: None,
            created_by_agent: None,
            mesh_scope: MeshScope::new("mesh_alice", Vec::<String>::new()),
        })),
        "create_schedule_failed",
    )
    .await;
    assert!(cross_sched_msg.contains("mesh_scope violation"));

    let sched_req = Uuid::new_v4();
    let sched = match alice_master
        .request(
            WireMessage::CreateSchedule(Box::new(orbit_protocol::CreateScheduleRequest {
                request_id: sched_req,
                name: "Scoped NewAgent Job".into(),
                cron_expr: "0 * * * *".into(),
                timezone: None,
                prompt: "[MOCK:QUICK]".into(),
                target: ScheduleTarget::NewAgent(ScheduleNewAgentConfig {
                    cwd: repo_dir.to_string_lossy().to_string(),
                    workspace_id: None,
                    provider: ProviderKind::ClaudeCode,
                    acp_agent_id: None,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::AcceptEdits,
                    mode_exact: true,
                    profile_id: None,
                    worktree: false,
                    base_ref: None,
                    archive_on_finish: false,
                    background: false,
                }),
                max_runs: Some(1),
                expires_at: None,
                created_by_agent: None,
                mesh_scope: MeshScope::new("mesh_alice", vec![ma_rt.host_info.host_id.clone()]),
            })),
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::ScheduleCreated { request_id, .. } if *request_id == sched_req),
        )
        .await
        .expect("CreateSchedule")
    {
        WireMessage::ScheduleCreated { schedule, .. } => schedule,
        other => panic!("expected ScheduleCreated, got {other:?}"),
    };
    assert_eq!(
        sched.mesh_scope,
        MeshScope::new("mesh_alice", vec![ma_rt.host_info.host_id.clone()])
    );

    let run = dev_rt
        .scheduler
        .run_once(&sched.schedule_id)
        .await
        .expect("run schedule once");
    let spawned_id = run.agent_id.expect("schedule spawned an agent");
    let spawned = dev_rt
        .store
        .get_agent(&spawned_id)
        .expect("get spawned agent")
        .expect("spawned agent exists");
    assert_eq!(
        spawned.mesh_scope(),
        MeshScope::new("mesh_alice", vec![ma_rt.host_info.host_id.clone()]),
        "scheduled NewAgent MUST inherit schedule.mesh_scope"
    );

    drop((unscoped, alice_master, bob_master));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn stress_three_user_shared_devbox_mesh_chaos() {
    ensure_mock_claude_installed();

    let d_dev = new_temp_dir("s6_dev");
    let d_a1 = new_temp_dir("s6_a1");
    let d_a2 = new_temp_dir("s6_a2");
    let d_b1 = new_temp_dir("s6_b1");
    let d_b2 = new_temp_dir("s6_b2");
    let d_c1 = new_temp_dir("s6_c1");
    let repo_dir = new_temp_dir("s6_repo");
    init_scoped_git_repo(&repo_dir, "CHAOS_REPO");

    let pre_dev = DaemonRuntime::bootstrap(&d_dev).await.expect("boot dev");
    let (relay_url, relay_handle) =
        start_allowlisted_relay(std::slice::from_ref(&pre_dev.keypair.public_key_b64)).await;
    drop(pre_dev);

    let (dev_addr, dev_rt) = spawn_embedded_daemon(d_dev.to_path_buf(), Some(relay_url.clone()))
        .await
        .expect("spawn dev");
    let (a1_addr, a1_rt) = spawn_embedded_daemon(d_a1.to_path_buf(), None)
        .await
        .expect("spawn a1");
    let (a2_addr, a2_rt) = spawn_embedded_daemon(d_a2.to_path_buf(), None)
        .await
        .expect("spawn a2");
    let (b1_addr, b1_rt) = spawn_embedded_daemon(d_b1.to_path_buf(), None)
        .await
        .expect("spawn b1");
    let (b2_addr, b2_rt) = spawn_embedded_daemon(d_b2.to_path_buf(), None)
        .await
        .expect("spawn b2");
    let (c1_addr, c1_rt) = spawn_embedded_daemon(d_c1.to_path_buf(), None)
        .await
        .expect("spawn c1");

    let dev_secret = dev_rt.active_pairing_secret().expect("dev secret");
    let master = connect_direct_scoped(&dev_rt, dev_addr, &dev_secret, None).await;

    let alice_ag = create_scoped_agent_via_wire(
        &master,
        &repo_dir,
        "Chaos Alice",
        None,
        MeshScope::new("mesh_alice", Vec::<String>::new()),
    )
    .await
    .expect("alice chaos agent");
    let bob_ag = create_scoped_agent_via_wire(
        &master,
        &repo_dir,
        "Chaos Bob",
        None,
        MeshScope::new("mesh_bob", Vec::<String>::new()),
    )
    .await
    .expect("bob chaos agent");
    let carol_ag = create_scoped_agent_via_wire(
        &master,
        &repo_dir,
        "Chaos Carol",
        None,
        MeshScope::new("mesh_carol", Vec::<String>::new()),
    )
    .await
    .expect("carol chaos agent");

    let a_ids: HashSet<String> = [
        a1_rt.host_info.host_id.clone(),
        a2_rt.host_info.host_id.clone(),
    ]
    .into_iter()
    .collect();
    let b_ids: HashSet<String> = [
        b1_rt.host_info.host_id.clone(),
        b2_rt.host_info.host_id.clone(),
    ]
    .into_iter()
    .collect();
    let c_ids: HashSet<String> = [c1_rt.host_info.host_id.clone()].into_iter().collect();

    let mut handles = Vec::new();
    for (mesh_id, peer1, addr1, peer2_opt) in [
        (
            "mesh_alice",
            Arc::clone(&a1_rt),
            a1_addr,
            Some((Arc::clone(&a2_rt), a2_addr)),
        ),
        (
            "mesh_bob",
            Arc::clone(&b1_rt),
            b1_addr,
            Some((Arc::clone(&b2_rt), b2_addr)),
        ),
        ("mesh_carol", Arc::clone(&c1_rt), c1_addr, None),
    ] {
        let rt = Arc::clone(&dev_rt);
        let mesh = mesh_id.to_string();
        handles.push(tokio::spawn(async move {
            for step in 0..24_i64 {
                let ts = 10_000 + step * 10;
                let mut members = vec![member_spec_direct(&peer1, addr1, "MacBook Pro", ts)];
                let mut tomb = HashMap::new();
                if let Some((ref peer2, addr2)) = peer2_opt {
                    if step % 3 == 1 {
                        tomb.insert(peer2.host_info.host_id.clone(), ts);
                    } else {
                        members.push(member_spec_direct(peer2, addr2, "Secondary", ts));
                    }
                }
                rt.connected_hosts
                    .sync_mesh_members(&mesh, members, tomb)
                    .await
                    .expect("chaos sync_mesh_members");
                tokio::time::sleep(Duration::from_millis(8)).await;
            }
        }));
    }

    for (agent_id, forbidden) in [
        (
            alice_ag.agent_id.clone(),
            b_ids.union(&c_ids).cloned().collect::<Vec<_>>(),
        ),
        (
            bob_ag.agent_id.clone(),
            a_ids.union(&c_ids).cloned().collect::<Vec<_>>(),
        ),
        (
            carol_ag.agent_id.clone(),
            a_ids.union(&b_ids).cloned().collect::<Vec<_>>(),
        ),
    ] {
        let rt = Arc::clone(&dev_rt);
        handles.push(tokio::spawn(async move {
            let scope = rt
                .store
                .get_agent(&agent_id)
                .expect("get agent")
                .and_then(|a| a.mesh_scope());
            for _ in 0..35 {
                let res = exec_tool_ok(
                    &rt,
                    Some(&agent_id),
                    "orbit_control",
                    json!({"action": "list_hosts"}),
                )
                .await;
                for f in &forbidden {
                    assert!(
                        !res.text.contains(f),
                        "CHAOS CROSS-MESH LEAK in list_hosts ({f}): {}",
                        res.text
                    );
                }
                let discovered = rt
                    .personal_router
                    .discover_fleet_router_hosts_for_scope(scope.as_ref())
                    .await;
                for h in &discovered {
                    assert!(
                        !forbidden.contains(&h.host_id),
                        "CHAOS CROSS-MESH LEAK in discover_fleet_router_hosts: {}",
                        h.host_id
                    );
                }
                tokio::time::sleep(Duration::from_millis(6)).await;
            }
        }));
    }

    {
        let rt = Arc::clone(&dev_rt);
        let relay = relay_url.clone();
        let sec = dev_secret.clone();
        let repo_c = repo_dir.to_path_buf();
        handles.push(tokio::spawn(async move {
            let master_c = connect_direct_scoped(&rt, dev_addr, &sec, Some("mesh_alice")).await;
            for i in 0..5 {
                let (tok_info, tok_sec) = issue_mesh_token_rpc(
                    &master_c,
                    "mesh_alice",
                    &format!("chaos_peer_{i}"),
                    Some(format!("ChaosTok-{i}")),
                    Some(600),
                )
                .await;
                let s_dir =
                    connect_direct_scoped(&rt, dev_addr, &tok_sec, Some("mesh_alice")).await;
                let s_rel = if i % 2 == 0 {
                    Some(connect_relay_scoped(&rt, &relay, &tok_sec, Some("mesh_alice")).await)
                } else {
                    None
                };
                let err = create_scoped_agent_via_wire(
                    &s_dir,
                    &repo_c,
                    "Illegal Bob Agent",
                    None,
                    MeshScope::new("mesh_bob", Vec::<String>::new()),
                )
                .await
                .expect_err("chaos token cannot enter mesh_bob");
                assert_eq!(err.0, "mesh_scope_forbidden");
                revoke_mesh_token_rpc(
                    &master_c,
                    Some(tok_info.token_id),
                    Some("mesh_alice".into()),
                )
                .await;
                drop((s_dir, s_rel));
            }
            drop(master_c);
        }));
    }

    for h in handles {
        h.await.expect("chaos worker must not panic");
    }

    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_alice",
            vec![
                member_spec_direct(&a1_rt, a1_addr, "MacBook Pro", 50_000),
                member_spec_direct(&a2_rt, a2_addr, "Spark-A", 50_000),
            ],
            HashMap::new(),
        )
        .await
        .expect("final alice sync");
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_bob",
            vec![member_spec_direct(&b1_rt, b1_addr, "MacBook Pro", 50_000)],
            HashMap::from([(b2_rt.host_info.host_id.clone(), 50_000)]),
        )
        .await
        .expect("final bob sync");
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_carol",
            vec![member_spec_direct(&c1_rt, c1_addr, "MacBook Pro", 50_000)],
            HashMap::new(),
        )
        .await
        .expect("final carol sync");

    let collect_mesh = |mesh: &'static str| {
        let rt = Arc::clone(&dev_rt);
        async move {
            rt.connected_hosts
                .list_summaries_for_mesh(mesh)
                .await
                .into_iter()
                .filter_map(|s| s.host_id)
                .collect::<HashSet<_>>()
        }
    };
    assert_eq!(collect_mesh("mesh_alice").await, a_ids);
    assert_eq!(
        collect_mesh("mesh_bob").await,
        HashSet::from([b1_rt.host_info.host_id.clone()])
    );
    assert_eq!(collect_mesh("mesh_carol").await, c_ids);

    drop(master);
    relay_handle.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scoped_mesh_legacy_default_compat_mcp_mesh_id_and_thread_adoption() {
    ensure_mock_claude_installed();

    let d_dev = new_temp_dir("s7_dev");
    let d_leg = new_temp_dir("s7_leg");
    let d_alice = new_temp_dir("s7_alice");
    let d_bob = new_temp_dir("s7_bob");
    let repo_root = new_temp_dir("s7_repos");
    let repo_dev = repo_root.join("s7-dev");
    let repo_leg = repo_root.join("legacy-default-proj");
    let repo_alice = repo_root.join("alice-fleet-proj");
    let repo_bob = repo_root.join("bob-fleet-proj");
    init_scoped_git_repo(&repo_dev, "S7_DEV");
    init_scoped_git_repo(&repo_leg, "S7_LEGACY_DEFAULT");
    init_scoped_git_repo(&repo_alice, "S7_ALICE");
    init_scoped_git_repo(&repo_bob, "S7_BOB");

    let (dev_addr, dev_rt) = spawn_embedded_daemon(d_dev.to_path_buf(), None)
        .await
        .expect("spawn dev");
    let (leg_addr, leg_rt) = spawn_embedded_daemon(d_leg.to_path_buf(), None)
        .await
        .expect("spawn leg");
    let (alice_addr, alice_rt) = spawn_embedded_daemon(d_alice.to_path_buf(), None)
        .await
        .expect("spawn alice");
    let (bob_addr, bob_rt) = spawn_embedded_daemon(d_bob.to_path_buf(), None)
        .await
        .expect("spawn bob");

    let leg_id = leg_rt.host_info.host_id.clone();
    let alice_id = alice_rt.host_info.host_id.clone();
    let bob_id = bob_rt.host_info.host_id.clone();

    register_host_project(&leg_rt, leg_addr, "legacy-default-proj", &repo_leg).await;
    register_host_project(&alice_rt, alice_addr, "alice-fleet-proj", &repo_alice).await;
    register_host_project(&bob_rt, bob_addr, "bob-fleet-proj", &repo_bob).await;

    let leg_secret = leg_rt.active_pairing_secret().expect("leg secret");
    let leg_client = connect_direct_scoped(&leg_rt, leg_addr, &leg_secret, None).await;
    let leg_remote_ag =
        create_scoped_agent_via_wire(&leg_client, &repo_leg, "Legacy Remote Agent", None, None)
            .await
            .expect("create leg remote agent");
    drop(leg_client);

    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "default",
            vec![member_spec_direct(&leg_rt, leg_addr, "Legacy-Mac", 1_000)],
            HashMap::new(),
        )
        .await
        .expect("sync default");
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "fleet_alice",
            vec![member_spec_direct(
                &alice_rt,
                alice_addr,
                "Alice-Mac",
                1_000,
            )],
            HashMap::new(),
        )
        .await
        .expect("sync fleet_alice");
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "fleet_bob",
            vec![member_spec_direct(&bob_rt, bob_addr, "Bob-Mac", 1_000)],
            HashMap::new(),
        )
        .await
        .expect("sync fleet_bob");

    assert!(
        wait_until(Duration::from_secs(12), || async {
            let d = dev_rt
                .connected_hosts
                .list_summaries_for_mesh("default")
                .await;
            let a = dev_rt
                .connected_hosts
                .list_summaries_for_mesh("fleet_alice")
                .await;
            let b = dev_rt
                .connected_hosts
                .list_summaries_for_mesh("fleet_bob")
                .await;
            d.len() == 1
                && a.len() == 1
                && b.len() == 1
                && d.iter().all(|h| h.status == ConnectedHostStatus::Online)
                && a.iter().all(|h| h.status == ConnectedHostStatus::Online)
                && b.iter().all(|h| h.status == ConnectedHostStatus::Online)
        })
        .await,
        "default + fleet_alice + fleet_bob must come online"
    );

    let dev_secret = dev_rt.active_pairing_secret().expect("dev secret");
    let unscoped_client = connect_direct_scoped(&dev_rt, dev_addr, &dev_secret, None).await;

    // 1. Coexistence: unscoped legacy agent operates seamlessly against `"default"` with zero leakage
    let legacy_ag =
        create_scoped_agent_via_wire(&unscoped_client, &repo_dev, "Legacy Unscoped", None, None)
            .await
            .expect("create legacy agent");
    assert!(legacy_ag.mesh_scope().is_none());

    let leg_hosts = exec_tool_ok(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_control",
        json!({"action": "list_hosts"}),
    )
    .await;
    let leg_hosts_json: serde_json::Value =
        serde_json::from_str(&leg_hosts.text).expect("parse list_hosts json");
    assert_eq!(leg_hosts_json["mesh_id"], "default");
    assert!(leg_hosts.text.contains(&leg_id));
    assert!(!leg_hosts.text.contains(&alice_id));
    assert!(!leg_hosts.text.contains(&bob_id));

    let leg_proj_all = exec_tool_ok(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_control",
        json!({"action": "list_projects", "host_id": "all"}),
    )
    .await;
    assert!(leg_proj_all.text.contains("legacy-default-proj"));
    assert!(!leg_proj_all.text.contains("alice-fleet-proj"));
    assert!(!leg_proj_all.text.contains("bob-fleet-proj"));

    let leg_proj_explicit = exec_tool_ok(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_control",
        json!({"action": "list_projects", "host_id": leg_id}),
    )
    .await;
    assert!(leg_proj_explicit.text.contains("legacy-default-proj"));

    let leg_agents = exec_tool_ok(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_agent",
        json!({"action": "list", "host_id": leg_id}),
    )
    .await;
    assert!(leg_agents.text.contains(&leg_remote_ag.agent_id));

    let leg_workspaces = exec_tool_ok(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_workspace",
        json!({"action": "list", "host_id": leg_id}),
    )
    .await;
    assert!(leg_workspaces.text.contains("legacy-default-proj"));

    // 2. Unscoped caller with explicit MCP `mesh_id: "fleet_alice"` routes & propagates scope
    let explicit_hosts = exec_tool_ok(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_control",
        json!({"action": "list_hosts", "mesh_id": "fleet_alice"}),
    )
    .await;
    let explicit_hosts_json: serde_json::Value =
        serde_json::from_str(&explicit_hosts.text).expect("parse explicit list_hosts");
    assert_eq!(explicit_hosts_json["mesh_id"], "fleet_alice");
    assert!(explicit_hosts.text.contains(&alice_id));
    assert!(!explicit_hosts.text.contains(&leg_id));
    assert!(!explicit_hosts.text.contains(&bob_id));

    let spawned_child_res = exec_tool_ok(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "create_agent",
        json!({
            "mesh_id": "fleet_alice",
            "cwd": repo_dev.to_string_lossy().to_string(),
            "provider": "claude_code",
            "initial_prompt": "[MOCK:QUICK]",
            "notify_on_finish": false
        }),
    )
    .await;
    let spawned_child_json: serde_json::Value =
        serde_json::from_str(&spawned_child_res.text).expect("parse create_agent json");
    let spawned_child_id = spawned_child_json["agent_id"]
        .as_str()
        .expect("spawned agent_id");
    let spawned_child = dev_rt
        .store
        .get_agent(spawned_child_id)
        .expect("get spawned child")
        .expect("spawned child exists");
    assert_eq!(
        spawned_child.mesh_scope(),
        MeshScope::new("fleet_alice", Vec::<String>::new()),
        "child created from unscoped caller with explicit mesh_id MUST propagate fleet_alice"
    );

    // 3. Scoped agent cannot escape via explicit MCP `mesh_id`
    let alice_ag = create_scoped_agent_via_wire(
        &unscoped_client,
        &repo_dev,
        "Alice Scoped",
        None,
        MeshScope::new("fleet_alice", Vec::<String>::new()),
    )
    .await
    .expect("create alice agent");
    for forbidden_mesh in ["fleet_bob", "default"] {
        let esc_res = orbit_daemon::tools::execute_tool(
            &dev_rt,
            Some(&alice_ag.agent_id),
            "orbit_control",
            json!({"action": "list_hosts", "mesh_id": forbidden_mesh}),
        )
        .await;
        assert!(esc_res.is_error && esc_res.text.contains("mesh_scope_forbidden"));
    }

    // 4. Removing `"default"` restores fail-closed multi-mesh rejection when `mesh_id` omitted
    for row in dev_rt
        .connected_hosts
        .list_summaries_for_mesh("default")
        .await
    {
        let _ = dev_rt
            .connected_hosts
            .remove_registration_scoped(Some("default"), &row.registration_id)
            .await
            .expect("remove default connected host");
    }

    let ambig_res = orbit_daemon::tools::execute_tool(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_control",
        json!({"action": "list_hosts"}),
    )
    .await;
    assert!(ambig_res.is_error && ambig_res.text.contains("multiple isolated meshes"));

    let recover_res = exec_tool_ok(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_control",
        json!({"action": "list_hosts", "mesh_id": "fleet_alice"}),
    )
    .await;
    assert!(recover_res.text.contains(&alice_id));

    // 5. Legacy unscoped thread adopts session scope on human SendPrompt ONLY if mesh has >=1 enabled peer
    let adopt_ag = create_scoped_agent_via_wire(
        &unscoped_client,
        &repo_dev,
        "Adopt Legacy Thread",
        None,
        None,
    )
    .await
    .expect("create adopt_ag");
    assert!(adopt_ag.mesh_scope().is_none());

    let empty_mesh_client =
        connect_direct_scoped(&dev_rt, dev_addr, &dev_secret, Some("fleet_empty")).await;
    send_prompt_rpc(&empty_mesh_client, &adopt_ag.agent_id, "[MOCK:QUICK]").await;
    let after_empty = dev_rt
        .store
        .get_agent(&adopt_ag.agent_id)
        .expect("get after empty")
        .expect("exists");
    assert!(
        after_empty.mesh_scope().is_none(),
        "mesh with 0 enabled peers must NOT stamp legacy thread"
    );

    let alice_client =
        connect_direct_scoped(&dev_rt, dev_addr, &dev_secret, Some("fleet_alice")).await;
    send_prompt_rpc(&alice_client, &adopt_ag.agent_id, "[MOCK:QUICK]").await;
    let after_alice = dev_rt
        .store
        .get_agent(&adopt_ag.agent_id)
        .expect("get after alice")
        .expect("exists");
    assert_eq!(
        after_alice.mesh_scope(),
        MeshScope::new("fleet_alice", Vec::<String>::new()),
        "human SendPrompt from active fleet_alice session must adopt fleet_alice onto legacy thread"
    );

    drop((unscoped_client, empty_mesh_client, alice_client));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scoped_mesh_expansion_reuses_token_migrates_sessions_and_adopts_active_mesh() {
    ensure_mock_claude_installed();

    let d_dev = new_temp_dir("s7_dev");
    let d_peer_a = new_temp_dir("s7_peer_a");
    let d_peer_b = new_temp_dir("s7_peer_b");

    let (dev_addr, dev_rt) = spawn_embedded_daemon(d_dev.to_path_buf(), None)
        .await
        .expect("spawn dev");
    let (pa_addr, pa_rt) = spawn_embedded_daemon(d_peer_a.to_path_buf(), None)
        .await
        .expect("spawn peer_a");
    let (pb_addr, pb_rt) = spawn_embedded_daemon(d_peer_b.to_path_buf(), None)
        .await
        .expect("spawn peer_b");

    let dev_id = dev_rt.host_info.host_id.clone();
    let pa_id = pa_rt.host_info.host_id.clone();
    let pb_id = pb_rt.host_info.host_id.clone();
    let dev_secret = dev_rt.active_pairing_secret().expect("dev secret");

    let repo_dev = new_temp_dir("s7_repo_dev");
    init_git_repo_with_files(&repo_dev, "main", &[("f.txt", "dev\n")], "init");

    let master_old = connect_direct_scoped(&dev_rt, dev_addr, &dev_secret, Some("fleet_old")).await;

    let issue_scoped = |client: &HostSessionHandle,
                        mesh: &str,
                        peer: &str,
                        label: &str,
                        hosts: Vec<String>| {
        let client = client.clone();
        let mesh = mesh.to_string();
        let peer = peer.to_string();
        let label = label.to_string();
        async move {
            let req_id = Uuid::new_v4();
            let reply = client
                .request(
                    WireMessage::IssueMeshToken {
                        request_id: req_id,
                        mesh_id: mesh,
                        peer_host_id: peer,
                        label: Some(label),
                        allowed_host_ids: hosts,
                        ttl_secs: None,
                    },
                    Duration::from_secs(5),
                    |w| matches!(w, WireMessage::MeshTokenIssued { request_id, .. } if *request_id == req_id),
                )
                .await
                .expect("IssueMeshToken wire rpc");
            match reply {
                WireMessage::MeshTokenIssued { token, secret, .. } => (*token, secret),
                other => panic!("expected MeshTokenIssued, got {other:?}"),
            }
        }
    };

    // 1. IssueMeshToken idempotence + in-place expansion vs shrink revocation
    let (tok_1, sec_1) = issue_scoped(
        &master_old,
        "fleet_old",
        &pa_id,
        "PeerA",
        vec![dev_id.clone(), pa_id.clone()],
    )
    .await;
    let tok_sess_1 = connect_direct_scoped(&dev_rt, dev_addr, &sec_1, Some("fleet_old")).await;
    let sub_1 = tok_sess_1.subscribe();

    // Re-issuing with identical host set (different order) must reuse same token_id & secret
    // without disconnecting the live session.
    let (tok_1_same, sec_1_same) = issue_scoped(
        &master_old,
        "fleet_old",
        &pa_id,
        "PeerA",
        vec![pa_id.clone(), dev_id.clone()],
    )
    .await;
    assert_eq!(tok_1_same.token_id, tok_1.token_id);
    assert_eq!(sec_1_same, sec_1);
    assert!(
        !wait_session_disconnected(sub_1, Duration::from_millis(600)).await,
        "idempotent IssueMeshToken must NOT disconnect active peer session"
    );

    // Expanding the fleet with pb_id must preserve token_id & secret, update allowed_host_ids
    // in place, and notify the narrow live session so it reconnects with the SAME secret.
    let sub_exp = tok_sess_1.subscribe();
    let (tok_exp, sec_exp) = issue_scoped(
        &master_old,
        "fleet_old",
        &pa_id,
        "PeerA",
        vec![dev_id.clone(), pa_id.clone(), pb_id.clone()],
    )
    .await;
    assert_eq!(tok_exp.token_id, tok_1.token_id);
    assert_eq!(sec_exp, sec_1);
    assert!(tok_exp.allowed_host_ids.contains(&pb_id));
    assert!(
        wait_session_disconnected(sub_exp, Duration::from_secs(5)).await,
        "stale narrow live session must disconnect cleanly to reload expanded allowed_host_ids"
    );
    // Reconnecting with the SAME secret must succeed immediately and reflect expanded scope.
    let tok_sess_reconnected =
        connect_direct_scoped(&dev_rt, dev_addr, &sec_1, Some("fleet_old")).await;
    let sub_shrink = tok_sess_reconnected.subscribe();

    // Shrinking the host set (removing pb_id) MUST revoke the old token and mint a new secret.
    let (tok_shrunk, sec_shrunk) = issue_scoped(
        &master_old,
        "fleet_old",
        &pa_id,
        "PeerA",
        vec![dev_id.clone(), pa_id.clone()],
    )
    .await;
    assert_ne!(tok_shrunk.token_id, tok_1.token_id);
    assert_ne!(sec_shrunk, sec_1);
    assert!(
        wait_session_disconnected(sub_shrink, Duration::from_secs(5)).await,
        "shrinking allowed_host_ids must disconnect old peer session immediately"
    );
    assert!(
        !dev_rt
            .store
            .is_mesh_token_active(&tok_1.token_id, &sec_1, chrono::Utc::now())
            .expect("check revoked"),
        "old secret must be revoked after shrinking allowed_host_ids"
    );

    // 2. MeshToken session MUST be denied MigrateMeshScope (`mesh_token_forbidden`)
    let tok_sess_shrunk =
        connect_direct_scoped(&dev_rt, dev_addr, &sec_shrunk, Some("fleet_old")).await;
    expect_rpc_err(
        &tok_sess_shrunk,
        WireMessage::MigrateMeshScope {
            request_id: Uuid::new_v4(),
            from_mesh_id: "fleet_old".into(),
            to_mesh_id: "fleet_new".into(),
        },
        "mesh_token_forbidden",
    )
    .await;

    // 3. Create agents in `fleet_old` and `fleet_other`, wire peer_a & peer_b into `fleet_new`
    let ag_migrate = create_scoped_agent_via_wire(
        &master_old,
        &repo_dev,
        "Migrate Me",
        None,
        MeshScope::new("fleet_old", Vec::<String>::new()),
    )
    .await
    .expect("create ag_migrate");
    let master_other =
        connect_direct_scoped(&dev_rt, dev_addr, &dev_secret, Some("fleet_other")).await;
    let ag_other = create_scoped_agent_via_wire(
        &master_other,
        &repo_dev,
        "Stay In Other",
        None,
        MeshScope::new("fleet_other", Vec::<String>::new()),
    )
    .await
    .expect("create ag_other");

    let master_new = connect_direct_scoped(&dev_rt, dev_addr, &dev_secret, Some("fleet_new")).await;
    let sync_req = Uuid::new_v4();
    let _ = master_new
        .request(
            WireMessage::SyncMeshMembers {
                request_id: sync_req,
                mesh_id: "fleet_new".into(),
                members: vec![
                    member_spec_direct(&pa_rt, pa_addr, "PeerA", 100),
                    member_spec_direct(&pb_rt, pb_addr, "PeerB", 100),
                ],
                removed_hosts: HashMap::new(),
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::ConnectedHostsSnapshot { request_id, .. } if *request_id == sync_req),
        )
        .await
        .expect("SyncMeshMembers fleet_new");
    assert!(
        wait_until(Duration::from_secs(10), || async {
            let rows = dev_rt
                .connected_hosts
                .list_summaries_for_mesh("fleet_new")
                .await;
            rows.len() == 2 && rows.iter().all(|r| r.status == ConnectedHostStatus::Online)
        })
        .await,
        "both peers in fleet_new must come online"
    );

    // Master migrates `fleet_old -> fleet_new`
    let mig_req = Uuid::new_v4();
    let mig_resp = master_new
        .request(
            WireMessage::MigrateMeshScope {
                request_id: mig_req,
                from_mesh_id: "fleet_old".into(),
                to_mesh_id: "fleet_new".into(),
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::MeshScopeMigrated { request_id, .. } if *request_id == mig_req),
        )
        .await
        .expect("migrate mesh scope");
    match mig_resp {
        WireMessage::MeshScopeMigrated {
            migrated_agents, ..
        } => assert!(migrated_agents >= 1),
        other => panic!("expected MeshScopeMigrated, got {other:?}"),
    }

    // Migrated agent immediately discovers both PeerA and PeerB in `fleet_new` via MCP without restart
    let hosts_out = exec_tool_ok(
        &dev_rt,
        Some(&ag_migrate.agent_id),
        "orbit_control",
        json!({"action": "list_hosts"}),
    )
    .await;
    assert!(hosts_out.text.contains(&pa_id));
    assert!(hosts_out.text.contains(&pb_id));

    // Unrelated tenant agent in `fleet_other` remains untouched by `fleet_old -> fleet_new`
    let other_after_mig = dev_rt
        .store
        .get_agent(&ag_other.agent_id)
        .expect("get other")
        .expect("exists");
    assert_eq!(
        other_after_mig.mesh_scope(),
        MeshScope::new("fleet_other", Vec::<String>::new())
    );

    // 4. Master human SendPrompt from active `fleet_new` session automatically adopts `fleet_new`
    //    onto a top-level thread still bound to an older mesh (`fleet_other`).
    send_prompt_rpc(&master_new, &ag_other.agent_id, "[MOCK:QUICK]").await;
    let other_after_prompt = dev_rt
        .store
        .get_agent(&ag_other.agent_id)
        .expect("get other after prompt")
        .expect("exists");
    assert_eq!(
        other_after_prompt.mesh_scope(),
        MeshScope::new("fleet_new", Vec::<String>::new()),
        "human SendPrompt from Master in active fleet_new must move old thread onto fleet_new"
    );

    drop((
        master_old,
        master_other,
        master_new,
        tok_sess_1,
        tok_sess_reconnected,
        tok_sess_shrunk,
    ));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn zombie_fleet_upgrade_cleanup_on_migrate_sync_and_startup_preserves_active_fleet() {
    ensure_mock_claude_installed();

    let d_dev = new_temp_dir("s9_dev");
    let d_pa = new_temp_dir("s9_pa");
    let d_pb = new_temp_dir("s9_pb");
    let d_bob = new_temp_dir("s9_bob");
    let repo_root = new_temp_dir("s9_repos");
    let repo_dev = repo_root.join("s9-dev");
    init_scoped_git_repo(&repo_dev, "S9_DEV");

    let (dev_addr, dev_rt) = spawn_embedded_daemon(d_dev.to_path_buf(), None)
        .await
        .expect("spawn dev");
    let (pa_addr, pa_rt) = spawn_embedded_daemon(d_pa.to_path_buf(), None)
        .await
        .expect("spawn pa");
    let (pb_addr, pb_rt) = spawn_embedded_daemon(d_pb.to_path_buf(), None)
        .await
        .expect("spawn pb");
    let (bob_addr, bob_rt) = spawn_embedded_daemon(d_bob.to_path_buf(), None)
        .await
        .expect("spawn bob");

    let dev_secret = dev_rt.active_pairing_secret().expect("dev secret");
    let pa_id = pa_rt.host_info.host_id.clone();
    let pb_id = pb_rt.host_info.host_id.clone();
    let bob_id = bob_rt.host_info.host_id.clone();

    let fleet_old = "fleet_11111111111111111111111111111111";
    let fleet_zombie_pre_upgrade = "fleet_22222222222222222222222222222222";
    let fleet_active = "fleet_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    let fleet_bob = "fleet_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

    // Part A: `MigrateMeshScope` MUST delete old `connected_hosts`, abort links, revoke old tokens,
    // and immediately disconnect live peer sessions authenticated with old mesh tokens.
    let master_old = connect_direct_scoped(&dev_rt, dev_addr, &dev_secret, Some(fleet_old)).await;
    let (tok_old, sec_old) =
        issue_mesh_token_rpc(&master_old, fleet_old, &pa_id, Some("PeerA".into()), None).await;
    let tok_old_sess = connect_direct_scoped(&dev_rt, dev_addr, &sec_old, Some(fleet_old)).await;
    let tok_old_sub = tok_old_sess.subscribe();

    dev_rt
        .connected_hosts
        .sync_mesh_members(
            fleet_old,
            vec![member_spec_direct(&pa_rt, pa_addr, "PeerA", 1_000)],
            HashMap::new(),
        )
        .await
        .expect("sync fleet_old");
    assert!(
        wait_until(Duration::from_secs(8), || async {
            let rows = dev_rt
                .connected_hosts
                .list_summaries_for_mesh(fleet_old)
                .await;
            rows.len() == 1 && rows[0].status == ConnectedHostStatus::Online
        })
        .await,
        "fleet_old peer must come online before migration"
    );

    let master_active =
        connect_direct_scoped(&dev_rt, dev_addr, &dev_secret, Some(fleet_active)).await;
    let mig_req = Uuid::new_v4();
    let mig_resp = master_active
        .request(
            WireMessage::MigrateMeshScope {
                request_id: mig_req,
                from_mesh_id: fleet_old.into(),
                to_mesh_id: fleet_active.into(),
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::MeshScopeMigrated { request_id, .. } if *request_id == mig_req),
        )
        .await
        .expect("MigrateMeshScope");
    assert!(matches!(mig_resp, WireMessage::MeshScopeMigrated { .. }));
    assert!(
        dev_rt
            .store
            .list_connected_hosts_for_mesh(fleet_old)
            .expect("list old")
            .is_empty(),
        "MigrateMeshScope MUST remove zombie connected_hosts under from_mesh_id"
    );
    assert!(
        !dev_rt
            .store
            .is_mesh_token_active(&tok_old.token_id, &sec_old, chrono::Utc::now())
            .expect("check old token revoked"),
        "MigrateMeshScope MUST revoke old mesh tokens"
    );
    assert!(
        wait_session_disconnected(tok_old_sub, Duration::from_secs(5)).await,
        "live MeshToken session on retired mesh must disconnect immediately"
    );
    drop((master_old, tok_old_sess));

    // Part B: Simulate pre-upgrade zombie Fleets already sitting in SQLite before upgrading:
    // - legacy `"default"` shadow row pointing to `pa_id`
    // - zombie `fleet_zombie_pre_upgrade` pointing to `pa_id` (older timestamp, with an old idle agent)
    // - legitimate separate tenant `fleet_bob` pointing to `bob_id`
    let ag_zombie_idle = {
        let master_zombie = connect_direct_scoped(
            &dev_rt,
            dev_addr,
            &dev_secret,
            Some(fleet_zombie_pre_upgrade),
        )
        .await;
        let ag = create_scoped_agent_via_wire(
            &master_zombie,
            &repo_dev,
            "Old Pre-Upgrade Chat",
            None,
            MeshScope::new(fleet_zombie_pre_upgrade, Vec::<String>::new()),
        )
        .await
        .expect("create zombie idle agent");
        drop(master_zombie);
        // Wait for the pre-upgrade mock turn to actually execute (`latest_seq >= 2`) and settle
        // to `Idle` AND the closed pre-upgrade session to unregister so the test accurately models
        // an idle historical zombie Fleet (not the brief pre-dispatch `Idle` window on boot).
        let ag_id_wait = ag.agent_id.clone();
        assert!(
            wait_until(Duration::from_secs(10), || async {
                let settled = dev_rt
                    .store
                    .get_agent(&ag_id_wait)
                    .ok()
                    .flatten()
                    .is_some_and(|a| {
                        a.latest_seq >= 2 && matches!(a.status, orbit_protocol::AgentStatus::Idle)
                    });
                let session_gone = !dev_rt
                    .snapshot_active_session_meshes()
                    .contains(fleet_zombie_pre_upgrade);
                settled && session_gone
            })
            .await,
            "pre-upgrade zombie agent must settle to Idle and its session must unregister"
        );
        ag
    };

    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "default",
            vec![member_spec_direct(&pa_rt, pa_addr, "LegacyShadowA", 1_000)],
            HashMap::new(),
        )
        .await
        .expect("seed default shadow");
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            fleet_zombie_pre_upgrade,
            vec![member_spec_direct(&pa_rt, pa_addr, "ZombiePeerA", 2_000)],
            HashMap::new(),
        )
        .await
        .expect("seed zombie pre-upgrade fleet");
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            fleet_bob,
            vec![member_spec_direct(&bob_rt, bob_addr, "BobMac", 2_500)],
            HashMap::new(),
        )
        .await
        .expect("seed bob fleet");

    // Upgraded client sends SyncMeshMembers for `fleet_active` with newer timestamp covering {pa, pb}.
    let active_ts = chrono::Utc::now().timestamp_millis() + 60_000;
    let sync_req = Uuid::new_v4();
    let _ = master_active
        .request(
            WireMessage::SyncMeshMembers {
                request_id: sync_req,
                mesh_id: fleet_active.into(),
                members: vec![
                    member_spec_direct(&pa_rt, pa_addr, "PeerA", active_ts),
                    member_spec_direct(&pb_rt, pb_addr, "PeerB", active_ts),
                ],
                removed_hosts: HashMap::new(),
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::ConnectedHostsSnapshot { request_id, .. } if *request_id == sync_req),
        )
        .await
        .expect("SyncMeshMembers fleet_active");

    // Verify zombie Fleets and default shadow were wiped while active Fleet + Bob Fleet stay online!
    assert!(
        dev_rt
            .store
            .list_connected_hosts_for_mesh("default")
            .expect("default shadow gone")
            .is_empty(),
        "duplicate default shadow row must be automatically cleaned up"
    );
    assert!(
        dev_rt
            .store
            .list_connected_hosts_for_mesh(fleet_zombie_pre_upgrade)
            .expect("zombie gone")
            .is_empty(),
        "pre-upgrade zombie fleet must be automatically cleaned up on SyncMeshMembers"
    );
    let migrated_idle = dev_rt
        .store
        .get_agent(&ag_zombie_idle.agent_id)
        .expect("get idle agent")
        .expect("exists");
    assert_eq!(
        migrated_idle.mesh_scope(),
        MeshScope::new(fleet_active, Vec::<String>::new()),
        "old idle conversation from retired zombie fleet must seamlessly move onto active fleet"
    );

    assert!(
        wait_until(Duration::from_secs(10), || async {
            let active_rows = dev_rt
                .connected_hosts
                .list_summaries_for_mesh(fleet_active)
                .await;
            let bob_rows = dev_rt
                .connected_hosts
                .list_summaries_for_mesh(fleet_bob)
                .await;
            active_rows.len() == 2
                && active_rows
                    .iter()
                    .all(|r| r.status == ConnectedHostStatus::Online)
                && bob_rows.len() == 1
                && bob_rows[0].host_id.as_deref() == Some(bob_id.as_str())
                && bob_rows[0].status == ConnectedHostStatus::Online
        })
        .await,
        "active fleet (PeerA + PeerB) and independent tenant Bob must stay online cleanly"
    );

    // Migrated agent immediately sees both PeerA and PeerB in active fleet via MCP!
    let hosts_out = exec_tool_ok(
        &dev_rt,
        Some(&ag_zombie_idle.agent_id),
        "orbit_control",
        json!({"action": "list_hosts"}),
    )
    .await;
    assert!(hosts_out.text.contains(&pa_id));
    assert!(hosts_out.text.contains(&pb_id));
    assert!(!hosts_out.text.contains(&bob_id));

    drop(master_active);
}

async fn connect_direct_daemon_mesh_peer(
    rt: &Arc<DaemonRuntime>,
    addr: std::net::SocketAddr,
    secret: &str,
    mesh_id: Option<&str>,
) -> HostSessionHandle {
    let sess = connect_direct_scoped(rt, addr, secret, None).await;
    let _ = sess
        .request(
            WireMessage::Hello {
                client_id: format!("daemon-mesh-legacy-{}", Uuid::new_v4().simple()),
                client_name: "Orbit Daemon Mesh (legacy-test)".into(),
                protocol_version: orbit_protocol::PROTOCOL_VERSION,
                supports_zstd: false,
                mesh_id: mesh_id.map(ToOwned::to_owned),
                mesh_hosts: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::Welcome { .. }),
        )
        .await
        .expect("daemon-mesh Hello -> Welcome");
    sess
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn mesh_broadcast_storm_suppressed_and_retired_mesh_fence_blocks_resurrection() {
    let d_dev = new_temp_dir("s10_dev");
    let d_pa = new_temp_dir("s10_pa");

    let (dev_addr, dev_rt) = spawn_embedded_daemon(d_dev.to_path_buf(), None)
        .await
        .expect("spawn dev");
    let (pa_addr, pa_rt) = spawn_embedded_daemon(d_pa.to_path_buf(), None)
        .await
        .expect("spawn pa");

    let dev_secret = dev_rt.active_pairing_secret().expect("dev secret");
    let pa_id = pa_rt.host_info.host_id.clone();

    let fleet_active = "fleet_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    let fleet_retired = "fleet_d7630000000000000000000000000000";

    // Connect Master human session in `fleet_active` and issue a scoped MeshToken for `pa_id`
    let human_sess =
        connect_direct_scoped(&dev_rt, dev_addr, &dev_secret, Some(fleet_active)).await;
    let (_tok, sec_active) = issue_mesh_token_rpc(
        &human_sess,
        fleet_active,
        &pa_id,
        Some("PeerA".into()),
        None,
    )
    .await;
    let mesh_tok_sess =
        connect_direct_scoped(&dev_rt, dev_addr, &sec_active, Some(fleet_active)).await;

    // Also connect a legacy Master-secret daemon-to-daemon peer (`daemon-mesh-*` Hello)
    let legacy_peer_sess =
        connect_direct_daemon_mesh_peer(&dev_rt, dev_addr, &dev_secret, Some(fleet_retired)).await;

    // Legacy daemon mesh peer MUST NOT be tracked in `active_session_meshes`
    assert!(
        !dev_rt
            .snapshot_active_session_meshes()
            .contains(fleet_retired),
        "daemon-mesh-* peer sessions must never protect zombie meshes as human Master sessions"
    );

    let human_rx = human_sess.subscribe();
    let mesh_tok_rx = mesh_tok_sess.subscribe();
    let legacy_rx = legacy_peer_sess.subscribe();

    // Emit heavy UI broadcasts + streaming AgentUpdated ticks + real lifecycle transitions
    let _ = dev_rt.orchestrator.broadcast_tx.send(
        orbit_daemon::manager::DaemonBroadcast::WorkspaceFilesChanged {
            workspace_id: "ws_storm".into(),
            cwd: "/tmp/storm".into(),
            changed_paths: vec!["src/main.rs".into()],
            git_changed: true,
            skills_or_rules_changed: false,
        },
    );
    let _ = dev_rt.orchestrator.broadcast_tx.send(
        orbit_daemon::manager::DaemonBroadcast::WorkspaceBoardUpdated(
            orbit_protocol::WorkspaceBoardSnapshot {
                workspace_id: "ws_storm".into(),
                content: "# Huge Mission Board".into(),
                revision: 1,
                updated_by: None,
                updated_at: chrono::Utc::now(),
                board_path: None,
            },
        ),
    );
    let _ = dev_rt.orchestrator.broadcast_tx.send(
        orbit_daemon::manager::DaemonBroadcast::ComposerDraftUpdated {
            origin_session_id: Uuid::new_v4(),
            draft: orbit_protocol::ComposerDraftState {
                scope_key: "scope_storm".into(),
                text: "draft body".into(),
                config: None,
                revision: 1,
                updated_at_ms: 1234,
                origin_client_id: None,
            },
        },
    );

    let mut labels = HashMap::new();
    labels.insert(
        orbit_protocol::LABEL_MESH_ID.to_string(),
        fleet_active.into(),
    );
    let now = chrono::Utc::now();
    let base_agent = |seq: u64, status: orbit_protocol::AgentStatus| orbit_protocol::AgentSummary {
        agent_id: "ag_storm_1".into(),
        workspace_id: "ws_storm".into(),
        cwd: "/tmp/storm".into(),
        title: format!("Tick {seq}"),
        provider: orbit_protocol::ProviderKind::ClaudeCode,
        acp_agent_id: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: orbit_protocol::SessionMode::FullAccess,
        status,
        attention: orbit_protocol::AttentionState::None,
        parent_agent_id: None,
        parent_host_id: None,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: labels.clone(),
        latest_seq: seq,
        timeline_epoch: 0,
        queued_prompts: Vec::new(),
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: Some(format!("step {seq}")),
        forked_from_agent_id: None,
        forked_at_seq: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_phase: Some(orbit_protocol::ForegroundTurnPhase::Responding),
        foreground_started_at_ms: Some(1000),
        last_activity_at: Some(now),
        last_human_prompt_at: Some(now),
        created_at: now,
        updated_at: now,
    };

    // Three identical-lifecycle Running ticks (only latest_seq / task_summary changes) ->
    // mesh peers should only receive the FIRST one; human receives all 3.
    for seq in 1..=3 {
        let _ = dev_rt.orchestrator.broadcast_tx.send(
            orbit_daemon::manager::DaemonBroadcast::AgentUpdated(base_agent(
                seq,
                orbit_protocol::AgentStatus::Running {
                    turn_id: "turn_1".into(),
                },
            )),
        );
    }
    // Distinct permission requests + Idle transition MUST reach mesh peers!
    let _ = dev_rt.orchestrator.broadcast_tx.send(
        orbit_daemon::manager::DaemonBroadcast::AgentUpdated(base_agent(
            4,
            orbit_protocol::AgentStatus::AwaitingPermission {
                turn_id: "turn_1".into(),
                request_id: "perm_1".into(),
            },
        )),
    );
    let _ = dev_rt.orchestrator.broadcast_tx.send(
        orbit_daemon::manager::DaemonBroadcast::AgentUpdated(base_agent(
            5,
            orbit_protocol::AgentStatus::AwaitingPermission {
                turn_id: "turn_1".into(),
                request_id: "perm_2".into(),
            },
        )),
    );
    let _ = dev_rt.orchestrator.broadcast_tx.send(
        orbit_daemon::manager::DaemonBroadcast::AgentUpdated(base_agent(
            6,
            orbit_protocol::AgentStatus::Idle,
        )),
    );

    let collect_frames = |mut rx: tokio::sync::broadcast::Receiver<ClientInboundEvent>| async move {
        let mut out = Vec::new();
        let deadline = tokio::time::Instant::now() + Duration::from_millis(800);
        while tokio::time::Instant::now() < deadline {
            match tokio::time::timeout(Duration::from_millis(120), rx.recv()).await {
                Ok(Ok(ClientInboundEvent::Wire(msg))) => out.push(msg),
                Ok(Ok(_)) => {}
                _ => {
                    if !out.is_empty() {
                        break;
                    }
                }
            }
        }
        out
    };

    let (human_frames, mesh_frames, legacy_frames) = tokio::join!(
        collect_frames(human_rx),
        collect_frames(mesh_tok_rx),
        collect_frames(legacy_rx),
    );

    assert!(
        human_frames
            .iter()
            .any(|m| matches!(m, WireMessage::WorkspaceFilesChanged { .. })),
        "human Master client must still receive WorkspaceFilesChanged"
    );
    assert!(
        human_frames
            .iter()
            .any(|m| matches!(m, WireMessage::WorkspaceBoardUpdated { .. })),
        "human Master client must still receive WorkspaceBoardUpdated"
    );
    assert!(
        human_frames
            .iter()
            .any(|m| matches!(m, WireMessage::ComposerDraftUpdated { .. })),
        "human Master client must still receive ComposerDraftUpdated"
    );

    for (label, frames) in [("mesh_tok", &mesh_frames), ("legacy_peer", &legacy_frames)] {
        assert!(
            !frames.iter().any(|m| matches!(
                m,
                WireMessage::WorkspaceFilesChanged { .. }
                    | WireMessage::WorkspaceBoardUpdated { .. }
                    | WireMessage::ComposerDraftUpdated { .. }
                    | WireMessage::QuotaReport { .. }
            )),
            "{label} peer session must NOT receive heavy UI broadcasts"
        );
    }

    let mesh_agent_updates: Vec<&orbit_protocol::AgentSummary> = mesh_frames
        .iter()
        .filter_map(|m| match m {
            WireMessage::AgentUpdated { agent } if agent.agent_id == "ag_storm_1" => {
                Some(agent.as_ref())
            }
            _ => None,
        })
        .collect();
    assert_eq!(
        mesh_agent_updates.len(),
        4,
        "mesh peer must deduplicate streaming ticks (1st Running + perm_1 + perm_2 + Idle = 4), got {mesh_agent_updates:?}"
    );
    assert_eq!(mesh_agent_updates[0].latest_seq, 1);
    assert_eq!(mesh_agent_updates[1].latest_seq, 4);
    assert_eq!(mesh_agent_updates[2].latest_seq, 5);
    assert_eq!(mesh_agent_updates[3].latest_seq, 6);

    // Part B: Retire `fleet_retired -> fleet_active`, then verify IssueMeshToken, SyncMeshMembers,
    // and AddConnectedHost for `fleet_retired` are ALL hard-rejected with `mesh_retired`!
    let mig_req = Uuid::new_v4();
    let mig_resp = human_sess
        .request(
            WireMessage::MigrateMeshScope {
                request_id: mig_req,
                from_mesh_id: fleet_retired.into(),
                to_mesh_id: fleet_active.into(),
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::MeshScopeMigrated { request_id, .. } if *request_id == mig_req),
        )
        .await
        .expect("migrate fleet_retired");
    assert!(matches!(mig_resp, WireMessage::MeshScopeMigrated { .. }));

    let stale_client =
        connect_direct_scoped(&dev_rt, dev_addr, &dev_secret, Some(fleet_retired)).await;

    // 1. IssueMeshToken must fail with `mesh_retired`
    let req_tok = Uuid::new_v4();
    let resp_tok = stale_client
        .request(
            WireMessage::IssueMeshToken {
                request_id: req_tok,
                mesh_id: fleet_retired.into(),
                peer_host_id: pa_id.clone(),
                label: Some("PeerA".into()),
                allowed_host_ids: vec![pa_id.clone()],
                ttl_secs: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::MeshTokenIssued { request_id, .. } | WireMessage::RpcError { request_id: Some(request_id), .. } if *request_id == req_tok),
        )
        .await
        .expect("IssueMeshToken retired");
    match resp_tok {
        WireMessage::RpcError { code, message, .. } => {
            assert_eq!(code, "mesh_retired");
            assert!(
                message.contains(fleet_active),
                "mesh_retired message must name canonical replacement mesh: {message}"
            );
        }
        other => panic!("expected RpcError(mesh_retired), got {other:?}"),
    }

    // 2. SyncMeshMembers must fail with `mesh_retired`
    let req_sync = Uuid::new_v4();
    let resp_sync = stale_client
        .request(
            WireMessage::SyncMeshMembers {
                request_id: req_sync,
                mesh_id: fleet_retired.into(),
                members: vec![member_spec_direct(&pa_rt, pa_addr, "PeerA", 9_999_999)],
                removed_hosts: HashMap::new(),
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::ConnectedHostsSnapshot { request_id, .. } | WireMessage::RpcError { request_id: Some(request_id), .. } if *request_id == req_sync),
        )
        .await
        .expect("SyncMeshMembers retired");
    assert!(matches!(
        resp_sync,
        WireMessage::RpcError { ref code, .. } if code == "mesh_retired"
    ));

    // 3. AddConnectedHost must fail with `mesh_retired`
    let offer_pa = orbit_crypto::PairingOffer {
        host_id: pa_id.clone(),
        hostname: "pa".into(),
        label: Some("PeerA".into()),
        daemon_pubkey_b64: pa_rt.host_info.public_key_b64.clone(),
        direct_endpoints: vec![format!("ws://{pa_addr}/ws")],
        relay_url: None,
        pairing_secret: pa_rt.active_pairing_secret().expect("pa secret"),
    };
    let req_add = Uuid::new_v4();
    let resp_add = stale_client
        .request(
            WireMessage::AddConnectedHost {
                request_id: req_add,
                label: Some("PeerA".into()),
                pairing_uri: offer_pa.to_qr_uri().expect("uri"),
                ssh_alias: None,
                remote_daemon_port: None,
                mesh_id: Some(fleet_retired.into()),
                token_id: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::ConnectedHostAdded { request_id, .. } | WireMessage::RpcError { request_id: Some(request_id), .. } if *request_id == req_add),
        )
        .await
        .expect("AddConnectedHost retired");
    assert!(matches!(
        resp_add,
        WireMessage::RpcError { ref code, .. } if code == "mesh_retired"
    ));

    // Verify zero resurrection in SQLite
    assert!(
        dev_rt
            .store
            .list_connected_hosts_for_mesh(fleet_retired)
            .expect("list retired hosts")
            .is_empty()
    );
    assert!(
        dev_rt
            .store
            .list_active_mesh_tokens(chrono::Utc::now())
            .expect("list active tokens")
            .iter()
            .all(|t| t.mesh_id != fleet_retired)
    );

    drop((human_sess, mesh_tok_sess, legacy_peer_sess, stale_client));
}
