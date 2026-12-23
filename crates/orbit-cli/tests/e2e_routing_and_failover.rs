#![cfg(unix)]
//! End-to-End Integration Tests for:
//! 1. Zero-config 10-role Task Auto-Routing (`GetTaskRoutingPolicy`, `UpdateTaskRoutingPolicy`,
//!    `ResolveTaskRoute`, and unknown custom role smooth fallback).
//! 2. Same-Harness Multi-Account Slots (<= 3 per provider, monotonic non-reused `slot_N` IDs,
//!    honest Antigravity personal-OAuth capability rejection + GCP ADC support).
//! 3. Seamless in-place same-`agent_id` Codex failover (`slot_1` -> `slot_3` Tier-1 rollout
//!    transfer + timeline divider + concurrent sibling session preservation on `slot_1` +
//!    blocked prompt replay + `DeliveryUncertain` reconcile recovery).

mod common;

use std::time::Duration;

use common::{
    connect_direct_daemon, create_agent_rpc_result, default_create_agent_request,
    ensure_mock_codex_installed, init_git_repo_with_files, new_temp_dir, wait_until_sync,
};
use orbit_client_core::HostSessionHandle;
use orbit_daemon::spawn_embedded_daemon;
use orbit_protocol::{
    AccountFailoverMode, AccountFailoverPolicy, AccountIsolationKind, AccountSlotAuthState,
    AgentStatus, CliUpdateOutcomeStatus, ConversationFailoverStatus, FailoverReconcileAction,
    ProviderKind, TaskRole, TaskRouteReason, TaskRoutingPreset, TimelinePayload, WireMessage,
};
use uuid::Uuid;

async fn create_codex_agent(
    client: &HostSessionHandle,
    cwd: &str,
    prompt: &str,
    slot_id: &str,
) -> orbit_protocol::AgentSummary {
    let mut req = default_create_agent_request(cwd, ProviderKind::Codex, prompt);
    req.title = Some(format!("Codex {slot_id}"));
    req.labels.insert(
        orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
        slot_id.to_string(),
    );
    create_agent_rpc_result(client, req, Duration::from_secs(20))
        .await
        .expect("create_agent")
}

/// Returns `true` only once the agent's initial prompt turn has produced an `AssistantMessage`
/// and settled back to `AgentStatus::Idle` (preventing false positives during the initial
/// pre-dispatch `Idle` window right after `CreateAgent`).
fn is_initial_turn_settled_idle(store: &orbit_store::OrbitStore, agent_id: &str) -> bool {
    let Some(ag) = store.get_agent(agent_id).ok().flatten() else {
        return false;
    };
    if !matches!(ag.status, AgentStatus::Idle) {
        return false;
    }
    store
        .fetch_timeline_since(agent_id, 0, 50)
        .ok()
        .is_some_and(|(evs, _)| {
            evs.iter()
                .any(|e| matches!(e.payload, TimelinePayload::AssistantMessage { .. }))
        })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn e2e_task_routing_over_websocket() {
    ensure_mock_codex_installed();
    let home = new_temp_dir("oe_route_qa_home");
    let repo = new_temp_dir("oe_route_qa_repo");
    init_git_repo_with_files(&repo, "main", &[("main.rs", "fn main() {}\n")], "init");

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let client = connect_direct_daemon(addr, &runtime).await;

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
                workspace_cwd: Some(repo.to_string_lossy().to_string()),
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
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn e2e_three_account_slots_monotonic_switch_preserves_siblings_and_reconciles() {
    ensure_mock_codex_installed();
    let home = new_temp_dir("oe_failover_home");
    let repo = new_temp_dir("oe_failover_repo");
    init_git_repo_with_files(&repo, "main", &[("main.rs", "fn main() {}\n")], "init");

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let client = connect_direct_daemon(addr, &runtime).await;

    let create_slot =
        |provider: ProviderKind, label: String, isolation_kind: Option<AccountIsolationKind>| {
            let client_ref = &client;
            async move {
                let req_id = Uuid::new_v4();
                client_ref
                    .request(
                        WireMessage::CreateAccountSlot {
                            request_id: req_id,
                            provider,
                            label,
                            isolation_kind,
                        },
                        Duration::from_secs(10),
                        |w| {
                            matches!(
                                w,
                                WireMessage::AccountSlotCreated { request_id, .. }
                                    | WireMessage::RpcError { request_id: Some(request_id), .. }
                                    if *request_id == req_id
                            )
                        },
                    )
                    .await
                    .expect("create slot rpc")
            }
        };

    // 1. Provision 3 Codex slots; enforce 3-slot cap; delete slot_2 -> slot_4 (never reuse slot_2).
    let mut created_ids = Vec::new();
    for idx in 1..=3 {
        let WireMessage::AccountSlotCreated { slot, .. } =
            create_slot(ProviderKind::Codex, format!("Codex #{idx}"), None).await
        else {
            panic!("expected AccountSlotCreated");
        };
        created_ids.push(slot.slot_id);
    }
    assert_eq!(created_ids, vec!["slot_1", "slot_2", "slot_3"]);

    // 4th slot rejected cleanly with RpcError.
    assert!(matches!(
        create_slot(ProviderKind::Codex, "TooMany".into(), None).await,
        WireMessage::RpcError { .. }
    ));

    // Personal OAuth Antigravity (`EnvDir`) is now natively supported alongside GCP ADC.
    assert!(matches!(
        create_slot(ProviderKind::Antigravity, "Personal 2".into(), None).await,
        WireMessage::AccountSlotCreated { ref slot, .. }
            if slot.isolation_kind == AccountIsolationKind::EnvDir
    ));
    assert!(matches!(
        create_slot(
            ProviderKind::Antigravity,
            "GCP Work ADC".into(),
            Some(AccountIsolationKind::GcpAdc),
        )
        .await,
        WireMessage::AccountSlotCreated { .. }
    ));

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

    let WireMessage::AccountSlotCreated { slot: slot4, .. } =
        create_slot(ProviderKind::Codex, "Codex #4".into(), None).await
    else {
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
    let cwd_str = repo.to_string_lossy().to_string();
    let primary = create_codex_agent(&client, &cwd_str, "hello primary on slot_1", "slot_1").await;
    let sibling = create_codex_agent(&client, &cwd_str, "hello sibling on slot_1", "slot_1").await;

    let both_idle = wait_until_sync(Duration::from_secs(20), || {
        is_initial_turn_settled_idle(&runtime.store, &primary.agent_id)
            && is_initial_turn_settled_idle(&runtime.store, &sibling.agent_id)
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

    runtime
        .orchestrator
        .send_prompt_with_options(
            &primary.agent_id,
            "[MOCK:QUOTA_EXHAUSTED] please continue work".into(),
            None,
            Vec::new(),
            orbit_protocol::ActiveTurnBehavior::Queue,
            Some("msg_quota_block_1".into()),
        )
        .await
        .expect("send exhausted prompt");

    // Auto-failover must move ONLY `primary` to a spare slot (slot_3 or slot_4),
    // insert divider Notice, replay the prompt on the new slot, keep same `agent_id`,
    // and leave `sibling` running/idle untouched on slot_1!
    let switched_and_replayed = wait_until_sync(Duration::from_secs(25), || {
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

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn e2e_assistant_quota_banner_zero_spares_triggers_failover_and_default_reload() {
    ensure_mock_codex_installed();
    let home = new_temp_dir("oe_default_reload_home");
    let repo = new_temp_dir("oe_default_reload_repo");
    init_git_repo_with_files(&repo, "main", &[("main.rs", "fn main() {}\n")], "init");

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let client = connect_direct_daemon(addr, &runtime).await;

    // Create a default-slot conversation with ZERO configured extra slots.
    let cwd_str = repo.to_string_lossy().to_string();
    let req = default_create_agent_request(&cwd_str, ProviderKind::Codex, "hello default slot");
    let agent = create_agent_rpc_result(&client, req, Duration::from_secs(20))
        .await
        .expect("create default-slot agent");

    let settled_idle = wait_until_sync(Duration::from_secs(20), || {
        is_initial_turn_settled_idle(&runtime.store, &agent.agent_id)
    })
    .await;
    assert!(settled_idle, "default-slot agent must settle Idle");

    // Emit an AGY-style finalized AssistantMessage quota banner followed by AgentStatus::Idle.
    runtime
        .orchestrator
        .send_prompt_with_options(
            &agent.agent_id,
            "[MOCK:ASSISTANT_QUOTA_BANNER] ECHO=RELOADED_OK continue task".into(),
            None,
            Vec::new(),
            orbit_protocol::ActiveTurnBehavior::Queue,
            Some("msg_banner_1".into()),
        )
        .await
        .expect("send banner prompt");

    // Even with 0 extra slots and Idle status, daemon must surface AllExhausted with resets_at
    // and preserve blocked_prompt so 1-click switch/reload can immediately replay it.
    let mut observed_state = None;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while tokio::time::Instant::now() < deadline {
        let ag = runtime.store.get_agent(&agent.agent_id).ok().flatten();
        let st = runtime
            .account_slots
            .get_failover_state(&agent.agent_id)
            .await;
        if ag.is_some_and(|a| matches!(a.status, AgentStatus::Idle))
            && st
                .as_ref()
                .is_some_and(|s| s.status == ConversationFailoverStatus::AllExhausted)
        {
            observed_state = st;
            break;
        }
        tokio::time::sleep(Duration::from_millis(80)).await;
    }
    let state = observed_state.expect("expected AllExhausted failover state on assistant banner");
    assert!(
        state.earliest_reset_at.is_some(),
        "human duration 'Resets in 41h5m50s.' must populate earliest_reset_at"
    );
    assert_eq!(
        state.pending_msg_id.as_deref(),
        Some("msg_banner_1"),
        "Idle after quota banner must NOT wipe pending_msg_id / blocked_prompt"
    );

    // 1-click default credential reload (`"default" -> "default"`) must restart the shim in-place,
    // bump account_generation, emit reload notice, and replay the blocked prompt cleanly.
    let req_reload = Uuid::new_v4();
    let reload_resp = client
        .request(
            WireMessage::SwitchConversationAccount {
                request_id: req_reload,
                agent_id: agent.agent_id.clone(),
                target_slot_id: Some(orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID.to_string()),
                resume_partial_turn: false,
                timing: None,
            },
            Duration::from_secs(25),
            |w| {
                matches!(
                    w,
                    WireMessage::ConversationAccountSwitched { request_id, .. }
                        | WireMessage::RpcError { request_id: Some(request_id), .. }
                        if *request_id == req_reload
                )
            },
        )
        .await
        .expect("switch default credential reload rpc");
    let WireMessage::ConversationAccountSwitched {
        to_slot_id,
        generation,
        transfer_tier,
        ..
    } = reload_resp
    else {
        panic!("expected ConversationAccountSwitched, got {reload_resp:?}");
    };
    assert_eq!(to_slot_id, orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID);
    assert_eq!(generation, 1);
    assert_eq!(transfer_tier, "tier2_credential_reload");

    // Wait for restarted shim to complete the replayed prompt and settle Idle.
    let replayed_ok = wait_until_sync(Duration::from_secs(20), || {
        let Some(ag) = runtime.store.get_agent(&agent.agent_id).ok().flatten() else {
            return false;
        };
        if !matches!(ag.status, AgentStatus::Idle) {
            return false;
        }
        let Ok((events, _)) = runtime.store.fetch_timeline_since(&agent.agent_id, 0, 200) else {
            return false;
        };
        let has_reload_notice = events.iter().any(|e| match &e.payload {
            TimelinePayload::Notice { message, .. } => message.contains("Reloaded"),
            _ => false,
        });
        let has_post_reload_reply = events.iter().any(|e| match &e.payload {
            TimelinePayload::AssistantMessage { text, .. } => text.contains("REPLY=RELOADED_OK"),
            _ => false,
        });
        has_reload_notice && has_post_reload_reply
    })
    .await;
    assert!(
        replayed_ok,
        "restarted default shim must emit Reloaded notice and finish replayed turn"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn e2e_cli_harnesses_live_models_and_recommended_routing_over_websocket() {
    let home = new_temp_dir("oe_harness_e2e_home");

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let client = connect_direct_daemon(addr, &runtime).await;

    // 1. Task routing policy snapshot exposes built-in recommended manifest metadata.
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
        .expect("get task routing policy");
    let WireMessage::TaskRoutingPolicySnapshot {
        effective_routes,
        recommended_source,
        ..
    } = pol_resp
    else {
        panic!("expected TaskRoutingPolicySnapshot");
    };
    assert_eq!(effective_routes.len(), 10);
    let src = recommended_source.expect("recommended_source metadata must be present");
    assert_eq!(src.source, "builtin");
    assert!(!src.revision.trim().is_empty());

    // 2. RefreshRecommendedTaskRouting enforces HTTPS-only + anti-SSRF over live Daemon RPC.
    for bad_url in [
        "http://example.com/recommended.json",
        "https://127.0.0.1/recommended.json",
    ] {
        let req_bad = Uuid::new_v4();
        let bad_resp = client
            .request(
                WireMessage::RefreshRecommendedTaskRouting {
                    request_id: req_bad,
                    source_url: Some(bad_url.to_string()),
                    reset_custom_overrides: false,
                },
                Duration::from_secs(10),
                |w| {
                    matches!(
                        w,
                        WireMessage::RpcError { request_id: Some(rid), .. }
                            | WireMessage::TaskRoutingPolicySnapshot { request_id: rid, .. }
                            if *rid == req_bad
                    )
                },
            )
            .await
            .expect("refresh recommended bad url rpc");
        assert!(
            matches!(bad_resp, WireMessage::RpcError { .. }),
            "bad URL {bad_url} must be rejected with RpcError, got {bad_resp:?}"
        );
    }

    // 3. ListCliHarnesses returns all 14 native coding CLI harnesses cleanly over WS.
    let req_list = Uuid::new_v4();
    let list_resp = client
        .request(
            WireMessage::ListCliHarnesses {
                request_id: req_list,
                include_acp: true,
            },
            Duration::from_secs(15),
            |w| matches!(w, WireMessage::CliHarnessesSnapshot { request_id, .. } if *request_id == req_list),
        )
        .await
        .expect("list cli harnesses");
    let WireMessage::CliHarnessesSnapshot { harnesses, .. } = list_resp else {
        panic!("expected CliHarnessesSnapshot");
    };
    let native_count = harnesses.iter().filter(|h| h.provider.is_some()).count();
    assert_eq!(
        native_count,
        ProviderKind::native_all().len(),
        "expected all native CLI harnesses"
    );
    assert!(harnesses.iter().any(|h| h.harness_id == "claude_code"));
    assert!(harnesses.iter().any(|h| h.harness_id == "codex"));
    assert!(harnesses.iter().any(|h| h.harness_id == "antigravity"));
    assert!(harnesses.iter().any(|h| h.harness_id == "pi"));
    assert!(harnesses.iter().any(|h| h.harness_id == "dsh"));

    // 4. UpdateCliHarnesses with an unknown target returns a structured report without failing.
    let req_upd = Uuid::new_v4();
    let upd_resp = client
        .request(
            WireMessage::UpdateCliHarnesses {
                request_id: req_upd,
                harness_ids: vec!["nonexistent_test_harness".to_string()],
                include_acp: false,
                refresh_models: false,
            },
            Duration::from_secs(15),
            |w| matches!(w, WireMessage::CliHarnessesUpdated { request_id, .. } if *request_id == req_upd),
        )
        .await
        .expect("update cli harnesses");
    let WireMessage::CliHarnessesUpdated { report, .. } = upd_resp else {
        panic!("expected CliHarnessesUpdated");
    };
    assert_eq!(report.results.len(), 1);
    assert_eq!(
        report.results[0].status,
        CliUpdateOutcomeStatus::SkippedNotInstalled
    );
    assert_eq!(report.skipped_count, 1);
    assert_eq!(report.failed_count, 0);
    assert!(!report.models_refreshed);

    // 5. ListProviderModels { force_refresh: true } returns live catalogs including Pi.
    let req_models = Uuid::new_v4();
    let models_resp = client
        .request(
            WireMessage::ListProviderModels {
                request_id: req_models,
                force_refresh: true,
            },
            Duration::from_secs(30),
            |w| matches!(w, WireMessage::ProviderModelsSnapshot { request_id, .. } if *request_id == req_models),
        )
        .await
        .expect("list provider models force refresh");
    let WireMessage::ProviderModelsSnapshot { catalogs, .. } = models_resp else {
        panic!("expected ProviderModelsSnapshot");
    };
    assert!(
        catalogs
            .iter()
            .any(|c| c.provider == ProviderKind::ClaudeCode)
    );
    assert!(catalogs.iter().any(|c| c.provider == ProviderKind::Codex));
    assert!(
        catalogs
            .iter()
            .any(|c| c.provider == ProviderKind::Antigravity)
    );
    if harnesses
        .iter()
        .any(|h| h.harness_id == "pi" && h.installed)
    {
        assert!(catalogs.iter().any(|c| c.provider == ProviderKind::Pi));
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn e2e_global_set_default_account_slot_propagates_to_blocked_idle_running_cold_and_goals() {
    ensure_mock_codex_installed();
    let home = new_temp_dir("oe_global_slot_home");
    let repo = new_temp_dir("oe_global_slot_repo");
    init_git_repo_with_files(&repo, "main", &[("main.rs", "fn main() {}\n")], "init");

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let client = connect_direct_daemon(addr, &runtime).await;

    // 1. Provision 2 Codex slots (slot_1 active default, slot_2 spare) under Manual failover mode
    //    so auto-failover does NOT mask the global SetDefaultAccountSlot propagation behavior.
    for (idx, label) in [(1, "Codex #1"), (2, "Codex #2")] {
        let req_id = Uuid::new_v4();
        let resp = client
            .request(
                WireMessage::CreateAccountSlot {
                    request_id: req_id,
                    provider: ProviderKind::Codex,
                    label: label.into(),
                    isolation_kind: None,
                },
                Duration::from_secs(10),
                |w| matches!(w, WireMessage::AccountSlotCreated { request_id, .. } if *request_id == req_id),
            )
            .await
            .expect("create slot");
        assert!(matches!(resp, WireMessage::AccountSlotCreated { .. }));
        runtime
            .account_slots
            .mark_slot_auth_state(
                ProviderKind::Codex,
                &format!("slot_{idx}"),
                AccountSlotAuthState::Ready,
                None,
            )
            .await;
    }
    let req_def1 = Uuid::new_v4();
    let _ = client
        .request(
            WireMessage::SetDefaultAccountSlot {
                request_id: req_def1,
                provider: ProviderKind::Codex,
                slot_id: "slot_1".into(),
                migration_scope: None,
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::AccountSlotsSnapshot { request_id: Some(rid), .. } if *rid == req_def1),
        )
        .await
        .expect("set slot_1 default");

    let cwd_str = repo.to_string_lossy().to_string();

    // 2. Spawn 5 distinct Codex sessions on slot_1:
    //    - blocked_goal: hits quota while running a /goal (auto-pauses goal, waits on slot_1)
    //    - manual_goal: has a user-manually-paused /goal (must stay paused after global switch)
    //    - live_idle: warm idle shim on slot_1
    //    - cold_agent: closed/cold idle session on slot_1 (updated_at must not be bumped)
    //    - running_agent: actively executing a healthy turn (must finish before switching)
    let blocked_goal = create_codex_agent(&client, &cwd_str, "init blocked_goal", "slot_1").await;
    let manual_goal = create_codex_agent(&client, &cwd_str, "init manual_goal", "slot_1").await;
    let live_idle = create_codex_agent(&client, &cwd_str, "init live_idle", "slot_1").await;
    let cold_agent = create_codex_agent(&client, &cwd_str, "init cold_agent", "slot_1").await;
    let running_agent = create_codex_agent(&client, &cwd_str, "init running_agent", "slot_1").await;

    assert!(
        wait_until_sync(Duration::from_secs(20), || {
            [
                &blocked_goal,
                &manual_goal,
                &live_idle,
                &cold_agent,
                &running_agent,
            ]
            .iter()
            .all(|ag| is_initial_turn_settled_idle(&runtime.store, &ag.agent_id))
        })
        .await,
        "all 5 agents must settle Idle before test scenario"
    );

    // Hibernate `cold_agent` so it has no live shim, and snapshot its `updated_at`.
    assert!(
        runtime
            .orchestrator
            .close_idle_runtime(&cold_agent.agent_id)
            .await,
        "cold_agent runtime must close cleanly"
    );
    let cold_updated_before = runtime
        .store
        .get_agent(&cold_agent.agent_id)
        .expect("get cold")
        .expect("exists")
        .updated_at;

    // Start a /goal on `blocked_goal` with a verify_command that passes once `goal_done.txt` exists
    // (initially fails so goal stays active) and a /goal on `manual_goal` paused by user.
    let goal_marker = repo.join("goal_done.txt");
    let verify_cmd = format!("test -f {}", goal_marker.display());
    let req_g1 = Uuid::new_v4();
    let g1_resp = client
        .request(
            WireMessage::StartGoalRun {
                request_id: req_g1,
                agent_id: blocked_goal.agent_id.clone(),
                objective: "finish image pipeline".into(),
                criteria: vec!["marker exists".into()],
                verify_command: Some(verify_cmd.clone()),
                max_iterations: Some(10),
                max_duration_secs: Some(0),
                replace_existing: true,
                dispatch_initial_prompt: Some(false),
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::GoalRunUpdated { request_id, .. } if *request_id == req_g1),
        )
        .await
        .expect("start blocked_goal");
    let WireMessage::GoalRunUpdated { goal: g1, .. } = g1_resp else {
        panic!("expected GoalRunUpdated");
    };

    let req_g2 = Uuid::new_v4();
    let g2_resp = client
        .request(
            WireMessage::StartGoalRun {
                request_id: req_g2,
                agent_id: manual_goal.agent_id.clone(),
                objective: "manual paused goal".into(),
                criteria: vec!["marker exists".into()],
                verify_command: Some(verify_cmd),
                max_iterations: Some(10),
                max_duration_secs: Some(0),
                replace_existing: true,
                dispatch_initial_prompt: Some(false),
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::GoalRunUpdated { request_id, .. } if *request_id == req_g2),
        )
        .await
        .expect("start manual_goal");
    let WireMessage::GoalRunUpdated { goal: g2, .. } = g2_resp else {
        panic!("expected GoalRunUpdated");
    };
    let req_pause_g2 = Uuid::new_v4();
    let _ = client
        .request(
            WireMessage::ControlGoalRun {
                request_id: req_pause_g2,
                goal_id: g2.goal_id.clone(),
                action: orbit_protocol::GoalControlAction::Pause,
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::GoalRunUpdated { request_id, .. } if *request_id == req_pause_g2),
        )
        .await
        .expect("manually pause g2");

    // Trigger quota exhaustion on `blocked_goal` (fails on slot_1 -> OfferAvailable + goal auto-pauses)
    runtime
        .orchestrator
        .send_prompt_with_options(
            &blocked_goal.agent_id,
            "[MOCK:QUOTA_EXHAUSTED] continue goal work".into(),
            None,
            Vec::new(),
            orbit_protocol::ActiveTurnBehavior::Queue,
            Some("msg_global_quota_1".into()),
        )
        .await
        .expect("send quota prompt");

    assert!(
        wait_until_sync(Duration::from_secs(20), || {
            let g_paused = runtime
                .store
                .get_goal_run(&g1.goal_id)
                .ok()
                .flatten()
                .is_some_and(|(g, _)| {
                    g.status == orbit_protocol::GoalStatus::Paused && !g.paused_by_user
                });
            let errored = runtime
                .store
                .get_agent(&blocked_goal.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Error { .. }));
            g_paused && errored
        })
        .await,
        "blocked_goal must enter Error and auto-pause its /goal on quota exhaustion"
    );

    // Start a healthy 2-second running turn on `running_agent` (still on slot_1).
    runtime
        .orchestrator
        .send_prompt_with_options(
            &running_agent.agent_id,
            "SLEEP_MS=2000 ECHO=HEALTHY_RUNNING_SLOT1".into(),
            None,
            Vec::new(),
            orbit_protocol::ActiveTurnBehavior::Queue,
            Some("msg_running_healthy".into()),
        )
        .await
        .expect("send slow healthy turn");
    assert!(
        wait_until_sync(Duration::from_secs(10), || {
            runtime
                .store
                .get_agent(&running_agent.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| a.status.is_foreground_busy())
        })
        .await,
        "running_agent must be actively running before global switch"
    );

    // Create the goal marker before switching so once g1 auto-resumes & replays on slot_2,
    // verification cleanly succeeds (avoiding endless goal loops in the test).
    std::fs::write(&goal_marker, "done\n").expect("write goal marker");

    // 3. Globally switch Codex on this host to `slot_2`!
    let req_def2 = Uuid::new_v4();
    let _ = client
        .request(
            WireMessage::SetDefaultAccountSlot {
                request_id: req_def2,
                provider: ProviderKind::Codex,
                slot_id: "slot_2".into(),
                migration_scope: None,
            },
            Duration::from_secs(15),
            |w| matches!(w, WireMessage::AccountSlotsSnapshot { request_id: Some(rid), .. } if *rid == req_def2),
        )
        .await
        .expect("global switch to slot_2");

    // 4a. `cold_agent` must already have updated to `slot_2` WITHOUT bumping `updated_at`
    //     or appending a timeline divider notice.
    let cold_after = runtime
        .store
        .get_agent(&cold_agent.agent_id)
        .expect("get cold after")
        .expect("exists");
    assert_eq!(cold_after.account_slot_id(), Some("slot_2"));
    assert_eq!(
        cold_after.updated_at, cold_updated_before,
        "cold historical session must NOT bump updated_at on global account switch"
    );
    let (cold_events, _) = runtime
        .store
        .fetch_timeline_since(&cold_agent.agent_id, 0, 200)
        .expect("cold timeline");
    assert!(
        !cold_events.iter().any(|e| matches!(
            &e.payload,
            TimelinePayload::Notice { message, .. } if message.contains("Switched to Codex")
        )),
        "cold historical session must not receive timeline notice spam"
    );

    // 4b. `blocked_goal` must switch to `slot_2`, replay its blocked prompt on `slot_2`,
    //     and automatically resume & complete its auto-paused /goal!
    assert!(
        wait_until_sync(Duration::from_secs(25), || {
            let Some(ag) = runtime
                .store
                .get_agent(&blocked_goal.agent_id)
                .ok()
                .flatten()
            else {
                return false;
            };
            let on_slot2 = ag.account_slot_id() == Some("slot_2") && ag.account_generation() >= 1;
            let goal_resumed_or_done = runtime
                .store
                .get_goal_run(&g1.goal_id)
                .ok()
                .flatten()
                .is_some_and(|(g, _)| {
                    matches!(
                        g.status,
                        orbit_protocol::GoalStatus::Running
                            | orbit_protocol::GoalStatus::Verifying
                            | orbit_protocol::GoalStatus::Succeeded
                    )
                });
            let has_slot2_reply = runtime
                .store
                .fetch_timeline_since(&blocked_goal.agent_id, 0, 200)
                .ok()
                .is_some_and(|(evs, _)| {
                    evs.iter().any(|e| match &e.payload {
                        TimelinePayload::AssistantMessage { text, .. } => {
                            text.contains("slot=slot_2")
                        }
                        _ => false,
                    })
                });
            on_slot2 && goal_resumed_or_done && has_slot2_reply
        })
        .await,
        "blocked_goal must immediately switch to slot_2, replay blocked prompt, and auto-resume /goal"
    );

    // 4c. `manual_goal` must switch its account slot to `slot_2` while keeping its manually paused
    //     /goal strictly `Paused` (`paused_by_user == true`).
    assert!(
        wait_until_sync(Duration::from_secs(15), || {
            runtime
                .store
                .get_agent(&manual_goal.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| a.account_slot_id() == Some("slot_2"))
        })
        .await,
        "manual_goal agent must switch to slot_2"
    );
    let (g2_after, _) = runtime
        .store
        .get_goal_run(&g2.goal_id)
        .expect("get g2")
        .expect("g2 exists");
    assert_eq!(
        g2_after.status,
        orbit_protocol::GoalStatus::Paused,
        "manually paused /goal must remain Paused after global account switch"
    );
    assert!(g2_after.paused_by_user);

    // 4d. `live_idle` must switch immediately to `slot_2` and run its next prompt on `slot_2`.
    assert!(
        wait_until_sync(Duration::from_secs(15), || {
            runtime
                .store
                .get_agent(&live_idle.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| {
                    a.account_slot_id() == Some("slot_2") && a.account_generation() >= 1
                })
        })
        .await,
        "live_idle must immediately switch to slot_2"
    );
    runtime
        .orchestrator
        .send_prompt_with_options(
            &live_idle.agent_id,
            "verify live_idle on new slot".into(),
            None,
            Vec::new(),
            orbit_protocol::ActiveTurnBehavior::Queue,
            None,
        )
        .await
        .expect("prompt live_idle");
    assert!(
        wait_until_sync(Duration::from_secs(20), || {
            runtime
                .store
                .fetch_timeline_since(&live_idle.agent_id, 0, 200)
                .ok()
                .is_some_and(|(evs, _)| {
                    evs.iter().any(|e| match &e.payload {
                        TimelinePayload::AssistantMessage { text, .. } => {
                            text.contains("slot=slot_2")
                        }
                        _ => false,
                    })
                })
        })
        .await,
        "live_idle follow-up must execute on slot_2"
    );

    // 4e. `running_agent` must finish its in-flight healthy turn without interruption and then
    //     automatically switch to `slot_2` upon settlement.
    assert!(
        wait_until_sync(Duration::from_secs(20), || {
            let Some(ag) = runtime
                .store
                .get_agent(&running_agent.agent_id)
                .ok()
                .flatten()
            else {
                return false;
            };
            let switched = ag.account_slot_id() == Some("slot_2")
                && ag.account_generation() >= 1
                && matches!(ag.status, AgentStatus::Idle);
            let finished_original = runtime
                .store
                .fetch_timeline_since(&running_agent.agent_id, 0, 200)
                .ok()
                .is_some_and(|(evs, _)| {
                    evs.iter().any(|e| match &e.payload {
                        TimelinePayload::AssistantMessage { text, .. } => {
                            text.contains("REPLY=HEALTHY_RUNNING_SLOT1")
                        }
                        _ => false,
                    })
                });
            switched && finished_original
        })
        .await,
        "running_agent must finish its healthy turn cleanly and then switch to slot_2"
    );

    // Follow-up prompt on `running_agent` and `cold_agent` must now both execute on `slot_2`.
    for ag_id in [&running_agent.agent_id, &cold_agent.agent_id] {
        runtime
            .orchestrator
            .send_prompt_with_options(
                ag_id,
                "verify post-switch slot".into(),
                None,
                Vec::new(),
                orbit_protocol::ActiveTurnBehavior::Queue,
                None,
            )
            .await
            .expect("post-switch prompt");
        assert!(
            wait_until_sync(Duration::from_secs(20), || {
                runtime
                    .store
                    .fetch_timeline_since(ag_id, 0, 200)
                    .ok()
                    .is_some_and(|(evs, _)| {
                        evs.iter().any(|e| match &e.payload {
                            TimelinePayload::AssistantMessage { text, .. } => {
                                text.contains("slot=slot_2")
                            }
                            _ => false,
                        })
                    })
            })
            .await,
            "post-switch follow-up on {ag_id} must run on slot_2"
        );
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn e2e_scoped_default_switch_rename_fork_and_delete_slot_cleanup() {
    ensure_mock_codex_installed();
    let home = new_temp_dir("oe_scoped_slot_home");
    let repo = new_temp_dir("oe_scoped_slot_repo");
    init_git_repo_with_files(&repo, "main", &[("main.rs", "fn main() {}\n")], "init");

    let (addr, runtime) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let client = connect_direct_daemon(addr, &runtime).await;

    for (idx, label) in [(1, "Codex #1"), (2, "Codex #2")] {
        let req_id = Uuid::new_v4();
        let resp = client
            .request(
                WireMessage::CreateAccountSlot {
                    request_id: req_id,
                    provider: ProviderKind::Codex,
                    label: label.into(),
                    isolation_kind: None,
                },
                Duration::from_secs(10),
                |w| matches!(w, WireMessage::AccountSlotCreated { request_id, .. } if *request_id == req_id),
            )
            .await
            .expect("create slot");
        assert!(matches!(resp, WireMessage::AccountSlotCreated { .. }));
        runtime
            .account_slots
            .mark_slot_auth_state(
                ProviderKind::Codex,
                &format!("slot_{idx}"),
                AccountSlotAuthState::Ready,
                None,
            )
            .await;
    }

    // 1. Rename slot_1 and verify snapshot reflects the new custom alias.
    let req_ren = Uuid::new_v4();
    let ren_resp = client
        .request(
            WireMessage::RenameAccountSlot {
                request_id: req_ren,
                provider: ProviderKind::Codex,
                slot_id: "slot_1".into(),
                label: "Work Primary".into(),
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::AccountSlotsSnapshot { request_id: Some(rid), .. } if *rid == req_ren),
        )
        .await
        .expect("rename slot_1");
    let WireMessage::AccountSlotsSnapshot { slots, .. } = ren_resp else {
        panic!("expected AccountSlotsSnapshot");
    };
    assert_eq!(
        slots
            .iter()
            .find(|s| s.provider == ProviderKind::Codex && s.slot_id == "slot_1")
            .map(|s| s.label.as_str()),
        Some("Work Primary")
    );

    // 2. Start a conversation pinned to slot_1, then switch global default to slot_2 with `NewOnly`.
    let cwd_str = repo.to_string_lossy().to_string();
    let pinned_s1 = create_codex_agent(&client, &cwd_str, "run on slot_1", "slot_1").await;
    assert!(
        wait_until_sync(Duration::from_secs(20), || {
            is_initial_turn_settled_idle(&runtime.store, &pinned_s1.agent_id)
        })
        .await,
        "pinned_s1 should finish initial turn"
    );

    let req_def_new_only = Uuid::new_v4();
    let _ = client
        .request(
            WireMessage::SetDefaultAccountSlot {
                request_id: req_def_new_only,
                provider: ProviderKind::Codex,
                slot_id: "slot_2".into(),
                migration_scope: Some(orbit_protocol::AccountSwitchMigrationScope::NewOnly),
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::AccountSlotsSnapshot { request_id: Some(rid), .. } if *rid == req_def_new_only),
        )
        .await
        .expect("set default new_only");

    // Existing pinned_s1 MUST stay on slot_1 and keep its explicit pin!
    let pinned_after_new_only = runtime
        .store
        .get_agent(&pinned_s1.agent_id)
        .expect("get pinned_s1")
        .expect("exists");
    assert_eq!(pinned_after_new_only.account_slot_id(), Some("slot_1"));
    assert!(pinned_after_new_only.is_account_slot_pinned());

    // 2b. Creating a conversation with a non-existent account slot MUST be rejected.
    let mut bad_req = default_create_agent_request(&cwd_str, ProviderKind::Codex, "bad slot");
    bad_req.title = Some("Invalid Slot".into());
    bad_req.labels.insert(
        orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
        "slot_nonexistent".to_string(),
    );
    let bad_res = create_agent_rpc_result(&client, bad_req, Duration::from_secs(10)).await;
    assert!(
        bad_res.is_err(),
        "explicit creation with a non-existent account slot must be rejected"
    );

    // 2c. Start an UNPINNED conversation (no explicit account_slot_id) while default is slot_2;
    //     it boots on slot_2 and persists orbit.account_slot_id = "slot_2" WITHOUT pinning.
    let mut unpinned_req =
        default_create_agent_request(&cwd_str, ProviderKind::Codex, "run unpinned");
    unpinned_req.title = Some("Unpinned Default".into());
    let unpinned_s2 = create_agent_rpc_result(&client, unpinned_req, Duration::from_secs(20))
        .await
        .expect("create unpinned agent");
    assert!(
        wait_until_sync(Duration::from_secs(20), || {
            is_initial_turn_settled_idle(&runtime.store, &unpinned_s2.agent_id)
                && runtime
                    .store
                    .get_agent(&unpinned_s2.agent_id)
                    .ok()
                    .flatten()
                    .is_some_and(|a| {
                        a.account_slot_id() == Some("slot_2") && !a.is_account_slot_pinned()
                    })
        })
        .await,
        "unpinned_s2 should boot on default slot_2 and remain unpinned"
    );

    // Create slot_3 and switch default with BlockedAndIdle:
    // - unpinned_s2 (idle, unpinned) MUST migrate to slot_3
    // - pinned_s1 (idle, pinned) MUST stay on slot_1
    let req_s3 = Uuid::new_v4();
    let _ = client
        .request(
            WireMessage::CreateAccountSlot {
                request_id: req_s3,
                provider: ProviderKind::Codex,
                label: "Codex #3".into(),
                isolation_kind: None,
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::AccountSlotCreated { request_id, .. } if *request_id == req_s3),
        )
        .await
        .expect("create slot_3");
    runtime
        .account_slots
        .mark_slot_auth_state(
            ProviderKind::Codex,
            "slot_3",
            AccountSlotAuthState::Ready,
            None,
        )
        .await;
    let req_def_blocked_idle = Uuid::new_v4();
    let _ = client
        .request(
            WireMessage::SetDefaultAccountSlot {
                request_id: req_def_blocked_idle,
                provider: ProviderKind::Codex,
                slot_id: "slot_3".into(),
                migration_scope: Some(orbit_protocol::AccountSwitchMigrationScope::BlockedAndIdle),
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::AccountSlotsSnapshot { request_id: Some(rid), .. } if *rid == req_def_blocked_idle),
        )
        .await
        .expect("set default blocked_and_idle");
    assert!(
        wait_until_sync(Duration::from_secs(15), || {
            runtime
                .store
                .get_agent(&unpinned_s2.agent_id)
                .ok()
                .flatten()
                .is_some_and(|a| a.account_slot_id() == Some("slot_3"))
        })
        .await,
        "BlockedAndIdle must migrate unpinned idle conversation onto slot_3"
    );
    let pinned_after_blocked_idle = runtime
        .store
        .get_agent(&pinned_s1.agent_id)
        .expect("get pinned_s1")
        .expect("exists");
    assert_eq!(
        pinned_after_blocked_idle.account_slot_id(),
        Some("slot_1"),
        "BlockedAndIdle must preserve explicitly pinned idle conversation on slot_1"
    );

    // 3. Forking pinned_s1 MUST inherit slot_1 AND explicit pin (NOT the new global default slot_3).
    let forked = runtime
        .orchestrator
        .fork_agent(orbit_daemon::manager::ForkAgentSpec {
            source_agent_id: pinned_s1.agent_id.clone(),
            up_to_seq: None,
            target: orbit_protocol::ForkTarget::SameDirectory,
            title: Some("Forked on slot_1".into()),
            initial_prompt: None,
            initial_prompt_from_human: false,
        })
        .await
        .expect("fork agent");
    assert_eq!(
        forked.agent.account_slot_id(),
        Some("slot_1"),
        "forked conversation must inherit parent account slot"
    );
    assert!(
        forked.agent.is_account_slot_pinned(),
        "forked conversation must preserve explicit pin from parent"
    );

    // 4. Deleting slot_1 MUST stop live runtime on slot_1 and reassign both conversations to slot_3
    //    (the current default) and clear their pin flag.
    let req_del = Uuid::new_v4();
    let _ = client
        .request(
            WireMessage::DeleteAccountSlot {
                request_id: req_del,
                provider: ProviderKind::Codex,
                slot_id: "slot_1".into(),
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::AccountSlotsSnapshot { request_id: Some(rid), .. } if *rid == req_del),
        )
        .await
        .expect("delete slot_1");

    for ag_id in [&pinned_s1.agent_id, &forked.agent.agent_id] {
        let ag = runtime
            .store
            .get_agent(ag_id)
            .expect("get reassigned")
            .expect("exists");
        assert_eq!(
            ag.account_slot_id(),
            Some("slot_3"),
            "{ag_id} must be reassigned from deleted slot_1 to fallback slot_3"
        );
        assert!(
            !ag.is_account_slot_pinned(),
            "{ag_id} must clear explicit pin after its slot was deleted"
        );
        assert!(
            runtime
                .orchestrator
                .live_account_slot_id(ag_id)
                .await
                .is_none(),
            "{ag_id} must not keep a live shim running on deleted slot_1"
        );
    }
}
