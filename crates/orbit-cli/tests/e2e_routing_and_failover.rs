#![cfg(unix)]
//! End-to-End Integration Tests for:
//! 1. Zero-config 10-role Task Auto-Routing (`GetTaskRoutingPolicy`, `UpdateTaskRoutingPolicy`,
//!    `ResolveTaskRoute`, and unknown custom role smooth fallback).
//! 2. Hardened Verification / QA Subagent (`RunQaVerification`, `GetQaVerification`, real
//!    sandboxed command artifacts, daemon-authoritative `mode`, and `Stale` invalidation).
//! 3. Same-Harness Multi-Account Slots (<= 3 per provider, monotonic non-reused `slot_N` IDs,
//!    honest Antigravity personal-OAuth capability rejection + GCP ADC support).
//! 4. Seamless in-place same-`agent_id` Codex failover (`slot_1` -> `slot_3` Tier-1 rollout
//!    transfer + timeline divider + concurrent sibling session preservation on `slot_1` +
//!    blocked prompt replay + `DeliveryUncertain` reconcile recovery).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;
use std::time::Duration;

use orbit_client_core::{HostSessionHandle, connect_direct};
use orbit_daemon::spawn_embedded_daemon;
use orbit_protocol::{
    AccountFailoverMode, AccountFailoverPolicy, AccountIsolationKind, AccountSlotAuthState,
    AgentStatus, ConversationFailoverStatus, FailoverReconcileAction, ProviderKind,
    QaCheckCriterion, QaVerdictStatus, SessionMode, TaskRole, TaskRouteReason, TaskRoutingPreset,
    TimelinePayload, WireMessage, WorkspaceIsolation, WorktreeCreateMode,
};
use uuid::Uuid;

static MOCK_CODEX_PATH: OnceLock<PathBuf> = OnceLock::new();

const MOCK_CODEX_SCRIPT: &str = r#"#!/usr/bin/env python3
import json
import os
import sys

if "--version" in sys.argv[1:]:
    sys.stdout.write("codex-cli 0.173.0\n")
    sys.stdout.flush()
    sys.exit(0)

codex_home = os.environ.get("CODEX_HOME", os.path.join(os.path.expanduser("~"), ".codex"))
turn_seq = 0
thread_counter = 0

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def write_rollout(thread_id, user_text, assistant_text):
    sess_dir = os.path.join(codex_home, "sessions", "2026", "12", "05")
    os.makedirs(sess_dir, exist_ok=True)
    path = os.path.join(sess_dir, f"rollout-{thread_id}.jsonl")
    records = [
        {"ordinal": 0, "type": "session_meta", "id": thread_id},
        {"ordinal": 1, "type": "response_item", "payload": {"id": "rs_secret", "type": "reasoning", "encrypted_content": "opaque"}},
        {"ordinal": 2, "type": "response_item", "payload": {"id": "u_1", "type": "message", "role": "user", "content": [{"type": "input_text", "text": user_text}]}},
        {"ordinal": 3, "type": "response_item", "payload": {"id": "a_1", "type": "message", "role": "assistant", "content": [{"type": "output_text", "text": assistant_text}]}},
    ]
    with open(path, "w", encoding="utf-8") as fh:
        for rec in records:
            fh.write(json.dumps(rec) + "\n")

while True:
    raw = sys.stdin.readline()
    if not raw:
        break
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue

    req_id = msg.get("id")
    method = msg.get("method", "")
    params = msg.get("params") or {}

    if method == "initialize":
        emit({"id": req_id, "result": {"userAgent": "mock-codex/0.173.0"}})
    elif method == "initialized":
        continue
    elif method == "thread/start":
        thread_counter += 1
        slot_tag = os.path.basename(codex_home.rstrip("/")) or "default"
        tid = f"thr_{slot_tag}_{thread_counter}"
        emit({"id": req_id, "result": {"thread": {"id": tid}}})
    elif method == "thread/resume":
        tid = params.get("threadId") or params.get("thread_id") or "thr_resumed"
        emit({"id": req_id, "result": {"thread": {"id": tid}}})
    elif method == "turn/start":
        turn_seq += 1
        tid = params.get("threadId") or "thr_1"
        turn_id = f"turn_{turn_seq}"
        text_parts = []
        for item in params.get("input") or []:
            if isinstance(item, dict) and item.get("text"):
                text_parts.append(item["text"])
        prompt_text = "\n".join(text_parts)
        emit({"id": req_id, "result": {"turn": {"id": turn_id}}})
        emit({"method": "turn/started", "params": {"turn": {"id": turn_id}}})
        if "[MOCK:QUOTA_EXHAUSTED]" in prompt_text and "slot_1" in codex_home:
            emit({
                "method": "turn/completed",
                "params": {
                    "turn": {
                        "id": turn_id,
                        "status": "failed",
                        "error": {
                            "message": "You have hit your usage_limit_reached on this account. Resets at 2026-12-05T20:00:00Z"
                        }
                    }
                }
            })
        else:
            reply = f"CODEX_REPLY slot={os.path.basename(codex_home)} prompt={prompt_text[:80]}"
            write_rollout(tid, prompt_text, reply)
            emit({
                "method": "item/agentMessage/delta",
                "params": {"itemId": f"msg_{turn_seq}", "delta": reply}
            })
            emit({"method": "turn/completed", "params": {"turn": {"id": turn_id, "status": "completed"}}})
    elif req_id is not None:
        emit({"id": req_id, "result": {}})
"#;

fn ensure_mock_codex_installed() -> PathBuf {
    MOCK_CODEX_PATH
        .get_or_init(|| {
            let dir = std::env::temp_dir().join(format!("orbit_mock_codex_{}", std::process::id()));
            std::fs::create_dir_all(&dir).expect("mkdir mock codex");
            let script = dir.join("mock_codex.py");
            std::fs::write(&script, MOCK_CODEX_SCRIPT).expect("write mock codex");
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755))
                    .expect("chmod mock codex");
            }
            orbit_providers::set_provider_executable_override(ProviderKind::Codex, script.clone());
            orbit_shim::set_test_parent_pid_watchdog(Some(std::process::id()));
            script
        })
        .clone()
}

struct TempDirGuard(PathBuf);

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        orbit_shim::kill_all_shims_in_dir_sync(&self.0.join("shims"));
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn temp_dir(prefix: &str) -> TempDirGuard {
    let dir = std::env::temp_dir().join(format!(
        "{prefix}_{}",
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    std::fs::create_dir_all(&dir).expect("mkdir");
    TempDirGuard(dir)
}

fn init_git_repo(dir: &Path) {
    for args in [
        vec!["init", "-b", "main"],
        vec!["config", "user.email", "qa@orbit.local"],
        vec!["config", "user.name", "Orbit QA"],
    ] {
        let out = Command::new("git")
            .args(&args)
            .current_dir(dir)
            .output()
            .expect("git");
        assert!(out.status.success());
    }
    std::fs::write(dir.join("main.rs"), "fn main() {}\n").expect("write");
    for args in [vec!["add", "."], vec!["commit", "-m", "init"]] {
        let out = Command::new("git")
            .args(&args)
            .current_dir(dir)
            .output()
            .expect("git commit");
        assert!(out.status.success());
    }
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
        tokio::time::sleep(Duration::from_millis(75)).await;
    }
    false
}

async fn create_codex_agent(
    client: &HostSessionHandle,
    cwd: &str,
    prompt: &str,
    slot_id: &str,
) -> orbit_protocol::AgentSummary {
    let req_id = Uuid::new_v4();
    let mut labels = HashMap::new();
    labels.insert(
        orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
        slot_id.to_string(),
    );
    let resp = client
        .request(
            WireMessage::CreateAgent(Box::new(orbit_protocol::CreateAgentRequest {
                request_id: req_id,
                cwd: cwd.to_string(),
                extra_dirs: Vec::new(),
                title: Some(format!("Codex {slot_id}")),
                provider: ProviderKind::Codex,
                model: None,
                effort: None,
                fast_mode: None,
                mode: SessionMode::AcceptEdits,
                initial_prompt: prompt.to_string(),
                initial_display_prompt: None,
                initial_badges: Vec::new(),
                worktree: false,
                workspace_id: None,
                parent_agent_id: None,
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
                acp_agent_id: None,
                labels,
                mesh_scope: None,
            })),
            Duration::from_secs(20),
            |w| matches!(w, WireMessage::AgentCreated { request_id, .. } if *request_id == req_id),
        )
        .await
        .expect("create_agent");
    match resp {
        WireMessage::AgentCreated { agent, .. } => *agent,
        other => panic!("unexpected create_agent resp: {other:?}"),
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn e2e_task_routing_and_qa_gate_over_websocket() {
    ensure_mock_codex_installed();
    let home = temp_dir("oe_route_qa_home");
    let repo = temp_dir("oe_route_qa_repo");
    init_git_repo(&repo.0);

    let (addr, runtime) = spawn_embedded_daemon(home.0.clone(), None)
        .await
        .expect("spawn daemon");
    let client = connect_direct(&format!("ws://{addr}/ws"), &runtime.pairing_secret, None)
        .await
        .expect("connect");

    // 1. Get zero-config 10-role routing policy over WS.
    let req_pol = Uuid::new_v4();
    let pol_resp = client
        .request(
            WireMessage::GetTaskRoutingPolicy {
                request_id: req_pol,
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::TaskRoutingPolicySnapshot { request_id, .. } if *request_id == req_pol),
        )
        .await
        .expect("get policy");
    let WireMessage::TaskRoutingPolicySnapshot {
        mut policy,
        effective_routes,
        ..
    } = pol_resp
    else {
        panic!("expected TaskRoutingPolicySnapshot");
    };
    assert_eq!(
        effective_routes.len(),
        10,
        "must expose all 10 canonical roles"
    );

    // Update preset and confirm roundtrip persistence.
    policy.preset = TaskRoutingPreset::QualityFirst;
    let req_upd = Uuid::new_v4();
    let upd_resp = client
        .request(
            WireMessage::UpdateTaskRoutingPolicy {
                request_id: req_upd,
                policy,
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::TaskRoutingPolicySnapshot { request_id, .. } if *request_id == req_upd),
        )
        .await
        .expect("update policy");
    assert!(matches!(
        upd_resp,
        WireMessage::TaskRoutingPolicySnapshot {
            policy: ref p,
            ..
        } if p.preset == TaskRoutingPreset::QualityFirst
    ));

    // Resolve unknown custom role -> smooth fallback without error.
    let req_unk = Uuid::new_v4();
    let unk_resp = client
        .request(
            WireMessage::ResolveTaskRoute {
                request_id: req_unk,
                prompt: "custom pipeline".into(),
                explicit_role: Some(TaskRole::Custom("legacy_perf_audit".into())),
                workspace_cwd: Some(repo.0.to_string_lossy().to_string()),
                parent_provider: Some(ProviderKind::Codex),
                parent_model: None,
                parent_account_slot_id: None,
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::TaskRouteResolved { request_id, .. } if *request_id == req_unk),
        )
        .await
        .expect("resolve custom role");
    let WireMessage::TaskRouteResolved { decision, .. } = unk_resp else {
        panic!("expected TaskRouteResolved");
    };
    assert_eq!(decision.reason, TaskRouteReason::FallbackUnknownRole);

    // Register repo.0 as an authorized workspace before running QA verification.
    let req_ws = Uuid::new_v4();
    client
        .request(
            WireMessage::CreateWorkspace(Box::new(orbit_protocol::CreateWorkspaceRequest {
                request_id: req_ws,
                source_cwd: repo.0.to_string_lossy().to_string(),
                title: Some("QA E2E Repo".into()),
                worktree_branch: None,
                base_ref: None,
                isolation: WorkspaceIsolation::Local,
                worktree_mode: WorktreeCreateMode::BranchOff,
                pr_number: None,
                parent_workspace_id: None,
                background: false,
                idempotency_key: None,
                is_curated: Some(true),
                mission_goal: None,
                project_root: None,
            })),
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::WorkspaceCreated { request_id, .. } if *request_id == req_ws),
        )
        .await
        .expect("create qa workspace");

    // 2. Run hardened QA verification with real sandbox command artifact + stale detection.
    let req_qa = Uuid::new_v4();
    let qa_resp = client
        .request(
            WireMessage::RunQaVerification {
                request_id: req_qa,
                agent_id: "ag_qa_e2e".into(),
                workspace_cwd: repo.0.to_string_lossy().to_string(),
                criteria_override: Some(vec![QaCheckCriterion {
                    id: "c_echo".into(),
                    title: "Repo check".into(),
                    command_hint: Some("test -f main.rs && echo PASS_QA".into()),
                    required: true,
                }]),
                budget_override: None,
                deterministic_only: false,
            },
            Duration::from_secs(15),
            |w| {
                matches!(
                    w,
                    WireMessage::QaVerificationSnapshot {
                        request_id: Some(rid),
                        verdict: Some(v),
                        ..
                    } if *rid == req_qa && v.phase == orbit_protocol::QaStagePhase::Completed
                )
            },
        )
        .await
        .expect("run qa");
    let WireMessage::QaVerificationSnapshot {
        verdict: Some(v), ..
    } = qa_resp
    else {
        panic!("expected finished QaVerificationSnapshot");
    };
    assert_eq!(v.status, QaVerdictStatus::Pass);
    assert_eq!(v.artifacts.len(), 1);
    assert!(v.artifacts[0].artifact_id.starts_with("qa_art_"));

    // Mutate file -> GetQaVerification must mark verdict Stale automatically.
    std::fs::write(
        repo.0.join("main.rs"),
        "fn main() { println!(\"changed\"); }\n",
    )
    .expect("mutate");
    let req_get = Uuid::new_v4();
    let get_resp = client
        .request(
            WireMessage::GetQaVerification {
                request_id: req_get,
                agent_id: "ag_qa_e2e".into(),
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::QaVerificationSnapshot { request_id: Some(rid), .. } if *rid == req_get),
        )
        .await
        .expect("get qa");
    let WireMessage::QaVerificationSnapshot {
        verdict: Some(stale_v),
        ..
    } = get_resp
    else {
        panic!("expected stale verdict");
    };
    assert_eq!(stale_v.status, QaVerdictStatus::Stale);

    // Unregistered directory must be rejected by QA workspace authorization.
    let outside = temp_dir("oe_route_qa_unregistered");
    let req_unauth = Uuid::new_v4();
    let unauth_resp = client
        .request(
            WireMessage::RunQaVerification {
                request_id: req_unauth,
                agent_id: "ag_qa_e2e".into(),
                workspace_cwd: outside.0.to_string_lossy().to_string(),
                criteria_override: None,
                budget_override: None,
                deterministic_only: false,
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::RpcError { request_id: Some(rid), .. } if *rid == req_unauth),
        )
        .await
        .expect("unauthorized QA workspace must return RpcError");
    assert!(matches!(unauth_resp, WireMessage::RpcError { .. }));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn e2e_three_account_slots_monotonic_switch_preserves_siblings_and_reconciles() {
    ensure_mock_codex_installed();
    let home = temp_dir("oe_failover_home");
    let repo = temp_dir("oe_failover_repo");
    init_git_repo(&repo.0);

    let (addr, runtime) = spawn_embedded_daemon(home.0.clone(), None)
        .await
        .expect("spawn daemon");
    let client = connect_direct(&format!("ws://{addr}/ws"), &runtime.pairing_secret, None)
        .await
        .expect("connect");

    // 1. Provision 3 Codex slots; enforce 3-slot cap; delete slot_2 -> slot_4 (never reuse slot_2).
    let mut created_ids = Vec::new();
    for idx in 1..=3 {
        let req_id = Uuid::new_v4();
        let resp = client
            .request(
                WireMessage::CreateAccountSlot {
                    request_id: req_id,
                    provider: ProviderKind::Codex,
                    label: format!("Codex #{idx}"),
                    isolation_kind: None,
                },
                Duration::from_secs(10),
                |w| matches!(w, WireMessage::AccountSlotCreated { request_id, .. } if *request_id == req_id),
            )
            .await
            .expect("create slot");
        let WireMessage::AccountSlotCreated { slot, .. } = resp else {
            panic!("expected AccountSlotCreated");
        };
        created_ids.push(slot.slot_id);
    }
    assert_eq!(created_ids, vec!["slot_1", "slot_2", "slot_3"]);

    // 4th slot rejected cleanly with RpcError.
    let req_over = Uuid::new_v4();
    let err_over = client
        .request(
            WireMessage::CreateAccountSlot {
                request_id: req_over,
                provider: ProviderKind::Codex,
                label: "TooMany".into(),
                isolation_kind: None,
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::RpcError { request_id: Some(rid), .. } if *rid == req_over),
        )
        .await
        .expect("cap error");
    assert!(matches!(err_over, WireMessage::RpcError { .. }));

    // Personal OAuth Antigravity rejected honestly; GCP ADC allowed.
    let req_agy_personal = Uuid::new_v4();
    let agy_err = client
        .request(
            WireMessage::CreateAccountSlot {
                request_id: req_agy_personal,
                provider: ProviderKind::Antigravity,
                label: "Personal".into(),
                isolation_kind: None,
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::RpcError { request_id: Some(rid), .. } if *rid == req_agy_personal),
        )
        .await
        .expect("agy personal boundary");
    assert!(matches!(agy_err, WireMessage::RpcError { .. }));

    let req_agy_adc = Uuid::new_v4();
    let agy_adc_ok = client
        .request(
            WireMessage::CreateAccountSlot {
                request_id: req_agy_adc,
                provider: ProviderKind::Antigravity,
                label: "GCP Work ADC".into(),
                isolation_kind: Some(AccountIsolationKind::GcpAdc),
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::AccountSlotCreated { request_id, .. } if *request_id == req_agy_adc),
        )
        .await
        .expect("agy adc create");
    assert!(matches!(agy_adc_ok, WireMessage::AccountSlotCreated { .. }));

    // Delete slot_2, create replacement -> must get slot_4 (S4).
    let req_del = Uuid::new_v4();
    let _ = client
        .request(
            WireMessage::DeleteAccountSlot {
                request_id: req_del,
                provider: ProviderKind::Codex,
                slot_id: "slot_2".into(),
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::AccountSlotsSnapshot { request_id: Some(rid), .. } if *rid == req_del),
        )
        .await
        .expect("delete slot_2");

    let req_s4 = Uuid::new_v4();
    let s4_resp = client
        .request(
            WireMessage::CreateAccountSlot {
                request_id: req_s4,
                provider: ProviderKind::Codex,
                label: "Codex #4".into(),
                isolation_kind: None,
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::AccountSlotCreated { request_id, .. } if *request_id == req_s4),
        )
        .await
        .expect("create slot_4");
    let WireMessage::AccountSlotCreated { slot: slot4, .. } = s4_resp else {
        panic!("expected slot4");
    };
    assert_eq!(slot4.slot_id, "slot_4");

    // Mark slots Ready (isolated test readiness).
    for sid in ["slot_1", "slot_3", "slot_4"] {
        runtime
            .account_slots
            .mark_slot_auth_state(ProviderKind::Codex, sid, AccountSlotAuthState::Ready, None)
            .await;
    }

    // 2. Spawn TWO concurrent Codex sessions pinned to slot_1: `primary` and `sibling`.
    let cwd_str = repo.0.to_string_lossy().to_string();
    let primary = create_codex_agent(&client, &cwd_str, "hello primary on slot_1", "slot_1").await;
    let sibling = create_codex_agent(&client, &cwd_str, "hello sibling on slot_1", "slot_1").await;

    let both_idle = wait_until(Duration::from_secs(20), || async {
        let p = runtime.store.get_agent(&primary.agent_id).ok().flatten();
        let s = runtime.store.get_agent(&sibling.agent_id).ok().flatten();
        matches!(p.map(|a| a.status), Some(AgentStatus::Idle))
            && matches!(s.map(|a| a.status), Some(AgentStatus::Idle))
    })
    .await;
    assert!(
        both_idle,
        "both primary & sibling Codex agents must settle Idle"
    );

    // Enable auto opt-in policy & trigger [MOCK:QUOTA_EXHAUSTED] on primary (still on slot_1).
    let req_pol = Uuid::new_v4();
    let _ = client
        .request(
            WireMessage::SetAccountFailoverPolicy {
                request_id: req_pol,
                policy: AccountFailoverPolicy {
                    mode: AccountFailoverMode::AutoAfterOptIn,
                    opt_in_confirmed: true,
                    ..Default::default()
                },
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::AccountSlotsSnapshot { request_id: Some(rid), .. } if *rid == req_pol),
        )
        .await
        .expect("set policy");

    let blocked_msg_id = "msg_quota_block_1";
    runtime
        .orchestrator
        .send_prompt_with_options(
            &primary.agent_id,
            "[MOCK:QUOTA_EXHAUSTED] please continue work".into(),
            None,
            Vec::new(),
            orbit_protocol::ActiveTurnBehavior::Queue,
            Some(blocked_msg_id.into()),
        )
        .await
        .expect("send exhausted prompt");

    // Auto-failover must move ONLY `primary` to a spare slot (slot_3 or slot_4),
    // insert divider Notice, replay the prompt on the new slot, keep same `agent_id`,
    // and leave `sibling` running/idle untouched on slot_1!
    let switched_and_replayed = wait_until(Duration::from_secs(25), || async {
        let Some(ag) = runtime.store.get_agent(&primary.agent_id).ok().flatten() else {
            return false;
        };
        let switched = ag
            .account_slot_id()
            .is_some_and(|s| s == "slot_3" || s == "slot_4")
            && ag.account_generation() >= 1;
        if !switched || !matches!(ag.status, AgentStatus::Idle) {
            return false;
        }
        let Ok((events, _)) = runtime
            .store
            .fetch_timeline_since(&primary.agent_id, 0, 200)
        else {
            return false;
        };
        let has_divider = events.iter().any(|e| match &e.payload {
            TimelinePayload::Notice { message, .. } => message.contains("Switched to Codex"),
            _ => false,
        });
        let has_replayed_reply = events.iter().any(|e| match &e.payload {
            TimelinePayload::AssistantMessage { text, .. } => {
                text.contains("slot=slot_3") || text.contains("slot=slot_4")
            }
            _ => false,
        });
        has_divider && has_replayed_reply
    })
    .await;
    assert!(
        switched_and_replayed,
        "auto-failover must switch slot cleanly, emit divider, and replay blocked prompt"
    );

    // Sibling conversation stays pinned on slot_1 (never evicted!).
    let sibling_after = runtime
        .store
        .get_agent(&sibling.agent_id)
        .expect("get sibling")
        .expect("sibling exists");
    assert_eq!(sibling_after.account_slot_id(), Some("slot_1"));
    assert_eq!(sibling_after.account_generation(), 0);
    assert!(matches!(sibling_after.status, AgentStatus::Idle));

    // Verify S2 DeliveryUncertain reconciliation unlocks cleanly over WS.
    runtime
        .account_slots
        .mark_delivery_uncertain(
            &primary.agent_id,
            ProviderKind::Codex,
            Some("slot_3"),
            "m_uncertain_1",
            "timeout on handoff",
        )
        .await;
    let req_rec = Uuid::new_v4();
    let rec_resp = client
        .request(
            WireMessage::ReconcileConversationFailover {
                request_id: req_rec,
                agent_id: primary.agent_id.clone(),
                action: FailoverReconcileAction::CancelPending,
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::ConversationFailoverUpdated { request_id: Some(rid), .. } if *rid == req_rec),
        )
        .await
        .expect("reconcile failover");
    let WireMessage::ConversationFailoverUpdated { state, .. } = rec_resp else {
        panic!("expected ConversationFailoverUpdated");
    };
    assert_eq!(state.status, ConversationFailoverStatus::Idle);
    assert_eq!(state.pending_msg_id, None);
}
