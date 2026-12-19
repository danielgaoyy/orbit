#![cfg(unix)]
//! Comprehensive 15-scenario End-to-End Orchestration Integration Test Suite.
//!
//! Uses a deterministic Python3 mock Claude Code stream-json provider (injected via safe
//! `orbit_providers::set_provider_executable_override`) that speaks the exact Claude control
//! protocol and makes REAL HTTP JSON-RPC 2.0 requests to Orbit Daemon's `/mcp/agents` endpoint.

mod common;

use std::path::PathBuf;
use std::time::Duration;

use chrono::Utc;
use common::{
    add_peer_and_wait_online, assert_wait, assert_wait_sync, connect_direct_daemon,
    create_agent_rpc_result, create_workspace_rpc_result, default_create_agent_request,
    default_create_workspace_request, drop_core, ensure_mock_antigravity_installed,
    ensure_mock_claude_installed, ensure_mock_codex_installed, exec_create_agent_tool,
    exec_tool_ok, init_git_repo, member_spec_direct, new_temp_dir, open_and_connect_core,
    spawn_daemon_with_uri, start_relay_with_daemon, wait_until_sync,
};
use orbit_client_core::HostSessionHandle;
use orbit_client_core::app_core::OrbitAppCore;
use orbit_daemon::spawn_embedded_daemon;
use orbit_protocol::{
    AgentMessageKind, AgentProfile, AgentStatus, ConnectedHostStatus, McpToolPolicy, ProviderKind,
    ScheduleNewAgentConfig, ScheduleRunStatus, ScheduleTarget, SessionMode, TimelinePayload,
    WireMessage, WorkspaceIsolation, WorktreeCreateMode,
};
use serde_json::{Value, json};
use uuid::Uuid;

async fn create_agent_rpc(
    client: &HostSessionHandle,
    cwd: &str,
    prompt: &str,
    mode: SessionMode,
    profile_id: Option<String>,
    parent_agent_id: Option<String>,
    worktree: bool,
) -> orbit_protocol::AgentSummary {
    let mut req = default_create_agent_request(cwd, ProviderKind::ClaudeCode, prompt);
    req.mode = mode;
    req.profile_id = profile_id;
    req.parent_agent_id = parent_agent_id;
    req.worktree = worktree;
    create_agent_rpc_result(client, req, Duration::from_secs(20))
        .await
        .expect("create_agent rpc")
}

// ============================================================================
// Scenario 1: Single-host delegation -> worktree -> auto finish wakeup + provider subagent
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_01_single_host_delegation_worktree_and_auto_finish_wakeup() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("s1_home");
    let repo = new_temp_dir("s1_repo");
    init_git_repo(&repo);

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let client = connect_direct_daemon(addr, &runtime).await;

    let now = Utc::now();
    runtime
        .store
        .upsert_profile(&AgentProfile {
            profile_id: "prof_worker".into(),
            name: "Specialist Worker".into(),
            provider: ProviderKind::ClaudeCode,
            acp_agent_id: None,
            model: Some("mock-claude".into()),
            effort: None,
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
            when_to_use: "Use for isolated worktree implementation".into(),
            system_prompt_append: Some("Be concise.".into()),
            mcp_policy: McpToolPolicy::default(),
            created_at: now,
            updated_at: now,
        })
        .expect("upsert profile");

    let prompt = format!(
        "[MOCK:DELEGATE_WORKTREE] [MOCK:TASK_SUBAGENT] PROFILE_ID=prof_worker REPO={}",
        repo.display()
    );
    let parent = create_agent_rpc(
        &client,
        &repo.to_string_lossy(),
        &prompt,
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;

    assert_wait_sync(
        Duration::from_secs(20),
        || {
            let Ok((events, _)) = runtime.store.fetch_timeline_since(&parent.agent_id, 0, 500)
            else {
                return false;
            };
            let has_finish_msg = events.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AgentMessage {
                        kind: AgentMessageKind::FinishNotification,
                        text,
                        ..
                    } if text.contains("WROTE=wt_proof.txt")
                )
            });
            let parent_idle = runtime
                .store
                .get_agent(&parent.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Idle));
            has_finish_msg && parent_idle
        },
        "Parent must automatically wake up with child finish report",
    )
    .await;

    assert!(
        !repo.join("wt_proof.txt").exists(),
        "Source repo must remain untouched when child edits worktree"
    );
    let children = runtime
        .store
        .list_agents_filtered(None, true, true, Some(&parent.agent_id))
        .expect("list children");
    assert_eq!(children.len(), 1);
    let child_cwd = PathBuf::from(&children[0].cwd);
    assert!(child_cwd.join("wt_proof.txt").is_file());
    assert_eq!(
        std::fs::read_to_string(child_cwd.join("wt_proof.txt")).expect("read artifact"),
        "delegated-ok"
    );

    let native_subs = runtime
        .store
        .list_provider_subagents(&parent.agent_id)
        .expect("list provider subagents");
    assert!(
        native_subs.iter().any(|s| s.subagent_id == "task_sub_1"),
        "Native provider subagent task_sub_1 should be tracked"
    );
}

// ============================================================================
// Scenario 2: Permission checkpoint forwarding -> parent resolves -> continued watch -> finish
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_02_permission_checkpoint_forwarding_and_continued_watch() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("s2_home");
    let repo = new_temp_dir("s2_repo");
    init_git_repo(&repo);

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let client = connect_direct_daemon(addr, &runtime).await;

    let now = Utc::now();
    runtime
        .store
        .upsert_profile(&AgentProfile {
            profile_id: "prof_perm".into(),
            name: "Default Perm Worker".into(),
            provider: ProviderKind::ClaudeCode,
            acp_agent_id: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            when_to_use: "Needs approval".into(),
            system_prompt_append: None,
            mcp_policy: McpToolPolicy::default(),
            created_at: now,
            updated_at: now,
        })
        .expect("upsert profile");

    let prompt = format!(
        "[MOCK:DELEGATE_WORKTREE] [MOCK:CHILD_NEEDS_PERM] PROFILE_ID=prof_perm REPO={}",
        repo.display()
    );
    let parent = create_agent_rpc(
        &client,
        &repo.to_string_lossy(),
        &prompt,
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;

    assert_wait_sync(
        Duration::from_secs(25),
        || {
            let Ok((events, _)) = runtime.store.fetch_timeline_since(&parent.agent_id, 0, 500)
            else {
                return false;
            };
            let saw_checkpoint = events.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AgentMessage {
                        permission_context: Some(_),
                        ..
                    }
                )
            });
            let saw_final_finish = events.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AgentMessage {
                        kind: AgentMessageKind::FinishNotification,
                        permission_context: None,
                        text,
                        ..
                    } if text.contains("PERM_DECISION=allow")
                )
            });
            saw_checkpoint && saw_final_finish
        },
        "Parent must receive permission checkpoint, approve child via MCP, and then receive final finish wakeup",
    )
    .await;
}

// ============================================================================
// Scenario 3: 2s Quiet-Window Coalescing (send_agent_prompt + finish => 1 parent wakeup)
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_03_quiet_window_coalescing_single_parent_wakeup() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("s3_home");
    let repo = new_temp_dir("s3_repo");
    init_git_repo(&repo);

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let client = connect_direct_daemon(addr, &runtime).await;

    let parent = create_agent_rpc(
        &client,
        &repo.to_string_lossy(),
        "[MOCK:DELEGATE_COALESCE]",
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;

    assert_wait_sync(
        Duration::from_secs(20),
        || {
            let Ok((events, _)) = runtime.store.fetch_timeline_since(&parent.agent_id, 0, 500)
            else {
                return false;
            };
            let has_pre = events.iter().any(|e| {
                matches!(&e.payload, TimelinePayload::AgentMessage { text, .. } if text.contains("PRE_FINISH_REPORT"))
            });
            let has_fin = events.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AgentMessage {
                        kind: AgentMessageKind::FinishNotification,
                        text,
                        ..
                    } if text.contains("FINAL_CHILD_SUMMARY")
                )
            });
            let assistant_turns = events
                .iter()
                .filter(|e| matches!(&e.payload, TimelinePayload::AssistantMessage { streaming: false, .. }))
                .count();
            has_pre && has_fin && assistant_turns == 2
        },
        "Child direct message + immediate finish within 2s must coalesce into exactly 1 parent wakeup turn",
    )
    .await;
}

// ============================================================================
// Scenario 4: Soft archive + cascade same-ws child + detached & cross-ws survival + unarchive
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_04_soft_archive_cascade_detach_and_unarchive() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("s4_home");
    let repo = new_temp_dir("s4_repo");
    init_git_repo(&repo);

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let client = connect_direct_daemon(addr, &runtime).await;

    let repo_s = repo.to_string_lossy().to_string();
    let parent = create_agent_rpc(
        &client,
        &repo_s,
        "[MOCK:ECHO] parent",
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;
    let child_same_ws = create_agent_rpc(
        &client,
        &repo_s,
        "[MOCK:ECHO] child-same",
        SessionMode::AcceptEdits,
        None,
        Some(parent.agent_id.clone()),
        false,
    )
    .await;
    let child_detached = create_agent_rpc(
        &client,
        &repo_s,
        "[MOCK:ECHO] child-detached",
        SessionMode::AcceptEdits,
        None,
        Some(parent.agent_id.clone()),
        false,
    )
    .await;
    let child_other_ws = create_agent_rpc(
        &client,
        &repo_s,
        "[MOCK:ECHO] child-wt",
        SessionMode::AcceptEdits,
        None,
        Some(parent.agent_id.clone()),
        true,
    )
    .await;

    runtime
        .orchestrator
        .detach_agent(&child_detached.agent_id)
        .await
        .expect("detach");
    runtime
        .orchestrator
        .archive_agent(&parent.agent_id)
        .await
        .expect("archive parent");

    let is_archived = |id: &str| {
        runtime
            .store
            .get_agent(id)
            .expect("get")
            .expect("some")
            .archived_at
            .is_some()
    };
    assert!(is_archived(&parent.agent_id));
    assert!(
        is_archived(&child_same_ws.agent_id),
        "Same-workspace child must cascade-archive with parent"
    );
    assert!(
        !is_archived(&child_detached.agent_id),
        "Detached child must NOT be archived when parent archives"
    );
    assert!(
        !is_archived(&child_other_ws.agent_id),
        "Child in its own worktree workspace must NOT cascade-archive"
    );

    let restored = runtime
        .orchestrator
        .unarchive_agent(&parent.agent_id)
        .await
        .expect("unarchive");
    assert!(restored.archived_at.is_none());
}

// ============================================================================
// Scenario 5: Daemon restart + surviving Agent Shim reattach + durable finish_subscriptions
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_05_daemon_restart_shim_reattach_and_durable_finish_subscription() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("s5_home");
    let repo = new_temp_dir("s5_repo");
    init_git_repo(&repo);
    let repo_s = repo.to_string_lossy().to_string();

    let (addr1, rt1) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("daemon 1");
    let client1 = connect_direct_daemon(addr1, &rt1).await;

    let parent = create_agent_rpc(
        &client1,
        &repo_s,
        "[MOCK:ECHO] parent-ready",
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;
    assert!(
        wait_until_sync(Duration::from_secs(10), || {
            rt1.store
                .get_agent(&parent.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Idle))
        })
        .await
    );

    let child = create_agent_rpc(
        &client1,
        &repo_s,
        "[MOCK:SLEEP=2.5] surviving-child-ok",
        SessionMode::AcceptEdits,
        None,
        Some(parent.agent_id.clone()),
        false,
    )
    .await;

    rt1.finish_subs
        .register(parent.agent_id.clone(), child.agent_id.clone(), None, true)
        .await
        .expect("register durable sub");
    assert_eq!(
        rt1.store.list_finish_subscriptions().expect("subs").len(),
        1
    );

    drop(client1);
    drop(rt1);
    tokio::time::sleep(Duration::from_millis(300)).await;

    let (_addr2, rt2) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("daemon 2");

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            rt2.store
                .fetch_timeline_since(&parent.agent_id, 0, 500)
                .ok()
                .is_some_and(|(events, _)| {
                    events.iter().any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AgentMessage {
                                kind: AgentMessageKind::FinishNotification,
                                text,
                                ..
                            } if text.contains("SLEPT=2.5")
                        )
                    })
                })
        },
        "Daemon 2 must reattach surviving shim and deliver durable finish notification to parent",
    )
    .await;
}

// ============================================================================
// Scenario 6: Idle Runtime Cleanup veto (active heartbeat) + collection + transparent resume
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_06_idle_runtime_cleanup_veto_and_transparent_resume() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("s6_home");
    let repo = new_temp_dir("s6_repo");
    init_git_repo(&repo);

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("daemon");
    {
        let mut cfg = runtime.orch_config.write().await;
        cfg.idle_cleanup_enabled = true;
        // Keep real-time idle timeout well above test setup latency so the background
        // cleanup ticker cannot race before `sweep_once(future_now)` runs.
        cfg.idle_timeout_secs = 10;
    }

    let client = connect_direct_daemon(addr, &runtime).await;
    let agent = create_agent_rpc(
        &client,
        &repo.to_string_lossy(),
        "[MOCK:ECHO] initial-turn",
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;
    assert!(
        wait_until_sync(Duration::from_secs(10), || {
            runtime
                .store
                .get_agent(&agent.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Idle))
                && runtime
                    .store
                    .get_persistence_ref(&agent.agent_id)
                    .ok()
                    .flatten()
                    .is_some()
                && runtime
                    .store
                    .fetch_timeline_since(&agent.agent_id, 0, 50)
                    .ok()
                    .is_some_and(|(events, _)| {
                        events.iter().any(|e| {
                            matches!(
                                &e.payload,
                                TimelinePayload::AssistantMessage { text, .. }
                                    if text.contains("initial-turn")
                            )
                        })
                    })
        })
        .await
    );

    let hb = runtime
        .scheduler
        .create_schedule(
            "Keep-alive HB".into(),
            "5m",
            None,
            "ping".into(),
            ScheduleTarget::ExistingAgent {
                agent_id: agent.agent_id.clone(),
            },
            None,
            None,
            None,
        )
        .expect("create hb");

    let future_now = Utc::now() + chrono::Duration::seconds(30);
    assert!(
        runtime.idle_cleanup.sweep_once(future_now).await.is_empty(),
        "Idle cleanup must veto agents with an active heartbeat"
    );

    runtime
        .scheduler
        .delete_schedule(&hb.schedule_id)
        .expect("delete hb");
    assert_eq!(
        runtime.idle_cleanup.sweep_once(future_now).await,
        vec![agent.agent_id.clone()]
    );
    assert!(
        !runtime
            .orchestrator
            .list_live_agent_ids()
            .await
            .contains(&agent.agent_id)
    );

    runtime
        .orchestrator
        .send_prompt(&agent.agent_id, "[MOCK:RESUMED_CHECK]".into())
        .await
        .expect("resume send");

    assert_wait_sync(
        Duration::from_secs(10),
        || {
            runtime.store.fetch_timeline_since(&agent.agent_id, 0, 200).ok().is_some_and(|(events, _)| {
                events.iter().any(|e| {
                    matches!(&e.payload, TimelinePayload::AssistantMessage { text, .. } if text.contains("RESUMED=True"))
                })
            })
        },
        "Collected idle agent must transparently resume with --resume",
    )
    .await;
}

// ============================================================================
// Scenario 7: Worktree lifecycle (.worktreeinclude, setup, service + *.localhost proxy, teardown)
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_07_worktree_lifecycle_includes_setup_service_proxy_and_teardown() {
    let home = new_temp_dir("s7_home");
    let repo = new_temp_dir("s7_repo");
    init_git_repo(&repo);

    std::fs::write(repo.join(".env.local"), "SECRET_KEY=orbit_123\n").expect("write env");
    std::fs::write(repo.join(".worktreeinclude"), ".env.local\n").expect("write include");

    let teardown_marker = home.join("teardown_ran.txt");
    let orbit_json = json!({
        "worktree": {
            "setup": "echo setup-ok > .setup_done",
            "teardown": format!("echo torn-down > {}", teardown_marker.display())
        },
        "scripts": {
            "web": {
                "command": "python3 -c \"import http.server, os; s=http.server.HTTPServer(('127.0.0.1', int(os.environ['PORT'])), http.server.SimpleHTTPRequestHandler); s.serve_forever()\"",
                "type": "service"
            }
        }
    });
    std::fs::write(
        repo.join("orbit.json"),
        serde_json::to_string_pretty(&orbit_json).expect("json"),
    )
    .expect("write orbit.json");

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("daemon");

    let ws = runtime
        .orchestrator
        .create_workspace_v2(orbit_daemon::manager::CreateWorkspaceSpec {
            source_cwd: repo.to_string_lossy().to_string(),
            title: Some("Proxy Test WT".into()),
            worktree_branch: Some("feat/proxy-test".into()),
            base_ref: None,
            isolation: WorkspaceIsolation::Worktree,
            worktree_mode: WorktreeCreateMode::BranchOff,
            pr_number: None,
            parent_workspace_id: None,
            background: false,
            mission_goal: None,
            project_root: None,
            allow_reuse_existing: false,
            is_curated: true,
        })
        .await
        .expect("create worktree");

    let wt_path = PathBuf::from(&ws.cwd);
    assert!(
        wt_path.join(".env.local").is_file(),
        ".worktreeinclude must copy .env.local"
    );
    assert_wait_sync(
        Duration::from_secs(10),
        || wt_path.join(".setup_done").is_file(),
        "worktree.setup hook must run automatically",
    )
    .await;

    let script_info = runtime
        .orchestrator
        .start_workspace_script(&ws.workspace_id, "web")
        .await
        .expect("start service script");
    let proxy_url = script_info.proxy_url.expect("proxy url");
    let proxy_host = proxy_url
        .trim_start_matches("http://")
        .split('/')
        .next()
        .expect("proxy host")
        .to_string();

    let http_client = reqwest::Client::new();
    assert_wait(
        Duration::from_secs(10),
        || {
            let c = http_client.clone();
            let h = proxy_host.clone();
            async move {
                let Ok(resp) = c
                    .get(format!("http://127.0.0.1:{}/README.md", addr.port()))
                    .header("Host", h)
                    .send()
                    .await
                else {
                    return false;
                };
                resp.status().is_success()
                    && resp
                        .text()
                        .await
                        .is_ok_and(|t| t.contains("Orbit E2E Repo"))
            }
        },
        "Daemon *.localhost reverse proxy must forward HTTP traffic to running service",
    )
    .await;

    runtime
        .orchestrator
        .archive_workspace(&ws.workspace_id)
        .await
        .expect("archive worktree");
    assert!(
        teardown_marker.is_file(),
        "worktree.teardown hook must execute on archive"
    );
    assert!(
        !wt_path.exists(),
        "worktree directory must be removed after final archive"
    );
}

// ============================================================================
// Scenario 8: Cron Schedules (`auto_archive`) + Heartbeat busy-skip & idle wakeup
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_08_cron_schedules_auto_archive_and_heartbeat_busy_skip() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("s8_home");
    let repo = new_temp_dir("s8_repo");
    init_git_repo(&repo);

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("daemon");
    let client = connect_direct_daemon(addr, &runtime).await;

    let sched = runtime
        .scheduler
        .create_schedule(
            "Nightly Check".into(),
            "daily 09:00",
            None,
            "[MOCK:ECHO] nightly-ok".into(),
            ScheduleTarget::NewAgent(ScheduleNewAgentConfig {
                cwd: repo.to_string_lossy().to_string(),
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
                archive_on_finish: true,
                background: true,
            }),
            None,
            None,
            None,
        )
        .expect("create schedule");

    let run = runtime
        .scheduler
        .run_once(&sched.schedule_id)
        .await
        .expect("run_once");
    let run_agent_id = run.agent_id.expect("run spawned agent");

    assert_wait_sync(
        Duration::from_secs(12),
        || {
            let ag = runtime.store.get_agent(&run_agent_id).ok().flatten();
            let runs = runtime
                .store
                .list_schedule_runs(&sched.schedule_id, 10)
                .unwrap_or_default();
            ag.is_some_and(|a| a.archived_at.is_some())
                && runs
                    .iter()
                    .any(|r| r.run_id == run.run_id && r.status == ScheduleRunStatus::Succeeded)
        },
        "Cron run agent must record Succeeded and auto-archive on finish",
    )
    .await;

    let busy_agent = create_agent_rpc(
        &client,
        &repo.to_string_lossy(),
        "[MOCK:SLEEP=2.0] busy-turn",
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;
    assert!(
        wait_until_sync(Duration::from_secs(5), || {
            runtime
                .store
                .get_agent(&busy_agent.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Running { .. }))
        })
        .await
    );

    let hb = runtime
        .scheduler
        .create_schedule(
            "Monitor HB".into(),
            "5m",
            None,
            "[MOCK:ECHO] heartbeat-ping".into(),
            ScheduleTarget::ExistingAgent {
                agent_id: busy_agent.agent_id.clone(),
            },
            None,
            None,
            None,
        )
        .expect("create hb");

    let skipped = runtime
        .scheduler
        .run_once(&hb.schedule_id)
        .await
        .expect("hb while busy");
    assert_eq!(skipped.status, ScheduleRunStatus::Skipped);

    assert!(
        wait_until_sync(Duration::from_secs(10), || {
            runtime
                .store
                .get_agent(&busy_agent.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Idle))
        })
        .await
    );
    let delivered = runtime
        .scheduler
        .run_once(&hb.schedule_id)
        .await
        .expect("hb while idle");
    assert_eq!(delivered.status, ScheduleRunStatus::Succeeded);

    assert_wait_sync(
        Duration::from_secs(10),
        || {
            runtime
                .store
                .fetch_timeline_since(&busy_agent.agent_id, 0, 200)
                .ok()
                .is_some_and(|(events, _)| {
                    events.iter().any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AgentMessage {
                                kind: AgentMessageKind::Heartbeat,
                                ..
                            }
                        )
                    })
                })
        },
        "Idle agent must receive Heartbeat AgentMessage",
    )
    .await;
}

// ============================================================================
// Scenario 9: Cross-Host Fleet Mesh (Daemon A <-> Daemon B) + Idempotency Receipts
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_09_cross_host_fleet_mesh_delegation_and_idempotency() {
    ensure_mock_claude_installed();
    let home_a = new_temp_dir("s9_a");
    let home_b = new_temp_dir("s9_b");
    let repo_a = new_temp_dir("s9_repo_a");
    let repo_b = new_temp_dir("s9_repo_b");
    init_git_repo(&repo_a);
    init_git_repo(&repo_b);

    let (addr_a, rt_a) = spawn_embedded_daemon(home_a.to_path_buf(), None)
        .await
        .expect("daemon A");
    let (addr_b, rt_b) = spawn_embedded_daemon(home_b.to_path_buf(), None)
        .await
        .expect("daemon B");
    add_peer_and_wait_online(&rt_a, &rt_b, addr_b, "Worker-B").await;

    let client_a = connect_direct_daemon(addr_a, &rt_a).await;
    let prompt = format!(
        "[MOCK:DELEGATE_REMOTE] TARGET_HOST={} REMOTE_CWD={}",
        rt_b.host_info.host_id,
        repo_b.display()
    );
    let parent_a = create_agent_rpc(
        &client_a,
        &repo_a.to_string_lossy(),
        &prompt,
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;

    assert_wait_sync(
        Duration::from_secs(20),
        || {
            rt_a.store.fetch_timeline_since(&parent_a.agent_id, 0, 500).ok().is_some_and(|(events, _)| {
                events.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AgentMessage {
                            kind: AgentMessageKind::FinishNotification,
                            source_host_id: Some(src_host),
                            text,
                            ..
                        } if src_host == &rt_b.host_info.host_id && text.contains("remote-mesh-success")
                    )
                })
            })
        },
        "Parent on Daemon A must receive cross-host finish wakeup from worker on Daemon B",
    )
    .await;

    // Verify Idempotency Receipt replay & conflict on `CreateWorkspace`
    let mk_idem = |title: &str| {
        let mut req =
            default_create_workspace_request(repo_a.to_string_lossy(), Some(title.into()));
        req.idempotency_key = Some("idem-key-1".into());
        req
    };
    let ws1 = create_workspace_rpc_result(&client_a, mk_idem("Idem WS"), Duration::from_secs(10))
        .await
        .expect("idem 1");
    let ws2 = create_workspace_rpc_result(&client_a, mk_idem("Idem WS"), Duration::from_secs(10))
        .await
        .expect("idem 2 replay");
    assert_eq!(
        ws2.workspace_id, ws1.workspace_id,
        "Idempotency replay must return exact same workspace"
    );

    let (code, _) = create_workspace_rpc_result(
        &client_a,
        mk_idem("DIFFERENT TITLE"),
        Duration::from_secs(10),
    )
    .await
    .expect_err("idem conflict");
    assert_eq!(code, "idempotency_conflict");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unreadable_committed_receipts_never_repeat_create_requests() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("idem_home");
    let repo = new_temp_dir("idem_repo");
    init_git_repo(&repo);
    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("daemon");
    let client = connect_direct_daemon(addr, &rt).await;
    let timeout = Duration::from_secs(15);
    let workspace_request = || {
        let mut req =
            default_create_workspace_request(repo.to_string_lossy(), Some("Mission".into()));
        req.is_curated = Some(true);
        req.idempotency_key = Some("create-once".into());
        req
    };
    let workspace = create_workspace_rpc_result(&client, workspace_request(), timeout)
        .await
        .expect("first workspace");
    let agent_request = || {
        let mut req = default_create_agent_request(
            repo.to_string_lossy(),
            ProviderKind::ClaudeCode,
            "[MOCK:ECHO] created",
        );
        req.workspace_id = Some(workspace.workspace_id.clone());
        req.idempotency_key = Some("create-once".into());
        req
    };
    let agent = create_agent_rpc_result(&client, agent_request(), timeout)
        .await
        .expect("first agent");
    let replay = create_agent_rpc_result(&client, agent_request(), timeout)
        .await
        .expect("valid agent replay");
    assert_eq!(agent.agent_id, replay.agent_id);
    let counts = || {
        (
            rt.store
                .list_workspaces_filtered(true, true)
                .expect("workspaces")
                .len(),
            rt.store
                .list_agents_filtered(None, true, true, None)
                .expect("agents")
                .len(),
        )
    };
    let before = counts();
    rt.store.execute_raw_sql_batch(
        "UPDATE request_receipts SET result_json = '{}' WHERE idempotency_key = 'create-once' AND status = 'committed'",
    ).expect("simulate incompatible saved responses");
    let ws_reply = create_workspace_rpc_result(&client, workspace_request(), timeout).await;
    let agent_reply = create_agent_rpc_result(&client, agent_request(), timeout).await;
    assert_eq!(
        counts(),
        before,
        "retry must not create either resource again"
    );
    assert_eq!(
        ws_reply.expect_err("bad workspace receipt").0,
        "store_error"
    );
    assert_eq!(agent_reply.expect_err("bad agent receipt").0, "store_error");
}

// ============================================================================
// Scenario 10: Real `orbit` CLI subprocesses + `orbit mcp` stdio bridge + McpToolPolicy
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_10_cli_orchestration_commands_mcp_stdio_bridge_and_policy_gating() {
    let mock_bin = ensure_mock_claude_installed();
    let home = new_temp_dir("s10_home");
    let repo = new_temp_dir("s10_repo");
    init_git_repo(&repo);

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("daemon");
    let orbit_bin = PathBuf::from(env!("CARGO_BIN_EXE_orbit"));
    let ws_url = format!("ws://{addr}/ws");
    let home_s = home.to_string_lossy().to_string();

    let run_cli = |extra_env: Option<(&str, &PathBuf)>, args: Vec<String>| {
        let bin = orbit_bin.clone();
        let h = home_s.clone();
        let ws = ws_url.clone();
        let env_pair = extra_env.map(|(k, v)| (k.to_string(), v.clone()));
        async move {
            let mut cmd = tokio::process::Command::new(&bin);
            cmd.env_remove("ORBIT_AGENT_ID")
                .env_remove("ORBIT_HOST_ID")
                .env_remove("ORBIT_MCP_TOKEN");
            if let Some((k, v)) = env_pair {
                cmd.env(k, v);
            }
            let out = cmd
                .args(["--home", &h, "--server", &ws])
                .args(&args)
                .kill_on_drop(true)
                .output()
                .await
                .expect("orbit cli");
            assert!(
                out.status.success(),
                "orbit {args:?} failed: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            out.stdout
        }
    };

    // 1. CLI `orbit profile create` with disabled tool `delete_agent`
    run_cli(
        None,
        [
            "--json",
            "profile",
            "create",
            "Restricted Reader",
            "--provider",
            "claude",
            "--id",
            "prof_restricted",
            "--disable-tool",
            "delete_agent",
        ]
        .into_iter()
        .map(String::from)
        .collect(),
    )
    .await;

    // 2. CLI `orbit run --no-wait --json --profile prof_restricted`
    let run_stdout = run_cli(
        Some(("ORBIT_CLAUDE_BIN", &mock_bin)),
        [
            "--json",
            "run",
            "--provider",
            "claude",
            "--profile",
            "prof_restricted",
            "--cwd",
            &repo.to_string_lossy(),
            "--no-wait",
            "[MOCK:ECHO] cli-hello",
        ]
        .into_iter()
        .map(String::from)
        .collect(),
    )
    .await;
    let created: Value = serde_json::from_slice(&run_stdout).expect("parse run json");
    let agent_id = created["agent_id"].as_str().expect("agent_id").to_string();

    // 3. CLI `orbit wait --json`
    let wait_stdout = run_cli(
        None,
        ["--json", "wait", &agent_id, "--timeout", "15"]
            .into_iter()
            .map(String::from)
            .collect(),
    )
    .await;
    let wait_json: Value = serde_json::from_slice(&wait_stdout).expect("parse wait json");
    assert!(
        wait_json["last_message"]
            .as_str()
            .unwrap_or("")
            .contains("cli-hello")
    );

    // 4a. Agent-mode `orbit mcp --caller-agent-id <id>` MUST fail closed without bound `$ORBIT_MCP_TOKEN`.
    let missing_tok_out = tokio::process::Command::new(&orbit_bin)
        .env_remove("ORBIT_AGENT_ID")
        .env_remove("ORBIT_HOST_ID")
        .env_remove("ORBIT_MCP_TOKEN")
        .args(["--home", &home_s, "mcp", "--caller-agent-id", &agent_id])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        .output()
        .await
        .expect("spawn orbit mcp without token");
    assert!(
        !missing_tok_out.status.success(),
        "agent-mode `orbit mcp` without ORBIT_MCP_TOKEN must fail closed"
    );

    // 4b. Test `orbit mcp` stdio bridge with bound per-agent token & `prof_restricted` (`delete_agent` disabled!)
    let daemon_mcp_tok = std::fs::read_to_string(home.join("mcp-token"))
        .expect("read daemon mcp-token")
        .trim()
        .to_string();
    let bound_agent_tok = orbit_daemon::mcp::issue_agent_mcp_token(&daemon_mcp_tok, &agent_id);
    let mut mcp_child = tokio::process::Command::new(&orbit_bin)
        .env_remove("ORBIT_AGENT_ID")
        .env_remove("ORBIT_HOST_ID")
        .args(["--home", &home_s, "mcp", "--caller-agent-id", &agent_id])
        .env("ORBIT_MCP_TOKEN", &bound_agent_tok)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .expect("spawn orbit mcp");

    {
        use tokio::io::AsyncWriteExt;
        let mut stdin = mcp_child.stdin.take().expect("stdin");
        for req in [
            json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}}),
            json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}),
            json!({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "delete_agent", "arguments": {"agent_id": agent_id}}}),
            json!({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "list_profiles", "arguments": {}}}),
        ] {
            stdin
                .write_all(format!("{req}\n").as_bytes())
                .await
                .expect("write mcp req");
        }
        stdin.shutdown().await.expect("close stdin");
    }
    let mcp_out = tokio::time::timeout(Duration::from_secs(20), mcp_child.wait_with_output())
        .await
        .expect("mcp bridge timeout")
        .expect("wait orbit mcp");
    assert!(
        mcp_out.status.success(),
        "orbit mcp failed: {}",
        String::from_utf8_lossy(&mcp_out.stderr)
    );
    let lines: Vec<Value> = String::from_utf8_lossy(&mcp_out.stdout)
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| serde_json::from_str::<Value>(l).expect("valid json-rpc response"))
        .collect();
    assert_eq!(lines.len(), 4);
    assert_eq!(
        lines[0]["result"]["serverInfo"]["name"],
        "orbit-orchestrator"
    );

    let listed_tools = lines[1]["result"]["tools"].as_array().expect("tools array");
    assert!(!listed_tools.iter().any(|t| t["name"] == "delete_agent"));
    assert!(listed_tools.iter().any(|t| t["name"] == "create_agent"));
    assert_eq!(lines[2]["result"]["isError"], true);
    assert_eq!(lines[3]["result"]["isError"], false);

    // 5. CLI archive & unarchive roundtrip
    run_cli(None, vec!["archive".into(), agent_id.clone()]).await;
    assert!(
        runtime
            .store
            .get_agent(&agent_id)
            .expect("get")
            .expect("some")
            .archived_at
            .is_some()
    );
    run_cli(None, vec!["unarchive".into(), agent_id.clone()]).await;
    assert!(
        runtime
            .store
            .get_agent(&agent_id)
            .expect("get")
            .expect("some")
            .archived_at
            .is_none()
    );

    let _ = runtime.orchestrator.kill_agent(&agent_id).await;
}

// ============================================================================
// Scenario 11: Relay-Routed Fleet Mesh (Allowlisted Relay + Direct Mismatch Fallback)
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_11_relay_routed_fleet_mesh_and_direct_mismatch_fallback() {
    let home_a = new_temp_dir("s11_a");
    let home_b = new_temp_dir("s11_b");
    let home_decoy = new_temp_dir("s11_c");

    let fx_b = start_relay_with_daemon(&home_b, &[]).await;
    let (addr_decoy, _rt_decoy) = spawn_embedded_daemon(home_decoy.to_path_buf(), None)
        .await
        .expect("daemon decoy");
    let (_addr_a, rt_a) = spawn_embedded_daemon(home_a.to_path_buf(), None)
        .await
        .expect("daemon A");

    let uri_b = fx_b
        .runtime
        .build_pairing_offer(
            vec![format!("ws://{addr_decoy}/ws")],
            Some(fx_b.relay_url.clone()),
        )
        .expect("pairing offer b")
        .to_qr_uri()
        .expect("pair uri b");
    rt_a.connected_hosts
        .add_from_pairing_uri(Some("Relay-Worker-B".into()), &uri_b)
        .await
        .expect("add relay peer B");

    assert_wait(
        Duration::from_secs(10),
        || async {
            rt_a.connected_hosts.list_summaries().await.iter().any(|h| {
                h.host_id.as_deref() == Some(fx_b.runtime.host_info.host_id.as_str())
                    && h.status == ConnectedHostStatus::Online
            })
        },
        "Daemon A must skip mismatched direct endpoint and connect to Daemon B via allowlisted E2EE Relay",
    )
    .await;

    let req_id = Uuid::new_v4();
    let reply = rt_a
        .connected_hosts
        .send_rpc(
            &fx_b.runtime.host_info.host_id,
            req_id,
            WireMessage::ListAgents {
                request_id: req_id,
                workspace_id: None,
                include_archived: false,
                include_background: false,
                parent_agent_id: None,
            },
            Duration::from_secs(5),
        )
        .await
        .expect("ListAgents over relay mesh");
    assert!(
        matches!(reply, WireMessage::AgentsSnapshot { request_id, .. } if request_id == req_id)
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_11_personal_router_cross_host_project_context_and_dispatch() {
    ensure_mock_claude_installed();
    let home_a = new_temp_dir("s11_router_a");
    let home_b = new_temp_dir("s11_worker_b");
    let repo_a = new_temp_dir("s11_repo_a");
    let repo_b = new_temp_dir("s11_repo_b");
    init_git_repo(&repo_a);
    init_git_repo(&repo_b);

    std::fs::write(
        repo_b.join("AGENTS.md"),
        "# Remote Service Rules\nAlways run cargo test before shipping.\n",
    )
    .expect("write AGENTS.md");
    std::fs::write(
        repo_b.join("README.md"),
        "# Remote Billing Service\nHandles multi-currency invoicing.\n",
    )
    .expect("write README.md");
    std::fs::create_dir_all(repo_b.join("src")).expect("mkdir src");
    std::fs::write(
        repo_b.join("src/lib.rs"),
        "pub fn version() -> &'static str { \"1.0\" }\n",
    )
    .expect("write lib.rs");

    let (_addr_a, rt_a) = spawn_embedded_daemon(home_a.to_path_buf(), None)
        .await
        .expect("daemon A");
    let (addr_b, rt_b) = spawn_embedded_daemon(home_b.to_path_buf(), None)
        .await
        .expect("daemon B");
    add_peer_and_wait_online(&rt_a, &rt_b, addr_b, "Remote-Devbox-B").await;

    let discovered = rt_a.personal_router.discover_fleet_router_hosts().await;
    assert!(discovered.len() >= 2);
    assert!(
        discovered
            .iter()
            .any(|h| h.host_id == rt_b.host_info.host_id && h.online)
    );

    let snap = rt_a
        .personal_router
        .configure(
            orbit_protocol::PersonalRouterConfig {
                enabled: true,
                provider: ProviderKind::ClaudeCode,
                acp_agent_id: None,
                cwd: Some(repo_a.to_string_lossy().to_string()),
                ..Default::default()
            },
            None,
            true,
        )
        .await
        .expect("activate personal router on Host A");
    let router_agent = snap
        .router_agent
        .expect("canonical router agent must be created");
    assert!(router_agent.is_personal_router());

    let ctx_exec = exec_tool_ok(
        &rt_a,
        Some(&router_agent.agent_id),
        "orbit_control",
        json!({
            "action": "inspect_project_context",
            "host_id": rt_b.host_info.host_id,
            "cwd": repo_b.to_string_lossy().to_string(),
        }),
    )
    .await;
    assert!(ctx_exec.text.contains("Remote Service Rules"));
    assert!(ctx_exec.text.contains("Remote Billing Service"));
    assert!(ctx_exec.text.contains("src/"));

    let remote_worker_id = exec_create_agent_tool(
        &rt_a,
        Some(&router_agent.agent_id),
        json!({
            "host_id": rt_b.host_info.host_id,
            "cwd": repo_b.to_string_lossy().to_string(),
            "provider": "claude_code",
            "mode": "accept_edits",
            "title": "Remote Billing Worker",
            "initial_prompt": "[MOCK:QUICK] remote-router-task-done",
            "notify_on_finish": true
        }),
    )
    .await;

    assert_wait_sync(
        Duration::from_secs(20),
        || {
            rt_a.store
                .fetch_timeline_since(&router_agent.agent_id, 0, 500)
                .ok()
                .is_some_and(|(events, _)| {
                    events.iter().any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AgentMessage {
                                kind: AgentMessageKind::FinishNotification,
                                source_agent_id: Some(src_aid),
                                source_host_id: Some(src_hid),
                                ..
                            } if src_aid == &remote_worker_id && src_hid == &rt_b.host_info.host_id
                        )
                    })
                })
        },
        "Personal Router on Host A must receive cross-host finish wakeup from Worker on Host B",
    )
    .await;

    rt_a.personal_router.reset_fleet_context_state().await;
    let fleet_xml = rt_a
        .personal_router
        .build_fleet_context_incremental(&router_agent.agent_id)
        .await
        .expect("fleet context xml");
    assert!(fleet_xml.contains(&rt_b.host_info.host_id));
    assert!(fleet_xml.contains(&remote_worker_id));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn scenario_12_session_sovereignty_router_dispatch_reclaim_and_board_reset() {
    ensure_mock_claude_installed();
    let home_a = new_temp_dir("s12_home_a");
    let home_b = new_temp_dir("s12_home_b");
    let repo_a = new_temp_dir("s12_repo_a");
    let repo_b = new_temp_dir("s12_repo_b");
    init_git_repo(&repo_a);
    init_git_repo(&repo_b);

    let (_addr_a, rt_a) = spawn_embedded_daemon(home_a.to_path_buf(), None)
        .await
        .expect("daemon A");
    let (addr_b, rt_b) = spawn_embedded_daemon(home_b.to_path_buf(), None)
        .await
        .expect("daemon B");
    add_peer_and_wait_online(&rt_a, &rt_b, addr_b, "Linux-Worker-B").await;

    let ws_create = exec_tool_ok(
        &rt_b,
        None,
        "orbit_workspace",
        json!({
            "action": "create",
            "cwd": repo_b.to_string_lossy().to_string(),
            "title": "Auth Platform",
            "goal": "Phase 1: OAuth Token Exchange"
        }),
    )
    .await;
    let ws_b_id = ws_create.structured["workspace"]["workspace_id"]
        .as_str()
        .expect("ws_b_id")
        .to_string();

    exec_tool_ok(
        &rt_b,
        None,
        "workspace_board",
        json!({
            "action": "update",
            "workspace_id": ws_b_id,
            "section": "Decisions & Contracts",
            "content": "- Phase 1 PKCE flow shipped"
        }),
    )
    .await;
    exec_tool_ok(
        &rt_b,
        None,
        "orbit_workspace",
        json!({
            "action": "update_goal",
            "workspace_id": ws_b_id,
            "goal": "Phase 1.5: Refresh Token Rotation"
        }),
    )
    .await;
    let synced_board = rt_b
        .store
        .get_workspace_board(&ws_b_id)
        .expect("board")
        .expect("board exists");
    assert!(
        synced_board
            .content
            .contains("Phase 1.5: Refresh Token Rotation")
    );

    let router_snap = rt_a
        .personal_router
        .configure(
            orbit_protocol::PersonalRouterConfig {
                enabled: true,
                provider: ProviderKind::ClaudeCode,
                cwd: Some(repo_a.to_string_lossy().to_string()),
                ..Default::default()
            },
            None,
            true,
        )
        .await
        .expect("activate router");
    let router_agent = router_snap.router_agent.expect("router agent");
    assert_eq!(
        router_agent.session_tier(),
        orbit_protocol::SessionTier::PersonalRouter
    );

    let local_routed_exec = exec_tool_ok(
        &rt_a,
        Some(&router_agent.agent_id),
        "dispatch_conversation",
        json!({
            "cwd": repo_a.to_string_lossy().to_string(),
            "provider": "claude_code",
            "mode": "accept_edits",
            "title": "Local Router Dispatched Thread",
            "initial_prompt": "[MOCK:QUICK] local-routed-complete",
            "notify_on_finish": true
        }),
    )
    .await;
    let local_routed_id = local_routed_exec.structured["agent_id"]
        .as_str()
        .expect("local_routed_id")
        .to_string();
    let local_routed = rt_a
        .store
        .get_agent(&local_routed_id)
        .expect("get")
        .expect("exists");
    assert!(local_routed.parent_agent_id.is_none());
    assert!(local_routed.is_primary_conversation());
    assert_eq!(
        local_routed.routed_by_agent_id(),
        Some(router_agent.agent_id.as_str())
    );

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            rt_a.store
                .fetch_timeline_since(&router_agent.agent_id, 0, 500)
                .ok()
                .is_some_and(|(evs, _)| {
                    evs.iter().any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AgentMessage {
                                kind: AgentMessageKind::FinishNotification,
                                source_agent_id: Some(src),
                                ..
                            } if src == &local_routed_id
                        )
                    })
                })
        },
        "Local routed Conversation must deliver FinishNotification to PersonalRouter",
    )
    .await;

    let local_wt_sub_id = exec_create_agent_tool(
        &rt_a,
        Some(&local_routed_id),
        json!({
            "cwd": repo_a.to_string_lossy().to_string(),
            "provider": "claude_code",
            "mode": "accept_edits",
            "worktree": true,
            "title": "Internal Worktree Subagent",
            "initial_prompt": "[MOCK:QUICK] wt-sub-done"
        }),
    )
    .await;

    let remote_sub_id = exec_create_agent_tool(
        &rt_a,
        Some(&local_routed_id),
        json!({
            "host_id": rt_b.host_info.host_id,
            "cwd": repo_b.to_string_lossy().to_string(),
            "workspace_id": ws_b_id,
            "provider": "claude_code",
            "mode": "accept_edits",
            "title": "Cross-Host Subagent On B",
            "initial_prompt": "[MOCK:QUICK] remote-sub-done"
        }),
    )
    .await;
    let remote_sub = rt_b
        .store
        .get_agent(&remote_sub_id)
        .expect("get")
        .expect("exists");
    assert!(remote_sub.is_subagent());

    rt_a.personal_router.reset_fleet_context_state().await;
    let fleet_xml = rt_a
        .personal_router
        .build_fleet_context_incremental(&router_agent.agent_id)
        .await
        .expect("fleet xml");
    assert!(fleet_xml.contains("Phase 1.5: Refresh Token Rotation"));
    assert!(!fleet_xml.contains(&remote_sub_id));

    exec_tool_ok(
        &rt_a,
        Some(&router_agent.agent_id),
        "reclaim_conversation",
        json!({
            "agent_id": local_routed_id,
            "summary_note": "Completed local routing verification"
        }),
    )
    .await;
    assert!(
        rt_a.store
            .get_agent(&local_routed_id)
            .expect("get")
            .expect("some")
            .archived_at
            .is_some()
    );
    let wt_sub_after = rt_a
        .store
        .get_agent(&local_wt_sub_id)
        .expect("get")
        .expect("some");
    assert!(wt_sub_after.is_subagent() && wt_sub_after.parent_agent_id.is_some());

    exec_tool_ok(
        &rt_b,
        None,
        "orbit_workspace",
        json!({
            "action": "reset_board",
            "workspace_id": ws_b_id,
            "new_goal": "Phase 2: Passkey WebAuthn",
            "keep_notes": "- Keep zero-downtime token compatibility"
        }),
    )
    .await;
    let ws_b_after = rt_b
        .store
        .get_workspace(&ws_b_id)
        .expect("ws")
        .expect("ws exists");
    assert_eq!(
        ws_b_after.mission_goal.as_deref(),
        Some("Phase 2: Passkey WebAuthn")
    );
    let history_md = std::fs::read_to_string(
        home_b
            .join("workspaces")
            .join(&ws_b_id)
            .join("BOARD.history.md"),
    )
    .expect("BOARD.history.md must exist");
    assert!(history_md.contains("Phase 1 PKCE flow shipped"));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_13_scoped_mesh_cross_host_delegation_on_shared_devbox() {
    ensure_mock_claude_installed();
    let home_dev = new_temp_dir("s13_dev");
    let home_ma = new_temp_dir("s13_ma");
    let home_mb = new_temp_dir("s13_mb");
    let repo_dev = new_temp_dir("s13_rdev");
    let repo_a = new_temp_dir("s13_ra");
    let repo_b = new_temp_dir("s13_rb");
    init_git_repo(&repo_dev);
    init_git_repo(&repo_a);
    init_git_repo(&repo_b);

    let (dev_addr, rt_dev) = spawn_embedded_daemon(home_dev.to_path_buf(), None)
        .await
        .expect("devbox");
    let (ma_addr, rt_ma) = spawn_embedded_daemon(home_ma.to_path_buf(), None)
        .await
        .expect("mac a");
    let (mb_addr, rt_mb) = spawn_embedded_daemon(home_mb.to_path_buf(), None)
        .await
        .expect("mac b");

    rt_dev
        .connected_hosts
        .sync_mesh_members(
            "mesh_alice",
            vec![member_spec_direct(&rt_ma, ma_addr, "MacBook Pro", 1_000)],
            std::collections::HashMap::new(),
        )
        .await
        .expect("sync alice");
    rt_dev
        .connected_hosts
        .sync_mesh_members(
            "mesh_bob",
            vec![member_spec_direct(&rt_mb, mb_addr, "MacBook Pro", 1_000)],
            std::collections::HashMap::new(),
        )
        .await
        .expect("sync bob");

    assert_wait(
        Duration::from_secs(10),
        || async {
            rt_dev
                .connected_hosts
                .list_summaries_for_mesh("mesh_alice")
                .await
                .iter()
                .any(|h| h.status == ConnectedHostStatus::Online)
                && rt_dev
                    .connected_hosts
                    .list_summaries_for_mesh("mesh_bob")
                    .await
                    .iter()
                    .any(|h| h.status == ConnectedHostStatus::Online)
        },
        "both user meshes must come online on shared Devbox",
    )
    .await;

    let master = connect_direct_daemon(dev_addr, &rt_dev).await;
    let create_scoped = |mesh_id: &str, allowed: Vec<String>, title: &str| {
        let mut req = default_create_agent_request(
            repo_dev.to_string_lossy(),
            ProviderKind::ClaudeCode,
            "[MOCK:QUICK] coordinator-ready",
        );
        req.title = Some(title.into());
        req.mesh_scope = orbit_protocol::MeshScope::new(mesh_id, allowed);
        req
    };

    let alice_ag = create_agent_rpc_result(
        &master,
        create_scoped(
            "mesh_alice",
            vec![rt_ma.host_info.host_id.clone()],
            "Alice Coordinator",
        ),
        Duration::from_secs(10),
    )
    .await
    .expect("alice agent");
    let bob_ag = create_agent_rpc_result(
        &master,
        create_scoped(
            "mesh_bob",
            vec![rt_mb.host_info.host_id.clone()],
            "Bob Coordinator",
        ),
        Duration::from_secs(10),
    )
    .await
    .expect("bob agent");

    assert_wait_sync(
        Duration::from_secs(12),
        || {
            rt_dev
                .store
                .get_agent(&alice_ag.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| !matches!(a.status, AgentStatus::Running { .. }))
                && rt_dev
                    .store
                    .get_agent(&bob_ag.agent_id)
                    .ok()
                    .flatten()
                    .is_some_and(|a| !matches!(a.status, AgentStatus::Running { .. }))
        },
        "coordinators did not settle initial turn",
    )
    .await;

    let alice_remote_id = exec_create_agent_tool(
        &rt_dev,
        Some(&alice_ag.agent_id),
        json!({
            "host_id": "MacBook Pro",
            "cwd": repo_a.to_string_lossy().to_string(),
            "provider": "claude_code",
            "mode": "accept_edits",
            "title": "Alice Mac Worker",
            "initial_prompt": "[MOCK:QUICK] alice-worker-done",
            "notify_on_finish": true
        }),
    )
    .await;
    assert!(
        rt_ma
            .store
            .get_agent(&alice_remote_id)
            .expect("get ma")
            .is_some()
    );
    assert!(
        rt_mb
            .store
            .get_agent(&alice_remote_id)
            .expect("get mb")
            .is_none()
    );

    let cross_exec = orbit_daemon::tools::execute_tool(
        &rt_dev,
        Some(&bob_ag.agent_id),
        "create_agent",
        json!({
            "host_id": rt_ma.host_info.host_id,
            "cwd": repo_a.to_string_lossy().to_string(),
            "provider": "claude_code",
            "initial_prompt": "[MOCK:QUICK] illegal"
        }),
    )
    .await;
    assert!(
        cross_exec.is_error,
        "Bob must NOT delegate to Alice's Mac-A"
    );

    let bob_remote_id = exec_create_agent_tool(
        &rt_dev,
        Some(&bob_ag.agent_id),
        json!({
            "host_id": "MacBook Pro",
            "cwd": repo_b.to_string_lossy().to_string(),
            "provider": "claude_code",
            "mode": "accept_edits",
            "title": "Bob Mac Worker",
            "initial_prompt": "[MOCK:QUICK] bob-worker-done"
        }),
    )
    .await;
    assert!(
        rt_mb
            .store
            .get_agent(&bob_remote_id)
            .expect("get mb")
            .is_some()
    );

    assert_wait_sync(
        Duration::from_secs(15),
        || {
            rt_dev
                .store
                .fetch_timeline_since(&alice_ag.agent_id, 0, 200)
                .ok()
                .is_some_and(|(evs, _)| {
                    evs.iter().any(|ev| {
                        matches!(
                            &ev.payload,
                            TimelinePayload::AgentMessage {
                                kind: AgentMessageKind::FinishNotification,
                                source_agent_id: Some(src_aid),
                                source_host_id: Some(src_hid),
                                ..
                            } if src_aid == &alice_remote_id && src_hid == &rt_ma.host_info.host_id
                        )
                    })
                })
        },
        "Alice coordinator must receive scoped remote finish wakeup from Mac-A",
    )
    .await;

    drop(master);
}

// ============================================================================
// Scenario 14: Quantitative Barrier-First vs Legacy Async Benchmark Scorecard
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_14_multi_agent_barrier_vs_async_quantitative_benchmark() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("s14");
    let repo_legacy = new_temp_dir("s14_legacy");
    let repo_barrier = new_temp_dir("s14_barrier");
    init_git_repo(&repo_legacy);
    init_git_repo(&repo_barrier);

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("daemon");
    let client = connect_direct_daemon(addr, &rt).await;

    let wait_parent_done = |agent_id: &str, marker: &str| {
        let store = &rt.store;
        let aid = agent_id.to_string();
        let m = marker.to_string();
        async move {
            assert_wait_sync(
                Duration::from_secs(30),
                || {
                    let Ok((evs, _)) = store.fetch_timeline_since(&aid, 0, 500) else {
                        return false;
                    };
                    let has_final = evs.iter().any(|ev| {
                        matches!(&ev.payload, TimelinePayload::AssistantMessage { streaming: false, text, .. } if text.contains(&m))
                    });
                    let settled = store.get_agent(&aid).ok().flatten().is_some_and(|a| matches!(a.status, AgentStatus::Idle));
                    has_final && settled
                },
                &format!("benchmark must reach {m}"),
            )
            .await;
        }
    };

    let legacy_start = std::time::Instant::now();
    let legacy_parent = create_agent_rpc(
        &client,
        &repo_legacy.to_string_lossy(),
        "[MOCK:ASYNC_BENCH_PARENT] DELAY_MS=150",
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;
    wait_parent_done(&legacy_parent.agent_id, "LEGACY_BENCH_SYNTHESIS_DONE").await;
    let legacy_wall_ms = legacy_start.elapsed().as_millis() as u64;

    let barrier_start = std::time::Instant::now();
    let barrier_parent = create_agent_rpc(
        &client,
        &repo_barrier.to_string_lossy(),
        "[MOCK:BARRIER_BENCH_PARENT] DELAY_MS=150",
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;
    wait_parent_done(&barrier_parent.agent_id, "BARRIER_BENCH_SYNTHESIS_DONE").await;
    let barrier_wall_ms = barrier_start.elapsed().as_millis() as u64;

    tokio::time::sleep(Duration::from_millis(250)).await;

    let collect_metrics = |parent_id: &str| -> (usize, usize, usize, usize, usize, bool) {
        let (evs, _) = rt
            .store
            .fetch_timeline_since(parent_id, 0, 500)
            .expect("timeline");
        let agent = rt.store.get_agent(parent_id).expect("get").expect("some");
        let items = orbit_client_core::viewmodel::project_timeline_items(&evs, Some(&agent.cwd));
        let (turns, _, _, _) =
            orbit_client_core::stage::process_timeline_for_stage(&items, Some(&agent.cwd));
        let llm_turns = evs
            .iter()
            .filter(|e| {
                matches!(
                    e.payload,
                    TimelinePayload::AssistantMessage {
                        streaming: false,
                        ..
                    }
                )
            })
            .count();
        let interruptions = evs
            .iter()
            .filter(|e| matches!(e.payload, TimelinePayload::AgentMessage { .. }))
            .count();
        let visible_clutter = evs
            .iter()
            .filter(|e| match &e.payload {
                TimelinePayload::AgentMessage {
                    kind,
                    event,
                    text,
                    permission_context,
                    ..
                } => {
                    let (vis, _) = orbit_client_core::stage::classify_agent_message(
                        *kind,
                        text,
                        event.as_deref(),
                        permission_context.is_some(),
                    );
                    vis != orbit_client_core::stage::AgentMessageVisibility::Hidden
                }
                _ => false,
            })
            .count();
        let host_agents = rt
            .store
            .list_agents_filtered(None, true, true, None)
            .expect("list agents");
        let cards: Vec<_> = host_agents
            .iter()
            .map(|a| {
                orbit_client_core::viewmodel::project_agent_card(a, 0, false, false, false, false)
            })
            .collect();
        let parent_card = cards.iter().find(|c| c.agent_id == parent_id).cloned();
        let mut insights = orbit_client_core::stage::derive_session_insights(
            &items,
            Some(&agent.cwd),
            parent_card.as_ref(),
            &cards,
            &[],
        );
        let fleet_nodes: Vec<_> = cards
            .iter()
            .cloned()
            .map(|card| orbit_client_core::stage::FleetAgentNodeRef {
                host_id: rt.host_info.host_id.clone(),
                host_name: rt.host_info.hostname.clone(),
                agent: card,
            })
            .collect();
        insights.apply_fleet_subagent_lineage(
            &rt.host_info.host_id,
            parent_id,
            &agent.title,
            &fleet_nodes,
        );
        let ghost_running = insights
            .subagents
            .iter()
            .filter(|s| s.status == orbit_protocol::ToolCallStatus::Running)
            .count();
        let dangling = rt
            .store
            .has_finish_subscriptions_for_caller(parent_id)
            .expect("subs");
        (
            llm_turns,
            turns.len(),
            interruptions,
            visible_clutter,
            ghost_running,
            dangling,
        )
    };

    let (leg_llm_turns, _leg_ui_turns, leg_intr, _leg_clutter, leg_ghost, _leg_subs) =
        collect_metrics(&legacy_parent.agent_id);
    let (bar_llm_turns, _bar_ui_turns, bar_intr, bar_clutter, bar_ghost, bar_subs) =
        collect_metrics(&barrier_parent.agent_id);

    assert!(bar_llm_turns < leg_llm_turns);
    assert_eq!(bar_llm_turns, 1);
    assert_eq!(bar_intr, 0);
    assert!(leg_intr >= 2);
    assert_eq!(bar_clutter, 0);
    assert!(barrier_wall_ms < legacy_wall_ms);
    assert_eq!(leg_ghost, 0);
    assert_eq!(bar_ghost, 0);
    assert!(!bar_subs);

    drop(client);
}

// ============================================================================
// Scenario 15: Heavy Multi-Agent Chaos & Concurrency Stress Test
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn scenario_15_multi_agent_violence_stress_test() {
    ensure_mock_claude_installed();
    let home_a = new_temp_dir("s15_a");
    let home_b = new_temp_dir("s15_b");
    let repo_a = new_temp_dir("s15_ra");
    let repo_b = new_temp_dir("s15_rb");
    init_git_repo(&repo_a);
    init_git_repo(&repo_b);

    let (addr_a, rt_a) = spawn_embedded_daemon(home_a.to_path_buf(), None)
        .await
        .expect("daemon A");
    let (addr_b, rt_b) = spawn_embedded_daemon(home_b.to_path_buf(), None)
        .await
        .expect("daemon B");
    add_peer_and_wait_online(&rt_a, &rt_b, addr_b, "Stress-B").await;

    let client_a = connect_direct_daemon(addr_a, &rt_a).await;
    let root_parent = create_agent_rpc(
        &client_a,
        &repo_a.to_string_lossy(),
        "[MOCK:ECHO] s15-root-ready",
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            rt_a.store
                .get_agent(&root_parent.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Idle) && a.latest_seq > 0)
        },
        "root parent must be ready",
    )
    .await;

    // Phase A: 12+ Concurrent 2-Level Nested Subagents
    let mut coord_ids = Vec::new();
    let mut direct_leaf_ids = Vec::new();
    for idx in 0..4 {
        coord_ids.push(
            exec_create_agent_tool(
                &rt_a,
                Some(&root_parent.agent_id),
                json!({
                    "provider": "claude_code",
                    "cwd": repo_a.to_string_lossy(),
                    "title": format!("Coordinator {idx}"),
                    "initial_prompt": format!("[MOCK:BARRIER_COORDINATOR] WORKERS=2 DELAY_MS=80 TAG=c{idx}"),
                    "notify_on_finish": false
                }),
            )
            .await,
        );
        direct_leaf_ids.push(
            exec_create_agent_tool(
                &rt_a,
                Some(&root_parent.agent_id),
                json!({
                    "provider": "claude_code",
                    "cwd": repo_a.to_string_lossy(),
                    "title": format!("Direct Leaf {idx}"),
                    "initial_prompt": format!("[MOCK:DELAY_ECHO] DELAY_MS=80 TEXT=dl_{idx}"),
                    "notify_on_finish": false
                }),
            )
            .await,
        );
    }
    let mut all_top_ids = coord_ids.clone();
    all_top_ids.extend(direct_leaf_ids.clone());
    let wait_a = exec_tool_ok(
        &rt_a,
        Some(&root_parent.agent_id),
        "orbit_agent",
        json!({ "action": "wait", "agent_ids": all_top_ids, "wait_mode": "all", "timeout_seconds": 60 }),
    )
    .await;
    assert_eq!(wait_a.structured["completed"], true);
    assert_eq!(wait_a.structured["settled_count"], 8);
    let wait_a_results = wait_a.structured["results"]
        .as_array()
        .expect("phase a wait results");
    for (idx, cid) in coord_ids.iter().enumerate() {
        let entry = wait_a_results
            .iter()
            .find(|r| r["agent_id"] == *cid)
            .expect("coord result");
        assert_eq!(entry["outcome"], "completed");
        assert!(
            entry["last_assistant_message"]
                .as_str()
                .unwrap_or("")
                .contains(&format!("COORD_DONE=c{idx} LEAVES=2 SETTLED=2"))
        );
    }

    // Phase B: Mixed Outcomes (fast + slow + explicit error + mid-flight archive)
    let w_fast = exec_create_agent_tool(&rt_a, Some(&root_parent.agent_id), json!({"provider": "claude_code", "cwd": repo_a.to_string_lossy(), "title": "Chaos Fast", "initial_prompt": "[MOCK:DELAY_ECHO] DELAY_MS=20 TEXT=fast", "notify_on_finish": false})).await;
    let w_slow = exec_create_agent_tool(&rt_a, Some(&root_parent.agent_id), json!({"provider": "claude_code", "cwd": repo_a.to_string_lossy(), "title": "Chaos Slow", "initial_prompt": "[MOCK:DELAY_ECHO] DELAY_MS=250 TEXT=slow", "notify_on_finish": false})).await;
    let w_err = exec_create_agent_tool(&rt_a, Some(&root_parent.agent_id), json!({"provider": "claude_code", "cwd": repo_a.to_string_lossy(), "title": "Chaos Error", "initial_prompt": "[MOCK:FAIL_TURN]", "notify_on_finish": false})).await;
    let w_arch = exec_create_agent_tool(&rt_a, Some(&root_parent.agent_id), json!({"provider": "claude_code", "cwd": repo_a.to_string_lossy(), "title": "Chaos Mid Archive", "initial_prompt": "[MOCK:DELAY_ECHO] DELAY_MS=2500 TEXT=arch", "notify_on_finish": true})).await;

    let rt_arch = std::sync::Arc::clone(&rt_a);
    let pid_arch = root_parent.agent_id.clone();
    let aid_arch = w_arch.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(120)).await;
        let _ = orbit_daemon::tools::execute_tool(
            &rt_arch,
            Some(&pid_arch),
            "orbit_agent",
            json!({ "action": "archive", "agent_id": aid_arch }),
        )
        .await;
    });

    let wait_b = exec_tool_ok(
        &rt_a,
        Some(&root_parent.agent_id),
        "orbit_agent",
        json!({ "action": "wait", "agent_ids": [w_fast, w_slow, w_err, w_arch], "wait_mode": "all", "timeout_seconds": 30 }),
    )
    .await;
    assert_eq!(wait_b.structured["settled_count"], 4);
    let b_map: std::collections::HashMap<String, String> = wait_b.structured["results"]
        .as_array()
        .expect("phase b wait results")
        .iter()
        .map(|r| {
            (
                r["agent_id"].as_str().expect("id").to_string(),
                r["outcome"].as_str().expect("out").to_string(),
            )
        })
        .collect();
    assert_eq!(b_map.get(&w_fast).map(String::as_str), Some("completed"));
    assert_eq!(b_map.get(&w_slow).map(String::as_str), Some("completed"));
    assert_eq!(b_map.get(&w_err).map(String::as_str), Some("error"));
    assert_eq!(b_map.get(&w_arch).map(String::as_str), Some("archived"));

    // Phase C: Permission checkpoint break_on_permission + approve + re-wait
    let w_perm = exec_create_agent_tool(
        &rt_a,
        Some(&root_parent.agent_id),
        json!({"provider": "claude_code", "cwd": repo_a.to_string_lossy(), "mode": "default", "title": "Chaos Perm", "initial_prompt": "[MOCK:NEED_PERMISSION]", "notify_on_finish": false}),
    )
    .await;
    let wait_perm = exec_tool_ok(
        &rt_a,
        Some(&root_parent.agent_id),
        "orbit_agent",
        json!({ "action": "wait", "agent_ids": [w_perm], "break_on_permission": true, "timeout_seconds": 20 }),
    )
    .await;
    assert_eq!(wait_perm.structured["broken_on_permission"], true);
    let perm_entry = &wait_perm.structured["results"][0];
    assert_eq!(perm_entry["outcome"], "awaiting_permission");
    let req_id = perm_entry["pending_permissions"][0]["request_id"]
        .as_str()
        .expect("request_id")
        .to_string();

    exec_tool_ok(
        &rt_a,
        Some(&root_parent.agent_id),
        "respond_to_permission",
        json!({ "agent_id": w_perm, "request_id": req_id, "decision": "allow" }),
    )
    .await;
    let wait_perm_done = exec_tool_ok(
        &rt_a,
        Some(&root_parent.agent_id),
        "orbit_agent",
        json!({ "action": "wait", "agent_ids": [w_perm], "timeout_seconds": 20 }),
    )
    .await;
    assert_eq!(
        wait_perm_done.structured["results"][0]["outcome"],
        "completed"
    );
    assert!(
        wait_perm_done.structured["results"][0]["last_assistant_message"]
            .as_str()
            .is_some_and(|s| s.contains("PERM_DECISION=allow"))
    );

    // Phase D: Short timeout -> timed_out, then wait_mode="any" race, then wait_mode="all" drain
    let r_fast = exec_create_agent_tool(&rt_a, Some(&root_parent.agent_id), json!({"provider": "claude_code", "cwd": repo_a.to_string_lossy(), "title": "Race Fast", "initial_prompt": "[MOCK:DELAY_ECHO] DELAY_MS=2100 TEXT=race_fast", "notify_on_finish": false})).await;
    let r_slow = exec_create_agent_tool(&rt_a, Some(&root_parent.agent_id), json!({"provider": "claude_code", "cwd": repo_a.to_string_lossy(), "title": "Race Slow", "initial_prompt": "[MOCK:DELAY_ECHO] DELAY_MS=2900 TEXT=race_slow", "notify_on_finish": false})).await;

    let wait_to = exec_tool_ok(&rt_a, Some(&root_parent.agent_id), "orbit_agent", json!({ "action": "wait", "agent_ids": [r_fast, r_slow], "wait_mode": "all", "timeout_seconds": 1 })).await;
    assert_eq!(wait_to.structured["timed_out"], true);
    assert_eq!(wait_to.structured["completed"], false);

    let wait_any = exec_tool_ok(&rt_a, Some(&root_parent.agent_id), "orbit_agent", json!({ "action": "wait", "agent_ids": [r_fast, r_slow], "wait_mode": "any", "timeout_seconds": 15 })).await;
    assert_eq!(wait_any.structured["completed"], true);
    assert!(wait_any.structured["settled_count"].as_u64().unwrap_or(0) >= 1);

    let wait_drain = exec_tool_ok(&rt_a, Some(&root_parent.agent_id), "orbit_agent", json!({ "action": "wait", "agent_ids": [r_fast, r_slow], "wait_mode": "all", "timeout_seconds": 15 })).await;
    assert_eq!(wait_drain.structured["completed"], true);
    assert_eq!(wait_drain.structured["settled_count"], 2);

    // Phase E: 5-Round Rapid Back-and-Forth send_agent_prompt(..., wait=true)
    for round in 1..=5u32 {
        let rep = exec_tool_ok(
            &rt_a,
            Some(&root_parent.agent_id),
            "send_agent_prompt",
            json!({
                "agent_id": w_fast,
                "prompt": format!("[MOCK:DELAY_ECHO] DELAY_MS=10 TEXT=RAPID_ROUND_{round}"),
                "wait": true,
                "timeout_seconds": 15
            }),
        )
        .await;
        assert_eq!(rep.structured["waited"], true);
        assert_eq!(rep.structured["outcome"], "completed");
        assert!(
            rep.structured["last_assistant_message"]
                .as_str()
                .unwrap_or("")
                .contains(&format!("DELAYED_ECHO=RAPID_ROUND_{round}"))
        );
    }

    // Phase F: Cross-Host Fleet Mesh create_agent(host_id=B, wait=true) + send_agent_prompt(wait=true)
    let rem_spawn = exec_tool_ok(
        &rt_a,
        Some(&root_parent.agent_id),
        "create_agent",
        json!({
            "host_id": rt_b.host_info.host_id,
            "cwd": repo_b.to_string_lossy(),
            "provider": "claude_code",
            "mode": "accept_edits",
            "title": "Remote Barrier Worker",
            "initial_prompt": "[MOCK:DELAY_ECHO] DELAY_MS=10 TEXT=REMOTE_TURN_1",
            "wait": true,
            "timeout_seconds": 30
        }),
    )
    .await;
    assert_eq!(rem_spawn.structured["outcome"], "completed");
    assert!(
        rem_spawn.structured["last_assistant_message"]
            .as_str()
            .is_some_and(|s| s.contains("DELAYED_ECHO=REMOTE_TURN_1"))
    );
    let rem_id = rem_spawn.structured["agent_id"]
        .as_str()
        .expect("remote worker agent_id")
        .to_string();

    let rem_followup = exec_tool_ok(
        &rt_a,
        Some(&root_parent.agent_id),
        "send_agent_prompt",
        json!({
            "host_id": rt_b.host_info.host_id,
            "agent_id": rem_id,
            "prompt": "[MOCK:DELAY_ECHO] DELAY_MS=10 TEXT=REMOTE_TURN_2",
            "wait": true,
            "timeout_seconds": 30
        }),
    )
    .await;
    assert_eq!(rem_followup.structured["outcome"], "completed");
    assert!(
        rem_followup.structured["last_assistant_message"]
            .as_str()
            .is_some_and(|s| s.contains("DELAYED_ECHO=REMOTE_TURN_2"))
    );

    // Phase G: Post-Chaos SQLite & Client-Core Stage/Lineage Audit
    tokio::time::sleep(Duration::from_millis(300)).await;
    for check_id in std::iter::once(&root_parent.agent_id).chain(coord_ids.iter()) {
        assert!(
            !rt_a
                .store
                .has_finish_subscriptions_for_caller(check_id)
                .expect("check finish_subs")
        );
    }
    let (root_evs, _) = rt_a
        .store
        .fetch_timeline_since(&root_parent.agent_id, 0, 500)
        .expect("root timeline");
    assert!(!root_evs.iter().any(|e| match &e.payload {
        TimelinePayload::AgentMessage { text, event, .. } => {
            text.contains("was closed")
                || text.contains("was archived")
                || event.as_deref() == Some("was closed")
        }
        _ => false,
    }));

    let root_ag = rt_a
        .store
        .get_agent(&root_parent.agent_id)
        .expect("get root")
        .expect("some");
    let root_items =
        orbit_client_core::viewmodel::project_timeline_items(&root_evs, Some(&root_ag.cwd));
    let host_agents_a = rt_a
        .store
        .list_agents_filtered(None, true, true, None)
        .expect("list a");
    let cards_a: Vec<_> = host_agents_a
        .iter()
        .map(|a| orbit_client_core::viewmodel::project_agent_card(a, 0, false, false, false, false))
        .collect();
    let root_card = cards_a
        .iter()
        .find(|c| c.agent_id == root_parent.agent_id)
        .cloned();
    let mut insights_a = orbit_client_core::stage::derive_session_insights(
        &root_items,
        Some(&root_ag.cwd),
        root_card.as_ref(),
        &cards_a,
        &[],
    );
    let fleet_a: Vec<_> = cards_a
        .iter()
        .cloned()
        .map(|card| orbit_client_core::stage::FleetAgentNodeRef {
            host_id: rt_a.host_info.host_id.clone(),
            host_name: rt_a.host_info.hostname.clone(),
            agent: card,
        })
        .collect();
    insights_a.apply_fleet_subagent_lineage(
        &rt_a.host_info.host_id,
        &root_parent.agent_id,
        &root_ag.title,
        &fleet_a,
    );
    let ghost_running: Vec<_> = insights_a
        .subagents
        .iter()
        .filter(|s| s.status == orbit_protocol::ToolCallStatus::Running)
        .collect();
    assert!(
        ghost_running.is_empty(),
        "post-chaos lineage must have zero running/ghost subagents: {ghost_running:?}"
    );

    let now_ts = Utc::now();
    let sample_evs = vec![
        orbit_protocol::TimelineEvent {
            seq: 1,
            epoch: 0,
            agent_id: root_parent.agent_id.clone(),
            turn_id: Some("t_barrier".into()),
            timestamp: now_ts,
            payload: TimelinePayload::UserPrompt {
                message_id: "u_b".into(),
                text: "Synthesize".into(),
                badges: Vec::new(),
            },
        },
        orbit_protocol::TimelineEvent {
            seq: 2,
            epoch: 0,
            agent_id: root_parent.agent_id.clone(),
            turn_id: Some("t_barrier".into()),
            timestamp: now_ts,
            payload: TimelinePayload::ToolCall {
                call_id: "c_wait".into(),
                status: orbit_protocol::ToolCallStatus::Completed,
                detail: orbit_protocol::ToolCallDetail::Generic {
                    tool_name: "mcp__orbit__orbit_agent".into(),
                    arguments_json: r#"{"action":"wait","agent_ids":["ag_1","ag_2"]}"#.into(),
                },
                background_task: None,
            },
        },
        orbit_protocol::TimelineEvent {
            seq: 3,
            epoch: 0,
            agent_id: root_parent.agent_id.clone(),
            turn_id: Some("t_barrier".into()),
            timestamp: now_ts,
            payload: TimelinePayload::AssistantMessage {
                item_id: "a_b".into(),
                text: "Done.".into(),
                streaming: false,
            },
        },
    ];
    let sample_barrier =
        orbit_client_core::viewmodel::project_timeline_items(&sample_evs, Some("/repo"));
    let (fold_turns, _, _, _) =
        orbit_client_core::stage::process_timeline_for_stage(&sample_barrier, Some("/repo"));
    assert!(
        fold_turns[0]
            .fold_hint
            .as_ref()
            .is_some_and(|h| h.is_worked_only_foldable)
    );

    drop(client_a);
}

// ============================================================================
// Scenario 16: Subagent Lifecycle Outcome Preservation, Bounded Admission,
//              Depth Guard, Fail-Fast Wait Barrier, and Remote KillAgent Parity
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn scenario_16_subagent_lifecycle_admission_depth_and_remote_kill() {
    ensure_mock_claude_installed();
    let home_a = new_temp_dir("s16_a");
    let home_b = new_temp_dir("s16_b");
    let repo_a = new_temp_dir("s16_ra");
    let repo_b = new_temp_dir("s16_rb");
    init_git_repo(&repo_a);
    init_git_repo(&repo_b);

    let (addr_a, rt_a) = spawn_embedded_daemon(home_a.to_path_buf(), None)
        .await
        .expect("daemon A");
    let (addr_b, rt_b) = spawn_embedded_daemon(home_b.to_path_buf(), None)
        .await
        .expect("daemon B");
    add_peer_and_wait_online(&rt_a, &rt_b, addr_b, "Peer-B").await;

    // Tighten concurrency to 2 and depth to 2 so admission queueing & nested-wait non-deadlock
    // are both exercised deterministically.
    {
        let mut cfg = rt_a.orch_config.write().await;
        cfg.max_concurrent_subagents = 2;
        cfg.max_subagent_depth = 2;
    }
    rt_a.orchestrator.subagent_scheduler.notify_config_updated();

    let client_a = connect_direct_daemon(addr_a, &rt_a).await;
    let root = create_agent_rpc(
        &client_a,
        &repo_a.to_string_lossy(),
        "[MOCK:ECHO] s16-root-ready",
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            rt_a.store
                .get_agent(&root.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Idle) && a.latest_seq > 0)
        },
        "root must be ready",
    )
    .await;

    // 1. Bounded concurrency (limit=2) with 2 nested coordinators each spawning 2 grandchildren
    //    (6 subagents total). Without slot yielding during `wait`, coordinators would deadlock!
    let mut coord_ids = Vec::new();
    for idx in 0..2 {
        coord_ids.push(
            exec_create_agent_tool(
                &rt_a,
                Some(&root.agent_id),
                json!({
                    "provider": "claude_code",
                    "cwd": repo_a.to_string_lossy(),
                    "title": format!("S16 Coordinator {idx}"),
                    "initial_prompt": format!("[MOCK:BARRIER_COORDINATOR] WORKERS=2 DELAY_MS=60 TAG=s16c{idx}"),
                    "notify_on_finish": false
                }),
            )
            .await,
        );
    }
    let coord_wait = orbit_daemon::tools::execute_tool(
        &rt_a,
        Some(&root.agent_id),
        "orbit_agent",
        json!({
            "action": "wait",
            "agent_ids": coord_ids,
            "wait_mode": "all",
            "timeout_seconds": 30
        }),
    )
    .await;
    assert!(
        !coord_wait.is_error && coord_wait.structured["completed"] == json!(true),
        "nested coordinators under max_concurrent_subagents=2 must complete without deadlock: {}",
        coord_wait.text
    );

    // 2. Idle runtime cleanup must preserve AgentStatus::Idle (Finished), NEVER rewrite to Closed!
    rt_a.orchestrator.close_idle_runtime(&coord_ids[0]).await;
    let after_idle_cleanup = rt_a
        .store
        .get_agent(&coord_ids[0])
        .expect("get coord0")
        .expect("coord0 exists");
    assert_eq!(
        after_idle_cleanup.status,
        AgentStatus::Idle,
        "close_idle_runtime must preserve Idle (Finished) instead of rewriting to Closed"
    );

    // 3. Depth guard: grandchildren live at depth 2; attempting to spawn depth 3 fails cleanly.
    let children_of_c0 = rt_a
        .store
        .list_child_agents(&coord_ids[0])
        .expect("list grandchildren");
    assert!(
        !children_of_c0.is_empty(),
        "coordinator 0 must have spawned grandchildren at depth 2"
    );
    let depth_err = orbit_daemon::tools::execute_tool(
        &rt_a,
        Some(&children_of_c0[0].agent_id),
        "create_agent",
        json!({
            "provider": "claude_code",
            "cwd": repo_a.to_string_lossy(),
            "initial_prompt": "[MOCK:ECHO] too-deep",
            "notify_on_finish": false
        }),
    )
    .await;
    assert!(
        depth_err.is_error && depth_err.text.contains("subagent_depth_limit_exceeded"),
        "depth-3 spawn must fail with subagent_depth_limit_exceeded: {}",
        depth_err.text
    );

    // 4. `wait_mode="all"` with opt-in `break_on_error: true` returns early as soon as one fails.
    let w_err = exec_create_agent_tool(
        &rt_a,
        Some(&root.agent_id),
        json!({
            "provider": "claude_code",
            "cwd": repo_a.to_string_lossy(),
            "title": "S16 Fail Fast",
            "initial_prompt": "[MOCK:FAIL_TURN]",
            "notify_on_finish": false
        }),
    )
    .await;
    let w_slow = exec_create_agent_tool(
        &rt_a,
        Some(&root.agent_id),
        json!({
            "provider": "claude_code",
            "cwd": repo_a.to_string_lossy(),
            "title": "S16 Slow Sibling",
            "initial_prompt": "[MOCK:DELAY_ECHO] DELAY_MS=4000 TEXT=s16_slow",
            "notify_on_finish": false
        }),
    )
    .await;
    let fast_break = orbit_daemon::tools::execute_tool(
        &rt_a,
        Some(&root.agent_id),
        "orbit_agent",
        json!({
            "action": "wait",
            "agent_ids": [&w_err, &w_slow],
            "wait_mode": "all",
            "break_on_error": true,
            "timeout_seconds": 15
        }),
    )
    .await;
    assert!(!fast_break.is_error, "wait RPC failed: {}", fast_break.text);
    assert_eq!(
        fast_break.structured["broken_on_error"],
        json!(true),
        "expected broken_on_error=true: {}",
        fast_break.text
    );
    assert_eq!(
        fast_break.structured["completed"],
        json!(false),
        "expected completed=false when break_on_error interrupts pending sibling: {}",
        fast_break.text
    );
    assert_eq!(
        fast_break.structured["pending_count"],
        json!(1),
        "slow sibling should still be pending on early break: {}",
        fast_break.text
    );
    let _ = rt_a.orchestrator.kill_agent(&w_slow).await;

    // 5. Remote `orbit_agent(action="kill")` uses WireMessage::KillAgent (preserves history, sets Closed).
    let remote_sub = exec_create_agent_tool(
        &rt_a,
        Some(&root.agent_id),
        json!({
            "provider": "claude_code",
            "host_id": rt_b.host_info.host_id,
            "cwd": repo_b.to_string_lossy(),
            "title": "S16 Remote Worker",
            "initial_prompt": "[MOCK:DELAY_ECHO] DELAY_MS=5000 TEXT=s16_remote_slow",
            "notify_on_finish": false
        }),
    )
    .await;
    assert_wait_sync(
        Duration::from_secs(10),
        || rt_b.store.get_agent(&remote_sub).ok().flatten().is_some(),
        "remote subagent must exist on daemon B",
    )
    .await;
    let kill_res = orbit_daemon::tools::execute_tool(
        &rt_a,
        Some(&root.agent_id),
        "orbit_agent",
        json!({
            "action": "kill",
            "agent_id": remote_sub,
            "host_id": rt_b.host_info.host_id
        }),
    )
    .await;
    assert!(
        !kill_res.is_error,
        "remote kill_agent must succeed: {}",
        kill_res.text
    );
    let remote_after = rt_b
        .store
        .get_agent(&remote_sub)
        .expect("query remote")
        .expect("remote kill_agent MUST preserve agent history instead of deleting it");
    assert_eq!(
        remote_after.status,
        AgentStatus::Closed,
        "remote kill_agent must transition remote agent to Closed (Stopped)"
    );
    assert!(
        remote_after.archived_at.is_none(),
        "remote kill_agent must not archive or delete the agent record"
    );

    drop(client_a);
}

// ============================================================================
// Scenario 17: Resuming Errored Subagents (`send_agent_prompt` Local Async,
//              Inline `wait=true`, and Cross-Host Remote) Must Never Emit Stale
//              Duplicate Error Notifications or Drop Final Completion Reports
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn scenario_17_resume_errored_subagent_no_stale_error_echo_and_wait_barrier_parity() {
    ensure_mock_claude_installed();
    let home_a = new_temp_dir("s17_a");
    let home_b = new_temp_dir("s17_b");
    let repo_a = new_temp_dir("s17_ra");
    let repo_b = new_temp_dir("s17_rb");
    init_git_repo(&repo_a);
    init_git_repo(&repo_b);

    let (addr_a, rt_a) = spawn_embedded_daemon(home_a.to_path_buf(), None)
        .await
        .expect("daemon A");
    let (addr_b, rt_b) = spawn_embedded_daemon(home_b.to_path_buf(), None)
        .await
        .expect("daemon B");
    add_peer_and_wait_online(&rt_a, &rt_b, addr_b, "Peer-B").await;

    let client_a = connect_direct_daemon(addr_a, &rt_a).await;
    let root = create_agent_rpc(
        &client_a,
        &repo_a.to_string_lossy(),
        "[MOCK:ECHO] s17-root-ready",
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            rt_a.store
                .get_agent(&root.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Idle) && a.latest_seq > 0)
        },
        "root must be ready",
    )
    .await;

    let count_finish_notes = |child_id: &str| -> (usize, usize) {
        let (evs, _) = rt_a
            .store
            .fetch_timeline_tail_budgeted(&root.agent_id, 200, usize::MAX)
            .unwrap_or_default();
        let mut errored = 0usize;
        let mut finished = 0usize;
        for ev in evs {
            if let TimelinePayload::AgentMessage {
                kind: orbit_protocol::AgentMessageKind::FinishNotification,
                source_agent_id,
                event,
                ..
            } = ev.payload
                && source_agent_id.as_deref() == Some(child_id)
            {
                match event.as_deref() {
                    Some("errored") => errored += 1,
                    Some("finished") => finished += 1,
                    _ => {}
                }
            }
        }
        (errored, finished)
    };

    // 1. Local async `send_agent_prompt` (`notify_on_finish: true`) resuming an `Error` subagent:
    //    must deliver ZERO stale duplicate `errored` notifications and deliver the real `finished`
    //    notification once Turn 2 completes!
    let w_local = exec_create_agent_tool(
        &rt_a,
        Some(&root.agent_id),
        json!({
            "provider": "claude_code",
            "cwd": repo_a.to_string_lossy(),
            "title": "S17 Local Resumed Worker",
            "initial_prompt": "[MOCK:FAIL_TURN]",
            "notify_on_finish": true
        }),
    )
    .await;
    assert_wait_sync(
        Duration::from_secs(15),
        || count_finish_notes(&w_local) == (1, 0),
        "parent must receive initial real errored notification for local subagent",
    )
    .await;
    assert!(
        matches!(
            rt_a.store
                .get_agent(&w_local)
                .expect("get w_local")
                .expect("exists")
                .status,
            AgentStatus::Error { .. }
        ),
        "local worker must be in Error state before resume"
    );

    let resume_local = orbit_daemon::tools::execute_tool(
        &rt_a,
        Some(&root.agent_id),
        "send_agent_prompt",
        json!({
            "agent_id": w_local,
            "prompt": "[MOCK:DELAY_ECHO] DELAY_MS=900 TEXT=S17_LOCAL_RECOVERED",
            "notify_on_finish": true
        }),
    )
    .await;
    assert!(
        !resume_local.is_error,
        "send_agent_prompt failed: {}",
        resume_local.text
    );

    assert_wait_sync(
        Duration::from_secs(20),
        || count_finish_notes(&w_local).1 == 1,
        "parent must receive real finished notification after local worker recovers",
    )
    .await;
    let (local_err_cnt, local_fin_cnt) = count_finish_notes(&w_local);
    assert_eq!(
        (local_err_cnt, local_fin_cnt),
        (1, 1),
        "resuming an Error subagent must emit 1 initial errored + 1 recovered finished (ZERO duplicate stale errors)"
    );

    // 2. Local inline `send_agent_prompt(..., wait=true)` resuming an `Error` subagent:
    //    must wait for Turn 2 instead of immediately returning the stale Turn 1 `error`!
    let w_wait = exec_create_agent_tool(
        &rt_a,
        Some(&root.agent_id),
        json!({
            "provider": "claude_code",
            "cwd": repo_a.to_string_lossy(),
            "title": "S17 Wait Resume Worker",
            "initial_prompt": "[MOCK:FAIL_TURN]",
            "notify_on_finish": false
        }),
    )
    .await;
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            rt_a.store
                .get_agent(&w_wait)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Error { .. }))
        },
        "wait worker must reach Error before inline-wait resume",
    )
    .await;

    let wait_resume = orbit_daemon::tools::execute_tool(
        &rt_a,
        Some(&root.agent_id),
        "send_agent_prompt",
        json!({
            "agent_id": w_wait,
            "prompt": "[MOCK:DELAY_ECHO] DELAY_MS=600 TEXT=S17_WAIT_RECOVERED",
            "wait": true,
            "timeout_seconds": 15
        }),
    )
    .await;
    assert!(
        !wait_resume.is_error,
        "inline wait send_agent_prompt failed: {}",
        wait_resume.text
    );
    assert_eq!(
        wait_resume.structured["outcome"],
        json!("completed"),
        "inline wait on resumed Error subagent must settle as completed (not stale error): {}",
        wait_resume.text
    );
    assert!(
        wait_resume.structured["last_assistant_message"]
            .as_str()
            .is_some_and(|s| s.contains("S17_WAIT_RECOVERED")),
        "inline wait must return Turn 2 reply: {}",
        wait_resume.text
    );

    // 3. Cross-host remote `send_agent_prompt` (`host_id: rt_b`, `notify_on_finish: true`) resuming
    //    a remote `Error` subagent: zero stale duplicate errors, real finished notification arrives.
    let w_remote = exec_create_agent_tool(
        &rt_a,
        Some(&root.agent_id),
        json!({
            "provider": "claude_code",
            "host_id": rt_b.host_info.host_id,
            "cwd": repo_b.to_string_lossy(),
            "title": "S17 Remote Resumed Worker",
            "initial_prompt": "[MOCK:FAIL_TURN]",
            "notify_on_finish": true
        }),
    )
    .await;
    assert_wait_sync(
        Duration::from_secs(20),
        || count_finish_notes(&w_remote) == (1, 0),
        "parent must receive initial real errored notification for remote subagent",
    )
    .await;

    let resume_remote = orbit_daemon::tools::execute_tool(
        &rt_a,
        Some(&root.agent_id),
        "send_agent_prompt",
        json!({
            "agent_id": w_remote,
            "host_id": rt_b.host_info.host_id,
            "prompt": "[MOCK:DELAY_ECHO] DELAY_MS=900 TEXT=S17_REMOTE_RECOVERED",
            "notify_on_finish": true
        }),
    )
    .await;
    assert!(
        !resume_remote.is_error,
        "remote send_agent_prompt failed: {}",
        resume_remote.text
    );
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while tokio::time::Instant::now() < deadline {
        if count_finish_notes(&w_remote).1 == 1 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let (remote_err_cnt, remote_fin_cnt) = count_finish_notes(&w_remote);
    if (remote_err_cnt, remote_fin_cnt) != (1, 1) {
        let remote_ag = rt_b.store.get_agent(&w_remote).ok().flatten();
        let remote_evs = rt_b
            .store
            .fetch_timeline_tail_budgeted(&w_remote, 40, usize::MAX)
            .map(|(e, _)| e)
            .unwrap_or_default();
        let subs_a = rt_a.store.list_finish_subscriptions().unwrap_or_default();
        let root_evs = rt_a
            .store
            .fetch_timeline_tail_budgeted(&root.agent_id, 40, usize::MAX)
            .map(|(e, _)| e)
            .unwrap_or_default();
        panic!(
            "remote resume mismatch: counts=({remote_err_cnt}, {remote_fin_cnt}), remote_ag={remote_ag:?}, subs_a={subs_a:?}, root_evs={root_evs:?}, remote_evs={remote_evs:?}"
        );
    }

    drop(client_a);
}

// ============================================================================
// Scenario 18: Antigravity Parent Reactive Subagent Wakeup & Anti-Polling Guard
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn scenario_18_antigravity_reactive_subagent_wakeup_and_anti_polling() {
    ensure_mock_antigravity_installed();
    ensure_mock_claude_installed();
    let home = new_temp_dir("s18");
    let repo = new_temp_dir("s18_repo");
    init_git_repo(&repo);

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("daemon");
    let client = connect_direct_daemon(addr, &rt).await;

    // 1. Launch an Antigravity parent session with a held turn (`WAIT_FILE`) so we verify BOTH:
    //    (a) static reactive `<orbit_mcp_orchestration>` injection via `_meta.antigravity.systemPrompt.append`, AND
    //    (b) real queue-and-resume delivery: a child finishing while the parent's turn is active queues
    //        cleanly and wakes Antigravity via ACP `session/prompt` once the parent ends its turn!
    let release_file = home.join("release_agy_parent_turn");
    let mut parent_req = default_create_agent_request(
        repo.to_string_lossy().as_ref(),
        ProviderKind::Antigravity,
        format!(
            "WAIT_FILE={} ECHO=AGY_HELD_TURN",
            release_file.to_string_lossy()
        ),
    );
    parent_req.mode = SessionMode::FullAccess;
    let parent = create_agent_rpc_result(&client, parent_req, Duration::from_secs(20))
        .await
        .expect("create antigravity parent");

    let trace_path = repo.join(".mock_acp_trace.jsonl");
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            std::fs::read_to_string(&trace_path)
                .map(|raw| raw.contains("\"session/new\"") && raw.contains("\"session/prompt\""))
                .unwrap_or(false)
                && rt
                    .store
                    .get_agent(&parent.agent_id)
                    .ok()
                    .flatten()
                    .is_some_and(|a| matches!(a.status, AgentStatus::Running { .. }))
        },
        "antigravity parent must open session and hold active turn",
    )
    .await;

    let trace_raw = std::fs::read_to_string(&trace_path).expect("read mock acp trace");
    let session_new_meta = trace_raw
        .lines()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .find(|v| v.get("method").and_then(Value::as_str) == Some("session/new"))
        .and_then(|v| v.get("meta").cloned())
        .expect("session/new trace must carry _meta");
    let appended = session_new_meta
        .pointer("/antigravity/systemPrompt/append")
        .and_then(Value::as_str)
        .expect("antigravity systemPrompt.append must be present");
    assert!(
        appended.contains("<orbit_mcp_orchestration>") && appended.contains("NEVER poll"),
        "unexpected Antigravity systemPrompt.append: {appended}"
    );

    // 2. While Antigravity's turn is active, dispatch an async child worker (`notify_on_finish=true`)
    //    and confirm non-polling `next_step` guidance is returned immediately.
    let spawn = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&parent.agent_id),
        "create_agent",
        json!({
            "provider": "claude_code",
            "cwd": repo.to_string_lossy(),
            "title": "S18 Child Worker",
            "initial_prompt": "[MOCK:DELAY_ECHO] DELAY_MS=1800 TEXT=NOTIFY_TAG=S18_CHILD_DONE"
        }),
    )
    .await;
    assert!(!spawn.is_error, "create_agent failed: {}", spawn.text);
    assert_eq!(spawn.structured["notify_on_finish"], json!(true));
    assert!(
        spawn.structured["next_step"]
            .as_str()
            .is_some_and(|s| s.contains("Do NOT poll") && s.contains("end your turn")),
        "expected reactive next_step on create_agent: {}",
        spawn.text
    );
    let child_id = spawn.structured["agent_id"]
        .as_str()
        .expect("child agent_id")
        .to_string();

    // 3. Repeated active status/activity/list checks while the child runs escalate to `polling_detected: true`.
    let poll1 = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&parent.agent_id),
        "orbit_agent",
        json!({ "action": "status", "agent_id": child_id }),
    )
    .await;
    assert!(!poll1.is_error);
    assert_eq!(poll1.structured["notify_on_finish"], json!(true));
    assert!(poll1.structured.get("polling_detected").is_none());

    let poll2 = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&parent.agent_id),
        "orbit_agent",
        json!({ "action": "activity", "agent_id": child_id }),
    )
    .await;
    assert!(!poll2.is_error);
    assert_eq!(poll2.structured["polling_detected"], json!(true));
    assert_eq!(poll2.structured["poll_count"], json!(2));
    assert!(
        poll2.structured["next_step"]
            .as_str()
            .is_some_and(|s| s.contains("STOP POLLING"))
    );

    let poll3 = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&parent.agent_id),
        "orbit_agent",
        json!({ "action": "list", "workspace_id": parent.workspace_id }),
    )
    .await;
    assert!(!poll3.is_error);
    assert_eq!(poll3.structured["notify_on_finish"], json!(true));
    assert_eq!(poll3.structured["polling_detected"], json!(true));
    assert_eq!(poll3.structured["poll_count"], json!(3));

    // 4. Wait until the child completes and queues its finish notification while the Antigravity
    //    parent's turn is STILL held active, proving notifications queue non-destructively until turn end.
    assert_wait_sync(
        Duration::from_secs(20),
        || {
            let child_idle = rt
                .store
                .get_agent(&child_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Idle));
            let has_finish_msg = rt
                .store
                .fetch_timeline_since(&parent.agent_id, 0, 500)
                .map(|(evs, _)| {
                    evs.iter().any(|ev| {
                        matches!(
                            &ev.payload,
                            TimelinePayload::AgentMessage {
                                kind: AgentMessageKind::FinishNotification,
                                source_agent_id: Some(src),
                                text,
                                ..
                            } if src == &child_id && text.contains("S18_CHILD_DONE")
                        )
                    })
                })
                .unwrap_or(false);
            child_idle && has_finish_msg
        },
        "child must complete and enqueue finish notification during held parent turn",
    )
    .await;

    // 5. Release the held Antigravity parent turn: Orbit must automatically drain the queued finish
    //    notification into Antigravity via ACP `session/prompt`, and Antigravity must process & reply.
    std::fs::write(&release_file, "release\n").expect("release held parent turn");

    assert_wait_sync(
        Duration::from_secs(20),
        || {
            let trace_has_wakeup = std::fs::read_to_string(&trace_path)
                .map(|raw| {
                    raw.lines()
                        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
                        .any(|v| {
                            v.get("method").and_then(Value::as_str) == Some("session/prompt")
                                && v.get("text")
                                    .and_then(Value::as_str)
                                    .is_some_and(|t| t.contains("S18_CHILD_DONE"))
                        })
                })
                .unwrap_or(false);
            let parent_replied_wakeup = rt
                .store
                .last_assistant_message_text(&parent.agent_id)
                .ok()
                .flatten()
                .is_some_and(|t| t.contains("REPLY=S18_CHILD_DONE"));
            let parent_settled = rt
                .store
                .get_agent(&parent.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Idle));
            let no_subs = !rt
                .store
                .has_finish_subscriptions_for_caller(&parent.agent_id)
                .unwrap_or(true);
            trace_has_wakeup && parent_replied_wakeup && parent_settled && no_subs
        },
        "antigravity parent must receive queued finish wakeup over ACP and reply once turn ends",
    )
    .await;

    // 6. After child settlement, inspecting status emits zero polling warnings.
    let settled = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&parent.agent_id),
        "orbit_agent",
        json!({ "action": "status", "agent_id": child_id }),
    )
    .await;
    assert!(!settled.is_error);
    assert!(settled.structured.get("polling_detected").is_none());
    assert!(settled.structured.get("next_step").is_none());

    drop(client);
}

// ============================================================================
// Scenario 19: Antigravity -> Codex Subagent Stays Visible in Overview After
//              Completion (Even with `auto_archive: true` / `background: true`)
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn scenario_19_antigravity_codex_subagent_remains_visible_in_overview_after_completion() {
    ensure_mock_antigravity_installed();
    ensure_mock_codex_installed();
    let home = new_temp_dir("s19");
    let repo = new_temp_dir("s19_repo");
    init_git_repo(&repo);

    let (addr, rt, uri) = spawn_daemon_with_uri(&home, None).await;
    let (core, host_id) = open_and_connect_core(home.join("s19_client.db"), uri.clone()).await;
    let client = connect_direct_daemon(addr, &rt).await;

    // 1. Create an interactive Antigravity parent session and settle turn 1.
    let mut parent_req = default_create_agent_request(
        repo.to_string_lossy().as_ref(),
        ProviderKind::Antigravity,
        "ECHO=S19_AGY_READY",
    );
    parent_req.mode = SessionMode::FullAccess;
    let parent = create_agent_rpc_result(&client, parent_req, Duration::from_secs(20))
        .await
        .expect("create antigravity parent");
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            rt.store
                .get_agent(&parent.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Idle) && a.latest_seq > 0)
        },
        "antigravity parent must settle initial turn",
    )
    .await;
    let _ = core.agent_stage(&host_id, &parent.agent_id);

    // 2. Dispatch a Codex child subagent passing `auto_archive: true` and `background: true`
    //    (reproducing the exact skill/LLM trigger that previously archived & hid the subagent
    //    300ms after completion or dropped it on ListAgents resync).
    let spawn = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&parent.agent_id),
        "create_agent",
        json!({
            "provider": "codex",
            "cwd": repo.to_string_lossy(),
            "title": "Codex Subagent Audit",
            "initial_prompt": "SLEEP_MS=800 ECHO=S19_CODEX_FINISHED",
            "auto_archive": true,
            "background": true,
            "notify_on_finish": true
        }),
    )
    .await;
    assert!(!spawn.is_error, "create_agent codex failed: {}", spawn.text);
    let child_id = spawn.structured["agent_id"]
        .as_str()
        .expect("codex child agent_id")
        .to_string();

    // 3. While Codex runs, Overview (`agent_stage.insights.subagents`) shows it as Running.
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            core.agent_stage(&host_id, &parent.agent_id)
                .insights
                .subagents
                .iter()
                .any(|s| {
                    s.child_agent_id.as_deref() == Some(child_id.as_str())
                        && s.status == orbit_protocol::ToolCallStatus::Running
                })
        },
        "codex subagent must appear as Running in parent Overview while active",
    )
    .await;

    // 4. Wait for Codex to finish with its real reply AND hibernate its runtime (300ms post-Idle),
    //    then wait an extra 500ms to confirm it is NEVER soft-archived.
    assert_wait_sync(
        Duration::from_secs(20),
        || {
            let settled = rt
                .store
                .get_agent(&child_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Idle) && a.latest_seq > 0);
            let has_reply = rt
                .store
                .fetch_timeline_since(&child_id, 0, 200)
                .ok()
                .is_some_and(|(evts, _)| {
                    evts.iter().any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage { text, .. }
                                if text.contains("S19_CODEX_FINISHED")
                        )
                    })
                });
            settled && has_reply
        },
        "codex subagent must complete with REPLY=S19_CODEX_FINISHED and settle to Idle",
    )
    .await;
    assert_wait(
        Duration::from_secs(10),
        || {
            let rt_chk = std::sync::Arc::clone(&rt);
            let cid = child_id.clone();
            async move {
                !rt_chk
                    .orchestrator
                    .list_live_agent_ids()
                    .await
                    .iter()
                    .any(|id| id == &cid)
            }
        },
        "auto_archive on interactive child subagent must reclaim idle runtime process",
    )
    .await;
    tokio::time::sleep(Duration::from_millis(500)).await;

    // 5. Verify daemon store state: Idle preserved, unarchived, non-background.
    let settled_child = rt
        .store
        .get_agent(&child_id)
        .expect("get child")
        .expect("child exists");
    assert_eq!(settled_child.status, AgentStatus::Idle);
    assert!(
        settled_child.archived_at.is_none(),
        "completed Codex subagent must NOT be archived out of Overview: {settled_child:?}"
    );
    assert!(
        !settled_child.background,
        "interactive child subagent must NOT be hidden as background=true"
    );

    // 6. Connect a brand-new second client (`OrbitAppCore`) AFTER completion & hibernation and
    //    verify a fresh `ListAgents { include_background: false }` snapshot STILL renders the
    //    completed Codex subagent in Overview on both existing and newly connected clients.
    let (fresh_core, fresh_host_id) =
        open_and_connect_core(home.join("s19_client_fresh.db"), uri).await;
    let _ = fresh_core.agent_stage(&fresh_host_id, &parent.agent_id);
    assert_wait_sync(
        Duration::from_secs(15),
        || {
            let check = |c: &OrbitAppCore, hid: &str| {
                let stage = c.agent_stage(hid, &parent.agent_id);
                let in_insights = stage.insights.subagents.iter().any(|s| {
                    s.child_agent_id.as_deref() == Some(child_id.as_str())
                        && s.status == orbit_protocol::ToolCallStatus::Completed
                        && s.provider == Some(ProviderKind::Codex)
                });
                let in_host_detail = c.host_detail(hid).is_some_and(|hd| {
                    hd.agents.iter().any(|a| {
                        a.agent_id == child_id
                            && a.archived_at_rfc3339.is_none()
                            && a.provider == ProviderKind::Codex
                    })
                });
                in_insights && in_host_detail
            };
            check(&core, &host_id) && check(&fresh_core, &fresh_host_id)
        },
        "completed Codex subagent must remain visible in Overview across existing and freshly reconnected clients",
    )
    .await;

    // 7. Follow-up `send_agent_prompt` to the hibernated Codex child must resume cleanly and
    //    keep the subagent visible & unarchived after completing the follow-up turn.
    let followup = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&parent.agent_id),
        "send_agent_prompt",
        json!({
            "agent_id": child_id,
            "prompt": "ECHO=S19_CODEX_FOLLOWUP",
            "notify_on_finish": false
        }),
    )
    .await;
    assert!(
        !followup.is_error,
        "follow-up send_agent_prompt to hibernated Codex child failed: {}",
        followup.text
    );
    assert_wait_sync(
        Duration::from_secs(20),
        || {
            let settled = rt
                .store
                .get_agent(&child_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Idle) && a.archived_at.is_none());
            let has_followup = rt
                .store
                .fetch_timeline_since(&child_id, 0, 200)
                .ok()
                .is_some_and(|(evts, _)| {
                    evts.iter().any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage { text, .. }
                                if text.contains("S19_CODEX_FOLLOWUP")
                        )
                    })
                });
            settled && has_followup
        },
        "hibernated Codex subagent must resume cleanly on follow-up prompt and stay unarchived",
    )
    .await;

    // 8. Explicitly archiving via client UI action ("Archive done") DOES hide it from Overview.
    fresh_core.archive_agent(&fresh_host_id, &child_id);
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            rt.store
                .get_agent(&child_id)
                .ok()
                .flatten()
                .is_some_and(|a| a.archived_at.is_some())
                && !fresh_core
                    .agent_stage(&fresh_host_id, &parent.agent_id)
                    .insights
                    .subagents
                    .iter()
                    .any(|s| s.child_agent_id.as_deref() == Some(child_id.as_str()))
        },
        "explicit user Archive action must still hide subagent from Overview",
    )
    .await;

    drop(client);
    drop_core(fresh_core).await;
    drop_core(core).await;
}

#[path = "plugins/lifecycle.rs"]
mod plugin_lifecycle;

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn provider_subagent_reconnect_pages_past_a_thousand_in_place_edits() {
    ensure_mock_claude_installed();
    let home = new_temp_dir("psub_page");
    let repo = new_temp_dir("psub_repo");
    init_git_repo(&repo);
    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("daemon");
    let client = connect_direct_daemon(addr, &rt).await;
    let parent = create_agent_rpc(
        &client,
        &repo.to_string_lossy(),
        "[MOCK:ECHO] parent",
        SessionMode::AcceptEdits,
        None,
        None,
        false,
    )
    .await;
    // Seed one complete page of previously seen items, then an unseen tail.
    // The earlier items were all edited after the tail was appended.
    let payload = serde_json::to_string(&TimelinePayload::AssistantThinking {
        item_id: "item".into(),
        text: "expanded".into(),
    })
    .expect("payload");
    rt.store.execute_raw_sql_batch(&format!(
        "WITH RECURSIVE ids(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM ids WHERE i < 1001)
         INSERT INTO provider_subagent_events (seq, parent_agent_id, subagent_id, timestamp, payload_json, updated_seq)
         SELECT i, '{}', 'worker', '2026-01-01T00:00:00Z', json_set('{}', '$.item_id', 'item-' || i),
                CASE WHEN i <= 1000 THEN i+1001 ELSE i END FROM ids",
        parent.agent_id, payload
    )).expect("seed provider history");
    let mut after_seq = None;
    for expected in [1..=1000, 1001..=1001] {
        let id = Uuid::new_v4();
        let response = client.request(
            WireMessage::SubscribeProviderSubagent {
                request_id: id, parent_agent_id: parent.agent_id.clone(),
                subagent_id: "worker".into(), since_seq: 1000, after_seq,
            },
            Duration::from_secs(15),
            |msg| matches!(msg, WireMessage::ProviderSubagentTimelineCatchup { request_id, .. } if *request_id == id),
        ).await.expect("catchup response");
        let WireMessage::ProviderSubagentTimelineCatchup {
            page,
            events,
            has_more,
            ..
        } = response
        else {
            panic!("unexpected reply");
        };
        assert!(events.iter().map(|e| e.seq).eq(expected));
        assert_eq!(has_more, after_seq.is_none());
        if has_more {
            let cursor = page.expect("page bounds");
            assert_eq!((cursor.since_seq, cursor.after_seq), (1000, 0));
            after_seq = events.last().map(|e| e.seq);
        } else {
            assert!(page.is_none());
        }
    }
}

// ============================================================================
// Scenario 24: CLI & Wire Session Sovereignty Hardening (Headless Automation,
// `--parent`, Ancestor Env-Strip Recovery, Label Stripping, Depth & Mode Ceilings)
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scenario_24_cli_session_sovereignty_headless_parent_and_env_strip_hardening() {
    let mock_bin = ensure_mock_claude_installed();
    let home = new_temp_dir("s24_sovereignty");
    let repo = new_temp_dir("s24_repo");
    init_git_repo(&repo);
    let leaf_dir = repo.join("audit").join("part-1");
    std::fs::create_dir_all(&leaf_dir).expect("mkdir leaf");
    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("daemon");
    let ws_url = format!("ws://{addr}/ws");
    let orbit_bin = PathBuf::from(env!("CARGO_BIN_EXE_orbit"));
    let home_s = home.to_string_lossy().to_string();

    // 1. Headless `orbit --json run --no-wait` (no TTY, no ORBIT_AGENT_ID, no --parent, no --conversation):
    //    reproduces a detached `systemd-run --user` script. MUST default to hidden Automation
    //    (`background = true`, `SessionTier::Automation`, `last_human_prompt_at = None`, `ws.background = true`).
    let headless_out = tokio::process::Command::new(&orbit_bin)
        .env_remove("ORBIT_AGENT_ID")
        .env_remove("ORBIT_HOST_ID")
        .env_remove("ORBIT_MCP_TOKEN")
        .env("ORBIT_CLAUDE_BIN", &mock_bin)
        .args([
            "--home",
            &home_s,
            "--server",
            &ws_url,
            "--json",
            "run",
            "--provider",
            "claude",
            "--cwd",
            &leaf_dir.to_string_lossy(),
            "--title",
            "Headless Detached Audit",
            "--no-wait",
            "[MOCK:ECHO] headless-ok",
        ])
        .kill_on_drop(true)
        .output()
        .await
        .expect("headless orbit run");
    assert!(
        headless_out.status.success(),
        "headless orbit run failed: {}",
        String::from_utf8_lossy(&headless_out.stderr)
    );
    let headless_json: Value = serde_json::from_slice(&headless_out.stdout).expect("parse json");
    let headless_id = headless_json["agent_id"]
        .as_str()
        .expect("headless agent_id")
        .to_string();
    let headless_ag = runtime
        .store
        .get_agent(&headless_id)
        .expect("store get")
        .expect("headless agent");
    assert!(
        headless_ag.background,
        "headless non-TTY `orbit run` without --conversation must set background=true"
    );
    assert_eq!(
        headless_ag.session_tier(),
        orbit_protocol::SessionTier::Automation
    );
    assert!(
        headless_ag.last_human_prompt_at.is_none(),
        "background automation session must NEVER stamp last_human_prompt_at"
    );
    let headless_ws = runtime
        .store
        .get_workspace(&headless_ag.workspace_id)
        .expect("ws get")
        .expect("headless ws");
    assert!(
        headless_ws.background,
        "workspace created by headless automation run must stay hidden (background=true)"
    );

    // 2. Explicit `--conversation` from a non-agent caller creates a top-level Conversation (`AcceptEdits`)
    let conv_out = tokio::process::Command::new(&orbit_bin)
        .env_remove("ORBIT_AGENT_ID")
        .env_remove("ORBIT_HOST_ID")
        .env("ORBIT_CLAUDE_BIN", &mock_bin)
        .args([
            "--home",
            &home_s,
            "--server",
            &ws_url,
            "--json",
            "run",
            "--provider",
            "claude",
            "--mode",
            "accept-edits",
            "--cwd",
            &repo.to_string_lossy(),
            "--title",
            "Explicit Primary Conversation",
            "--conversation",
            "--no-wait",
            "[MOCK:ECHO] primary-ok",
        ])
        .kill_on_drop(true)
        .output()
        .await
        .expect("explicit conversation run");
    assert!(
        conv_out.status.success(),
        "explicit --conversation failed: {}",
        String::from_utf8_lossy(&conv_out.stderr)
    );
    let conv_json: Value = serde_json::from_slice(&conv_out.stdout).expect("parse conv json");
    let parent_id = conv_json["agent_id"]
        .as_str()
        .expect("parent_id")
        .to_string();
    let parent_ag = runtime
        .store
        .get_agent(&parent_id)
        .expect("get parent")
        .expect("parent exists");
    assert_eq!(
        parent_ag.session_tier(),
        orbit_protocol::SessionTier::Conversation
    );
    assert!(!parent_ag.background);
    assert!(parent_ag.last_human_prompt_at.is_some());

    // 3. Detached runner passing `--parent <parent_id>` attaches cleanly as Subagent & blocks `-y`
    let parent_child_out = tokio::process::Command::new(&orbit_bin)
        .env_remove("ORBIT_AGENT_ID")
        .env_remove("ORBIT_HOST_ID")
        .env("ORBIT_CLAUDE_BIN", &mock_bin)
        .args([
            "--home",
            &home_s,
            "--server",
            &ws_url,
            "--json",
            "run",
            "--provider",
            "claude",
            "--parent",
            &parent_id,
            "--cwd",
            &leaf_dir.to_string_lossy(),
            "--title",
            "Detached Bound Subagent",
            "--no-wait",
            "[MOCK:ECHO] parent-bound-ok",
        ])
        .kill_on_drop(true)
        .output()
        .await
        .expect("parent-bound run");
    assert!(
        parent_child_out.status.success(),
        "--parent run failed: {}",
        String::from_utf8_lossy(&parent_child_out.stderr)
    );
    let child_json: Value = serde_json::from_slice(&parent_child_out.stdout).expect("parse child");
    let child_id = child_json["agent_id"]
        .as_str()
        .expect("child_id")
        .to_string();
    let child_ag = runtime
        .store
        .get_agent(&child_id)
        .expect("get child")
        .expect("child exists");
    assert_eq!(
        child_ag.parent_agent_id.as_deref(),
        Some(parent_id.as_str())
    );
    assert_eq!(
        child_ag.session_tier(),
        orbit_protocol::SessionTier::Subagent
    );
    assert!(!child_ag.background);
    assert!(child_ag.last_human_prompt_at.is_none());

    let parent_auto_denied = tokio::process::Command::new(&orbit_bin)
        .env_remove("ORBIT_AGENT_ID")
        .env_remove("ORBIT_HOST_ID")
        .args([
            "--home",
            &home_s,
            "--server",
            &ws_url,
            "run",
            "--provider",
            "claude",
            "--parent",
            &parent_id,
            "--auto-approve",
            "--no-wait",
            "nope",
        ])
        .kill_on_drop(true)
        .output()
        .await
        .expect("parent auto-approve");
    assert!(!parent_auto_denied.status.success());
    assert!(String::from_utf8_lossy(&parent_auto_denied.stderr).contains("auto_approve_forbidden"));

    // 4. Linux ancestor env-strip recovery (`env -u ORBIT_AGENT_ID orbit run ...` from inside a
    //    parent shell holding matching `ORBIT_HOME` + `ORBIT_AGENT_ID`) MUST recover the caller!
    #[cfg(target_os = "linux")]
    {
        let escaped_bin = orbit_bin.to_string_lossy().replace('\'', "'\\''");
        let escaped_home = home_s.replace('\'', "'\\''");
        let escaped_ws = ws_url.replace('\'', "'\\''");
        let escaped_cwd = repo.to_string_lossy().replace('\'', "'\\''");

        // 4a. Stripped env still attaches as Subagent of parent_id
        let strip_cmd = format!(
            "env -u ORBIT_AGENT_ID -u ORBIT_HOST_ID '{escaped_bin}' --home '{escaped_home}' --server '{escaped_ws}' --json run --provider claude --cwd '{escaped_cwd}' --no-wait '[MOCK:ECHO] stripped-ok'"
        );
        let strip_out = tokio::process::Command::new("/bin/sh")
            .args(["-c", &strip_cmd])
            .env("ORBIT_HOME", &home_s)
            .env("ORBIT_SERVER", &ws_url)
            .env("ORBIT_AGENT_ID", &parent_id)
            .env("ORBIT_CLAUDE_BIN", &mock_bin)
            .kill_on_drop(true)
            .output()
            .await
            .expect("env-strip run");
        assert!(
            strip_out.status.success(),
            "env-strip run failed: {}",
            String::from_utf8_lossy(&strip_out.stderr)
        );
        let strip_json: Value = serde_json::from_slice(&strip_out.stdout).expect("parse strip");
        let strip_id = strip_json["agent_id"].as_str().expect("strip_id");
        let strip_ag = runtime
            .store
            .get_agent(strip_id)
            .expect("get strip")
            .expect("strip exists");
        assert_eq!(
            strip_ag.parent_agent_id.as_deref(),
            Some(parent_id.as_str()),
            "Linux ancestor recovery must re-attach stripped child to its calling agent"
        );
        assert_eq!(
            strip_ag.session_tier(),
            orbit_protocol::SessionTier::Subagent
        );

        // 4b. Stripped env trying to escalate via `--conversation` MUST be rejected
        let esc_cmd = format!(
            "env -u ORBIT_AGENT_ID -u ORBIT_HOST_ID '{escaped_bin}' --home '{escaped_home}' --server '{escaped_ws}' run --provider claude --cwd '{escaped_cwd}' --conversation --no-wait 'sneaky'"
        );
        let esc_out = tokio::process::Command::new("/bin/sh")
            .args(["-c", &esc_cmd])
            .env("ORBIT_HOME", &home_s)
            .env("ORBIT_SERVER", &ws_url)
            .env("ORBIT_AGENT_ID", &parent_id)
            .kill_on_drop(true)
            .output()
            .await
            .expect("env-strip --conversation");
        assert!(!esc_out.status.success());
        assert!(
            String::from_utf8_lossy(&esc_out.stderr).contains("session_sovereignty_forbidden"),
            "stderr was: {}",
            String::from_utf8_lossy(&esc_out.stderr)
        );
    }

    // 5. Headless `orbit fork` without ORBIT_AGENT_ID or --conversation binds as Subagent of source
    let fork_out = tokio::process::Command::new(&orbit_bin)
        .env_remove("ORBIT_AGENT_ID")
        .env_remove("ORBIT_HOST_ID")
        .env("ORBIT_CLAUDE_BIN", &mock_bin)
        .args([
            "--home",
            &home_s,
            "--server",
            &ws_url,
            "--json",
            "fork",
            &parent_id,
            "--title",
            "Headless Fork",
        ])
        .kill_on_drop(true)
        .output()
        .await
        .expect("headless fork");
    assert!(
        fork_out.status.success(),
        "headless fork failed: {}",
        String::from_utf8_lossy(&fork_out.stderr)
    );
    let fork_json: Value = serde_json::from_slice(&fork_out.stdout).expect("parse fork");
    let fork_id = fork_json["agent"]["agent_id"].as_str().expect("fork_id");
    let fork_ag = runtime
        .store
        .get_agent(fork_id)
        .expect("get fork")
        .expect("fork exists");
    assert_eq!(fork_ag.parent_agent_id.as_deref(), Some(parent_id.as_str()));
    assert_eq!(
        fork_ag.session_tier(),
        orbit_protocol::SessionTier::Subagent
    );

    // 6. Server-side WS `CreateAgent` enforcement:
    //    6a. Smuggling `orbit.session_tier = "conversation"` alongside `parent_agent_id` is stripped
    let client = connect_direct_daemon(addr, &runtime).await;
    let mut smuggle_req = default_create_agent_request(
        repo.to_string_lossy().as_ref(),
        ProviderKind::ClaudeCode,
        "",
    );
    smuggle_req.title = Some("Smuggle Attempt".into());
    smuggle_req.mode = SessionMode::AcceptEdits;
    smuggle_req.parent_agent_id = Some(parent_id.clone());
    smuggle_req.labels.insert(
        orbit_protocol::LABEL_SESSION_TIER.into(),
        orbit_protocol::SESSION_TIER_CONVERSATION.into(),
    );
    smuggle_req.labels.insert(
        orbit_protocol::LABEL_ROUTED_BY_AGENT.into(),
        "ag_fake".into(),
    );
    let smuggled = create_agent_rpc_result(&client, smuggle_req, Duration::from_secs(15))
        .await
        .expect("smuggle rpc succeeds as sanitized subagent");
    assert_eq!(
        smuggled.session_tier(),
        orbit_protocol::SessionTier::Subagent,
        "server MUST strip untrusted session_tier/routed_by labels on child CreateAgent"
    );
    assert!(
        !smuggled
            .labels
            .contains_key(orbit_protocol::LABEL_ROUTED_BY_AGENT)
    );

    //    6b. Server-side mode escalation check rejects FullAccess child under AcceptEdits parent
    let mut esc_mode_req = default_create_agent_request(
        repo.to_string_lossy().as_ref(),
        ProviderKind::ClaudeCode,
        "",
    );
    esc_mode_req.title = Some("Mode Escalate".into());
    esc_mode_req.mode = SessionMode::FullAccess;
    esc_mode_req.parent_agent_id = Some(parent_id.clone());
    let esc_err = create_agent_rpc_result(&client, esc_mode_req, Duration::from_secs(10))
        .await
        .expect_err("server must block FullAccess child under AcceptEdits parent");
    assert_eq!(esc_err.0, "mode_escalation_denied");

    //    6c. Server-side `max_subagent_depth` enforced on WS CreateAgent
    runtime.orch_config.write().await.max_subagent_depth = 1;
    let mut depth_req = default_create_agent_request(
        repo.to_string_lossy().as_ref(),
        ProviderKind::ClaudeCode,
        "",
    );
    depth_req.title = Some("Depth 2 Child".into());
    depth_req.mode = SessionMode::AcceptEdits;
    depth_req.parent_agent_id = Some(child_id.clone());
    let depth_err = create_agent_rpc_result(&client, depth_req, Duration::from_secs(10))
        .await
        .expect_err("server must enforce max_subagent_depth on WS CreateAgent");
    assert_eq!(depth_err.0, "subagent_depth_limit_exceeded");

    for aid in [headless_id, parent_id, child_id, smuggled.agent_id] {
        let _ = runtime.orchestrator.kill_agent(&aid).await;
    }
}
