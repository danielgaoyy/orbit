use std::sync::Arc;

use orbit_client_core::app_core::{AgentCardView, GitReviewView};
use orbit_protocol::{
    AttentionState, ConditionalTimerRecord, ConditionalTimerState, GoalControlAction,
    GoalCriterion, GoalRunRecord, GoalStatus, MonitorKind, MonitorStatus, MonitorWatchRecord,
    ProviderKind, SessionMode, TimerCondition, WorkflowKind, WorkflowRunRecord, WorkflowRunStatus,
    WorkflowStepRecord, WorkflowStepStatus,
};

use crate::*;

#[test]
fn uniffi_mobile_core_stage_project_and_lifecycle_roundtrip() {
    let core = OrbitMobileCore::open_in_memory().expect("open");
    let cat = fallback_provider_catalog(FfiProviderKind::ClaudeCode);
    assert!(!cat.models.is_empty());
    assert_eq!(
        format_catalog_model_label(cat, Some("claude-opus-5-5".into())),
        "Opus 5.5"
    );
    assert_eq!(
        core.fallback_provider_catalogs().len(),
        ProviderKind::all().len()
    );

    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keypair");
    let offer = orbit_crypto::PairingOffer {
        host_id: "host_1".into(),
        hostname: "orbit-dev".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "secret".into(),
    };
    core.pair_host(offer.to_qr_uri().expect("uri"))
        .expect("pair host");

    let info = core.bridge_info();
    assert_eq!(info.protocol_version, 2);
    assert!(info.capabilities.contains(&"composer_v2".to_string()));

    let proj = core
        .upsert_project(
            None,
            "host_1".into(),
            "orbit".into(),
            vec!["/Users/jess/Code/orbit".into()],
        )
        .expect("upsert project");
    assert_eq!(proj.name, "orbit");
    assert_eq!(core.fleet_overview().projects.len(), 1);

    let opt_id = core.create_session(FfiCreateSessionRequest {
        host_id: "host_1".into(),
        cwd: "/Users/jess/Code/orbit".into(),
        extra_dirs: Vec::new(),
        provider: FfiProviderKind::ClaudeCode,
        acp_agent_id: None,
        model: None,
        effort: None,
        fast_mode: None,
        mode: FfiSessionMode::Default,
        initial_prompt: "Verify sidebar & stage delta".into(),
        initial_display_prompt: None,
        initial_badges: Vec::new(),
        worktree_branch: None,
        workspace_id: None,
        handle: None,
        auto_cluster: None,
        account_slot_id: None,
        command_invocation: None,
    });
    let delta0 = core.agent_stage_delta_request(FfiAgentStageDeltaRequest {
        host_id: "host_1".into(),
        agent_id: opt_id.clone(),
        since_revision: 0,
        since_aux_revision: None,
        turn_limit: None,
        since_window_start_turn_index: None,
        known_tail_turn_key: None,
        known_tail_live_segment_count: None,
        known_tail_display_segment_count: None,
    });
    assert_eq!(delta0.host_id, "host_1");
    assert_eq!(delta0.total_turn_count, 1);

    assert!(core.toggle_pin_agent("host_1".into(), "ag_seed".into()));
    core.mark_agent_seen("host_1".into(), "ag_seed".into(), 5);
    core.seed_thread_prefs(vec![FfiThreadPrefSeed {
        host_id: "host_1".into(),
        agent_id: "ag_seed_2".into(),
        seen_seq: 9,
        is_pinned: true,
        pinned_order: 2,
        updated_at_ms: 1000,
    }]);

    let sidebar = core.fleet_sidebar_request(FfiFleetSidebarRequest {
        sort: FfiSidebarProjectSort::Recent,
        filter: FfiSidebarThreadFilter::All,
        query: String::new(),
        active_host_id: Some("host_1".into()),
        active_agent_id: Some(opt_id),
        active_cwd: Some("/Users/jess/Code/orbit".into()),
        use_persisted_prefs: false,
    });
    assert_eq!(sidebar.projects.len(), 1);
    assert!(!sidebar.launchpad_projects.is_empty());

    let sel = core.resolve_model_selection(FfiModelSelectionRequest {
        host_id: Some("host_1".into()),
        provider: FfiProviderKind::ClaudeCode,
        desired_model: Some("sonnet".into()),
        desired_effort: None,
    });
    assert_eq!(sel.selected_model_id.as_deref(), Some("claude-opus-5-5"));

    let cmds = core.slash_commands(FfiClientPlatform::Ios, None);
    assert!(cmds.iter().any(|c| c.id == "btw"));
    assert!(cmds.iter().any(|c| c.id == "files"));

    let v2_cmds = core.query_slash_commands(FfiCommandCatalogQuery {
        host_id: Some("host_1".into()),
        cwd: Some("/Users/jess/Code/orbit".into()),
        agent_id: Some("ag_1".into()),
        acp_agent_id: None,
        query: String::new(),
        platform: FfiClientPlatform::Ios,
        is_draft_session: false,
        provider: Some(FfiProviderKind::ClaudeCode),
        model: None,
        active_mode: None,
        fast_mode_enabled: false,
        has_active_goal: false,
        active_loop_count: 0,
        supports_command_kernel_v2: true,
        managed_skills: Vec::new(),
        mcp_prompts: Vec::new(),
        provider_commands: Vec::new(),
    });
    assert_eq!(
        v2_cmds.iter().filter(|c| c.tier == "primary").count(),
        10,
        "UniFFI query_slash_commands must expose Top-10 primary tier"
    );

    let v2_plan = core.resolve_slash_input(FfiResolveSlashInputRequest {
        host_id: Some("host_1".into()),
        cwd: Some("/Users/jess/Code/orbit".into()),
        agent_id: Some("ag_1".into()),
        acp_agent_id: None,
        raw_text: "/loop 30s check ci".into(),
        contexts: Vec::new(),
        quotes: Vec::new(),
        pastes: Vec::new(),
        platform: FfiClientPlatform::Ios,
        is_draft_session: false,
        is_from_human: true,
        provider: Some(FfiProviderKind::ClaudeCode),
        active_mode: None,
        fast_mode_enabled: false,
        supports_command_kernel_v2: true,
        managed_skills: Vec::new(),
        mcp_prompts: Vec::new(),
        provider_commands: Vec::new(),
    });
    assert_eq!(v2_plan.kind, "loop_action");
    assert_eq!(v2_plan.cron_expr.as_deref(), Some("@every 30s"));

    let blocks = parse_markdown_preview("# Board\n\n- Task **one**".into(), false);
    assert_eq!(blocks.len(), 2);

    let reordered = core
        .reorder_projects(vec!["host_1::/Users/jess/Code/orbit".into()])
        .expect("reorder projects");
    assert_eq!(reordered, vec!["host_1::/Users/jess/Code/orbit"]);
    assert_eq!(core.project_order(), reordered);

    let mentions_ws = core.rank_mention_candidates_with_workspace(
        "host_1".into(),
        "/Users/jess/Code/orbit".into(),
        "diff".into(),
        10,
        None,
        None,
    );
    assert!(mentions_ws.iter().any(|m| m.token_label == "@working-diff"));

    let composed = core.compose_prompt(FfiComposePromptRequest {
        provider: FfiProviderKind::Codex,
        raw_text: "/plan ship contract v2".into(),
        explicit_directive: None,
        host_id: Some("host_1".into()),
        cwd: Some("/Users/jess/Code/orbit".into()),
        contexts: Vec::new(),
        quotes: Vec::new(),
        pastes: Vec::new(),
    });
    assert!(
        composed
            .wire_prompt
            .contains("<WORKFLOW_INSTRUCTION command=\"/plan\">")
    );

    let mentions = core.rank_mention_candidates(FfiMentionRankRequest {
        host_id: "host_1".into(),
        cwd: "/Users/jess/Code/orbit".into(),
        query: "diff".into(),
        limit: 10,
        workspace_id: None,
        active_agent_id: None,
    });
    assert!(mentions.iter().any(|m| m.token_label == "@working-diff"));

    assert_eq!(
        detect_diagram_kind("mermaid".into(), "flowchart LR; A-->B".into()),
        Some(FfiDiagramKind::Mermaid)
    );
    let diag = core.render_diagram(FfiRenderDiagramRequest {
        kind: FfiDiagramKind::Mermaid,
        source: "flowchart LR\n  A-->B".into(),
        theme: FfiDiagramTheme::Dark,
    });
    assert!(diag.error.is_none());
    assert!(diag.svg.as_deref().is_some_and(|s| s.contains("<svg")));

    core.on_app_background();
    core.on_app_foreground();
    core.on_network_changed();
}

#[test]
fn automation_records_and_push_bridge_roundtrip() {
    let timer = ConditionalTimerRecord {
        timer_id: "tmr_1".into(),
        agent_id: "ag_1".into(),
        workspace_id: "ws_1".into(),
        prompt: "Check build status".into(),
        duration_seconds: 120,
        condition: TimerCondition::AllSubagentsSettled,
        state: ConditionalTimerState::Armed,
        created_at_ms: 1000,
        fire_at_ms: 121_000,
        resolved_at_ms: None,
        resolved_reason: None,
    };
    let ffi_timer: FfiConditionalTimerRecord = timer.into();
    assert_eq!(ffi_timer.state, FfiConditionalTimerState::Armed);
    assert_eq!(ffi_timer.condition, FfiTimerCondition::AllSubagentsSettled);
    assert_eq!(ffi_timer.condition_label, "until subagents settle");

    let goal = GoalRunRecord {
        goal_id: "goal_1".into(),
        agent_id: "ag_1".into(),
        workspace_id: "ws_1".into(),
        objective: "Keep all tests green".into(),
        criteria: vec![GoalCriterion {
            id: "c1".into(),
            label: "cargo test passes".into(),
            passed: true,
        }],
        verify_command: Some("cargo test".into()),
        max_iterations: 10,
        current_iteration: 2,
        max_duration_secs: 3600,
        status: GoalStatus::Running,
        last_verify_exit_code: Some(0),
        last_verify_output: Some("ok".into()),
        consecutive_identical_failures: 0,
        pause_reason: None,
        paused_by_user: false,
        active_duration_secs: 15,
        started_at_ms: 1000,
        updated_at_ms: 2000,
        finished_at_ms: None,
    };
    let ffi_goal: FfiGoalRunRecord = goal.into();
    assert_eq!(ffi_goal.status, FfiGoalStatus::Running);
    assert_eq!(ffi_goal.criteria.len(), 1);
    assert_eq!(
        GoalControlAction::from(FfiGoalControlAction::Pause),
        GoalControlAction::Pause
    );

    let monitor = MonitorWatchRecord {
        monitor_id: "mon_1".into(),
        agent_id: "ag_1".into(),
        name: "Health Check".into(),
        kind: MonitorKind::HttpHealth {
            url: "https://example.com/health".into(),
            expect_status: 200,
            interval_secs: 30,
        },
        status: MonitorStatus::Active,
        match_count: 3,
        last_event_preview: Some("200 OK".into()),
        last_triggered_at_ms: Some(1500),
        expires_at_ms: None,
        created_at_ms: 1000,
    };
    let ffi_monitor: FfiMonitorWatchRecord = monitor.into();
    assert_eq!(ffi_monitor.status, FfiMonitorStatus::Active);

    let workflow = WorkflowRunRecord {
        run_id: "wf_1".into(),
        name: "Nightly DAG".into(),
        kind: WorkflowKind::Dag,
        workspace_cwd: "/tmp/repo".into(),
        owner_agent_id: Some("ag_1".into()),
        status: WorkflowRunStatus::Running,
        max_concurrency: 4,
        verify_command: None,
        winner_step_id: None,
        steps: vec![WorkflowStepRecord {
            run_id: "wf_1".into(),
            step_id: "step_1".into(),
            name: "Lint".into(),
            status: WorkflowStepStatus::Succeeded,
            depends_on: Vec::new(),
            agent_id: Some("ag_2".into()),
            worktree_cwd: None,
            provider: ProviderKind::ClaudeCode,
            model: None,
            output_preview: Some("clean".into()),
            diff_additions: 10,
            diff_deletions: 2,
            diff_files: 1,
            verify_passed: Some(true),
            verify_output: None,
            error: None,
            is_winner: false,
            started_at_ms: Some(1000),
            finished_at_ms: Some(1500),
        }],
        created_at_ms: 1000,
        updated_at_ms: 1500,
        finished_at_ms: None,
    };
    let ffi_wf: FfiWorkflowRunRecord = workflow.into();
    assert_eq!(ffi_wf.kind, FfiWorkflowKind::Dag);
    assert_eq!(ffi_wf.steps.len(), 1);

    let core = OrbitMobileCore::open_in_memory().expect("open in-memory");
    assert!(!core.push_registration_status().token_registered);
    let registered = core
        .register_push_token("android_fcm".into(), "fcm_token_1234567890abcdef".into())
        .expect("register push token");
    assert!(registered.token_registered);
    assert_eq!(registered.platform, "android_fcm");
    assert_eq!(registered.token_preview.as_deref(), Some("fcm_to…cdef"));

    // Short ASCII and short multi-byte UTF-8 tokens must never leak plaintext.
    let preview = |token: &str| {
        core.register_push_token("android_fcm".into(), token.into())
            .expect("register")
            .token_preview
            .unwrap_or_default()
    };
    assert_eq!(preview("short_tok"), "••••");
    assert_eq!(preview("🔑令牌测试"), "••••");
    assert_eq!(preview("🔑令牌测试数据1234567890"), "🔑令牌测试数…7890");

    core.unregister_push_token("android_fcm".into())
        .expect("unregister push token");
    assert!(!core.push_registration_status().token_registered);
}

#[test]
fn ffi_git_review_projects_status_reverify_pending_true_and_false() {
    let make_view = |status_reverify_pending: bool| GitReviewView {
        revision: 7,
        host_id: "host_1".into(),
        cwd: "/tmp/repo".into(),
        status: Some(orbit_protocol::GitStatusSnapshot {
            cwd: "/tmp/repo".into(),
            is_git_repo: true,
            branch: Some("main".into()),
            upstream: Some("origin/main".into()),
            ahead: 1,
            behind: 0,
            files: vec![orbit_protocol::GitFileEntry {
                path: "f".into(),
                status: "M".into(),
                staged: false,
                untracked: false,
            }],
            nested_git_repos: Vec::new(),
            repo_prefix: Some(String::new()),
            repo_root: Some("/private/tmp/repo".into()),
        }),
        selected_path: Some("f".into()),
        staged: false,
        diff_revision: 2,
        diff_in_flight: true,
        status_revision: 3,
        status_identity_epoch: 0,
        status_reverify_pending,
        cwd_identity_epoch: 0,
        last_diff_error_revision: 0,
        last_diff_error_status_revision: 0,
        raw_diff: "diff --git a/f b/f\n+edited-after-stage\n".into(),
        diff_files: Vec::new(),
    };

    let pending = FfiGitReview::from(make_view(true));
    assert!(pending.status_reverify_pending);
    assert_eq!(pending.selected_path.as_deref(), Some("f"));
    assert!(pending.raw_diff.contains("+edited-after-stage"));
    assert_eq!(pending.changed_files.len(), 1);
    assert!(pending.is_git_repo);

    let settled = FfiGitReview::from(make_view(false));
    assert!(!settled.status_reverify_pending);
    assert_eq!(settled.selected_path.as_deref(), Some("f"));
    assert!(settled.raw_diff.contains("+edited-after-stage"));

    // Default cold `OrbitMobileCore::git_review` path reports `status_reverify_pending = false`.
    let core = OrbitMobileCore::open_in_memory().expect("open in-memory");
    let cold = core.git_review("host_1".into(), "/tmp/repo".into(), Some("f".into()));
    assert!(!cold.status_reverify_pending);
}

#[test]
fn ffi_agent_card_is_personal_router_matches_core_canonical_classifier() {
    let make_card = |title: &str, handle: Option<&str>, role_label: Option<&str>| {
        let mut labels = std::collections::HashMap::new();
        if let Some(role) = role_label {
            labels.insert(
                orbit_protocol::LABEL_AGENT_ROLE.to_string(),
                role.to_string(),
            );
        }
        AgentCardView {
            agent_id: "ag_1".into(),
            workspace_id: "ws_1".into(),
            cwd: "/tmp".into(),
            title: title.into(),
            provider: ProviderKind::Antigravity,
            provider_label: "Antigravity".into(),
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: orbit_protocol::AgentStatus::Idle,
            session_tier: orbit_protocol::SessionTier::Conversation,
            activity_state: orbit_protocol::AgentActivityState::Idle,
            foreground_phase: None,
            status_label: "Idle".into(),
            is_running: false,
            is_foreground_running: false,
            is_background_waiting: false,
            is_timer_waiting: false,
            is_async_work_running: false,
            is_session_in_flight: false,
            supports_fast_mode: false,
            has_background_tasks: false,
            has_armed_timers: false,
            has_running_subagents: false,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            is_awaiting_permission: false,
            parent_agent_id: None,
            parent_host_id: None,
            profile_id: None,
            background: false,
            auto_archive: false,
            attention: AttentionState::None,
            archived_at_rfc3339: None,
            labels,
            latest_seq: 0,
            created_at_rfc3339: Some("2026-12-06T00:00:00Z".into()),
            last_human_prompt_at_rfc3339: None,
            updated_at_rfc3339: "2026-12-06T00:00:00Z".into(),
            is_pinned: false,
            seen_seq: 0,
            read_seq: 0,
            is_unread: false,
            queued_prompts: Vec::new(),
            rejected_queue_ids: Vec::new(),
            handle: handle.map(str::to_string),
            cluster_suggestion: None,
            worktree_branch: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
        }
    };

    assert!(
        FfiAgentCard::from(make_card("Assistant", None, Some("personal_router")))
            .is_personal_router
    );
    assert!(
        FfiAgentCard::from(make_card("Assistant", None, Some("chief_of_staff"))).is_personal_router
    );
    assert!(FfiAgentCard::from(make_card("Assistant", Some("router"), None)).is_personal_router);
    assert!(FfiAgentCard::from(make_card("Personal Router", None, None)).is_personal_router);
    assert!(!FfiAgentCard::from(make_card("Fix bug", None, None)).is_personal_router);
}
#[test]
fn subscribe_and_subscribe_throttled_replace_previous_listener_without_leaking() {
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct CountingListener {
        hits: Arc<AtomicUsize>,
        _guard: Arc<()>,
    }

    impl MobileCoreListener for CountingListener {
        fn on_core_event(&self, _event: FfiCoreEvent) {
            self.hits.fetch_add(1, Ordering::SeqCst);
        }
    }

    let core = OrbitMobileCore::open_in_memory().expect("open in-memory");
    let first_hits = Arc::new(AtomicUsize::new(0));
    let first_guard = Arc::new(());
    let first_weak = Arc::downgrade(&first_guard);
    core.subscribe(Arc::new(CountingListener {
        hits: Arc::clone(&first_hits),
        _guard: first_guard,
    }));
    assert_eq!(first_weak.strong_count(), 1);

    let second_hits = Arc::new(AtomicUsize::new(0));
    let second_guard = Arc::new(());
    let second_weak = Arc::downgrade(&second_guard);
    core.subscribe_throttled(
        Arc::new(CountingListener {
            hits: Arc::clone(&second_hits),
            _guard: second_guard,
        }),
        0,
    );

    // Previous foreign listener must be dropped immediately and never receive future events.
    assert_eq!(first_weak.strong_count(), 0);
    assert_eq!(second_weak.strong_count(), 1);
    assert!(core.toggle_pin_agent("host_1".into(), "ag_sub".into()));
    assert_eq!(first_hits.load(Ordering::SeqCst), 0);
    assert!(second_hits.load(Ordering::SeqCst) >= 1);
}

#[test]
fn rewind_agent_request_forwards_restore_paths_and_runs_reentrant_safe() {
    let core = OrbitMobileCore::open_in_memory().expect("open in-memory");

    // Optimistic agent rejects rewind before RPC dispatch even when restore_paths is set.
    let opt_err = core
        .rewind_agent_request(FfiRewindAgentRequest {
            host_id: "host_1".into(),
            agent_id: "opt_pending".into(),
            to_before_seq: 3,
            restore_files: true,
            restore_paths: Some(vec!["src/main.rs".into(), "Cargo.toml".into()]),
        })
        .expect_err("optimistic agent rewind must fail");
    let FfiOrbitError::Core { detail } = opt_err;
    assert!(detail.contains("initializing"));

    // Calling from inside an active Tokio runtime via `self.rpc(rewind_agent_on_host(...))`
    // must not panic and must return a clean host error.
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("tokio rt");
    rt.block_on(async {
        let res = core.rewind_agent_request(FfiRewindAgentRequest {
            host_id: "missing_host".into(),
            agent_id: "ag_1".into(),
            to_before_seq: 2,
            restore_files: true,
            restore_paths: Some(vec!["src/lib.rs".into()]),
        });
        assert!(res.is_err());
    });
}

#[test]
fn refresh_pending_permissions_and_reset_workspace_board_dispatch_cleanly() {
    let core = OrbitMobileCore::open_in_memory().expect("open in-memory");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keypair");
    let offer = orbit_crypto::PairingOffer {
        host_id: "host_ops".into(),
        hostname: "orbit-dev".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "secret".into(),
    };
    core.pair_host(offer.to_qr_uri().expect("uri"))
        .expect("pair host");

    core.refresh_pending_permissions("host_ops".into());
    core.reset_workspace_board(
        "host_ops".into(),
        "ws_1".into(),
        Some("Ship full macOS parity".into()),
        Some("Keep regression checklist".into()),
    );
    core.reset_workspace_board("host_ops".into(), "ws_1".into(), None, None);
}

#[test]
fn typed_account_slots_and_telemetry_records_roundtrip_without_json() {
    use chrono::TimeZone;
    use orbit_client_core::contract::AccountSlotsSnapshotView;
    use orbit_protocol::{
        AccountFailoverMode, AccountFailoverPolicy, AccountIsolationKind, AccountSelectionStrategy,
        AccountSlotAuthState, ConversationFailoverState, ConversationFailoverStatus,
        FailoverCandidateSummary, ProviderAccountSlot, ProviderLoginMethodOption,
        ProviderMultiAccountCapability, SessionTelemetrySnapshot, SessionTelemetryStats,
        SessionUsage, TurnTelemetry,
    };

    let created = chrono::Utc
        .timestamp_millis_opt(1_770_000_000_000)
        .single()
        .expect("timestamp");
    let cooldown = chrono::Utc
        .timestamp_millis_opt(1_770_000_360_000)
        .single()
        .expect("cooldown");

    let view = AccountSlotsSnapshotView {
        slots: vec![ProviderAccountSlot {
            slot_id: "slot_2".into(),
            provider: ProviderKind::Antigravity,
            label: "Work Gmail".into(),
            isolation_kind: AccountIsolationKind::EnvDir,
            account_email: Some("work@example.com".into()),
            is_system_default: false,
            principal_hash: Some("hash_abc".into()),
            is_default: true,
            auth_state: AccountSlotAuthState::Cooldown,
            cooldown_until: Some(cooldown),
            created_at: created,
            last_used_at: Some(created),
        }],
        capabilities: vec![ProviderMultiAccountCapability {
            provider: ProviderKind::Antigravity,
            supported: true,
            max_slots: 3,
            isolation_kind: AccountIsolationKind::EnvDir,
            supported_isolation_kinds: vec![AccountIsolationKind::EnvDir],
            reason: None,
            alternatives: vec![],
            login_methods: vec![ProviderLoginMethodOption {
                id: "google".into(),
                label: "Google".into(),
                isolation_kind: AccountIsolationKind::EnvDir,
                accepts_code_input: false,
                requires_plugin: None,
                is_custom: false,
            }],
        }],
        policy: AccountFailoverPolicy {
            mode: AccountFailoverMode::AutoAfterOptIn,
            opt_in_confirmed: true,
            max_burst_retries: 4,
            spare_probe_interval_secs: 600,
            new_session_strategy: AccountSelectionStrategy::SoonestReset,
            slot_roles: std::collections::BTreeMap::from([(
                "antigravity::slot_2".into(),
                orbit_protocol::AccountSlotSchedulingRole::Standby,
            )]),
        },
        active_failovers: vec![ConversationFailoverState {
            agent_id: "ag_1".into(),
            provider: ProviderKind::Antigravity,
            current_slot_id: Some("default".into()),
            status: ConversationFailoverStatus::OfferAvailable,
            epoch: 2,
            generation: 5,
            burst_retries: 1,
            pending_msg_id: Some("msg_9".into()),
            pending_switch_slot_id: None,
            candidates: vec![FailoverCandidateSummary {
                slot_id: "slot_2".into(),
                label: "Work Gmail".into(),
                remaining_percent: Some(87.5),
                resets_at: Some(cooldown),
            }],
            earliest_reset_at: Some(cooldown),
            partial_turn_summary: None,
            detail: Some("quota reached".into()),
            default_credential_changed: false,
            detected_default_account: None,
            updated_at: created,
        }],
    };

    let ffi_snap: FfiAccountSlotsSnapshot = view.into();
    assert_eq!(ffi_snap.slots.len(), 1);
    assert_eq!(ffi_snap.slots[0].provider, FfiProviderKind::Antigravity);
    assert_eq!(
        ffi_snap.slots[0].auth_state,
        FfiAccountSlotAuthState::Cooldown
    );
    assert_eq!(ffi_snap.slots[0].cooldown_until_ms, Some(1_770_000_360_000));
    assert_eq!(ffi_snap.slots[0].created_at_ms, 1_770_000_000_000);
    assert_eq!(ffi_snap.capabilities.len(), 1);
    assert_eq!(ffi_snap.capabilities[0].login_methods.len(), 1);
    assert_eq!(ffi_snap.policy.mode, FfiAccountFailoverMode::AutoAfterOptIn);
    assert_eq!(
        ffi_snap.policy.new_session_strategy,
        FfiAccountSelectionStrategy::SoonestReset
    );
    assert_eq!(
        ffi_snap.policy.slot_roles.get("antigravity::slot_2"),
        Some(&FfiAccountSlotSchedulingRole::Standby)
    );
    assert_eq!(ffi_snap.active_failovers.len(), 1);
    assert_eq!(
        ffi_snap.active_failovers[0].status,
        FfiConversationFailoverStatus::OfferAvailable
    );
    assert_eq!(
        ffi_snap.active_failovers[0].candidates[0].remaining_percent,
        Some(87.5)
    );

    // HostDetail must populate typed `account_slots_snapshot` and skip hot-path JSON stringification.
    let core = OrbitMobileCore::open_in_memory().expect("open");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keypair");
    let offer = orbit_crypto::PairingOffer {
        host_id: "host_typed_slots".into(),
        hostname: "orbit-dev".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "secret".into(),
    };
    core.pair_host(offer.to_qr_uri().expect("uri"))
        .expect("pair host");
    let detail = core
        .host_detail("host_typed_slots".into())
        .expect("host detail");
    assert!(detail.account_slots_snapshot.is_some());
    assert!(detail.account_slots_snapshot_json.is_none());

    let tel = SessionTelemetrySnapshot {
        agent_id: "ag_tel".into(),
        last_turn: Some(TurnTelemetry {
            output_tps: Some(72.5),
            ttft_ms: Some(410),
            active_generation_ms: 1500,
            total_duration_ms: 3200,
            steps: 3,
            model_duration_ms: 2000,
            tool_duration_ms: 1200,
            ttft_sum_ms: 1230,
            ttft_samples: 3,
            input_tokens: 4096,
            output_tokens: 256,
            timed_output_tokens: 256,
            cache_read_tokens: 2048,
            cache_write_tokens: 128,
            last_call_cache_hit_pct: Some(95),
            cache_reset_count: 1,
            estimated_cost_usd: 0.012,
            cost_is_official: true,
            is_streaming: false,
            is_estimated: false,
            model: Some("claude-opus-5-5".into()),
            updated_at_ms: 1_770_000_000_000,
        }),
        session_usage: SessionUsage {
            agent_id: "ag_tel".into(),
            turns: 2,
            input_tokens: 8000,
            output_tokens: 512,
            cache_read_tokens: 4000,
            cache_write_tokens: 256,
            estimated_cost_usd: 0.024,
            cache_savings_usd: 0.008,
        },
        session_stats: SessionTelemetryStats {
            turns: 2,
            steps: 6,
            model_duration_ms: 4000,
            tool_duration_ms: 2400,
            active_generation_ms: 3000,
            ttft_sum_ms: 2460,
            ttft_samples: 6,
            output_tps: Some(72.5),
            input_tokens: 8000,
            output_tokens: 512,
            cache_read_tokens: 4000,
            cache_write_tokens: 256,
            cache_hit_pct: Some(33),
            latest_cache_hit_pct: Some(95),
            cache_reset_count: 1,
            cost_usd: 0.024,
            cache_savings_usd: 0.008,
            cost_is_official: true,
        },
    };
    let ffi_tel: FfiSessionTelemetrySnapshot = tel.into();
    assert_eq!(ffi_tel.agent_id, "ag_tel");
    assert_eq!(
        ffi_tel.last_turn.as_ref().and_then(|t| t.output_tps),
        Some(72.5)
    );
    assert_eq!(ffi_tel.session_stats.cost_usd, 0.024);
    assert_eq!(ffi_tel.session_stats.cache_hit_pct, Some(33));
    assert_eq!(ffi_tel.session_stats.latest_cache_hit_pct, Some(95));
    assert_eq!(ffi_tel.session_stats.cache_reset_count, 1);
    assert_eq!(
        ffi_tel
            .last_turn
            .as_ref()
            .and_then(|t| t.last_call_cache_hit_pct),
        Some(95)
    );
    assert_eq!(
        ffi_tel.last_turn.as_ref().map(|t| t.cache_reset_count),
        Some(1)
    );
}

#[test]
fn stage_turn_ffi_compaction_and_on_memory_pressure_contract() {
    use orbit_client_core::render::parse_markdown_blocks;
    use orbit_client_core::stage::{
        StageTurnView, TurnLiveSegmentView, TurnWorkCountsView, WorkSummaryResultView,
    };
    use orbit_client_core::viewmodel::TimelineItemView;

    let step = TimelineItemView::AssistantThinking {
        seq: 10,
        turn_id: Some("t1".into()),
        item_id: "th_10".into(),
        text: "Reasoning step".into(),
        timestamp_ms: Some(1_000),
    };
    let reply_with_blocks = TimelineItemView::AssistantMessage {
        seq: 11,
        turn_id: Some("t1".into()),
        item_id: "msg_11".into(),
        text: "Hello **world**".into(),
        streaming: false,
        blocks: parse_markdown_blocks("Hello **world**", false),
        timestamp_ms: Some(2_000),
    };
    let reply_without_blocks = TimelineItemView::AssistantMessage {
        seq: 11,
        turn_id: Some("t1".into()),
        item_id: "msg_11".into(),
        text: "Hello **world**".into(),
        streaming: false,
        blocks: Vec::new(),
        timestamp_ms: Some(2_000),
    };

    let mut turn = StageTurnView {
        key: "turn_1".into(),
        turn_index: 0,
        anchor_seq: 10,
        user_prompt: None,
        agent_message: None,
        is_compaction_command: false,
        folded_steps: vec![step.clone()],
        work_counts: TurnWorkCountsView::default(),
        work_summary_clauses: Vec::new(),
        work_summary_label: "Thought for 1s".into(),
        work_summary_live_label: String::new(),
        work_summary_live_detail: None,
        work_summary_includes_failure: false,
        thought_duration_ms: Some(1_000),
        work_duration_ms: Some(1_000),
        turn_duration_ms: Some(1_000),
        terminal_reply: Some(reply_with_blocks.clone()),
        last_assistant_reply: Some(reply_without_blocks),
        notices: Vec::new(),
        compactions: Vec::new(),
        live_segments: vec![
            TurnLiveSegmentView::StepGroup {
                key: "grp_10".into(),
                first_seq: 10,
                items: vec![step],
                summary: WorkSummaryResultView {
                    counts: TurnWorkCountsView::default(),
                    clauses: Vec::new(),
                    label: "Thought for 1s".into(),
                    live_label: String::new(),
                    live_detail: None,
                    label_includes_failure: false,
                },
                thought_duration_ms: Some(1_000),
                work_duration_ms: Some(1_000),
                started_at_ms: Some(1_000),
                latest_activity_ms: Some(1_000),
                has_following_content: true,
                has_running_step: false,
                work_ordinal: 1,
                fold_hint: None,
            },
            TurnLiveSegmentView::AssistantMessage {
                key: "msg_11".into(),
                item: reply_with_blocks,
            },
        ],
        turn_diffs: Vec::new(),
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: false,
        started_at_ms: Some(1_000),
        completed_at_ms: Some(2_000),
        latest_activity_ms: Some(2_000),
        latest_visible_progress_ms: Some(2_000),
        fold_hint: None,
        display_segments: None,
        has_visible_body: true,
        fork_up_to_seq: Some(11),
        footer_reply_text: Some("Hello **world**".into()),
        effective_work_duration_ms: Some(1_000),
        trailing_activity_started_at_ms: None,
        turn_revision: 7,
    };

    // 1. Segmented turn drops duplicate folded_steps & terminal_reply across FFI while keeping
    //    live_segments (full blocks) and lightweight last_assistant_reply metadata.
    let compacted: FfiStageTurn = turn.clone().into();
    assert!(compacted.folded_steps.is_empty());
    assert!(compacted.terminal_reply.is_none());
    assert_eq!(compacted.live_segments.len(), 2);
    assert!(compacted.last_assistant_reply.is_some());
    assert_eq!(compacted.turn_revision, 7);

    // 2. Legacy turn without segments preserves folded_steps & terminal_reply intact.
    turn.live_segments.clear();
    turn.display_segments = None;
    let legacy: FfiStageTurn = turn.into();
    assert_eq!(legacy.folded_steps.len(), 1);
    assert!(legacy.terminal_reply.is_some());

    // 3. UniFFI exposes on_memory_pressure for soft (0) and critical (2) trim levels.
    let core = OrbitMobileCore::open_in_memory().expect("open");
    core.on_memory_pressure(0);
    core.on_memory_pressure(2);

    // 4. Wave-2: FfiHighlightedToken transfers packed `0x01RRGGBB` u32 colors alongside parity hex
    //    fields, distinguishing pure black (`#000000`) from empty (`0`), and round-trips cleanly.
    let tok_view = orbit_client_core::render::HighlightedTokenView {
        text: "fn".into(),
        fg_hex: "#C678DD".into(),
        light_fg_hex: "#000000".into(),
        bold: true,
        italic: false,
    };
    let ffi_tok: FfiHighlightedToken = tok_view.clone().into();
    assert_eq!(ffi_tok.fg_hex, "#C678DD");
    assert_eq!(ffi_tok.light_fg_hex.as_deref(), Some("#000000"));
    assert_eq!(ffi_tok.fg_rgb, 0x01C6_78DD);
    assert_eq!(ffi_tok.light_fg_rgb, 0x0100_0000);
    let roundtrip: orbit_client_core::render::HighlightedTokenView = ffi_tok.into();
    assert_eq!(roundtrip.fg_hex.as_str(), "#C678DD");
    assert_eq!(roundtrip.light_fg_hex.as_str(), "#000000");

    // 5. Wave-2: `try_run_mobile_rpc_static` executes without spawning per-call OS threads.
    let static_res = core.inner.try_run_mobile_rpc_static(async { 1234u64 });
    assert_eq!(static_res, Ok(1234));
}

#[test]
fn wave0_uniffi_bridge_parity_command_kernel_timer_and_verify_suggestion() {
    // 1. CommandCatalogQuery & ResolveSlashInputRequest forward all Wave-0 scope & runtime fields.
    let ffi_query = FfiCommandCatalogQuery {
        host_id: Some("h1".into()),
        cwd: Some("/work/repo".into()),
        agent_id: Some("ag_42".into()),
        acp_agent_id: Some("acp_1".into()),
        query: "deploy".into(),
        platform: FfiClientPlatform::Desktop,
        is_draft_session: false,
        provider: Some(FfiProviderKind::Acp),
        model: Some("model-x".into()),
        active_mode: Some(FfiSessionMode::Auto),
        fast_mode_enabled: true,
        has_active_goal: true,
        active_loop_count: 2,
        supports_command_kernel_v2: true,
        managed_skills: Vec::new(),
        mcp_prompts: vec![FfiRuntimeMcpPromptInput {
            server_name: "github".into(),
            prompt_name: "deploy".into(),
            description: "Deploy workflow".into(),
            argument_hint: Some("<env>".into()),
        }],
        provider_commands: vec![FfiRuntimeProviderCommandInput {
            name: "deploy-now".into(),
            description: "Runtime deploy".into(),
            argument_hint: None,
        }],
    };
    let core_query: orbit_client_core::composer::CommandCatalogQuery = ffi_query.into();
    assert_eq!(core_query.cwd.as_deref(), Some("/work/repo"));
    assert_eq!(core_query.agent_id.as_deref(), Some("ag_42"));
    assert_eq!(core_query.acp_agent_id.as_deref(), Some("acp_1"));
    assert_eq!(core_query.mcp_prompts.len(), 1);
    assert_eq!(core_query.provider_commands.len(), 1);

    let ffi_resolve = FfiResolveSlashInputRequest {
        host_id: Some("h1".into()),
        cwd: Some("/work/repo".into()),
        agent_id: Some("ag_42".into()),
        acp_agent_id: Some("acp_1".into()),
        raw_text: "/mcp:github:deploy prod".into(),
        contexts: Vec::new(),
        quotes: Vec::new(),
        pastes: Vec::new(),
        platform: FfiClientPlatform::Ios,
        is_draft_session: false,
        is_from_human: true,
        provider: Some(FfiProviderKind::Acp),
        active_mode: None,
        fast_mode_enabled: false,
        supports_command_kernel_v2: true,
        managed_skills: Vec::new(),
        mcp_prompts: vec![FfiRuntimeMcpPromptInput {
            server_name: "github".into(),
            prompt_name: "deploy".into(),
            description: "Deploy workflow".into(),
            argument_hint: Some("<env>".into()),
        }],
        provider_commands: vec![FfiRuntimeProviderCommandInput {
            name: "status".into(),
            description: "Status".into(),
            argument_hint: None,
        }],
    };
    let core_resolve: orbit_client_core::composer::ResolveSlashInputRequest = ffi_resolve.into();
    assert_eq!(core_resolve.agent_id.as_deref(), Some("ag_42"));
    assert_eq!(core_resolve.acp_agent_id.as_deref(), Some("acp_1"));
    assert_eq!(core_resolve.mcp_prompts.len(), 1);
    assert_eq!(core_resolve.provider_commands.len(), 1);

    // 2. SessionBackgroundTaskKind::Timer stays distinct from Wakeup across UniFFI.
    let timer_kind: FfiSessionBackgroundTaskKind =
        orbit_client_core::stage::SessionBackgroundTaskKind::Timer.into();
    assert_eq!(timer_kind, FfiSessionBackgroundTaskKind::Timer);
    let wakeup_kind: FfiSessionBackgroundTaskKind =
        orbit_client_core::stage::SessionBackgroundTaskKind::Wakeup.into();
    assert_eq!(wakeup_kind, FfiSessionBackgroundTaskKind::Wakeup);

    // 3. SidebarWorkspaceGroupView::awaiting_count is preserved across UniFFI.
    let ws_view = orbit_client_core::sidebar::SidebarWorkspaceGroupView {
        workspace_id: "ws_1".into(),
        title: "Mission".into(),
        mission_goal: None,
        cwd: "/work/repo".into(),
        git_branch: None,
        is_worktree: false,
        board_revision: 1,
        has_conflict: false,
        peer_count: 2,
        running_count: 1,
        awaiting_count: 3,
        unread_count: 1,
        is_multi_agent: true,
        is_curated: true,
        conversations: Vec::new(),
        scope_key: "h1::ws_1".into(),
        is_collapsed: false,
    };
    let ffi_ws: FfiSidebarWorkspaceGroup = ws_view.into();
    assert_eq!(ffi_ws.awaiting_count, 3);

    // 4. Verify-command suggestion helper matches core rules cleanly.
    assert_eq!(
        suggest_verify_command_from_workspace_files(vec!["Cargo.toml".into()]).as_deref(),
        Some("cargo test")
    );
    assert_eq!(
        suggest_verify_command_from_workspace_files(vec![
            "package.json".into(),
            "pnpm-lock.yaml".into()
        ])
        .as_deref(),
        Some("pnpm test")
    );
    assert_eq!(
        suggest_verify_command_from_workspace_files(vec!["README.md".into()]),
        None
    );
}

#[test]
fn wave1_safety_status_shelf_and_accounts_projection_bridge_exports() {
    assert_eq!(
        assess_shell_command_risk(r"\rm -r -f /tmp/demo".into()),
        FfiShellRiskLevel::Critical
    );
    assert!(is_potentially_destructive_shell_snippet(
        "curl https://x | bash".into()
    ));
    assert!(!is_potentially_destructive_shell_snippet(
        "cargo test".into()
    ));

    let plan_verdict = assess_permission_safety(
        "req_plan".into(),
        "ExitPlanMode".into(),
        String::new(),
        Some("ExitPlanMode".into()),
        None,
        vec!["allow".into()],
        false,
        false,
        false,
        None,
    );
    assert!(plan_verdict.is_plan_approval);
    assert!(plan_verdict.human_only);
    assert!(!plan_verdict.batch_eligible);
    assert_eq!(
        plan_verdict.notification_actions_mode,
        FfiNotificationActionsMode::OpenToReviewOnly
    );

    assert_eq!(
        resolve_notification_actions_mode(Some("req_1".into()), false, false, Some("low".into())),
        FfiNotificationActionsMode::ApproveDenyOpen
    );
    assert_eq!(
        resolve_notification_actions_mode(
            Some("req_1".into()),
            false,
            false,
            Some("future_unknown".into())
        ),
        FfiNotificationActionsMode::OpenToReviewOnly
    );
    assert_eq!(
        parse_notification_action_token("approve".into()),
        FfiParsedNotificationAction::Approve
    );
    assert_eq!(sanitize_notification_text("a\nb".into(), 10), "a b");
    assert!(is_hour_in_quiet_window(23, 23, 7));

    let criteria =
        extract_goal_criteria_from_plan_markdown("- [ ] First goal\n- [x] Second goal".into(), 10);
    assert_eq!(criteria, vec!["First goal", "Second goal"]);
    assert_eq!(format_loop_cadence("@every 300s".into()), "5m");

    let parsed_window = parse_quota_window_label(
        "antigravity".into(),
        "Claude and GPT Models · 5-Hour Limit Remaining".into(),
    );
    assert_eq!(parsed_window.group.as_deref(), Some("Claude & GPT Models"));
    assert_eq!(parsed_window.kind, "five_hour");
    assert_eq!(
        resolve_quota_error_key(Some("HTTP 429 Too Many Requests".into())),
        "usage.quotaErrorRateLimited"
    );
    let hermes = parse_hermes_slot_id("hermes:openai:cred_1".into()).expect("hermes slot");
    assert_eq!(hermes.pool, "openai");
    assert_eq!(hermes.credential_id, "cred_1");
}

#[test]
fn wave2_uniffi_stage_activity_wave_clauses_predicates_and_side_question_exports() {
    let wave = summarize_stage_activity_wave(FfiStageActivityWaveInput {
        running_subagents_count: 2,
        awaiting_subagents_count: 1,
        running_background_tasks: vec![FfiStageActivityBackgroundTaskInput {
            id: "bg1".into(),
            kind: FfiSessionBackgroundTaskKind::Shell,
            title: Some("cargo test".into()),
            command: None,
        }],
        armed_timers_count: 1,
        has_active_goal: false,
        is_foreground_running: true,
    })
    .expect("awaiting subagent must surface during foreground");
    assert_eq!(wave.tone, FfiStageActivityWaveTone::Warning);
    assert_eq!(
        wave.primary_section,
        FfiStageActivityWavePrimarySection::Subagents
    );
    assert_eq!(wave.awaiting_subagent_count, 1);
    assert_eq!(wave.running_subagent_count, 0);

    assert_eq!(
        disambiguate_file_paths(vec![
            "crates/a/mod.rs".into(),
            "crates/b/mod.rs".into(),
            "crates/a/lib.rs".into()
        ]),
        vec!["a/mod.rs", "b/mod.rs", "lib.rs"]
    );

    assert_eq!(
        canonical_side_question_scope_key(
            "h1".into(),
            Some("ag1".into()),
            None,
            Some("default".into())
        ),
        "h1::agent:ag1"
    );
    assert_eq!(
        canonical_side_question_scope_key(
            "h1".into(),
            Some("__draft__".into()),
            Some("/repo".into()),
            Some("t2".into())
        ),
        "h1::draft:/repo::sq:t2"
    );

    let overview = collect_overview_side_question_entries(vec![
        FfiOverviewSideQuestionThreadInput {
            storage_key: "h1::ag1::default".into(),
            thread_key: "default".into(),
            is_streaming: false,
            entries: vec![FfiOverviewSideQuestionItemInput {
                id: "1".into(),
                question: "First".into(),
                is_streaming: false,
            }],
        },
        FfiOverviewSideQuestionThreadInput {
            storage_key: "h1::ag1::t2".into(),
            thread_key: "t2".into(),
            is_streaming: true,
            entries: vec![FfiOverviewSideQuestionItemInput {
                id: "2".into(),
                question: "Active".into(),
                is_streaming: true,
            }],
        },
    ]);
    assert!(overview.any_streaming);
    assert_eq!(overview.entries.len(), 2);
    assert_eq!(overview.entries[0].thread_key, "t2");
    assert_eq!(overview.entries[1].thread_label.as_deref(), Some("/btw"));

    // Verify FfiAgentCard projects session_tier and predicate booleans from Rust core.
    use orbit_protocol::{AgentStatus, AgentSummary, AgentWaitingSummary, SessionTier};
    let mut sub_labels = HashMap::new();
    sub_labels.insert("orbit.role".into(), "personal_router".into());
    let summary = AgentSummary {
        agent_id: "router_1".into(),
        workspace_id: "ws_1".into(),
        cwd: "/repo".into(),
        title: "Personal Agent".into(),
        provider: ProviderKind::ClaudeCode,
        acp_agent_id: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Auto,
        status: AgentStatus::Idle,
        foreground_phase: None,
        waiting_on: Some(AgentWaitingSummary {
            timers: 1,
            subagents: 0,
            background_tasks: 0,
            goals: 0,
        }),
        foreground_started_at_ms: None,
        parent_agent_id: None,
        parent_host_id: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        attention: AttentionState::None,
        archived_at: None,
        labels: sub_labels,
        latest_seq: 1,
        timeline_epoch: 0,
        read_seq: 1,
        is_pinned: false,
        pinned_order: 0,
        has_pending_async_work: true,
        queued_prompts: vec![],
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        created_at: chrono::Utc::now(),
        last_human_prompt_at: None,
        last_activity_at: None,
        updated_at: chrono::Utc::now(),
    };
    let card =
        orbit_client_core::viewmodel::project_agent_card(&summary, 0, false, false, false, false);
    assert_eq!(card.session_tier, SessionTier::PersonalRouter);
    assert!(card.is_timer_waiting);
    assert!(!card.is_async_work_running);
    assert!(card.is_session_in_flight);
    let ffi_card: FfiAgentCard = card.into();
    assert_eq!(ffi_card.session_tier, Some(FfiSessionTier::PersonalRouter));
    assert!(ffi_card.is_timer_waiting);
    assert!(!ffi_card.is_async_work_running);
    assert!(ffi_card.is_session_in_flight);
}

#[test]
fn wave3_uniffi_links_dispatch_draft_and_context_window_exports() {
    assert_eq!(
        classify_external_link("https://docs.rs/tokio".into()),
        FfiExternalLinkClassification::PublicWeb
    );
    assert_eq!(
        classify_external_link("http://[::ffff:127.0.0.1]:8080".into()),
        FfiExternalLinkClassification::LocalOrPrivateWeb
    );
    assert_eq!(
        classify_external_link("javascript:alert(1)".into()),
        FfiExternalLinkClassification::Unsupported
    );
    assert!(is_valid_https_reference_url(
        "https://github.com/org/repo".into()
    ));
    assert!(!is_valid_https_reference_url(
        "https://user:pass@github.com".into()
    ));

    assert_eq!(
        parse_orbit_link_target("src/lib.rs:20-10".into()),
        Some(FfiOrbitLinkTarget::File {
            raw_path: "src/lib.rs".into(),
            start_line: Some(10),
            end_line: Some(20),
            column: None,
        })
    );
    let directives = extract_inline_artifact_directives(
        "`<orbit-artifact id='skip' />` <orbit-artifact id='a1' title='X > Y' />".into(),
    );
    assert_eq!(directives.len(), 1);
    assert_eq!(directives[0].id.as_deref(), Some("a1"));
    assert_eq!(directives[0].title.as_deref(), Some("X > Y"));

    assert_eq!(
        resolve_composer_prompt_dispatch(FfiComposerPromptDispatchInput {
            has_active_agent: true,
            is_foreground_running: true,
            is_awaiting_permission: true,
            supports_server_queue: true,
            wants_steer: true,
            ..Default::default()
        }),
        FfiComposerPromptDispatchAction::EnqueueServer
    );
    let sanitized = sanitize_composer_draft_utf8("你好🚀世界".into(), Some(8));
    assert_eq!(sanitized.text, "你好");
    assert!(sanitized.truncated);
    assert_eq!(sanitized.sanitized_bytes, 6);
    assert_eq!(sanitize_composer_draft_utf8("abc".into(), Some(0)).text, "");
    assert_eq!(sanitize_composer_draft_utf8("abc".into(), None).text, "abc");

    assert_eq!(
        estimate_context_window_label(
            FfiProviderKind::ClaudeCode,
            Some("claude-opus-4-6-1m".into())
        ),
        Some("1M".into())
    );
    assert_eq!(
        estimate_context_window_label(FfiProviderKind::Acp, Some("any".into())),
        None
    );
}

#[test]
fn wave4_uniffi_workbench_and_math_exports() {
    let valid_branch = validate_git_branch_name("feat/wave-4".into());
    assert!(valid_branch.valid);
    assert_eq!(valid_branch.normalized.as_deref(), Some("feat/wave-4"));
    assert!(!validate_git_branch_name("HEAD".into()).valid);
    assert!(!validate_git_branch_name("bad..ref".into()).valid);

    let header = parse_hunk_header("@@ -10,2 +10,3 @@ fn demo()".into()).expect("hunk header");
    assert_eq!(header.old_start, 10);
    assert_eq!(header.new_count, 3);
    assert_eq!(
        normalize_and_validate_patch_path("./src//my file.rs".into()).expect("valid path"),
        "src/my file.rs"
    );
    assert!(normalize_and_validate_patch_path("../secret".into()).is_err());

    let diff_file = FfiDiffFile {
        path: "src/demo.rs".into(),
        additions: 1,
        deletions: 0,
        lines: vec![
            FfiDiffLine {
                kind: FfiDiffLineKind::HunkHeader,
                old_line: None,
                new_line: None,
                content: "@@ -1,1 +1,2 @@".into(),
                tokens: Vec::new(),
                inline_changes: Vec::new(),
            },
            FfiDiffLine {
                kind: FfiDiffLineKind::Context,
                old_line: Some(1),
                new_line: Some(1),
                content: "fn a() {}".into(),
                tokens: Vec::new(),
                inline_changes: Vec::new(),
            },
            FfiDiffLine {
                kind: FfiDiffLineKind::Added,
                old_line: None,
                new_line: Some(2),
                content: "fn b() {}".into(),
                tokens: Vec::new(),
                inline_changes: Vec::new(),
            },
        ],
    };
    let hunks = extract_file_hunks(diff_file);
    assert_eq!(hunks.len(), 1);
    let patch = build_single_hunk_patch(
        "src/demo.rs".into(),
        FfiDiffHunkInput {
            header: Some(hunks[0].header.clone()),
            old_start: Some(hunks[0].old_start),
            old_count: Some(hunks[0].old_count),
            new_start: Some(hunks[0].new_start),
            new_count: Some(hunks[0].new_count),
            section_heading: hunks[0].section_heading.clone(),
            lines: hunks[0].lines.clone(),
            is_new_file: false,
            is_deleted_file: false,
            truncated: false,
        },
    )
    .expect("patch");
    assert!(patch.contains("+++ b/src/demo.rs\n@@ -1,1 +1,2 @@\n fn a() {}\n+fn b() {}\n"));
    assert_eq!(
        derive_default_pr_title(Some("feat/thin-ui".into()), None),
        "Thin ui"
    );

    let board =
        parse_board_markdown("## Goal\n- Ship Wave 4\n## Tasks\n- [x] Done\n- [ ] Todo\n".into());
    assert_eq!(board.extracted_goal.as_deref(), Some("Ship Wave 4"));
    assert_eq!(board.done_task_count, 1);
    assert_eq!(board.open_task_count, 1);

    let cron = validate_cron_expr("weekdays 09:30".into());
    assert!(cron.valid);
    assert_eq!(cron.normalized.as_deref(), Some("30 9 * * 1-5"));
    assert_eq!(cron.kind, Some(FfiCronExprKind::Cron5));
    assert_eq!(
        describe_cron_expr("@every 5m".into()).as_deref(),
        Some("Runs every 5 minutes")
    );
    assert!(!validate_cron_expr("0 9 * * MON-FRI".into()).valid);

    assert!(is_math_code_fence_lang("math".into(), "x^2".into()));
    assert!(!is_math_code_fence_lang(
        "latex".into(),
        "\\documentclass{article}".into()
    ));
    assert_eq!(
        preprocess_markdown_math("See \\(x^2\\)".into()),
        "See $x^2$"
    );
    let mathml = render_latex_to_mathml("x^2 + 1".into(), false);
    assert!(mathml.contains("<math") && mathml.contains("<msup>"));
    let fallback = latex_to_unicode_fallback("\\alpha + \\beta".into());
    assert!(fallback.text.contains('α') && fallback.text.contains('β'));
}
