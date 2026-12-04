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

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Once, OnceLock};
use std::time::Duration;

use orbit_client_core::app_core::OrbitAppCore;
use orbit_client_core::cloud_sync::{
    CloudSyncLocalMeta, CloudVaultPayload, LocalHostSyncRecord, SyncedFleetNetwork,
    SyncedHostEntry, merge_cloud_vault_with_network,
};
use orbit_client_core::{
    ClientInboundEvent, HostConnectionState, HostRouteMode, HostSessionHandle, SavedHostProfile,
    connect_smart_with_mesh_and_progress,
};
use orbit_daemon::connected_hosts::RemoteHostEvent;
use orbit_daemon::{DaemonRuntime, spawn_embedded_daemon};
use orbit_protocol::{
    AgentStatus, AgentSummary, ConnectedHostStatus, HostProjectEntry, LABEL_MESH_HOSTS,
    LABEL_MESH_ID, MeshMemberSpec, MeshScope, OrchestrationConfig, ProviderKind,
    ScheduleNewAgentConfig, ScheduleTarget, SessionMode, WireMessage, WorkspaceIsolation,
    WorktreeCreateMode,
};
use orbit_relay::{RelayConfig, run_relay};
use orbit_store::{StoredHostMeta, StoredHostProfile};
use serde_json::json;
use tokio::task::JoinHandle;
use uuid::Uuid;

static ORBIT_EXE_INIT: Once = Once::new();
static MOCK_CLAUDE_PATH: OnceLock<PathBuf> = OnceLock::new();

const MOCK_CLAUDE_SCRIPT: &str = r#"#!/usr/bin/env python3
import json
import sys

if "--version" in sys.argv[1:]:
    sys.stdout.write("2.1.0 (mock-claude-scoped-mesh)\n")
    sys.stdout.flush()
    sys.exit(0)

args = sys.argv[1:]
session_id = "mock-scoped-session"
for idx, arg in enumerate(args):
    if arg == "--session-id" and idx + 1 < len(args):
        session_id = args[idx + 1]
    elif arg.startswith("--session-id="):
        session_id = arg.split("=", 1)[1]

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

while True:
    line = sys.stdin.readline()
    if not line:
        break
    try:
        frame = json.loads(line)
    except Exception:
        continue
    ftype = frame.get("type")
    if ftype == "control_request":
        req_id = frame.get("request_id", "ctrl_1")
        sub = frame.get("request", {}).get("subtype", "")
        emit({
            "type": "control_response",
            "response": {"subtype": "success", "request_id": req_id, "response": {"ok": True}}
        })
        if sub == "initialize":
            emit({"type": "system", "subtype": "init", "session_id": session_id, "model": "mock-claude"})
        continue
    if ftype != "user":
        continue
    emit({
        "type": "assistant",
        "message": {"id": "msg_1", "content": [{"type": "text", "text": "MOCK_SCOPED_OK"}]}
    })
    emit({
        "type": "result",
        "subtype": "success",
        "is_error": False,
        "result": "MOCK_SCOPED_OK"
    })
"#;

fn init_test_env() {
    ORBIT_EXE_INIT.call_once(|| {
        orbit_daemon::manager::set_orbit_exe_override(PathBuf::from(env!("CARGO_BIN_EXE_orbit")));
        orbit_shim::set_test_parent_pid_watchdog(Some(std::process::id()));
    });
    MOCK_CLAUDE_PATH.get_or_init(|| {
        let base = if Path::new("/tmp").is_dir() {
            PathBuf::from("/tmp")
        } else {
            std::env::temp_dir()
        };
        let dir = base.join(format!("orb_sm_mock_{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("create mock cli dir");
        let script = dir.join("mock_claude.py");
        std::fs::write(&script, MOCK_CLAUDE_SCRIPT).expect("write mock claude");
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755))
            .expect("chmod mock claude");
        orbit_providers::set_provider_executable_override(ProviderKind::ClaudeCode, script.clone());
        script
    });
}

struct TempTestDir(PathBuf);

impl std::ops::Deref for TempTestDir {
    type Target = Path;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl AsRef<Path> for TempTestDir {
    fn as_ref(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempTestDir {
    fn drop(&mut self) {
        orbit_shim::kill_all_shims_in_dir_sync(&self.0.join("shims"));
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn new_temp_dir(prefix: &str) -> TempTestDir {
    let base = if Path::new("/tmp").is_dir() {
        PathBuf::from("/tmp")
    } else {
        std::env::temp_dir()
    };
    let short_uid = &Uuid::new_v4().simple().to_string()[..8];
    let dir = base.join(format!("sm_{prefix}_{short_uid}"));
    std::fs::create_dir_all(&dir).expect("mkdir temp");
    TempTestDir(dir)
}

fn init_git_repo(dir: &Path, secret_marker: &str) {
    std::fs::create_dir_all(dir).expect("mkdir git repo");
    let run = |args: &[&str]| {
        let out = Command::new("git")
            .args(args)
            .current_dir(dir)
            .output()
            .expect("run git");
        assert!(
            out.status.success(),
            "git {:?} failed: {}",
            args,
            String::from_utf8_lossy(&out.stderr)
        );
    };
    run(&["init", "-b", "main"]);
    run(&["config", "user.email", "test@orbit.local"]);
    run(&["config", "user.name", "Orbit Scoped Test"]);
    std::fs::write(dir.join("README.md"), format!("# {secret_marker}\n")).expect("write README");
    std::fs::write(
        dir.join("AGENTS.md"),
        format!("# Marker {secret_marker}\nRules for {secret_marker}.\n"),
    )
    .expect("write AGENTS");
    run(&["add", "."]);
    run(&["commit", "-m", "initial commit"]);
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
    let req_id = Uuid::new_v4();
    let reply = client
        .request(
            WireMessage::CreateWorkspace {
                request_id: req_id,
                source_cwd: repo.to_string_lossy().to_string(),
                title: Some(name.to_string()),
                worktree_branch: None,
                base_ref: None,
                isolation: WorkspaceIsolation::Local,
                worktree_mode: WorktreeCreateMode::BranchOff,
                pr_number: None,
                parent_workspace_id: None,
                background: false,
                idempotency_key: None,
                is_curated: Some(false),
                mission_goal: None,
                project_root: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::WorkspaceCreated { request_id, .. } if *request_id == req_id),
        )
        .await
        .expect("seed host project workspace");
    assert!(matches!(reply, WireMessage::WorkspaceCreated { .. }));
    drop(client);
}

async fn wait_until<F, Fut>(timeout: Duration, mut pred: F) -> bool
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = bool>,
{
    let deadline = tokio::time::Instant::now() + timeout;
    while tokio::time::Instant::now() < deadline {
        if pred().await {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(60)).await;
    }
    false
}

fn make_profile(
    host_id: &str,
    hostname: &str,
    pubkey_b64: &str,
    direct_endpoints: Vec<String>,
    relay_url: Option<String>,
    secret: &str,
    route_mode: HostRouteMode,
) -> SavedHostProfile {
    SavedHostProfile {
        host_id: host_id.to_string(),
        hostname: hostname.to_string(),
        custom_name: None,
        ssh_alias: None,
        route_mode,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: pubkey_b64.to_string(),
        direct_endpoints,
        relay_url,
        pairing_secret: secret.to_string(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::Disconnected,
    }
}

async fn connect_direct_scoped(
    rt: &Arc<DaemonRuntime>,
    addr: std::net::SocketAddr,
    secret: &str,
    mesh_id: Option<&str>,
) -> HostSessionHandle {
    let profile = make_profile(
        &rt.host_info.host_id,
        &rt.host_info.hostname,
        &rt.keypair.public_key_b64,
        vec![format!("ws://{addr}/ws")],
        None,
        secret,
        HostRouteMode::DirectOnly,
    );
    connect_smart_with_mesh_and_progress(&profile, &[], None, mesh_id, |_| {})
        .await
        .expect("connect direct scoped")
}

async fn connect_relay_scoped(
    rt: &Arc<DaemonRuntime>,
    relay_url: &str,
    secret: &str,
    mesh_id: Option<&str>,
) -> HostSessionHandle {
    let profile = make_profile(
        &rt.host_info.host_id,
        &rt.host_info.hostname,
        &rt.keypair.public_key_b64,
        Vec::new(),
        Some(relay_url.to_string()),
        secret,
        HostRouteMode::RelayOnly,
    );
    let mut last_err = None;
    for _ in 0..40 {
        match connect_smart_with_mesh_and_progress(&profile, &[], None, mesh_id, |_| {}).await {
            Ok(sess) => return sess,
            Err(e) => {
                last_err = Some(e);
                tokio::time::sleep(Duration::from_millis(75)).await;
            }
        }
    }
    panic!("connect_relay_scoped timed out: {last_err:?}");
}

async fn start_allowlisted_relay(pubkeys: &[String]) -> (String, JoinHandle<()>) {
    let probe = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind relay probe");
    let relay_addr = probe.local_addr().expect("relay local_addr");
    drop(probe);

    let mut allow = HashSet::new();
    for pk in pubkeys {
        allow.insert(pk.clone());
    }
    let cfg = RelayConfig {
        listen_addr: relay_addr,
        allowed_pubkeys: Arc::new(allow),
        fleet_token: None,
    };
    let handle = tokio::spawn(async move {
        let _ = run_relay(cfg).await;
    });
    tokio::time::sleep(Duration::from_millis(80)).await;
    (format!("ws://{relay_addr}"), handle)
}

fn member_spec_direct(
    rt: &Arc<DaemonRuntime>,
    addr: std::net::SocketAddr,
    label: &str,
    updated_at_ms: i64,
) -> MeshMemberSpec {
    let secret = rt.active_pairing_secret().expect("active pairing secret");
    MeshMemberSpec {
        host_id: rt.host_info.host_id.clone(),
        label: label.to_string(),
        daemon_pubkey_b64: rt.keypair.public_key_b64.clone(),
        direct_endpoints: vec![format!("ws://{addr}/ws")],
        relay_url: None,
        auth_secret: secret,
        token_id: None,
        ssh_alias: None,
        remote_daemon_port: None,
        hostname: Some(rt.host_info.hostname.clone()),
        available_providers: vec![ProviderKind::ClaudeCode],
        updated_at_ms,
    }
}

fn member_spec_relay(
    rt: &Arc<DaemonRuntime>,
    relay_url: &str,
    label: &str,
    updated_at_ms: i64,
) -> MeshMemberSpec {
    let secret = rt.active_pairing_secret().expect("active pairing secret");
    MeshMemberSpec {
        host_id: rt.host_info.host_id.clone(),
        label: label.to_string(),
        daemon_pubkey_b64: rt.keypair.public_key_b64.clone(),
        direct_endpoints: Vec::new(),
        relay_url: Some(relay_url.to_string()),
        auth_secret: secret,
        token_id: None,
        ssh_alias: None,
        remote_daemon_port: None,
        hostname: Some(rt.host_info.hostname.clone()),
        available_providers: vec![ProviderKind::ClaudeCode],
        updated_at_ms,
    }
}

async fn create_scoped_agent_via_wire(
    client: &HostSessionHandle,
    cwd: &Path,
    title: &str,
    parent_agent_id: Option<String>,
    mesh_scope: Option<MeshScope>,
) -> Result<AgentSummary, (String, String)> {
    let req_id = Uuid::new_v4();
    let reply = client
        .request(
            WireMessage::CreateAgent {
                request_id: req_id,
                cwd: cwd.to_string_lossy().to_string(),
                extra_dirs: Vec::new(),
                title: Some(title.to_string()),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                mode: SessionMode::AcceptEdits,
                initial_prompt: "[MOCK:QUICK]".to_string(),
                initial_display_prompt: None,
                initial_badges: Vec::new(),
                worktree: false,
                workspace_id: None,
                parent_agent_id,
                parent_host_id: None,
                parent_title: None,
                profile_id: None,
                background: false,
                auto_archive: false,
                notify_on_finish: None,
                idempotency_key: None,
                base_ref: None,
                worktree_mode: WorktreeCreateMode::BranchOff,
                branch: None,
                handle: None,
                auto_cluster: Some(false),
                fast_mode: None,
                acp_agent_id: None,
                labels: HashMap::new(),
                mesh_scope,
            },
            Duration::from_secs(10),
            |w| {
                matches!(
                    w,
                    WireMessage::AgentCreated { request_id, .. }
                        | WireMessage::RpcError { request_id: Some(request_id), .. }
                        if *request_id == req_id
                )
            },
        )
        .await
        .expect("CreateAgent wire request");

    match reply {
        WireMessage::AgentCreated { agent, .. } => Ok(agent),
        WireMessage::RpcError { code, message, .. } => Err((code, message)),
        other => panic!("unexpected reply to CreateAgent: {other:?}"),
    }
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
        WireMessage::CreateSchedule {
            name,
            cron_expr,
            timezone,
            prompt,
            target,
            max_runs,
            expires_at,
            created_by_agent,
            mesh_scope,
            ..
        } => WireMessage::CreateSchedule {
            request_id: req_id,
            name,
            cron_expr,
            timezone,
            prompt,
            target,
            max_runs,
            expires_at,
            created_by_agent,
            mesh_scope,
        },
        other => other,
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn scoped_mesh_three_user_shared_devbox_full_isolation() {
    init_test_env();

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
    init_git_repo(&repo_dev, "DEVBOX_SHARED");
    init_git_repo(&repo_mac_a, "ALICE_MAC_ONLY_SECRET");
    init_git_repo(&repo_spark_a, "ALICE_SPARK_ONLY_SECRET");
    init_git_repo(&repo_mac_b, "BOB_MAC_ONLY_SECRET");
    init_git_repo(&repo_gpu_b, "BOB_GPU_ONLY_SECRET");
    init_git_repo(&repo_mac_c, "CAROL_MAC_ONLY_SECRET");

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

    // Wait briefly so relay outbound tunnels settle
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

    let all_online = wait_until(Duration::from_secs(12), || async {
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
    })
    .await;
    assert!(
        all_online,
        "all 3 isolated meshes must come online on shared Devbox"
    );

    // Create 1 scoped agent per user on shared Devbox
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

    // Verify orbit_control list_hosts & list_projects per user on shared Devbox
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
        let hosts_res = orbit_daemon::tools::execute_tool(
            &dev_rt,
            Some(&agent.agent_id),
            "orbit_control",
            json!({"action": "list_hosts"}),
        )
        .await;
        assert!(!hosts_res.is_error, "list_hosts failed: {}", hosts_res.text);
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

        let proj_res = orbit_daemon::tools::execute_tool(
            &dev_rt,
            Some(&agent.agent_id),
            "orbit_control",
            json!({"action": "list_projects", "host_id": "all"}),
        )
        .await;
        assert!(
            !proj_res.is_error,
            "list_projects failed: {}",
            proj_res.text
        );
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
        let ctx_res = orbit_daemon::tools::execute_tool(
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
        assert!(
            !ctx_res.is_error,
            "{} inspect MacBook Pro failed: {}",
            agent.title, ctx_res.text
        );
        assert!(
            ctx_res.text.contains(expected_secret),
            "{} did not reach own Mac: {}",
            agent.title,
            ctx_res.text
        );
        assert!(
            !ctx_res.text.contains(forbidden_secret),
            "{} leaked wrong Mac secret: {}",
            agent.title,
            ctx_res.text
        );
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
    let sub_still_open = dev_rt
        .store
        .list_finish_subscriptions()
        .expect("list finish subs")
        .iter()
        .any(|s| s.child_agent_id == fake_remote_child_id);
    assert!(
        sub_still_open,
        "FinishSubscriptionManager MUST ignore RemoteHostEvent emitted under `mesh_bob`"
    );

    // Matching mesh_id DOES settle the watch!
    let _ = dev_rt
        .connected_hosts
        .remote_events_tx
        .send(RemoteHostEvent::AgentUpdated {
            mesh_id: "mesh_alice".to_string(),
            host_id: ma_rt.host_info.host_id.clone(),
            agent: Box::new(wrong_mesh_summary),
        });
    let sub_settled = wait_until(Duration::from_secs(5), || {
        let rt = Arc::clone(&dev_rt);
        let cid = fake_remote_child_id.clone();
        async move {
            !rt.store
                .list_finish_subscriptions()
                .expect("list finish subs")
                .iter()
                .any(|s| s.child_agent_id == cid)
        }
    })
    .await;
    assert!(
        sub_settled,
        "FinishSubscriptionManager must settle on matching mesh_id"
    );

    drop(master);
    relay_handle.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scoped_mesh_multihop_inheritance_narrowing_and_immutable_labels() {
    init_test_env();

    let d_dev = new_temp_dir("s2_dev");
    let d_ma = new_temp_dir("s2_ma");
    let d_sa = new_temp_dir("s2_sa");
    let d_mb = new_temp_dir("s2_mb");
    let repo_dir = new_temp_dir("s2_repo");
    init_git_repo(&repo_dir, "S2_REPO");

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

    // 4. Attempting to widen back to [Mac-A, Spark-A] keeps only [Spark-A] (attenuated intersection),
    //    requesting disjoint [Mac-A] fails `mesh_scope_forbidden`, and jumping to `mesh_bob` fails!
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
    assert!(
        disjoint_msg.contains("mesh_scope violation"),
        "expected mesh_scope violation details, got: {disjoint_msg}"
    );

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

    // Grandchild MCP tools see ONLY Spark-A (not Mac-A, not Mac-B)
    let gc_hosts = orbit_daemon::tools::execute_tool(
        &dev_rt,
        Some(&grandchild.agent_id),
        "orbit_control",
        json!({"action": "list_hosts"}),
    )
    .await;
    assert!(!gc_hosts.is_error, "gc list_hosts: {}", gc_hosts.text);
    assert!(gc_hosts.text.contains(&sa_id));
    assert!(
        !gc_hosts.text.contains(&ma_id),
        "grandchild must NOT see Mac-A"
    );
    assert!(
        !gc_hosts.text.contains(&mb_id),
        "grandchild must NOT see Mac-B"
    );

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
            WireMessage::UpdateAgent {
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
            },
            Duration::from_secs(5),
            |w| {
                matches!(
                    w,
                    WireMessage::AgentUpdated { agent }
                        if agent.agent_id == grandchild.agent_id
                            && agent.title == "Updated Safely"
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
    init_test_env();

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

    // 1. Daemon LWW Tombstones: stale SyncMeshMembers cannot resurrect removed Spark-A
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
    let mut tomb = HashMap::new();
    tomb.insert(sa_id.clone(), 2_000);
    dev_rt
        .connected_hosts
        .sync_mesh_members(
            "mesh_lww",
            vec![member_spec_direct(&ma_rt, ma_addr, "Mac-A", 2_000)],
            tomb,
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
    let client_db = d_dev.join("core_alice.db");
    let core_path = client_db.clone();
    let core = tokio::task::spawn_blocking(move || {
        OrbitAppCore::open(&core_path, false).expect("open core")
    })
    .await
    .expect("spawn_blocking open core");

    let uri_dev = dev_rt
        .build_pairing_offer(vec![format!("ws://{dev_addr}/ws")], None)
        .expect("offer dev")
        .to_qr_uri()
        .expect("uri dev");
    let uri_ma = ma_rt
        .build_pairing_offer(vec![format!("ws://{ma_addr}/ws")], None)
        .expect("offer ma")
        .to_qr_uri()
        .expect("uri ma");
    let uri_sa = sa_rt
        .build_pairing_offer(vec![format!("ws://{sa_addr}/ws")], None)
        .expect("offer sa")
        .to_qr_uri()
        .expect("uri sa");

    let dev_card = core.pair_host(&uri_dev).expect("pair dev");
    core.pair_host(&uri_ma).expect("pair ma");
    core.pair_host(&uri_sa).expect("pair sa");
    core.connect_host_async(dev_card.host_id.clone());
    core.connect_host_async(ma_id.clone());
    core.connect_host_async(sa_id.clone());

    let core_connected = wait_until(Duration::from_secs(10), || {
        let c = Arc::clone(&core);
        let did = dev_card.host_id.clone();
        async move {
            c.host_detail(&did)
                .is_some_and(|d| d.host.connection_state == HostConnectionState::OnlineDirect)
        }
    })
    .await;
    assert!(core_connected, "OrbitAppCore must connect to shared Devbox");

    // Seed an independent User B mesh on the same Devbox!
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
    let initial_synced = wait_until(Duration::from_secs(8), || {
        let rt = Arc::clone(&dev_rt);
        let mid = alice_mesh_id.clone();
        let mid_expected_a = ma_id.clone();
        let mid_expected_s = sa_id.clone();
        async move {
            let list = rt.connected_hosts.list_summaries_for_mesh(&mid).await;
            list.iter()
                .any(|h| h.host_id.as_deref() == Some(mid_expected_a.as_str()))
                && list
                    .iter()
                    .any(|h| h.host_id.as_deref() == Some(mid_expected_s.as_str()))
        }
    })
    .await;
    assert!(
        initial_synced,
        "Devbox must receive Alice's auto-synced mesh members"
    );

    // Opt Mac-A OUT of Alice's mesh -> removed from Alice's mesh on Devbox, Bob's untouched!
    let updated_off = core
        .set_host_mesh_participate(&ma_id, false)
        .expect("opt out Mac-A");
    assert!(!updated_off.mesh_participate);
    core.sync_fleet_connected_hosts(&dev_card.host_id);

    let opted_out = wait_until(Duration::from_secs(8), || {
        let rt = Arc::clone(&dev_rt);
        let mid = alice_mesh_id.clone();
        let ma = ma_id.clone();
        let sa = sa_id.clone();
        async move {
            let list = rt.connected_hosts.list_summaries_for_mesh(&mid).await;
            !list
                .iter()
                .any(|h| h.host_id.as_deref() == Some(ma.as_str()))
                && list
                    .iter()
                    .any(|h| h.host_id.as_deref() == Some(sa.as_str()))
        }
    })
    .await;
    assert!(
        opted_out,
        "Mac-A must be removed from Alice's mesh when opted out"
    );

    let bob_still_intact = dev_rt
        .connected_hosts
        .list_summaries_for_mesh("mesh_bob_independent")
        .await;
    assert_eq!(bob_still_intact.len(), 1);
    assert_eq!(bob_still_intact[0].host_id.as_deref(), Some(mb_id.as_str()));

    // Opt Mac-A BACK IN -> restored into Alice's mesh cleanly!
    let updated_on = core
        .set_host_mesh_participate(&ma_id, true)
        .expect("re-enable Mac-A");
    assert!(updated_on.mesh_participate);
    core.sync_fleet_connected_hosts(&dev_card.host_id);

    let opted_in = wait_until(Duration::from_secs(8), || {
        let rt = Arc::clone(&dev_rt);
        let mid = alice_mesh_id.clone();
        let ma = ma_id.clone();
        async move {
            rt.connected_hosts
                .list_summaries_for_mesh(&mid)
                .await
                .iter()
                .any(|h| h.host_id.as_deref() == Some(ma.as_str()))
        }
    })
    .await;
    assert!(opted_in, "Mac-A must rejoin Alice's mesh when re-enabled");

    // 3. Cloud Sync canonical `fleet_id` protection: remote canonical fleet_id overrides newer local bootstrap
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

    let _ = tokio::task::spawn_blocking(move || drop(core)).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn scoped_mesh_phase2_token_e2ee_least_privilege_and_instant_revocation() {
    init_test_env();

    let d_dev = new_temp_dir("s4_dev");
    let repo_dir = new_temp_dir("s4_repo");
    init_git_repo(&repo_dir, "S4_TOKEN_WALL");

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

    // Seed one agent in each mesh via master sessions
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

    // Issue Scoped Mesh Tokens for mesh_alice and mesh_bob
    let req_a = Uuid::new_v4();
    let (tok_a_summary, tok_a_secret) = match master_alice
        .request(
            WireMessage::IssueMeshToken {
                request_id: req_a,
                mesh_id: "mesh_alice".into(),
                peer_host_id: "host_alice_peer".into(),
                label: Some("Alice Token".into()),
                allowed_host_ids: Vec::new(),
                ttl_secs: Some(3600),
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::MeshTokenIssued { request_id, .. } if *request_id == req_a),
        )
        .await
        .expect("issue tok_a")
    {
        WireMessage::MeshTokenIssued { token, secret, .. } => (token, secret),
        other => panic!("expected MeshTokenIssued, got {other:?}"),
    };

    let req_b = Uuid::new_v4();
    let (tok_b_summary, tok_b_secret) = match master_bob
        .request(
            WireMessage::IssueMeshToken {
                request_id: req_b,
                mesh_id: "mesh_bob".into(),
                peer_host_id: "host_bob_peer".into(),
                label: Some("Bob Token".into()),
                allowed_host_ids: Vec::new(),
                ttl_secs: Some(3600),
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::MeshTokenIssued { request_id, .. } if *request_id == req_b),
        )
        .await
        .expect("issue tok_b")
    {
        WireMessage::MeshTokenIssued { token, secret, .. } => (token, secret),
        other => panic!("expected MeshTokenIssued, got {other:?}"),
    };

    // Connect with tok_a via BOTH Direct `/ws` AND Noise NK E2EE Relay!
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
    let offer_self = dev_rt
        .build_pairing_offer(vec![format!("ws://{dev_addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    for sess in [&tok_a_direct, &tok_a_relay] {
        expect_rpc_err(
            sess,
            WireMessage::IssueMeshToken {
                request_id: Uuid::new_v4(),
                mesh_id: "mesh_alice".into(),
                peer_host_id: "x".into(),
                label: None,
                allowed_host_ids: Vec::new(),
                ttl_secs: None,
            },
            "mesh_token_forbidden",
        )
        .await;
        expect_rpc_err(
            sess,
            WireMessage::AddConnectedHost {
                request_id: Uuid::new_v4(),
                label: Some("x".into()),
                pairing_uri: offer_self.clone(),
                ssh_alias: None,
                remote_daemon_port: None,
                mesh_id: Some("mesh_alice".into()),
                token_id: None,
            },
            "mesh_token_forbidden",
        )
        .await;
        expect_rpc_err(
            sess,
            WireMessage::SyncMeshMembers {
                request_id: Uuid::new_v4(),
                mesh_id: "mesh_alice".into(),
                members: Vec::new(),
                removed_hosts: HashMap::new(),
            },
            "mesh_token_forbidden",
        )
        .await;
        expect_rpc_err(
            sess,
            WireMessage::UpdateOrchestrationConfig {
                request_id: Uuid::new_v4(),
                config: OrchestrationConfig::default(),
            },
            "mesh_token_forbidden",
        )
        .await;
        expect_rpc_err(
            sess,
            WireMessage::CreateTerminal {
                request_id: Uuid::new_v4(),
                cwd: repo_dir.to_string_lossy().to_string(),
                title: None,
                cols: 80,
                rows: 24,
                slot: None,
            },
            "mesh_token_forbidden",
        )
        .await;
        expect_rpc_err(
            sess,
            WireMessage::ListMeshTokens {
                request_id: Uuid::new_v4(),
                mesh_id: Some("mesh_alice".into()),
            },
            "mesh_token_forbidden",
        )
        .await;
        expect_rpc_err(
            sess,
            WireMessage::ConfigureHostRelay {
                request_id: Uuid::new_v4(),
                relay_url: None,
            },
            "mesh_token_forbidden",
        )
        .await;
    }

    // 2. Cross-Mesh Wall: tok_a ListAgents sees ONLY Alice; cannot create in mesh_bob
    let list_req = Uuid::new_v4();
    let list_reply = tok_a_relay
        .request(
            WireMessage::ListAgents {
                request_id: list_req,
                workspace_id: None,
                include_archived: true,
                include_background: true,
                parent_agent_id: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::AgentsSnapshot { request_id, .. } if *request_id == list_req),
        )
        .await
        .expect("ListAgents via tok_a relay");
    match list_reply {
        WireMessage::AgentsSnapshot { agents, .. } => {
            assert!(agents.iter().any(|a| a.agent_id == alice_ag.agent_id));
            assert!(
                !agents.iter().any(|a| a.agent_id == bob_ag.agent_id),
                "tok_a MUST NOT see bob_ag"
            );
        }
        other => panic!("expected AgentsSnapshot, got {other:?}"),
    }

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
    let cross_rev_req = Uuid::new_v4();
    let cross_rev_ack = master_alice
        .request(
            WireMessage::RevokeMeshToken {
                request_id: cross_rev_req,
                token_id: Some(tok_b_summary.token_id.clone()),
                mesh_id: None,
                peer_host_id: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::Ack { request_id } if *request_id == cross_rev_req),
        )
        .await
        .expect("cross-mesh RevokeMeshToken ack");
    assert!(matches!(cross_rev_ack, WireMessage::Ack { .. }));
    assert!(
        dev_rt
            .store
            .list_active_mesh_tokens(chrono::Utc::now())
            .expect("list tokens")
            .iter()
            .any(|t| t.token_id == tok_b_summary.token_id && t.revoked_at.is_none()),
        "master_alice omitting mesh_id MUST NOT revoke Bob's token!"
    );

    // 3. Zero cross-mesh broadcasts: drain both tok_a Direct & Relay subscribers while creating Bob agent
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

    // 4. Instant Disconnect on RevokeMeshToken (Direct + Relay tok_a close; tok_b stays alive!)
    let rev_req = Uuid::new_v4();
    let _ = master_alice
        .request(
            WireMessage::RevokeMeshToken {
                request_id: rev_req,
                token_id: Some(tok_a_summary.token_id.clone()),
                mesh_id: Some("mesh_alice".into()),
                peer_host_id: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::Ack { request_id } if *request_id == rev_req),
        )
        .await
        .expect("revoke tok_a");

    let wait_disconnected = |mut rx: tokio::sync::broadcast::Receiver<ClientInboundEvent>| async move {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(6);
        while tokio::time::Instant::now() < deadline {
            match tokio::time::timeout(Duration::from_secs(1), rx.recv()).await {
                Ok(Ok(ClientInboundEvent::Disconnected))
                | Ok(Err(tokio::sync::broadcast::error::RecvError::Closed)) => return true,
                Ok(Ok(_)) => continue,
                Ok(Err(tokio::sync::broadcast::error::RecvError::Lagged(_))) => continue,
                Err(_) => continue,
            }
        }
        false
    };

    assert!(
        wait_disconnected(sub_a_direct).await,
        "revoking tok_a MUST immediately disconnect live Direct WS session"
    );
    assert!(
        wait_disconnected(sub_a_relay).await,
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
    let mut sub_master_bob = master_bob.subscribe();
    let _new_secret = dev_rt
        .rotate_pairing_secret()
        .expect("rotate master secret");
    let mut master_closed = false;
    let m_deadline = tokio::time::Instant::now() + Duration::from_secs(6);
    while tokio::time::Instant::now() < m_deadline {
        match tokio::time::timeout(Duration::from_millis(250), sub_master_bob.recv()).await {
            Ok(Ok(ClientInboundEvent::Disconnected))
            | Ok(Err(tokio::sync::broadcast::error::RecvError::Closed)) => {
                master_closed = true;
                break;
            }
            _ => {}
        }
    }
    assert!(
        master_closed,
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
    init_test_env();

    let d_dev = new_temp_dir("s5_dev");
    let d_ma = new_temp_dir("s5_ma");
    let d_mb = new_temp_dir("s5_mb");
    let repo_dir = new_temp_dir("s5_repo");
    init_git_repo(&repo_dir, "S5_FAIL_CLOSED");

    let (dev_addr, dev_rt) = spawn_embedded_daemon(d_dev.to_path_buf(), None)
        .await
        .expect("spawn dev");
    let (ma_addr, ma_rt) = spawn_embedded_daemon(d_ma.to_path_buf(), None)
        .await
        .expect("spawn ma");
    let (mb_addr, mb_rt) = spawn_embedded_daemon(d_mb.to_path_buf(), None)
        .await
        .expect("spawn mb");

    // Register 2 distinct meshes on Devbox -> unscoped RPCs must FAIL CLOSED with `mesh_id_required`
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
    let uri_ma = ma_rt
        .build_pairing_offer(vec![format!("ws://{ma_addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    expect_rpc_err(
        &unscoped,
        WireMessage::AddConnectedHost {
            request_id: Uuid::new_v4(),
            label: Some("FailClosed".into()),
            pairing_uri: uri_ma,
            ssh_alias: None,
            remote_daemon_port: None,
            mesh_id: None,
            token_id: None,
        },
        "mesh_id_required",
    )
    .await;

    // Schedule mesh_scope propagation + cross-mesh ExistingAgent block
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

    // Alice trying to attach a schedule to Bob's ExistingAgent MUST be blocked!
    let cross_sched_msg = expect_rpc_err(
        &alice_master,
        WireMessage::CreateSchedule {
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
        },
        "create_schedule_failed",
    )
    .await;
    assert!(
        cross_sched_msg.contains("mesh_scope violation"),
        "expected mesh_scope violation, got: {cross_sched_msg}"
    );

    // Alice creating a NewAgent schedule persists mesh_scope and propagates it on RunScheduleOnce!
    let sched_req = Uuid::new_v4();
    let sched = match alice_master
        .request(
            WireMessage::CreateSchedule {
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
            },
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
    init_test_env();

    let d_dev = new_temp_dir("s6_dev");
    let d_a1 = new_temp_dir("s6_a1");
    let d_a2 = new_temp_dir("s6_a2");
    let d_b1 = new_temp_dir("s6_b1");
    let d_b2 = new_temp_dir("s6_b2");
    let d_c1 = new_temp_dir("s6_c1");
    let repo_dir = new_temp_dir("s6_repo");
    init_git_repo(&repo_dir, "CHAOS_REPO");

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

    // Concurrent sync + token churn + router/MCP query storms across all 3 meshes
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

    // Read/discovery storm checking strict non-leakage on EVERY iteration!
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
                let res = orbit_daemon::tools::execute_tool(
                    &rt,
                    Some(&agent_id),
                    "orbit_control",
                    json!({"action": "list_hosts"}),
                )
                .await;
                assert!(!res.is_error, "chaos list_hosts error: {}", res.text);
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

    // Token mint / Direct + Relay auth / revoke churn
    {
        let rt = Arc::clone(&dev_rt);
        let relay = relay_url.clone();
        let sec = dev_secret.clone();
        let repo_c = repo_dir.to_path_buf();
        handles.push(tokio::spawn(async move {
            let master_c = connect_direct_scoped(&rt, dev_addr, &sec, Some("mesh_alice")).await;
            for i in 0..5 {
                let req_tok = Uuid::new_v4();
                let (tok_info, tok_sec) = match master_c
                    .request(
                        WireMessage::IssueMeshToken {
                            request_id: req_tok,
                            mesh_id: "mesh_alice".into(),
                            peer_host_id: format!("chaos_peer_{i}"),
                            label: Some(format!("ChaosTok-{i}")),
                            allowed_host_ids: Vec::new(),
                            ttl_secs: Some(600),
                        },
                        Duration::from_secs(5),
                        |w| matches!(w, WireMessage::MeshTokenIssued { request_id, .. } if *request_id == req_tok),
                    )
                    .await
                    .expect("issue chaos token")
                {
                    WireMessage::MeshTokenIssued { token, secret, .. } => (token, secret),
                    other => panic!("expected MeshTokenIssued, got {other:?}"),
                };

                let s_dir = connect_direct_scoped(&rt, dev_addr, &tok_sec, Some("mesh_alice")).await;
                let s_rel = if i % 2 == 0 {
                    Some(connect_relay_scoped(&rt, &relay, &tok_sec, Some("mesh_alice")).await)
                } else {
                    None
                };
                // Cross-mesh must ALWAYS fail under chaos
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

                let req_rev = Uuid::new_v4();
                let _ = master_c
                    .request(
                        WireMessage::RevokeMeshToken {
                            request_id: req_rev,
                            token_id: Some(tok_info.token_id),
                            mesh_id: Some("mesh_alice".into()),
                            peer_host_id: None,
                        },
                        Duration::from_secs(5),
                        |w| matches!(w, WireMessage::Ack { request_id } if *request_id == req_rev),
                    )
                    .await
                    .expect("revoke chaos token");
                drop((s_dir, s_rel));
            }
            drop(master_c);
        }));
    }

    for h in handles {
        h.await.expect("chaos worker must not panic");
    }

    // Final authoritative LWW sync -> deterministic convergence across all 3 meshes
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

    let converged_a: HashSet<String> = dev_rt
        .connected_hosts
        .list_summaries_for_mesh("mesh_alice")
        .await
        .into_iter()
        .filter_map(|s| s.host_id)
        .collect();
    let converged_b: HashSet<String> = dev_rt
        .connected_hosts
        .list_summaries_for_mesh("mesh_bob")
        .await
        .into_iter()
        .filter_map(|s| s.host_id)
        .collect();
    let converged_c: HashSet<String> = dev_rt
        .connected_hosts
        .list_summaries_for_mesh("mesh_carol")
        .await
        .into_iter()
        .filter_map(|s| s.host_id)
        .collect();

    assert_eq!(converged_a, a_ids);
    assert_eq!(
        converged_b,
        HashSet::from([b1_rt.host_info.host_id.clone()])
    );
    assert_eq!(converged_c, c_ids);

    drop(master);
    relay_handle.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scoped_mesh_legacy_default_compat_mcp_mesh_id_and_thread_adoption() {
    init_test_env();

    let d_dev = new_temp_dir("s7_dev");
    let d_leg = new_temp_dir("s7_leg");
    let d_alice = new_temp_dir("s7_alice");
    let d_bob = new_temp_dir("s7_bob");
    let repo_root = new_temp_dir("s7_repos");
    let repo_dev = repo_root.join("s7-dev");
    let repo_leg = repo_root.join("legacy-default-proj");
    let repo_alice = repo_root.join("alice-fleet-proj");
    let repo_bob = repo_root.join("bob-fleet-proj");
    init_git_repo(&repo_dev, "S7_DEV");
    init_git_repo(&repo_leg, "S7_LEGACY_DEFAULT");
    init_git_repo(&repo_alice, "S7_ALICE");
    init_git_repo(&repo_bob, "S7_BOB");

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

    // Seed one agent on leg_rt so remote orbit_agent(list) returns real remote state too
    let leg_secret = leg_rt.active_pairing_secret().expect("leg secret");
    let leg_client = connect_direct_scoped(&leg_rt, leg_addr, &leg_secret, None).await;
    let leg_remote_ag =
        create_scoped_agent_via_wire(&leg_client, &repo_leg, "Legacy Remote Agent", None, None)
            .await
            .expect("create leg remote agent");
    drop(leg_client);

    // Seed 3 meshes on dev_rt: legacy `"default"` + isolated `"fleet_alice"` + `"fleet_bob"`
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

    let all_online = wait_until(Duration::from_secs(12), || async {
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
    .await;
    assert!(
        all_online,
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

    let leg_hosts = orbit_daemon::tools::execute_tool(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_control",
        json!({"action": "list_hosts"}),
    )
    .await;
    assert!(
        !leg_hosts.is_error,
        "legacy list_hosts must succeed alongside fleet_* meshes: {}",
        leg_hosts.text
    );
    let leg_hosts_json: serde_json::Value =
        serde_json::from_str(&leg_hosts.text).expect("parse list_hosts json");
    assert_eq!(leg_hosts_json["mesh_id"], "default");
    assert!(leg_hosts.text.contains(&leg_id));
    assert!(!leg_hosts.text.contains(&alice_id));
    assert!(!leg_hosts.text.contains(&bob_id));

    let leg_proj_all = orbit_daemon::tools::execute_tool(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_control",
        json!({"action": "list_projects", "host_id": "all"}),
    )
    .await;
    assert!(
        !leg_proj_all.is_error,
        "legacy list_projects(all) must succeed: {}",
        leg_proj_all.text
    );
    assert!(leg_proj_all.text.contains("legacy-default-proj"));
    assert!(!leg_proj_all.text.contains("alice-fleet-proj"));
    assert!(!leg_proj_all.text.contains("bob-fleet-proj"));

    let leg_proj_explicit = orbit_daemon::tools::execute_tool(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_control",
        json!({"action": "list_projects", "host_id": leg_id}),
    )
    .await;
    assert!(
        !leg_proj_explicit.is_error,
        "legacy list_projects(leg_id) must succeed: {}",
        leg_proj_explicit.text
    );
    assert!(leg_proj_explicit.text.contains("legacy-default-proj"));

    let leg_agents = orbit_daemon::tools::execute_tool(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_agent",
        json!({"action": "list", "host_id": leg_id}),
    )
    .await;
    assert!(
        !leg_agents.is_error,
        "legacy orbit_agent(list) must succeed: {}",
        leg_agents.text
    );
    assert!(leg_agents.text.contains(&leg_remote_ag.agent_id));

    let leg_workspaces = orbit_daemon::tools::execute_tool(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_workspace",
        json!({"action": "list", "host_id": leg_id}),
    )
    .await;
    assert!(
        !leg_workspaces.is_error,
        "legacy orbit_workspace(list) must succeed: {}",
        leg_workspaces.text
    );
    assert!(leg_workspaces.text.contains("legacy-default-proj"));

    // 2. Unscoped caller with explicit MCP `mesh_id: "fleet_alice"` routes & propagates scope
    let explicit_hosts = orbit_daemon::tools::execute_tool(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_control",
        json!({"action": "list_hosts", "mesh_id": "fleet_alice"}),
    )
    .await;
    assert!(
        !explicit_hosts.is_error,
        "explicit mesh_id list_hosts must succeed: {}",
        explicit_hosts.text
    );
    let explicit_hosts_json: serde_json::Value =
        serde_json::from_str(&explicit_hosts.text).expect("parse explicit list_hosts");
    assert_eq!(explicit_hosts_json["mesh_id"], "fleet_alice");
    assert!(explicit_hosts.text.contains(&alice_id));
    assert!(!explicit_hosts.text.contains(&leg_id));
    assert!(!explicit_hosts.text.contains(&bob_id));

    let spawned_child_res = orbit_daemon::tools::execute_tool(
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
    assert!(
        !spawned_child_res.is_error,
        "create_agent with explicit mesh_id failed: {}",
        spawned_child_res.text
    );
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
        assert!(
            esc_res.is_error,
            "alice_ag must NOT access `{forbidden_mesh}`: {}",
            esc_res.text
        );
        assert!(
            esc_res.text.contains("mesh_scope_forbidden"),
            "expected mesh_scope_forbidden for `{forbidden_mesh}`, got: {}",
            esc_res.text
        );
    }

    // 4. Removing `"default"` restores fail-closed multi-mesh rejection when `mesh_id` omitted
    let default_rows = dev_rt
        .connected_hosts
        .list_summaries_for_mesh("default")
        .await;
    for row in default_rows {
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
    assert!(
        ambig_res.is_error,
        "pure multi-user without default must fail closed when mesh_id is omitted"
    );
    assert!(
        ambig_res.text.contains("multiple isolated meshes"),
        "expected multiple isolated meshes error, got: {}",
        ambig_res.text
    );

    let recover_res = orbit_daemon::tools::execute_tool(
        &dev_rt,
        Some(&legacy_ag.agent_id),
        "orbit_control",
        json!({"action": "list_hosts", "mesh_id": "fleet_alice"}),
    )
    .await;
    assert!(
        !recover_res.is_error,
        "explicit mesh_id recovers multi-mesh routing: {}",
        recover_res.text
    );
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
    let req_empty = Uuid::new_v4();
    let ack_empty = empty_mesh_client
        .request(
            WireMessage::SendPrompt {
                request_id: req_empty,
                agent_id: adopt_ag.agent_id.clone(),
                prompt: "[MOCK:QUICK]".into(),
                display_prompt: None,
                badges: Vec::new(),
                active_turn_behavior: orbit_protocol::ActiveTurnBehavior::Queue,
                message_id: None,
                caller_agent_id: None,
                caller_host_id: None,
                caller_title: None,
                notify_on_finish: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::Ack { request_id } if *request_id == req_empty),
        )
        .await
        .expect("send prompt from fleet_empty");
    assert!(matches!(ack_empty, WireMessage::Ack { .. }));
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
    let req_alice = Uuid::new_v4();
    let ack_alice = alice_client
        .request(
            WireMessage::SendPrompt {
                request_id: req_alice,
                agent_id: adopt_ag.agent_id.clone(),
                prompt: "[MOCK:QUICK]".into(),
                display_prompt: None,
                badges: Vec::new(),
                active_turn_behavior: orbit_protocol::ActiveTurnBehavior::Queue,
                message_id: None,
                caller_agent_id: None,
                caller_host_id: None,
                caller_title: None,
                notify_on_finish: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::Ack { request_id } if *request_id == req_alice),
        )
        .await
        .expect("send prompt from fleet_alice");
    assert!(matches!(ack_alice, WireMessage::Ack { .. }));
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
