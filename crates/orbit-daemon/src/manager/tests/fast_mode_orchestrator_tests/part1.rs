use super::*;

#[tokio::test]
async fn create_agent_explicit_false_overrides_fast_profile_and_gates_capability() {
    let (dir, store, orch) = test_orchestrator("create_override").await;
    let now = Utc::now();
    store
        .upsert_profile(&orbit_protocol::AgentProfile {
            profile_id: "prof_fast".into(),
            name: "Fast Opus".into(),
            provider: ProviderKind::ClaudeCode,
            acp_agent_id: None,
            model: Some("claude-opus-4-6".into()),
            effort: Some(ReasoningEffort::High),
            fast_mode: true,
            mode: SessionMode::AcceptEdits,
            when_to_use: "Fast coding".into(),
            system_prompt_append: None,
            mcp_policy: orbit_protocol::McpToolPolicy::default(),
            created_at: now,
            updated_at: now,
        })
        .expect("save profile");

    // 1. Explicit `Some(false)` overrides `profile.fast_mode == true`
    let ag_override = orch
        .create_and_start_agent(mk_spec(
            &dir,
            ProviderKind::ClaudeCode,
            None,
            Some("prof_fast"),
            Some(false),
        ))
        .await
        .expect("create with explicit false");
    assert!(
        !ag_override.fast_mode,
        "explicit fast_mode=Some(false) must override profile.fast_mode=true"
    );
    let persisted = store
        .get_agent(&ag_override.agent_id)
        .expect("get")
        .expect("exists");
    assert!(!persisted.fast_mode);

    // 2. `None` inherits `profile.fast_mode == true` on a fast-capable model
    let ag_inherit = orch
        .create_and_start_agent(mk_spec(
            &dir,
            ProviderKind::ClaudeCode,
            None,
            Some("prof_fast"),
            None,
        ))
        .await
        .expect("create inheriting profile fast_mode");
    assert!(
        ag_inherit.fast_mode,
        "fast_mode=None must inherit profile.fast_mode=true"
    );

    // 3. `None` inheriting fast profile while overridden to unsupported model clamps to `false`
    let ag_clamped = orch
        .create_and_start_agent(mk_spec(
            &dir,
            ProviderKind::ClaudeCode,
            Some("claude-sonnet-4-6"),
            Some("prof_fast"),
            None,
        ))
        .await
        .expect("create clamped to false on unsupported model");
    assert!(
        !ag_clamped.fast_mode,
        "inherited profile fast_mode must clamp to false on unsupported model"
    );

    // 4. Explicit `Some(true)` on an unsupported model returns an actionable error
    let err = orch
        .create_and_start_agent(mk_spec(
            &dir,
            ProviderKind::ClaudeCode,
            Some("claude-haiku-4-5"),
            None,
            Some(true),
        ))
        .await
        .expect_err("explicit fast_mode=true on haiku must be rejected");
    assert!(
        err.to_string().contains("Fast mode is not supported"),
        "unexpected error: {err}"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn model_and_provider_switches_enforce_fast_mode_capability() {
    let (dir, store, orch) = test_orchestrator("capability_switch").await;
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_cap".into(),
            title: "Cap".into(),
            cwd: dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws");

    let ag = AgentSummary {
        agent_id: "ag_cap".into(),
        workspace_id: "ws_cap".into(),
        cwd: dir.to_string_lossy().to_string(),
        title: "Cap Agent".into(),
        provider: ProviderKind::ClaudeCode,
        model: Some("claude-opus-4-6".into()),
        effort: Some(ReasoningEffort::High),
        fast_mode: true,
        mode: SessionMode::AcceptEdits,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: Some("lead".into()),
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    store.upsert_agent(&ag, None).expect("seed agent");

    let (cmd_tx, mut cmd_rx) = mpsc::channel::<DriverCommand>(16);
    let done_notify = Arc::new(tokio::sync::Notify::new());
    done_notify.notify_one();
    let dummy_task = tokio::spawn(std::future::pending::<()>());
    orch.live_agents.write().await.insert(
        "ag_cap".into(),
        LiveAgentEntry {
            generation: 1,
            cmd_tx,
            evt_tx: None,
            done_notify,
            ingest_abort: dummy_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // 1. `update_agent` switching to non-fast model auto-clears fast_mode in DB + live driver
    let updated = orch
        .update_agent(
            "ag_cap",
            None,
            Some("claude-sonnet-4-6".into()),
            None,
            None,
            None,
            None,
            None,
            None,
        )
        .await
        .expect("update_agent to sonnet");
    assert!(!updated.fast_mode);
    let cmd = cmd_rx.try_recv().expect("driver SetConfig on update_agent");
    assert!(matches!(
        cmd,
        DriverCommand::SetConfig {
            model: Some(ref m),
            fast_mode: Some(false),
            ..
        } if m == "claude-sonnet-4-6"
    ));

    // 2. `update_agent` rejects explicit `fast_mode: Some(true)` on non-fast model
    let err = orch
        .update_agent(
            "ag_cap",
            None,
            None,
            None,
            Some(true),
            None,
            None,
            None,
            None,
        )
        .await
        .expect_err("explicit fast_mode=true on sonnet must fail");
    assert!(err.to_string().contains("Fast mode is not supported"));

    // 3. Re-enable fast_mode on opus, then `set_agent_config` to haiku clears DB + sends Some(false)
    let re_enabled = orch
        .update_agent(
            "ag_cap",
            None,
            Some("claude-opus-4-6".into()),
            None,
            Some(true),
            None,
            None,
            None,
            None,
        )
        .await
        .expect("re-enable fast_mode on opus");
    assert!(re_enabled.fast_mode);
    let _ = cmd_rx.try_recv();

    orch.set_agent_config(
        "ag_cap",
        Some("claude-haiku-4-5".into()),
        Some(ReasoningEffort::Low),
    )
    .await
    .expect("set_agent_config");
    assert!(
        !store
            .get_agent("ag_cap")
            .expect("get")
            .expect("some")
            .fast_mode
    );
    let cmd2 = cmd_rx
        .try_recv()
        .expect("driver SetConfig on set_agent_config");
    assert!(matches!(
        cmd2,
        DriverCommand::SetConfig {
            model: Some(ref m),
            fast_mode: Some(false),
            ..
        } if m == "claude-haiku-4-5"
    ));

    // 4. Re-enable fast_mode on opus, then `set_agent_model` to sonnet clears DB + sends Some(false)
    orch.update_agent(
        "ag_cap",
        None,
        Some("claude-opus-4-6".into()),
        None,
        Some(true),
        None,
        None,
        None,
        None,
    )
    .await
    .expect("re-enable on opus");
    let _ = cmd_rx.try_recv();

    orch.set_agent_model("ag_cap", Some("claude-sonnet-4-6".into()))
        .await
        .expect("set_agent_model");
    assert!(
        !store
            .get_agent("ag_cap")
            .expect("get")
            .expect("some")
            .fast_mode
    );
    let cmd3 = cmd_rx
        .try_recv()
        .expect("driver SetConfig on set_agent_model");
    assert!(matches!(
        cmd3,
        DriverCommand::SetConfig {
            model: Some(ref m),
            fast_mode: Some(false),
            ..
        } if m == "claude-sonnet-4-6"
    ));

    // 5. Re-enable fast_mode on opus, then `switch_agent_provider` to Codex `gpt-oss-120b` clears fast_mode
    orch.update_agent(
        "ag_cap",
        None,
        Some("claude-opus-4-6".into()),
        None,
        Some(true),
        None,
        None,
        None,
        None,
    )
    .await
    .expect("re-enable on opus");
    let _ = cmd_rx.try_recv();

    orch.switch_agent_provider(
        "ag_cap",
        ProviderKind::Codex,
        Some("gpt-oss-120b".into()),
        None,
        None,
    )
    .await
    .expect("switch_agent_provider");
    let switched = store.get_agent("ag_cap").expect("get").expect("some");
    assert_eq!(switched.provider, ProviderKind::Codex);
    assert!(!switched.fast_mode);
    let cmd4 = cmd_rx
        .try_recv()
        .expect("driver SetConfig on switch_agent_provider");
    assert!(matches!(
        cmd4,
        DriverCommand::SetConfig {
            fast_mode: Some(false),
            ..
        }
    ));

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn orchestrator_local_to_worktree_handoff_creates_worktree_moves_changes_and_cleans_local() {
    let root = std::env::temp_dir().join(format!("orbit_mgr_handoff_{}", Uuid::new_v4()));
    let repo_dir = root.join("demo-repo");
    std::fs::create_dir_all(&repo_dir).expect("mkdir repo");

    for args in [
        vec!["init", "-q", "-b", "main"],
        vec!["config", "core.autocrlf", "false"],
        vec!["config", "user.email", "test@orbit.local"],
        vec!["config", "user.name", "Orbit Test"],
    ] {
        let st = tokio::process::Command::new("git")
            .args(&args)
            .current_dir(&repo_dir)
            .status()
            .await
            .expect("git init/config");
        assert!(st.success());
    }
    std::fs::write(repo_dir.join("main.rs"), "fn main() {}\n").expect("write main.rs");
    for args in [vec!["add", "-A"], vec!["commit", "-q", "-m", "init"]] {
        let st = tokio::process::Command::new("git")
            .args(&args)
            .current_dir(&repo_dir)
            .status()
            .await
            .expect("git commit");
        assert!(st.success());
    }

    let (home_dir, _store, orch) = test_orchestrator("handoff").await;
    let local_ws = orch
        .ensure_workspace(repo_dir.to_str().expect("utf8"), None, None, None)
        .await
        .expect("ensure local workspace");

    // Create staged + unstaged + untracked edits in local checkout
    std::fs::write(
        repo_dir.join("main.rs"),
        "fn main() { println!(\"moved\"); }\n",
    )
    .expect("edit main");
    let st_add = tokio::process::Command::new("git")
        .args(["add", "main.rs"])
        .current_dir(&repo_dir)
        .status()
        .await
        .expect("git add");
    assert!(st_add.success());
    std::fs::write(repo_dir.join("extra.txt"), "untracked-note\n").expect("write extra");

    // Preview Local -> New worktree
    let preview = orch
        .preview_worktree_handoff(
            &local_ws.workspace_id,
            WorktreeHandoffDirection::LocalToWorktree,
            None,
            false,
        )
        .await
        .expect("preview");
    assert!(preview.can_apply_cleanly);
    assert_eq!(preview.files.len(), 2);

    // Reject flag-injection branch name upfront
    let bad = orch
        .execute_worktree_handoff(ExecuteWorktreeHandoffSpec {
            workspace_id: local_ws.workspace_id.clone(),
            source_agent_id: None,
            direction: WorktreeHandoffDirection::LocalToWorktree,
            mode: WorktreeHandoffMode::Move,
            target_workspace_id: None,
            include_committed: false,
            branch: Some("--bad-branch".into()),
            allow_three_way_conflicts: false,
        })
        .await;
    assert!(bad.is_err());

    // Execute Local -> New worktree Move
    let outcome = orch
        .execute_worktree_handoff(ExecuteWorktreeHandoffSpec {
            workspace_id: local_ws.workspace_id.clone(),
            source_agent_id: None,
            direction: WorktreeHandoffDirection::LocalToWorktree,
            mode: WorktreeHandoffMode::Move,
            target_workspace_id: None,
            include_committed: false,
            branch: Some("feat/from-local".into()),
            allow_three_way_conflicts: false,
        })
        .await
        .expect("execute move to new worktree");

    assert_eq!(outcome.applied_files, 2);
    assert!(outcome.backup_ref.is_some());
    let new_ws = outcome.target_workspace.expect("created target workspace");
    assert!(new_ws.is_worktree);
    assert_eq!(new_ws.git_branch.as_deref(), Some("feat/from-local"));

    // Verify new worktree has both files
    let wt_path = PathBuf::from(&new_ws.cwd);
    assert_eq!(
        std::fs::read_to_string(wt_path.join("main.rs")).expect("wt main"),
        "fn main() { println!(\"moved\"); }\n"
    );
    assert_eq!(
        std::fs::read_to_string(wt_path.join("extra.txt")).expect("wt extra"),
        "untracked-note\n"
    );

    // Verify local checkout is clean
    assert_eq!(
        std::fs::read_to_string(repo_dir.join("main.rs")).expect("local main"),
        "fn main() {}\n"
    );
    assert!(!repo_dir.join("extra.txt").exists());
    let status = inspect_git_status(&repo_dir).await;
    assert!(status.files.is_empty(), "local checkout must be clean");

    orch.shutdown_worktree_pool().await;
    let _ = std::fs::remove_dir_all(&home_dir);
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn orchestrator_local_to_worktree_failure_rolls_back_worktree_and_branch() {
    let root = std::env::temp_dir().join(format!("orbit_mgr_handoff_rb_{}", Uuid::new_v4()));
    let repo_dir = root.join("demo-repo");
    std::fs::create_dir_all(&repo_dir).expect("mkdir repo");

    for args in [
        vec!["init", "-q", "-b", "main"],
        vec!["config", "core.autocrlf", "false"],
        vec!["config", "user.email", "test@orbit.local"],
        vec!["config", "user.name", "Orbit Test"],
    ] {
        let st = tokio::process::Command::new("git")
            .args(&args)
            .current_dir(&repo_dir)
            .status()
            .await
            .expect("git init/config");
        assert!(st.success());
    }
    std::fs::write(repo_dir.join("main.rs"), "fn main() { /* v1 */ }\n").expect("write main.rs");
    for args in [vec!["add", "-A"], vec!["commit", "-q", "-m", "init"]] {
        let st = tokio::process::Command::new("git")
            .args(&args)
            .current_dir(&repo_dir)
            .status()
            .await
            .expect("git commit");
        assert!(st.success());
    }

    // Trigger a genuine post-provision conflict: `.worktreeinclude` copies modified `main.rs`
    // into the freshly created worktree, causing `git apply` of the `HEAD -> modified` diff
    // to fail cleanly inside `execute_worktree_handoff_paths`.
    std::fs::write(repo_dir.join(".worktreeinclude"), "main.rs\n").expect("write .worktreeinclude");
    std::fs::write(
        repo_dir.join("main.rs"),
        "fn main() { println!(\"v2-dirty\"); }\n",
    )
    .expect("modify main.rs");

    let (home_dir, store, orch) = test_orchestrator("handoff_rollback").await;
    let local_ws = orch
        .ensure_workspace(repo_dir.to_str().expect("utf8"), None, None, None)
        .await
        .expect("ensure local workspace");

    let err = orch
        .execute_worktree_handoff(ExecuteWorktreeHandoffSpec {
            workspace_id: local_ws.workspace_id.clone(),
            source_agent_id: None,
            direction: WorktreeHandoffDirection::LocalToWorktree,
            mode: WorktreeHandoffMode::Move,
            target_workspace_id: None,
            include_committed: false,
            branch: Some("feat/rollback-branch".into()),
            allow_three_way_conflicts: false,
        })
        .await
        .expect_err("must fail due to post-provision patch conflict");
    assert!(err.to_string().contains("handoff_conflict"));

    // 1. No active worktree workspace left in store
    let active_ws = store
        .list_workspaces_filtered(false, true)
        .expect("list active ws");
    assert!(
        active_ws.iter().all(|w| !w.is_worktree),
        "orphaned worktree workspace must be archived on rollback"
    );

    // 2. Newly created branch MUST be deleted on rollback
    let branch_check = tokio::process::Command::new("git")
        .args([
            "show-ref",
            "--verify",
            "--quiet",
            "refs/heads/feat/rollback-branch",
        ])
        .current_dir(&repo_dir)
        .status()
        .await
        .expect("show-ref");
    assert!(
        !branch_check.success(),
        "newly created branch `feat/rollback-branch` must be deleted on rollback"
    );

    // 3. No linked worktree directory remains in `git worktree list`
    let wt_list = tokio::process::Command::new("git")
        .args(["worktree", "list", "--porcelain"])
        .current_dir(&repo_dir)
        .output()
        .await
        .expect("worktree list");
    let wt_text = String::from_utf8_lossy(&wt_list.stdout);
    assert!(
        !wt_text.contains("feat/rollback-branch"),
        "orphaned worktree must be removed: {wt_text}"
    );

    // 4. Local dirty changes were NEVER reset
    assert_eq!(
        std::fs::read_to_string(repo_dir.join("main.rs")).expect("local main intact"),
        "fn main() { println!(\"v2-dirty\"); }\n"
    );

    orch.shutdown_worktree_pool().await;
    let _ = std::fs::remove_dir_all(&home_dir);
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn sanitize_timeline_payload_caps_oversized_file_edit_diff() {
    let mut giant = String::from("--- a/huge.rs\n+++ b/huge.rs\n@@ -1,1 +1,1500 @@\n");
    for i in 0..1500 {
        giant.push_str(&format!(
            "+let line_{i} = \"payload_padding_0123456789\";\n"
        ));
    }
    assert!(giant.len() > orbit_providers::MAX_UNIFIED_DIFF_BYTES);
    let mut payload = TimelinePayload::ToolCall {
        call_id: "c_big".into(),
        status: ToolCallStatus::Completed,
        detail: ToolCallDetail::FileEdit {
            path: "huge.rs".into(),
            unified_diff: Some(giant),
        },
        background_task: None,
    };
    sanitize_timeline_payload(&mut payload);
    match payload {
        TimelinePayload::ToolCall {
            detail: ToolCallDetail::FileEdit { unified_diff, .. },
            ..
        } => {
            let d = unified_diff.expect("diff preserved");
            assert!(d.len() <= orbit_providers::MAX_UNIFIED_DIFF_BYTES);
            assert!(d.contains("diff truncated at 24 KB"));
        }
        other => panic!("unexpected payload: {other:?}"),
    }
}

#[tokio::test]
async fn guardian_auto_resolve_suppresses_stale_awaiting_permission_and_mirrors_deny_fallback() {
    let home_dir = std::env::temp_dir().join(format!(
        "orbit-guardian-mgr-test-{}",
        Uuid::new_v4().simple()
    ));
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("create ws");
    let store = Arc::new(OrbitStore::open_in_memory().expect("store"));
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_test".into(),
        "tok".into(),
        Arc::new(RwLock::new(0)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(home_dir.clone()),
    )
    .await;

    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_g1".into(),
            title: "Repo".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_g1".into(),
                workspace_id: "ws_g1".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "Guardian Agent".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Auto,
                status: AgentStatus::Running {
                    turn_id: "t1".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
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
            },
            None,
        )
        .expect("upsert agent");

    // 1. Live driver receives AutoAllow resolve, and trailing AwaitingPermission does NOT set Permission attention
    let (cmd_tx, mut cmd_rx) = mpsc::channel(8);
    let agent_gen = orch.bump_generation("ag_g1").await;
    let dummy_task = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_g1".into(),
        LiveAgentEntry {
            generation: agent_gen,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch.ingest_driver_event(
        "ag_g1",
        agent_gen,
        DriverEvent::PermissionRequest {
            request_id: "perm_low_1".into(),
            title: "Run tests".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    match cmd_rx.try_recv().expect("auto allow dispatched") {
        DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        } => {
            assert_eq!(request_id, "perm_low_1");
            assert_eq!(decision, "allow");
        }
        other => panic!("unexpected driver command: {other:?}"),
    }
    // Trailing StatusChanged(AwaitingPermission) for the auto-resolved request must be suppressed
    orch.ingest_driver_event(
        "ag_g1",
        agent_gen,
        DriverEvent::StatusChanged(AgentStatus::AwaitingPermission {
            turn_id: "t1".into(),
            request_id: "perm_low_1".into(),
        }),
    )
    .await;
    let ag_after = store.get_agent("ag_g1").expect("get").expect("exists");
    assert_eq!(ag_after.attention, AttentionState::None);

    // 2. AutoDeny dispatch failure (no live driver) falls back to fail_closed RequireHuman
    let _ = orch
        .guardian
        .update_config(orbit_protocol::GuardianPolicyConfig {
            blocked_command_patterns: vec!["deny:cargo test".into()],
            ..orbit_protocol::GuardianPolicyConfig::default()
        })
        .await
        .expect("update cfg");
    orch.live_agents.write().await.remove("ag_g1");
    orch.ingest_driver_event(
        "ag_g1",
        agent_gen,
        DriverEvent::PermissionRequest {
            request_id: "perm_deny_fail".into(),
            title: "Run tests".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    let pending = orch.list_pending_permissions(Some("ag_g1")).await;
    assert_eq!(pending.len(), 1);
    let assess = pending[0]
        .guardian_assessment
        .as_ref()
        .expect("guardian assessment attached");
    assert_eq!(
        assess.decision,
        orbit_protocol::GuardianDecision::RequireHuman
    );
    assert_eq!(assess.classifier_tier, "fail_closed");

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[cfg(unix)]
#[tokio::test]
async fn startup_mcp_reaper_protects_live_transient_and_archived_uncertain_agents() {
    let short_id: String = Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let home_dir = std::env::temp_dir().join(format!("od_mr_{short_id}"));
    let _ = std::fs::remove_dir_all(&home_dir);
    let ws_dir = home_dir.join("repo");
    let runtime_dir = home_dir.join("runtime");
    std::fs::create_dir_all(&ws_dir).expect("create ws");
    std::fs::create_dir_all(&runtime_dir).expect("create runtime");

    let store = Arc::new(OrbitStore::open_in_memory().expect("store"));
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_test".into(),
        "tok".into(),
        Arc::new(RwLock::new(0)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(home_dir.clone()),
    )
    .await;

    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_mr1".into(),
            title: "Repo".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");

    let mk_agent =
        |id: &str, provider: ProviderKind, archived: bool, acp_id: Option<&str>| AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_mr1".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            title: id.into(),
            provider,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Auto,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: archived.then_some(now),
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: acp_id.map(ToOwned::to_owned),
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        };

    // 1. Live shim whose reattach fails transiently (nonexistent ACP agent executable).
    store
        .upsert_agent(
            &mk_agent(
                "ag_live_fail",
                ProviderKind::Acp,
                false,
                Some("nonexistent-acp-xyz"),
            ),
            None,
        )
        .expect("upsert live_fail");
    let live_sock = orch
        .shim_socket_path("a", "ag_live_fail")
        .expect("live sock path");
    let _live_listener = orbit_shim::ShimListener::bind(&live_sock)
        .await
        .expect("bind live mock shim");

    // 2. Archived agent whose `.pid` sidecar is still present (uncertain liveness).
    store
        .upsert_agent(
            &mk_agent("ag_arch_pid", ProviderKind::ClaudeCode, true, None),
            None,
        )
        .expect("upsert arch_pid");
    let arch_sock = orch
        .shim_socket_path("a", "ag_arch_pid")
        .expect("arch sock path");
    std::fs::write(
        orbit_shim::pid_file_path(&arch_sock),
        "{\"shim_pid\":999999}",
    )
    .expect("write arch pid sidecar");

    // 3. Dead agent with neither socket nor pid sidecar.
    store
        .upsert_agent(
            &mk_agent("ag_dead", ProviderKind::ClaudeCode, false, None),
            None,
        )
        .expect("upsert dead");

    // Create pre-snapshotted Claude MCP config files for all three.
    let mk_mcp = |aid: &str| {
        let p = runtime_dir.join(format!("claude-mcp-{aid}-{}.json", Uuid::new_v4()));
        std::fs::write(&p, "{\"mcpServers\":{}}").expect("write mcp");
        p
    };
    let live_fail_cfg = mk_mcp("ag_live_fail");
    let arch_pid_cfg = mk_mcp("ag_arch_pid");
    let dead_cfg = mk_mcp("ag_dead");

    let candidates = orbit_providers::snapshot_claude_mcp_config_files(&runtime_dir);
    let protected = orch
        .reattach_or_recover_agents()
        .await
        .expect("store query succeeded");
    assert!(
        protected.contains("ag_live_fail"),
        "agent with live shim must stay protected even when reattach fails transiently"
    );
    assert!(
        protected.contains("ag_arch_pid"),
        "archived agent with remaining pid sidecar must stay protected"
    );
    assert!(
        !protected.contains("ag_dead"),
        "dead agent with no socket/pid must be eligible for stale MCP reaping"
    );

    let reaped = orbit_providers::reap_snapshotted_claude_mcp_configs(&candidates, &protected);
    assert_eq!(reaped, 1);
    assert!(live_fail_cfg.exists());
    assert!(arch_pid_cfg.exists());
    assert!(!dead_cfg.exists());

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn peer_worktree_handoff_resolves_agent_worktree_and_serializes_concurrent_merges() {
    let root = std::env::temp_dir().join(format!("orbit_peer_wt_merge_{}", Uuid::new_v4()));
    let repo_dir = root.join("repo");
    let wt_a = root.join("wt-a");
    let wt_b = root.join("wt-b");
    std::fs::create_dir_all(&repo_dir).expect("mkdir repo");

    for args in [
        vec!["init", "-q", "-b", "main"],
        vec!["config", "core.autocrlf", "false"],
        vec!["config", "user.email", "test@orbit.local"],
        vec!["config", "user.name", "Orbit Test"],
    ] {
        let st = tokio::process::Command::new("git")
            .args(&args)
            .current_dir(&repo_dir)
            .status()
            .await
            .expect("git init/config");
        assert!(st.success());
    }
    std::fs::write(repo_dir.join("shared.txt"), "line1\nline2\nline3\n").expect("write shared.txt");
    for args in [vec!["add", "-A"], vec!["commit", "-q", "-m", "init"]] {
        let st = tokio::process::Command::new("git")
            .args(&args)
            .current_dir(&repo_dir)
            .status()
            .await
            .expect("git commit");
        assert!(st.success());
    }
    for (wt, br) in [(&wt_a, "feat/a"), (&wt_b, "feat/b")] {
        let st = tokio::process::Command::new("git")
            .args(["worktree", "add", "-q", "-b", br])
            .arg(wt)
            .arg("main")
            .current_dir(&repo_dir)
            .status()
            .await
            .expect("git worktree add");
        assert!(st.success());
    }

    let (home_dir, store, orch) = test_orchestrator("peer_wt_handoff").await;
    let ws = orch
        .ensure_workspace(repo_dir.to_str().expect("utf8"), None, None, None)
        .await
        .expect("ensure workspace");
    let _ = store.set_workspace_curated(&ws.workspace_id, true);

    let now = Utc::now();
    for (aid, handle, wt) in [("ag_wt_a", "feat_a", &wt_a), ("ag_wt_b", "feat_b", &wt_b)] {
        let mut labels = HashMap::new();
        labels.insert(
            "orbit.worktree_source_cwd".to_string(),
            repo_dir.to_string_lossy().to_string(),
        );
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: aid.into(),
                    workspace_id: ws.workspace_id.clone(),
                    cwd: wt.to_string_lossy().to_string(),
                    title: handle.into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::FullAccess,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels,
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: Some(handle.into()),
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                    foreground_phase: None,
                },
                None,
            )
            .expect("upsert peer");
    }

    std::fs::write(wt_a.join("shared.txt"), "line1\nfrom-peer-a\nline3\n").expect("wt_a edit");
    std::fs::write(wt_a.join("a.txt"), "from-a\n").expect("wt_a a.txt");
    std::fs::write(wt_b.join("shared.txt"), "line1\nfrom-peer-b\nline3\n").expect("wt_b edit");
    std::fs::write(wt_b.join("b.txt"), "from-b\n").expect("wt_b b.txt");

    let preview_a = orch
        .preview_worktree_handoff_with_agent(
            &ws.workspace_id,
            Some("ag_wt_a"),
            WorktreeHandoffDirection::WorktreeToLocal,
            None,
            true,
        )
        .await
        .expect("preview peer a");
    assert!(preview_a.can_apply_cleanly);
    assert_eq!(preview_a.files.len(), 2);

    let (res_a, res_b) = tokio::join!(
        orch.execute_worktree_handoff(ExecuteWorktreeHandoffSpec {
            workspace_id: ws.workspace_id.clone(),
            source_agent_id: Some("ag_wt_a".into()),
            direction: WorktreeHandoffDirection::WorktreeToLocal,
            mode: WorktreeHandoffMode::Apply,
            target_workspace_id: None,
            include_committed: true,
            branch: None,
            allow_three_way_conflicts: true,
        }),
        orch.execute_worktree_handoff(ExecuteWorktreeHandoffSpec {
            workspace_id: ws.workspace_id.clone(),
            source_agent_id: Some("ag_wt_b".into()),
            direction: WorktreeHandoffDirection::WorktreeToLocal,
            mode: WorktreeHandoffMode::Apply,
            target_workspace_id: None,
            include_committed: true,
            branch: None,
            allow_three_way_conflicts: true,
        }),
    );
    let out_a = res_a.expect("peer a handoff succeeds");
    let out_b = res_b.expect("peer b handoff succeeds");

    assert!(repo_dir.join("a.txt").exists(), "a.txt must land in local");
    assert!(repo_dir.join("b.txt").exists(), "b.txt must land in local");
    assert!(
        out_a.had_conflicts || out_b.had_conflicts,
        "second overlapping handoff must report had_conflicts=true"
    );
    let shared = std::fs::read_to_string(repo_dir.join("shared.txt")).expect("read shared");
    assert!(
        shared.contains("<<<<<<<") && shared.contains(">>>>>>>"),
        "overlapping concurrent handoff must leave 3-way conflict markers: {shared}"
    );

    orch.shutdown_worktree_pool().await;
    let _ = std::fs::remove_dir_all(&home_dir);
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn conflict_radar_warns_cross_worktree_and_never_wakes_idle_peers() {
    let (home_dir, store, orch) = test_orchestrator("cr_xwt").await;
    let sent: Arc<tokio::sync::Mutex<Vec<(String, String)>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let sent_cb = Arc::clone(&sent);
    let dispatcher: crate::messaging::DispatchCallback = Arc::new(move |batch| {
        let sent_cb = Arc::clone(&sent_cb);
        Box::pin(async move {
            sent_cb
                .lock()
                .await
                .push((batch.recipient_id, batch.wire_prompt));
            Ok(())
        })
    });
    let delivery = crate::messaging::AgentMessageDelivery::new(Duration::ZERO, dispatcher);
    orch.set_message_delivery(delivery).await;

    let dir_a = home_dir.join("wt_a");
    let dir_b = home_dir.join("wt_b");
    std::fs::create_dir_all(&dir_a).expect("mkdir a");
    std::fs::create_dir_all(&dir_b).expect("mkdir b");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_cr".into(),
            title: "Radar Test".into(),
            cwd: dir_a.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: true,
        })
        .expect("upsert ws");

    for (aid, handle, cwd, status) in [
        ("ag_cr_idle", "idle-dev", &dir_a, AgentStatus::Idle),
        (
            "ag_cr_run",
            "run_dev",
            &dir_b,
            AgentStatus::Running {
                turn_id: "t1".into(),
            },
        ),
    ] {
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: aid.into(),
                    workspace_id: "ws_cr".into(),
                    cwd: cwd.to_string_lossy().to_string(),
                    title: handle.into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::FullAccess,
                    status,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: Some(handle.into()),
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                    foreground_phase: None,
                },
                None,
            )
            .expect("upsert agent");
    }

    let resolved_underscore = orch
        .resolve_peer_in_workspace("ws_cr", "idle_dev")
        .expect("resolve underscore alias")
        .expect("peer exists");
    assert_eq!(resolved_underscore.agent_id, "ag_cr_idle");

    orch.record_file_edit_and_check_conflict("ag_cr_idle", "src/api.rs")
        .await;
    orch.record_file_edit_and_check_conflict("ag_cr_run", "src/api.rs")
        .await;
    tokio::time::sleep(Duration::from_millis(80)).await;

    let events = store
        .list_workspace_events("ws_cr", 20)
        .expect("list events");
    assert!(
        events.iter().any(|ev| {
            ev.kind == orbit_protocol::WorkspaceEventKind::ConflictWarning
                && ev.summary.contains("Cross-worktree conflict heads-up")
                && ev.summary.contains("src/api.rs")
        }),
        "Cross-worktree conflict warning must be logged: {events:?}"
    );

    let delivered = sent.lock().await;
    assert!(
        !delivered.iter().any(|(id, _)| id == "ag_cr_idle"),
        "Idle peer must NEVER be woken by Conflict Radar"
    );
    assert!(
        delivered.iter().any(|(id, body)| {
            id == "ag_cr_run" && body.contains("Cross-worktree conflict heads-up")
        }),
        "Running peer should receive active Conflict Radar steer: {delivered:?}"
    );

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn flush_queued_user_prompt_now_dispatches_single_interrupt_send_prompt_without_race() {
    let (home_dir, store, orch) = test_orchestrator("flush_q_now").await;
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let now = Utc::now();

    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_fq".into(),
            title: "Repo".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_fq".into(),
                workspace_id: "ws_fq".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "Flush Queue Agent".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                status: AgentStatus::Running {
                    turn_id: "t_running".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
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
            },
            None,
        )
        .expect("upsert agent");

    let (cmd_tx, mut cmd_rx, _mock_fq) = spawn_acking_mock_driver(8);
    let agent_gen = orch.bump_generation("ag_fq").await;
    let dummy_task = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_fq".into(),
        LiveAgentEntry {
            generation: agent_gen,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    let saved = store
        .enqueue_agent_prompt("ag_fq", "q_now_1", "Run this now", "Run this now", &[])
        .expect("enqueue");
    orch.flush_queued_user_prompt_now("ag_fq", &saved.queue_id)
        .await
        .expect("flush queued prompt");

    // Running turn WITHOUT pending permissions must dispatch a single non-destructive
    // `SendPrompt { behavior: ActiveTurnBehavior::Steer }` (never `Interrupt` or extra
    // `DriverCommand::Interrupt`, so running subagents and background daemons survive).
    let first_cmd = cmd_rx.try_recv().expect("driver command sent");
    match first_cmd {
        DriverCommand::SendPrompt {
            prompt, behavior, ..
        } => {
            assert_eq!(behavior, ActiveTurnBehavior::Steer);
            assert!(prompt.contains("Run this now"));
        }
        other => panic!("expected direct SendPrompt(Steer), got {other:?}"),
    }
    assert!(
        cmd_rx.try_recv().is_err(),
        "must not emit extra DriverCommand::Interrupt before SendPrompt"
    );

    // When blocked on a pending permission gate, `steer_only_if_no_pending_gates = true`
    // MUST reject without cancelling the pending permission gate or consuming the queued item.
    let preserve_key = ("ag_fq".to_string(), "perm_preserve_gate".to_string());
    orch.pending_permissions.write().await.insert(
        preserve_key.clone(),
        PendingPermissionSummary {
            agent_id: "ag_fq".into(),
            agent_title: "Flush Queue Agent".into(),
            workspace_id: "ws_fq".into(),
            request_id: "perm_preserve_gate".into(),
            title: "Approve write".into(),
            detail: orbit_protocol::ToolCallDetail::Shell {
                command: "echo hi".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow_once".into(), "deny".into()],
            guardian_assessment: None,
            plan_approval: None,
            human_only: false,
            router_recommendation: None,
            created_at: Utc::now(),
        },
    );
    let preserved_q = store
        .enqueue_agent_prompt(
            "ag_fq",
            "q_preserved_by_gate",
            "Wait behind permission",
            "Wait behind permission",
            &[],
        )
        .expect("enqueue behind gate");
    let gate_err = orch
        .flush_queued_user_prompt_now_with_policy("ag_fq", &preserved_q.queue_id, true)
        .await
        .expect_err("steer-only flush must refuse while human gate is pending");
    assert!(
        gate_err.to_string().contains("awaiting human permission"),
        "unexpected error: {gate_err}"
    );
    assert!(
        orch.pending_permissions
            .read()
            .await
            .contains_key(&preserve_key),
        "pending permission gate must remain active"
    );
    assert!(
        store
            .peek_queued_prompt("ag_fq", &preserved_q.queue_id)
            .expect("peek")
            .is_some(),
        "queued prompt must remain intact when rejected behind a gate"
    );
    assert!(
        cmd_rx.try_recv().is_err(),
        "no driver command may be dispatched when steer-only flush is rejected"
    );
    orch.pending_permissions.write().await.remove(&preserve_key);
    let _ = store.remove_queued_prompt("ag_fq", &preserved_q.queue_id);

    // When blocked on a pending permission gate, `flush_queued_user_prompt_now` MUST cancel
    // the permission gate and dispatch a single `SendPrompt { behavior: Interrupt }`.
    orch.pending_permissions.write().await.insert(
        ("ag_fq".to_string(), "perm_block_1".to_string()),
        PendingPermissionSummary {
            agent_id: "ag_fq".into(),
            agent_title: "Flush Queue Agent".into(),
            workspace_id: "ws_fq".into(),
            request_id: "perm_block_1".into(),
            title: "Approve".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "shell".into(),
                arguments_json: "{}".into(),
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            guardian_assessment: None,
            plan_approval: None,
            human_only: false,
            router_recommendation: None,
            created_at: now,
        },
    );
    let saved_perm = store
        .enqueue_agent_prompt(
            "ag_fq",
            "q_now_perm",
            "Unblock perm now",
            "Unblock perm now",
            &[],
        )
        .expect("enqueue perm");
    orch.flush_queued_user_prompt_now("ag_fq", &saved_perm.queue_id)
        .await
        .expect("flush queued prompt with pending perm");
    assert!(
        !orch.has_pending_permissions("ag_fq").await,
        "flush with pending permission must cancel blocking permission gate"
    );
    let perm_cmds: Vec<DriverCommand> = std::iter::from_fn(|| cmd_rx.try_recv().ok()).collect();
    let send_cmd = perm_cmds
        .iter()
        .find(|c| matches!(c, DriverCommand::SendPrompt { .. }))
        .expect("SendPrompt dispatched");
    match send_cmd {
        DriverCommand::SendPrompt {
            prompt, behavior, ..
        } => {
            assert_eq!(*behavior, ActiveTurnBehavior::Interrupt);
            assert!(prompt.contains("Unblock perm now"));
        }
        other => panic!("expected SendPrompt(Interrupt), got {other:?}"),
    }
    assert!(
        !perm_cmds
            .iter()
            .any(|c| matches!(c, DriverCommand::Interrupt)),
        "must not emit separate DriverCommand::Interrupt before SendPrompt"
    );

    // Preflight guard: if a `PrePromptSubmit` hook blocks `flush_queued_user_prompt_now`,
    // the queued prompt AND pending permissions MUST remain intact!
    #[cfg(unix)]
    {
        orch.hooks
            .upsert_hook(
                None,
                orbit_protocol::LifecycleHookRule {
                    id: "hk_block_flush".into(),
                    name: "Block flush".into(),
                    scope: orbit_protocol::HookScope::UserGlobal,
                    event: orbit_protocol::HookEventKind::PrePromptSubmit,
                    matcher: None,
                    action: orbit_protocol::HookAction::Command {
                        command: "/bin/sh".into(),
                        args: vec!["-c".into(), "echo policy-denied >&2; exit 2".into()],
                        env: std::collections::BTreeMap::new(),
                    },
                    timeout_ms: 5_000,
                    enabled: true,
                    trusted: true,
                    description: None,
                },
            )
            .await
            .expect("upsert blocking hook");

        orch.pending_permissions.write().await.insert(
            ("ag_fq".to_string(), "perm_keep_1".to_string()),
            PendingPermissionSummary {
                agent_id: "ag_fq".into(),
                agent_title: "Flush Queue Agent".into(),
                workspace_id: "ws_fq".into(),
                request_id: "perm_keep_1".into(),
                title: "Approve".into(),
                detail: ToolCallDetail::Generic {
                    tool_name: "shell".into(),
                    arguments_json: "{}".into(),
                },
                allowed_decisions: vec!["allow".into(), "deny".into()],
                guardian_assessment: None,
                plan_approval: None,
                human_only: false,
                router_recommendation: None,
                created_at: now,
            },
        );
        let blocked_item = store
            .enqueue_agent_prompt("ag_fq", "q_blocked_1", "Blocked text", "Blocked text", &[])
            .expect("enqueue blocked");
        let err = orch
            .flush_queued_user_prompt_now("ag_fq", &blocked_item.queue_id)
            .await
            .expect_err("blocking hook must reject flush");
        assert!(err.to_string().contains("blocked by hook"));
        assert!(
            store
                .peek_queued_prompt("ag_fq", &blocked_item.queue_id)
                .expect("peek")
                .is_some(),
            "blocked hook must NOT consume the queued prompt"
        );
        assert!(
            orch.has_pending_permissions("ag_fq").await,
            "blocked hook must NOT cancel pending permissions"
        );
        assert!(
            cmd_rx.try_recv().is_err(),
            "blocked hook must NOT dispatch any driver command"
        );
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn protective_flush_serializes_with_concurrent_gate_and_preserves_order_on_failure() {
    let (home_dir, store, orch) = test_orchestrator("pf_race").await;
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_pf".into(),
            title: "PF WS".into(),
            cwd: home_dir.to_string_lossy().into_owned(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_pf".into(),
                workspace_id: "ws_pf".into(),
                cwd: home_dir.to_string_lossy().into_owned(),
                title: "PF Agent".into(),
                provider: ProviderKind::Codex,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Auto,
                status: AgentStatus::Running {
                    turn_id: "t1".into(),
                },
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
            },
            None,
        )
        .expect("upsert agent");

    let (cmd_tx, mut cmd_rx) = mpsc::channel(16);
    let dummy_task = tokio::spawn(async { std::future::pending::<()>().await });
    orch.live_agents.write().await.insert(
        "ag_pf".into(),
        LiveAgentEntry {
            generation: 1,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    let q1 = store
        .enqueue_agent_prompt("ag_pf", "q_one", "first prompt", "first", &[])
        .expect("enqueue one");
    let q2 = store
        .enqueue_agent_prompt("ag_pf", "q_two", "second prompt", "second", &[])
        .expect("enqueue two");
    let q3 = store
        .enqueue_agent_prompt("ag_pf", "q_three", "third prompt", "third", &[])
        .expect("enqueue three");

    // 1. Barrier concurrency test: gate arrives AFTER initial preflight checks and prompt
    //    preparation, right before protective commit acquires `agent_gate_lock`.
    let barrier = Arc::new(tokio::sync::Barrier::new(2));
    *orch.protective_flush_pre_commit_barrier.write().await = Some(Arc::clone(&barrier));
    let orch_clone = Arc::clone(&orch);
    let q1_id = q1.queue_id.clone();
    let flush_handle = tokio::spawn(async move {
        orch_clone
            .flush_queued_user_prompt_now_with_policy("ag_pf", &q1_id, true)
            .await
    });

    // Wait until protective flush has passed all pre-lock checks and reached the barrier.
    barrier.wait().await;
    // Now insert a pending permission gate via the serialized gate helper.
    orch.insert_pending_permission_for_test(PendingPermissionSummary {
        agent_id: "ag_pf".into(),
        agent_title: "PF Agent".into(),
        workspace_id: "ws_pf".into(),
        request_id: "perm_late_race".into(),
        title: "Late gate".into(),
        detail: ToolCallDetail::Generic {
            tool_name: "shell".into(),
            arguments_json: "{}".into(),
        },
        allowed_decisions: vec!["allow_once".into(), "deny".into()],
        guardian_assessment: None,
        plan_approval: None,
        human_only: true,
        router_recommendation: None,
        created_at: Utc::now(),
    })
    .await;
    // Release protective flush to enter the serialized commit section.
    barrier.wait().await;

    let race_err = flush_handle
        .await
        .expect("join flush")
        .expect_err("protective flush must abort when late gate arrives before commit");
    assert!(
        race_err
            .to_string()
            .contains("pending permission or question gate"),
        "unexpected error: {race_err}"
    );
    assert!(
        orch.has_pending_permissions("ag_pf").await,
        "late pending permission gate must remain untouched"
    );
    assert!(
        cmd_rx.try_recv().is_err(),
        "zero driver commands may be dispatched when late gate wins arbitration"
    );
    let order_after_race: Vec<String> = store
        .get_agent("ag_pf")
        .expect("get")
        .expect("ag")
        .queued_prompts
        .into_iter()
        .map(|q| q.queue_id)
        .collect();
    assert_eq!(order_after_race, vec!["q_one", "q_two", "q_three"]);

    // Clean up gate, then close the live receiver MID-DISPATCH (after `get_or_resume_driver`
    // returns the live handle) so dispatch fails with `channel closed` without triggering
    // `R12-02` closed-handle respawn!
    orch.pending_permissions
        .write()
        .await
        .remove(&("ag_pf".to_string(), "perm_late_race".to_string()));
    let barrier_close = Arc::new(tokio::sync::Barrier::new(2));
    *orch.protective_flush_pre_commit_barrier.write().await = Some(Arc::clone(&barrier_close));

    // 2. Protective mode (`steer_only_if_no_pending_gates = true`) dispatch failure MUST
    //    restore `q_one` at its ORIGINAL sort_order (head) and original `created_at`!
    let orch_prot = Arc::clone(&orch);
    let q1_id_prot = q1.queue_id.clone();
    let prot_handle = tokio::spawn(async move {
        orch_prot
            .flush_queued_user_prompt_now_with_policy("ag_pf", &q1_id_prot, true)
            .await
    });
    barrier_close.wait().await;
    drop(cmd_rx);
    barrier_close.wait().await;
    let err_prot = prot_handle
        .await
        .expect("join prot")
        .expect_err("closed driver channel must fail protective flush");
    *orch.protective_flush_pre_commit_barrier.write().await = None;
    assert!(err_prot.to_string().contains("channel closed"));
    let ag_after_prot = store.get_agent("ag_pf").expect("get").expect("ag");
    let prot_ids: Vec<String> = ag_after_prot
        .queued_prompts
        .iter()
        .map(|q| q.queue_id.clone())
        .collect();
    assert_eq!(
        prot_ids,
        vec!["q_one", "q_two", "q_three"],
        "protective rollback must keep original FIFO position, never move head to tail"
    );
    assert_eq!(
        ag_after_prot.queued_prompts[0].created_at, q1.created_at,
        "protective rollback must preserve original created_at"
    );

    // 3. Legacy explicit desktop mode (`steer_only_if_no_pending_gates = false`) dispatch
    //    failure MUST preserve baseline desktop semantics (does NOT re-enqueue on failure).
    let (leg_tx, mut leg_rx) = mpsc::channel(16);
    let leg_dropper = tokio::spawn(async move {
        let _ = leg_rx.recv().await;
        // Drop command without acknowledging receipt -> channel closes mid-dispatch.
    });
    let leg_gen = orch.bump_generation("ag_pf").await;
    orch.live_agents.write().await.insert(
        "ag_pf".into(),
        LiveAgentEntry {
            generation: leg_gen,
            cmd_tx: leg_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    let err_legacy = orch
        .flush_queued_user_prompt_now("ag_pf", &q1.queue_id)
        .await
        .expect_err("closed driver channel must fail legacy flush");
    let _ = leg_dropper.await;
    assert!(err_legacy.to_string().contains("channel closed"));
    let legacy_ids: Vec<String> = store
        .get_agent("ag_pf")
        .expect("get")
        .expect("ag")
        .queued_prompts
        .into_iter()
        .map(|q| q.queue_id)
        .collect();
    assert_eq!(
        legacy_ids,
        vec![q1.queue_id, q2.queue_id, q3.queue_id],
        "legacy flush failure must re-queue prompt at front matching #106/#118 desktop semantics"
    );

    dummy_task.abort();
    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn r3_03_r3_04_bounded_channel_real_permission_and_post_persist_close_no_duplicate_prompt() {
    let (home_dir, store, orch) = test_orchestrator("r3_03_04").await;
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r3".into(),
            title: "R3 WS".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_r3".into(),
                workspace_id: "ws_r3".into(),
                cwd: home_dir.to_string_lossy().to_string(),
                title: "R3 Agent".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Running {
                    turn_id: "t_r3".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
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
            },
            None,
        )
        .expect("upsert agent");

    let q1 = store
        .enqueue_agent_prompt("ag_r3", "q_r3_1", "first prompt", "first", &[])
        .expect("enq q1");
    let _q2 = store
        .enqueue_agent_prompt("ag_r3", "q_r3_2", "second prompt", "second", &[])
        .expect("enq q2");

    // Part A (R3-03): Bounded capacity-1 channel is temporarily full when protective flush
    // runs; a real `DriverEvent::PermissionRequest` arrives before a slot opens. Protective
    // flush MUST abort with 0 Steers, 0 timeline UserPrompts, and preserved queue order.
    let (cmd_tx1, mut cmd_rx1) = mpsc::channel(1);
    cmd_tx1
        .try_send(DriverCommand::Interrupt)
        .expect("fill capacity-1 driver channel");
    let agent_gen1 = orch.bump_generation("ag_r3").await;
    let dummy1 = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r3".into(),
        LiveAgentEntry {
            generation: agent_gen1,
            cmd_tx: cmd_tx1,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy1.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    let orch_flush = Arc::clone(&orch);
    let q1_id = q1.queue_id.clone();
    let flush_handle = tokio::spawn(async move {
        orch_flush
            .flush_queued_user_prompt_now_with_policy("ag_r3", &q1_id, true)
            .await
    });

    // Give protective flush a tick to reach `reserve_owned().await` on the full channel.
    tokio::time::sleep(Duration::from_millis(40)).await;

    // Deliver a REAL `DriverEvent::PermissionRequest` while flush is awaiting channel capacity.
    orch.ingest_driver_event(
        "ag_r3",
        agent_gen1,
        DriverEvent::PermissionRequest {
            request_id: "perm_real_r3".into(),
            title: "Run bash".into(),
            detail: ToolCallDetail::Shell {
                command: "echo hi".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    assert!(
        orch.has_pending_human_gates("ag_r3").await,
        "real PermissionRequest must register human gate without deadlocking"
    );

    // Now free the 1 slot in the bounded driver channel.
    let _filler = cmd_rx1.recv().await.expect("drain filler");
    let flush_res = flush_handle.await.expect("join flush");
    assert!(
        flush_res.is_err(),
        "protective flush must abort once real PermissionRequest arrives: {flush_res:?}"
    );
    assert!(
        cmd_rx1.try_recv().is_err(),
        "driver must receive 0 Steer commands after PermissionRequest arrived"
    );
    let (evs_after_a, _) = store
        .fetch_timeline_since("ag_r3", 0, 50)
        .expect("fetch timeline A");
    let user_prompt_count_a = evs_after_a
        .iter()
        .filter(|e| matches!(e.payload, TimelinePayload::UserPrompt { .. }))
        .count();
    assert_eq!(
        user_prompt_count_a, 0,
        "aborted protective flush must persist 0 UserPrompt events"
    );
    let ids_after_a: Vec<String> = store
        .get_agent("ag_r3")
        .expect("get")
        .expect("ag")
        .queued_prompts
        .into_iter()
        .map(|q| q.queue_id)
        .collect();
    assert_eq!(ids_after_a, vec!["q_r3_1", "q_r3_2"]);
    dummy1.abort();

    // Part B (R3-04): Driver channel closes AFTER SQLite append right before `permit.send`.
    // Protective rollback MUST revert the unbroadcast `UserPrompt` + restore `q_r3_1` at head,
    // and retrying on a live driver MUST leave EXACTLY 1 `UserPrompt` in the real timeline!
    orch.pending_permissions
        .write()
        .await
        .remove(&("ag_r3".to_string(), "perm_real_r3".to_string()));
    let (cmd_tx2, cmd_rx2) = mpsc::channel(4);
    let agent_gen2 = orch.bump_generation("ag_r3").await;
    let dummy2 = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r3".into(),
        LiveAgentEntry {
            generation: agent_gen2,
            cmd_tx: cmd_tx2,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy2.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    let post_barrier = Arc::new(tokio::sync::Barrier::new(2));
    *orch.protective_flush_post_persist_barrier.write().await = Some(Arc::clone(&post_barrier));

    let orch_fail = Arc::clone(&orch);
    let q1_fail = q1.queue_id.clone();
    let fail_handle = tokio::spawn(async move {
        orch_fail
            .flush_queued_user_prompt_now_with_policy("ag_r3", &q1_fail, true)
            .await
    });
    post_barrier.wait().await;
    drop(cmd_rx2);
    post_barrier.wait().await;
    let fail_res = fail_handle.await.expect("join fail flush");
    assert!(
        fail_res.is_err(),
        "closing channel after persist must fail protective flush"
    );
    *orch.protective_flush_post_persist_barrier.write().await = None;
    dummy2.abort();

    let (evs_after_rollback, _) = store
        .fetch_timeline_since("ag_r3", 0, 50)
        .expect("fetch timeline rollback");
    let user_prompt_count_rollback = evs_after_rollback
        .iter()
        .filter(|e| matches!(e.payload, TimelinePayload::UserPrompt { .. }))
        .count();
    assert_eq!(
        user_prompt_count_rollback, 0,
        "failed protective flush must roll back unbroadcast UserPrompt"
    );
    let ag_restored = store.get_agent("ag_r3").expect("get").expect("ag");
    assert_eq!(ag_restored.queued_prompts[0].queue_id, "q_r3_1");
    assert_eq!(ag_restored.queued_prompts[0].created_at, q1.created_at);

    // Retry on fresh live driver -> succeeds once, persists EXACTLY 1 UserPrompt!
    let (cmd_tx3, mut cmd_rx3, _mock_r3) = spawn_acking_mock_driver(4);
    let agent_gen3 = orch.bump_generation("ag_r3").await;
    let dummy3 = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r3".into(),
        LiveAgentEntry {
            generation: agent_gen3,
            cmd_tx: cmd_tx3,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy3.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch.flush_queued_user_prompt_now_with_policy("ag_r3", &q1.queue_id, true)
        .await
        .expect("retry protective flush must succeed");
    assert!(matches!(
        cmd_rx3.try_recv(),
        Ok(DriverCommand::SendPrompt {
            behavior: ActiveTurnBehavior::Steer,
            ..
        })
    ));
    let (evs_final, _) = store
        .fetch_timeline_since("ag_r3", 0, 50)
        .expect("fetch final timeline");
    let final_user_prompts: Vec<&TimelineEvent> = evs_final
        .iter()
        .filter(|e| matches!(e.payload, TimelinePayload::UserPrompt { .. }))
        .collect();
    assert_eq!(
        final_user_prompts.len(),
        1,
        "retry after failed protective flush must leave exactly 1 UserPrompt in timeline"
    );

    dummy3.abort();
    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn r4_03_r4_04_retired_driver_never_receives_post_shutdown_steer_or_exposes_ghost_timeline() {
    let (home_dir, store, orch) = test_orchestrator("r4_03_04").await;
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r4".into(),
            title: "R4 WS".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_r4".into(),
                workspace_id: "ws_r4".into(),
                cwd: home_dir.to_string_lossy().to_string(),
                title: "R4 Agent".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Running {
                    turn_id: "t_r4".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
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
            },
            None,
        )
        .expect("upsert agent");

    let q1 = store
        .enqueue_agent_prompt(
            "ag_r4",
            "q_r4_1",
            "unique_r4_protective_token",
            "unique_r4_protective_token",
            &[],
        )
        .expect("enq q1");

    // Case 1 (R4-03 + R4-04): Driver swaps to a newer generation while protective flush is
    // paused at `protective_flush_post_persist_barrier`. Catch-up timeline reader MUST see 0
    // ghost `UserPrompt`s, FTS5 search MUST return 0 hits, old & new channels MUST receive 0
    // `SendPrompt`s, and the queue item MUST remain intact!
    let (cmd_tx_old, mut cmd_rx_old) = mpsc::channel(4);
    let gen_old = orch.bump_generation("ag_r4").await;
    let dummy_old = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r4".into(),
        LiveAgentEntry {
            generation: gen_old,
            cmd_tx: cmd_tx_old,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_old.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    let barrier1 = Arc::new(tokio::sync::Barrier::new(2));
    *orch.protective_flush_post_persist_barrier.write().await = Some(Arc::clone(&barrier1));

    let orch_swap = Arc::clone(&orch);
    let q1_id = q1.queue_id.clone();
    let swap_handle = tokio::spawn(async move {
        orch_swap
            .flush_queued_user_prompt_now_with_policy("ag_r4", &q1_id, true)
            .await
    });
    barrier1.wait().await;

    // While paused, concurrent `SubscribeTimeline` catch-up & FTS5 search observe 0 uncommitted events.
    let (catchup_evs, _) = store
        .fetch_timeline_since("ag_r4", 0, 50)
        .expect("catchup fetch");
    assert!(
        catchup_evs.is_empty(),
        "uncommitted protective flush must not expose ghost timeline events to SubscribeTimeline"
    );
    assert!(
        store
            .search_daemon_messages_scoped("unique_r4_protective_token", Some("ag_r4"), 10)
            .expect("fts during barrier")
            .is_empty()
    );

    // Swap live driver to a new generation while keeping old receiver open!
    let (cmd_tx_new, mut cmd_rx_new) = mpsc::channel(4);
    let gen_new = orch.bump_generation("ag_r4").await;
    let dummy_new = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r4".into(),
        LiveAgentEntry {
            generation: gen_new,
            cmd_tx: cmd_tx_new,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_new.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    barrier1.wait().await;

    let swap_res = swap_handle.await.expect("join swap flush");
    assert!(
        swap_res.is_err(),
        "driver generation swap must fail stale protective flush"
    );
    assert!(
        cmd_rx_old.try_recv().is_err(),
        "retired old driver channel must receive 0 SendPrompt commands"
    );
    assert!(
        cmd_rx_new.try_recv().is_err(),
        "new driver channel must receive 0 stale SendPrompt commands"
    );
    assert!(
        store
            .fetch_timeline_since("ag_r4", 0, 50)
            .expect("timeline after swap")
            .0
            .is_empty()
    );
    assert!(
        store
            .search_daemon_messages_scoped("unique_r4_protective_token", Some("ag_r4"), 10)
            .expect("fts after swap")
            .is_empty()
    );
    let ag_after_swap = store.get_agent("ag_r4").expect("get").expect("ag");
    assert_eq!(ag_after_swap.queued_prompts.len(), 1);
    assert_eq!(ag_after_swap.queued_prompts[0].queue_id, "q_r4_1");
    dummy_old.abort();
    dummy_new.abort();

    // Case 2 (R4-03): Production `stop_and_wait_driver` retires the driver while protective
    // flush is paused -> old receiver observes ONLY `Shutdown` (0 `SendPrompt` after Shutdown),
    // protective flush returns `Err`, timeline & FTS5 stay empty, and queue item stays intact!
    let (cmd_tx_stop, mut cmd_rx_stop) = mpsc::channel(4);
    let done_notify = Arc::new(tokio::sync::Notify::new());
    let done_signal = Arc::clone(&done_notify);
    let gen_stop = orch.bump_generation("ag_r4").await;
    let dummy_stop = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r4".into(),
        LiveAgentEntry {
            generation: gen_stop,
            cmd_tx: cmd_tx_stop,
            evt_tx: None,
            done_notify,
            ingest_abort: dummy_stop.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    let barrier2 = Arc::new(tokio::sync::Barrier::new(2));
    *orch.protective_flush_post_persist_barrier.write().await = Some(Arc::clone(&barrier2));

    let orch_stop_flush = Arc::clone(&orch);
    let q1_id2 = q1.queue_id.clone();
    let stop_flush_handle = tokio::spawn(async move {
        orch_stop_flush
            .flush_queued_user_prompt_now_with_policy("ag_r4", &q1_id2, true)
            .await
    });
    barrier2.wait().await;

    let orch_retire = Arc::clone(&orch);
    let retire_task = tokio::spawn(async move { orch_retire.stop_and_wait_driver("ag_r4").await });
    let first_cmd = tokio::time::timeout(Duration::from_secs(2), cmd_rx_stop.recv())
        .await
        .expect("shutdown timeout")
        .expect("shutdown cmd");
    assert!(
        matches!(first_cmd, DriverCommand::Shutdown),
        "expected Shutdown first, got {first_cmd:?}"
    );
    done_signal.notify_waiters();
    let _next_gen = retire_task.await.expect("join stop_and_wait_driver");

    barrier2.wait().await;
    let stop_flush_res = stop_flush_handle.await.expect("join stop flush");
    assert!(
        stop_flush_res.is_err(),
        "protective flush after stop_and_wait_driver must fail"
    );
    assert!(
        cmd_rx_stop.try_recv().is_err(),
        "retired driver must NEVER receive SendPrompt after Shutdown"
    );
    assert!(
        store
            .fetch_timeline_since("ag_r4", 0, 50)
            .expect("timeline after stop")
            .0
            .is_empty()
    );
    assert!(
        store
            .search_daemon_messages_scoped("unique_r4_protective_token", Some("ag_r4"), 10)
            .expect("fts after stop")
            .is_empty()
    );
    let ag_after_stop = store.get_agent("ag_r4").expect("get").expect("ag");
    assert_eq!(ag_after_stop.queued_prompts.len(), 1);
    assert_eq!(ag_after_stop.queued_prompts[0].queue_id, "q_r4_1");

    *orch.protective_flush_post_persist_barrier.write().await = None;
    dummy_stop.abort();
    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn r5_03_r5_06_r5_07_two_phase_commit_fault_idle_enqueue_id_and_closed_send_retry() {
    let (home_dir, store, orch) = test_orchestrator("r5_03_06_07").await;
    let db_path = home_dir.join("orbit.db");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r5".into(),
            title: "R5 WS".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");

    let mk_agent = |id: &str, status: AgentStatus| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_r5".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        title: format!("Agent {id}"),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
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
    };

    // --- Subtest A (R5-03): Deferred FK fault fails Phase C `tx.commit()` -> retry delivers
    // EXACTLY 1 `SendPrompt` total to the live driver, 1 `UserPrompt` in timeline, 0 queued! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r5_fk",
                AgentStatus::Running {
                    turn_id: "t_fk".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r5_fk");
    let _q_fk = store
        .enqueue_agent_prompt(
            "ag_r5_fk",
            "q_r5_fk",
            "unique_r5_fk_prompt",
            "unique_r5_fk_prompt",
            &[],
        )
        .expect("enqueue q_r5_fk");

    let (tx_fk, mut rx_fk, _mock_fk) = spawn_acking_mock_driver(8);
    let gen_fk = orch.bump_generation("ag_r5_fk").await;
    let dummy_fk = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r5_fk".into(),
        LiveAgentEntry {
            generation: gen_fk,
            cmd_tx: tx_fk,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_fk.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // Inject real SQLite deferred foreign key constraint that fails ONLY at COMMIT time.
    {
        let fault_store = OrbitStore::open(&db_path).expect("open fault store");
        fault_store
            .execute_raw_sql_batch(
                "CREATE TABLE r5_fk_parent (id INTEGER PRIMARY KEY);
                     CREATE TABLE r5_fk_child (
                         parent_id INTEGER NOT NULL REFERENCES r5_fk_parent(id) DEFERRABLE INITIALLY DEFERRED
                     );
                     CREATE TRIGGER r5_inject_commit_fault AFTER INSERT ON timeline_events
                     WHEN NEW.agent_id = 'ag_r5_fk' AND NEW.event_type = 'user_prompt'
                     BEGIN
                         INSERT INTO r5_fk_child(parent_id) VALUES (999999);
                     END;",
            )
            .expect("install deferred fk fault");
    }

    let err_commit = orch
        .flush_queued_user_prompt_now_with_policy("ag_r5_fk", "q_r5_fk", true)
        .await
        .expect_err("deferred FK fault must fail Phase C commit");
    assert!(
        err_commit
            .to_string()
            .to_lowercase()
            .contains("foreign key"),
        "expected foreign key commit error, got: {err_commit}"
    );
    // Driver received 1 SendPrompt with original `driver_turn_id`; WAL second connection
    // observes 0 timeline & 0 FTS hits; queue item still present and `'sent'` intent recorded.
    let driver_turn_id = match rx_fk.try_recv() {
        Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
        other => panic!("expected SendPrompt with turn_id, got {other:?}"),
    };
    assert!(rx_fk.try_recv().is_err());
    // Deliver a real `DriverEvent::AssistantText` BEFORE Phase C fault is cleared (R6-01):
    // it MUST be buffered in memory and NEVER written to `timeline_events` before `UserPrompt`!
    orch.ingest_driver_event(
        "ag_r5_fk",
        gen_fk,
        DriverEvent::AssistantText {
            item_id: "asst_r6_01".into(),
            text: "reply must land after opening user prompt".into(),
            streaming: false,
        },
    )
    .await;
    let wal_reader = OrbitStore::open(&db_path).expect("open second WAL reader");
    assert!(
        wal_reader
            .fetch_timeline_since("ag_r5_fk", 0, 20)
            .expect("wal timeline")
            .0
            .is_empty(),
        "buffered AssistantText must NOT land in timeline_events before UserPrompt commits (R6-01)"
    );
    assert!(
        wal_reader
            .search_daemon_messages_scoped("unique_r5_fk_prompt", Some("ag_r5_fk"), 10)
            .expect("wal fts")
            .is_empty()
    );
    assert_eq!(
        store
            .get_agent("ag_r5_fk")
            .expect("get")
            .expect("ag")
            .queued_prompts
            .len(),
        1
    );
    let pending_row = store
        .get_pending_prompt_dispatch("ag_r5_fk", "u_q_q_r5_fk")
        .expect("get pending")
        .expect("pending row present");
    assert_eq!(pending_row.state, "delivered");
    assert_eq!(pending_row.turn_id, driver_turn_id);

    // Clear fault and retry the same queue item -> driver MUST NOT receive a 2nd SendPrompt,
    // UserPrompt MUST keep the exact original `driver_turn_id`, AND buffered AssistantText
    // MUST drain strictly AFTER UserPrompt (`UserPrompt.seq=1 < AssistantMessage.seq=2`) (R6-01)!
    {
        let clear_store = OrbitStore::open(&db_path).expect("open clear store");
        clear_store
            .execute_raw_sql_batch("DROP TRIGGER r5_inject_commit_fault;")
            .expect("drop fault trigger");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r5_fk", "q_r5_fk", true)
        .await
        .expect("retry after clearing commit fault must succeed");
    assert!(
        rx_fk.try_recv().is_err(),
        "retry on same live driver gen MUST NOT emit a duplicate SendPrompt (R5-03)"
    );
    let (evs_fk, _) = store
        .fetch_timeline_since("ag_r5_fk", 0, 20)
        .expect("timeline fk");
    assert_eq!(
        evs_fk.len(),
        2,
        "expected UserPrompt + drained AssistantMessage, got: {evs_fk:?}"
    );
    assert!(
        matches!(&evs_fk[0].payload, TimelinePayload::UserPrompt { message_id, .. } if message_id == "u_q_q_r5_fk"),
        "evs[0] must be opening UserPrompt, got: {:?}",
        evs_fk[0]
    );
    assert_eq!(
        evs_fk[0].turn_id.as_deref(),
        Some(driver_turn_id.as_str()),
        "recovered UserPrompt MUST preserve the exact original driver turn_id (R6-01)"
    );
    assert!(
        matches!(&evs_fk[1].payload, TimelinePayload::AssistantMessage { item_id, .. } if item_id == "asst_r6_01"),
        "evs[1] must be drained AssistantMessage strictly after UserPrompt, got: {:?}",
        evs_fk[1]
    );
    assert!(
        evs_fk[0].seq < evs_fk[1].seq,
        "UserPrompt.seq ({}) MUST be strictly less than AssistantMessage.seq ({}) (R6-01)",
        evs_fk[0].seq,
        evs_fk[1].seq
    );
    assert!(
        store
            .get_agent("ag_r5_fk")
            .expect("get")
            .expect("ag")
            .queued_prompts
            .is_empty()
    );
    assert!(
        !store
            .has_pending_prompt_dispatch("ag_r5_fk", "u_q_q_r5_fk")
            .expect("pending cleared")
    );
    assert!(
        orch.unfinalized_prompts.read().await.sent.is_empty(),
        "steady-state unfinalized_prompts.sent MUST be empty after Phase C succeeds (Nit)"
    );
    dummy_fk.abort();

    // --- Subtest A2 (R6-02 + Nit): Phase C fault -> stop old driver (Shutdown) -> install new
    // driver -> retry original `queue_id` -> old driver=1, new driver=0, DB UserPrompt=1 with
    // original turn_id, and in-memory tracker returns to 0! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r6_swap",
                AgentStatus::Running {
                    turn_id: "t_swap_cur".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r6_swap");
    store
        .enqueue_agent_prompt(
            "ag_r6_swap",
            "q_r6_swap",
            "cross driver prompt",
            "cross driver prompt",
            &[],
        )
        .expect("enqueue q_r6_swap");
    let (tx_old, mut rx_old, _mock_old) = spawn_acking_mock_driver(8);
    let gen_old = orch.bump_generation("ag_r6_swap").await;
    let done_old = Arc::new(tokio::sync::Notify::new());
    let dummy_old = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r6_swap".into(),
        LiveAgentEntry {
            generation: gen_old,
            cmd_tx: tx_old,
            evt_tx: None,
            done_notify: Arc::clone(&done_old),
            ingest_abort: dummy_old.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    {
        let fault_store = OrbitStore::open(&db_path).expect("open swap fault store");
        fault_store
            .execute_raw_sql_batch(
                "CREATE TRIGGER r6_inject_swap_commit_fault AFTER INSERT ON timeline_events
                     WHEN NEW.agent_id = 'ag_r6_swap' AND NEW.event_type = 'user_prompt'
                     BEGIN
                         INSERT INTO r5_fk_child(parent_id) VALUES (999999);
                     END;",
            )
            .expect("install swap deferred fk fault");
    }
    let swap_err = orch
        .flush_queued_user_prompt_now_with_policy("ag_r6_swap", "q_r6_swap", true)
        .await
        .expect_err("deferred FK fault must fail Phase C commit for ag_r6_swap");
    assert!(swap_err.to_string().to_lowercase().contains("foreign key"));
    let orig_swap_turn_id = match rx_old.try_recv() {
        Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
        other => panic!("old driver expected 1 SendPrompt, got {other:?}"),
    };
    assert!(rx_old.try_recv().is_err());

    // Real driver stop flow: signal done when Shutdown arrives, verify Shutdown delivered.
    let done_old_sig = Arc::clone(&done_old);
    let stop_handle = tokio::spawn({
        let orch_stop = Arc::clone(&orch);
        async move {
            orch_stop
                .stop_and_wait_driver_with_cleanup(
                    "ag_r6_swap",
                    PendingGateCleanup::ClearMemoryOnly,
                )
                .await;
        }
    });
    let shutdown_cmd = tokio::time::timeout(Duration::from_secs(2), rx_old.recv())
        .await
        .expect("shutdown recv timeout")
        .expect("shutdown cmd");
    assert!(matches!(shutdown_cmd, DriverCommand::Shutdown));
    done_old_sig.notify_waiters();
    stop_handle.await.expect("stop join");
    dummy_old.abort();

    // Install a brand-new live driver, clear fault, and retry original `q_r6_swap`.
    let (tx_new_swap, mut rx_new_swap) = mpsc::channel(8);
    let gen_new_swap = orch.bump_generation("ag_r6_swap").await;
    let dummy_new_swap = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r6_swap".into(),
        LiveAgentEntry {
            generation: gen_new_swap,
            cmd_tx: tx_new_swap,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_new_swap.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    {
        let clear_store = OrbitStore::open(&db_path).expect("open swap clear store");
        clear_store
            .execute_raw_sql_batch("DROP TRIGGER r6_inject_swap_commit_fault;")
            .expect("drop swap fault trigger");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r6_swap", "q_r6_swap", true)
        .await
        .expect("cross-driver retry after Phase C fault must finalize cleanly");
    assert!(
        rx_new_swap.try_recv().is_err(),
        "new driver MUST receive 0 duplicate SendPrompts when old driver already received the prompt (R6-02)"
    );
    let (evs_swap, _) = store
        .fetch_timeline_since("ag_r6_swap", 0, 20)
        .expect("timeline swap");
    assert_eq!(evs_swap.len(), 1);
    assert_eq!(
        evs_swap[0].turn_id.as_deref(),
        Some(orig_swap_turn_id.as_str()),
        "cross-driver finalized UserPrompt MUST preserve original turn_id"
    );
    assert!(
        store
            .get_agent("ag_r6_swap")
            .expect("get swap")
            .expect("ag swap")
            .queued_prompts
            .is_empty()
    );
    assert!(
        orch.unfinalized_prompts.read().await.sent.is_empty(),
        "unfinalized_prompts.sent MUST be empty after cross-driver finalization (Nit)"
    );
    dummy_new_swap.abort();

    // --- Subtest B (R5-06): Idle `enqueue_user_prompt` propagates stable `u_q_r5idle` ---
    store
        .upsert_agent(&mk_agent("ag_r5_idle", AgentStatus::Idle), None)
        .expect("upsert ag_r5_idle");
    let (tx_idle, mut rx_idle, _mock_idle) = spawn_acking_mock_driver(8);
    let gen_idle = orch.bump_generation("ag_r5_idle").await;
    let dummy_idle = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r5_idle".into(),
        LiveAgentEntry {
            generation: gen_idle,
            cmd_tx: tx_idle,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_idle.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch.enqueue_user_prompt(
        "ag_r5_idle",
        "idle direct prompt".into(),
        Some("idle direct prompt".into()),
        vec![],
        Some("r5idle".into()),
    )
    .await
    .expect("idle enqueue must succeed");
    assert!(matches!(
        rx_idle.try_recv(),
        Ok(DriverCommand::SendPrompt { .. })
    ));
    assert!(
        store
            .get_agent("ag_r5_idle")
            .expect("get")
            .expect("ag")
            .queued_prompts
            .is_empty()
    );
    let (evs_idle, _) = store
        .fetch_timeline_since("ag_r5_idle", 0, 20)
        .expect("timeline idle");
    assert_eq!(evs_idle.len(), 1);
    match &evs_idle[0].payload {
        TimelinePayload::UserPrompt { message_id, .. } => {
            assert_eq!(
                message_id, "u_q_r5idle",
                "idle direct dispatch MUST propagate stable u_q_<queue_id> (R5-06)"
            );
        }
        other => panic!("expected UserPrompt, got {other:?}"),
    }
    dummy_idle.abort();

    // --- Subtest C (R5-07): Ordinary SendPrompt fails on full closed channel -> retry with
    // same stable ID on new live driver delivers 1 SendPrompt and 1 timeline UserPrompt! ---
    store
        .upsert_agent(&mk_agent("ag_r5_send", AgentStatus::Idle), None)
        .expect("upsert ag_r5_send");
    let (tx_full, rx_full) = mpsc::channel(1);
    tx_full
        .try_send(DriverCommand::Interrupt)
        .expect("fill capacity-1 channel");
    let gen_s1 = orch.bump_generation("ag_r5_send").await;
    let dummy_s1 = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r5_send".into(),
        LiveAgentEntry {
            generation: gen_s1,
            cmd_tx: tx_full,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_s1.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    let orch_send = Arc::clone(&orch);
    let send_task = tokio::spawn(async move {
        orch_send
            .send_prompt_with_options(
                "ag_r5_send",
                "must reach new driver".into(),
                Some("must reach new driver".into()),
                vec![],
                ActiveTurnBehavior::Steer,
                Some("u_q_stable_r5".into()),
            )
            .await
    });
    tokio::time::sleep(Duration::from_millis(30)).await;
    drop(rx_full);
    let send_err = send_task
        .await
        .expect("join send")
        .expect_err("closing full channel must fail ordinary SendPrompt");
    assert!(send_err.to_string().contains("channel closed"));
    assert!(
        store
            .fetch_timeline_since("ag_r5_send", 0, 20)
            .expect("timeline after failed send")
            .0
            .is_empty(),
        "failed ordinary SendPrompt MUST NOT persist an undelivered UserPrompt (R5-07)"
    );
    dummy_s1.abort();

    // Attach new live driver and retry with identical `u_q_stable_r5`.
    let (tx_new, mut rx_new, _mock_new) = spawn_acking_mock_driver(4);
    let gen_s2 = orch.bump_generation("ag_r5_send").await;
    let dummy_s2 = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r5_send".into(),
        LiveAgentEntry {
            generation: gen_s2,
            cmd_tx: tx_new,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_s2.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch.send_prompt_with_options(
        "ag_r5_send",
        "must reach new driver".into(),
        Some("must reach new driver".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("u_q_stable_r5".into()),
    )
    .await
    .expect("retry on new driver must succeed");
    assert!(
        matches!(rx_new.try_recv(), Ok(DriverCommand::SendPrompt { .. })),
        "new driver MUST receive exactly 1 SendPrompt on retry (R5-07)"
    );
    let (evs_s2, _) = store
        .fetch_timeline_since("ag_r5_send", 0, 20)
        .expect("timeline after retry");
    assert_eq!(evs_s2.len(), 1);

    // Idempotent 3rd retry (lost Ack after confirmed commit) sends 0 duplicate commands!
    orch.send_prompt_with_options(
        "ag_r5_send",
        "must reach new driver".into(),
        Some("must reach new driver".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("u_q_stable_r5".into()),
    )
    .await
    .expect("idempotent retry after confirmed commit must succeed");
    assert!(
        rx_new.try_recv().is_err(),
        "idempotent retry after confirmed commit must emit 0 duplicate SendPrompt commands"
    );
    assert_eq!(
        store
            .fetch_timeline_since("ag_r5_send", 0, 20)
            .expect("timeline final")
            .0
            .len(),
        1
    );

    dummy_s2.abort();
    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn r7_01_r7_02_r7_03_buffered_coalesce_delete_turn_isolation_and_restart_dedup() {
    let (home_dir, store, orch) = test_orchestrator("r7_01_02_03").await;
    let db_path = home_dir.join("orbit.db");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r7".into(),
            title: "R7 WS".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");

    let mk_agent = |id: &str, status: AgentStatus| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_r7".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        title: format!("Agent {id}"),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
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
    };

    // Install shared deferred-FK infrastructure for Phase C commit fault injection.
    {
        let fault_store = OrbitStore::open(&db_path).expect("open fault store");
        fault_store
            .execute_raw_sql_batch(
                "CREATE TABLE r7_fk_parent (id INTEGER PRIMARY KEY);
                     CREATE TABLE r7_fk_child (
                         parent_id INTEGER NOT NULL REFERENCES r7_fk_parent(id) DEFERRABLE INITIALLY DEFERRED
                     );",
            )
            .expect("create r7 fk tables");
    }

    // --- R7-01: 512 streaming AssistantText + 513th final streaming=false MUST coalesce
    // into 1 slot and commit `reply-513, streaming=false` strictly after `UserPrompt`! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r7_01",
                AgentStatus::Running {
                    turn_id: "t_r7_01_cur".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r7_01");
    store
        .enqueue_agent_prompt("ag_r7_01", "q_r7_01", "r7_01 prompt", "r7_01 prompt", &[])
        .expect("enq q_r7_01");
    let (tx_01, mut rx_01, _mock_01) = spawn_acking_mock_driver(8);
    let gen_01 = orch.bump_generation("ag_r7_01").await;
    let dummy_01 = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r7_01".into(),
        LiveAgentEntry {
            generation: gen_01,
            cmd_tx: tx_01,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_01.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    {
        let fs = OrbitStore::open(&db_path).expect("open fs");
        fs.execute_raw_sql_batch(
            "CREATE TRIGGER r7_01_fault AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r7_01' AND NEW.event_type = 'user_prompt'
                 BEGIN
                     INSERT INTO r7_fk_child(parent_id) VALUES (999999);
                 END;",
        )
        .expect("install r7_01 trigger");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r7_01", "q_r7_01", true)
        .await
        .expect_err("r7_01 Phase C must fail");
    let r7_01_tid = match rx_01.try_recv() {
        Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
        other => panic!("expected SendPrompt for r7_01, got {other:?}"),
    };
    for i in 1..=512usize {
        orch.ingest_driver_event(
            "ag_r7_01",
            gen_01,
            DriverEvent::AssistantText {
                item_id: "asst_r7_01".into(),
                text: format!("reply-{i}"),
                streaming: true,
            },
        )
        .await;
    }
    orch.ingest_driver_event(
        "ag_r7_01",
        gen_01,
        DriverEvent::AssistantText {
            item_id: "asst_r7_01".into(),
            text: "reply-513".into(),
            streaming: false,
        },
    )
    .await;
    {
        let tracker = orch.unfinalized_prompts.read().await;
        let buf = tracker
            .buffered_events
            .get(&("ag_r7_01".to_string(), r7_01_tid.clone()))
            .expect("turn buffer present");
        assert_eq!(
            buf.len(),
            1,
            "512 streaming + 1 final for same item_id MUST coalesce into 1 slot (R7-01)"
        );
    }
    {
        let cs = OrbitStore::open(&db_path).expect("open cs");
        cs.execute_raw_sql_batch("DROP TRIGGER r7_01_fault;")
            .expect("drop r7_01 trigger");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r7_01", "q_r7_01", true)
        .await
        .expect("r7_01 retry must succeed");
    let (evs_01, _) = store
        .fetch_timeline_since("ag_r7_01", 0, 20)
        .expect("timeline r7_01");
    assert_eq!(evs_01.len(), 2);
    assert_eq!(evs_01[0].turn_id.as_deref(), Some(r7_01_tid.as_str()));
    assert!(evs_01[0].seq < evs_01[1].seq);
    assert!(
        matches!(
            &evs_01[1].payload,
            TimelinePayload::AssistantMessage {
                item_id,
                text,
                streaming: false,
            } if item_id == "asst_r7_01" && text == "reply-513"
        ),
        "expected final reply-513 streaming=false, got {:?}",
        evs_01[1]
    );
    {
        let tracker = orch.unfinalized_prompts.read().await;
        assert!(tracker.sent.is_empty());
        assert!(tracker.unfinalized_turns.is_empty());
        assert!(tracker.active_turn_by_agent.is_empty());
        assert!(tracker.buffered_events.is_empty());
    }
    dummy_01.abort();

    // --- R7-02: Deleting an already-dispatched queue item never orphans intent or blocks
    // subsequent turns; AND turn-isolated buffering ensures a newer turn's reply is never
    // blocked even while an older turn remains unfinalized! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r7_02",
                AgentStatus::Running {
                    turn_id: "t_r7_02_cur".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r7_02");
    store
        .enqueue_agent_prompt(
            "ag_r7_02",
            "q_r7_02",
            "queued dispatched",
            "queued dispatched",
            &[],
        )
        .expect("enq q_r7_02");
    let (tx_02, mut rx_02, _mock_02) = spawn_acking_mock_driver(8);
    let gen_02 = orch.bump_generation("ag_r7_02").await;
    let dummy_02 = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r7_02".into(),
        LiveAgentEntry {
            generation: gen_02,
            cmd_tx: tx_02,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_02.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    {
        let fs = OrbitStore::open(&db_path).expect("open fs");
        fs.execute_raw_sql_batch(
            "CREATE TRIGGER r7_02_fault AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r7_02' AND NEW.event_type = 'user_prompt'
                   AND NEW.payload_json LIKE '%u_q_q_r7_02%'
                 BEGIN
                     INSERT INTO r7_fk_child(parent_id) VALUES (999999);
                 END;",
        )
        .expect("install r7_02 trigger");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r7_02", "q_r7_02", true)
        .await
        .expect_err("r7_02 Phase C must fail");
    assert!(matches!(
        rx_02.try_recv(),
        Ok(DriverCommand::SendPrompt { .. })
    ));

    // While fault is active, deleting the already-dispatched queue item MUST fail cleanly and
    // preserve the queue item (never leaving an orphaned dispatched intent).
    orch.remove_queued_user_prompt("ag_r7_02", "q_r7_02")
        .await
        .expect_err("remove_queued_user_prompt must refuse deletion while Phase C cannot commit");
    assert_eq!(
        store
            .get_agent("ag_r7_02")
            .expect("get")
            .expect("ag")
            .queued_prompts
            .len(),
        1
    );

    // Even while `q_r7_02` is STILL unfinalized, a subsequent ordinary prompt + its assistant
    // reply MUST commit and appear immediately without being stuck behind `q_r7_02` (turn isolation)!
    orch.send_prompt_with_options(
        "ag_r7_02",
        "second normal prompt".into(),
        Some("second normal prompt".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("u_r7_02_second".into()),
    )
    .await
    .expect("second ordinary prompt must succeed");
    assert!(matches!(
        rx_02.try_recv(),
        Ok(DriverCommand::SendPrompt { .. })
    ));
    orch.ingest_driver_event(
        "ag_r7_02",
        gen_02,
        DriverEvent::AssistantText {
            item_id: "asst_r7_02_second".into(),
            text: "second reply visible immediately".into(),
            streaming: false,
        },
    )
    .await;
    let (evs_02_mid, _) = store
        .fetch_timeline_since("ag_r7_02", 0, 20)
        .expect("timeline mid");
    assert!(
        evs_02_mid.iter().any(|ev| matches!(
            &ev.payload,
            TimelinePayload::AssistantMessage { item_id, text, streaming: false }
                if item_id == "asst_r7_02_second" && text == "second reply visible immediately"
        )),
        "second turn reply MUST NOT be blocked by older unfinalized turn (R7-02): {evs_02_mid:?}"
    );

    // Clear fault and delete `q_r7_02`: finalizes the original dispatched prompt cleanly,
    // clears queue + `pending_prompt_dispatches` + `unfinalized_prompts` to 0!
    {
        let cs = OrbitStore::open(&db_path).expect("open cs");
        cs.execute_raw_sql_batch("DROP TRIGGER r7_02_fault;")
            .expect("drop r7_02 trigger");
    }
    orch.remove_queued_user_prompt("ag_r7_02", "q_r7_02")
        .await
        .expect("remove after fault cleared must finalize dispatched intent cleanly");
    // Subsequent flush of the now-finalized queue ID is a clean no-op with 0 extra sends.
    orch.flush_queued_user_prompt_now_with_policy("ag_r7_02", "q_r7_02", true)
        .await
        .expect("post-finalize flush must be clean no-op");
    assert!(rx_02.try_recv().is_err());
    assert!(
        !store
            .has_pending_prompt_dispatch("ag_r7_02", "u_q_q_r7_02")
            .expect("pending cleared")
    );
    {
        let tracker = orch.unfinalized_prompts.read().await;
        assert!(tracker.sent.is_empty());
        assert!(tracker.unfinalized_turns.is_empty());
        assert!(tracker.active_turn_by_agent.is_empty());
        assert!(tracker.buffered_events.is_empty());
    }
    dummy_02.abort();

    // --- R7-03: Dual fault (any post-send UPDATE on `pending_prompt_dispatches` aborts +
    // Phase C COMMIT fails) -> Shutdown old driver -> reconstruct BRAND-NEW `AgentOrchestrator`
    // on the SAME SQLite DB -> retry BOTH protective flush AND ordinary SendPrompt ->
    // old driver=1, new driver=0, DB UserPrompt=1 with exact original `turn_id`! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r7_03_q",
                AgentStatus::Running {
                    turn_id: "t_r7_03_q_cur".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r7_03_q");
    store
        .enqueue_agent_prompt(
            "ag_r7_03_q",
            "q_r7_03",
            "restart dedup q",
            "restart dedup q",
            &[],
        )
        .expect("enq q_r7_03");
    store
        .upsert_agent(&mk_agent("ag_r7_03_s", AgentStatus::Idle), None)
        .expect("upsert ag_r7_03_s");

    let (tx_03q_old, mut rx_03q_old, _mock_03q) = spawn_acking_mock_driver(8);
    let gen_03q_old = orch.bump_generation("ag_r7_03_q").await;
    let done_03q_old = Arc::new(tokio::sync::Notify::new());
    let dummy_03q_old = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r7_03_q".into(),
        LiveAgentEntry {
            generation: gen_03q_old,
            cmd_tx: tx_03q_old,
            evt_tx: None,
            done_notify: Arc::clone(&done_03q_old),
            ingest_abort: dummy_03q_old.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    let (tx_03s_old, mut rx_03s_old, _mock_03s) = spawn_acking_mock_driver(8);
    let gen_03s_old = orch.bump_generation("ag_r7_03_s").await;
    let done_03s_old = Arc::new(tokio::sync::Notify::new());
    let dummy_03s_old = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r7_03_s".into(),
        LiveAgentEntry {
            generation: gen_03s_old,
            cmd_tx: tx_03s_old,
            evt_tx: None,
            done_notify: Arc::clone(&done_03s_old),
            ingest_abort: dummy_03s_old.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // Dual fault: block ALL UPDATEs on `pending_prompt_dispatches` AND fail Phase C COMMIT.
    {
        let fs = OrbitStore::open(&db_path).expect("open fs r7_03");
        fs.execute_raw_sql_batch(
            "CREATE TRIGGER r7_03_block_update BEFORE UPDATE ON pending_prompt_dispatches
                 BEGIN
                     SELECT RAISE(ABORT, 'injected post-send update failure');
                 END;
                 CREATE TRIGGER r7_03_commit_fault AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id IN ('ag_r7_03_q', 'ag_r7_03_s') AND NEW.event_type = 'user_prompt'
                 BEGIN
                     INSERT INTO r7_fk_child(parent_id) VALUES (999999);
                 END;",
        )
        .expect("install r7_03 dual faults");
    }

    orch.flush_queued_user_prompt_now_with_policy("ag_r7_03_q", "q_r7_03", true)
        .await
        .expect_err("r7_03 protective flush Phase C must fail");
    let orig_q_tid = match rx_03q_old.try_recv() {
        Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
        other => panic!("old q driver expected 1 SendPrompt, got {other:?}"),
    };
    assert!(rx_03q_old.try_recv().is_err());

    orch.send_prompt_with_options(
        "ag_r7_03_s",
        "restart dedup ordinary".into(),
        Some("restart dedup ordinary".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("u_r7_03_ordinary".into()),
    )
    .await
    .expect_err("r7_03 ordinary send Phase C must fail");
    let orig_s_tid = match rx_03s_old.try_recv() {
        Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
        other => panic!("old s driver expected 1 SendPrompt, got {other:?}"),
    };
    assert!(rx_03s_old.try_recv().is_err());

    // Independent SQLite WAL reader observes `'prepared'` while UPDATE is blocked (never
    // falsely claiming `'delivered'` before receipt evidence exists — R8-01).
    {
        let wal = OrbitStore::open(&db_path).expect("wal r7_03");
        let rq = wal
            .get_pending_prompt_dispatch("ag_r7_03_q", "u_q_q_r7_03")
            .expect("read q")
            .expect("q row");
        assert_eq!(rq.state, "prepared");
        assert_eq!(rq.turn_id, orig_q_tid);
        let rs = wal
            .get_pending_prompt_dispatch("ag_r7_03_s", "u_r7_03_ordinary")
            .expect("read s")
            .expect("s row");
        assert_eq!(rs.state, "prepared");
        assert_eq!(rs.turn_id, orig_s_tid);
    }

    // Remove both faults and complete real old-driver Shutdowns.
    {
        let cs = OrbitStore::open(&db_path).expect("cs r7_03");
        cs.execute_raw_sql_batch(
            "DROP TRIGGER r7_03_block_update;
                 DROP TRIGGER r7_03_commit_fault;",
        )
        .expect("drop r7_03 faults");
    }
    for (aid, mut rx, done, dummy) in [
        ("ag_r7_03_q", rx_03q_old, done_03q_old, dummy_03q_old),
        ("ag_r7_03_s", rx_03s_old, done_03s_old, dummy_03s_old),
    ] {
        let stop_task = tokio::spawn({
            let orch_stop = Arc::clone(&orch);
            let aid_s = aid.to_string();
            async move {
                orch_stop
                    .stop_and_wait_driver_with_cleanup(&aid_s, PendingGateCleanup::ClearMemoryOnly)
                    .await;
            }
        });
        let cmd = tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .expect("shutdown timeout")
            .expect("shutdown cmd");
        assert!(matches!(cmd, DriverCommand::Shutdown));
        done.notify_waiters();
        stop_task.await.expect("stop join");
        dummy.abort();
    }

    // Reconstruct a BRAND-NEW `AgentOrchestrator` backed by the SAME SQLite database (zero
    // shared in-memory `unfinalized_prompts` state!) and install fresh drivers.
    let store_restarted = Arc::new(OrbitStore::open(&db_path).expect("reopen orbit.db"));
    let orch_restarted = AgentOrchestrator::new(
        home_dir.clone(),
        "host_test".into(),
        "tok_test".into(),
        Arc::new(RwLock::new(0u16)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store_restarted),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(home_dir.clone()),
    )
    .await;

    let (tx_03q_new, mut rx_03q_new) = mpsc::channel(8);
    let gen_03q_new = orch_restarted.bump_generation("ag_r7_03_q").await;
    let dummy_03q_new = tokio::spawn(async {});
    orch_restarted.live_agents.write().await.insert(
        "ag_r7_03_q".into(),
        LiveAgentEntry {
            generation: gen_03q_new,
            cmd_tx: tx_03q_new,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_03q_new.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    let (tx_03s_new, mut rx_03s_new) = mpsc::channel(8);
    let gen_03s_new = orch_restarted.bump_generation("ag_r7_03_s").await;
    let dummy_03s_new = tokio::spawn(async {});
    orch_restarted.live_agents.write().await.insert(
        "ag_r7_03_s".into(),
        LiveAgentEntry {
            generation: gen_03s_new,
            cmd_tx: tx_03s_new,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_03s_new.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // Strict delivery evidence contract (R8-01): because `UPDATE pending_prompt_dispatches`
    // was blocked AND old drivers emitted no persisted turn event before stopping, recovery
    // after restart MUST NOT duplicate-send AND MUST NOT fabricate `UserPrompt`; it preserves
    // the queue item and returns a recoverable uncertain-delivery error!
    let err_q = orch_restarted
        .flush_queued_user_prompt_now_with_policy("ag_r7_03_q", "q_r7_03", true)
        .await
        .expect_err("unverified prepared row after restart must return uncertain error");
    assert!(err_q.to_string().contains("uncertain"));
    assert!(
        rx_03q_new.try_recv().is_err(),
        "new driver MUST receive 0 duplicate SendPrompts across orchestrator restart (R7-03 / R8-01)"
    );
    assert!(
        store_restarted
            .fetch_timeline_since("ag_r7_03_q", 0, 20)
            .expect("timeline 03q")
            .0
            .is_empty(),
        "must NOT fabricate UserPrompt without delivery evidence (R8-01)"
    );
    assert_eq!(
        store_restarted
            .get_agent("ag_r7_03_q")
            .expect("get q")
            .expect("ag q")
            .queued_prompts
            .len(),
        1
    );

    let err_s = orch_restarted
        .send_prompt_with_options(
            "ag_r7_03_s",
            "restart dedup ordinary".into(),
            Some("restart dedup ordinary".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("u_r7_03_ordinary".into()),
        )
        .await
        .expect_err("unverified prepared ordinary row after restart must return uncertain error");
    assert!(err_s.to_string().contains("uncertain"));
    assert!(
        rx_03s_new.try_recv().is_err(),
        "new driver MUST receive 0 duplicate ordinary SendPrompts across orchestrator restart (R7-03 / R8-01)"
    );
    assert!(
        store_restarted
            .fetch_timeline_since("ag_r7_03_s", 0, 20)
            .expect("timeline 03s")
            .0
            .is_empty()
    );

    // Now deliver real receiver-side proof (`StatusChanged(Running { turn_id })`) for both
    // turns -> upgrades/persists evidence -> retry succeeds cleanly with 0 new sends and exact
    // original `turn_id`s!
    orch_restarted
        .ingest_driver_event(
            "ag_r7_03_q",
            gen_03q_new,
            DriverEvent::StatusChanged(AgentStatus::Running {
                turn_id: orig_q_tid.clone(),
            }),
        )
        .await;
    orch_restarted
        .ingest_driver_event(
            "ag_r7_03_s",
            gen_03s_new,
            DriverEvent::StatusChanged(AgentStatus::Running {
                turn_id: orig_s_tid.clone(),
            }),
        )
        .await;

    orch_restarted
        .flush_queued_user_prompt_now_with_policy("ag_r7_03_q", "q_r7_03", true)
        .await
        .expect("retry after receiver-side proof must finalize cleanly");
    assert!(rx_03q_new.try_recv().is_err());
    let (evs_03q, _) = store_restarted
        .fetch_timeline_since("ag_r7_03_q", 0, 20)
        .expect("timeline 03q after proof");
    assert!(
        evs_03q.iter().any(|ev| {
            ev.turn_id.as_deref() == Some(orig_q_tid.as_str())
                && matches!(&ev.payload, TimelinePayload::UserPrompt { message_id, .. } if message_id == "u_q_q_r7_03")
        }),
        "expected finalized UserPrompt with orig_q_tid: {evs_03q:?}"
    );
    assert!(
        store_restarted
            .get_agent("ag_r7_03_q")
            .expect("get q")
            .expect("ag q")
            .queued_prompts
            .is_empty()
    );

    orch_restarted
        .send_prompt_with_options(
            "ag_r7_03_s",
            "restart dedup ordinary".into(),
            Some("restart dedup ordinary".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("u_r7_03_ordinary".into()),
        )
        .await
        .expect("ordinary retry after receiver-side proof must finalize cleanly");
    assert!(rx_03s_new.try_recv().is_err());
    let (evs_03s, _) = store_restarted
        .fetch_timeline_since("ag_r7_03_s", 0, 20)
        .expect("timeline 03s after proof");
    assert!(
        evs_03s.iter().any(|ev| {
            ev.turn_id.as_deref() == Some(orig_s_tid.as_str())
                && matches!(&ev.payload, TimelinePayload::UserPrompt { message_id, .. } if message_id == "u_r7_03_ordinary")
        }),
        "expected finalized ordinary UserPrompt with orig_s_tid: {evs_03s:?}"
    );
    assert!(
        !store_restarted
            .has_pending_prompt_dispatch("ag_r7_03_q", "u_q_q_r7_03")
            .expect("q pending cleared")
    );
    assert!(
        !store_restarted
            .has_pending_prompt_dispatch("ag_r7_03_s", "u_r7_03_ordinary")
            .expect("s pending cleared")
    );

    dummy_03q_new.abort();
    dummy_03s_new.abort();
    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn r8_01_r8_02_r8_03_n8_01_strict_delivery_evidence_turn_id_and_spill_overflow() {
    let (home_dir, store, orch) = test_orchestrator("r8_01_02_03_n8_01").await;
    let db_path = home_dir.join("orbit.db");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r8".into(),
            title: "R8 WS".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");

    let mk_agent = |id: &str, status: AgentStatus| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_r8".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        title: format!("Agent {id}"),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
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
    };

    {
        let fs = OrbitStore::open(&db_path).expect("open fs");
        fs.execute_raw_sql_batch(
            "CREATE TABLE r8_fk_parent (id INTEGER PRIMARY KEY);
                 CREATE TABLE r8_fk_child (
                     parent_id INTEGER NOT NULL REFERENCES r8_fk_parent(id) DEFERRABLE INITIALLY DEFERRED
                 );",
        )
        .expect("create r8 fk tables");
    }

    // --- 1. R8-01 Path 1: Abort between Phase A COMMIT and Phase B `permit.send`, then
    // reconstruct orchestrator from SQLite and retry on new driver -> MUST NOT fabricate
    // UserPrompt or drop queue item (old=0, new=0, queue=1, timeline=0, FTS=0, Err)! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r8_p1",
                AgentStatus::Running {
                    turn_id: "t_p1_cur".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r8_p1");
    store
        .enqueue_agent_prompt(
            "ag_r8_p1",
            "q_r8_p1",
            "r8_p1_unique_token",
            "r8_p1_unique_token",
            &[],
        )
        .expect("enq q_r8_p1");
    let (tx_p1_old, mut rx_p1_old) = mpsc::channel(8);
    let gen_p1_old = orch.bump_generation("ag_r8_p1").await;
    let dummy_p1_old = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r8_p1".into(),
        LiveAgentEntry {
            generation: gen_p1_old,
            cmd_tx: tx_p1_old,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_p1_old.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    let barrier_p1 = Arc::new(tokio::sync::Barrier::new(2));
    *orch.protective_flush_post_persist_barrier.write().await = Some(Arc::clone(&barrier_p1));
    let orch_p1 = Arc::clone(&orch);
    let task_p1 = tokio::spawn(async move {
        orch_p1
            .flush_queued_user_prompt_now_with_policy("ag_r8_p1", "q_r8_p1", true)
            .await
    });
    barrier_p1.wait().await;
    // Phase A committed `'prepared'`, Phase B has NOT executed `permit.send`!
    {
        let wal = OrbitStore::open(&db_path).expect("wal p1");
        let row = wal
            .get_pending_prompt_dispatch("ag_r8_p1", "u_q_q_r8_p1")
            .expect("row p1")
            .expect("prepared row present");
        assert_eq!(row.state, "prepared");
        assert!(
            wal.fetch_timeline_since("ag_r8_p1", 0, 10)
                .expect("tl")
                .0
                .is_empty()
        );
    }
    assert!(rx_p1_old.try_recv().is_err());
    // Simulate process crash right before Phase B `permit.send`.
    task_p1.abort();
    let _ = task_p1.await;
    *orch.protective_flush_post_persist_barrier.write().await = None;
    dummy_p1_old.abort();

    let store_p1_new = Arc::new(OrbitStore::open(&db_path).expect("reopen p1"));
    let orch_p1_new = AgentOrchestrator::new(
        home_dir.clone(),
        "host_test".into(),
        "tok_test".into(),
        Arc::new(RwLock::new(0u16)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store_p1_new),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(home_dir.clone()),
    )
    .await;
    let (tx_p1_new, mut rx_p1_new) = mpsc::channel(8);
    let gen_p1_new = orch_p1_new.bump_generation("ag_r8_p1").await;
    let dummy_p1_new = tokio::spawn(async {});
    orch_p1_new.live_agents.write().await.insert(
        "ag_r8_p1".into(),
        LiveAgentEntry {
            generation: gen_p1_new,
            cmd_tx: tx_p1_new,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_p1_new.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    let err_p1 = orch_p1_new
        .flush_queued_user_prompt_now_with_policy("ag_r8_p1", "q_r8_p1", true)
        .await
        .expect_err("R8-01 Path 1 must NOT return Ok without delivery proof");
    assert!(err_p1.to_string().contains("uncertain"));
    assert!(
        rx_p1_old.try_recv().is_err(),
        "old driver must have 0 sends"
    );
    assert!(
        rx_p1_new.try_recv().is_err(),
        "new driver must have 0 sends"
    );
    assert_eq!(
        store_p1_new
            .get_agent("ag_r8_p1")
            .expect("ag")
            .expect("ag")
            .queued_prompts
            .len(),
        1,
        "queue item MUST be preserved when delivery outcome is uncertain (R8-01)"
    );
    assert!(
        store_p1_new
            .fetch_timeline_since("ag_r8_p1", 0, 10)
            .expect("tl")
            .0
            .is_empty(),
        "timeline MUST stay empty (0 fake UserPrompts)"
    );
    assert!(
        store_p1_new
            .search_daemon_messages_scoped("r8_p1_unique_token", Some("ag_r8_p1"), 10)
            .expect("fts")
            .is_empty(),
        "FTS MUST stay empty (0 fake UserPrompts)"
    );
    dummy_p1_new.abort();

    // --- 2. R8-01 Path 2: Same orchestrator (no restart), channel closed after Phase A AND
    // cancel DELETE fails -> clear fault, attach new driver, retry -> old=0, new=1, queue=0,
    // timeline=1, FTS=1, returns Ok! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r8_p2",
                AgentStatus::Running {
                    turn_id: "t_p2_cur".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r8_p2");
    store
        .enqueue_agent_prompt(
            "ag_r8_p2",
            "q_r8_p2",
            "r8_p2_unique_token",
            "r8_p2_unique_token",
            &[],
        )
        .expect("enq q_r8_p2");
    let (tx_p2_old, rx_p2_old) = mpsc::channel(8);
    let gen_p2_old = orch.bump_generation("ag_r8_p2").await;
    let dummy_p2_old = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r8_p2".into(),
        LiveAgentEntry {
            generation: gen_p2_old,
            cmd_tx: tx_p2_old,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_p2_old.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    let barrier_p2 = Arc::new(tokio::sync::Barrier::new(2));
    *orch.protective_flush_post_persist_barrier.write().await = Some(Arc::clone(&barrier_p2));
    let orch_p2 = Arc::clone(&orch);
    let task_p2 = tokio::spawn(async move {
        orch_p2
            .flush_queued_user_prompt_now_with_policy("ag_r8_p2", "q_r8_p2", true)
            .await
    });
    barrier_p2.wait().await;
    // Close old receiver AND block DELETE on `pending_prompt_dispatches`!
    drop(rx_p2_old);
    {
        let fs = OrbitStore::open(&db_path).expect("fs p2");
        fs.execute_raw_sql_batch(
            "CREATE TRIGGER r8_p2_block_delete BEFORE DELETE ON pending_prompt_dispatches
                 WHEN OLD.agent_id = 'ag_r8_p2'
                 BEGIN
                     SELECT RAISE(ABORT, 'injected cancel delete failure');
                 END;",
        )
        .expect("install p2 delete fault");
    }
    barrier_p2.wait().await;
    let err_p2 = task_p2
        .await
        .expect("join p2")
        .expect_err("closed channel must fail first flush");
    assert!(err_p2.to_string().contains("channel closed"));
    *orch.protective_flush_post_persist_barrier.write().await = None;
    dummy_p2_old.abort();

    // Clear DELETE fault, attach new driver, retry on SAME orchestrator -> sends ONCE!
    {
        let cs = OrbitStore::open(&db_path).expect("cs p2");
        cs.execute_raw_sql_batch("DROP TRIGGER r8_p2_block_delete;")
            .expect("drop p2 trigger");
    }
    let (tx_p2_new, mut rx_p2_new, _mock_p2_new) = spawn_acking_mock_driver(8);
    let gen_p2_new = orch.bump_generation("ag_r8_p2").await;
    let dummy_p2_new = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r8_p2".into(),
        LiveAgentEntry {
            generation: gen_p2_new,
            cmd_tx: tx_p2_new,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_p2_new.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch.flush_queued_user_prompt_now_with_policy("ag_r8_p2", "q_r8_p2", true)
        .await
        .expect("R8-01 Path 2 retry on same orchestrator MUST succeed and deliver to new driver");
    match rx_p2_new.try_recv() {
        Ok(DriverCommand::SendPrompt { message_id, .. }) => {
            assert_eq!(message_id.as_deref(), Some("u_q_q_r8_p2"));
        }
        other => panic!("expected 1 SendPrompt with message_id on new driver, got {other:?}"),
    }
    assert!(rx_p2_new.try_recv().is_err());
    assert_eq!(
        store
            .fetch_timeline_since("ag_r8_p2", 0, 10)
            .expect("tl")
            .0
            .len(),
        1
    );
    assert_eq!(
        store
            .search_daemon_messages_scoped("r8_p2_unique_token", Some("ag_r8_p2"), 10)
            .expect("fts")
            .len(),
        1
    );
    assert!(
        store
            .get_agent("ag_r8_p2")
            .expect("ag")
            .expect("ag")
            .queued_prompts
            .is_empty()
    );
    dummy_p2_new.abort();

    // --- 3. R8-01 Path 3: Normal Phase-C-only fault -> `'delivered'` persisted -> restart
    // orchestrator -> retry -> old=1, new=0, timeline=1 with exact original turn_id, Ok! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r8_p3",
                AgentStatus::Running {
                    turn_id: "t_p3_cur".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r8_p3");
    store
        .enqueue_agent_prompt("ag_r8_p3", "q_r8_p3", "r8_p3 prompt", "r8_p3 prompt", &[])
        .expect("enq q_r8_p3");
    let (tx_p3_old, mut rx_p3_old, _mock_p3_old) = spawn_acking_mock_driver(8);
    let gen_p3_old = orch.bump_generation("ag_r8_p3").await;
    let dummy_p3_old = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r8_p3".into(),
        LiveAgentEntry {
            generation: gen_p3_old,
            cmd_tx: tx_p3_old,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_p3_old.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    {
        let fs = OrbitStore::open(&db_path).expect("fs p3");
        fs.execute_raw_sql_batch(
            "CREATE TRIGGER r8_p3_commit_fault AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r8_p3' AND NEW.event_type = 'user_prompt'
                 BEGIN
                     INSERT INTO r8_fk_child(parent_id) VALUES (999999);
                 END;",
        )
        .expect("install p3 trigger");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r8_p3", "q_r8_p3", true)
        .await
        .expect_err("Phase C fault");
    let p3_orig_tid = match rx_p3_old.try_recv() {
        Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
        other => panic!("expected SendPrompt on p3 old driver, got {other:?}"),
    };
    assert_eq!(
        store
            .get_pending_prompt_dispatch("ag_r8_p3", "u_q_q_r8_p3")
            .expect("get")
            .expect("row")
            .state,
        "delivered"
    );
    dummy_p3_old.abort();
    {
        let cs = OrbitStore::open(&db_path).expect("cs p3");
        cs.execute_raw_sql_batch("DROP TRIGGER r8_p3_commit_fault;")
            .expect("drop p3 trigger");
    }
    let store_p3_new = Arc::new(OrbitStore::open(&db_path).expect("reopen p3"));
    let orch_p3_new = AgentOrchestrator::new(
        home_dir.clone(),
        "host_test".into(),
        "tok_test".into(),
        Arc::new(RwLock::new(0u16)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store_p3_new),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(home_dir.clone()),
    )
    .await;
    let (tx_p3_new, mut rx_p3_new) = mpsc::channel(8);
    let gen_p3_new = orch_p3_new.bump_generation("ag_r8_p3").await;
    let dummy_p3_new = tokio::spawn(async {});
    orch_p3_new.live_agents.write().await.insert(
        "ag_r8_p3".into(),
        LiveAgentEntry {
            generation: gen_p3_new,
            cmd_tx: tx_p3_new,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_p3_new.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch_p3_new
        .flush_queued_user_prompt_now_with_policy("ag_r8_p3", "q_r8_p3", true)
        .await
        .expect("delivered row after restart must finalize cleanly");
    assert!(rx_p3_new.try_recv().is_err(), "0 duplicate sends");
    let (evs_p3, _) = store_p3_new
        .fetch_timeline_since("ag_r8_p3", 0, 10)
        .expect("tl p3");
    assert_eq!(evs_p3.len(), 1);
    assert_eq!(evs_p3[0].turn_id.as_deref(), Some(p3_orig_tid.as_str()));
    assert!(
        store_p3_new
            .get_agent("ag_r8_p3")
            .expect("ag")
            .expect("ag")
            .queued_prompts
            .is_empty()
    );
    dummy_p3_new.abort();

    // --- 4. N8-01: Legacy dev-build `'pending'` and `'dispatched'` rows in SQLite ->
    // restart recovery MUST treat both as uncertain (0 new sends, 0 fake UserPrompts, queue=1)! ---
    for (aid, qid, legacy_state) in [
        ("ag_n8_pending", "q_n8_p", "pending"),
        ("ag_n8_dispatched", "q_n8_d", "dispatched"),
    ] {
        store
            .upsert_agent(
                &mk_agent(
                    aid,
                    AgentStatus::Running {
                        turn_id: "t_n8_cur".into(),
                    },
                ),
                None,
            )
            .expect("upsert n8");
        store
            .enqueue_agent_prompt(aid, qid, "legacy prompt", "legacy prompt", &[])
            .expect("enq n8");
        let raw_sql = format!(
            "INSERT INTO pending_prompt_dispatches
                 (agent_id, message_id, queue_id, turn_id, visible_text, badges_json, tree_oid, state, created_at)
                 VALUES ('{aid}', 'u_q_{qid}', '{qid}', 'turn_legacy_{qid}', 'legacy prompt', '[]', NULL, '{legacy_state}', '2026-01-01T00:00:00Z');"
        );
        store
            .execute_raw_sql_batch(&raw_sql)
            .expect("seed legacy row");
        let (tx_n8, mut rx_n8) = mpsc::channel(8);
        let gen_n8 = orch_p3_new.bump_generation(aid).await;
        let dummy_n8 = tokio::spawn(async {});
        orch_p3_new.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: gen_n8,
                cmd_tx: tx_n8,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: dummy_n8.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        let err_n8 = orch_p3_new
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("legacy unverified row must return uncertain error (N8-01)");
        assert!(err_n8.to_string().contains("uncertain"));
        assert!(rx_n8.try_recv().is_err(), "legacy row must trigger 0 sends");
        assert!(
            store_p3_new
                .fetch_timeline_since(aid, 0, 10)
                .expect("tl")
                .0
                .is_empty()
        );
        assert_eq!(
            store_p3_new
                .get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .len(),
            1
        );
        dummy_n8.abort();
    }

    // --- 5. R8-02 (Daemon half): Turn A delayed commit (seq 3, 4) after Turn B (seq 1, 2)
    // -> subsequent live Turn B reply (`b-later-final`, seq 5) MUST persist with Turn B's
    // `turn_id` (NOT `None` and NOT Turn A's `turn_id`)! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r8_02",
                AgentStatus::Running {
                    turn_id: "t_r8_02_init".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r8_02");
    store
        .enqueue_agent_prompt("ag_r8_02", "q_r8_a", "Prompt A", "Prompt A", &[])
        .expect("enq A");
    let (tx_02, mut rx_02, _mock_r8_02) = spawn_acking_mock_driver(8);
    let gen_02 = orch.bump_generation("ag_r8_02").await;
    let dummy_02 = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r8_02".into(),
        LiveAgentEntry {
            generation: gen_02,
            cmd_tx: tx_02,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_02.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    {
        let fs = OrbitStore::open(&db_path).expect("fs r8_02");
        fs.execute_raw_sql_batch(
            "CREATE TRIGGER r8_02_fault_a AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r8_02' AND NEW.event_type = 'user_prompt'
                   AND NEW.payload_json LIKE '%u_q_q_r8_a%'
                 BEGIN
                     INSERT INTO r8_fk_child(parent_id) VALUES (999999);
                 END;",
        )
        .expect("install r8_02 trigger");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r8_02", "q_r8_a", true)
        .await
        .expect_err("Turn A Phase C must fail");
    let tid_a = match rx_02.try_recv() {
        Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
        other => panic!("expected SendPrompt A, got {other:?}"),
    };
    // Turn A's first reply arrives while A is unfinalized -> buffered under `tid_a`.
    orch.ingest_driver_event(
        "ag_r8_02",
        gen_02,
        DriverEvent::AssistantText {
            item_id: "asst_old_a".into(),
            text: "old-reply".into(),
            streaming: false,
        },
    )
    .await;
    // Turn B ordinary send succeeds -> seq 1 (`tid_b`).
    orch.send_prompt_with_options(
        "ag_r8_02",
        "Prompt B".into(),
        Some("Prompt B".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("u_r8_b".into()),
    )
    .await
    .expect("Turn B must commit");
    let tid_b = match rx_02.try_recv() {
        Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
        other => panic!("expected SendPrompt B, got {other:?}"),
    };
    assert_ne!(tid_a, tid_b);
    // Turn B's first reply commits immediately -> seq 2 (`tid_b`).
    orch.ingest_driver_event(
        "ag_r8_02",
        gen_02,
        DriverEvent::AssistantText {
            item_id: "asst_new_b1".into(),
            text: "new-reply".into(),
            streaming: false,
        },
    )
    .await;
    // Clear fault and delete A -> commits Prompt A (seq 3, `tid_a`) + drains `old-reply` (seq 4, `tid_a`).
    {
        let cs = OrbitStore::open(&db_path).expect("cs r8_02");
        cs.execute_raw_sql_batch("DROP TRIGGER r8_02_fault_a;")
            .expect("drop r8_02 trigger");
    }
    orch.remove_queued_user_prompt("ag_r8_02", "q_r8_a")
        .await
        .expect("delete A must finalize A and drain old-reply");
    // Now running Turn B emits its next live reply -> seq 5 MUST carry `tid_b`!
    orch.ingest_driver_event(
        "ag_r8_02",
        gen_02,
        DriverEvent::AssistantText {
            item_id: "asst_new_b2".into(),
            text: "b-later-final".into(),
            streaming: false,
        },
    )
    .await;
    let (evs_02, _) = store
        .fetch_timeline_since("ag_r8_02", 0, 20)
        .expect("timeline r8_02");
    assert_eq!(evs_02.len(), 5, "expected 5 events, got {evs_02:?}");
    assert_eq!(evs_02[0].turn_id.as_deref(), Some(tid_b.as_str()));
    assert_eq!(evs_02[1].turn_id.as_deref(), Some(tid_b.as_str()));
    assert_eq!(evs_02[2].turn_id.as_deref(), Some(tid_a.as_str()));
    assert_eq!(evs_02[3].turn_id.as_deref(), Some(tid_a.as_str()));
    assert_eq!(
        evs_02[4].turn_id.as_deref(),
        Some(tid_b.as_str()),
        "b-later-final (seq 5) MUST persist with Turn B's turn_id (R8-02)"
    );
    dummy_02.abort();

    // --- 6. R8-03: 4,097 distinct `item_id`s of `AssistantText(streaming=false)` during
    // Phase C fault MUST NOT drop #4,097: spills overflow FIFO to disk and replays all 4,097
    // in strict order after `UserPrompt` (`seq=1..=4098`), then deletes spill file! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r8_03",
                AgentStatus::Running {
                    turn_id: "t_r8_03_cur".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r8_03");
    store
        .enqueue_agent_prompt("ag_r8_03", "q_r8_03", "spill prompt", "spill prompt", &[])
        .expect("enq q_r8_03");
    let (tx_03, mut rx_03, _mock_r8_03) = spawn_acking_mock_driver(8);
    let gen_03 = orch.bump_generation("ag_r8_03").await;
    let dummy_03 = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r8_03".into(),
        LiveAgentEntry {
            generation: gen_03,
            cmd_tx: tx_03,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_03.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    {
        let fs = OrbitStore::open(&db_path).expect("fs r8_03");
        fs.execute_raw_sql_batch(
            "CREATE TRIGGER r8_03_fault AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r8_03' AND NEW.event_type = 'user_prompt'
                 BEGIN
                     INSERT INTO r8_fk_child(parent_id) VALUES (999999);
                 END;",
        )
        .expect("install r8_03 trigger");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r8_03", "q_r8_03", true)
        .await
        .expect_err("r8_03 Phase C must fail");
    let tid_03 = match rx_03.try_recv() {
        Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
        other => panic!("expected SendPrompt r8_03, got {other:?}"),
    };
    for i in 1..=4097usize {
        orch.ingest_driver_event(
            "ag_r8_03",
            gen_03,
            DriverEvent::AssistantText {
                item_id: format!("final_{i}"),
                text: format!("body-{i}"),
                streaming: false,
            },
        )
        .await;
    }
    let spill_file_before = {
        let tracker = orch.unfinalized_prompts.read().await;
        let buf = tracker
            .buffered_events
            .get(&("ag_r8_03".to_string(), tid_03.clone()))
            .expect("turn buffer present");
        assert_eq!(buf.in_memory_len(), 0);
        assert_eq!(buf.spilled_count, 4097);
        assert_eq!(buf.len(), 4097);
        let p = buf.spill_path.clone().expect("spill file created");
        assert!(p.exists(), "spill file must exist on disk");
        p
    };
    {
        let cs = OrbitStore::open(&db_path).expect("cs r8_03");
        cs.execute_raw_sql_batch("DROP TRIGGER r8_03_fault;")
            .expect("drop r8_03 trigger");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r8_03", "q_r8_03", true)
        .await
        .expect("r8_03 retry must replay all 4097 events");
    assert!(
        !spill_file_before.exists(),
        "spill file MUST be deleted after replay (R8-03)"
    );
    let (evs_03, _) = store
        .fetch_timeline_since("ag_r8_03", 0, 5000)
        .expect("timeline r8_03");
    assert_eq!(
        evs_03.len(),
        4098,
        "expected UserPrompt + all 4097 terminal AssistantMessages (0 dropped)"
    );
    assert!(matches!(
        &evs_03[0].payload,
        TimelinePayload::UserPrompt { message_id, .. } if message_id == "u_q_q_r8_03"
    ));
    assert_eq!(evs_03[0].turn_id.as_deref(), Some(tid_03.as_str()));
    assert!(matches!(
        &evs_03[1].payload,
        TimelinePayload::AssistantMessage { item_id, text, streaming: false }
            if item_id == "final_1" && text == "body-1"
    ));
    assert!(matches!(
        &evs_03[4096].payload,
        TimelinePayload::AssistantMessage { item_id, text, streaming: false }
            if item_id == "final_4096" && text == "body-4096"
    ));
    assert!(matches!(
        &evs_03[4097].payload,
        TimelinePayload::AssistantMessage { item_id, text, streaming: false }
            if item_id == "final_4097" && text == "body-4097"
    ));
    assert_eq!(evs_03[4097].turn_id.as_deref(), Some(tid_03.as_str()));
    assert!(evs_03[0].seq < evs_03[1].seq && evs_03[4096].seq < evs_03[4097].seq);
    dummy_03.abort();

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn r9_01_r9_03_r9_04_delivery_receipt_spill_backpressure_and_durable_replay() {
    let (home_dir, store, orch) = test_orchestrator("r9_01_03_04").await;
    let db_path = home_dir.join("orbit.db");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r9".into(),
            title: "R9 WS".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");

    let mk_agent = |id: &str, status: AgentStatus| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_r9".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        title: format!("Agent {id}"),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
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
    };

    {
        let fs = OrbitStore::open(&db_path).expect("open fs r9");
        fs.execute_raw_sql_batch(
            "CREATE TABLE r9_fk_parent (id INTEGER PRIMARY KEY);
                 CREATE TABLE r9_fk_child (
                     parent_id INTEGER NOT NULL REFERENCES r9_fk_parent(id) DEFERRABLE INITIALLY DEFERRED
                 );",
        )
        .expect("create r9 fk tables");
    }

    // --- 1. R9-01 (Protective flush): Receiver drops AFTER `!cmd_tx.is_closed()` check (while
    // task is blocked on `unfinalized_prompts.write()`) -> `permit.send` drops the command
    // without receiver acknowledgment -> MUST return `Err`, persist 0 `UserPrompt`/FTS, keep
    // queue item intact, and NEVER fabricate delivery! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r9_01_q",
                AgentStatus::Running {
                    turn_id: "t_r9_01_cur".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r9_01_q");
    store
        .enqueue_agent_prompt(
            "ag_r9_01_q",
            "q_r9_01",
            "r9_01_protected_token",
            "r9_01_protected_token",
            &[],
        )
        .expect("enq q_r9_01");
    let (tx_01_dead, rx_01_dead) = mpsc::channel::<DriverCommand>(8);
    let gen_01_dead = orch.bump_generation("ag_r9_01_q").await;
    let dummy_01_dead = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r9_01_q".into(),
        LiveAgentEntry {
            generation: gen_01_dead,
            cmd_tx: tx_01_dead,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_01_dead.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    let barrier_r9 = Arc::new(tokio::sync::Barrier::new(2));
    *orch.protective_flush_post_persist_barrier.write().await = Some(Arc::clone(&barrier_r9));
    let orch_r9_q = Arc::clone(&orch);
    let task_r9_q = tokio::spawn(async move {
        orch_r9_q
            .flush_queued_user_prompt_now_with_policy("ag_r9_01_q", "q_r9_01", true)
            .await
    });
    barrier_r9.wait().await;
    // Acquire `unfinalized_prompts.write()` BEFORE releasing the barrier so protective flush
    // passes `!cmd_tx.is_closed()` and parks right at `unfinalized_prompts.write()`!
    let tracker_hold = orch.unfinalized_prompts.write().await;
    barrier_r9.wait().await;
    tokio::time::sleep(Duration::from_millis(25)).await;
    // Now drop the receiver AFTER `!cmd_tx.is_closed()` already passed!
    drop(rx_01_dead);
    drop(tracker_hold);
    let err_r9_q = task_r9_q
        .await
        .expect("join r9_01_q")
        .expect_err("receiver exit after !is_closed() MUST fail protective flush (R9-01)");
    assert!(
        err_r9_q.to_string().contains("acknowledgment")
            || err_r9_q.to_string().contains("channel closed"),
        "unexpected R9-01 protective error: {err_r9_q}"
    );
    *orch.protective_flush_post_persist_barrier.write().await = None;
    dummy_01_dead.abort();
    assert!(
        store
            .fetch_timeline_since("ag_r9_01_q", 0, 10)
            .expect("tl")
            .0
            .is_empty(),
        "R9-01 failed protective flush must persist 0 UserPrompt rows"
    );
    assert!(
        store
            .search_daemon_messages_scoped("r9_01_protected_token", Some("ag_r9_01_q"), 10)
            .expect("fts")
            .is_empty(),
        "R9-01 failed protective flush must persist 0 FTS rows"
    );
    assert_eq!(
        store
            .get_agent("ag_r9_01_q")
            .expect("ag")
            .expect("ag")
            .queued_prompts
            .len(),
        1,
        "R9-01 failed protective flush must preserve queue item"
    );
    assert!(
        store
            .get_pending_prompt_dispatch("ag_r9_01_q", "u_q_q_r9_01")
            .expect("pending")
            .is_none(),
        "R9-01 canceled unacked dispatch must delete prepared row"
    );
    assert!(
        orch.unfinalized_prompts
            .read()
            .await
            .awaiting_ack
            .is_empty()
    );
    assert!(orch.unfinalized_prompts.read().await.sent.is_empty());

    // Now install a live acking driver and retry -> delivers ONCE (old=0, new=1), commits 1
    // UserPrompt, clears queue!
    let (tx_01_live, mut rx_01_live, _mock_01_live) = spawn_acking_mock_driver(8);
    let gen_01_live = orch.bump_generation("ag_r9_01_q").await;
    let dummy_01_live = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r9_01_q".into(),
        LiveAgentEntry {
            generation: gen_01_live,
            cmd_tx: tx_01_live,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_01_live.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch.flush_queued_user_prompt_now_with_policy("ag_r9_01_q", "q_r9_01", true)
        .await
        .expect("retry on live acking driver must succeed");
    assert!(matches!(
        rx_01_live.try_recv(),
        Ok(DriverCommand::SendPrompt { message_id, .. }) if message_id.as_deref() == Some("u_q_q_r9_01")
    ));
    assert!(rx_01_live.try_recv().is_err());
    assert_eq!(
        store
            .fetch_timeline_since("ag_r9_01_q", 0, 10)
            .expect("tl")
            .0
            .len(),
        1
    );
    assert!(
        store
            .get_agent("ag_r9_01_q")
            .expect("ag")
            .expect("ag")
            .queued_prompts
            .is_empty()
    );
    dummy_01_live.abort();

    // --- 1b. R9-01 (Ordinary `send_prompt_with_options`): Command enqueued via `permit.send`
    // into channel whose receiver exits WITHOUT reading/acknowledging -> MUST return `Err`,
    // persist 0 `UserPrompt`/FTS, and retry on live acking driver delivers ONCE! ---
    store
        .upsert_agent(&mk_agent("ag_r9_01_s", AgentStatus::Idle), None)
        .expect("upsert ag_r9_01_s");
    let (tx_01s_unacked, rx_01s_unacked) = mpsc::channel::<DriverCommand>(8);
    let tx_01s_watch = tx_01s_unacked.clone();
    let gen_01s_unacked = orch.bump_generation("ag_r9_01_s").await;
    let dummy_01s_unacked = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r9_01_s".into(),
        LiveAgentEntry {
            generation: gen_01s_unacked,
            cmd_tx: tx_01s_unacked,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_01s_unacked.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    // Deterministic sync (N11-01): wait until `begin_awaiting_ack` + `permit.send` have
    // actually placed `SendPrompt` in the bounded channel before dropping `rx_01s_unacked`
    // (simulating driver exit before dequeuing with zero fixed-sleep flakiness).
    let orch_drop = Arc::clone(&orch);
    let dropper = tokio::spawn(async move {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        loop {
            let in_awaiting = orch_drop
                .unfinalized_prompts
                .read()
                .await
                .awaiting_ack
                .contains_key(&("ag_r9_01_s".to_string(), "u_r9_01_ord".to_string()));
            if in_awaiting && tx_01s_watch.capacity() < 8 {
                break;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "timed out waiting for SendPrompt to enqueue into channel"
            );
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
        drop(rx_01s_unacked);
    });
    let err_r9_s = orch
        .send_prompt_with_options(
            "ag_r9_01_s",
            "r9_01_ordinary_token".into(),
            Some("r9_01_ordinary_token".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("u_r9_01_ord".into()),
        )
        .await
        .expect_err("unacked dropped SendPrompt MUST fail ordinary send_prompt (R9-01)");
    dropper.await.expect("dropper join");
    assert!(
        err_r9_s.to_string().contains("acknowledgment"),
        "expected receipt error, got: {err_r9_s}"
    );
    assert!(
        store
            .fetch_timeline_since("ag_r9_01_s", 0, 10)
            .expect("tl")
            .0
            .is_empty()
    );
    assert!(
        store
            .search_daemon_messages_scoped("r9_01_ordinary_token", Some("ag_r9_01_s"), 10)
            .expect("fts")
            .is_empty()
    );
    dummy_01s_unacked.abort();

    // Retry ordinary send on a live acking driver -> delivers ONCE and commits 1 UserPrompt!
    let (tx_01s_live, mut rx_01s_live, _mock_01s_live) = spawn_acking_mock_driver(8);
    let gen_01s_live = orch.bump_generation("ag_r9_01_s").await;
    let dummy_01s_live = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r9_01_s".into(),
        LiveAgentEntry {
            generation: gen_01s_live,
            cmd_tx: tx_01s_live,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_01s_live.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch.send_prompt_with_options(
        "ag_r9_01_s",
        "r9_01_ordinary_token".into(),
        Some("r9_01_ordinary_token".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("u_r9_01_ord".into()),
    )
    .await
    .expect("ordinary retry on live acking driver must succeed");
    assert!(matches!(
        rx_01s_live.try_recv(),
        Ok(DriverCommand::SendPrompt { message_id, .. }) if message_id.as_deref() == Some("u_r9_01_ord")
    ));
    assert!(rx_01s_live.try_recv().is_err());
    assert_eq!(
        store
            .fetch_timeline_since("ag_r9_01_s", 0, 10)
            .expect("tl")
            .0
            .len(),
        1
    );
    dummy_01s_live.abort();

    // --- 2. R9-03: Spill append temporarily fails after #4,097 -> `4,098..=4,102` queue in
    // bounded `pending_spill` (`in_memory_len() <= 4096`) -> spill recovers -> `4,103..=4,105`
    // flush `pending_spill` head-first -> all 4,105 commit in strict monotonic order
    // `body-1..body-4105` (`4097` strictly before `4098..4102`)! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r9_03",
                AgentStatus::Running {
                    turn_id: "t_r9_03_cur".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r9_03");
    store
        .enqueue_agent_prompt("ag_r9_03", "q_r9_03", "r9_03 prompt", "r9_03 prompt", &[])
        .expect("enq q_r9_03");
    let (tx_03, mut rx_03, _mock_03) = spawn_acking_mock_driver(8);
    let gen_03 = orch.bump_generation("ag_r9_03").await;
    let dummy_03 = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r9_03".into(),
        LiveAgentEntry {
            generation: gen_03,
            cmd_tx: tx_03,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_03.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    {
        let fs = OrbitStore::open(&db_path).expect("fs r9_03");
        fs.execute_raw_sql_batch(
            "CREATE TRIGGER r9_03_fault AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r9_03' AND NEW.event_type = 'user_prompt'
                 BEGIN
                     INSERT INTO r9_fk_child(parent_id) VALUES (999999);
                 END;",
        )
        .expect("install r9_03 trigger");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r9_03", "q_r9_03", true)
        .await
        .expect_err("r9_03 Phase C must fail");
    let tid_03 = match rx_03.try_recv() {
        Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
        other => panic!("expected SendPrompt r9_03, got {other:?}"),
    };
    for i in 1..=4097usize {
        orch.ingest_driver_event(
            "ag_r9_03",
            gen_03,
            DriverEvent::AssistantText {
                item_id: format!("r9_03_{i}"),
                text: format!("body-{i}"),
                streaming: false,
            },
        )
        .await;
    }
    let spill_03 = {
        let tracker = orch.unfinalized_prompts.read().await;
        let buf = tracker
            .buffered_events
            .get(&("ag_r9_03".to_string(), tid_03.clone()))
            .expect("buf r9_03");
        assert_eq!(buf.in_memory_len(), 0);
        assert_eq!(buf.spilled_count, 4097);
        buf.spill_path.clone().expect("spill_03 path")
    };
    // Cross-platform append failure fault: swap spill file aside and place a directory at
    // `spill_03` so `OpenOptions::new().append(true).open(&spill_03)` deterministically fails.
    let spill_03_bak = spill_03.with_extension("jsonl.bak");
    std::fs::rename(&spill_03, &spill_03_bak).expect("rename spill aside");
    std::fs::create_dir(&spill_03).expect("block spill path with dir");
    for i in 4098..=4102usize {
        orch.ingest_driver_event(
            "ag_r9_03",
            gen_03,
            DriverEvent::AssistantText {
                item_id: format!("r9_03_{i}"),
                text: format!("body-{i}"),
                streaming: false,
            },
        )
        .await;
    }
    {
        let tracker = orch.unfinalized_prompts.read().await;
        let buf = tracker
            .buffered_events
            .get(&("ag_r9_03".to_string(), tid_03.clone()))
            .expect("buf r9_03 mid");
        assert_eq!(buf.in_memory_len(), 5);
        assert!(buf.in_memory_len() <= UNFINALIZED_EVENT_BUF_MEM_CAP);
        assert_eq!(buf.pending_spill.len(), 5);
        assert_eq!(buf.spilled_count, 4097);
    }
    // Restore spill file and deliver 4,103..=4,105 -> drains `pending_spill` head-first!
    std::fs::remove_dir(&spill_03).expect("remove dir blocker");
    std::fs::rename(&spill_03_bak, &spill_03).expect("restore spill file");
    for i in 4103..=4105usize {
        orch.ingest_driver_event(
            "ag_r9_03",
            gen_03,
            DriverEvent::AssistantText {
                item_id: format!("r9_03_{i}"),
                text: format!("body-{i}"),
                streaming: false,
            },
        )
        .await;
    }
    {
        let tracker = orch.unfinalized_prompts.read().await;
        let buf = tracker
            .buffered_events
            .get(&("ag_r9_03".to_string(), tid_03.clone()))
            .expect("buf r9_03 after recovery");
        assert_eq!(buf.in_memory_len(), 0);
        assert!(buf.pending_spill.is_empty());
        assert_eq!(buf.spilled_count, 4105);
    }
    {
        let cs = OrbitStore::open(&db_path).expect("cs r9_03");
        cs.execute_raw_sql_batch("DROP TRIGGER r9_03_fault;")
            .expect("drop r9_03 trigger");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r9_03", "q_r9_03", true)
        .await
        .expect("r9_03 replay must succeed");
    assert!(!spill_03.exists(), "r9_03 spill deleted after full commit");
    let (evs_r9_03, _) = store
        .fetch_timeline_since("ag_r9_03", 0, 5000)
        .expect("tl r9_03");
    assert_eq!(evs_r9_03.len(), 4106);
    assert!(matches!(
        &evs_r9_03[0].payload,
        TimelinePayload::UserPrompt { message_id, .. } if message_id == "u_q_q_r9_03"
    ));
    for i in 1..=4105usize {
        let expected_id = format!("r9_03_{i}");
        let expected_body = format!("body-{i}");
        assert!(
            matches!(
                &evs_r9_03[i].payload,
                TimelinePayload::AssistantMessage { item_id, text, streaming: false }
                    if item_id == &expected_id && text == &expected_body
            ),
            "strict monotonic order violated at index {i}: {:?}",
            evs_r9_03[i]
        );
        assert!(evs_r9_03[i - 1].seq < evs_r9_03[i].seq);
    }
    dummy_03.abort();

    // --- 3. R9-04 Counterexample ①: Single SQLite INSERT fails ONLY on `body-4099` during
    // spill replay -> MUST return `Err`, preserve JSONL + queue item + committed offset
    // (`4098`) -> after clearing fault, retry MUST succeed with 1 `UserPrompt` + ALL 4,105
    // `AssistantMessage`s (0 missing, 0 duplicates), delete JSONL, and clear queue! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r9_04_db",
                AgentStatus::Running {
                    turn_id: "t_r9_04_db_cur".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r9_04_db");
    store
        .enqueue_agent_prompt(
            "ag_r9_04_db",
            "q_r9_04_db",
            "r9_04 db prompt",
            "r9_04 db prompt",
            &[],
        )
        .expect("enq q_r9_04_db");
    let (tx_04db, mut rx_04db, _mock_04db) = spawn_acking_mock_driver(8);
    let gen_04db = orch.bump_generation("ag_r9_04_db").await;
    let dummy_04db = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r9_04_db".into(),
        LiveAgentEntry {
            generation: gen_04db,
            cmd_tx: tx_04db,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_04db.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    {
        let fs = OrbitStore::open(&db_path).expect("fs r9_04_db");
        fs.execute_raw_sql_batch(
            "CREATE TRIGGER r9_04_db_up_fault AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r9_04_db' AND NEW.event_type = 'user_prompt'
                 BEGIN
                     INSERT INTO r9_fk_child(parent_id) VALUES (999999);
                 END;",
        )
        .expect("install up fault");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r9_04_db", "q_r9_04_db", true)
        .await
        .expect_err("r9_04_db Phase C user_prompt fault");
    let tid_04db = match rx_04db.try_recv() {
        Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
        other => panic!("expected SendPrompt r9_04_db, got {other:?}"),
    };
    for i in 1..=4105usize {
        orch.ingest_driver_event(
            "ag_r9_04_db",
            gen_04db,
            DriverEvent::AssistantText {
                item_id: format!("r9_04db_{i}"),
                text: format!("body-{i}"),
                streaming: false,
            },
        )
        .await;
    }
    let spill_04db = {
        let tracker = orch.unfinalized_prompts.read().await;
        tracker
            .buffered_events
            .get(&("ag_r9_04_db".to_string(), tid_04db.clone()))
            .expect("buf 04db")
            .spill_path
            .clone()
            .expect("spill_04db")
    };
    // Swap fault: allow `UserPrompt` and `#1..=#4,098`, reject ONLY `body-4099`!
    {
        let fs = OrbitStore::open(&db_path).expect("fs 4099");
        fs.execute_raw_sql_batch(
            "DROP TRIGGER r9_04_db_up_fault;
                 CREATE TRIGGER r9_04_fail_4099 BEFORE INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r9_04_db' AND NEW.payload_json LIKE '%\"body-4099\"%'
                 BEGIN
                     SELECT RAISE(ABORT, 'injected SQLite error on body-4099');
                 END;",
        )
        .expect("swap to body-4099 trigger");
    }
    let err_4099 = orch
        .flush_queued_user_prompt_now_with_policy("ag_r9_04_db", "q_r9_04_db", true)
        .await
        .expect_err("SQLite error on body-4099 MUST fail flush (R9-04)");
    assert!(
        err_4099.to_string().contains("body-4099"),
        "expected body-4099 error, got: {err_4099}"
    );
    assert!(
        spill_04db.exists(),
        "spill JSONL MUST survive failed replay (R9-04)"
    );
    assert_eq!(
        store
            .get_agent("ag_r9_04_db")
            .expect("ag")
            .expect("ag")
            .queued_prompts
            .len(),
        1,
        "queue item MUST stay intact until full replay succeeds (R9-04)"
    );
    {
        let tracker = orch.unfinalized_prompts.read().await;
        let buf = tracker
            .buffered_events
            .get(&("ag_r9_04_db".to_string(), tid_04db.clone()))
            .expect("buf must remain intact after replay failure");
        assert_eq!(buf.replayed_up_to_seq, 4098);
        assert!(buf.spill_committed_byte_offset > 0);
    }
    // Clear trigger and retry -> resumes cleanly from #4,099 with 0 missing and 0 duplicates!
    {
        let cs = OrbitStore::open(&db_path).expect("cs 4099");
        cs.execute_raw_sql_batch("DROP TRIGGER r9_04_fail_4099;")
            .expect("drop 4099 trigger");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r9_04_db", "q_r9_04_db", true)
        .await
        .expect("retry after clearing body-4099 trigger must complete replay");
    assert!(rx_04db.try_recv().is_err(), "0 duplicate driver sends");
    assert!(
        !spill_04db.exists(),
        "spill JSONL MUST be deleted ONLY after full replay commits"
    );
    assert!(
        store
            .get_agent("ag_r9_04_db")
            .expect("ag")
            .expect("ag")
            .queued_prompts
            .is_empty()
    );
    let (evs_04db, _) = store
        .fetch_timeline_since("ag_r9_04_db", 0, 5000)
        .expect("tl 04db");
    assert_eq!(
        evs_04db.len(),
        4106,
        "must commit 1 UserPrompt + ALL 4,105 AssistantMessages (0 missing, 0 duplicates)"
    );
    for (i, ev) in evs_04db.iter().enumerate().skip(1) {
        let expected_id = format!("r9_04db_{i}");
        let expected_body = format!("body-{i}");
        assert!(
            matches!(
                &ev.payload,
                TimelinePayload::AssistantMessage { item_id, text, streaming: false }
                    if item_id == &expected_id && text == &expected_body
            ),
            "mismatch at index {i} after replay resume: {ev:?}"
        );
    }
    dummy_04db.abort();

    // --- 4. R9-04 Counterexample ②: Truncated/corrupt JSONL line #4,099 -> MUST return `Err`
    // (NEVER skip silently!), MUST preserve JSONL and queue item, and `remove_queued_user_prompt`
    // MUST also refuse to silently discard it! ---
    store
        .upsert_agent(
            &mk_agent(
                "ag_r9_04_trunc",
                AgentStatus::Running {
                    turn_id: "t_r9_04_tr_cur".into(),
                },
            ),
            None,
        )
        .expect("upsert ag_r9_04_trunc");
    store
        .enqueue_agent_prompt(
            "ag_r9_04_trunc",
            "q_r9_04_trunc",
            "r9_04 trunc prompt",
            "r9_04 trunc prompt",
            &[],
        )
        .expect("enq q_r9_04_trunc");
    let (tx_04tr, mut rx_04tr, _mock_04tr) = spawn_acking_mock_driver(8);
    let gen_04tr = orch.bump_generation("ag_r9_04_trunc").await;
    let dummy_04tr = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_r9_04_trunc".into(),
        LiveAgentEntry {
            generation: gen_04tr,
            cmd_tx: tx_04tr,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_04tr.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    {
        let fs = OrbitStore::open(&db_path).expect("fs r9_04_tr");
        fs.execute_raw_sql_batch(
            "CREATE TRIGGER r9_04_tr_up_fault AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r9_04_trunc' AND NEW.event_type = 'user_prompt'
                 BEGIN
                     INSERT INTO r9_fk_child(parent_id) VALUES (999999);
                 END;",
        )
        .expect("install tr fault");
    }
    orch.flush_queued_user_prompt_now_with_policy("ag_r9_04_trunc", "q_r9_04_trunc", true)
        .await
        .expect_err("r9_04_trunc Phase C user_prompt fault");
    let tid_04tr = match rx_04tr.try_recv() {
        Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
        other => panic!("expected SendPrompt r9_04_trunc, got {other:?}"),
    };
    for i in 1..=4105usize {
        orch.ingest_driver_event(
            "ag_r9_04_trunc",
            gen_04tr,
            DriverEvent::AssistantText {
                item_id: format!("r9_04tr_{i}"),
                text: format!("body-{i}"),
                streaming: false,
            },
        )
        .await;
    }
    let spill_04tr = {
        let tracker = orch.unfinalized_prompts.read().await;
        tracker
            .buffered_events
            .get(&("ag_r9_04_trunc".to_string(), tid_04tr.clone()))
            .expect("buf 04tr")
            .spill_path
            .clone()
            .expect("spill_04tr")
    };
    // Corrupt line #4,099 (0-based index 4098) by truncating its JSON mid-record!
    {
        let content = std::fs::read_to_string(&spill_04tr).expect("read spill_04tr");
        let mut lines: Vec<String> = content.lines().map(String::from).collect();
        assert_eq!(lines.len(), 4105);
        lines[4098].truncate(24);
        let mut corrupted = lines.join("\n");
        corrupted.push('\n');
        std::fs::write(&spill_04tr, corrupted).expect("write corrupted spill_04tr");
    }
    {
        let cs = OrbitStore::open(&db_path).expect("cs r9_04_tr");
        cs.execute_raw_sql_batch("DROP TRIGGER r9_04_tr_up_fault;")
            .expect("drop tr fault");
    }
    let err_trunc = orch
        .flush_queued_user_prompt_now_with_policy("ag_r9_04_trunc", "q_r9_04_trunc", true)
        .await
        .expect_err("truncated JSONL line #4,099 MUST fail flush (R9-04)");
    assert!(
        err_trunc.to_string().contains("corrupt/truncated"),
        "expected corrupt/truncated JSONL error, got: {err_trunc}"
    );
    assert!(
        spill_04tr.exists(),
        "corrupted JSONL MUST remain on disk for inspection/recovery (R9-04)"
    );
    assert_eq!(
        store
            .get_agent("ag_r9_04_trunc")
            .expect("ag")
            .expect("ag")
            .queued_prompts
            .len(),
        1,
        "queue item MUST stay intact when JSONL is corrupt (R9-04)"
    );
    orch.remove_queued_user_prompt("ag_r9_04_trunc", "q_r9_04_trunc")
        .await
        .expect_err("remove_queued_user_prompt MUST NOT silently drop corrupted spill buffer");
    assert!(spill_04tr.exists());
    assert_eq!(
        store
            .get_agent("ag_r9_04_trunc")
            .expect("ag")
            .expect("ag")
            .queued_prompts
            .len(),
        1
    );
    dummy_04tr.abort();

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn r10_01_r10_02_r10_03_r10_04_turn_isolation_manifest_integrity_restart_resume_and_c1_queue_safety()
 {
    let (home_dir, store, orch) = test_orchestrator("r10_01_02_03_04").await;
    let db_path = home_dir.join("orbit.db");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r10".into(),
            title: "R10 WS".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");

    let mk_agent = |id: &str, status: AgentStatus| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_r10".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        title: format!("Agent {id}"),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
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
    };

    {
        let fs = OrbitStore::open(&db_path).expect("open fs r10");
        fs.execute_raw_sql_batch(
            "CREATE TABLE r10_fk_parent (id INTEGER PRIMARY KEY);
                 CREATE TABLE r10_fk_child (
                     parent_id INTEGER NOT NULL REFERENCES r10_fk_parent(id) DEFERRABLE INITIALLY DEFERRED
                 );",
        )
        .expect("create r10 fk tables");
    }

    // --- 1a. R10-01 Path 1 (Protective flush + Ordinary send): A is acked & active, B sits
    // unread in channel -> A emits final assistant reply -> B later receives valid ack ->
    // A's reply MUST persist with A's turn_id (NEVER B's turn_id)! ---
    for (aid, use_protective) in [("ag_r10_1a_prot", true), ("ag_r10_1a_ord", false)] {
        store
            .upsert_agent(&mk_agent(aid, AgentStatus::Idle), None)
            .expect("upsert 1a");
        let (tx_a, mut rx_a, _mock_a) = spawn_acking_mock_driver(8);
        let gen_a = orch.bump_generation(aid).await;
        let dummy_a = tokio::spawn(async {});
        orch.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: gen_a,
                cmd_tx: tx_a,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: dummy_a.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        orch.send_prompt_with_options(
            aid,
            "Prompt A".into(),
            Some("Prompt A".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some(format!("u_{aid}_a")),
        )
        .await
        .expect("Prompt A commit");
        let tid_a = match rx_a.try_recv() {
            Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
            other => panic!("expected SendPrompt A, got {other:?}"),
        };

        // Swap live channel to a controlled manual receiver so B remains unread in channel!
        let (tx_ctrl, mut rx_ctrl) = mpsc::channel::<DriverCommand>(8);
        let gen_ctrl = orch.bump_generation(aid).await;
        let dummy_ctrl = tokio::spawn(async {});
        orch.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: gen_ctrl,
                cmd_tx: tx_ctrl,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: dummy_ctrl.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        let msg_id_b = if use_protective {
            store
                .enqueue_agent_prompt(aid, "q_b", "Prompt B", "Prompt B", &[])
                .expect("enq B");
            "u_q_q_b".to_string()
        } else {
            format!("u_{aid}_b")
        };
        let orch_b = Arc::clone(&orch);
        let aid_b = aid.to_string();
        let msg_b_clone = msg_id_b.clone();
        let task_b = tokio::spawn(async move {
            if use_protective {
                orch_b
                    .flush_queued_user_prompt_now_with_policy(&aid_b, "q_b", true)
                    .await
            } else {
                orch_b
                    .send_prompt_with_options(
                        &aid_b,
                        "Prompt B".into(),
                        Some("Prompt B".into()),
                        vec![],
                        ActiveTurnBehavior::Steer,
                        Some(msg_b_clone),
                    )
                    .await
            }
        });
        // Wait until B has placed its command in `rx_ctrl` and is awaiting ack.
        for _ in 0..100 {
            if orch
                .unfinalized_prompts
                .read()
                .await
                .awaiting_ack
                .contains_key(&(aid.to_string(), msg_id_b.clone()))
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert!(
            orch.unfinalized_prompts
                .read()
                .await
                .awaiting_ack
                .contains_key(&(aid.to_string(), msg_id_b.clone())),
            "B must be in awaiting_ack while unread in channel"
        );

        // While B is STILL unread in the channel, inject A's final assistant reply!
        orch.ingest_driver_event(
            aid,
            gen_ctrl,
            DriverEvent::AssistantText {
                item_id: "asst_a_final".into(),
                text: "A reply while B unread".into(),
                streaming: false,
            },
        )
        .await;

        // Now dequeue B from the channel and acknowledge it!
        let cmd_b = tokio::time::timeout(Duration::from_secs(2), rx_ctrl.recv())
            .await
            .expect("B cmd timeout")
            .expect("B cmd present");
        let tid_b = match &cmd_b {
            DriverCommand::SendPrompt { turn_id, .. } => turn_id.clone(),
            other => panic!("expected SendPrompt B, got {other:?}"),
        };
        assert_ne!(tid_a, tid_b);
        cmd_b.acknowledge_delivery();
        task_b
            .await
            .expect("join B")
            .expect("B must succeed after valid ack");

        let (evs, _) = store.fetch_timeline_since(aid, 0, 20).expect("tl 1a");
        let a_reply = evs
            .iter()
            .find(|ev| {
                matches!(
                    &ev.payload,
                    TimelinePayload::AssistantMessage { item_id, .. } if item_id == "asst_a_final"
                )
            })
            .expect("A final reply present in SQLite");
        assert_eq!(
            a_reply.turn_id.as_deref(),
            Some(tid_a.as_str()),
            "R10-01 ({aid}): A's final reply emitted while B sat unread MUST carry A's turn_id (not B's {tid_b})"
        );
        let b_prompt = evs
            .iter()
            .find(|ev| {
                matches!(
                    &ev.payload,
                    TimelinePayload::UserPrompt { message_id, .. } if message_id == &msg_id_b
                )
            })
            .expect("B UserPrompt present");
        assert_eq!(b_prompt.turn_id.as_deref(), Some(tid_b.as_str()));
        dummy_a.abort();
        dummy_ctrl.abort();
    }

    // --- 1b. R10-01 Path 2: B sits unread in channel -> A emits final reply -> receiver
    // closes without reading B -> B fails with Err, AND A's reply survives in SQLite under
    // A's turn_id (NEVER dropped when B aborts)! ---
    {
        let aid = "ag_r10_1b";
        store
            .upsert_agent(&mk_agent(aid, AgentStatus::Idle), None)
            .expect("upsert 1b");
        let (tx_a, mut rx_a, _mock_a) = spawn_acking_mock_driver(8);
        let gen_a = orch.bump_generation(aid).await;
        let dummy_a = tokio::spawn(async {});
        orch.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: gen_a,
                cmd_tx: tx_a,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: dummy_a.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        orch.send_prompt_with_options(
            aid,
            "Prompt A 1b".into(),
            Some("Prompt A 1b".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("u_1b_a".into()),
        )
        .await
        .expect("A 1b");
        let tid_a = match rx_a.try_recv() {
            Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
            other => panic!("expected SendPrompt A, got {other:?}"),
        };

        let (tx_ctrl, rx_ctrl) = mpsc::channel::<DriverCommand>(8);
        let gen_ctrl = orch.bump_generation(aid).await;
        let dummy_ctrl = tokio::spawn(async {});
        orch.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: gen_ctrl,
                cmd_tx: tx_ctrl,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: dummy_ctrl.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        store
            .enqueue_agent_prompt(aid, "q_1b_b", "Prompt B 1b", "Prompt B 1b", &[])
            .expect("enq B 1b");
        let orch_b = Arc::clone(&orch);
        let task_b = tokio::spawn(async move {
            orch_b
                .flush_queued_user_prompt_now_with_policy(aid, "q_1b_b", true)
                .await
        });
        for _ in 0..100 {
            if orch
                .unfinalized_prompts
                .read()
                .await
                .awaiting_ack
                .contains_key(&(aid.to_string(), "u_q_q_1b_b".to_string()))
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        // Inject A's final reply while B sits unread, then close B's receiver without reading!
        orch.ingest_driver_event(
            aid,
            gen_ctrl,
            DriverEvent::AssistantText {
                item_id: "asst_1b_a".into(),
                text: "A reply must survive B abort".into(),
                streaming: false,
            },
        )
        .await;
        drop(rx_ctrl);
        task_b
            .await
            .expect("join 1b")
            .expect_err("closed unread B MUST fail");
        let (evs, _) = store.fetch_timeline_since(aid, 0, 20).expect("tl 1b");
        let a_reply = evs
            .iter()
            .find(|ev| {
                matches!(
                    &ev.payload,
                    TimelinePayload::AssistantMessage { item_id, text, .. }
                        if item_id == "asst_1b_a" && text == "A reply must survive B abort"
                )
            })
            .expect("R10-01: A's final reply MUST NOT vanish when unread B aborts");
        assert_eq!(a_reply.turn_id.as_deref(), Some(tid_a.as_str()));
        assert_eq!(
            store
                .get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .len(),
            1
        );
        dummy_a.abort();
        dummy_ctrl.abort();
    }

    // --- 1c. R10-01 Path 3: A emits 2-option QuestionRequest while B sits unread in channel ->
    // QuestionRequest persists under A's turn_id (NOT B's) -> abort B wait, drop unread channel,
    // reconstruct BRAND-NEW orchestrator on SAME SQLite DB, retry B -> MUST return Err
    // (uncertain), old=0, new=0, queue=1, B UserPrompt=0, FTS=0! ---
    {
        let aid = "ag_r10_1c";
        store
            .upsert_agent(&mk_agent(aid, AgentStatus::Idle), None)
            .expect("upsert 1c");
        let (tx_a, mut rx_a, _mock_a) = spawn_acking_mock_driver(8);
        let gen_a = orch.bump_generation(aid).await;
        let dummy_a = tokio::spawn(async {});
        orch.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: gen_a,
                cmd_tx: tx_a,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: dummy_a.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        orch.send_prompt_with_options(
            aid,
            "Prompt A 1c".into(),
            Some("Prompt A 1c".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("u_1c_a".into()),
        )
        .await
        .expect("A 1c");
        let tid_a = match rx_a.try_recv() {
            Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
            other => panic!("expected SendPrompt A, got {other:?}"),
        };

        let (tx_ctrl, rx_ctrl) = mpsc::channel::<DriverCommand>(8);
        let gen_ctrl = orch.bump_generation(aid).await;
        let dummy_ctrl = tokio::spawn(async {});
        orch.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: gen_ctrl,
                cmd_tx: tx_ctrl,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: dummy_ctrl.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        store
            .enqueue_agent_prompt(aid, "q_1c_b", "r10_1c_unique_b_token", "B 1c", &[])
            .expect("enq B 1c");
        let orch_b = Arc::clone(&orch);
        let task_b = tokio::spawn(async move {
            orch_b
                .flush_queued_user_prompt_now_with_policy(aid, "q_1c_b", true)
                .await
        });
        for _ in 0..100 {
            if orch
                .unfinalized_prompts
                .read()
                .await
                .awaiting_ack
                .contains_key(&(aid.to_string(), "u_q_q_1c_b".to_string()))
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        // Inject A's 2-option QuestionRequest while B sits unread in `rx_ctrl`.
        orch.ingest_driver_event(
            aid,
            gen_ctrl,
            DriverEvent::QuestionRequest {
                request_id: "q_r10_1c_opts".into(),
                questions: vec![orbit_protocol::QuestionItem {
                    id: "opt_q1".into(),
                    header: Some("Choice".into()),
                    question: "Pick option".into(),
                    options: vec!["Option A".into(), "Option B".into()],
                    is_multi_select: false,
                }],
            },
        )
        .await;

        // Independent WAL reader checks QuestionRequest has A's turn_id and B is `'prepared'`.
        let wal = OrbitStore::open(&db_path).expect("wal 1c");
        let (wal_evs, _) = wal.fetch_timeline_since(aid, 0, 20).expect("wal tl");
        let q_ev = wal_evs
            .iter()
            .find(|ev| {
                matches!(
                    &ev.payload,
                    TimelinePayload::QuestionRequest { request_id, .. } if request_id == "q_r10_1c_opts"
                )
            })
            .expect("QuestionRequest persisted");
        assert_eq!(
            q_ev.turn_id.as_deref(),
            Some(tid_a.as_str()),
            "R10-01: QuestionRequest from A MUST carry A's turn_id (not unread B's turn_id)"
        );
        let pending_b = wal
            .get_pending_prompt_dispatch(aid, "u_q_q_1c_b")
            .expect("get pending b")
            .expect("prepared b row");
        assert_eq!(pending_b.state, "prepared");
        let tid_b_prepared = pending_b.turn_id.clone();

        // Cancel waiting B task & drop unread channel (old driver received 0).
        task_b.abort();
        let _ = task_b.await;
        drop(rx_ctrl);
        dummy_a.abort();
        dummy_ctrl.abort();

        // Even if a daemon-inferred timeline row somehow carried B's turn_id while state is
        // still `'prepared'`, strict restart recovery MUST NOT treat it as delivery proof!
        wal.append_timeline_event(
            aid,
            1,
            Some(&tid_b_prepared),
            TimelinePayload::Notice {
                level: "info".into(),
                message: "inferred event must not prove delivery".into(),
            },
        )
        .expect("seed notice with tid_b");

        let store_restarted = Arc::new(OrbitStore::open(&db_path).expect("reopen 1c"));
        let orch_restarted = AgentOrchestrator::new(
            home_dir.clone(),
            "host_test".into(),
            "tok_test".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            Arc::clone(&store_restarted),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(home_dir.clone()),
        )
        .await;
        let (tx_new, mut rx_new, _mock_new) = spawn_acking_mock_driver(8);
        let gen_new = orch_restarted.bump_generation(aid).await;
        let dummy_new = tokio::spawn(async {});
        orch_restarted.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: gen_new,
                cmd_tx: tx_new,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: dummy_new.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        let err_restart = orch_restarted
            .flush_queued_user_prompt_now_with_policy(aid, "q_1c_b", true)
            .await
            .expect_err(
                "R10-01: unverified prepared B after restart MUST return Err (never Ok on 0/0)",
            );
        assert!(err_restart.to_string().contains("uncertain"));
        assert!(rx_new.try_recv().is_err(), "new driver must receive 0");
        assert_eq!(
            store_restarted
                .get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .len(),
            1,
            "queue must stay 1"
        );
        let (evs_after, _) = store_restarted
            .fetch_timeline_since(aid, 0, 20)
            .expect("tl after");
        assert!(
            !evs_after.iter().any(|ev| matches!(
                &ev.payload,
                TimelinePayload::UserPrompt { message_id, .. } if message_id == "u_q_q_1c_b"
            )),
            "B must have 0 fabricated UserPrompts"
        );
        assert!(
            store_restarted
                .search_daemon_messages_scoped("r10_1c_unique_b_token", Some(aid), 10)
                .expect("fts")
                .is_empty(),
            "B must have 0 FTS hits"
        );
        dummy_new.abort();
    }

    // --- 2. R10-02 Subtest ① (Clean line-boundary truncation 4,098 / 4,105) AND
    //    R10-02 Subtest ② (Swapped complete lines 4,099 & 4,100) ---
    for (aid, qid, corrupt_swap) in [
        ("ag_r10_02_trunc", "q_r10_02_tr", false),
        ("ag_r10_02_swap", "q_r10_02_sw", true),
    ] {
        store
            .upsert_agent(
                &mk_agent(
                    aid,
                    AgentStatus::Running {
                        turn_id: format!("t_{aid}_cur"),
                    },
                ),
                None,
            )
            .expect("upsert r10_02");
        store
            .enqueue_agent_prompt(aid, qid, "r10_02 prompt", "r10_02 prompt", &[])
            .expect("enq r10_02");
        let (tx, mut rx, _mock) = spawn_acking_mock_driver(8);
        let agent_gen = orch.bump_generation(aid).await;
        let dummy = tokio::spawn(async {});
        orch.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: agent_gen,
                cmd_tx: tx,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: dummy.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        let trig_name = format!("trig_{aid}_up");
        {
            let fs = OrbitStore::open(&db_path).expect("fs r10_02");
            fs.execute_raw_sql_batch(&format!(
                "CREATE TRIGGER {trig_name} AFTER INSERT ON timeline_events
                     WHEN NEW.agent_id = '{aid}' AND NEW.event_type = 'user_prompt'
                     BEGIN
                         INSERT INTO r10_fk_child(parent_id) VALUES (999999);
                     END;"
            ))
            .expect("install r10_02 trigger");
        }
        orch.flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("Phase C1 fault");
        let tid = match rx.try_recv() {
            Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
            other => panic!("expected SendPrompt, got {other:?}"),
        };
        for i in 1..=4105usize {
            orch.ingest_driver_event(
                aid,
                agent_gen,
                DriverEvent::AssistantText {
                    item_id: format!("{aid}_{i}"),
                    text: format!("body-{i}"),
                    streaming: false,
                },
            )
            .await;
        }
        let (jsonl_path, manifest_path) = {
            let tracker = orch.unfinalized_prompts.read().await;
            let buf = tracker
                .buffered_events
                .get(&(aid.to_string(), tid.clone()))
                .expect("buf present");
            (
                buf.spill_path.clone().expect("jsonl path"),
                buf.manifest_path.clone().expect("manifest path"),
            )
        };
        assert!(jsonl_path.exists() && manifest_path.exists());
        let content = std::fs::read_to_string(&jsonl_path).expect("read jsonl");
        let mut lines: Vec<String> = content.lines().map(String::from).collect();
        assert_eq!(lines.len(), 4105);
        if corrupt_swap {
            // Swap complete valid lines #4,099 (idx 4098) and #4,100 (idx 4099).
            lines.swap(4098, 4099);
        } else {
            // Clean line-boundary truncation keeping only complete lines 1..=4,098 + '\n'.
            lines.truncate(4098);
        }
        let mut tampered = lines.join("\n");
        tampered.push('\n');
        std::fs::write(&jsonl_path, tampered).expect("write tampered jsonl");
        {
            let cs = OrbitStore::open(&db_path).expect("cs r10_02");
            cs.execute_raw_sql_batch(&format!("DROP TRIGGER {trig_name};"))
                .expect("drop r10_02 trigger");
        }
        let err = orch
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("R10-02 tampered JSONL MUST fail flush");
        if corrupt_swap {
            assert!(
                err.to_string().contains("out-of-order"),
                "expected out-of-order error, got: {err}"
            );
        } else {
            assert!(
                err.to_string().contains("clean line boundary")
                    || err.to_string().contains("truncated"),
                "expected clean line-boundary truncation error, got: {err}"
            );
        }
        assert!(
            jsonl_path.exists() && manifest_path.exists(),
            "R10-02 MUST preserve .jsonl and .manifest.json on integrity error"
        );
        assert_eq!(
            store
                .get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .len(),
            1,
            "R10-02 MUST preserve queue item on integrity error"
        );
        dummy.abort();
    }

    // --- 3. R10-03: body-4099 INSERT fails -> DROP old orchestrator (separate isolated DB!) ->
    // construct BRAND-NEW orchestrator on SAME SQLite DB -> retry SAME queue_id -> MUST return
    // Ok with 1 UserPrompt + ALL 4,105 AssistantMessages (0 missing, 0 duplicates), and clean
    // up .jsonl, .manifest.json, queue, pending_prompt_dispatches, and replay checkpoints! ---
    {
        let (dir_03, store_03, orch_old) = test_orchestrator("r10_03_restart").await;
        let db_03 = dir_03.join("orbit.db");
        let aid = "ag_r10_03";
        let qid = "q_r10_03";
        store_03
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_r10_03".into(),
                title: "R10-03 WS".into(),
                cwd: dir_03.to_string_lossy().to_string(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws 03");
        store_03
            .upsert_agent(
                &AgentSummary {
                    workspace_id: "ws_r10_03".into(),
                    cwd: dir_03.to_string_lossy().to_string(),
                    ..mk_agent(
                        aid,
                        AgentStatus::Running {
                            turn_id: "t_03_cur".into(),
                        },
                    )
                },
                None,
            )
            .expect("ag 03");
        store_03
            .enqueue_agent_prompt(aid, qid, "r10_03 prompt", "r10_03 prompt", &[])
            .expect("enq 03");
        let (tx_03, mut rx_03, _mock_03) = spawn_acking_mock_driver(8);
        let gen_03 = orch_old.bump_generation(aid).await;
        let dummy_03 = tokio::spawn(async {});
        orch_old.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: gen_03,
                cmd_tx: tx_03,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: dummy_03.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        {
            let fs = OrbitStore::open(&db_03).expect("fs 03");
            fs.execute_raw_sql_batch(
                "CREATE TABLE r10_03_fk_parent (id INTEGER PRIMARY KEY);
                     CREATE TABLE r10_03_fk_child (
                         parent_id INTEGER NOT NULL REFERENCES r10_03_fk_parent(id) DEFERRABLE INITIALLY DEFERRED
                     );
                     CREATE TRIGGER r10_03_up_fault AFTER INSERT ON timeline_events
                     WHEN NEW.agent_id = 'ag_r10_03' AND NEW.event_type = 'user_prompt'
                     BEGIN
                         INSERT INTO r10_03_fk_child(parent_id) VALUES (999999);
                     END;",
            )
            .expect("install 03 up fault");
        }
        orch_old
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("03 up fault");
        let tid_03 = match rx_03.try_recv() {
            Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
            other => panic!("expected SendPrompt 03, got {other:?}"),
        };
        for i in 1..=4105usize {
            orch_old
                .ingest_driver_event(
                    aid,
                    gen_03,
                    DriverEvent::AssistantText {
                        item_id: format!("r10_03_{i}"),
                        text: format!("body-{i}"),
                        streaming: false,
                    },
                )
                .await;
        }
        let (jsonl_03, manifest_03) = {
            let tracker = orch_old.unfinalized_prompts.read().await;
            let buf = tracker
                .buffered_events
                .get(&(aid.to_string(), tid_03.clone()))
                .expect("buf 03");
            (
                buf.spill_path.clone().expect("jsonl 03"),
                buf.manifest_path.clone().expect("manifest 03"),
            )
        };
        {
            let fs = OrbitStore::open(&db_03).expect("fs 03 4099");
            fs.execute_raw_sql_batch(
                "DROP TRIGGER r10_03_up_fault;
                     CREATE TRIGGER r10_03_fail_4099 BEFORE INSERT ON timeline_events
                     WHEN NEW.agent_id = 'ag_r10_03' AND NEW.payload_json LIKE '%\"body-4099\"%'
                     BEGIN
                         SELECT RAISE(ABORT, 'injected SQLite error on body-4099');
                     END;",
            )
            .expect("swap 4099 fault");
        }
        orch_old
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("body-4099 fault must fail first flush");
        {
            let cp = store_03
                .get_turn_replay_checkpoint(aid, "u_q_q_r10_03")
                .expect("cp")
                .expect("checkpoint persisted");
            assert_eq!(cp.committed_spill_count, 4098);
            assert!(cp.committed_byte_offset > 0);
        }
        // Clear fault AND DROP old orchestrator completely!
        {
            let cs = OrbitStore::open(&db_03).expect("cs 03");
            cs.execute_raw_sql_batch("DROP TRIGGER r10_03_fail_4099;")
                .expect("drop 4099 trigger");
        }
        dummy_03.abort();
        drop(orch_old);
        drop(store_03);
        assert!(
            jsonl_03.exists() && manifest_03.exists(),
            "R10-03: dropping old orchestrator MUST NOT delete unfinished spill .jsonl or .manifest.json"
        );

        // Reconstruct brand-new orchestrator on SAME SQLite database and retry original queue_id!
        let store_new = Arc::new(OrbitStore::open(&db_03).expect("reopen db_03"));
        let orch_new = AgentOrchestrator::new(
            dir_03.clone(),
            "host_test".into(),
            "tok_test".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            Arc::clone(&store_new),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(dir_03.clone()),
        )
        .await;
        orch_new
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect("R10-03: restarted orchestrator MUST seamlessly resume spill 4099..=4105");
        assert!(
            !jsonl_03.exists() && !manifest_03.exists(),
            "R10-03: .jsonl and .manifest.json MUST be deleted after full commit"
        );
        assert!(
            store_new
                .get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .is_empty(),
            "queue must be 0"
        );
        assert!(
            store_new
                .get_pending_prompt_dispatch(aid, "u_q_q_r10_03")
                .expect("pending")
                .is_none()
        );
        assert!(
            store_new
                .get_turn_replay_checkpoint(aid, "u_q_q_r10_03")
                .expect("cp")
                .is_none()
        );
        let (evs_new, _) = store_new
            .fetch_timeline_since(aid, 0, 5000)
            .expect("tl new");
        assert_eq!(
            evs_new.len(),
            4106,
            "R10-03: MUST have 1 UserPrompt + ALL 4,105 AssistantMessages (0 missing, 0 duplicates)"
        );
        for (i, ev) in evs_new.iter().enumerate().skip(1) {
            let expected_id = format!("r10_03_{i}");
            let expected_body = format!("body-{i}");
            assert!(
                matches!(
                    &ev.payload,
                    TimelinePayload::AssistantMessage { item_id, text, streaming: false }
                        if item_id == &expected_id && text == &expected_body
                ),
                "R10-03 mismatch at index {i}: {ev:?}"
            );
        }
        let _ = std::fs::remove_dir_all(&dir_03);
    }

    // --- 4. R10-04: Buffer is EMPTY right before C1 -> pause at pre-C1 barrier -> inject real
    // assistant reply + block ONLY assistant_message INSERT -> release -> flush returns Err,
    // UserPrompt committed = 1, AND queue item MUST STILL BE 1 -> drop fault & retry same
    // queue_id -> Ok, UserPrompt = 1, AssistantMessage = 1, queue = 0! ---
    {
        let aid = "ag_r10_04";
        let qid = "q_r10_04";
        store
            .upsert_agent(
                &mk_agent(
                    aid,
                    AgentStatus::Running {
                        turn_id: "t_10_04_cur".into(),
                    },
                ),
                None,
            )
            .expect("upsert r10_04");
        store
            .enqueue_agent_prompt(aid, qid, "r10_04 prompt", "r10_04 prompt", &[])
            .expect("enq r10_04");
        let (tx_04, mut rx_04, _mock_04) = spawn_acking_mock_driver(8);
        let gen_04 = orch.bump_generation(aid).await;
        let dummy_04 = tokio::spawn(async {});
        orch.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: gen_04,
                cmd_tx: tx_04,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: dummy_04.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        let pre_c1 = Arc::new(tokio::sync::Barrier::new(2));
        *orch.protective_flush_pre_c1_barrier.write().await = Some(Arc::clone(&pre_c1));
        let orch_04 = Arc::clone(&orch);
        let task_04 = tokio::spawn(async move {
            orch_04
                .flush_queued_user_prompt_now_with_policy(aid, qid, true)
                .await
        });
        // Wait until Phase B ack succeeded and task paused right before Phase C1!
        pre_c1.wait().await;
        let tid_04 = match rx_04.try_recv() {
            Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
            other => panic!("expected SendPrompt r10_04, got {other:?}"),
        };
        assert!(
            !orch
                .unfinalized_prompts
                .read()
                .await
                .buffered_events
                .contains_key(&(aid.to_string(), tid_04.clone())),
            "buffer starts empty right before C1"
        );
        // Deliver real assistant reply in the pre-C1 window -> enters turn buffer!
        orch.ingest_driver_event(
            aid,
            gen_04,
            DriverEvent::AssistantText {
                item_id: "r10_04_asst".into(),
                text: "r10_04_late_reply".into(),
                streaming: false,
            },
        )
        .await;
        assert!(
            orch.unfinalized_prompts
                .read()
                .await
                .buffered_events
                .contains_key(&(aid.to_string(), tid_04.clone())),
            "late assistant reply entered turn buffer"
        );
        // Fail ONLY assistant_message INSERT (allowing UserPrompt C1 to commit!).
        {
            let fs = OrbitStore::open(&db_path).expect("fs r10_04");
            fs.execute_raw_sql_batch(
                "CREATE TRIGGER r10_04_fail_asst BEFORE INSERT ON timeline_events
                     WHEN NEW.agent_id = 'ag_r10_04' AND NEW.event_type = 'assistant_message'
                     BEGIN
                         SELECT RAISE(ABORT, 'injected r10_04 assistant failure');
                     END;",
            )
            .expect("install r10_04 trigger");
        }
        pre_c1.wait().await;
        let err_04 = task_04
            .await
            .expect("join r10_04")
            .expect_err("R10-04: failed C2 replay MUST fail flush");
        assert!(err_04.to_string().contains("r10_04 assistant failure"));
        *orch.protective_flush_pre_c1_barrier.write().await = None;

        // UserPrompt committed in C1, AND queue row MUST STILL BE 1 for retry (R10-04)!
        assert_eq!(
            store
                .get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .len(),
            1,
            "R10-04: queue row MUST NOT be deleted by C1 while replay failed in C2"
        );
        let (evs_mid, _) = store.fetch_timeline_since(aid, 0, 20).expect("tl mid");
        assert_eq!(evs_mid.len(), 1);
        assert!(matches!(
            &evs_mid[0].payload,
            TimelinePayload::UserPrompt { message_id, .. } if message_id == "u_q_q_r10_04"
        ));

        // Clear assistant fault and retry SAME queue_id -> Ok, 1 UserPrompt + 1 Reply, queue 0!
        {
            let cs = OrbitStore::open(&db_path).expect("cs r10_04");
            cs.execute_raw_sql_batch("DROP TRIGGER r10_04_fail_asst;")
                .expect("drop r10_04 trigger");
        }
        orch.flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect("R10-04 retry after fault cleared MUST succeed");
        assert!(rx_04.try_recv().is_err(), "0 duplicate driver sends");
        assert!(
            store
                .get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .is_empty(),
            "queue must be 0 after full C1->C2->C3"
        );
        let (evs_done, _) = store.fetch_timeline_since(aid, 0, 20).expect("tl done");
        assert_eq!(evs_done.len(), 2);
        assert!(matches!(
            &evs_done[0].payload,
            TimelinePayload::UserPrompt { message_id, .. } if message_id == "u_q_q_r10_04"
        ));
        assert!(matches!(
            &evs_done[1].payload,
            TimelinePayload::AssistantMessage { item_id, text, streaming: false }
                if item_id == "r10_04_asst" && text == "r10_04_late_reply"
        ));
        assert_eq!(evs_done[1].turn_id.as_deref(), Some(tid_04.as_str()));
        dummy_04.abort();
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn r11_01_r11_02_r11_03_r11_04_fifo_turn_barrier_durable_replay_tombstone_and_atomic_subagent()
 {
    let (home_dir, store, orch) = test_orchestrator("r11_all").await;
    let db_path = home_dir.join("orbit.db");
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r11".into(),
            title: "R11 WS".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws r11");

    let mk_agent = |id: &str, status: AgentStatus| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_r11".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        title: format!("Agent {id}"),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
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
    };

    {
        let fs = OrbitStore::open(&db_path).expect("open fs r11");
        fs.execute_raw_sql_batch(
            "CREATE TABLE r11_fk_parent (id INTEGER PRIMARY KEY);
                 CREATE TABLE r11_fk_child (
                     parent_id INTEGER NOT NULL REFERENCES r11_fk_parent(id) DEFERRABLE INITIALLY DEFERRED
                 );",
        )
        .expect("create r11 fk tables");
    }

    // --- 1. R11-01: Same agent, same driver generation, two real Tokio channels
    // `(cmd_tx, cmd_rx)` and `(evt_tx, evt_rx)` with `StreamingEventBuffer`.
    // A is confirmed; A's final reply sits unread in `evt_rx` while B sits unread in `cmd_rx`;
    // driver dequeues B & acknowledges receipt (`TurnActivated(B)` enters `evt_tx` AFTER A's
    // reply); daemon drains `evt_rx` -> A's reply MUST persist with `turn_id == A` and B's
    // reply MUST persist with `turn_id == B` on BOTH protective flush AND ordinary send! ---
    for (aid, use_protective, use_async_ack) in [
        ("ag_r11_01_prot", true, false),
        ("ag_r11_01_ord", false, true),
    ] {
        store
            .upsert_agent(&mk_agent(aid, AgentStatus::Idle), None)
            .expect("upsert r11_01");
        let (cmd_tx, mut cmd_rx) = mpsc::channel::<DriverCommand>(8);
        let (evt_tx, mut evt_rx) = mpsc::channel::<DriverEvent>(16);
        let gen_01 = orch.bump_generation(aid).await;
        let dummy_01 = tokio::spawn(async {});
        orch.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: gen_01,
                cmd_tx,
                evt_tx: Some(evt_tx.downgrade()),
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: dummy_01.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );

        // Step 1: Send & acknowledge Prompt A, then drain TurnActivated(A).
        let orch_a = Arc::clone(&orch);
        let aid_a = aid.to_string();
        let task_a = tokio::spawn(async move {
            orch_a
                .send_prompt_with_options(
                    &aid_a,
                    "Prompt A".into(),
                    Some("Prompt A".into()),
                    vec![],
                    ActiveTurnBehavior::Steer,
                    Some(format!("u_{aid_a}_a")),
                )
                .await
        });
        let cmd_a = tokio::time::timeout(Duration::from_secs(2), cmd_rx.recv())
            .await
            .expect("A recv timeout")
            .expect("A cmd");
        let tid_a = match &cmd_a {
            DriverCommand::SendPrompt { turn_id, .. } => turn_id.clone(),
            other => panic!("expected SendPrompt A, got {other:?}"),
        };
        cmd_a.acknowledge_delivery_on(&evt_tx).await;
        task_a.await.expect("join A").expect("Prompt A ok");

        let mut stream_buf = StreamingEventBuffer::default();
        while let Ok(ev) = evt_rx.try_recv() {
            match stream_buf.push(ev, 0) {
                StreamPushOutcome::Buffered
                | StreamPushOutcome::ShimBegin(_)
                | StreamPushOutcome::ShimBoundary(_) => {}
                StreamPushOutcome::PassThrough { current, .. } => {
                    orch.ingest_driver_event(aid, gen_01, *current).await;
                }
                StreamPushOutcome::FlushAndIngest {
                    flushed, current, ..
                } => {
                    if let Some(prev) = flushed {
                        orch.ingest_driver_event(aid, gen_01, *prev).await;
                    }
                    orch.ingest_driver_event(aid, gen_01, *current).await;
                }
            }
        }
        if let (Some(rem), _, _) = stream_buf.take() {
            orch.ingest_driver_event(aid, gen_01, rem).await;
        }

        // Step 2: Enqueue Prompt B so cmd_rx holds 1 unread command while A is still active.
        let msg_id_b = if use_protective {
            store
                .enqueue_agent_prompt(aid, "q_r11_b", "Prompt B", "Prompt B", &[])
                .expect("enq B");
            "u_q_q_r11_b".to_string()
        } else {
            format!("u_{aid}_b")
        };
        let orch_b = Arc::clone(&orch);
        let aid_b = aid.to_string();
        let msg_b_c = msg_id_b.clone();
        let task_b = tokio::spawn(async move {
            if use_protective {
                orch_b
                    .flush_queued_user_prompt_now_with_policy(&aid_b, "q_r11_b", true)
                    .await
            } else {
                orch_b
                    .send_prompt_with_options(
                        &aid_b,
                        "Prompt B".into(),
                        Some("Prompt B".into()),
                        vec![],
                        ActiveTurnBehavior::Steer,
                        Some(msg_b_c),
                    )
                    .await
            }
        });
        for _ in 0..200 {
            if orch
                .unfinalized_prompts
                .read()
                .await
                .awaiting_ack
                .contains_key(&(aid.to_string(), msg_id_b.clone()))
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
        assert!(
            orch.unfinalized_prompts
                .read()
                .await
                .awaiting_ack
                .contains_key(&(aid.to_string(), msg_id_b.clone())),
            "B must be waiting in awaiting_ack"
        );

        // Step 3: Driver pushes A's streaming delta AND A's final reply onto `evt_tx` BEFORE
        // dequeuing B. Both `cmd_rx` and `evt_rx` now have unread items!
        evt_tx
            .send(DriverEvent::AssistantText {
                item_id: "asst_a_stream_r11".into(),
                text: "A stream chunk".into(),
                streaming: true,
            })
            .await
            .expect("send A stream");
        evt_tx
            .send(DriverEvent::AssistantText {
                item_id: "asst_a_final_r11".into(),
                text: "A final reply buffered in evt_rx".into(),
                streaming: false,
            })
            .await
            .expect("send A final");

        // Step 4: Driver now receives B from `cmd_rx` and acknowledges its receipt BEFORE
        // daemon has drained A's buffered events from `evt_rx`!
        let cmd_b = tokio::time::timeout(Duration::from_secs(2), cmd_rx.recv())
            .await
            .expect("B recv timeout")
            .expect("B cmd");
        let tid_b = match &cmd_b {
            DriverCommand::SendPrompt { turn_id, .. } => turn_id.clone(),
            other => panic!("expected SendPrompt B, got {other:?}"),
        };
        assert_ne!(tid_a, tid_b);
        if use_async_ack {
            cmd_b.acknowledge_delivery_on(&evt_tx).await;
        } else {
            cmd_b.acknowledge_delivery();
        }
        task_b
            .await
            .expect("join B")
            .expect("B must commit cleanly after ack");

        // Step 5: Driver also emits B's reply after acknowledging B.
        evt_tx
            .send(DriverEvent::AssistantText {
                item_id: "asst_b_final_r11".into(),
                text: "B final reply".into(),
                streaming: false,
            })
            .await
            .expect("send B final");

        // Step 6: Daemon now drains `evt_rx` through `StreamingEventBuffer`!
        while let Ok(ev) = evt_rx.try_recv() {
            match stream_buf.push(ev, 0) {
                StreamPushOutcome::Buffered
                | StreamPushOutcome::ShimBegin(_)
                | StreamPushOutcome::ShimBoundary(_) => {}
                StreamPushOutcome::PassThrough { current, .. } => {
                    orch.ingest_driver_event(aid, gen_01, *current).await;
                }
                StreamPushOutcome::FlushAndIngest {
                    flushed, current, ..
                } => {
                    if let Some(prev) = flushed {
                        orch.ingest_driver_event(aid, gen_01, *prev).await;
                    }
                    orch.ingest_driver_event(aid, gen_01, *current).await;
                }
            }
        }
        if let (Some(rem), _, _) = stream_buf.take() {
            orch.ingest_driver_event(aid, gen_01, rem).await;
        }

        let (evs, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl r11_01");
        let a_stream = evs
            .iter()
            .find(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { item_id, .. } if item_id == "asst_a_stream_r11"
                )
            })
            .expect("A streaming chunk persisted");
        let a_final = evs
            .iter()
            .find(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { item_id, .. } if item_id == "asst_a_final_r11"
                )
            })
            .expect("A final reply persisted");
        let b_final = evs
            .iter()
            .find(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { item_id, .. } if item_id == "asst_b_final_r11"
                )
            })
            .expect("B final reply persisted");
        assert_eq!(
            a_stream.turn_id.as_deref(),
            Some(tid_a.as_str()),
            "R11-01 ({aid}): A streaming chunk queued before TurnActivated(B) MUST keep turn_id A"
        );
        assert_eq!(
            a_final.turn_id.as_deref(),
            Some(tid_a.as_str()),
            "R11-01 ({aid}): A final reply queued in evt_rx before B ack MUST keep turn_id A (not B {tid_b})"
        );
        assert_eq!(
            b_final.turn_id.as_deref(),
            Some(tid_b.as_str()),
            "R11-01 ({aid}): B final reply after TurnActivated(B) MUST carry turn_id B"
        );
        dummy_01.abort();
    }

    // --- 2a. R11-02 (Short turn < 4,096): 4 distinct final replies, fail ONLY #3 INSERT ->
    // drop old orchestrator -> fresh orchestrator on same SQLite DB retries -> Ok, EXACT 4/4
    // replies, queue = 0, files & checkpoint = 0! ---
    {
        let aid = "ag_r11_02_short";
        let qid = "q_r11_02_short";
        let mid = format!("u_q_{qid}");
        let s_dir = home_dir.join("r11_02_short_db");
        std::fs::create_dir_all(&s_dir).expect("mkdir 2a");
        let s_db = s_dir.join("orbit.db");
        let s1 = Arc::new(OrbitStore::open(&s_db).expect("open 2a"));
        s1.upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r11".into(),
            title: "R11 2a".into(),
            cwd: s_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws 2a");
        s1.upsert_agent(&mk_agent(aid, AgentStatus::Idle), None)
            .expect("ag 2a");
        s1.enqueue_agent_prompt(aid, qid, "Short turn prompt", "Short turn prompt", &[])
            .expect("enq 2a");
        s1.execute_raw_sql_batch(
            "CREATE TABLE r11_2a_p (id INTEGER PRIMARY KEY);
                 CREATE TABLE r11_2a_c (pid INTEGER NOT NULL REFERENCES r11_2a_p(id) DEFERRABLE INITIALLY DEFERRED);
                 CREATE TRIGGER r11_2a_block_up AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r11_02_short' AND NEW.event_type = 'user_prompt'
                 BEGIN INSERT INTO r11_2a_c(pid) VALUES (999); END;",
        )
        .expect("trigger 2a");
        let orch1 = AgentOrchestrator::new(
            s_dir.clone(),
            "host_2a_1".into(),
            "tok".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            Arc::clone(&s1),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(s_dir.clone()),
        )
        .await;
        let (tx1, mut rx1, _m1) = spawn_acking_mock_driver(8);
        let g1 = orch1.bump_generation(aid).await;
        let d1 = tokio::spawn(async {});
        orch1.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: g1,
                cmd_tx: tx1,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: d1.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        orch1
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("Phase C1 must fail first");
        let _ = rx1.try_recv().expect("1st send");
        for i in 1..=4usize {
            orch1
                .ingest_driver_event(
                    aid,
                    g1,
                    DriverEvent::AssistantText {
                        item_id: format!("short_item_{i}"),
                        text: format!("short-body-{i}"),
                        streaming: false,
                    },
                )
                .await;
        }
        // Drop UserPrompt fault and fail ONLY #3 INSERT!
        {
            let fs = OrbitStore::open(&s_db).expect("fs 2a");
            fs.execute_raw_sql_batch(
                "DROP TRIGGER r11_2a_block_up;
                     CREATE TRIGGER r11_2a_fail_3 BEFORE INSERT ON timeline_events
                     WHEN NEW.agent_id = 'ag_r11_02_short' AND NEW.payload_json LIKE '%\"short-body-3\"%'
                     BEGIN SELECT RAISE(ABORT, 'injected short-3 fail'); END;",
            )
            .expect("fail 3 trigger");
        }
        let err_2a = orch1
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("short-3 MUST fail replay");
        assert!(err_2a.to_string().contains("short-3"));
        d1.abort();
        drop(orch1);
        drop(s1);

        // Independent WAL check: 1 UserPrompt + 2 replies committed, checkpoint=2, queue=1,
        // spill files survived drop!
        let spill_2a = spill_jsonl_path(&s_dir.join(".orbit_turn_spills"), aid, &mid);
        let man_2a = spill_manifest_path(&s_dir.join(".orbit_turn_spills"), aid, &mid);
        assert!(spill_2a.exists() && man_2a.exists());
        {
            let wal = OrbitStore::open(&s_db).expect("wal 2a");
            let (evs_mid, _) = wal.fetch_timeline_since(aid, 0, 20).expect("tl 2a mid");
            assert_eq!(evs_mid.len(), 3, "1 UserPrompt + 2 replies");
            let cp = wal
                .get_turn_replay_checkpoint(aid, &mid)
                .expect("cp 2a")
                .expect("cp present");
            assert_eq!(cp.committed_spill_count, 2);
            assert_eq!(
                wal.get_agent(aid)
                    .expect("ag")
                    .expect("ag")
                    .queued_prompts
                    .len(),
                1
            );
            wal.execute_raw_sql_batch("DROP TRIGGER r11_2a_fail_3;")
                .expect("drop fail 3");
        }

        // Reconstruct fresh orchestrator on same DB and retry -> exact 4/4 replies!
        let s2 = Arc::new(OrbitStore::open(&s_db).expect("open 2a 2"));
        let orch2 = AgentOrchestrator::new(
            s_dir.clone(),
            "host_2a_2".into(),
            "tok".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            Arc::clone(&s2),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(s_dir.clone()),
        )
        .await;
        orch2
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect("R11-02 short-turn restart retry MUST succeed");
        let (evs_final, _) = s2.fetch_timeline_since(aid, 0, 20).expect("tl 2a final");
        assert_eq!(evs_final.len(), 5, "1 UserPrompt + EXACT 4/4 replies");
        for (offset, ev) in evs_final.iter().skip(1).enumerate() {
            let i = offset + 1;
            assert!(matches!(
                &ev.payload,
                TimelinePayload::AssistantMessage { text, streaming: false, .. }
                    if text == &format!("short-body-{i}")
            ));
        }
        assert!(
            s2.get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .is_empty()
        );
        assert!(
            s2.get_turn_replay_checkpoint(aid, &mid)
                .expect("cp")
                .is_none()
        );
        assert!(!spill_2a.exists() && !man_2a.exists());
    }

    // --- 2b. R11-02 (`pending_spill` tail without new events): 4,097 persisted -> JSONL
    // temporarily unwritable -> 4,098..=4,105 queued in `pending_spill` -> path restored
    // (ZERO new events!) -> fail ONLY #4,099 INSERT -> drop old orchestrator -> brand-new
    // orchestrator retries -> Ok, EXACT 4,105/4,105 replies, queue=0, files=0! ---
    {
        let aid = "ag_r11_02_tail";
        let qid = "q_r11_02_tail";
        let mid = format!("u_q_{qid}");
        let t_dir = home_dir.join("r11_02_tail_db");
        std::fs::create_dir_all(&t_dir).expect("mkdir 2b");
        let t_db = t_dir.join("orbit.db");
        let s1 = Arc::new(OrbitStore::open(&t_db).expect("open 2b"));
        s1.upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r11".into(),
            title: "R11 2b".into(),
            cwd: t_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws 2b");
        s1.upsert_agent(&mk_agent(aid, AgentStatus::Idle), None)
            .expect("ag 2b");
        s1.enqueue_agent_prompt(aid, qid, "Tail prompt", "Tail prompt", &[])
            .expect("enq 2b");
        s1.execute_raw_sql_batch(
            "CREATE TABLE r11_2b_p (id INTEGER PRIMARY KEY);
                 CREATE TABLE r11_2b_c (pid INTEGER NOT NULL REFERENCES r11_2b_p(id) DEFERRABLE INITIALLY DEFERRED);
                 CREATE TRIGGER r11_2b_block_up AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r11_02_tail' AND NEW.event_type = 'user_prompt'
                 BEGIN INSERT INTO r11_2b_c(pid) VALUES (999); END;",
        )
        .expect("trigger 2b");
        let orch1 = AgentOrchestrator::new(
            t_dir.clone(),
            "host_2b_1".into(),
            "tok".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            Arc::clone(&s1),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(t_dir.clone()),
        )
        .await;
        let (tx1, mut rx1, _m1) = spawn_acking_mock_driver(8);
        let g1 = orch1.bump_generation(aid).await;
        let d1 = tokio::spawn(async {});
        orch1.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: g1,
                cmd_tx: tx1,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: d1.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        orch1
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("Phase C1 2b must fail");
        let tid_2b = match rx1.try_recv() {
            Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
            other => panic!("expected SendPrompt 2b, got {other:?}"),
        };
        for i in 1..=4097usize {
            orch1
                .ingest_driver_event(
                    aid,
                    g1,
                    DriverEvent::AssistantText {
                        item_id: format!("tail_item_{i}"),
                        text: format!("tail-body-{i}"),
                        streaming: false,
                    },
                )
                .await;
        }
        let spill_2b = spill_jsonl_path(&t_dir.join(".orbit_turn_spills"), aid, &mid);
        let man_2b = spill_manifest_path(&t_dir.join(".orbit_turn_spills"), aid, &mid);
        let bak_2b = spill_2b.with_extension("jsonl.bak");
        std::fs::rename(&spill_2b, &bak_2b).expect("swap 2b");
        std::fs::create_dir(&spill_2b).expect("dir blocker 2b");
        for i in 4098..=4105usize {
            orch1
                .ingest_driver_event(
                    aid,
                    g1,
                    DriverEvent::AssistantText {
                        item_id: format!("tail_item_{i}"),
                        text: format!("tail-body-{i}"),
                        streaming: false,
                    },
                )
                .await;
        }
        {
            let tracker = orch1.unfinalized_prompts.read().await;
            let buf = tracker
                .buffered_events
                .get(&(aid.to_string(), tid_2b))
                .expect("buf 2b");
            assert_eq!(buf.spilled_count, 4097);
            assert_eq!(buf.pending_spill.len(), 8);
        }
        // Restore JSONL path and send ZERO new events!
        std::fs::remove_dir(&spill_2b).expect("rm dir 2b");
        std::fs::rename(&bak_2b, &spill_2b).expect("restore 2b");
        {
            let fs = OrbitStore::open(&t_db).expect("fs 2b");
            fs.execute_raw_sql_batch(
                "DROP TRIGGER r11_2b_block_up;
                     CREATE TRIGGER r11_2b_fail_4099 BEFORE INSERT ON timeline_events
                     WHEN NEW.agent_id = 'ag_r11_02_tail' AND NEW.payload_json LIKE '%\"tail-body-4099\"%'
                     BEGIN SELECT RAISE(ABORT, 'injected tail-4099 fail'); END;",
            )
            .expect("fail 4099 trigger");
        }
        let err_2b = orch1
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("tail-4099 MUST fail");
        assert!(err_2b.to_string().contains("tail-4099"));
        d1.abort();
        drop(orch1);
        drop(s1);

        {
            let wal = OrbitStore::open(&t_db).expect("wal 2b");
            let cp = wal
                .get_turn_replay_checkpoint(aid, &mid)
                .expect("cp 2b")
                .expect("cp 2b present");
            assert_eq!(cp.committed_spill_count, 4098);
            let man: TurnSpillManifest =
                serde_json::from_slice(&std::fs::read(&man_2b).expect("read man 2b"))
                    .expect("parse man 2b");
            assert_eq!(
                man.expected_spill_count, 4105,
                "pre-replay gate MUST flush pending_spill to disk before SQLite replay"
            );
            wal.execute_raw_sql_batch("DROP TRIGGER r11_2b_fail_4099;")
                .expect("drop fail 4099");
        }

        let s2 = Arc::new(OrbitStore::open(&t_db).expect("open 2b 2"));
        let orch2 = AgentOrchestrator::new(
            t_dir.clone(),
            "host_2b_2".into(),
            "tok".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            Arc::clone(&s2),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(t_dir.clone()),
        )
        .await;
        orch2
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect("R11-02 tail restart retry MUST succeed");
        let (evs_2b, _) = s2.fetch_timeline_since(aid, 0, 5000).expect("tl 2b");
        assert_eq!(
            evs_2b.len(),
            4106,
            "1 UserPrompt + EXACT 4,105/4,105 replies"
        );
        for (offset, ev) in evs_2b.iter().skip(1).enumerate() {
            let i = offset + 1;
            assert!(matches!(
                &ev.payload,
                TimelinePayload::AssistantMessage { text, streaming: false, .. }
                    if text == &format!("tail-body-{i}")
            ));
        }
        assert!(
            s2.get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .is_empty()
        );
        assert!(
            s2.get_turn_replay_checkpoint(aid, &mid)
                .expect("cp")
                .is_none()
        );
        assert!(!spill_2b.exists() && !man_2b.exists());
    }

    // --- 3. R11-03: 4,105 coalesce-keyless `Notice`s -> crash AFTER C3a SQLite commit and
    // BEFORE C3b disk deletion -> brand-new orchestrator retries ordinary send with SAME
    // `message_id` -> new driver receives 0, returns Ok, SQLite has EXACT 4,105 Notices (NOT
    // 8,210!), 1 UserPrompt, 0 checkpoints, 0 spill files! ---
    {
        let aid = "ag_r11_03";
        let mid = "u_r11_03_stable";
        let c3_dir = home_dir.join("r11_03_db");
        std::fs::create_dir_all(&c3_dir).expect("mkdir 3");
        let c3_db = c3_dir.join("orbit.db");
        let s1 = Arc::new(OrbitStore::open(&c3_db).expect("open 3"));
        s1.upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r11".into(),
            title: "R11 3".into(),
            cwd: c3_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws 3");
        s1.upsert_agent(&mk_agent(aid, AgentStatus::Idle), None)
            .expect("ag 3");
        s1.execute_raw_sql_batch(
            "CREATE TABLE r11_3_p (id INTEGER PRIMARY KEY);
                 CREATE TABLE r11_3_c (pid INTEGER NOT NULL REFERENCES r11_3_p(id) DEFERRABLE INITIALLY DEFERRED);
                 CREATE TRIGGER r11_3_block_up AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r11_03' AND NEW.event_type = 'user_prompt'
                 BEGIN INSERT INTO r11_3_c(pid) VALUES (999); END;",
        )
        .expect("trigger 3");
        let orch1 = AgentOrchestrator::new(
            c3_dir.clone(),
            "host_3_1".into(),
            "tok".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            Arc::clone(&s1),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(c3_dir.clone()),
        )
        .await;
        let (tx1, mut rx1, _m1) = spawn_acking_mock_driver(8);
        let g1 = orch1.bump_generation(aid).await;
        let d1 = tokio::spawn(async {});
        orch1.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: g1,
                cmd_tx: tx1,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: d1.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        orch1
            .send_prompt_with_options(
                aid,
                "Notice flood prompt".into(),
                Some("Notice flood prompt".into()),
                vec![],
                ActiveTurnBehavior::Steer,
                Some(mid.into()),
            )
            .await
            .expect_err("Phase C1 3 must fail");
        let _ = rx1.try_recv().expect("1st send 3");
        for i in 1..=4105usize {
            orch1
                .ingest_driver_event(
                    aid,
                    g1,
                    DriverEvent::Notice {
                        level: "info".into(),
                        message: format!("r11_03_notice_{i}"),
                    },
                )
                .await;
        }
        {
            let cs = OrbitStore::open(&c3_db).expect("cs 3");
            cs.execute_raw_sql_batch("DROP TRIGGER r11_3_block_up;")
                .expect("drop trigger 3");
        }

        // Pause strictly BETWEEN Phase C3a SQLite commit and Phase C3b file deletion!
        let post_c3a = Arc::new(tokio::sync::Barrier::new(2));
        *orch1.protective_flush_post_c3a_barrier.write().await = Some(Arc::clone(&post_c3a));
        let orch1_run = Arc::clone(&orch1);
        let retry_task = tokio::spawn(async move {
            orch1_run
                .send_prompt_with_options(
                    aid,
                    "Notice flood prompt".into(),
                    Some("Notice flood prompt".into()),
                    vec![],
                    ActiveTurnBehavior::Steer,
                    Some(mid.into()),
                )
                .await
        });
        post_c3a.wait().await;

        // Verify C3a tombstone is persisted and BOTH files still exist on disk right now!
        let spill_3 = spill_jsonl_path(&c3_dir.join(".orbit_turn_spills"), aid, mid);
        let man_3 = spill_manifest_path(&c3_dir.join(".orbit_turn_spills"), aid, mid);
        assert!(spill_3.exists() && man_3.exists());
        {
            let wal = OrbitStore::open(&c3_db).expect("wal 3");
            let (evs_mid, _) = wal.fetch_timeline_since(aid, 0, 10000).expect("tl 3 mid");
            assert_eq!(evs_mid.len(), 4106, "1 UserPrompt + 4,105 Notices");
            assert!(
                wal.get_pending_prompt_dispatch(aid, mid)
                    .expect("pd 3")
                    .is_none()
            );
            let cp = wal
                .get_turn_replay_checkpoint(aid, mid)
                .expect("cp 3")
                .expect("tombstone MUST exist after C3a");
            assert!(cp.is_completed_pending_cleanup());
        }

        // Simulate sudden crash BEFORE C3b deletes files: abort task & drop old orchestrator!
        retry_task.abort();
        let _ = retry_task.await;
        d1.abort();
        drop(orch1);
        drop(s1);

        // Reconstruct brand-new orchestrator with new driver and retry ordinary send with
        // SAME message_id -> new driver gets 0, returns Ok, EXACT 4,105 Notices (NOT 8,210)!
        let s2 = Arc::new(OrbitStore::open(&c3_db).expect("open 3 2"));
        let orch2 = AgentOrchestrator::new(
            c3_dir.clone(),
            "host_3_2".into(),
            "tok".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            Arc::clone(&s2),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(c3_dir.clone()),
        )
        .await;
        let (tx2, mut rx2, _m2) = spawn_acking_mock_driver(8);
        let g2 = orch2.bump_generation(aid).await;
        let d2 = tokio::spawn(async {});
        orch2.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: g2,
                cmd_tx: tx2,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: d2.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        orch2
            .send_prompt_with_options(
                aid,
                "Notice flood prompt".into(),
                Some("Notice flood prompt".into()),
                vec![],
                ActiveTurnBehavior::Steer,
                Some(mid.into()),
            )
            .await
            .expect("R11-03 ordinary retry after C3a crash MUST return Ok");
        assert!(
            rx2.try_recv().is_err(),
            "R11-03: new driver MUST receive 0 commands"
        );
        let (evs_done, _) = s2.fetch_timeline_since(aid, 0, 10000).expect("tl 3 done");
        let notice_count = evs_done
            .iter()
            .filter(|e| matches!(e.payload, TimelinePayload::Notice { .. }))
            .count();
        let prompt_count = evs_done
            .iter()
            .filter(|e| matches!(e.payload, TimelinePayload::UserPrompt { .. }))
            .count();
        assert_eq!(prompt_count, 1);
        assert_eq!(
            notice_count, 4105,
            "R11-03: Notices MUST stay EXACTLY 4,105 (NEVER doubled to 8,210)"
        );
        assert!(
            s2.get_turn_replay_checkpoint(aid, mid)
                .expect("cp 3 done")
                .is_none(),
            "tombstone MUST be removed after C3b deletes files"
        );
        assert!(!spill_3.exists() && !man_3.exists());
        d2.abort();
    }

    // --- 4. R11-04: Spill record #4,099 is `ProviderSubagentTimeline`; fail ONLY checkpoint
    // write on `pending_turn_replay_checkpoints` -> atomic tx rollback (0 subagent rows,
    // checkpoint stays 4,098) -> clear fault & retry -> DB has 1 subagent row, queue=0, AND
    // full-session broadcast subscriber (Lagged=0) receives EXACTLY 1
    // `ProviderSubagentTimelineLive`! ---
    {
        let aid = "ag_r11_04";
        let qid = "q_r11_04";
        let mid = format!("u_q_{qid}");
        let sub_id = "sub_r11_04";
        store
            .upsert_agent(&mk_agent(aid, AgentStatus::Idle), None)
            .expect("ag 4");
        store
            .enqueue_agent_prompt(
                aid,
                qid,
                "Subagent replay prompt",
                "Subagent replay prompt",
                &[],
            )
            .expect("enq 4");
        let (tx4, mut rx4, _m4) = spawn_acking_mock_driver(8);
        let g4 = orch.bump_generation(aid).await;
        let d4 = tokio::spawn(async {});
        orch.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: g4,
                cmd_tx: tx4,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: d4.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        {
            let fs = OrbitStore::open(&db_path).expect("fs 4");
            fs.execute_raw_sql_batch(
                "CREATE TRIGGER r11_4_block_up AFTER INSERT ON timeline_events
                     WHEN NEW.agent_id = 'ag_r11_04' AND NEW.event_type = 'user_prompt'
                     BEGIN INSERT INTO r11_fk_child(parent_id) VALUES (999); END;",
            )
            .expect("trigger 4 up");
        }
        orch.flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("Phase C1 4 must fail");
        let _ = rx4.try_recv().expect("1st send 4");
        for i in 1..=4098usize {
            orch.ingest_driver_event(
                aid,
                g4,
                DriverEvent::Notice {
                    level: "info".into(),
                    message: format!("r11_04_pre_{i}"),
                },
            )
            .await;
        }
        orch.ingest_driver_event(
            aid,
            g4,
            DriverEvent::ProviderSubagentTimeline {
                subagent_id: sub_id.into(),
                payload: TimelinePayload::Notice {
                    level: "info".into(),
                    message: "r11_04_subagent_event_4099".into(),
                },
                dedupe_key: None,
            },
        )
        .await;
        for i in 4100..=4105usize {
            orch.ingest_driver_event(
                aid,
                g4,
                DriverEvent::Notice {
                    level: "info".into(),
                    message: format!("r11_04_post_{i}"),
                },
            )
            .await;
        }

        // Subscribe BEFORE replay with zero lag and consume until explicit end-sentinel after
        // retry completes so late duplicate broadcasts can never escape the watcher (N12-01)!
        let mut bcast_rx = orch.broadcast_tx.subscribe();
        let bcast_counter = tokio::spawn(async move {
            let mut sub_live_hits = 0usize;
            let mut lagged = 0u64;
            loop {
                match bcast_rx.recv().await {
                    Ok(DaemonBroadcast::ProviderSubagentTimelineLive(ev))
                        if ev.parent_agent_id == "ag_r11_04" && ev.subagent_id == "sub_r11_04" =>
                    {
                        sub_live_hits += 1;
                    }
                    Ok(DaemonBroadcast::AgentDeleted(ref marker))
                        if marker == "__r11_04_bcast_end__" =>
                    {
                        break;
                    }
                    Ok(_) => {}
                    Err(broadcast::error::RecvError::Lagged(n)) => {
                        lagged += n;
                    }
                    Err(broadcast::error::RecvError::Closed) => break,
                }
            }
            (sub_live_hits, lagged)
        });

        // Drop UserPrompt fault and inject failure ONLY on checkpoint UPDATE to 4099!
        {
            let fs = OrbitStore::open(&db_path).expect("fs 4 cp");
            fs.execute_raw_sql_batch(
                "DROP TRIGGER r11_4_block_up;
                     CREATE TRIGGER r11_4_fail_cp_4099 BEFORE UPDATE ON pending_turn_replay_checkpoints
                     WHEN NEW.agent_id = 'ag_r11_04' AND NEW.committed_spill_count = 4099
                     BEGIN SELECT RAISE(ABORT, 'injected r11_04 checkpoint 4099 fail'); END;",
            )
            .expect("trigger 4 cp");
        }
        let err_4 = orch
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("R11-04: checkpoint 4099 fault MUST fail flush");
        assert!(err_4.to_string().contains("checkpoint 4099 fail"));

        // Independent WAL check: atomic rollback -> 0 subagent events, checkpoint=4098, queue=1!
        {
            let wal = OrbitStore::open(&db_path).expect("wal 4");
            let (sub_evs_mid, _) = wal
                .fetch_provider_subagent_events_since(aid, sub_id, 0, 10)
                .expect("sub mid");
            assert_eq!(
                sub_evs_mid.len(),
                0,
                "R11-04: failed checkpoint tx MUST roll back provider_subagent_events insert"
            );
            let cp = wal
                .get_turn_replay_checkpoint(aid, &mid)
                .expect("cp 4")
                .expect("cp 4 present");
            assert_eq!(cp.committed_spill_count, 4098);
            assert_eq!(
                wal.get_agent(aid)
                    .expect("ag")
                    .expect("ag")
                    .queued_prompts
                    .len(),
                1
            );
            wal.execute_raw_sql_batch("DROP TRIGGER r11_4_fail_cp_4099;")
                .expect("drop trigger 4 cp");
        }

        // Retry -> succeeds, commits subagent event + checkpoint atomically, broadcasts ONCE!
        orch.flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect("R11-04 retry MUST succeed");
        let (sub_evs_done, _) = store
            .fetch_provider_subagent_events_since(aid, sub_id, 0, 10)
            .expect("sub done");
        assert_eq!(sub_evs_done.len(), 1);
        assert!(
            store
                .get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .is_empty()
        );
        assert!(
            store
                .get_turn_replay_checkpoint(aid, &mid)
                .expect("cp")
                .is_none()
        );

        let _ = orch
            .broadcast_tx
            .send(DaemonBroadcast::AgentDeleted("__r11_04_bcast_end__".into()));
        let (sub_live_hits, lagged) = tokio::time::timeout(Duration::from_secs(2), bcast_counter)
            .await
            .expect("broadcast watcher timeout")
            .expect("broadcast watcher join");
        assert_eq!(lagged, 0, "subscriber MUST have Lagged=0");
        assert_eq!(
            sub_live_hits, 1,
            "R11-04: subscriber MUST receive EXACTLY 1 ProviderSubagentTimelineLive broadcast"
        );
        d4.abort();
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// End-to-end verification for R12-01 (real generic ACP driver + local deterministic ACP shim
/// stub verifying busy `Steer` defers `TurnActivated` until dequeue on BOTH ordinary send and
/// protective queue flush so `actual-ACP-A` stays bound to turn A and `actual-ACP-B` binds to
/// turn B) and R12-02 (`WeakSender<DriverEvent>` single strong owner -> natural exit hits
/// `evt_rx` EOF immediately, cleans `live_agents`, wakes `done_notify`, plus closed-handle
/// eviction in `get_or_resume_driver` and clean `stop_and_wait_driver`).
#[cfg(unix)]
#[tokio::test]
async fn r12_01_and_r12_02_real_generic_acp_turn_attribution_natural_exit_and_closed_eviction() {
    use orbit_protocol::{AcpAgentSource, AcpAgentSpec};
    use orbit_shim::{ShimFrame, ShimListener, ShimWriteHalf};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id: String = Uuid::new_v4().simple().to_string()[..8].to_string();
    let home_dir = std::env::temp_dir().join(format!("o_r12_{short_id}"));
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    let db_path = home_dir.join("orbit.db");
    let store = Arc::new(OrbitStore::open(&db_path).expect("open r12 db"));
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r12".into(),
            title: "R12 WS".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws r12");

    // Register a deterministic custom ACP agent in `$ORBIT_HOME/acp_registry.json`.
    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        AcpAgentSpec {
            id: "r12-mock-acp".into(),
            name: "R12 Mock ACP".into(),
            description: "Deterministic local ACP stub for R12".into(),
            command: "/bin/true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("register custom acp");

    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_r12".into(),
        "tok".into(),
        Arc::new(RwLock::new(0u16)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(home_dir.clone()),
    )
    .await;

    let mk_acp_agent = |id: &str, acp_id: &str| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_r12".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        title: id.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some(acp_id.into()),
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

    async fn send_shim_frame(wh: &mut ShimWriteHalf, frame: &ShimFrame) {
        let mut enc = serde_json::to_string(frame).expect("enc shim frame");
        enc.push('\n');
        let _ = wh.write_all(enc.as_bytes()).await;
    }

    // Helper: spawn a deterministic in-process mock ACP shim server on `sock_path`.
    let spawn_mock_acp_shim = |sock_path: PathBuf| {
        let (started_a_tx, started_a_rx) = mpsc::channel::<String>(8);
        let (release_a_tx, mut release_a_rx) = mpsc::channel::<String>(8);
        let (trigger_exit_tx, mut trigger_exit_rx) = mpsc::channel::<Option<i32>>(2);
        let _ = std::fs::remove_file(&sock_path);
        let task = tokio::spawn(async move {
            let listener = ShimListener::bind(&sock_path).await.expect("bind r12 shim");
            let stream = listener.accept().await.expect("accept r12 shim");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;
            let mut inflight_a: Option<(serde_json::Value, String)> = None;

            loop {
                tokio::select! {
                    Some(reply_a) = release_a_rx.recv() => {
                        if let Some((pid, _tag)) = inflight_a.take() {
                            let upd = serde_json::json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": "sess_r12",
                                    "update": {
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": { "type": "text", "text": reply_a }
                                    }
                                }
                            });
                            send_shim_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: upd.to_string() }).await;
                            seq += 1;
                            let done = serde_json::json!({
                                "jsonrpc": "2.0",
                                "id": pid,
                                "result": { "stopReason": "end_turn" }
                            });
                            send_shim_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: done.to_string() }).await;
                            seq += 1;
                        }
                    }
                    Some(code) = trigger_exit_rx.recv() => {
                        send_shim_frame(&mut wh, &ShimFrame::Exited { code }).await;
                        break;
                    }
                    maybe_line = lines.next_line() => {
                        let Ok(Some(raw_line)) = maybe_line else { break; };
                        let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw_line) else { continue; };
                        match frame {
                            ShimFrame::Attach { .. } => {
                                send_shim_frame(&mut wh, &ShimFrame::AttachAck { latest_seq: seq.saturating_sub(1), earliest_buffered_seq: 0, dispatched_prompts: Vec::new(), prompt_tracking: false, tracking_truncated: false, evicted_through_seq: None, write_stdin_ack_supported: false, write_idempotency_supported: false, shim_instance_id: None, exit_ledger_path: None, dispatched_control_ids: Vec::new(), control_tracking: false }).await;
                            }
                            ShimFrame::Kill => {
                                send_shim_frame(&mut wh, &ShimFrame::Exited { code: Some(0) }).await;
                                break;
                            }
                            ShimFrame::WriteStdin { line, .. } => {
                                let Ok(req) = serde_json::from_str::<serde_json::Value>(&line) else { continue; };
                                let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                                match method {
                                    "initialize" => {
                                        let r = serde_json::json!({
                                            "jsonrpc": "2.0",
                                            "id": req["id"],
                                            "result": { "protocolVersion": 1 }
                                        });
                                        send_shim_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: r.to_string() }).await;
                                        seq += 1;
                                    }
                                    "session/new" => {
                                        let r = serde_json::json!({
                                            "jsonrpc": "2.0",
                                            "id": req["id"],
                                            "result": { "sessionId": "sess_r12" }
                                        });
                                        send_shim_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: r.to_string() }).await;
                                        seq += 1;
                                    }
                                    "session/prompt" => {
                                        let text = req
                                            .pointer("/params/prompt/0/text")
                                            .and_then(|v| v.as_str())
                                            .unwrap_or("")
                                            .to_string();
                                        if text.contains("SLOW_A") {
                                            let think = serde_json::json!({
                                                "jsonrpc": "2.0",
                                                "method": "session/update",
                                                "params": {
                                                    "sessionId": "sess_r12",
                                                    "update": {
                                                        "sessionUpdate": "agent_thought_chunk",
                                                        "content": { "type": "text", "text": "thinking-A" }
                                                    }
                                                }
                                            });
                                            send_shim_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: think.to_string() }).await;
                                            seq += 1;
                                            inflight_a = Some((req["id"].clone(), text.clone()));
                                            let _ = started_a_tx.send(text).await;
                                        } else {
                                            let reply_b = if text.contains("PROT_B") {
                                                "actual-ACP-B-prot"
                                            } else {
                                                "actual-ACP-B-ord"
                                            };
                                            let upd = serde_json::json!({
                                                "jsonrpc": "2.0",
                                                "method": "session/update",
                                                "params": {
                                                    "sessionId": "sess_r12",
                                                    "update": {
                                                        "sessionUpdate": "agent_message_chunk",
                                                        "content": { "type": "text", "text": reply_b }
                                                    }
                                                }
                                            });
                                            send_shim_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: upd.to_string() }).await;
                                            seq += 1;
                                            let done = serde_json::json!({
                                                "jsonrpc": "2.0",
                                                "id": req["id"],
                                                "result": { "stopReason": "end_turn" }
                                            });
                                            send_shim_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: done.to_string() }).await;
                                            seq += 1;
                                        }
                                    }
                                    _ => {}
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
        });
        (task, started_a_rx, release_a_tx, trigger_exit_tx)
    };

    // --- Part 1: R12-01 (both ordinary send + protective flush) & R12-02a (natural exit EOF) ---
    let aid = "ag_r12_acp";
    let summary = mk_acp_agent(aid, "r12-mock-acp");
    store
        .upsert_agent(&summary, None)
        .expect("upsert ag_r12_acp");
    let sock_path = orch.shim_socket_path("a", aid).expect("sock path");
    let (shim_srv, mut started_a_rx, release_a_tx, trigger_exit_tx) =
        spawn_mock_acp_shim(sock_path.clone());
    // Wait until listener binds
    for _ in 0..40 {
        if sock_path.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    let gen1 = orch.bump_generation(aid).await;
    orch.spawn_and_wire_driver(
        &summary,
        PathBuf::from("/bin/true"),
        None,
        None,
        false,
        None,
        true,
        gen1,
    )
    .await
    .expect("spawn real generic ACP driver");
    // Wait for ACP `SessionInitialized` + `Idle`
    for _ in 0..80 {
        if store.get_persistence_ref(aid).ok().flatten().is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    // 1a. Ordinary send: A runs -> busy Steer B queues inside generic ACP driver -> release A
    //     -> actual-ACP-A MUST stay on turn A, actual-ACP-B-ord MUST land on turn B!
    orch.send_prompt_with_options(
        aid,
        "SLOW_A_ORD".into(),
        Some("SLOW_A_ORD".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("r12_ord_a".into()),
    )
    .await
    .expect("send SLOW_A_ORD");
    tokio::time::timeout(Duration::from_secs(3), started_a_rx.recv())
        .await
        .expect("started A timeout")
        .expect("started A");
    orch.send_prompt_with_options(
        aid,
        "ORD_B".into(),
        Some("ORD_B".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("r12_ord_b".into()),
    )
    .await
    .expect("send ORD_B while A busy");
    release_a_tx
        .send("actual-ACP-A-ord".into())
        .await
        .expect("release A ord");

    let wait_for_text = |needle: &'static str| {
        let store = Arc::clone(&store);
        async move {
            for _ in 0..100 {
                let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == needle
                    )
                }) {
                    return evs;
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
            panic!("timed out waiting for assistant reply `{needle}`");
        }
    };
    let evs_ord = wait_for_text("actual-ACP-B-ord").await;
    let find_prompt_tid = |evs: &[TimelineEvent], body: &str| {
        evs.iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == body => e.turn_id.clone(),
                _ => None,
            })
            .unwrap_or_else(|| panic!("missing UserPrompt `{body}`"))
    };
    let find_reply_tid = |evs: &[TimelineEvent], body: &str| {
        evs.iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text,
                    streaming: false,
                    ..
                } if text == body => e.turn_id.clone(),
                _ => None,
            })
            .unwrap_or_else(|| panic!("missing AssistantMessage `{body}`"))
    };
    let tid_ord_a = find_prompt_tid(&evs_ord, "SLOW_A_ORD");
    let tid_ord_b = find_prompt_tid(&evs_ord, "ORD_B");
    assert_ne!(tid_ord_a, tid_ord_b);
    assert_eq!(
        find_reply_tid(&evs_ord, "actual-ACP-A-ord"),
        tid_ord_a,
        "R12-01 (ordinary): actual-ACP-A-ord MUST stay bound to turn A"
    );
    assert_eq!(
        find_reply_tid(&evs_ord, "actual-ACP-B-ord"),
        tid_ord_b,
        "R12-01 (ordinary): actual-ACP-B-ord MUST bind to turn B"
    );

    // Wait for Idle before protective flush subcase
    for _ in 0..80 {
        if matches!(
            store.get_agent(aid).ok().flatten().map(|a| a.status),
            Some(AgentStatus::Idle)
        ) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    // 1b. Protective flush: enqueue PROT_B -> start SLOW_A_PROT -> protective flush while busy
    //     -> release A -> actual-ACP-A-prot on turn A, actual-ACP-B-prot on turn B!
    store
        .enqueue_agent_prompt(aid, "q_r12_prot", "PROT_B", "PROT_B", &[])
        .expect("enqueue PROT_B");
    orch.send_prompt_with_options(
        aid,
        "SLOW_A_PROT".into(),
        Some("SLOW_A_PROT".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("r12_prot_a".into()),
    )
    .await
    .expect("send SLOW_A_PROT");
    tokio::time::timeout(Duration::from_secs(3), started_a_rx.recv())
        .await
        .expect("started A prot timeout")
        .expect("started A prot");
    orch.flush_queued_user_prompt_now_with_policy(aid, "q_r12_prot", true)
        .await
        .expect("protective flush PROT_B while A busy");
    release_a_tx
        .send("actual-ACP-A-prot".into())
        .await
        .expect("release A prot");

    let evs_prot = wait_for_text("actual-ACP-B-prot").await;
    let tid_prot_a = find_prompt_tid(&evs_prot, "SLOW_A_PROT");
    let tid_prot_b = find_prompt_tid(&evs_prot, "PROT_B");
    assert_ne!(tid_prot_a, tid_prot_b);
    assert_eq!(
        find_reply_tid(&evs_prot, "actual-ACP-A-prot"),
        tid_prot_a,
        "R12-01 (protective): actual-ACP-A-prot MUST stay bound to turn A"
    );
    assert_eq!(
        find_reply_tid(&evs_prot, "actual-ACP-B-prot"),
        tid_prot_b,
        "R12-01 (protective): actual-ACP-B-prot MUST bind to turn B"
    );

    // 2a. R12-02: Natural provider exit (`Exited { code: Some(0) }`) -> actor drops sole strong
    //     `evt_tx` -> `ingest_task` hits `evt_rx` EOF immediately, removes `live_agents`, and
    //     wakes `done_notify` WITHOUT calling `stop_and_wait_driver`!
    let done_notify = orch
        .live_agents
        .read()
        .await
        .get(aid)
        .expect("live entry before exit")
        .done_notify
        .clone();
    let notified = done_notify.notified();
    tokio::pin!(notified);
    notified.as_mut().enable();
    trigger_exit_tx.send(Some(0)).await.expect("trigger exit");
    tokio::time::timeout(Duration::from_secs(3), notified)
        .await
        .expect("R12-02: done_notify MUST wake immediately upon natural provider exit");
    assert!(
        !orch.live_agents.read().await.contains_key(aid),
        "R12-02: live_agents MUST auto-clean after natural provider exit"
    );
    assert!(orch.live_agent_tx(aid).await.is_none());
    let _ = tokio::time::timeout(Duration::from_secs(2), shim_srv).await;

    // 2b. R12-02: Stale closed `cmd_tx` still parked in `live_agents` MUST be evicted by
    //     `get_or_resume_driver` under `agent_start_lock` rather than returned as live!
    let aid_evict = "ag_r12_evict";
    store
        .upsert_agent(&mk_acp_agent(aid_evict, "r12-missing-acp"), None)
        .expect("upsert ag_r12_evict");
    let (dead_tx, dead_rx) = mpsc::channel::<DriverCommand>(4);
    drop(dead_rx);
    assert!(dead_tx.is_closed());
    let parked = tokio::spawn(async { std::future::pending::<()>().await });
    let evict_notify = Arc::new(tokio::sync::Notify::new());
    let evict_wait = evict_notify.notified();
    tokio::pin!(evict_wait);
    evict_wait.as_mut().enable();
    let gen_evict = orch.bump_generation(aid_evict).await;
    orch.live_agents.write().await.insert(
        aid_evict.into(),
        LiveAgentEntry {
            generation: gen_evict,
            cmd_tx: dead_tx,
            evt_tx: None,
            done_notify: Arc::clone(&evict_notify),
            ingest_abort: parked.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    assert!(
        orch.live_agent_tx(aid_evict).await.is_none(),
        "R12-02: live_agent_tx MUST NOT return a closed channel"
    );
    let resume_err = orch
        .get_or_resume_driver(aid_evict)
        .await
        .expect_err("missing custom ACP id fails fresh respawn after evicting dead handle");
    assert!(
        !resume_err.to_string().contains("channel closed"),
        "R12-02: get_or_resume_driver must evict closed entry and attempt fresh launch, got: {resume_err}"
    );
    tokio::time::timeout(Duration::from_secs(2), evict_wait)
        .await
        .expect("R12-02: evicting stale closed entry MUST notify done_notify");
    assert!(
        !orch.live_agents.read().await.contains_key(aid_evict),
        "R12-02: stale closed entry MUST be removed from live_agents"
    );

    // 2c. R12-02: Explicit `stop_and_wait_driver` clean shutdown still works cleanly.
    let aid_stop = "ag_r12_stop";
    let summary_stop = mk_acp_agent(aid_stop, "r12-mock-acp");
    store
        .upsert_agent(&summary_stop, None)
        .expect("upsert ag_r12_stop");
    let sock_stop = orch.shim_socket_path("a", aid_stop).expect("sock stop");
    let (shim_stop_srv, _sa, _ra, _te) = spawn_mock_acp_shim(sock_stop.clone());
    for _ in 0..40 {
        if sock_stop.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    let gen_stop = orch.bump_generation(aid_stop).await;
    orch.spawn_and_wire_driver(
        &summary_stop,
        PathBuf::from("/bin/true"),
        None,
        None,
        false,
        None,
        true,
        gen_stop,
    )
    .await
    .expect("spawn stop driver");
    orch.stop_and_wait_driver(aid_stop).await;
    assert!(!orch.live_agents.read().await.contains_key(aid_stop));
    let _ = tokio::time::timeout(Duration::from_secs(2), shim_stop_srv).await;

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Regression test for R12-03:
/// - Part A: 4,097 replies spill to JSONL -> directory blocker replaces JSONL -> 4,098..=4,105
///   queue in `pending_spill` -> upstream `shim_seq` cursor MUST NOT advance while unflushed
///   in-memory events exist -> SQLite unblocks -> first flush fails with disk error, keeps
///   queue = 1, AND durably mirrors `4,098..=4,105` + `required_spill_count = 4,105` into
///   SQLite `pending_turn_replay_tail` -> old orchestrator drops -> original 4,097-record
///   JSONL restored -> brand-new orchestrator retries -> `Ok` with EXACT 4,105/4,105 ordered
///   replies, queue = 0, spill files = 0, tail table = 0!
/// - Part B (Completeness gate): when `required_spill_count = 4,105` is recorded but SQLite
///   tail rows `4,098..=4,105` are missing, retry MUST fail with `"incomplete turn spill
///   replay"` and keep queue = 1 (NEVER falsely settle!).
#[tokio::test]
async fn r12_03_sqlite_tail_fallback_shim_cursor_freeze_and_completeness_gate() {
    let home_dir =
        std::env::temp_dir().join(format!("orbit_r12_03_test_{}", Uuid::new_v4().simple()));
    std::fs::create_dir_all(&home_dir).expect("mkdir r12_03");
    let now = Utc::now();

    let mk_agent = |id: &str, cwd: &Path| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_r12_03".into(),
        cwd: cwd.to_string_lossy().to_string(),
        title: id.into(),
        provider: ProviderKind::Codex,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Auto,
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

    let mk_ws = |cwd: &Path| WorkspaceSummary {
        workspace_id: "ws_r12_03".into(),
        title: "R12-03 WS".into(),
        cwd: cwd.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: WorkspaceSetupStatus::default(),
        mission_goal: None,
        project_root: None,
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    };

    // --- Part A: Full 4,105/4,105 recovery across directory-blocked first flush + restart ---
    {
        let aid = "ag_r12_03_full";
        let qid = "q_r12_03_full";
        let mid = format!("u_q_{qid}");
        let dir_a = home_dir.join("part_a");
        std::fs::create_dir_all(&dir_a).expect("mkdir part_a");
        let db_a = dir_a.join("orbit.db");
        let s1 = Arc::new(OrbitStore::open(&db_a).expect("open db_a"));
        s1.upsert_workspace(&mk_ws(&dir_a)).expect("ws a");
        s1.upsert_agent(&mk_agent(aid, &dir_a), None).expect("ag a");
        s1.set_agent_shim_cursor(aid, 10).expect("seed shim cursor");
        s1.enqueue_agent_prompt(aid, qid, "R12-03 full prompt", "R12-03 full prompt", &[])
            .expect("enq a");
        s1.execute_raw_sql_batch(
            "CREATE TABLE r12_p (id INTEGER PRIMARY KEY);
                 CREATE TABLE r12_c (pid INTEGER NOT NULL REFERENCES r12_p(id) DEFERRABLE INITIALLY DEFERRED);
                 CREATE TRIGGER r12_a_block_up AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r12_03_full' AND NEW.event_type = 'user_prompt'
                 BEGIN INSERT INTO r12_c(pid) VALUES (999); END;",
        )
        .expect("trigger a");

        let orch1 = AgentOrchestrator::new(
            dir_a.clone(),
            "host_a1".into(),
            "tok".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            Arc::clone(&s1),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(dir_a.clone()),
        )
        .await;
        let (tx1, mut rx1, _m1) = spawn_acking_mock_driver(8);
        let g1 = orch1.bump_generation(aid).await;
        let d1 = tokio::spawn(async {});
        let persisted_shim_seq = Arc::new(AtomicU64::new(10));
        orch1.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: g1,
                cmd_tx: tx1,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: d1.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::clone(&persisted_shim_seq),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );

        orch1
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("Phase C1 must fail under trigger");
        let tid = match rx1.try_recv() {
            Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
            other => panic!("expected SendPrompt, got {other:?}"),
        };

        for i in 1..=4097usize {
            orch1
                .ingest_driver_event(
                    aid,
                    g1,
                    DriverEvent::AssistantText {
                        item_id: format!("r12_a_{i}"),
                        text: format!("r12_tail-{i}"),
                        streaming: false,
                    },
                )
                .await;
        }
        let spill_a = spill_jsonl_path(&dir_a.join(".orbit_turn_spills"), aid, &mid);
        let man_a = spill_manifest_path(&dir_a.join(".orbit_turn_spills"), aid, &mid);
        let bak_a = spill_a.with_extension("jsonl.bak");
        std::fs::rename(&spill_a, &bak_a).expect("swap jsonl");
        std::fs::create_dir(&spill_a).expect("dir blocker");

        // Ingest 4,098..=4,105 while JSONL is blocked! Under R13-02, `persisted_shim_seq` is
        // consumer-owned and never mutated by the provider, so it stays at 10 while
        // `pending_spill` is unflushed.
        for i in 4098..=4105usize {
            orch1
                .ingest_driver_event(
                    aid,
                    g1,
                    DriverEvent::AssistantText {
                        item_id: format!("r12_a_{i}"),
                        text: format!("r12_tail-{i}"),
                        streaming: false,
                    },
                )
                .await;
        }
        {
            let tracker = orch1.unfinalized_prompts.read().await;
            assert!(
                tracker.has_unflushed_in_memory_events(aid),
                "R12-03: unflushed pending_spill MUST freeze upstream shim_seq cursor"
            );
            let buf = tracker
                .buffered_events
                .get(&(aid.to_string(), tid))
                .expect("buf a");
            assert_eq!(buf.spilled_count, 4097);
            assert_eq!(buf.pending_spill.len(), 8);
        }
        orch1.flush_all_shim_cursors().await;
        assert_eq!(
            s1.get_agent_shim_cursor(aid),
            Some(10),
            "R12-03: shim cursor MUST NOT advance to 999 while pending_spill is unflushed"
        );

        // Unblock SQLite UserPrompt while JSONL is STILL blocked by directory!
        {
            let fs = OrbitStore::open(&db_a).expect("fs a");
            fs.execute_raw_sql_batch("DROP TRIGGER r12_a_block_up;")
                .expect("drop trigger a");
        }
        let err_first = orch1
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("R12-03: directory-blocked JSONL MUST fail first flush");
        let err_first_lower = err_first.to_string().to_ascii_lowercase();
        assert!(
            err_first_lower.contains("directory")
                || err_first_lower.contains("21")
                || err_first_lower.contains("access is denied")
                || err_first_lower.contains("os error 5"),
            "expected directory/access I/O error, got: {err_first}"
        );

        // Drop old orchestrator & store completely (simulating daemon crash/restart!).
        d1.abort();
        drop(orch1);
        drop(s1);

        // Independent WAL verification: queue=1, required_spill_count=4,105, SQLite tail has 8 rows!
        {
            let wal = OrbitStore::open(&db_a).expect("wal a");
            assert_eq!(
                wal.get_agent(aid)
                    .expect("ag")
                    .expect("ag")
                    .queued_prompts
                    .len(),
                1
            );
            let cp = wal
                .get_turn_replay_checkpoint(aid, &mid)
                .expect("cp")
                .expect("cp present");
            assert_eq!(cp.required_spill_count, 4105);
            let tail = wal
                .load_turn_replay_tail_after(aid, &mid, 4097)
                .expect("tail");
            assert_eq!(tail.len(), 8);
            assert_eq!(tail[0].spill_index, 4098);
            assert_eq!(tail[7].spill_index, 4105);
        }

        // Restore original 4,097-record JSONL (still ONLY 4,097 lines on disk!)
        std::fs::remove_dir(&spill_a).expect("rm dir blocker");
        std::fs::rename(&bak_a, &spill_a).expect("restore 4097 jsonl");

        // Brand-new orchestrator retries -> MUST recover ALL 4,105/4,105 replies cleanly!
        let s2 = Arc::new(OrbitStore::open(&db_a).expect("open db_a 2"));
        let orch2 = AgentOrchestrator::new(
            dir_a.clone(),
            "host_a2".into(),
            "tok".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            Arc::clone(&s2),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(dir_a.clone()),
        )
        .await;
        orch2
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect("R12-03 restart retry MUST recover all 4,105 replies");

        let (evs_done, _) = s2.fetch_timeline_since(aid, 0, 10000).expect("tl done");
        assert_eq!(evs_done.len(), 4106, "1 UserPrompt + EXACT 4,105 replies");
        for (offset, ev) in evs_done.iter().skip(1).enumerate() {
            let idx = offset + 1;
            assert!(
                matches!(
                    &ev.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } if text == &format!("r12_tail-{idx}")
                ),
                "R12-03 reply #{idx} mismatch: {:?}",
                ev.payload
            );
        }
        assert!(
            s2.get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .is_empty(),
            "queue MUST be empty after full 4,105/4,105 recovery"
        );
        assert!(
            s2.get_turn_replay_checkpoint(aid, &mid)
                .expect("cp")
                .is_none()
        );
        assert!(
            s2.load_turn_replay_tail_after(aid, &mid, 0)
                .expect("tail cleared")
                .is_empty()
        );
        assert!(!spill_a.exists() && !man_a.exists());
    }

    // --- Part B: Completeness gate — missing SQLite tail rows MUST refuse to settle! ---
    {
        let aid = "ag_r12_03_missing";
        let qid = "q_r12_03_missing";
        let mid = format!("u_q_{qid}");
        let dir_b = home_dir.join("part_b");
        std::fs::create_dir_all(&dir_b).expect("mkdir part_b");
        let db_b = dir_b.join("orbit.db");
        let s1 = Arc::new(OrbitStore::open(&db_b).expect("open db_b"));
        s1.upsert_workspace(&mk_ws(&dir_b)).expect("ws b");
        s1.upsert_agent(&mk_agent(aid, &dir_b), None).expect("ag b");
        s1.enqueue_agent_prompt(
            aid,
            qid,
            "R12-03 missing prompt",
            "R12-03 missing prompt",
            &[],
        )
        .expect("enq b");
        s1.execute_raw_sql_batch(
            "CREATE TABLE r12_bp (id INTEGER PRIMARY KEY);
                 CREATE TABLE r12_bc (pid INTEGER NOT NULL REFERENCES r12_bp(id) DEFERRABLE INITIALLY DEFERRED);
                 CREATE TRIGGER r12_b_block_up AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r12_03_missing' AND NEW.event_type = 'user_prompt'
                 BEGIN INSERT INTO r12_bc(pid) VALUES (999); END;",
        )
        .expect("trigger b");

        let orch1 = AgentOrchestrator::new(
            dir_b.clone(),
            "host_b1".into(),
            "tok".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            Arc::clone(&s1),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(dir_b.clone()),
        )
        .await;
        let (tx1, mut rx1, _m1) = spawn_acking_mock_driver(8);
        let g1 = orch1.bump_generation(aid).await;
        let d1 = tokio::spawn(async {});
        orch1.live_agents.write().await.insert(
            aid.into(),
            LiveAgentEntry {
                generation: g1,
                cmd_tx: tx1,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: d1.abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        orch1
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("Phase C1 b must fail");
        let _ = rx1.try_recv().expect("send b");
        for i in 1..=4097usize {
            orch1
                .ingest_driver_event(
                    aid,
                    g1,
                    DriverEvent::AssistantText {
                        item_id: format!("r12_b_{i}"),
                        text: format!("r12_miss-{i}"),
                        streaming: false,
                    },
                )
                .await;
        }
        let spill_b = spill_jsonl_path(&dir_b.join(".orbit_turn_spills"), aid, &mid);
        let man_b = spill_manifest_path(&dir_b.join(".orbit_turn_spills"), aid, &mid);
        let bak_b = spill_b.with_extension("jsonl.bak");
        std::fs::rename(&spill_b, &bak_b).expect("swap b");
        std::fs::create_dir(&spill_b).expect("dir b");
        for i in 4098..=4105usize {
            orch1
                .ingest_driver_event(
                    aid,
                    g1,
                    DriverEvent::AssistantText {
                        item_id: format!("r12_b_{i}"),
                        text: format!("r12_miss-{i}"),
                        streaming: false,
                    },
                )
                .await;
        }
        {
            let fs = OrbitStore::open(&db_b).expect("fs b");
            fs.execute_raw_sql_batch("DROP TRIGGER r12_b_block_up;")
                .expect("drop trigger b");
        }
        orch1
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("blocked b flush must fail");
        d1.abort();
        drop(orch1);
        drop(s1);

        // Restore 4,097-record JSONL, then delete SQLite tail rows to simulate lost tail records!
        std::fs::remove_dir(&spill_b).expect("rm dir b");
        std::fs::rename(&bak_b, &spill_b).expect("restore b");
        {
            let fs = OrbitStore::open(&db_b).expect("fs b del");
            fs.execute_raw_sql_batch(
                "DELETE FROM pending_turn_replay_tail WHERE agent_id = 'ag_r12_03_missing';",
            )
            .expect("delete tail rows");
        }

        let s2 = Arc::new(OrbitStore::open(&db_b).expect("open db_b 2"));
        let orch2 = AgentOrchestrator::new(
            dir_b.clone(),
            "host_b2".into(),
            "tok".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            Arc::clone(&s2),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(dir_b.clone()),
        )
        .await;
        let err_incomplete = orch2
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err(
                "R12-03 completeness gate MUST fail when required tail records are missing",
            );
        assert!(
            err_incomplete
                .to_string()
                .contains("incomplete turn spill replay"),
            "expected completeness error, got: {err_incomplete}"
        );
        assert_eq!(
            s2.get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .len(),
            1,
            "R12-03: queue item MUST stay preserved when tail records are missing"
        );
        let cp = s2
            .get_turn_replay_checkpoint(aid, &mid)
            .expect("cp")
            .expect("cp preserved");
        assert_eq!(cp.committed_spill_count, 4097);
        assert_eq!(cp.required_spill_count, 4105);
        assert!(spill_b.exists() && man_b.exists());
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Lightweight zero-dependency Python pipe shim used by `orbit-daemon` unit tests when
/// `target/debug/orbit` is not prebuilt (e.g. `cargo test --workspace --lib --bins` on Linux CI).
#[cfg(unix)]
fn write_test_acp_pipe_shim(home_dir: &Path) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;

    let shim_path = home_dir.join("test_acp_pipe_shim.py");
    std::fs::write(
        &shim_path,
        r#"#!/usr/bin/env python3
import json, os, socket, subprocess, sys, threading

args = sys.argv[1:]
sock_path = None
for i, a in enumerate(args):
    if a == "--socket" and i + 1 < len(args):
        sock_path = args[i + 1]
if not sock_path:
    sys.exit(2)

spec = json.loads(sys.stdin.read())
child_env = os.environ.copy()
for k, v in (spec.get("env") or {}).items():
    child_env[str(k)] = str(v)

cmd = [spec["program"], *(spec.get("args") or [])]
proc = subprocess.Popen(
    cmd,
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.DEVNULL,
    cwd=spec.get("cwd") or None,
    env=child_env,
    text=True,
    bufsize=1,
)

if os.path.exists(sock_path):
    os.unlink(sock_path)
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
os.chmod(sock_path, 0o600)
srv.listen(4)

conn = None
try:
    conn, _ = srv.accept()
    rf = conn.makefile("r", encoding="utf-8", buffering=1)
    wf = conn.makefile("w", encoding="utf-8", buffering=1)
    write_lock = threading.Lock()
    seq = [0]
    attached = threading.Event()
    stop_evt = threading.Event()

    def send_frame(obj):
        with write_lock:
            if stop_evt.is_set():
                return
            try:
                wf.write(json.dumps(obj) + "\n")
                wf.flush()
            except Exception:
                stop_evt.set()

    def pump_stdout():
        attached.wait()
        try:
            assert proc.stdout is not None
            for raw in proc.stdout:
                if stop_evt.is_set():
                    break
                seq[0] += 1
                send_frame({
                    "type": "stdout_line",
                    "seq": seq[0],
                    "line": raw.rstrip("\r\n"),
                })
        except Exception:
            pass
        code = proc.poll()
        if code is None:
            try:
                code = proc.wait(timeout=0.5)
            except Exception:
                code = None
        send_frame({"type": "exited", "code": code})

    t = threading.Thread(target=pump_stdout, daemon=True)
    t.start()

    for line in rf:
        line = line.strip()
        if not line:
            continue
        frame = json.loads(line)
        kind = frame.get("type")
        if kind == "attach":
            send_frame({
                "type": "attach_ack",
                "latest_seq": seq[0],
                "earliest_buffered_seq": 0,
                "dispatched_prompts": [],
                "prompt_tracking": False,
                "tracking_truncated": False,
                "write_stdin_ack_supported": True,
                "write_idempotency_supported": False,
                "shim_instance_id": f"test_pipe_shim_{os.getpid()}",
                "control_tracking": False,
            })
            attached.set()
        elif kind == "write_stdin":
            ack_id = frame.get("write_ack_id")
            ok = False
            err_msg = None
            try:
                assert proc.stdin is not None
                proc.stdin.write(frame["line"] + "\n")
                proc.stdin.flush()
                ok = True
            except Exception as e:
                err_msg = str(e)
            if ack_id:
                ack = {
                    "type": "write_stdin_ack",
                    "write_ack_id": ack_id,
                    "ok": ok,
                    "confirmed_failed": not ok,
                }
                if err_msg is not None:
                    ack["error"] = err_msg
                send_frame(ack)
        elif kind == "kill":
            send_frame({"type": "exited", "code": 0})
            break
    stop_evt.set()
finally:
    try:
        if proc.stdin is not None:
            proc.stdin.close()
    except Exception:
        pass
    try:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=1.0)
            except Exception:
                proc.kill()
                proc.wait(timeout=1.0)
    except Exception:
        pass
    try:
        if conn is not None:
            conn.close()
    except Exception:
        pass
    try:
        srv.close()
    except Exception:
        pass
    try:
        if os.path.exists(sock_path):
            os.unlink(sock_path)
    except Exception:
        pass
"#,
    )
    .expect("write test_acp_pipe_shim.py");
    std::fs::set_permissions(&shim_path, std::fs::Permissions::from_mode(0o755))
        .expect("chmod test_acp_pipe_shim.py");
    shim_path
}

/// Regression test for R13-01 (natural exit + immediate `get_or_resume_driver` MUST wait for
/// the old `ingest_task` to drain already-queued `evt_rx` replies into SQLite before bumping
/// generation and launching a fresh driver) and R13-02 (consumer-owned `persisted_shim_seq`
/// watermark advanced strictly by ordered `DriverEvent::ShimFrameBoundary` barriers AFTER
/// consumption & persistence, so `flush_all_shim_cursors` NEVER overtakes unconsumed `evt_rx`
/// frames OR unflushed `pending_spill` frames).
#[cfg(unix)]
#[tokio::test]
async fn r13_01_and_r13_02_natural_exit_drain_and_consumer_shim_cursor_watermark() {
    use orbit_protocol::{AcpAgentSource, AcpAgentSpec};
    use orbit_shim::{ShimFrame, ShimListener, ShimWriteHalf};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id: String = Uuid::new_v4().simple().to_string()[..8].to_string();
    let home_dir = std::env::temp_dir().join(format!("o_r13_{short_id}"));
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    let db_path = home_dir.join("orbit.db");
    let store = Arc::new(OrbitStore::open(&db_path).expect("open r13 db"));
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r13".into(),
            title: "R13 WS".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws r13");

    let r13_acp_sh = home_dir.join("r13_mock_acp.sh");
    std::fs::write(
        &r13_acp_sh,
        "#!/bin/sh\nwhile IFS= read -r line; do\n  id=$(printf '%s\\n' \"$line\" | sed -n 's/.*\"id\":\\([0-9][0-9]*\\).*/\\1/p')\n  case \"$line\" in\n    *'\"method\":\"initialize\"'*)\n      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"protocolVersion\":1}}\\n' \"$id\"\n      ;;\n    *'\"method\":\"session/load\"'*)\n      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"sessionId\":\"sess_r13\"}}\\n' \"$id\"\n      ;;\n    *'\"method\":\"session/new\"'*)\n      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"sessionId\":\"sess_r13\"}}\\n' \"$id\"\n      ;;\n    *'\"method\":\"session/prompt\"'*)\n      printf '{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess_r13\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"final-reply-B-r13\"}}}}\\n'\n      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"stopReason\":\"end_turn\"}}\\n' \"$id\"\n      ;;\n  esac\ndone\n",
    )
    .expect("write r13_mock_acp.sh");
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&r13_acp_sh, std::fs::Permissions::from_mode(0o755))
            .expect("chmod r13_mock_acp.sh");
    }

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        AcpAgentSpec {
            id: "r13-mock-acp".into(),
            name: "R13 Mock ACP".into(),
            description: "Deterministic local ACP stub for R13".into(),
            command: r13_acp_sh.to_string_lossy().to_string(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("register r13 custom acp");

    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_r13".into(),
        "tok".into(),
        Arc::new(RwLock::new(0u16)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(home_dir.clone()),
    )
    .await;
    *orch.orbit_exe_override.write().expect("orbit_exe_override") =
        Some(write_test_acp_pipe_shim(&home_dir));

    let mk_acp_agent = |id: &str| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_r13".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        title: id.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r13-mock-acp".into()),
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

    async fn send_frame(wh: &mut ShimWriteHalf, frame: &ShimFrame) {
        let mut enc = serde_json::to_string(frame).expect("enc r13 frame");
        enc.push('\n');
        let _ = wh.write_all(enc.as_bytes()).await;
    }

    let spawn_mock_acp = |sock_path: PathBuf| {
        let (started_tx, started_rx) = mpsc::channel::<String>(8);
        let (release_tx, mut release_rx) = mpsc::channel::<(String, bool)>(8);
        let _ = std::fs::remove_file(&sock_path);
        let task = tokio::spawn(async move {
            let listener = ShimListener::bind(&sock_path).await.expect("bind r13 shim");
            let stream = listener.accept().await.expect("accept r13 shim");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;
            let mut inflight: Option<serde_json::Value> = None;

            loop {
                tokio::select! {
                    Some((reply, exit_after)) = release_rx.recv() => {
                        if let Some(pid) = inflight.take() {
                            let upd = serde_json::json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": "sess_r13",
                                    "update": {
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": { "type": "text", "text": reply }
                                    }
                                }
                            });
                            send_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: upd.to_string() }).await;
                            seq += 1;
                            let done = serde_json::json!({
                                "jsonrpc": "2.0",
                                "id": pid,
                                "result": { "stopReason": "end_turn" }
                            });
                            send_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: done.to_string() }).await;
                            seq += 1;
                            if exit_after {
                                send_frame(&mut wh, &ShimFrame::Exited { code: Some(0) }).await;
                                break;
                            }
                        }
                    }
                    maybe_line = lines.next_line() => {
                        let Ok(Some(raw_line)) = maybe_line else { break; };
                        let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw_line) else { continue; };
                        match frame {
                            ShimFrame::Attach { .. } => {
                                send_frame(&mut wh, &ShimFrame::AttachAck { latest_seq: seq.saturating_sub(1), earliest_buffered_seq: 0, dispatched_prompts: Vec::new(), prompt_tracking: false, tracking_truncated: false, evicted_through_seq: None, write_stdin_ack_supported: false, write_idempotency_supported: false, shim_instance_id: None, exit_ledger_path: None, dispatched_control_ids: Vec::new(), control_tracking: false }).await;
                            }
                            ShimFrame::Kill => {
                                send_frame(&mut wh, &ShimFrame::Exited { code: Some(0) }).await;
                                break;
                            }
                            ShimFrame::WriteStdin { line, .. } => {
                                let Ok(req) = serde_json::from_str::<serde_json::Value>(&line) else { continue; };
                                match req.get("method").and_then(|v| v.as_str()).unwrap_or("") {
                                    "initialize" => {
                                        let r = serde_json::json!({
                                            "jsonrpc": "2.0",
                                            "id": req["id"],
                                            "result": { "protocolVersion": 1 }
                                        });
                                        send_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: r.to_string() }).await;
                                        seq += 1;
                                    }
                                    "session/new" => {
                                        let r = serde_json::json!({
                                            "jsonrpc": "2.0",
                                            "id": req["id"],
                                            "result": { "sessionId": "sess_r13" }
                                        });
                                        send_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: r.to_string() }).await;
                                        seq += 1;
                                    }
                                    "session/prompt" => {
                                        let text = req
                                            .pointer("/params/prompt/0/text")
                                            .and_then(|v| v.as_str())
                                            .unwrap_or("")
                                            .to_string();
                                        if text.contains("SLOW_") {
                                            let think = serde_json::json!({
                                                "jsonrpc": "2.0",
                                                "method": "session/update",
                                                "params": {
                                                    "sessionId": "sess_r13",
                                                    "update": {
                                                        "sessionUpdate": "agent_thought_chunk",
                                                        "content": { "type": "text", "text": "thinking-r13" }
                                                    }
                                                }
                                            });
                                            send_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: think.to_string() }).await;
                                            seq += 1;
                                            inflight = Some(req["id"].clone());
                                            let _ = started_tx.send(text).await;
                                        } else {
                                            let upd = serde_json::json!({
                                                "jsonrpc": "2.0",
                                                "method": "session/update",
                                                "params": {
                                                    "sessionId": "sess_r13",
                                                    "update": {
                                                        "sessionUpdate": "agent_message_chunk",
                                                        "content": { "type": "text", "text": "final-reply-B-r13" }
                                                    }
                                                }
                                            });
                                            send_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: upd.to_string() }).await;
                                            seq += 1;
                                            let done = serde_json::json!({
                                                "jsonrpc": "2.0",
                                                "id": req["id"],
                                                "result": { "stopReason": "end_turn" }
                                            });
                                            send_frame(&mut wh, &ShimFrame::StdoutLine { seq: Some(seq), line: done.to_string() }).await;
                                            seq += 1;
                                        }
                                    }
                                    _ => {}
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
        });
        (task, started_rx, release_tx)
    };

    // --- Part 1 (R13-01): Natural exit while `ingest_task` is paused + immediate `get_or_resume_driver` ---
    {
        let aid = "ag_r13_01";
        let summary = mk_acp_agent(aid);
        store
            .upsert_agent(&summary, None)
            .expect("upsert ag_r13_01");
        let sock = orch.shim_socket_path("a", aid).expect("sock r13_01");
        let (srv1, mut started1, release1) = spawn_mock_acp(sock.clone());
        for _ in 0..40 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let gen1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &summary,
            PathBuf::from("/bin/true"),
            None,
            None,
            false,
            None,
            true,
            gen1,
        )
        .await
        .expect("spawn r13_01 gen1");
        for _ in 0..80 {
            if store.get_persistence_ref(aid).ok().flatten().is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }

        orch.send_prompt_with_options(
            aid,
            "SLOW_A_R13_01".into(),
            Some("SLOW_A_R13_01".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r13_01_a".into()),
        )
        .await
        .expect("send SLOW_A_R13_01");
        tokio::time::timeout(Duration::from_secs(3), started1.recv())
            .await
            .expect("started1 timeout")
            .expect("started1");

        // Pause `ingest_task` via generation write lock while peer sends final reply + Exited(0).
        let gen_guard = orch.test_generation_pause_lock.write().await;
        release1
            .send(("final-reply-A-r13-01".into(), true))
            .await
            .expect("release1 with exit");

        // Wait until old `cmd_tx` is closed while `ingest_task` is STILL paused on `gen_guard`.
        for _ in 0..100 {
            if orch
                .live_agents
                .read()
                .await
                .get(aid)
                .is_some_and(|e| e.cmd_tx.is_closed())
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert!(
            orch.live_agents
                .read()
                .await
                .get(aid)
                .is_some_and(|e| e.cmd_tx.is_closed()),
            "old cmd_tx MUST be closed after natural provider exit"
        );
        {
            let wal = OrbitStore::open(&db_path).expect("wal before resume");
            let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl");
            let a_cnt = evs
                .iter()
                .filter(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. }
                            if text == "final-reply-A-r13-01"
                    )
                })
                .count();
            assert_eq!(a_cnt, 0, "reply A must still sit unconsumed in evt_rx");
        }

        // Invoke production `get_or_resume_driver` BEFORE releasing `ingest_task`!
        let orch_res = Arc::clone(&orch);
        let resume_task = tokio::spawn(async move { orch_res.get_or_resume_driver(aid).await });
        tokio::time::sleep(Duration::from_millis(40)).await;
        assert!(
            !resume_task.is_finished(),
            "R13-01: get_or_resume_driver MUST wait for ingest_task drain instead of aborting immediately"
        );

        // Release `ingest_task`: it drains reply A + Exited(0) to SQLite, removes live entry,
        // wakes `done_notify`, and lets `get_or_resume_driver` launch the new generation and
        // return a live `Ok(new_cmd_tx)` (N14-01: assert BOTH timeout and inner Result layers!).
        drop(gen_guard);
        let resumed_tx = tokio::time::timeout(Duration::from_secs(10), resume_task)
            .await
            .expect("R13-01: get_or_resume_driver must finish after ingest_task drains")
            .expect("R13-01: resume_task join")
            .expect("N14-01: get_or_resume_driver MUST return Ok(live_sender)");
        assert!(
            !resumed_tx.is_closed(),
            "N14-01: sender returned by get_or_resume_driver MUST be live"
        );
        let _ = tokio::time::timeout(Duration::from_secs(2), srv1).await;

        // Independent WAL check: reply A MUST be persisted (1 row!) and bound to turn A!
        let prompt_a_tid = {
            let wal = OrbitStore::open(&db_path).expect("wal after resume");
            let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl");
            let prompt_a_tid = evs
                .iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::UserPrompt { text, .. } if text == "SLOW_A_R13_01" => {
                        e.turn_id.clone()
                    }
                    _ => None,
                })
                .expect("prompt A tid");
            let a_replies: Vec<_> = evs
                .iter()
                .filter(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. }
                            if text == "final-reply-A-r13-01"
                    )
                })
                .collect();
            assert_eq!(
                a_replies.len(),
                1,
                "R13-01: natural exit + immediate get_or_resume_driver MUST preserve A's final reply"
            );
            assert_eq!(a_replies[0].turn_id, Some(prompt_a_tid.clone()));
            prompt_a_tid
        };
        let gen_after_resume = orch.current_generation(aid).await;
        assert!(
            gen_after_resume > gen1,
            "generation MUST advance after natural-exit drain completes"
        );

        // N14-01: Send prompt B through the EXACT SAME resumed generation returned by
        // `get_or_resume_driver` (no manual respawn or generation bump!).
        orch.send_prompt_with_options(
            aid,
            "NEXT_B_R13_01".into(),
            Some("NEXT_B_R13_01".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r13_01_b".into()),
        )
        .await
        .expect("send NEXT_B_R13_01 on resumed generation");
        assert_eq!(
            orch.current_generation(aid).await,
            gen_after_resume,
            "N14-01: prompt B MUST reuse the live generation returned by get_or_resume_driver"
        );
        for _ in 0..150 {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl b");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "final-reply-B-r13"
                )
            }) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let wal = OrbitStore::open(&db_path).expect("wal final r13_01");
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl final");
        let prompt_b_tid = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "NEXT_B_R13_01" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("prompt B tid");
        assert_ne!(prompt_a_tid, prompt_b_tid);
        assert!(
            evs.iter().any(|e| matches!(
                &e.payload,
                TimelinePayload::AssistantMessage { text, streaming: false, .. }
                    if text == "final-reply-A-r13-01"
            ) && e.turn_id.as_deref() == Some(prompt_a_tid.as_str())),
            "reply A must remain persisted on turn A"
        );
        assert!(
            evs.iter().any(|e| matches!(
                &e.payload,
                TimelinePayload::AssistantMessage { text, streaming: false, .. }
                    if text == "final-reply-B-r13"
            ) && e.turn_id.as_deref() == Some(prompt_b_tid.as_str())),
            "reply B must be persisted on turn B via the resumed generation"
        );
        orch.stop_and_wait_driver(aid).await;
        orbit_shim::kill_existing_shim(&sock).await;
    }

    // --- Part 2 (R13-02 Probe 1): Unconsumed frames in `evt_tx` MUST NOT advance cursor on shutdown ---
    {
        let aid = "ag_r13_02_p1";
        let summary = mk_acp_agent(aid);
        store.upsert_agent(&summary, None).expect("upsert p1");
        let sock = orch.shim_socket_path("a", aid).expect("sock p1");
        let (srv, mut started, release) = spawn_mock_acp(sock.clone());
        for _ in 0..40 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let gen1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &summary,
            PathBuf::from("/bin/true"),
            None,
            None,
            false,
            None,
            true,
            gen1,
        )
        .await
        .expect("spawn p1");
        for _ in 0..100 {
            if store.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(2), "boot cursor = 2");

        orch.send_prompt_with_options(
            aid,
            "SLOW_A_R13_02_P1".into(),
            Some("SLOW_A_R13_02_P1".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r13_02_p1_a".into()),
        )
        .await
        .expect("send p1");
        tokio::time::timeout(Duration::from_secs(3), started.recv())
            .await
            .expect("started p1 timeout")
            .expect("started p1");
        // Wait until frame 3 (`thinking-r13`) has flushed through StreamingEventBuffer (65ms)
        // and persisted its boundary cursor = 3.
        for _ in 0..100 {
            if store.get_agent_shim_cursor(aid) == Some(3) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(
            store.get_agent_shim_cursor(aid),
            Some(3),
            "frame 3 boundary must persist once thinking chunk flushes"
        );

        // Pause `ingest_task`, let provider receive frames 4 & 5 into `evt_tx`, and flush cursors!
        let gen_guard = orch.test_generation_pause_lock.write().await;
        release
            .send(("actual-ACP-A-r13-02".into(), false))
            .await
            .expect("release p1");
        tokio::time::sleep(Duration::from_millis(80)).await;

        orch.flush_all_shim_cursors().await;
        {
            let wal = OrbitStore::open(&db_path).expect("wal p1 paused");
            assert_eq!(
                wal.get_agent_shim_cursor(aid),
                Some(3),
                "R13-02 Probe 1: flush_all_shim_cursors MUST NOT advance past unconsumed frames 4..5"
            );
            let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl p1 paused");
            assert!(
                !evs.iter().any(|e| matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "actual-ACP-A-r13-02"
                )),
                "reply must still be unconsumed while paused"
            );
        }

        // Release `ingest_task`: reply persists (1 row) AND cursor advances to 5!
        drop(gen_guard);
        for _ in 0..100 {
            if store.get_agent_shim_cursor(aid) == Some(5) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        {
            let wal = OrbitStore::open(&db_path).expect("wal p1 resumed");
            assert_eq!(wal.get_agent_shim_cursor(aid), Some(5));
            let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl p1 resumed");
            assert_eq!(
                evs.iter()
                    .filter(|e| matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. }
                            if text == "actual-ACP-A-r13-02"
                    ))
                    .count(),
                1
            );
        }
        orch.stop_and_wait_driver(aid).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), srv).await;
    }

    // --- Part 3 (R13-02 Probe 2): Phase C1 blocked + directory-blocked JSONL MUST keep cursor at 2 ---
    {
        let aid = "ag_r13_02_p2";
        let qid = "q_r13_02_p2";
        let mid = format!("u_q_{qid}");
        let summary = mk_acp_agent(aid);
        store.upsert_agent(&summary, None).expect("upsert p2");
        let sock = orch.shim_socket_path("a", aid).expect("sock p2");
        let (srv, mut started, release) = spawn_mock_acp(sock.clone());
        for _ in 0..40 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let gen1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &summary,
            PathBuf::from("/bin/true"),
            None,
            None,
            false,
            None,
            true,
            gen1,
        )
        .await
        .expect("spawn p2");
        for _ in 0..100 {
            if store.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(2));

        store
            .enqueue_agent_prompt(aid, qid, "SLOW_A_R13_02_P2", "SLOW_A_R13_02_P2", &[])
            .expect("enq p2");
        store
            .execute_raw_sql_batch(
                "CREATE TABLE r13_p2_p (id INTEGER PRIMARY KEY);
                     CREATE TABLE r13_p2_c (pid INTEGER NOT NULL REFERENCES r13_p2_p(id) DEFERRABLE INITIALLY DEFERRED);
                     CREATE TRIGGER r13_p2_block_up AFTER INSERT ON timeline_events
                     WHEN NEW.agent_id = 'ag_r13_02_p2' AND NEW.event_type = 'user_prompt'
                     BEGIN INSERT INTO r13_p2_c(pid) VALUES (999); END;",
            )
            .expect("trigger p2");

        orch.flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("Phase C1 fails under trigger");
        tokio::time::timeout(Duration::from_secs(3), started.recv())
            .await
            .expect("started p2 timeout")
            .expect("started p2");

        for i in 1..=4097usize {
            orch.ingest_driver_event(
                aid,
                gen1,
                DriverEvent::AssistantText {
                    item_id: format!("r13_p2_{i}"),
                    text: format!("r13_p2_body-{i}"),
                    streaming: false,
                },
            )
            .await;
        }
        let spill = spill_jsonl_path(&home_dir.join(".orbit_turn_spills"), aid, &mid);
        let bak = spill.with_extension("jsonl.bak");
        std::fs::rename(&spill, &bak).expect("swap p2 jsonl");
        std::fs::create_dir(&spill).expect("p2 dir blocker");

        // Emit final 2 frames (seq 4 & 5) from mock ACP while JSONL is directory-blocked!
        release
            .send(("late-acp-p2-reply".into(), false))
            .await
            .expect("release p2");
        tokio::time::sleep(Duration::from_millis(120)).await;
        orch.flush_all_shim_cursors().await;

        {
            let wal = OrbitStore::open(&db_path).expect("wal p2");
            let cur = wal.get_agent_shim_cursor(aid);
            assert!(
                matches!(cur, Some(2 | 3)),
                "R13-02 Probe 2: shim cursor MUST NOT advance past blocked pending_spill frames 4/5 (got {cur:?}; frame 3 was already durably spilled before the directory blocker)"
            );
        }

        orch.stop_and_wait_driver(aid).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), srv).await;
        let _ = std::fs::remove_dir(&spill);
        let _ = std::fs::rename(&bak, &spill);
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Regression test for R13-03: `flush_all_shim_cursors` reads ONLY consumer-owned
/// `persisted_shim_seq` under `live_agents.read()` (zero lock on `unfinalized_prompts`),
/// eliminating the 3-way deadlock across protective flush (`live_agents.read()` ->
/// `unfinalized_prompts.write()`), `stop_and_wait_driver` (queued on `live_agents.write()`),
/// and `flush_all_shim_cursors`.
#[tokio::test]
async fn r13_03_dispatch_stop_and_flush_shim_cursors_no_three_way_deadlock() {
    let home_dir =
        std::env::temp_dir().join(format!("orbit_r13_03_test_{}", Uuid::new_v4().simple()));
    std::fs::create_dir_all(&home_dir).expect("mkdir r13_03");
    let db_path = home_dir.join("orbit.db");
    let store = Arc::new(OrbitStore::open(&db_path).expect("open r13_03 db"));
    let now = Utc::now();
    let aid = "ag_r13_03";
    let qid = "q_r13_03";
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r13_03".into(),
            title: "R13-03 WS".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: aid.into(),
                workspace_id: "ws_r13_03".into(),
                cwd: home_dir.to_string_lossy().to_string(),
                title: aid.into(),
                provider: ProviderKind::Acp,
                acp_agent_id: Some("r13-03-never-spawn".into()),
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Auto,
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
            },
            None,
        )
        .expect("ag");
    store
        .enqueue_agent_prompt(aid, qid, "R13-03 prompt", "R13-03 prompt", &[])
        .expect("enq");

    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_r13_03".into(),
        "tok".into(),
        Arc::new(RwLock::new(0u16)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(home_dir.clone()),
    )
    .await;

    let (cmd_tx, mut cmd_rx, _mock_driver) = spawn_acking_mock_driver(8);
    let gen1 = orch.bump_generation(aid).await;
    let done_notify = Arc::new(tokio::sync::Notify::new());
    let dummy = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        aid.into(),
        LiveAgentEntry {
            generation: gen1,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::clone(&done_notify),
            ingest_abort: dummy.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(42)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // Sub-check A: `flush_all_shim_cursors` MUST complete immediately even while
    // `unfinalized_prompts.write()` is held (proving it never acquires `unfinalized_prompts`).
    {
        let _hold_unfin = orch.unfinalized_prompts.write().await;
        tokio::time::timeout(Duration::from_millis(500), orch.flush_all_shim_cursors())
            .await
            .expect("R13-03: flush_all_shim_cursors must NEVER block on unfinalized_prompts");
        assert_eq!(store.get_agent_shim_cursor(aid), Some(42));
    }

    // Sub-check B: Pin the exact 3-way interleaving deterministically:
    // 1. Protective flush acquires `live_agents.read()` and arrives at rendezvous #1 right
    //    before `unfinalized_prompts.write()`.
    // 2. Test acquires `unfinalized_prompts.write()`, then releases rendezvous #2 so
    //    protective flush holds `live_agents.read()` while waiting on
    //    `unfinalized_prompts.write()`.
    // 3. `stop_and_wait_driver` queues on `live_agents.write()` right behind protective flush.
    // 4. `flush_all_shim_cursors` runs concurrently (must NOT touch `unfinalized_prompts`!).
    // 5. Release `unfinalized_prompts.write()` and verify ALL THREE complete cleanly!
    let phase_b_barrier = Arc::new(tokio::sync::Barrier::new(2));
    *orch
        .protective_flush_phase_b_live_read_barrier
        .write()
        .await = Some(Arc::clone(&phase_b_barrier));

    let orch_disp = Arc::clone(&orch);
    let dispatch_task = tokio::spawn(async move {
        orch_disp
            .flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
    });

    // Rendezvous #1: `dispatch_task` holds `live_agents.read()` right before `unfinalized_prompts.write()`.
    tokio::time::timeout(Duration::from_secs(2), phase_b_barrier.wait())
        .await
        .expect("R13-03: dispatch_task must reach Phase B under live_agents.read()");
    *orch
        .protective_flush_phase_b_live_read_barrier
        .write()
        .await = None;

    // Now hold `unfinalized_prompts.write()`, then release rendezvous #2 so `dispatch_task`
    // actively queues on `unfinalized_prompts.write()` while holding `live_agents.read()`.
    let hold_unfin = orch.unfinalized_prompts.write().await;
    tokio::time::timeout(Duration::from_secs(2), phase_b_barrier.wait())
        .await
        .expect("R13-03: release dispatch_task into unfinalized_prompts.write()");
    tokio::time::sleep(Duration::from_millis(20)).await;

    let orch_stop = Arc::clone(&orch);
    let stop_task = tokio::spawn(async move {
        orch_stop.stop_and_wait_driver(aid).await;
    });
    tokio::time::sleep(Duration::from_millis(20)).await;
    assert!(
        !stop_task.is_finished(),
        "stop_and_wait_driver must be queued on live_agents.write() behind dispatch_task"
    );

    let orch_flush = Arc::clone(&orch);
    let flush_task = tokio::spawn(async move {
        orch_flush.flush_all_shim_cursors().await;
    });
    tokio::time::sleep(Duration::from_millis(20)).await;

    // Release `unfinalized_prompts.write()` and let `done_notify` wake once Shutdown arrives.
    drop(hold_unfin);
    let drainer = tokio::spawn(async move {
        while let Some(cmd) = cmd_rx.recv().await {
            if matches!(cmd, DriverCommand::Shutdown) {
                done_notify.notify_waiters();
                break;
            }
        }
    });

    let (disp_res, stop_res, flush_res) = tokio::time::timeout(Duration::from_secs(3), async {
        tokio::join!(dispatch_task, stop_task, flush_task)
    })
    .await
    .expect("R13-03: dispatch + stop_and_wait_driver + flush_all_shim_cursors MUST NOT deadlock");
    disp_res
        .expect("dispatch join")
        .expect("protective flush commits cleanly");
    stop_res.expect("stop join");
    flush_res.expect("flush join");
    let _ = tokio::time::timeout(Duration::from_secs(1), drainer).await;
    assert!(
        store
            .get_agent(aid)
            .expect("ag")
            .expect("ag")
            .queued_prompts
            .is_empty(),
        "queue must be cleared after protective flush completes"
    );

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Regression test for R13-04: A late async `persist_turn_replay_tail_fallback` transaction
/// arriving AFTER Phase C3c has deleted the `'completed_pending_cleanup'` tombstone MUST
/// verify in the same SQLite tx that `pending_prompt_dispatches` still holds the matching
/// active `(agent_id, message_id, turn_id)` intent, return `Ok(false)` without recreating
/// checkpoints or tail rows, and keep subsequent same-`message_id` retries idempotent `Ok(())`.
#[tokio::test]
async fn r13_04_late_sqlite_tail_fallback_never_recreates_cleared_checkpoint() {
    let home_dir =
        std::env::temp_dir().join(format!("orbit_r13_04_test_{}", Uuid::new_v4().simple()));
    std::fs::create_dir_all(&home_dir).expect("mkdir r13_04");
    let db_path = home_dir.join("orbit.db");
    let store = Arc::new(OrbitStore::open(&db_path).expect("open r13_04 db"));
    let now = Utc::now();
    let aid = "ag_r13_04";
    let qid = "q_r13_04";
    let mid = format!("u_q_{qid}");
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r13_04".into(),
            title: "R13-04 WS".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: aid.into(),
                workspace_id: "ws_r13_04".into(),
                cwd: home_dir.to_string_lossy().to_string(),
                title: aid.into(),
                provider: ProviderKind::Acp,
                acp_agent_id: Some("r13-03-never-spawn".into()),
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Auto,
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
            },
            None,
        )
        .expect("ag");
    store
        .enqueue_agent_prompt(aid, qid, "R13-04 prompt", "R13-04 prompt", &[])
        .expect("enq");
    store
        .execute_raw_sql_batch(
            "CREATE TABLE r13_04_p (id INTEGER PRIMARY KEY);
                 CREATE TABLE r13_04_c (pid INTEGER NOT NULL REFERENCES r13_04_p(id) DEFERRABLE INITIALLY DEFERRED);
                 CREATE TRIGGER r13_04_block_up AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r13_04' AND NEW.event_type = 'user_prompt'
                 BEGIN INSERT INTO r13_04_c(pid) VALUES (999); END;",
        )
        .expect("trigger");

    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_r13_04".into(),
        "tok".into(),
        Arc::new(RwLock::new(0u16)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(home_dir.clone()),
    )
    .await;

    let (cmd_tx, mut cmd_rx, _mock_driver) = spawn_acking_mock_driver(8);
    let gen1 = orch.bump_generation(aid).await;
    let dummy = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        aid.into(),
        LiveAgentEntry {
            generation: gen1,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    orch.flush_queued_user_prompt_now_with_policy(aid, qid, true)
        .await
        .expect_err("Phase C1 fails under trigger");
    let _tid = match cmd_rx.try_recv() {
        Ok(DriverCommand::SendPrompt { turn_id, .. }) => turn_id,
        other => panic!("expected SendPrompt, got {other:?}"),
    };

    // Spill 3 records (2 replies + terminal Idle status) onto `<hash>.jsonl` + `.manifest.json`.
    for i in 1..=2usize {
        orch.ingest_driver_event(
            aid,
            gen1,
            DriverEvent::AssistantText {
                item_id: format!("r13_04_r{i}"),
                text: format!("r13_04_reply-{i}"),
                streaming: false,
            },
        )
        .await;
    }
    orch.ingest_driver_event(aid, gen1, DriverEvent::StatusChanged(AgentStatus::Idle))
        .await;

    let spill = spill_jsonl_path(&home_dir.join(".orbit_turn_spills"), aid, &mid);
    let man = spill_manifest_path(&home_dir.join(".orbit_turn_spills"), aid, &mid);
    assert!(spill.exists() && man.exists(), "3 records must be spilled");

    // Block JSONL with directory and pause the 4th event's async SQLite fallback tx right
    // after it snapshots `sqlite_fallback` and drops `unfinalized_prompts` lock!
    let bak = spill.with_extension("jsonl.bak");
    std::fs::rename(&spill, &bak).expect("swap jsonl");
    std::fs::create_dir(&spill).expect("dir blocker");

    let barrier = Arc::new(tokio::sync::Barrier::new(2));
    *orch.fallback_tail_write_barrier.write().await = Some(Arc::clone(&barrier));
    let orch_late = Arc::clone(&orch);
    let late_ingest = tokio::spawn(async move {
        orch_late
            .ingest_driver_event(
                aid,
                gen1,
                DriverEvent::AssistantText {
                    item_id: "r13_04_r4".into(),
                    text: "r13_04_reply-4".into(),
                    streaming: false,
                },
            )
            .await;
    });
    // Rendezvous #1: `late_ingest` has snapshotted the fallback payload and dropped `tracker`.
    tokio::time::timeout(Duration::from_secs(3), barrier.wait())
        .await
        .expect("barrier #1 timeout");
    *orch.fallback_tail_write_barrier.write().await = None;

    // Restore JSONL + drop SQLite trigger, then run Phase C1->C2->C3c to full completion!
    std::fs::remove_dir(&spill).expect("rm dir blocker");
    std::fs::rename(&bak, &spill).expect("restore jsonl");
    {
        let fs = OrbitStore::open(&db_path).expect("drop trigger");
        fs.execute_raw_sql_batch("DROP TRIGGER r13_04_block_up;")
            .expect("drop r13_04 trigger");
    }
    orch.flush_queued_user_prompt_now_with_policy(aid, qid, true)
        .await
        .expect("flush completes C1->C2->C3c cleanly");
    assert!(!spill.exists() && !man.exists());

    // Rendezvous #2: release the paused late fallback transaction AFTER C3c deleted the tombstone!
    tokio::time::timeout(Duration::from_secs(3), barrier.wait())
        .await
        .expect("barrier #2 timeout");
    tokio::time::timeout(Duration::from_secs(3), late_ingest)
        .await
        .expect("late ingest timeout")
        .expect("late ingest join");

    // Independent WAL check: NO recreated checkpoint and NO orphaned tail rows!
    {
        let wal = OrbitStore::open(&db_path).expect("wal after late fallback");
        assert!(
            wal.get_turn_replay_checkpoint(aid, &mid)
                .expect("cp")
                .is_none(),
            "R13-04: late fallback MUST NOT recreate cleared checkpoint"
        );
        assert!(
            wal.load_turn_replay_tail_after(aid, &mid, 0)
                .expect("tail")
                .is_empty(),
            "R13-04: late fallback MUST NOT insert orphan tail records"
        );
        assert!(
            wal.get_pending_prompt_dispatch(aid, &mid)
                .expect("disp")
                .is_none()
        );
    }

    // Subsequent ordinary `send_prompt_with_options` with the SAME stable `message_id` MUST
    // succeed idempotently (`Ok(())`) without triggering "turn spill files missing"!
    orch.send_prompt_with_options(
        aid,
        "R13-04 prompt".into(),
        Some("R13-04 prompt".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some(mid.clone()),
    )
    .await
    .expect("R13-04: same message_id retry MUST succeed idempotently");

    let (evs, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl");
    assert_eq!(
        evs.iter()
            .filter(|e| matches!(&e.payload, TimelinePayload::UserPrompt { .. }))
            .count(),
        1,
        "exact 1 UserPrompt preserved"
    );
    assert_eq!(
        evs.iter()
            .filter(|e| matches!(
                &e.payload,
                TimelinePayload::AssistantMessage {
                    streaming: false,
                    ..
                }
            ))
            .count(),
        3,
        "all 3 assistant replies (1, 2, and late 4) committed cleanly"
    );

    dummy.abort();
    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Regression test for R14-01: When a naturally exited provider leaves a heavy backlog (80
/// completed ACP tool calls + A's final reply) draining slowly (>5 s) in `ingest_task`,
/// `get_or_resume_driver` MUST monitor `ingest_progress` and NEVER abort or evict the
/// progressing consumer at 5 s — persisting all 80/80 tool calls + A's final reply (1 row on
/// turn A) before launching the new generation and completing prompt B on that resumed driver.
#[cfg(unix)]
#[tokio::test]
async fn r14_01_natural_exit_backlogged_slow_drain_completes_without_abort() {
    use orbit_protocol::{AcpAgentSource, AcpAgentSpec};
    use orbit_shim::{ShimFrame, ShimListener, ShimWriteHalf};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id: String = Uuid::new_v4().simple().to_string()[..8].to_string();
    let home_dir = std::env::temp_dir().join(format!("o_r14_1_{short_id}"));
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    let db_path = home_dir.join("orbit.db");
    let store = Arc::new(OrbitStore::open(&db_path).expect("open r14_01 db"));
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r14_01".into(),
            title: "R14-01 WS".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws");

    let acp_sh = home_dir.join("r14_01_acp.sh");
    std::fs::write(
        &acp_sh,
        "#!/bin/sh\nwhile IFS= read -r line; do\n  id=$(printf '%s\\n' \"$line\" | sed -n 's/.*\"id\":\\([0-9][0-9]*\\).*/\\1/p')\n  case \"$line\" in\n    *'\"method\":\"initialize\"'*)\n      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"protocolVersion\":1}}\\n' \"$id\"\n      ;;\n    *'\"method\":\"session/load\"'*|*'\"method\":\"session/new\"'*)\n      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"sessionId\":\"sess_r14_01\"}}\\n' \"$id\"\n      ;;\n    *'\"method\":\"session/prompt\"'*)\n      printf '{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess_r14_01\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"final-reply-B-r14-01\"}}}}\\n'\n      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"stopReason\":\"end_turn\"}}\\n' \"$id\"\n      ;;\n  esac\ndone\n",
    )
    .expect("write sh");
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&acp_sh, std::fs::Permissions::from_mode(0o755))
            .expect("chmod sh");
    }
    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        AcpAgentSpec {
            id: "r14-01-acp".into(),
            name: "R14-01 ACP".into(),
            description: "Deterministic ACP responder for R14-01".into(),
            command: acp_sh.to_string_lossy().to_string(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("reg acp");

    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_r14_01".into(),
        "tok".into(),
        Arc::new(RwLock::new(0u16)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(home_dir.clone()),
    )
    .await;
    *orch.orbit_exe_override.write().expect("orbit_exe_override") =
        Some(write_test_acp_pipe_shim(&home_dir));

    let aid = "ag_r14_01";
    let summary = AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r14_01".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r14-01-acp".into()),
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
    store.upsert_agent(&summary, None).expect("upsert");

    async fn send_f(wh: &mut ShimWriteHalf, frame: &ShimFrame) {
        let mut enc = serde_json::to_string(frame).expect("enc");
        enc.push('\n');
        let _ = wh.write_all(enc.as_bytes()).await;
    }

    let sock = orch.shim_socket_path("a", aid).expect("sock");
    let _ = std::fs::remove_file(&sock);
    let sock_srv = sock.clone();
    let (backlog_sent_tx, mut backlog_sent_rx) = mpsc::channel::<()>(2);
    let srv1 = tokio::spawn(async move {
        let listener = ShimListener::bind(&sock_srv).await.expect("bind");
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq = 1u64;
        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw) else {
                continue;
            };
            match frame {
                ShimFrame::Attach { .. } => {
                    send_f(
                        &mut wh,
                        &ShimFrame::AttachAck {
                            latest_seq: seq.saturating_sub(1),
                            earliest_buffered_seq: 0,
                            dispatched_prompts: Vec::new(),
                            prompt_tracking: false,
                            tracking_truncated: false,
                            evicted_through_seq: None,
                            write_stdin_ack_supported: false,
                            write_idempotency_supported: false,
                            shim_instance_id: None,
                            exit_ledger_path: None,
                            dispatched_control_ids: Vec::new(),
                            control_tracking: false,
                        },
                    )
                    .await;
                }
                ShimFrame::WriteStdin { line, .. } => {
                    let Ok(req) = serde_json::from_str::<serde_json::Value>(&line) else {
                        continue;
                    };
                    match req.get("method").and_then(|v| v.as_str()).unwrap_or("") {
                        "initialize" => {
                            let r = serde_json::json!({
                                "jsonrpc": "2.0",
                                "id": req["id"],
                                "result": { "protocolVersion": 1 }
                            });
                            send_f(
                                &mut wh,
                                &ShimFrame::StdoutLine {
                                    seq: Some(seq),
                                    line: r.to_string(),
                                },
                            )
                            .await;
                            seq += 1;
                        }
                        "session/new" => {
                            let r = serde_json::json!({
                                "jsonrpc": "2.0",
                                "id": req["id"],
                                "result": { "sessionId": "sess_r14_01" }
                            });
                            send_f(
                                &mut wh,
                                &ShimFrame::StdoutLine {
                                    seq: Some(seq),
                                    line: r.to_string(),
                                },
                            )
                            .await;
                            seq += 1;
                        }
                        "session/prompt" => {
                            // Emit 80 completed ACP tool calls + A's final reply + Exited(0).
                            for i in 1..=80usize {
                                let tc = serde_json::json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": "sess_r14_01",
                                        "update": {
                                            "sessionUpdate": "tool_call",
                                            "toolCallId": format!("r14_tc_{i}"),
                                            "title": format!("Tool #{i}"),
                                            "kind": "read",
                                            "status": "completed"
                                        }
                                    }
                                });
                                send_f(
                                    &mut wh,
                                    &ShimFrame::StdoutLine {
                                        seq: Some(seq),
                                        line: tc.to_string(),
                                    },
                                )
                                .await;
                                seq += 1;
                            }
                            let reply = serde_json::json!({
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": {
                                    "sessionId": "sess_r14_01",
                                    "update": {
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": { "type": "text", "text": "final-reply-A-r14-01" }
                                    }
                                }
                            });
                            send_f(
                                &mut wh,
                                &ShimFrame::StdoutLine {
                                    seq: Some(seq),
                                    line: reply.to_string(),
                                },
                            )
                            .await;
                            seq += 1;
                            let done = serde_json::json!({
                                "jsonrpc": "2.0",
                                "id": req["id"],
                                "result": { "stopReason": "end_turn" }
                            });
                            send_f(
                                &mut wh,
                                &ShimFrame::StdoutLine {
                                    seq: Some(seq),
                                    line: done.to_string(),
                                },
                            )
                            .await;
                            send_f(&mut wh, &ShimFrame::Exited { code: Some(0) }).await;
                            let _ = backlog_sent_tx.send(()).await;
                            break;
                        }
                        _ => {}
                    }
                }
                _ => {}
            }
        }
    });
    for _ in 0..40 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    let gen1 = orch.bump_generation(aid).await;
    orch.spawn_and_wire_driver(
        &summary,
        acp_sh.clone(),
        None,
        None,
        false,
        None,
        true,
        gen1,
    )
    .await
    .expect("spawn r14_01 gen1");
    for _ in 0..100 {
        if store.get_agent_shim_cursor(aid) == Some(2) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }

    // Slow each boundary commit by 75 ms -> 82 boundaries take ~6.15 s (> 5 s!).
    *orch.ingest_boundary_delay.write().await = Some(Duration::from_millis(75));

    orch.send_prompt_with_options(
        aid,
        "BACKLOG_A_R14_01".into(),
        Some("BACKLOG_A_R14_01".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("r14_01_a".into()),
    )
    .await
    .expect("send BACKLOG_A");

    tokio::time::timeout(Duration::from_secs(5), backlog_sent_rx.recv())
        .await
        .expect("backlog sent")
        .expect("some");
    for _ in 0..200 {
        if orch
            .live_agents
            .read()
            .await
            .get(aid)
            .is_some_and(|e| e.cmd_tx.is_closed())
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    assert!(
        orch.live_agents
            .read()
            .await
            .get(aid)
            .is_some_and(|e| e.cmd_tx.is_closed()),
        "old cmd_tx must be closed while ingest_task slowly drains 80 tool calls"
    );

    let resume_start = std::time::Instant::now();
    let resumed_tx = tokio::time::timeout(Duration::from_secs(20), orch.get_or_resume_driver(aid))
        .await
        .expect("R14-01: get_or_resume_driver must complete once backlog drains")
        .expect("R14-01: get_or_resume_driver MUST return Ok(live_sender)");
    let elapsed = resume_start.elapsed();
    assert!(
        elapsed >= Duration::from_secs(5),
        "slow drain must cross the former 5 s abort boundary without aborting (elapsed={elapsed:?})"
    );
    assert!(!resumed_tx.is_closed());
    *orch.ingest_boundary_delay.write().await = None;
    let _ = tokio::time::timeout(Duration::from_secs(2), srv1).await;

    let gen2 = orch.current_generation(aid).await;
    assert!(gen2 > gen1);

    // Send B directly on the resumed generation.
    orch.send_prompt_with_options(
        aid,
        "NEXT_B_R14_01".into(),
        Some("NEXT_B_R14_01".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("r14_01_b".into()),
    )
    .await
    .expect("send B on resumed gen");
    assert_eq!(orch.current_generation(aid).await, gen2);

    for _ in 0..150 {
        let (evs, _) = store.fetch_timeline_since(aid, 0, 200).expect("tl");
        if evs.iter().any(|e| {
            matches!(
                &e.payload,
                TimelinePayload::AssistantMessage { text, streaming: false, .. }
                    if text == "final-reply-B-r14-01"
            )
        }) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    {
        let wal = OrbitStore::open(&db_path).expect("wal r14_01");
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 200).expect("tl final");
        let prompt_a_tid = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "BACKLOG_A_R14_01" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("tid A");
        let prompt_b_tid = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "NEXT_B_R14_01" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("tid B");
        assert_ne!(prompt_a_tid, prompt_b_tid);
        let tool_ids: std::collections::HashSet<String> = evs
            .iter()
            .filter_map(|e| match &e.payload {
                TimelinePayload::ToolCall { call_id, .. } if call_id.starts_with("r14_tc_") => {
                    Some(call_id.clone())
                }
                _ => None,
            })
            .collect();
        assert_eq!(
            tool_ids.len(),
            80,
            "R14-01: ALL 80/80 backlogged ACP tool calls MUST persist without abort"
        );
        let a_replies: Vec<_> = evs
            .iter()
            .filter(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "final-reply-A-r14-01"
                )
            })
            .collect();
        assert_eq!(a_replies.len(), 1, "R14-01: A's final reply MUST persist");
        assert_eq!(a_replies[0].turn_id.as_deref(), Some(prompt_a_tid.as_str()));

        let b_replies: Vec<_> = evs
            .iter()
            .filter(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "final-reply-B-r14-01"
                )
            })
            .collect();
        assert_eq!(b_replies.len(), 1, "R14-01: B's final reply MUST persist");
        assert_eq!(b_replies[0].turn_id.as_deref(), Some(prompt_b_tid.as_str()));
    }

    orch.stop_and_wait_driver(aid).await;
    orbit_shim::kill_existing_shim(&sock).await;
    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Regression test covering R14-02 (all 3 cold-reattach disconnect points via production
/// `reattach_or_recover_agents`), R14-03 (generation-scoped shim cursor rejecting stale
/// previous-generation flush snapshots), and R14-04 (deferred `ShimFrameBoundary` settled
/// immediately upon Phase C3 completion with zero subsequent upstream frames).
#[cfg(unix)]
#[tokio::test]
async fn r14_02_r14_03_and_r14_04_cold_reattach_generation_cursor_and_c3_boundary_settlement() {
    use orbit_protocol::{AcpAgentSource, AcpAgentSpec};
    use orbit_shim::{ShimFrame, ShimListener, ShimWriteHalf};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id: String = Uuid::new_v4().simple().to_string()[..8].to_string();
    let home_dir = std::env::temp_dir().join(format!("o_r14_2_{short_id}"));
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    let db_path = home_dir.join("orbit.db");
    let now = Utc::now();

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        AcpAgentSpec {
            id: "r14-reattach-acp".into(),
            name: "R14 Reattach ACP".into(),
            description: "Persistent multi-accept mock ACP shim for R14".into(),
            command: "true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("reg acp");

    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r14".into(),
        title: "R14 WS".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: WorkspaceSetupStatus::default(),
        mission_goal: None,
        project_root: None,
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    };
    let mk_agent = |id: &str| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_r14".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        title: id.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r14-reattach-acp".into()),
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

    async fn send_f(wh: &mut ShimWriteHalf, frame: &ShimFrame) -> bool {
        let mut enc = serde_json::to_string(frame).expect("enc");
        enc.push('\n');
        wh.write_all(enc.as_bytes()).await.is_ok()
    }

    #[derive(Debug)]
    enum MockShimCmd {
        EmitText(String),
        EmitEndTurn,
        EmitNoticeUpdate(String),
        Shutdown,
    }

    // Persistent multi-accept mock ACP shim that mirrors exact `orbit-shim` ring replay
    // (`Attach { after_seq }` replays strictly `seq > after_seq`, tolerates `probe_existing_shim`
    // connect-and-close probes, and stays alive across daemon restarts!).
    let spawn_persistent_acp_shim = |sock_path: PathBuf| {
        let (prompt_seen_tx, prompt_seen_rx) = mpsc::channel::<String>(8);
        let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<MockShimCmd>(32);
        let _ = std::fs::remove_file(&sock_path);
        let task = tokio::spawn(async move {
            let listener = ShimListener::bind(&sock_path).await.expect("bind");
            let mut ring: Vec<(u64, ShimFrame)> = Vec::new();
            let mut next_seq: u64 = 1;
            let mut inflight_pid: Option<serde_json::Value> = None;

            let push_frame = |ring: &mut Vec<(u64, ShimFrame)>,
                              next_seq: &mut u64,
                              line: String|
             -> (u64, ShimFrame) {
                let s = *next_seq;
                *next_seq += 1;
                let f = ShimFrame::StdoutLine { seq: Some(s), line };
                ring.push((s, f.clone()));
                (s, f)
            };

            loop {
                let stream = tokio::select! {
                    biased;
                    Some(cmd) = ctrl_rx.recv() => {
                        match cmd {
                            MockShimCmd::EmitText(text) => {
                                let upd = serde_json::json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": "sess_r14",
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": text }
                                        }
                                    }
                                });
                                push_frame(&mut ring, &mut next_seq, upd.to_string());
                            }
                            MockShimCmd::EmitEndTurn => {
                                if let Some(pid) = inflight_pid.take() {
                                    let done = serde_json::json!({
                                        "jsonrpc": "2.0",
                                        "id": pid,
                                        "result": { "stopReason": "end_turn" }
                                    });
                                    push_frame(&mut ring, &mut next_seq, done.to_string());
                                }
                            }
                            MockShimCmd::EmitNoticeUpdate(text) => {
                                let upd = serde_json::json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": "sess_r14",
                                        "update": {
                                            "sessionUpdate": "agent_thought_chunk",
                                            "content": { "type": "text", "text": text }
                                        }
                                    }
                                });
                                push_frame(&mut ring, &mut next_seq, upd.to_string());
                            }
                            MockShimCmd::Shutdown => break,
                        }
                        continue;
                    }
                    res = listener.accept() => match res {
                        Ok(s) => s,
                        Err(_) => break,
                    }
                };
                let (rh, mut wh) = stream.into_split();
                let mut lines = BufReader::new(rh).lines();
                let mut attached = false;
                let mut shutdown_all = false;
                loop {
                    tokio::select! {
                        biased;
                        maybe_line = lines.next_line() => {
                            let Ok(Some(raw)) = maybe_line else { break; };
                            let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw) else { continue; };
                            match frame {
                                ShimFrame::Attach { after_seq } => {
                                    attached = true;
                                    let latest = next_seq.saturating_sub(1);
                                    if !send_f(&mut wh, &ShimFrame::AttachAck { latest_seq: latest, earliest_buffered_seq: 0, dispatched_prompts: Vec::new(), prompt_tracking: false, tracking_truncated: false, evicted_through_seq: None, write_stdin_ack_supported: false, write_idempotency_supported: false, shim_instance_id: None, exit_ledger_path: None, dispatched_control_ids: Vec::new(), control_tracking: false }).await {
                                        break;
                                    }
                                    let min_seq = after_seq.unwrap_or(0);
                                    if min_seq < u64::MAX {
                                        for (s, f) in &ring {
                                            if *s > min_seq && !send_f(&mut wh, f).await {
                                                break;
                                            }
                                        }
                                    }
                                }
                                ShimFrame::Kill => {
                                    let _ = send_f(&mut wh, &ShimFrame::Exited { code: Some(0) }).await;
                                    shutdown_all = true;
                                    break;
                                }
                                ShimFrame::WriteStdin { line, .. } => {
                                    let Ok(req) = serde_json::from_str::<serde_json::Value>(&line) else { continue; };
                                    match req.get("method").and_then(|v| v.as_str()).unwrap_or("") {
                                        "initialize" => {
                                            let r = serde_json::json!({
                                                "jsonrpc": "2.0",
                                                "id": req["id"],
                                                "result": { "protocolVersion": 1 }
                                            });
                                            let (_, f) = push_frame(&mut ring, &mut next_seq, r.to_string());
                                            let _ = send_f(&mut wh, &f).await;
                                        }
                                        "session/new" | "session/load" => {
                                            let r = serde_json::json!({
                                                "jsonrpc": "2.0",
                                                "id": req["id"],
                                                "result": { "sessionId": "sess_r14" }
                                            });
                                            let (_, f) = push_frame(&mut ring, &mut next_seq, r.to_string());
                                            let _ = send_f(&mut wh, &f).await;
                                        }
                                        "session/prompt" => {
                                            let text = req
                                                .pointer("/params/prompt/0/text")
                                                .and_then(|v| v.as_str())
                                                .unwrap_or("")
                                                .to_string();
                                            inflight_pid = Some(req["id"].clone());
                                            let _ = prompt_seen_tx.send(text).await;
                                        }
                                        _ => {}
                                    }
                                }
                                _ => {}
                            }
                        }
                        Some(cmd) = ctrl_rx.recv(), if attached => {
                            match cmd {
                                MockShimCmd::EmitText(text) => {
                                    let upd = serde_json::json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": "sess_r14",
                                            "update": {
                                                "sessionUpdate": "agent_message_chunk",
                                                "content": { "type": "text", "text": text }
                                            }
                                        }
                                    });
                                    let (_, f) = push_frame(&mut ring, &mut next_seq, upd.to_string());
                                    let _ = send_f(&mut wh, &f).await;
                                }
                                MockShimCmd::EmitEndTurn => {
                                    if let Some(pid) = inflight_pid.take() {
                                        let done = serde_json::json!({
                                            "jsonrpc": "2.0",
                                            "id": pid,
                                            "result": { "stopReason": "end_turn" }
                                        });
                                        let (_, f) = push_frame(&mut ring, &mut next_seq, done.to_string());
                                        let _ = send_f(&mut wh, &f).await;
                                    }
                                }
                                MockShimCmd::EmitNoticeUpdate(text) => {
                                    let upd = serde_json::json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": "sess_r14",
                                            "update": {
                                                "sessionUpdate": "agent_thought_chunk",
                                                "content": { "type": "text", "text": text }
                                            }
                                        }
                                    });
                                    let (_, f) = push_frame(&mut ring, &mut next_seq, upd.to_string());
                                    let _ = send_f(&mut wh, &f).await;
                                }
                                MockShimCmd::Shutdown => {
                                    shutdown_all = true;
                                    break;
                                }
                            }
                        }
                    }
                }
                if shutdown_all {
                    break;
                }
            }
            let _ = std::fs::remove_file(&sock_path);
        });
        (task, prompt_seen_rx, ctrl_tx)
    };

    let new_orch = |db: &Path, host: &str| {
        let home_dir = home_dir.clone();
        let db = db.to_path_buf();
        let host = host.to_string();
        async move {
            let s = Arc::new(OrbitStore::open(&db).expect("open db"));
            let o = AgentOrchestrator::new(
                home_dir.clone(),
                host,
                "tok".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&s),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(home_dir),
            )
            .await;
            (o, s)
        }
    };

    // Helper: abort live ingest & drop daemon WITHOUT killing the surviving shim!
    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
            }
            drop(o);
        }
    };

    {
        let init_store = OrbitStore::open(&db_path).expect("init db");
        init_store.upsert_workspace(&mk_ws()).expect("ws");
    }

    // === R14-02 Case 1: text + end_turn both unpersisted (cursor = 2) -> cold reattach ===
    {
        let aid = "ag_r14_02_c1";
        let (o1, s1) = new_orch(&db_path, "h1_c1").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert c1");
        let sock = o1.shim_socket_path("a", aid).expect("sock c1");
        let (srv, mut seen_rx, ctrl_tx) = spawn_persistent_acp_shim(sock.clone());
        for _ in 0..40 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire c1");
        for _ in 0..80 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(2));

        o1.send_prompt_with_options(
            aid,
            "R14_02_C1_PROMPT".into(),
            Some("R14_02_C1_PROMPT".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r14_02_c1_m".into()),
        )
        .await
        .expect("send c1");
        tokio::time::timeout(Duration::from_secs(3), seen_rx.recv())
            .await
            .expect("seen c1")
            .expect("some");
        // Wait until Running status persisted so cold reattach sees realistic state.
        for _ in 0..60 {
            if matches!(
                s1.get_agent(aid).ok().flatten().map(|a| a.status),
                Some(AgentStatus::Running { .. })
            ) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let gen_guard = o1.test_generation_pause_lock.write().await;
        ctrl_tx
            .send(MockShimCmd::EmitText("reattach-case1-reply".into()))
            .await
            .expect("text");
        ctrl_tx.send(MockShimCmd::EmitEndTurn).await.expect("end");
        tokio::time::sleep(Duration::from_millis(60)).await;
        o1.flush_all_shim_cursors().await;
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(2));
        drop(gen_guard);
        detach_daemon_keep_shim(o1, aid).await;
        drop(s1);

        let (o2, s2) = new_orch(&db_path, "h2_c1").await;
        o2.reattach_or_recover_agents().await;
        for _ in 0..120 {
            if s2.get_agent_shim_cursor(aid) == Some(4)
                && matches!(
                    s2.get_agent(aid).ok().flatten().map(|a| a.status),
                    Some(AgentStatus::Idle)
                )
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let wal = OrbitStore::open(&db_path).expect("wal c1");
        assert_eq!(wal.get_agent_shim_cursor(aid), Some(4));
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl c1");
        let prompt_tid = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "R14_02_C1_PROMPT" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("c1 prompt tid");
        let replies: Vec<_> = evs
            .iter()
            .filter(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, .. } if text == "reattach-case1-reply"
                )
            })
            .collect();
        assert_eq!(replies.len(), 1, "R14-02 Case 1: exact 1 reply");
        assert!(
            matches!(
                replies[0].payload,
                TimelinePayload::AssistantMessage {
                    streaming: false,
                    ..
                }
            ),
            "R14-02 Case 1: reply MUST be finalized (streaming=false)"
        );
        assert_eq!(
            replies[0].turn_id.as_deref(),
            Some(prompt_tid.as_str()),
            "R14-02 Case 1: reply MUST keep original turn_id (not NULL)"
        );

        o2.stop_and_wait_driver(aid).await;
        let _ = ctrl_tx.send(MockShimCmd::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), srv).await;
    }

    // === R14-02 Case 2: streaming=true already persisted (cursor = 3), only end_turn left ===
    {
        let aid = "ag_r14_02_c2";
        let (o1, s1) = new_orch(&db_path, "h1_c2").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert c2");
        let sock = o1.shim_socket_path("a", aid).expect("sock c2");
        let (srv, mut seen_rx, ctrl_tx) = spawn_persistent_acp_shim(sock.clone());
        for _ in 0..40 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire c2");
        for _ in 0..80 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        o1.send_prompt_with_options(
            aid,
            "R14_02_C2_PROMPT".into(),
            Some("R14_02_C2_PROMPT".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r14_02_c2_m".into()),
        )
        .await
        .expect("send c2");
        tokio::time::timeout(Duration::from_secs(3), seen_rx.recv())
            .await
            .expect("seen c2")
            .expect("some");
        ctrl_tx
            .send(MockShimCmd::EmitText("reattach-case2-reply".into()))
            .await
            .expect("text c2");
        // Wait for 65 ms StreamingEventBuffer coalesce to persist streaming=true & cursor=3.
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(3) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(3));
        // Pause ingest, emit frame 4 (`end_turn`), flush cursors (3), detach keeping shim alive!
        let gen_guard = o1.test_generation_pause_lock.write().await;
        ctrl_tx
            .send(MockShimCmd::EmitEndTurn)
            .await
            .expect("end c2");
        tokio::time::sleep(Duration::from_millis(60)).await;
        o1.flush_all_shim_cursors().await;
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(3));
        drop(gen_guard);
        detach_daemon_keep_shim(o1, aid).await;
        drop(s1);

        let (o2, s2) = new_orch(&db_path, "h2_c2").await;
        o2.reattach_or_recover_agents().await;
        for _ in 0..120 {
            if s2.get_agent_shim_cursor(aid) == Some(4)
                && matches!(
                    s2.get_agent(aid).ok().flatten().map(|a| a.status),
                    Some(AgentStatus::Idle)
                )
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let wal = OrbitStore::open(&db_path).expect("wal c2");
        assert_eq!(wal.get_agent_shim_cursor(aid), Some(4));
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl c2");
        let prompt_tid = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "R14_02_C2_PROMPT" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("c2 prompt tid");
        let open_streaming = evs
            .iter()
            .filter(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        streaming: true,
                        ..
                    }
                )
            })
            .count();
        assert_eq!(
            open_streaming, 0,
            "R14-02 Case 2: ZERO rows may remain streaming=true after end_turn reattach"
        );
        let finalized: Vec<_> = evs
            .iter()
            .filter(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "reattach-case2-reply"
                )
            })
            .collect();
        assert_eq!(finalized.len(), 1, "R14-02 Case 2: exact 1 finalized reply");
        assert_eq!(finalized[0].turn_id.as_deref(), Some(prompt_tid.as_str()));

        o2.stop_and_wait_driver(aid).await;
        let _ = ctrl_tx.send(MockShimCmd::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), srv).await;
    }

    // === R14-02 Case 3: C1 failed + 4,097 spilled + JSONL dir-blocked -> restore -> cold reattach + retry ===
    {
        let aid = "ag_r14_02_c3";
        let qid = "q_r14_02_c3";
        let mid = format!("u_q_{qid}");
        let (o1, s1) = new_orch(&db_path, "h1_c3").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert c3");
        let sock = o1.shim_socket_path("a", aid).expect("sock c3");
        let (srv, mut seen_rx, ctrl_tx) = spawn_persistent_acp_shim(sock.clone());
        for _ in 0..40 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire c3");
        for _ in 0..80 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        s1.enqueue_agent_prompt(aid, qid, "R14_02_C3_PROMPT", "R14_02_C3_PROMPT", &[])
            .expect("enq c3");
        s1.execute_raw_sql_batch(
            "CREATE TABLE r14_c3_p (id INTEGER PRIMARY KEY);
                 CREATE TABLE r14_c3_c (pid INTEGER NOT NULL REFERENCES r14_c3_p(id) DEFERRABLE INITIALLY DEFERRED);
                 CREATE TRIGGER r14_c3_block_up AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r14_02_c3' AND NEW.event_type = 'user_prompt'
                 BEGIN INSERT INTO r14_c3_c(pid) VALUES (999); END;",
        )
        .expect("trigger c3");

        o1.flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("Phase C1 fails under trigger");
        tokio::time::timeout(Duration::from_secs(3), seen_rx.recv())
            .await
            .expect("seen c3")
            .expect("some");

        for i in 1..=4097usize {
            o1.ingest_driver_event(
                aid,
                g1,
                DriverEvent::AssistantText {
                    item_id: format!("r14_c3_sp_{i}"),
                    text: format!("r14_c3_spilled-{i}"),
                    streaming: false,
                },
            )
            .await;
        }
        let spill = spill_jsonl_path(&home_dir.join(".orbit_turn_spills"), aid, &mid);
        let bak = spill.with_extension("jsonl.bak");
        std::fs::rename(&spill, &bak).expect("swap c3");
        std::fs::create_dir(&spill).expect("dir blocker c3");

        // Pause ingest, send frames 3 & 4 from shim, flush cursors (MUST stay 2), detach keeping shim alive!
        let gen_guard = o1.test_generation_pause_lock.write().await;
        ctrl_tx
            .send(MockShimCmd::EmitText("reattach-case3-acp-final".into()))
            .await
            .expect("text c3");
        ctrl_tx
            .send(MockShimCmd::EmitEndTurn)
            .await
            .expect("end c3");
        tokio::time::sleep(Duration::from_millis(60)).await;
        o1.flush_all_shim_cursors().await;
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(2));
        drop(gen_guard);
        detach_daemon_keep_shim(o1, aid).await;
        drop(s1);

        // Restore 4,097-record JSONL and unblock SQLite UserPrompt.
        std::fs::remove_dir(&spill).expect("rm dir c3");
        std::fs::rename(&bak, &spill).expect("restore c3");
        {
            let fs = OrbitStore::open(&db_path).expect("drop trigger");
            fs.execute_raw_sql_batch("DROP TRIGGER r14_c3_block_up;")
                .expect("drop c3 trigger");
        }

        let (o2, s2) = new_orch(&db_path, "h2_c3").await;
        o2.reattach_or_recover_agents().await;
        // Allow reattached shim replay (frames 3 & 4) to flow into hydrated unfinalized turn.
        tokio::time::sleep(Duration::from_millis(150)).await;
        o2.flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect("R14-02 Case 3: queue retry after cold reattach MUST succeed");

        for _ in 0..100 {
            if s2.get_agent_shim_cursor(aid) == Some(4) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let wal = OrbitStore::open(&db_path).expect("wal c3");
        assert_eq!(wal.get_agent_shim_cursor(aid), Some(4));
        assert!(
            wal.get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .is_empty()
        );
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 5000).expect("tl c3");
        let prompt_tid = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "R14_02_C3_PROMPT" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("c3 prompt tid");
        let spilled_cnt = evs
            .iter()
            .filter(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text.starts_with("r14_c3_spilled-")
                )
            })
            .count();
        assert_eq!(spilled_cnt, 4097, "all 4,097 spilled replies preserved");
        let open_streaming: Vec<_> = evs
            .iter()
            .filter(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        streaming: true,
                        ..
                    }
                )
            })
            .collect();
        assert!(
            open_streaming.is_empty(),
            "R14-02 Case 3: 0 streaming=true rows, got: {open_streaming:?} (tail_len={})",
            evs.len()
        );
        let acp_final: Vec<_> = evs
            .iter()
            .filter(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "reattach-case3-acp-final"
                )
            })
            .collect();
        assert_eq!(
            acp_final.len(),
            1,
            "R14-02 Case 3: final ACP reply MUST be persisted as streaming=false"
        );
        assert_eq!(
            acp_final[0].turn_id.as_deref(),
            Some(prompt_tid.as_str()),
            "R14-02 Case 3: final ACP reply MUST carry exact turn_id"
        );

        o2.stop_and_wait_driver(aid).await;
        let _ = ctrl_tx.send(MockShimCmd::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), srv).await;
    }

    // === R14-03: Late previous-generation flush snapshot (6) MUST NEVER overwrite new generation cursor (4) ===
    {
        let aid = "ag_r14_03";
        let (o1, s1) = new_orch(&db_path, "h1_03").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 03");
        let sock = o1.shim_socket_path("a", aid).expect("sock 03");

        // Shim generation 1 reaches cursor = 6 (init=1, new=2, think=3, think=4, replyA=5, end=6).
        let (srv1, mut seen1, ctrl1) = spawn_persistent_acp_shim(sock.clone());
        for _ in 0..40 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire 03 g1");
        for _ in 0..80 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        o1.send_prompt_with_options(
            aid,
            "R14_03_A".into(),
            Some("R14_03_A".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r14_03_a".into()),
        )
        .await
        .expect("send A");
        tokio::time::timeout(Duration::from_secs(3), seen1.recv())
            .await
            .expect("seen A")
            .expect("some");
        ctrl1
            .send(MockShimCmd::EmitNoticeUpdate("th-a-1".into()))
            .await
            .expect("th1");
        ctrl1
            .send(MockShimCmd::EmitNoticeUpdate("th-a-2".into()))
            .await
            .expect("th2");
        ctrl1
            .send(MockShimCmd::EmitText("reply-A-r14-03".into()))
            .await
            .expect("reply A");
        ctrl1.send(MockShimCmd::EmitEndTurn).await.expect("end A");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(6) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(6), "gen1 cursor = 6");

        // Pause stale `flush_all_shim_cursors` AFTER snapping `(aid, sgen1, 6)` and releasing `live_agents.read()`.
        let flush_barrier = Arc::new(tokio::sync::Barrier::new(2));
        *o1.flush_shim_cursors_pre_store_barrier.write().await = Some(Arc::clone(&flush_barrier));
        let o1_flush = Arc::clone(&o1);
        let stale_flush_task = tokio::spawn(async move { o1_flush.flush_all_shim_cursors().await });
        tokio::time::timeout(Duration::from_secs(3), flush_barrier.wait())
            .await
            .expect("stale flush snapped gen1=6");
        *o1.flush_shim_cursors_pre_store_barrier.write().await = None;

        // Stop generation 1 and launch brand-new shim generation 2 (resetting shim_cursor_generation!).
        o1.stop_and_wait_driver(aid).await;
        let _ = ctrl1.send(MockShimCmd::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), srv1).await;

        // Reset generation in SQLite (`!reattach_existing_shim` path) while binding fresh persistent shim 2.
        let (srv2, mut seen2, ctrl2) = spawn_persistent_acp_shim(sock.clone());
        for _ in 0..40 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let sgen2 = format!("sgen_test_2_{}", Uuid::new_v4().simple());
        s1.reset_agent_shim_generation(aid, &sgen2)
            .expect("reset shim gen2");
        let g2 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g2,
        )
        .await
        .expect("wire 03 g2");
        for _ in 0..80 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        o1.send_prompt_with_options(
            aid,
            "R14_03_C".into(),
            Some("R14_03_C".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r14_03_c".into()),
        )
        .await
        .expect("send C");
        tokio::time::timeout(Duration::from_secs(3), seen2.recv())
            .await
            .expect("seen C")
            .expect("some");
        // Advance new generation cursor to 4 (frames 3 & 4).
        ctrl2
            .send(MockShimCmd::EmitNoticeUpdate("th-c-3".into()))
            .await
            .expect("th3");
        ctrl2
            .send(MockShimCmd::EmitNoticeUpdate("th-c-4".into()))
            .await
            .expect("th4");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(4) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(4), "gen2 cursor = 4");

        // Pause ingest on gen2, emit C's final frames 5 & 6, THEN release the stale gen1 snapshot (6)!
        let gen_guard = o1.test_generation_pause_lock.write().await;
        ctrl2
            .send(MockShimCmd::EmitText("unique-C-final-r14-03".into()))
            .await
            .expect("reply C");
        ctrl2.send(MockShimCmd::EmitEndTurn).await.expect("end C");
        tokio::time::sleep(Duration::from_millis(60)).await;

        // Release stale gen1 flush snapshot (6) -> SQLite MUST reject it and keep cursor = 4!
        tokio::time::timeout(Duration::from_secs(3), flush_barrier.wait())
            .await
            .expect("release stale flush");
        tokio::time::timeout(Duration::from_secs(3), stale_flush_task)
            .await
            .expect("stale flush done")
            .expect("stale flush join");
        assert_eq!(
            OrbitStore::open(&db_path)
                .expect("wal 03")
                .get_agent_shim_cursor(aid),
            Some(4),
            "R14-03: stale gen1 snapshot (6) MUST NOT overwrite new gen2 cursor (4)"
        );
        drop(gen_guard);
        detach_daemon_keep_shim(o1, aid).await;
        drop(s1);

        // Cold reattach on same DB: shim 2 replays frames 5 & 6 + delivers frame 7!
        let (o2, s2) = new_orch(&db_path, "h2_03").await;
        o2.reattach_or_recover_agents().await;
        for _ in 0..100 {
            if s2.get_agent_shim_cursor(aid) == Some(6) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        ctrl2
            .send(MockShimCmd::EmitNoticeUpdate(
                "frame-7-after-reattach".into(),
            ))
            .await
            .expect("frame 7");
        for _ in 0..100 {
            if s2.get_agent_shim_cursor(aid) == Some(7) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let wal = OrbitStore::open(&db_path).expect("wal 03 final");
        assert_eq!(wal.get_agent_shim_cursor(aid), Some(7));
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 100).expect("tl 03");
        let c_tid = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "R14_03_C" => e.turn_id.clone(),
                _ => None,
            })
            .expect("tid C");
        let c_replies: Vec<_> = evs
            .iter()
            .filter(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "unique-C-final-r14-03"
                )
            })
            .collect();
        assert_eq!(
            c_replies.len(),
            1,
            "R14-03: C's final reply (frames 5 & 6) MUST NOT be skipped on reattach"
        );
        assert_eq!(c_replies[0].turn_id.as_deref(), Some(c_tid.as_str()));
        assert!(evs.iter().any(|e| matches!(
            &e.payload,
            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                if text == "reply-A-r14-03"
        )));

        o2.stop_and_wait_driver(aid).await;
        let _ = ctrl2.send(MockShimCmd::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), srv2).await;
    }

    // === R14-04: Deferred boundary settles immediately on C3 -> zero duplicate reply on reattach ===
    {
        let aid = "ag_r14_04";
        let qid = "q_r14_04";
        let (o1, s1) = new_orch(&db_path, "h1_04").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 04");
        let sock = o1.shim_socket_path("a", aid).expect("sock 04");
        let (srv, mut seen_rx, ctrl_tx) = spawn_persistent_acp_shim(sock.clone());
        for _ in 0..40 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire 04");
        for _ in 0..80 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        s1.enqueue_agent_prompt(aid, qid, "R14_04_PROMPT", "R14_04_PROMPT", &[])
            .expect("enq 04");
        s1.execute_raw_sql_batch(
            "CREATE TABLE r14_04_p (id INTEGER PRIMARY KEY);
                 CREATE TABLE r14_04_c (pid INTEGER NOT NULL REFERENCES r14_04_p(id) DEFERRABLE INITIALLY DEFERRED);
                 CREATE TRIGGER r14_04_block_up AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r14_04' AND NEW.event_type = 'user_prompt'
                 BEGIN INSERT INTO r14_04_c(pid) VALUES (999); END;",
        )
        .expect("trigger 04");

        o1.flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("Phase C1 fails under trigger");
        tokio::time::timeout(Duration::from_secs(3), seen_rx.recv())
            .await
            .expect("seen 04")
            .expect("some");

        // Hold spill dir temporarily read-only while frames 3 & 4 arrive so they stay in
        // `pending_spill` (forcing `cursor == 2` and `deferred_shim_seq == 4`), then restore
        // writability before C1->C2->C3 to verify immediate C3a deferred boundary settlement!
        let spill_dir_04 = o1.spill_dir();
        std::fs::create_dir_all(&spill_dir_04).expect("mkdir spill 04");
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&spill_dir_04, std::fs::Permissions::from_mode(0o500))
                .expect("chmod 500 spill 04");
        }
        // Emit full reply (frame 3) + end_turn (frame 4) while C1 is blocked; cursor stays 2,
        // and `deferred_shim_seq` records 4!
        ctrl_tx
            .send(MockShimCmd::EmitText("r14-04-single-reply".into()))
            .await
            .expect("text 04");
        ctrl_tx
            .send(MockShimCmd::EmitEndTurn)
            .await
            .expect("end 04");
        for _ in 0..100 {
            let def = o1
                .live_agents
                .read()
                .await
                .get(aid)
                .map(|e| e.deferred_shim_seq.load(Ordering::Acquire))
                .unwrap_or(0);
            if def == 4 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(2));
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&spill_dir_04, std::fs::Permissions::from_mode(0o700))
                .expect("chmod 700 spill 04");
        }

        // Drop trigger and complete C1->C2->C3 with ZERO subsequent upstream frames!
        {
            let fs = OrbitStore::open(&db_path).expect("drop trigger 04");
            fs.execute_raw_sql_batch("DROP TRIGGER r14_04_block_up;")
                .expect("drop 04 trigger");
        }
        o1.flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect("R14-04: C3 completes cleanly");

        // IMMEDIATELY after C3 (with zero new upstream frames!), cursor MUST already be 4!
        assert_eq!(
            OrbitStore::open(&db_path)
                .expect("wal 04 after c3")
                .get_agent_shim_cursor(aid),
            Some(4),
            "R14-04: C3 MUST immediately settle deferred ShimFrameBoundary=4 into SQLite"
        );
        o1.flush_all_shim_cursors().await;
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(4));

        detach_daemon_keep_shim(o1, aid).await;
        drop(s1);

        // Cold reattach on same DB: shim MUST NOT replay frames 3 & 4 -> exact 1 reply!
        let (o2, _s2) = new_orch(&db_path, "h2_04").await;
        o2.reattach_or_recover_agents().await;
        tokio::time::sleep(Duration::from_millis(150)).await;

        let wal = OrbitStore::open(&db_path).expect("wal 04 final");
        assert_eq!(wal.get_agent_shim_cursor(aid), Some(4));
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl 04");
        let prompt_tid = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "R14_04_PROMPT" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("04 prompt tid");
        let replies: Vec<_> = evs
            .iter()
            .filter(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, .. } if text == "r14-04-single-reply"
                )
            })
            .collect();
        assert_eq!(
            replies.len(),
            1,
            "R14-04: cold reattach after C3 with zero new frames MUST NOT duplicate reply"
        );
        assert!(matches!(
            replies[0].payload,
            TimelinePayload::AssistantMessage {
                streaming: false,
                ..
            }
        ));
        assert_eq!(replies[0].turn_id.as_deref(), Some(prompt_tid.as_str()));

        o2.stop_and_wait_driver(aid).await;
        let _ = ctrl_tx.send(MockShimCmd::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), srv).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// End-to-end verification for Round 15 (R15-01..R15-05):
/// - R15-01 (P0): Busy Steer accepted into driver queue is persisted in `driver_deferred_prompts`,
///   rehydrated exact-once on cold restart before peer receipt, and cleared on `TurnActivated`
///   strictly after peer delivery so a second cold restart emits 0 duplicates.
/// - R15-02 (P1): `list_open_streaming_assistant_segments` and
///   `finalize_open_streaming_assistant_messages` scope directly by `(agent_id, turn_id)` when
///   `turn_id` is `Some`, never masked by a subsequent busy `UserPrompt`'s `latest_prompt_seq`.
/// - R15-03 (P1): Cold reattach hydrates ALL delivered unfinalized dispatches with
///   `set_active_turn = false` whenever a newer turn B is active, preserving B's attribution
///   and A's exact-once spill replay.
/// - R15-04 (P1): `reset_agent_shim_generation` SQLite failure fails closed BEFORE spawning
///   any driver or mutating `live_agents`, and retry after storage recovery succeeds cleanly.
/// - R15-05 (P1): Phase C3a commits generation-conditional deferred shim cursor advancement
///   inside ONE atomic SQLite tx (surviving post-C3a crash and rolling back cleanly on cursor
///   write rejection).
#[cfg(unix)]
#[tokio::test]
async fn r15_01_through_r15_05_busy_steer_persistence_turn_scoping_reattach_and_atomic_c3a() {
    use orbit_protocol::{AcpAgentSource, AcpAgentSpec};
    use orbit_shim::{ShimFrame, ShimListener, ShimWriteHalf};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id: String = Uuid::new_v4().simple().to_string()[..8].to_string();
    let home_dir = std::env::temp_dir().join(format!("o_r15_{short_id}"));
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    let db_path = home_dir.join("orbit.db");
    let now = Utc::now();

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        AcpAgentSpec {
            id: "r15-reattach-acp".into(),
            name: "R15 Reattach ACP".into(),
            description: "Persistent multi-accept mock ACP shim for R15".into(),
            command: "true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("reg acp");

    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r15".into(),
        title: "R15 WS".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: WorkspaceSetupStatus::default(),
        mission_goal: None,
        project_root: None,
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    };
    let mk_agent = |id: &str| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_r15".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        title: id.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r15-reattach-acp".into()),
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

    async fn send_f(wh: &mut ShimWriteHalf, frame: &ShimFrame) -> bool {
        let mut enc = serde_json::to_string(frame).expect("enc");
        enc.push('\n');
        wh.write_all(enc.as_bytes()).await.is_ok()
    }

    #[derive(Debug)]
    enum MockShimCmd {
        EmitText(String),
        EmitEndTurn,
        EmitNoticeUpdate(String),
        Shutdown,
    }

    let spawn_persistent_acp_shim = |sock_path: PathBuf| {
        let (prompt_seen_tx, prompt_seen_rx) = mpsc::channel::<String>(16);
        let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<MockShimCmd>(64);
        let _ = std::fs::remove_file(&sock_path);
        let task = tokio::spawn(async move {
            let listener = ShimListener::bind(&sock_path).await.expect("bind");
            let mut ring: Vec<(u64, ShimFrame)> = Vec::new();
            let mut next_seq: u64 = 1;
            let mut inflight_pid: Option<serde_json::Value> = None;

            let push_frame = |ring: &mut Vec<(u64, ShimFrame)>,
                              next_seq: &mut u64,
                              line: String|
             -> (u64, ShimFrame) {
                let s = *next_seq;
                *next_seq += 1;
                let f = ShimFrame::StdoutLine { seq: Some(s), line };
                ring.push((s, f.clone()));
                (s, f)
            };

            loop {
                let stream = tokio::select! {
                    biased;
                    Some(cmd) = ctrl_rx.recv() => {
                        match cmd {
                            MockShimCmd::EmitText(text) => {
                                let upd = serde_json::json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": "sess_r15",
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": text }
                                        }
                                    }
                                });
                                push_frame(&mut ring, &mut next_seq, upd.to_string());
                            }
                            MockShimCmd::EmitEndTurn => {
                                if let Some(pid) = inflight_pid.take() {
                                    let done = serde_json::json!({
                                        "jsonrpc": "2.0",
                                        "id": pid,
                                        "result": { "stopReason": "end_turn" }
                                    });
                                    push_frame(&mut ring, &mut next_seq, done.to_string());
                                }
                            }
                            MockShimCmd::EmitNoticeUpdate(text) => {
                                let upd = serde_json::json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": "sess_r15",
                                        "update": {
                                            "sessionUpdate": "agent_thought_chunk",
                                            "content": { "type": "text", "text": text }
                                        }
                                    }
                                });
                                push_frame(&mut ring, &mut next_seq, upd.to_string());
                            }
                            MockShimCmd::Shutdown => break,
                        }
                        continue;
                    }
                    res = listener.accept() => match res {
                        Ok(s) => s,
                        Err(_) => break,
                    }
                };
                let (rh, mut wh) = stream.into_split();
                let mut lines = BufReader::new(rh).lines();
                let mut attached = false;
                let mut shutdown_all = false;
                loop {
                    tokio::select! {
                        biased;
                        maybe_line = lines.next_line() => {
                            let Ok(Some(raw)) = maybe_line else { break; };
                            let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw) else { continue; };
                            match frame {
                                ShimFrame::Attach { after_seq } => {
                                    attached = true;
                                    let latest = next_seq.saturating_sub(1);
                                    if !send_f(&mut wh, &ShimFrame::AttachAck { latest_seq: latest, earliest_buffered_seq: 0, dispatched_prompts: Vec::new(), prompt_tracking: false, tracking_truncated: false, evicted_through_seq: None, write_stdin_ack_supported: false, write_idempotency_supported: false, shim_instance_id: None, exit_ledger_path: None, dispatched_control_ids: Vec::new(), control_tracking: false }).await {
                                        break;
                                    }
                                    let min_seq = after_seq.unwrap_or(0);
                                    if min_seq < u64::MAX {
                                        for (s, f) in &ring {
                                            if *s > min_seq && !send_f(&mut wh, f).await {
                                                break;
                                            }
                                        }
                                    }
                                }
                                ShimFrame::Kill => {
                                    let _ = send_f(&mut wh, &ShimFrame::Exited { code: Some(0) }).await;
                                    shutdown_all = true;
                                    break;
                                }
                                ShimFrame::WriteStdin { line, .. } => {
                                    let Ok(req) = serde_json::from_str::<serde_json::Value>(&line) else { continue; };
                                    match req.get("method").and_then(|v| v.as_str()).unwrap_or("") {
                                        "initialize" => {
                                            let r = serde_json::json!({
                                                "jsonrpc": "2.0",
                                                "id": req["id"],
                                                "result": { "protocolVersion": 1 }
                                            });
                                            let (_, f) = push_frame(&mut ring, &mut next_seq, r.to_string());
                                            let _ = send_f(&mut wh, &f).await;
                                        }
                                        "session/new" | "session/load" => {
                                            let r = serde_json::json!({
                                                "jsonrpc": "2.0",
                                                "id": req["id"],
                                                "result": { "sessionId": "sess_r15" }
                                            });
                                            let (_, f) = push_frame(&mut ring, &mut next_seq, r.to_string());
                                            let _ = send_f(&mut wh, &f).await;
                                        }
                                        "session/prompt" => {
                                            let text = req
                                                .pointer("/params/prompt/0/text")
                                                .and_then(|v| v.as_str())
                                                .unwrap_or("")
                                                .to_string();
                                            inflight_pid = Some(req["id"].clone());
                                            let _ = prompt_seen_tx.send(text).await;
                                        }
                                        _ => {}
                                    }
                                }
                                _ => {}
                            }
                        }
                        Some(cmd) = ctrl_rx.recv(), if attached => {
                            match cmd {
                                MockShimCmd::EmitText(text) => {
                                    let upd = serde_json::json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": "sess_r15",
                                            "update": {
                                                "sessionUpdate": "agent_message_chunk",
                                                "content": { "type": "text", "text": text }
                                            }
                                        }
                                    });
                                    let (_, f) = push_frame(&mut ring, &mut next_seq, upd.to_string());
                                    let _ = send_f(&mut wh, &f).await;
                                }
                                MockShimCmd::EmitEndTurn => {
                                    if let Some(pid) = inflight_pid.take() {
                                        let done = serde_json::json!({
                                            "jsonrpc": "2.0",
                                            "id": pid,
                                            "result": { "stopReason": "end_turn" }
                                        });
                                        let (_, f) = push_frame(&mut ring, &mut next_seq, done.to_string());
                                        let _ = send_f(&mut wh, &f).await;
                                    }
                                }
                                MockShimCmd::EmitNoticeUpdate(text) => {
                                    let upd = serde_json::json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/update",
                                        "params": {
                                            "sessionId": "sess_r15",
                                            "update": {
                                                "sessionUpdate": "agent_thought_chunk",
                                                "content": { "type": "text", "text": text }
                                            }
                                        }
                                    });
                                    let (_, f) = push_frame(&mut ring, &mut next_seq, upd.to_string());
                                    let _ = send_f(&mut wh, &f).await;
                                }
                                MockShimCmd::Shutdown => {
                                    shutdown_all = true;
                                    break;
                                }
                            }
                        }
                    }
                }
                if shutdown_all {
                    break;
                }
            }
            let _ = std::fs::remove_file(&sock_path);
        });
        (task, prompt_seen_rx, ctrl_tx)
    };

    let new_orch = |db: &Path, host: &str| {
        let home_dir = home_dir.clone();
        let db = db.to_path_buf();
        let host = host.to_string();
        async move {
            let s = Arc::new(OrbitStore::open(&db).expect("open db"));
            let o = AgentOrchestrator::new(
                home_dir.clone(),
                host,
                "tok".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&s),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(home_dir),
            )
            .await;
            (o, s)
        }
    };

    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
            }
            drop(o);
        }
    };

    {
        let init_store = OrbitStore::open(&db_path).expect("init db");
        init_store.upsert_workspace(&mk_ws()).expect("ws");
    }

    // === R15-01 (P0): Busy Steer persisted in `driver_deferred_prompts`, recovered exact-once across cold reattach ===
    {
        let aid = "ag_r15_01";
        let qid_b = "q_r15_01_b";
        let (o1, s1) = new_orch(&db_path, "h1_r15_01").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 01");
        let sock = o1.shim_socket_path("a", aid).expect("sock 01");
        let (srv, mut seen_rx, ctrl_tx) = spawn_persistent_acp_shim(sock.clone());
        for _ in 0..40 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire 01");
        for _ in 0..80 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }

        // Start Turn A and persist streaming chunk A1.
        o1.send_prompt_with_options(
            aid,
            "R15_01_PROMPT_A".into(),
            Some("R15_01_PROMPT_A".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r15_01_a".into()),
        )
        .await
        .expect("send A");
        let got_a = tokio::time::timeout(Duration::from_secs(3), seen_rx.recv())
            .await
            .expect("seen A")
            .expect("some A");
        assert!(got_a.contains("R15_01_PROMPT_A"));
        ctrl_tx
            .send(MockShimCmd::EmitText("part-a-1 ".into()))
            .await
            .expect("a1");
        for _ in 0..80 {
            if s1.get_agent_shim_cursor(aid) == Some(3) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(3));

        // While A is STILL running, protective-flush queued Steer B -> driver accepts into
        // `pending_human_steers` without sending to peer yet; queue becomes 0 AND
        // `driver_deferred_prompts` holds B!
        s1.enqueue_agent_prompt(aid, qid_b, "R15_01_PROMPT_B", "R15_01_PROMPT_B", &[])
            .expect("enq B");
        o1.flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
            .await
            .expect("R15-01: protective flush busy Steer B succeeds");
        assert!(
            s1.get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .is_empty(),
            "queue must be 0 after protective flush"
        );
        assert!(
            seen_rx.try_recv().is_err(),
            "peer MUST NOT have received B while A is still running"
        );
        let deferred_before = s1
            .list_driver_deferred_prompts(aid)
            .expect("list deferred before restart");
        assert_eq!(
            deferred_before.len(),
            1,
            "R15-01: B must be durably persisted in driver_deferred_prompts before peer receipt"
        );

        // Control A: normal daemon cold restart keeping shim alive BEFORE peer receives B!
        o1.flush_all_shim_cursors().await;
        detach_daemon_keep_shim(o1, aid).await;
        drop(s1);

        let (o2, s2) = new_orch(&db_path, "h2_r15_01").await;
        o2.reattach_or_recover_agents().await;
        // Peer completes A -> reattached driver MUST finalize A AND dispatch B exact-once!
        ctrl_tx
            .send(MockShimCmd::EmitText("part-a-2".into()))
            .await
            .expect("a2");
        ctrl_tx.send(MockShimCmd::EmitEndTurn).await.expect("end A");

        let got_b = tokio::time::timeout(Duration::from_secs(5), seen_rx.recv())
            .await
            .expect("R15-01 Control A: peer MUST receive hydrated B after A ends")
            .expect("some B");
        assert!(got_b.contains("R15_01_PROMPT_B"));

        // Wait until TurnActivated(B) clears `driver_deferred_prompts` and sets status Running(B).
        for _ in 0..100 {
            if s2
                .list_driver_deferred_prompts(aid)
                .expect("deferred after B")
                .is_empty()
                && s2.get_agent_shim_cursor(aid) == Some(5)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(
            s2.list_driver_deferred_prompts(aid)
                .expect("deferred empty")
                .is_empty(),
            "R15-01: TurnActivated(B) MUST clear driver_deferred_prompts strictly after peer receipt"
        );

        // Control B: cold restart daemon AGAIN AFTER peer received B -> 0 duplicate sends!
        o2.flush_all_shim_cursors().await;
        detach_daemon_keep_shim(o2, aid).await;
        drop(s2);

        let (o3, s3) = new_orch(&db_path, "h3_r15_01").await;
        o3.reattach_or_recover_agents().await;
        tokio::time::sleep(Duration::from_millis(120)).await;
        assert!(
            seen_rx.try_recv().is_err(),
            "R15-01 Control B: peer MUST NOT receive a duplicate B after post-receipt restart"
        );
        ctrl_tx
            .send(MockShimCmd::EmitText("reply-b-final".into()))
            .await
            .expect("b text");
        ctrl_tx.send(MockShimCmd::EmitEndTurn).await.expect("end B");
        for _ in 0..100 {
            if s3.get_agent_shim_cursor(aid) == Some(7) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }

        let wal = OrbitStore::open(&db_path).expect("wal 01");
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 100).expect("tl 01");
        let tid_a = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "R15_01_PROMPT_A" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("tid A");
        let tid_b = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "R15_01_PROMPT_B" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("tid B");
        let a_msgs: Vec<_> = evs
            .iter()
            .filter(|e| {
                e.turn_id.as_deref() == Some(tid_a.as_str())
                    && matches!(&e.payload, TimelinePayload::AssistantMessage { .. })
            })
            .collect();
        let b_msgs: Vec<_> = evs
            .iter()
            .filter(|e| {
                e.turn_id.as_deref() == Some(tid_b.as_str())
                    && matches!(&e.payload, TimelinePayload::AssistantMessage { .. })
            })
            .collect();
        assert_eq!(a_msgs.len(), 1, "A must have 1 finalized reply: {a_msgs:?}");
        assert!(matches!(
            &a_msgs[0].payload,
            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                if text == "part-a-1 part-a-2"
        ));
        assert_eq!(b_msgs.len(), 1, "B must have 1 finalized reply: {b_msgs:?}");
        assert!(matches!(
            &b_msgs[0].payload,
            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                if text == "reply-b-final"
        ));
        assert!(
            !evs.iter().any(|e| matches!(
                &e.payload,
                TimelinePayload::AssistantMessage {
                    streaming: true,
                    ..
                }
            )),
            "0 streaming=true rows may remain"
        );

        o3.stop_and_wait_driver(aid).await;
        let _ = ctrl_tx.send(MockShimCmd::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), srv).await;
    }

    // === R15-02 (P1): Open streaming assistant segments scoped by `(agent_id, turn_id)` across subsequent UserPrompt ===
    {
        let aid = "ag_r15_02";
        let store = OrbitStore::open(&db_path).expect("open 02");
        let ag = mk_agent(aid);
        store.upsert_agent(&ag, None).expect("upsert 02");
        store
            .append_timeline_event(
                aid,
                1,
                Some("t_a"),
                TimelinePayload::UserPrompt {
                    text: "prompt A".into(),
                    badges: vec![],
                    message_id: "u_r15_02_a".into(),
                },
            )
            .expect("up A");
        store
            .append_timeline_event(
                aid,
                1,
                Some("t_a"),
                TimelinePayload::AssistantMessage {
                    item_id: "acp_msg_t_a_1".into(),
                    text: "streaming A before B prompt".into(),
                    streaming: true,
                },
            )
            .expect("stream A");
        // Busy B commits UserPrompt AFTER A's streaming message!
        store
            .append_timeline_event(
                aid,
                1,
                Some("t_b"),
                TimelinePayload::UserPrompt {
                    text: "prompt B".into(),
                    badges: vec![],
                    message_id: "u_r15_02_b".into(),
                },
            )
            .expect("up B");

        let open = store.list_open_streaming_assistant_segments(aid, Some("t_a"));
        assert_eq!(
            open,
            vec![(
                "acp_msg_t_a_1".to_string(),
                "streaming A before B prompt".to_string()
            )],
            "R15-02: list_open_streaming_assistant_segments MUST find turn A even after B UserPrompt"
        );
        let finalized = store
            .finalize_open_streaming_assistant_messages(aid, Some("t_a"))
            .expect("finalize A");
        assert_eq!(
            finalized.len(),
            1,
            "R15-02: finalize_open_streaming_assistant_messages MUST finalize turn A even after B UserPrompt"
        );
        assert_eq!(finalized[0].turn_id.as_deref(), Some("t_a"));
        assert!(matches!(
            &finalized[0].payload,
            TimelinePayload::AssistantMessage { streaming: false, text, .. }
                if text == "streaming A before B prompt"
        ));
        assert!(
            store
                .list_open_streaming_assistant_segments(aid, Some("t_a"))
                .is_empty()
        );
    }

    // === R15-03 (P1): Cold reattach preserves live turn B while hydrating older unfinalized turn A ===
    {
        let aid = "ag_r15_03";
        let qid_a = "q_r15_03_a";
        let (o1, s1) = new_orch(&db_path, "h1_r15_03").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 03");
        let sock = o1.shim_socket_path("a", aid).expect("sock 03");
        let (srv, mut seen_rx, ctrl_tx) = spawn_persistent_acp_shim(sock.clone());
        for _ in 0..40 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire 03");
        for _ in 0..80 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }

        // Block ONLY turn A's `UserPrompt` (by text match) so A stays delivered-unfinalized
        // while B can commit its `UserPrompt` cleanly!
        s1.enqueue_agent_prompt(aid, qid_a, "R15_03_PROMPT_A", "R15_03_PROMPT_A", &[])
            .expect("enq A");
        s1.execute_raw_sql_batch(
            "CREATE TABLE r15_03_p (id INTEGER PRIMARY KEY);
                 CREATE TABLE r15_03_c (pid INTEGER NOT NULL REFERENCES r15_03_p(id) DEFERRABLE INITIALLY DEFERRED);
                 CREATE TRIGGER r15_03_block_a AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r15_03'
                   AND NEW.event_type = 'user_prompt'
                   AND NEW.payload_json LIKE '%R15_03_PROMPT_A%'
                 BEGIN INSERT INTO r15_03_c(pid) VALUES (999); END;",
        )
        .expect("trigger 03");

        o1.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
            .await
            .expect_err("A C1 fails under trigger");
        let got_a = tokio::time::timeout(Duration::from_secs(3), seen_rx.recv())
            .await
            .expect("seen A")
            .expect("some A");
        assert!(got_a.contains("R15_03_PROMPT_A"));
        // A finishes -> A's reply + Idle spill into A's deterministic JSONL/manifest, and
        // `shim_cursor` advances to 4 once spilled durably so cold reattach never replays A!
        ctrl_tx
            .send(MockShimCmd::EmitText("r15-03-reply-a".into()))
            .await
            .expect("reply A");
        ctrl_tx.send(MockShimCmd::EmitEndTurn).await.expect("end A");
        let det_man_a = spill_manifest_path(&o1.spill_dir(), aid, &format!("u_q_{qid_a}"));
        for _ in 0..100 {
            if det_man_a.exists() && s1.get_agent_shim_cursor(aid) == Some(4) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(det_man_a.exists(), "A spill manifest must exist on disk");
        assert_eq!(
            s1.get_agent_shim_cursor(aid),
            Some(4),
            "R15-03: durable spill of A frames 3 & 4 must advance shim_cursor to 4 before B starts"
        );

        // Now send Turn B cleanly -> B commits UserPrompt(B) and enters Running { turn_id: B }!
        o1.send_prompt_with_options(
            aid,
            "R15_03_PROMPT_B".into(),
            Some("R15_03_PROMPT_B".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r15_03_b".into()),
        )
        .await
        .expect("send B succeeds while A is unfinalized");
        let got_b = tokio::time::timeout(Duration::from_secs(3), seen_rx.recv())
            .await
            .expect("seen B")
            .expect("some B");
        assert!(got_b.contains("R15_03_PROMPT_B"));
        for _ in 0..80 {
            if matches!(
                s1.get_agent(aid).ok().flatten().map(|a| a.status),
                Some(AgentStatus::Running { .. })
            ) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }

        // Detach daemon keeping shim alive; peer emits B's reply + end_turn while daemon is detached.
        detach_daemon_keep_shim(o1, aid).await;
        drop(s1);
        ctrl_tx
            .send(MockShimCmd::EmitText("r15-03-reply-b".into()))
            .await
            .expect("reply B");
        ctrl_tx.send(MockShimCmd::EmitEndTurn).await.expect("end B");

        // Drop A's trigger, cold reattach -> B's replayed frames MUST commit under B (NOT A)!
        {
            let fs = OrbitStore::open(&db_path).expect("drop trigger 03");
            fs.execute_raw_sql_batch("DROP TRIGGER r15_03_block_a;")
                .expect("drop 03");
        }
        let (o2, s2) = new_orch(&db_path, "h2_r15_03").await;
        // Suppress server-side auto-drain on B's replayed Idle transition so this test
        // deterministically exercises manual `flush_queued_user_prompt_now_with_policy`
        // for A without racing a spawned background auto-drain task over A's spill manifest.
        o2.slots.with_state_mut(aid, |st| {
            st.suppress_auto_drain = true;
        });
        o2.reattach_or_recover_agents().await;
        for _ in 0..100 {
            if matches!(
                s2.get_agent(aid).ok().flatten().map(|a| a.status),
                Some(AgentStatus::Idle)
            ) && s2.get_agent_shim_cursor(aid) == Some(6)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(
            s2.get_agent_shim_cursor(aid),
            Some(6),
            "R15-03: B's replayed reply & end_turn (frames 5 & 6) must settle before flushing A"
        );

        // Now settle A's queued flush -> commits UserPrompt(A), replays A's spill JSONL once!
        o2.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
            .await
            .expect("R15-03: settle A after B finished succeeds");

        let wal = OrbitStore::open(&db_path).expect("wal 03");
        assert!(
            wal.get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .is_empty()
        );
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 100).expect("tl 03");
        let tid_a = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "R15_03_PROMPT_A" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("tid A");
        let tid_b = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "R15_03_PROMPT_B" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("tid B");
        let a_replies: Vec<_> = evs
            .iter()
            .filter(|e| {
                e.turn_id.as_deref() == Some(tid_a.as_str())
                    && matches!(&e.payload, TimelinePayload::AssistantMessage { .. })
            })
            .collect();
        let b_replies: Vec<_> = evs
            .iter()
            .filter(|e| {
                e.turn_id.as_deref() == Some(tid_b.as_str())
                    && matches!(&e.payload, TimelinePayload::AssistantMessage { .. })
            })
            .collect();
        assert_eq!(
            a_replies.len(),
            1,
            "R15-03: A must have EXACT 1 finalized reply (got {a_replies:?})"
        );
        assert!(matches!(
            &a_replies[0].payload,
            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                if text == "r15-03-reply-a"
        ));
        assert_eq!(
            b_replies.len(),
            1,
            "R15-03: B must have EXACT 1 finalized reply (got {b_replies:?})"
        );
        assert!(matches!(
            &b_replies[0].payload,
            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                if text == "r15-03-reply-b"
        ));
        assert!(!evs.iter().any(|e| matches!(
            &e.payload,
            TimelinePayload::AssistantMessage {
                streaming: true,
                ..
            }
        )));

        o2.stop_and_wait_driver(aid).await;
        let _ = ctrl_tx.send(MockShimCmd::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), srv).await;
    }

    // === R15-04 (P1): `reset_agent_shim_generation` failure MUST abort fresh launch fail-closed ===
    {
        let aid = "ag_r15_04";
        let (o1, s1) = new_orch(&db_path, "h1_r15_04").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 04");
        let old_gen = "sgen_r15_04_old";
        s1.reset_agent_shim_generation(aid, old_gen)
            .expect("seed old gen");
        assert!(
            s1.set_agent_shim_cursor_for_generation(aid, old_gen, 6)
                .expect("set cursor 6")
        );

        // Inject SQLite trigger rejecting `UPDATE OF shim_cursor_generation`.
        s1.execute_raw_sql_batch(
            "CREATE TRIGGER r15_04_block_gen BEFORE UPDATE OF shim_cursor_generation ON agents
                 WHEN NEW.agent_id = 'ag_r15_04'
                 BEGIN SELECT RAISE(ABORT, 'r15_04 injected shim_cursor_generation failure'); END;",
        )
        .expect("trigger 04");

        let g_fail = o1.bump_generation(aid).await;
        let err = o1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                false,
                g_fail,
            )
            .await
            .expect_err("R15-04: reset_agent_shim_generation failure MUST fail launch");
        assert!(
            err.to_string().contains("shim_cursor_generation"),
            "unexpected error: {err}"
        );
        assert!(
            !o1.live_agents.read().await.contains_key(aid),
            "R15-04: failed launch MUST NOT register driver in live_agents"
        );
        assert_eq!(
            s1.get_agent_shim_cursor_with_generation(aid),
            (Some(6), old_gen.to_string()),
            "R15-04: failed launch MUST leave old generation & cursor intact"
        );

        // Drop trigger -> fresh reset succeeds, clears cursor to None, binds new gen!
        s1.execute_raw_sql_batch("DROP TRIGGER r15_04_block_gen;")
            .expect("drop 04");
        let sock = o1.shim_socket_path("a", aid).expect("sock 04");
        let (srv, mut seen_rx, ctrl_tx) = spawn_persistent_acp_shim(sock.clone());
        for _ in 0..40 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let new_gen = "sgen_r15_04_new";
        s1.reset_agent_shim_generation(aid, new_gen)
            .expect("retry reset succeeds");
        assert_eq!(
            s1.get_agent_shim_cursor_with_generation(aid),
            (None, new_gen.to_string())
        );
        let g_ok = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g_ok,
        )
        .await
        .expect("retry launch succeeds");
        for _ in 0..80 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        o1.send_prompt_with_options(
            aid,
            "R15_04_C".into(),
            Some("R15_04_C".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r15_04_c".into()),
        )
        .await
        .expect("send C");
        tokio::time::timeout(Duration::from_secs(3), seen_rx.recv())
            .await
            .expect("seen C")
            .expect("some C");
        ctrl_tx
            .send(MockShimCmd::EmitNoticeUpdate("th-3".into()))
            .await
            .expect("th3");
        ctrl_tx
            .send(MockShimCmd::EmitNoticeUpdate("th-4".into()))
            .await
            .expect("th4");
        for _ in 0..80 {
            if s1.get_agent_shim_cursor(aid) == Some(4) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(4));

        detach_daemon_keep_shim(o1, aid).await;
        drop(s1);
        ctrl_tx
            .send(MockShimCmd::EmitText("r15-04-c-final".into()))
            .await
            .expect("c5");
        ctrl_tx.send(MockShimCmd::EmitEndTurn).await.expect("c6");

        let (o2, s2) = new_orch(&db_path, "h2_r15_04").await;
        o2.reattach_or_recover_agents().await;
        for _ in 0..100 {
            if s2.get_agent_shim_cursor(aid) == Some(6) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        ctrl_tx
            .send(MockShimCmd::EmitNoticeUpdate("frame-7".into()))
            .await
            .expect("f7");
        for _ in 0..100 {
            if s2.get_agent_shim_cursor(aid) == Some(7) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let (evs, _) = s2.fetch_timeline_since(aid, 0, 50).expect("tl 04");
        assert!(evs.iter().any(|e| matches!(
            &e.payload,
            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                if text == "r15-04-c-final"
        )));

        o2.stop_and_wait_driver(aid).await;
        let _ = ctrl_tx.send(MockShimCmd::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), srv).await;
    }

    // === R15-05 (P1): Phase C3a atomically commits generation-conditional cursor (post-C3a crash + cursor write rejection) ===
    for (aid, qid, inject_cursor_fail) in [
        ("ag_r15_05_sub1", "q_r15_05_sub1", false),
        ("ag_r15_05_sub2", "q_r15_05_sub2", true),
    ] {
        let (o1, s1) = new_orch(&db_path, &format!("h1_{aid}")).await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 05");
        let sock = o1.shim_socket_path("a", aid).expect("sock 05");
        let (srv, mut seen_rx, ctrl_tx) = spawn_persistent_acp_shim(sock.clone());
        for _ in 0..40 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire 05");
        for _ in 0..80 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        s1.enqueue_agent_prompt(aid, qid, "R15_05_PROMPT", "R15_05_PROMPT", &[])
            .expect("enq 05");
        let block_trig = format!("r15_05_block_{aid}");
        s1.execute_raw_sql_batch(&format!(
            "CREATE TABLE IF NOT EXISTS r15_05_p (id INTEGER PRIMARY KEY);
                 CREATE TABLE IF NOT EXISTS r15_05_c (pid INTEGER NOT NULL REFERENCES r15_05_p(id) DEFERRABLE INITIALLY DEFERRED);
                 CREATE TRIGGER {block_trig} AFTER INSERT ON timeline_events
                 WHEN NEW.agent_id = '{aid}' AND NEW.event_type = 'user_prompt'
                 BEGIN INSERT INTO r15_05_c(pid) VALUES (999); END;"
        ))
        .expect("trigger 05");

        o1.flush_queued_user_prompt_now_with_policy(aid, qid, true)
            .await
            .expect_err("C1 fails under trigger");
        tokio::time::timeout(Duration::from_secs(3), seen_rx.recv())
            .await
            .expect("seen 05")
            .expect("some 05");
        // Keep spill dir temporarily read-only while frames 3 & 4 arrive so they park in
        // `pending_spill` (`has_unflushed_in_memory_events == true` -> `cursor == 2`,
        // `deferred_shim_seq == 4`), then restore writability before C1->C2->C3 so C3a
        // deterministically executes the atomic deferred cursor advancement `2 -> 4`!
        let spill_dir_05 = o1.spill_dir();
        std::fs::create_dir_all(&spill_dir_05).expect("mkdir spill 05");
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&spill_dir_05, std::fs::Permissions::from_mode(0o500))
                .expect("chmod 500 spill 05");
        }
        ctrl_tx
            .send(MockShimCmd::EmitText("r15-05-single-reply".into()))
            .await
            .expect("text 05");
        ctrl_tx
            .send(MockShimCmd::EmitEndTurn)
            .await
            .expect("end 05");
        for _ in 0..100 {
            let def = o1
                .live_agents
                .read()
                .await
                .get(aid)
                .map(|e| e.deferred_shim_seq.load(Ordering::Acquire))
                .unwrap_or(0);
            if def == 4 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(2));
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&spill_dir_05, std::fs::Permissions::from_mode(0o700))
                .expect("chmod 700 spill 05");
        }
        s1.execute_raw_sql_batch(&format!("DROP TRIGGER {block_trig};"))
            .expect("drop block trig");

        if !inject_cursor_fail {
            // Subcase 1: pause at `protective_flush_post_c3a_barrier` (after C3a commit,
            // BEFORE C3b deletes spill files) and abort daemon!
            let barrier = Arc::new(tokio::sync::Barrier::new(2));
            *o1.protective_flush_post_c3a_barrier.write().await = Some(Arc::clone(&barrier));
            let o1_task = Arc::clone(&o1);
            let aid_s = aid.to_string();
            let qid_s = qid.to_string();
            let flush_handle = tokio::spawn(async move {
                o1_task
                    .flush_queued_user_prompt_now_with_policy(&aid_s, &qid_s, true)
                    .await
            });
            tokio::time::timeout(Duration::from_secs(5), barrier.wait())
                .await
                .expect("paused right after C3a");
            *o1.protective_flush_post_c3a_barrier.write().await = None;

            // Cursor MUST ALREADY be 4 in SQLite BEFORE C3b or settle fallback runs!
            assert_eq!(
                OrbitStore::open(&db_path)
                    .expect("wal post c3a")
                    .get_agent_shim_cursor(aid),
                Some(4),
                "R15-05 Subcase 1: C3a tx MUST atomically advance shim_cursor to 4 BEFORE C3b"
            );
            flush_handle.abort();
            let _ = flush_handle.await;
            detach_daemon_keep_shim(o1, aid).await;
            drop(s1);

            // Cold reattach + idempotent retry cleans lingering spill files with 0 duplicates!
            let (o2, _s2) = new_orch(&db_path, &format!("h2_{aid}")).await;
            o2.reattach_or_recover_agents().await;
            tokio::time::sleep(Duration::from_millis(120)).await;
            o2.flush_queued_user_prompt_now_with_policy(aid, qid, true)
                .await
                .expect("R15-05 Subcase 1: post-C3a retry cleans up tombstone cleanly");

            let wal = OrbitStore::open(&db_path).expect("wal sub1");
            assert_eq!(wal.get_agent_shim_cursor(aid), Some(4));
            let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl sub1");
            let replies: Vec<_> = evs
                .iter()
                .filter(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. }
                            if text == "r15-05-single-reply"
                    )
                })
                .collect();
            assert_eq!(
                replies.len(),
                1,
                "R15-05 Subcase 1: exact 1 finalized reply, 0 duplicates"
            );
            o2.stop_and_wait_driver(aid).await;
        } else {
            // Subcase 2: reject ONLY the `host_kv` shim_cursor update inside C3a -> entire C3a
            // tx MUST roll back (queue = 1, pending dispatch kept, cursor = 2)!
            let cur_key = format!("shim_cursor:{aid}");
            s1.execute_raw_sql_batch(&format!(
                "CREATE TRIGGER r15_05_reject_cur_ins BEFORE INSERT ON host_kv
                     WHEN NEW.key = '{cur_key}'
                     BEGIN SELECT RAISE(ABORT, 'r15_05 injected cursor insert failure'); END;
                     CREATE TRIGGER r15_05_reject_cur_upd BEFORE UPDATE ON host_kv
                     WHEN NEW.key = '{cur_key}'
                     BEGIN SELECT RAISE(ABORT, 'r15_05 injected cursor update failure'); END;"
            ))
            .expect("install cursor reject triggers");

            o1.flush_queued_user_prompt_now_with_policy(aid, qid, true)
                .await
                .expect_err("R15-05 Subcase 2: C3a MUST return Err when cursor update fails");
            assert_eq!(
                s1.get_agent(aid)
                    .expect("ag")
                    .expect("ag")
                    .queued_prompts
                    .len(),
                1,
                "R15-05 Subcase 2: rolled-back C3a MUST preserve queued prompt"
            );
            assert!(
                s1.get_pending_prompt_dispatch(aid, &format!("u_q_{qid}"))
                    .expect("disp")
                    .is_some(),
                "R15-05 Subcase 2: rolled-back C3a MUST preserve pending_prompt_dispatches"
            );
            assert_eq!(s1.get_agent_shim_cursor(aid), Some(2));

            // Drop triggers -> retry commits C3a + cursor=4 atomically, cold reattach -> 1 reply!
            s1.execute_raw_sql_batch(
                "DROP TRIGGER r15_05_reject_cur_ins;
                     DROP TRIGGER r15_05_reject_cur_upd;",
            )
            .expect("drop cursor reject triggers");
            o1.flush_queued_user_prompt_now_with_policy(aid, qid, true)
                .await
                .expect("R15-05 Subcase 2: retry after trigger drop succeeds");
            assert_eq!(s1.get_agent_shim_cursor(aid), Some(4));
            assert!(
                s1.get_agent(aid)
                    .expect("ag")
                    .expect("ag")
                    .queued_prompts
                    .is_empty()
            );

            detach_daemon_keep_shim(o1, aid).await;
            drop(s1);
            let (o2, _s2) = new_orch(&db_path, &format!("h2_{aid}")).await;
            o2.reattach_or_recover_agents().await;
            tokio::time::sleep(Duration::from_millis(120)).await;
            let wal = OrbitStore::open(&db_path).expect("wal sub2");
            assert_eq!(wal.get_agent_shim_cursor(aid), Some(4));
            let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl sub2");
            let replies: Vec<_> = evs
                .iter()
                .filter(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. }
                            if text == "r15-05-single-reply"
                    )
                })
                .collect();
            assert_eq!(
                replies.len(),
                1,
                "R15-05 Subcase 2: exact 1 finalized reply, 0 duplicates"
            );
            o2.stop_and_wait_driver(aid).await;
        }
        let _ = ctrl_tx.send(MockShimCmd::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), srv).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[cfg(unix)]
#[tokio::test]
async fn r16_01_through_r16_04_shim_idempotency_tombstone_atomic_phase_b_and_three_source_prefix() {
    use orbit_protocol::{AcpAgentSource, AcpAgentSpec};
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec, run_shim};

    let home_dir = std::env::temp_dir().join(format!(
        "o_r16_{}",
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    let db_path = home_dir.join("orbit.db");
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let now = Utc::now();

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        AcpAgentSpec {
            id: "r16-peer".into(),
            name: "R16 Real Shim ACP Peer".into(),
            description: "Deterministic local Python ACP peer over real orbit-shim".into(),
            command: "true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("reg acp r16");

    // Deterministic local ACP peer over real `orbit_shim::run_shim` (stdio).
    // Records every received `session/prompt` immediately to `peer_log.jsonl` (fsynced) and
    // gates turn completion on control files in `ctrl_dir` so tests control exact interleavings.
    let peer_script = home_dir.join("r16_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, pathlib, sys, time

ctrl = pathlib.Path(sys.argv[1])
log_path = ctrl / "peer_log.jsonl"

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def record_prompt(req_id, text):
    with open(log_path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps({"id": req_id, "text": text}) + "\n")
        fh.flush()
        os.fsync(fh.fileno())

def wait_file(name):
    p = ctrl / name
    deadline = time.time() + 25.0
    while not p.exists():
        if time.time() > deadline:
            return ""
        time.sleep(0.01)
    try:
        return p.read_text(encoding="utf-8")
    except Exception:
        return ""

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    try:
        req = json.loads(raw)
    except Exception:
        continue
    method = req.get("method", "")
    req_id = req.get("id")
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": req_id, "result": {"protocolVersion": 1}})
    elif method in ("session/new", "session/load"):
        emit({"jsonrpc": "2.0", "id": req_id, "result": {"sessionId": "sess_r16"}})
    elif method == "session/prompt":
        blocks = req.get("params", {}).get("prompt", [])
        text = blocks[0].get("text", "") if blocks else ""
        record_prompt(req_id, text)
        if "PROMPT_A" in text:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r16",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "AAA-prefix"}
                    }
                }
            })
            tail = wait_file("release_a")
            if tail:
                emit({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "sess_r16",
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "content": {"type": "text", "text": tail}
                        }
                    }
                })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_B" in text:
            _ = wait_file("release_b")
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r16",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "BBB-final"}
                    }
                }
            })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_D" in text:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r16",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "DDD-final"}
                    }
                }
            })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write peer script");

    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r16".into(),
        title: "R16 WS".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: WorkspaceSetupStatus::default(),
        mission_goal: None,
        project_root: None,
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    };
    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r16".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r16-peer".into()),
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
        queued_prompts: Vec::new(),
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
    };

    let count_peer_prompts = |ctrl_dir: &Path| -> (usize, usize, usize) {
        let raw = std::fs::read_to_string(ctrl_dir.join("peer_log.jsonl")).unwrap_or_default();
        let (mut a, mut b, mut d) = (0usize, 0usize, 0usize);
        for line in raw.lines() {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(line) {
                let t = v.get("text").and_then(|x| x.as_str()).unwrap_or("");
                if t.contains("PROMPT_A") {
                    a += 1;
                } else if t.contains("PROMPT_B") {
                    b += 1;
                } else if t.contains("PROMPT_D") {
                    d += 1;
                }
            }
        }
        (a, b, d)
    };

    struct SpawnedRealShim(tokio::task::JoinHandle<()>);
    let spawn_real_acp_shim = |sock: PathBuf, ctrl_dir: PathBuf| {
        let script = peer_script.clone();
        let cwd = ws_dir.clone();
        async move {
            std::fs::create_dir_all(&ctrl_dir).expect("mkdir ctrl");
            let spec = ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: format!("r16_{}", &Uuid::new_v4().simple().to_string()[..8]),
                mode: ShimMode::Stdio,
                program: "python3".into(),
                args: vec![
                    "-u".into(),
                    script.to_string_lossy().to_string(),
                    ctrl_dir.to_string_lossy().to_string(),
                ],
                cwd,
                env: HashMap::new(),
                cleanup_paths: Vec::new(),
            };
            let sock_bg = sock.clone();
            let handle = tokio::spawn(async move {
                let _ = run_shim(&sock_bg, spec).await;
            });
            for _ in 0..80 {
                if sock.exists() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(15)).await;
            }
            assert!(sock.exists(), "real orbit-shim socket must bind");
            SpawnedRealShim(handle)
        }
    };

    let kill_real_shim = |sock: PathBuf, spawned: SpawnedRealShim| async move {
        if let Ok(mut client) = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false).await
        {
            let _ = client.kill_and_wait(Duration::from_secs(3)).await;
        }
        if tokio::time::timeout(Duration::from_secs(3), spawned.0)
            .await
            .is_err()
        {
            let _ = std::fs::remove_file(&sock);
        }
    };

    let new_orch = |db: &Path, host: &str| {
        let home_dir = home_dir.clone();
        let db = db.to_path_buf();
        let host = host.to_string();
        async move {
            let s = Arc::new(OrbitStore::open(&db).expect("open db"));
            let o = AgentOrchestrator::new(
                home_dir.clone(),
                host,
                "tok".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&s),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(home_dir),
            )
            .await;
            (o, s)
        }
    };

    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
            }
            drop(o);
        }
    };

    {
        let init_store = OrbitStore::open(&db_path).expect("init db");
        init_store.upsert_workspace(&mk_ws()).expect("ws");
    }

    // === R16-01 Case 1A & Case 1B (control): Surviving shim deduplicates B when peer already
    //     received B before SQLite persisted activation, while preserving control redelivery ===
    for (aid, qid_b, peer_receives_before_restart) in [
        ("ag_r16_01a", "q_r16_01a_b", true),
        ("ag_r16_01b", "q_r16_01b_b", false),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (o1, s1) = new_orch(&db_path, &format!("h1_{aid}")).await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 01");
        let sock = o1.shim_socket_path("a", aid).expect("sock 01");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire 01");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(2));

        // Send A -> peer emits `AAA-prefix` (seq 3).
        o1.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            Some("PROMPT_A".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some(format!("{aid}_m_a")),
        )
        .await
        .expect("send A");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(3) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(3));
        assert_eq!(count_peer_prompts(&ctrl), (1, 0, 0));

        // While A is running, protective flush B succeeds (queue=0, deferred=1, peer B=0).
        s1.enqueue_agent_prompt(aid, qid_b, "PROMPT_B", "PROMPT_B", &[])
            .expect("enq B");
        o1.flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
            .await
            .expect("flush B");
        assert!(
            s1.get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .is_empty()
        );
        assert_eq!(s1.list_driver_deferred_prompts(aid).expect("def").len(), 1);
        assert_eq!(count_peer_prompts(&ctrl), (1, 0, 0));

        if peer_receives_before_restart {
            // Case 1A: Pause old daemon's event ingestion, release A, wait until REAL ACP peer
            // has ALREADY recorded `session/prompt(B)` while SQLite STILL has deferred=1 and
            // shim_cursor=3!
            let gen_guard = o1.test_generation_pause_lock.write().await;
            std::fs::write(ctrl.join("release_a"), "part-a-2").expect("rel A");
            for _ in 0..150 {
                if count_peer_prompts(&ctrl).1 >= 1 {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            assert_eq!(
                count_peer_prompts(&ctrl),
                (1, 1, 0),
                "R16-01 Case 1A: peer MUST have received B before cold detach"
            );
            let wal_before = OrbitStore::open(&db_path).expect("wal before");
            assert_eq!(
                wal_before
                    .list_driver_deferred_prompts(aid)
                    .expect("def before")
                    .len(),
                1,
                "R16-01 Case 1A: SQLite deferred row must still be 1 before cold detach"
            );
            assert_eq!(wal_before.get_agent_shim_cursor(aid), Some(3));
            drop(gen_guard);
        }

        // Cold detach old daemon keeping surviving shim + same peer process + same SQLite DB.
        detach_daemon_keep_shim(o1, aid).await;
        drop(s1);

        let (o2, s2) = new_orch(&db_path, &format!("h2_{aid}")).await;
        o2.reattach_or_recover_agents().await;

        if !peer_receives_before_restart {
            // Case 1B control: release A AFTER cold reattach -> B must be delivered exact-once.
            std::fs::write(ctrl.join("release_a"), "part-a-2").expect("rel A 1B");
            for _ in 0..150 {
                if count_peer_prompts(&ctrl).1 >= 1 {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            assert_eq!(count_peer_prompts(&ctrl), (1, 1, 0));
        }

        // Wait for reattached driver to settle A & activate B, then release B -> Idle.
        tokio::time::sleep(Duration::from_millis(120)).await;
        std::fs::write(ctrl.join("release_b"), "go").expect("rel B");
        for _ in 0..150 {
            let st = s2.get_agent(aid).expect("ag").expect("ag").status;
            if matches!(st, AgentStatus::Idle) {
                let (evs, _) = s2.fetch_timeline_since(aid, 0, 50).expect("tl");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. }
                            if text == "BBB-final"
                    )
                }) {
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }

        // Send D to confirm clean follow-up execution on the same peer.
        o2.send_prompt_with_options(
            aid,
            "PROMPT_D".into(),
            Some("PROMPT_D".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some(format!("{aid}_m_d")),
        )
        .await
        .expect("send D");
        for _ in 0..150 {
            let st = s2.get_agent(aid).expect("ag").expect("ag").status;
            if matches!(st, AgentStatus::Idle) {
                let (evs, _) = s2.fetch_timeline_since(aid, 0, 50).expect("tl");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. }
                            if text == "DDD-final"
                    )
                }) {
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }

        assert_eq!(
            count_peer_prompts(&ctrl),
            (1, 1, 1),
            "R16-01 ({aid}): peer MUST receive A/B/D exact 1/1/1"
        );
        let wal = OrbitStore::open(&db_path).expect("wal 01");
        assert!(
            wal.list_driver_deferred_prompts(aid)
                .expect("def 01")
                .is_empty(),
            "R16-01 ({aid}): driver_deferred_prompts must be 0"
        );
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 100).expect("tl 01");
        let tid_a = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_A" => e.turn_id.clone(),
                _ => None,
            })
            .expect("tid A");
        let tid_b = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_B" => e.turn_id.clone(),
                _ => None,
            })
            .expect("tid B");
        let tid_d = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D" => e.turn_id.clone(),
                _ => None,
            })
            .expect("tid D");
        let a_msgs: Vec<_> = evs
            .iter()
            .filter(|e| {
                e.turn_id.as_deref() == Some(tid_a.as_str())
                    && matches!(&e.payload, TimelinePayload::AssistantMessage { .. })
            })
            .collect();
        let b_msgs: Vec<_> = evs
            .iter()
            .filter(|e| {
                e.turn_id.as_deref() == Some(tid_b.as_str())
                    && matches!(&e.payload, TimelinePayload::AssistantMessage { .. })
            })
            .collect();
        let d_msgs: Vec<_> = evs
            .iter()
            .filter(|e| {
                e.turn_id.as_deref() == Some(tid_d.as_str())
                    && matches!(&e.payload, TimelinePayload::AssistantMessage { .. })
            })
            .collect();
        assert_eq!(
            a_msgs.len(),
            1,
            "R16-01 ({aid}): A exact 1 reply: {a_msgs:?}"
        );
        assert!(matches!(
            &a_msgs[0].payload,
            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                if text == "AAA-prefixpart-a-2"
        ));
        assert_eq!(
            b_msgs.len(),
            1,
            "R16-01 ({aid}): B exact 1 reply: {b_msgs:?}"
        );
        assert!(matches!(
            &b_msgs[0].payload,
            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                if text == "BBB-final"
        ));
        assert_eq!(
            d_msgs.len(),
            1,
            "R16-01 ({aid}): D exact 1 reply: {d_msgs:?}"
        );
        assert!(matches!(
            &d_msgs[0].payload,
            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                if text == "DDD-final"
        ));

        o2.stop_and_wait_driver(aid).await;
        kill_real_shim(sock, shim_handle).await;
    }

    // === R16-02 (P0): Both `Phase B -> TurnActivated -> C3a` and `Phase B -> C3a -> TurnActivated`
    //     leave ZERO deferred rows so post-settlement cold reattach NEVER re-sends B ===
    for (aid, qid_b, activate_before_c3a) in [
        ("ag_r16_02_ord1", "q_r16_02_ord1_b", true),
        ("ag_r16_02_ord2", "q_r16_02_ord2_b", false),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (o1, s1) = new_orch(&db_path, &format!("h1_{aid}")).await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 02");
        let sock = o1.shim_socket_path("a", aid).expect("sock 02");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire 02");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        o1.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            Some("PROMPT_A".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some(format!("{aid}_m_a")),
        )
        .await
        .expect("send A 02");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(3) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        s1.enqueue_agent_prompt(aid, qid_b, "PROMPT_B", "PROMPT_B", &[])
            .expect("enq B 02");

        if activate_before_c3a {
            // Order 1: Hold flush B right after Phase B (before C1/C3a) -> release A -> B
            // activates while pending_prompt_dispatches still exists -> transitions row to
            // `'activated'` tombstone -> resume C1/C3a -> consumes tombstone (0 rows remain)!
            let barrier = Arc::new(tokio::sync::Barrier::new(2));
            *o1.protective_flush_pre_c1_barrier.write().await = Some(Arc::clone(&barrier));
            let o1_bg = Arc::clone(&o1);
            let aid_s = aid.to_string();
            let qid_s = qid_b.to_string();
            let flush_task = tokio::spawn(async move {
                o1_bg
                    .flush_queued_user_prompt_now_with_policy(&aid_s, &qid_s, true)
                    .await
            });
            tokio::time::timeout(Duration::from_secs(5), barrier.wait())
                .await
                .expect("paused pre-C1");
            *o1.protective_flush_pre_c1_barrier.write().await = None;

            // Release A so peer receives B and `TurnActivated(B)` runs BEFORE C3a!
            std::fs::write(ctrl.join("release_a"), "part-a-2").expect("rel A 02-1");
            for _ in 0..150 {
                let wal_mid = OrbitStore::open(&db_path).expect("wal mid");
                let queued_len = wal_mid
                    .list_driver_deferred_prompts(aid)
                    .expect("def mid")
                    .len();
                if count_peer_prompts(&ctrl).1 >= 1 && queued_len == 0 {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            let wal_mid = OrbitStore::open(&db_path).expect("wal mid check");
            assert_eq!(count_peer_prompts(&ctrl), (1, 1, 0));
            assert_eq!(
                wal_mid
                    .list_driver_deferred_prompts(aid)
                    .expect("def mid")
                    .len(),
                0,
                "R16-02 Order 1: queued deferred rows must drop to 0 on TurnActivated"
            );
            assert!(
                wal_mid
                    .get_pending_prompt_dispatch(aid, &format!("u_q_{qid_b}"))
                    .expect("disp mid")
                    .is_some(),
                "R16-02 Order 1: pending_prompt_dispatches must still exist pre-C3a"
            );

            // Resume C1 -> C2 -> C3a: MUST consume `'activated'` tombstone instead of
            // re-inserting `'queued'`!
            tokio::time::timeout(Duration::from_secs(5), barrier.wait())
                .await
                .expect("resume C1/C3a");
            tokio::time::timeout(Duration::from_secs(5), flush_task)
                .await
                .expect("join flush 02")
                .expect("flush task ok")
                .expect("flush B ok");
            let wal_post = OrbitStore::open(&db_path).expect("wal post c3a");
            assert_eq!(
                wal_post
                    .list_driver_deferred_prompts(aid)
                    .expect("def post")
                    .len(),
                0,
                "R16-02 Order 1: C3a MUST NOT resurrect B as queued in driver_deferred_prompts"
            );
            assert!(
                wal_post
                    .get_agent(aid)
                    .expect("ag")
                    .expect("ag")
                    .queued_prompts
                    .is_empty()
            );
        } else {
            // Order 2: Phase B -> C3a completes first (deferred=1) -> release A -> TurnActivated
            // deletes deferred row cleanly!
            o1.flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
                .await
                .expect("flush B 02-2");
            assert_eq!(
                s1.list_driver_deferred_prompts(aid)
                    .expect("def 02-2")
                    .len(),
                1
            );
            std::fs::write(ctrl.join("release_a"), "part-a-2").expect("rel A 02-2");
            for _ in 0..150 {
                if count_peer_prompts(&ctrl).1 >= 1
                    && s1
                        .list_driver_deferred_prompts(aid)
                        .expect("def")
                        .is_empty()
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            assert!(
                s1.list_driver_deferred_prompts(aid)
                    .expect("def 02-2 cleared")
                    .is_empty()
            );
        }

        // Finish B completely, flush cursors, cold reattach, and send D -> B MUST NOT replay!
        std::fs::write(ctrl.join("release_b"), "go").expect("rel B 02");
        for _ in 0..150 {
            let st = s1.get_agent(aid).expect("ag").expect("ag").status;
            if matches!(st, AgentStatus::Idle) {
                let (evs, _) = s1.fetch_timeline_since(aid, 0, 50).expect("tl");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. }
                            if text == "BBB-final"
                    )
                }) {
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        o1.flush_all_shim_cursors().await;
        detach_daemon_keep_shim(o1, aid).await;
        drop(s1);

        let (o2, s2) = new_orch(&db_path, &format!("h2_{aid}")).await;
        o2.reattach_or_recover_agents().await;
        tokio::time::sleep(Duration::from_millis(120)).await;
        o2.send_prompt_with_options(
            aid,
            "PROMPT_D".into(),
            Some("PROMPT_D".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some(format!("{aid}_m_d")),
        )
        .await
        .expect("send D 02");
        for _ in 0..150 {
            let st = s2.get_agent(aid).expect("ag").expect("ag").status;
            if matches!(st, AgentStatus::Idle) {
                let (evs, _) = s2.fetch_timeline_since(aid, 0, 50).expect("tl");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. }
                            if text == "DDD-final"
                    )
                }) {
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }

        assert_eq!(
            count_peer_prompts(&ctrl),
            (1, 1, 1),
            "R16-02 ({aid}): post-settlement cold reattach MUST deliver A/B/D = 1/1/1"
        );
        assert!(
            s2.list_driver_deferred_prompts(aid)
                .expect("def final 02")
                .is_empty()
        );
        o2.stop_and_wait_driver(aid).await;
        kill_real_shim(sock, shim_handle).await;
    }

    // === R16-03 (P0): Atomic Phase B tx rolls back `'delivered'` when `driver_deferred_prompts`
    //     insert fails; cold reattach reconciles stale `'prepared'` and delivers B exact-once ===
    {
        let aid = "ag_r16_03";
        let qid_b = "q_r16_03_b";
        let mid_b = format!("u_q_{qid_b}");
        let ctrl = home_dir.join("ctrl_r16_03");
        let (o1, s1) = new_orch(&db_path, "h1_r16_03").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 03");
        let sock = o1.shim_socket_path("a", aid).expect("sock 03");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire 03");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        o1.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            Some("PROMPT_A".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r16_03_m_a".into()),
        )
        .await
        .expect("send A 03");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(3) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }

        // Enqueue B and inject failure ONLY on `driver_deferred_prompts` INSERT!
        s1.enqueue_agent_prompt(aid, qid_b, "PROMPT_B", "PROMPT_B", &[])
            .expect("enq B 03");
        s1.execute_raw_sql_batch(
            "CREATE TRIGGER r16_03_fail_deferred BEFORE INSERT ON driver_deferred_prompts
                 WHEN NEW.agent_id = 'ag_r16_03'
                 BEGIN SELECT RAISE(ABORT, 'r16_03 injected driver_deferred_prompts insert failure'); END;",
        )
        .expect("trigger 03");

        o1.flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
            .await
            .expect_err(
                "R16-03: Phase B MUST fail and roll back when driver_deferred_prompts write fails",
            );

        let wal_fail = OrbitStore::open(&db_path).expect("wal fail 03");
        let disp_fail = wal_fail
            .get_pending_prompt_dispatch(aid, &mid_b)
            .expect("disp 03")
            .expect("pending dispatch must survive as prepared");
        assert_eq!(
            disp_fail.state, "prepared",
            "R16-03: failed atomic Phase B MUST roll back pending_prompt_dispatches to 'prepared'"
        );
        assert!(
            wal_fail
                .list_driver_deferred_prompts(aid)
                .expect("def 03")
                .is_empty()
        );
        assert_eq!(
            wal_fail
                .get_agent(aid)
                .expect("ag 03")
                .expect("ag 03")
                .queued_prompts
                .len(),
            1,
            "R16-03: user queue MUST remain 1 after rolled-back Phase B"
        );
        assert_eq!(count_peer_prompts(&ctrl), (1, 0, 0));

        // Detach old daemon keeping surviving shim + peer + DB, drop fault trigger, cold
        // reattach, and retry original queue_id -> MUST deliver B exact-once!
        detach_daemon_keep_shim(o1, aid).await;
        s1.execute_raw_sql_batch("DROP TRIGGER r16_03_fail_deferred;")
            .expect("drop trigger 03");
        drop(s1);

        let (o2, s2) = new_orch(&db_path, "h2_r16_03").await;
        o2.reattach_or_recover_agents().await;
        tokio::time::sleep(Duration::from_millis(80)).await;

        o2.flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
            .await
            .expect("R16-03: retry after cold reattach MUST succeed");
        assert!(
            s2.get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .is_empty()
        );
        assert_eq!(
            s2.list_driver_deferred_prompts(aid)
                .expect("def retry")
                .len(),
            1,
            "R16-03: retried busy B must now be durably queued in driver_deferred_prompts"
        );

        // Release A -> peer receives B exact-once -> release B -> send D!
        std::fs::write(ctrl.join("release_a"), "part-a-2").expect("rel A 03");
        for _ in 0..150 {
            if count_peer_prompts(&ctrl).1 >= 1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        std::fs::write(ctrl.join("release_b"), "go").expect("rel B 03");
        for _ in 0..150 {
            let st = s2.get_agent(aid).expect("ag").expect("ag").status;
            if matches!(st, AgentStatus::Idle) {
                let (evs, _) = s2.fetch_timeline_since(aid, 0, 50).expect("tl 03");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. }
                            if text == "BBB-final"
                    )
                }) {
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        o2.send_prompt_with_options(
            aid,
            "PROMPT_D".into(),
            Some("PROMPT_D".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r16_03_m_d".into()),
        )
        .await
        .expect("send D 03");
        for _ in 0..150 {
            let st = s2.get_agent(aid).expect("ag").expect("ag").status;
            if matches!(st, AgentStatus::Idle) {
                let (evs, _) = s2.fetch_timeline_since(aid, 0, 50).expect("tl 03");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. }
                            if text == "DDD-final"
                    )
                }) {
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }

        assert_eq!(
            count_peer_prompts(&ctrl),
            (1, 1, 1),
            "R16-03: peer MUST receive A/B/D = 1/1/1 (NEVER 1/0/1!)"
        );
        let (evs, _) = s2.fetch_timeline_since(aid, 0, 100).expect("tl 03 final");
        let b_user_prompts: Vec<_> = evs
            .iter()
            .filter(|e| matches!(&e.payload, TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_B"))
            .collect();
        assert_eq!(b_user_prompts.len(), 1, "R16-03: exact 1 UserPrompt B");
        let tid_b = b_user_prompts[0].turn_id.clone().expect("tid B 03");
        let b_replies: Vec<_> = evs
            .iter()
            .filter(|e| {
                e.turn_id.as_deref() == Some(tid_b.as_str())
                    && matches!(&e.payload, TimelinePayload::AssistantMessage { .. })
            })
            .collect();
        assert_eq!(b_replies.len(), 1, "R16-03: exact 1 B reply: {b_replies:?}");
        assert!(matches!(
            &b_replies[0].payload,
            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                if text == "BBB-final"
        ));

        o2.stop_and_wait_driver(aid).await;
        kill_real_shim(sock, shim_handle).await;
    }

    // === R16-04 (P1): Cold reattach hydrates open streaming prefix across main timeline +
    //     verified `.jsonl` spill + SQLite replay tail, matching continuous output byte-for-byte ===
    let mut r16_04_outputs: Vec<String> = Vec::new();
    for (aid, qid_a, with_cold_reattach) in [
        ("ag_r16_04_cont", "q_r16_04_cont", false),
        ("ag_r16_04_reattach", "q_r16_04_reattach", true),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (o1, s1) = new_orch(&db_path, &format!("h1_{aid}")).await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 04");
        let sock = o1.shim_socket_path("a", aid).expect("sock 04");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire 04");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        s1.enqueue_agent_prompt(aid, qid_a, "PROMPT_A", "PROMPT_A", &[])
            .expect("enq A 04");

        if !with_cold_reattach {
            o1.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
                .await
                .expect("flush A cont");
            for _ in 0..100 {
                if s1.get_agent_shim_cursor(aid) == Some(3) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            std::fs::write(ctrl.join("release_a"), "AAA-final").expect("rel A cont");
            for _ in 0..150 {
                if s1.get_agent_shim_cursor(aid) == Some(5)
                    && matches!(
                        s1.get_agent(aid).expect("ag").expect("ag").status,
                        AgentStatus::Idle
                    )
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            let (evs, _) = s1.fetch_timeline_since(aid, 0, 50).expect("tl cont");
            let replies: Vec<_> = evs
                .iter()
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } => Some(text.clone()),
                    _ => None,
                })
                .collect();
            assert_eq!(replies, vec!["AAA-prefixAAA-final".to_string()]);
            r16_04_outputs.push(replies[0].clone());
            o1.stop_and_wait_driver(aid).await;
        } else {
            // Inject C1 deferred FK failure so `AAA-prefix` spills ONLY to `.jsonl` while
            // `shim_cursor` advances to 3 and main `timeline_events` has 0 rows!
            let trig = "r16_04_block_c1";
            s1.execute_raw_sql_batch(&format!(
                "CREATE TABLE IF NOT EXISTS r16_04_p (id INTEGER PRIMARY KEY);
                     CREATE TABLE IF NOT EXISTS r16_04_c (pid INTEGER NOT NULL REFERENCES r16_04_p(id) DEFERRABLE INITIALLY DEFERRED);
                     CREATE TRIGGER {trig} AFTER INSERT ON timeline_events
                     WHEN NEW.agent_id = '{aid}' AND NEW.event_type = 'user_prompt'
                     BEGIN INSERT INTO r16_04_c(pid) VALUES (999); END;"
            ))
            .expect("trigger 04");

            o1.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
                .await
                .expect_err("R16-04: C1 fails under trigger");
            // Wait until `AAA-prefix` (seq 3) is written to `.jsonl` AND `shim_cursor` == 3!
            let mid_a = format!("u_q_{qid_a}");
            let jsonl_path = spill_jsonl_path(&o1.spill_dir(), aid, &mid_a);
            for _ in 0..150 {
                let has_prefix = std::fs::read_to_string(&jsonl_path)
                    .map(|s| s.contains("AAA-prefix"))
                    .unwrap_or(false);
                if has_prefix && s1.get_agent_shim_cursor(aid) == Some(3) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            assert!(
                std::fs::read_to_string(&jsonl_path)
                    .expect("jsonl exists")
                    .contains("AAA-prefix"),
                "R16-04: AAA-prefix must be spilled to JSONL"
            );
            assert_eq!(s1.get_agent_shim_cursor(aid), Some(3));
            let (pre_evs, _) = s1.fetch_timeline_since(aid, 0, 50).expect("pre tl");
            assert!(
                !pre_evs
                    .iter()
                    .any(|e| matches!(&e.payload, TimelinePayload::AssistantMessage { .. })),
                "R16-04: main timeline must have 0 assistant rows before cold reattach"
            );

            // Cold detach & reattach on same shim + DB -> provider MUST hydrate `AAA-prefix`
            // from `.jsonl`!
            detach_daemon_keep_shim(o1, aid).await;
            drop(s1);

            let (o2, s2) = new_orch(&db_path, &format!("h2_{aid}")).await;
            o2.reattach_or_recover_agents().await;
            tokio::time::sleep(Duration::from_millis(100)).await;

            // Release `AAA-final` + `end_turn` while C1 fault is still active, then drop C1
            // fault and settle by original `queue_id`!
            std::fs::write(ctrl.join("release_a"), "AAA-final").expect("rel A 04");
            for _ in 0..150 {
                if s2.get_agent_shim_cursor(aid) == Some(5) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            s2.execute_raw_sql_batch(&format!("DROP TRIGGER {trig};"))
                .expect("drop trig 04");
            o2.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
                .await
                .expect("R16-04: settle flush by original queue_id succeeds");

            let wal = OrbitStore::open(&db_path).expect("wal 04");
            assert_eq!(wal.get_agent_shim_cursor(aid), Some(5));
            assert!(
                wal.get_agent(aid)
                    .expect("ag 04")
                    .expect("ag 04")
                    .queued_prompts
                    .is_empty()
            );
            let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl 04");
            let tid_a = evs
                .iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_A" => {
                        e.turn_id.clone()
                    }
                    _ => None,
                })
                .expect("tid A 04");
            let a_replies: Vec<_> = evs
                .iter()
                .filter(|e| {
                    e.turn_id.as_deref() == Some(tid_a.as_str())
                        && matches!(&e.payload, TimelinePayload::AssistantMessage { .. })
                })
                .collect();
            assert_eq!(
                a_replies.len(),
                1,
                "R16-04: A must have EXACT 1 assistant reply (got {a_replies:?})"
            );
            let final_text = match &a_replies[0].payload {
                TimelinePayload::AssistantMessage {
                    text,
                    streaming: false,
                    ..
                } => text.clone(),
                other => panic!("R16-04: expected finalized AssistantMessage, got {other:?}"),
            };
            assert_eq!(
                final_text, "AAA-prefixAAA-final",
                "R16-04: cold reattach MUST preserve spilled prefix `AAA-prefix` before `AAA-final`"
            );
            r16_04_outputs.push(final_text);
            o2.stop_and_wait_driver(aid).await;
        }
        kill_real_shim(sock, shim_handle).await;
    }
    assert_eq!(
        r16_04_outputs[0], r16_04_outputs[1],
        "R16-04: continuous and cold-reattached outputs MUST be byte-for-byte identical"
    );

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[cfg(unix)]
#[tokio::test]
async fn r17_01_through_r17_05_frame_boundary_replay_backpressure_retry_monotonic_merge_and_tail_provenance()
 {
    use orbit_protocol::{AcpAgentSource, AcpAgentSpec};
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec, run_shim};

    let home_dir = std::env::temp_dir().join(format!(
        "o_r17_{}",
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    let db_path = home_dir.join("orbit.db");
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let now = Utc::now();

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        AcpAgentSpec {
            id: "r17-peer".into(),
            name: "R17 Real Shim ACP Peer".into(),
            description: "Deterministic local Python ACP peer for R17-01..R17-05".into(),
            command: "true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("reg acp r17");

    // Deterministic local ACP peer over real `orbit_shim::run_shim` (stdio).
    // Supports:
    // - `pause_stdin` file: sleeps before reading next stdin line (for R17-03 512 KB pipe backpressure)
    // - `PROMPT_A`: emits `AAA-prefix`, waits for optional `release_a_mid` (emits `AAA-middle`) and
    //   `release_a` (emits tail + `end_turn`)
    // - `PROMPT_B`: waits for `release_b`, emits `BBB-final` + `end_turn`
    // - `PROMPT_EEE_<k>`: immediately emits `EEE-<k>-final` + `end_turn`
    // - `PROMPT_D`: immediately emits `DDD-final` + `end_turn`
    let peer_script = home_dir.join("r17_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, pathlib, queue, select, sys, threading, time

ctrl = pathlib.Path(sys.argv[1])
log_path = ctrl / "peer_log.jsonl"

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def record_prompt(req_id, text):
    with open(log_path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps({"id": req_id, "text": text}) + "\n")
        fh.flush()
        os.fsync(fh.fileno())

def wait_file(name):
    p = ctrl / name
    deadline = time.time() + 25.0
    while not p.exists():
        if time.time() > deadline:
            return ""
        time.sleep(0.01)
    try:
        return p.read_text(encoding="utf-8")
    except Exception:
        return ""

def maybe_wait_stdin_pause():
    p = ctrl / "pause_stdin"
    deadline = time.time() + 15.0
    while p.exists() and time.time() < deadline:
        time.sleep(0.02)

cmd_q = queue.Queue()

def stdin_reader():
    while True:
        maybe_wait_stdin_pause()
        rlist, _, _ = select.select([sys.stdin], [], [], 0.02)
        if not rlist:
            continue
        if (ctrl / "pause_stdin").exists():
            continue
        raw = sys.stdin.readline()
        if not raw:
            cmd_q.put(None)
            break
        raw = raw.strip()
        if raw.startswith("{"):
            cmd_q.put(raw)

threading.Thread(target=stdin_reader, daemon=True).start()

while True:
    raw = cmd_q.get()
    if raw is None:
        break
    try:
        req = json.loads(raw)
    except Exception:
        continue
    method = req.get("method", "")
    req_id = req.get("id")
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": req_id, "result": {"protocolVersion": 1}})
    elif method in ("session/new", "session/load"):
        emit({"jsonrpc": "2.0", "id": req_id, "result": {"sessionId": "sess_r17"}})
    elif method == "session/prompt":
        blocks = req.get("params", {}).get("prompt", [])
        text = blocks[0].get("text", "") if blocks else ""
        record_prompt(req_id, text)
        if "PROMPT_A_THREE" in text:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r17",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "AAA-prefix"}
                    }
                }
            })
            mid = wait_file("release_a_mid")
            if mid:
                emit({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "sess_r17",
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "content": {"type": "text", "text": mid}
                        }
                    }
                })
            tail = wait_file("release_a")
            if tail:
                emit({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "sess_r17",
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "content": {"type": "text", "text": tail}
                        }
                    }
                })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_A" in text:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r17",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "AAA-prefix"}
                    }
                }
            })
            tail = wait_file("release_a")
            if tail:
                emit({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "sess_r17",
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "content": {"type": "text", "text": tail}
                        }
                    }
                })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_B" in text:
            _ = wait_file("release_b")
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r17",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "BBB-final"}
                    }
                }
            })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_EEE_" in text:
            idx = text.split("PROMPT_EEE_", 1)[1].strip().split()[0]
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r17",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": f"EEE-{idx}-final"}
                    }
                }
            })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_D" in text:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r17",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "DDD-final"}
                    }
                }
            })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r17 peer script");

    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r17".into(),
        title: "R17 WS".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: WorkspaceSetupStatus::default(),
        mission_goal: None,
        project_root: None,
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    };
    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r17".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r17-peer".into()),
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
        queued_prompts: Vec::new(),
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
    };

    let count_peer_prompts = |ctrl_dir: &Path| -> (usize, usize, usize, usize) {
        let raw = std::fs::read_to_string(ctrl_dir.join("peer_log.jsonl")).unwrap_or_default();
        let (mut a, mut b, mut e, mut d) = (0usize, 0usize, 0usize, 0usize);
        for line in raw.lines() {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(line) {
                let t = v.get("text").and_then(|x| x.as_str()).unwrap_or("");
                if t.contains("PROMPT_A") {
                    a += 1;
                } else if t.contains("PROMPT_B") {
                    b += 1;
                } else if t.contains("PROMPT_EEE_") {
                    e += 1;
                } else if t.contains("PROMPT_D") {
                    d += 1;
                }
            }
        }
        (a, b, e, d)
    };

    struct SpawnedR17Shim(tokio::task::JoinHandle<()>);
    let spawn_real_acp_shim = |sock: PathBuf, ctrl_dir: PathBuf| {
        let script = peer_script.clone();
        let cwd = ws_dir.clone();
        async move {
            std::fs::create_dir_all(&ctrl_dir).expect("mkdir ctrl");
            let spec = ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: format!("r17_{}", &Uuid::new_v4().simple().to_string()[..8]),
                mode: ShimMode::Stdio,
                program: "python3".into(),
                args: vec![
                    "-u".into(),
                    script.to_string_lossy().to_string(),
                    ctrl_dir.to_string_lossy().to_string(),
                ],
                cwd,
                env: HashMap::new(),
                cleanup_paths: Vec::new(),
            };
            let sock_bg = sock.clone();
            let handle = tokio::spawn(async move {
                let _ = run_shim(&sock_bg, spec).await;
            });
            for _ in 0..80 {
                if sock.exists() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(15)).await;
            }
            assert!(sock.exists(), "real r17 shim socket must bind");
            SpawnedR17Shim(handle)
        }
    };

    let kill_real_shim = |sock: PathBuf, spawned: SpawnedR17Shim| async move {
        if let Ok(mut client) = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false).await
        {
            let _ = client.kill_and_wait(Duration::from_secs(3)).await;
        }
        if tokio::time::timeout(Duration::from_secs(3), spawned.0)
            .await
            .is_err()
        {
            let _ = std::fs::remove_file(&sock);
        }
    };

    let new_orch = |db: &Path, host: &str| {
        let home_dir = home_dir.clone();
        let db = db.to_path_buf();
        let host = host.to_string();
        async move {
            let s = Arc::new(OrbitStore::open(&db).expect("open db"));
            let o = AgentOrchestrator::new(
                home_dir.clone(),
                host,
                "tok".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&s),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(home_dir),
            )
            .await;
            (o, s)
        }
    };

    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
            }
            drop(o);
        }
    };

    {
        let init_store = OrbitStore::open(&db_path).expect("init db");
        init_store.upsert_workspace(&mk_ws()).expect("ws");
    }

    // === R17-01 (P0): 0, 1, 12, AND 140 follow-ups after failed B deferred deletion ->
    //     cold reattach + D MUST preserve B="BBB-final", unique per-turn replies, and D=1 ===
    for followup_count in [0usize, 1, 12, 140] {
        let aid = format!("ag_r17_01_{followup_count}");
        let qid_b = format!("q_r17_01_{followup_count}_b");
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (o1, s1) = new_orch(&db_path, &format!("h1_{aid}")).await;
        let ag = mk_agent(&aid);
        s1.upsert_agent(&ag, None).expect("upsert 01");
        let sock = o1.shim_socket_path("a", &aid).expect("sock 01");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(&aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire 01");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(&aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        o1.send_prompt_with_options(
            &aid,
            "PROMPT_A".into(),
            Some("PROMPT_A".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some(format!("{aid}_m_a")),
        )
        .await
        .expect("send A");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(&aid) == Some(3) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(&aid), Some(3));

        s1.enqueue_agent_prompt(&aid, &qid_b, "PROMPT_B", "PROMPT_B", &[])
            .expect("enq B");
        o1.flush_queued_user_prompt_now_with_policy(&aid, &qid_b, true)
            .await
            .expect("flush B");
        assert_eq!(s1.list_driver_deferred_prompts(&aid).expect("def").len(), 1);

        // Temporarily reject ONLY B's activation delete (`u_q_{qid_b}`) so `shim_cursor` freezes
        // at 4 while A, B, and all `followup_count` follow-up prompts finish normally into SQLite!
        let trig = format!("r17_01_block_del_{followup_count}");
        s1.execute_raw_sql_batch(&format!(
            "CREATE TRIGGER {trig} BEFORE DELETE ON driver_deferred_prompts
                 WHEN OLD.agent_id = '{aid}' AND OLD.message_id = 'u_q_{qid_b}'
                 BEGIN SELECT RAISE(ABORT, 'r17_01 injected deferred delete failure'); END;"
        ))
        .expect("create del trig");

        std::fs::write(ctrl.join("release_a"), "part-a-2").expect("rel A");
        std::fs::write(ctrl.join("release_b"), "go").expect("rel B");
        for _ in 0..200 {
            let st = s1.get_agent(&aid).expect("ag").expect("ag").status;
            if matches!(st, AgentStatus::Idle)
                && s1
                    .fetch_timeline_since(&aid, 0, 50)
                    .expect("tl")
                    .0
                    .iter()
                    .any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                                if text == "BBB-final"
                        )
                    })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(
            s1.get_agent_shim_cursor(&aid),
            Some(4),
            "R17-01 ({followup_count}): cursor must freeze at 4 (last frame before A end_turn/B activation delete error)"
        );

        // Execute `followup_count` sequential distinct prompts (`PROMPT_EEE_1`..`PROMPT_EEE_N`).
        for idx in 1..=followup_count {
            let prompt_txt = format!("PROMPT_EEE_{idx}");
            let expected_reply = format!("EEE-{idx}-final");
            o1.send_prompt_with_options(
                &aid,
                prompt_txt.clone(),
                Some(prompt_txt),
                vec![],
                ActiveTurnBehavior::Steer,
                Some(format!("{aid}_m_e_{idx}")),
            )
            .await
            .expect("send EEE");
            for _ in 0..200 {
                let st = s1.get_agent(&aid).expect("ag").expect("ag").status;
                if matches!(st, AgentStatus::Idle) {
                    let recent = s1.fetch_recent_timeline(&aid, 6).expect("recent");
                    if recent.iter().any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                                if text == &expected_reply
                        )
                    }) {
                        break;
                    }
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        }

        // Drop fault trigger, cold detach, cold reattach on SAME shim + DB, then send D!
        s1.execute_raw_sql_batch(&format!("DROP TRIGGER {trig};"))
            .expect("drop del trig");
        detach_daemon_keep_shim(o1, &aid).await;
        drop(s1);

        let (o2, s2) = new_orch(&db_path, &format!("h2_{aid}")).await;
        o2.reattach_or_recover_agents().await;
        tokio::time::sleep(Duration::from_millis(80)).await;
        assert!(
            matches!(
                s2.get_agent(&aid).expect("ag").expect("ag").status,
                AgentStatus::Idle
            ),
            "R17-01 ({followup_count}): reattached idle session MUST NOT stay wedged in Running"
        );
        assert!(
            s2.list_driver_deferred_prompts(&aid)
                .expect("def cleared")
                .is_empty(),
            "R17-01 ({followup_count}): stale settled B row must be cleared on reattach"
        );

        o2.send_prompt_with_options(
            &aid,
            "PROMPT_D".into(),
            Some("PROMPT_D".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some(format!("{aid}_m_d")),
        )
        .await
        .expect("send D");
        for _ in 0..200 {
            let st = s2.get_agent(&aid).expect("ag").expect("ag").status;
            if matches!(st, AgentStatus::Idle)
                && s2
                    .fetch_recent_timeline(&aid, 6)
                    .expect("recent D")
                    .iter()
                    .any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                                if text == "DDD-final"
                        )
                    })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }

        assert_eq!(
            count_peer_prompts(&ctrl),
            (1, 1, followup_count, 1),
            "R17-01 ({followup_count}): peer must receive A=1, B=1, EEE={followup_count}, D=1"
        );
        let (evs, _) = s2
            .fetch_timeline_since(&aid, 0, followup_count * 4 + 64)
            .expect("tl all");
        let mut prompt_tid_by_text: HashMap<String, String> = HashMap::new();
        let mut assistant_by_tid: HashMap<String, Vec<String>> = HashMap::new();
        let mut total_bbb_final = 0usize;
        for ev in &evs {
            match &ev.payload {
                TimelinePayload::UserPrompt { text, .. } => {
                    if let Some(ref tid) = ev.turn_id {
                        prompt_tid_by_text.insert(text.clone(), tid.clone());
                    }
                }
                TimelinePayload::AssistantMessage {
                    text,
                    streaming: false,
                    ..
                } => {
                    if text == "BBB-final" {
                        total_bbb_final += 1;
                    }
                    if let Some(ref tid) = ev.turn_id {
                        assistant_by_tid
                            .entry(tid.clone())
                            .or_default()
                            .push(text.clone());
                    }
                }
                _ => {}
            }
        }
        assert_eq!(
            total_bbb_final, 1,
            "R17-01 ({followup_count}): timeline must have strictly 1 BBB-final globally"
        );
        let tid_b = prompt_tid_by_text.get("PROMPT_B").expect("tid B");
        assert_eq!(
            assistant_by_tid.get(tid_b),
            Some(&vec!["BBB-final".to_string()]),
            "R17-01 ({followup_count}): B's turn MUST remain strictly BBB-final"
        );
        let tid_d = prompt_tid_by_text.get("PROMPT_D").expect("tid D");
        assert_eq!(
            assistant_by_tid.get(tid_d),
            Some(&vec!["DDD-final".to_string()]),
            "R17-01 ({followup_count}): D's turn MUST have strictly DDD-final"
        );
        for idx in 1..=followup_count {
            let tid_e = prompt_tid_by_text
                .get(&format!("PROMPT_EEE_{idx}"))
                .expect("tid EEE");
            assert_eq!(
                assistant_by_tid.get(tid_e),
                Some(&vec![format!("EEE-{idx}-final")]),
                "R17-01 ({followup_count}): EEE-{idx} MUST have strictly EEE-{idx}-final (no cross-turn BBB-final)"
            );
        }

        o2.stop_and_wait_driver(&aid).await;
        kill_real_shim(sock, shim_handle).await;
    }

    // === R17-03 (P1): 512 KB stdin backpressure + R16-03 single insert fault -> cold reattach
    //     while backed up -> drain pipe -> direct formal retry succeeds on FIRST call! ===
    {
        let aid = "ag_r17_03";
        let qid_b = "q_r17_03_b";
        let ctrl = home_dir.join("ctrl_r17_03");
        let (o1, s1) = new_orch(&db_path, "h1_r17_03").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 03");
        let sock = o1.shim_socket_path("a", aid).expect("sock 03");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire 03");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        o1.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            Some("PROMPT_A".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r17_03_m_a".into()),
        )
        .await
        .expect("send A 03");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(3) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }

        // Enqueue B and inject R16-03 failure on `driver_deferred_prompts` INSERT -> B stays
        // `'prepared'`, queue = 1, peer B = 0.
        s1.enqueue_agent_prompt(aid, qid_b, "PROMPT_B", "PROMPT_B", &[])
            .expect("enq B 03");
        s1.execute_raw_sql_batch(
            "CREATE TRIGGER r17_03_fail_def BEFORE INSERT ON driver_deferred_prompts
                 WHEN NEW.agent_id = 'ag_r17_03'
                 BEGIN SELECT RAISE(ABORT, 'r17_03 injected deferred insert fail'); END;",
        )
        .expect("trig 03");
        o1.flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
            .await
            .expect_err("Phase B must roll back under trigger");
        s1.execute_raw_sql_batch("DROP TRIGGER r17_03_fail_def;")
            .expect("drop trig 03");

        // Cold detach first, then pause peer stdin & push a 512 KB padding frame to block the
        // surviving shim's serial writer BEFORE cold reattach!
        detach_daemon_keep_shim(o1, aid).await;
        drop(s1);

        std::fs::write(ctrl.join("pause_stdin"), "1").expect("pause stdin");
        tokio::time::sleep(Duration::from_millis(50)).await;
        let bp_client = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
            .await
            .expect("bp client");
        bp_client
            .write_stdin_line("P".repeat(512_000))
            .await
            .expect("write 512KB pad");
        tokio::time::sleep(Duration::from_millis(60)).await;
        drop(bp_client);

        let bp_probe = ShimClient::query_reattach_state(&sock)
            .await
            .expect("bp probe");
        assert!(
            !bp_probe.prompt_tracking,
            "R17-03: surviving shim MUST report prompt_tracking=false while stdin writer is blocked"
        );

        // Cold reattach while pipe is STILL backed up -> boot gets `prompt_tracking == false`,
        // so `'prepared'` remains intact.
        let (o2, s2) = new_orch(&db_path, "h2_r17_03").await;
        o2.reattach_or_recover_agents().await;
        assert!(
            s2.get_pending_prompt_dispatch(aid, &format!("u_q_{qid_b}"))
                .expect("disp")
                .is_some_and(|d| d.state == "prepared"),
            "R17-03: backed-up reattach must keep prepared row untouched until pipe drains"
        );

        // Drain pipe (NO second cold reattach!) -> wait until shim writer unblocks -> call
        // formal retry entry directly -> MUST succeed on the VERY FIRST attempt!
        let _ = std::fs::remove_file(ctrl.join("pause_stdin"));
        let mut unblocked = false;
        for _ in 0..80 {
            if let Ok(st) = ShimClient::query_reattach_state(&sock).await
                && st.prompt_tracking
            {
                unblocked = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        assert!(
            unblocked,
            "R17-03: shim writer must unblock once stdin pause is removed"
        );
        o2.flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
            .await
            .expect(
                "R17-03: FIRST formal retry after pipe drain MUST succeed without second reattach",
            );

        std::fs::write(ctrl.join("release_a"), "part-a-2").expect("rel A 03");
        std::fs::write(ctrl.join("release_b"), "go").expect("rel B 03");
        for _ in 0..150 {
            let st = s2.get_agent(aid).expect("ag").expect("ag").status;
            if matches!(st, AgentStatus::Idle)
                && s2
                    .fetch_timeline_since(aid, 0, 50)
                    .expect("tl")
                    .0
                    .iter()
                    .any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                                if text == "BBB-final"
                        )
                    })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        o2.send_prompt_with_options(
            aid,
            "PROMPT_D".into(),
            Some("PROMPT_D".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r17_03_m_d".into()),
        )
        .await
        .expect("send D 03");
        for _ in 0..150 {
            let st = s2.get_agent(aid).expect("ag").expect("ag").status;
            if matches!(st, AgentStatus::Idle)
                && s2
                    .fetch_recent_timeline(aid, 6)
                    .expect("tl D")
                    .iter()
                    .any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                                if text == "DDD-final"
                        )
                    })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        assert_eq!(
            count_peer_prompts(&ctrl),
            (1, 1, 0, 1),
            "R17-03: peer MUST receive A/B/D = 1/1/1"
        );

        o2.stop_and_wait_driver(aid).await;
        kill_real_shim(sock, shim_handle).await;
    }

    // === R17-04 (P1): Monotonic three-source merge MUST NOT let older/shorter JSONL
    //     (`AAA-prefix`) shorten newer main-timeline text (`AAA-prefixAAA-middle`) ===
    let mut r17_04_outputs: Vec<String> = Vec::new();
    for (aid, qid_a, with_cold_reattach) in [
        ("ag_r17_04_cont", "q_r17_04_cont", false),
        ("ag_r17_04_reattach", "q_r17_04_reattach", true),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (o1, s1) = new_orch(&db_path, &format!("h1_{aid}")).await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 04");
        let sock = o1.shim_socket_path("a", aid).expect("sock 04");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire 04");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        s1.enqueue_agent_prompt(aid, qid_a, "PROMPT_A_THREE", "PROMPT_A_THREE", &[])
            .expect("enq A 04");

        if !with_cold_reattach {
            o1.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
                .await
                .expect("flush cont 04");
            for _ in 0..100 {
                if s1.get_agent_shim_cursor(aid) == Some(3) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            std::fs::write(ctrl.join("release_a_mid"), "AAA-middle").expect("rel mid cont");
            for _ in 0..100 {
                if s1.get_agent_shim_cursor(aid) == Some(4) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            std::fs::write(ctrl.join("release_a"), "AAA-final").expect("rel final cont");
            for _ in 0..150 {
                if s1.get_agent_shim_cursor(aid) == Some(6)
                    && matches!(
                        s1.get_agent(aid).expect("ag").expect("ag").status,
                        AgentStatus::Idle
                    )
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            let (evs, _) = s1.fetch_timeline_since(aid, 0, 50).expect("tl cont 04");
            let text = evs
                .iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } => Some(text.clone()),
                    _ => None,
                })
                .expect("final cont 04");
            assert_eq!(text, "AAA-prefixAAA-middleAAA-final");
            r17_04_outputs.push(text);
            o1.stop_and_wait_driver(aid).await;
        } else {
            // 1. Block C1 so `AAA-prefix` (seq 3) spills into `.jsonl`.
            s1.execute_raw_sql_batch(&format!(
                "CREATE TABLE IF NOT EXISTS r17_04_p (id INTEGER PRIMARY KEY);
                     CREATE TABLE IF NOT EXISTS r17_04_c (pid INTEGER NOT NULL REFERENCES r17_04_p(id) DEFERRABLE INITIALLY DEFERRED);
                     CREATE TRIGGER r17_04_block_c1 AFTER INSERT ON timeline_events
                     WHEN NEW.agent_id = '{aid}' AND NEW.event_type = 'user_prompt'
                     BEGIN INSERT INTO r17_04_c(pid) VALUES (999); END;"
            ))
            .expect("trig c1 04");
            o1.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
                .await
                .expect_err("C1 fails");
            for _ in 0..100 {
                if s1.get_agent_shim_cursor(aid) == Some(3) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            // 2. Drop C1 fault, block ONLY C3a queue DELETE so C1+C2 commit `AAA-prefix` to
            //    main timeline & leave the old `.jsonl` (`AAA-prefix`) + queue row behind!
            s1.execute_raw_sql_batch(&format!(
                "DROP TRIGGER r17_04_block_c1;
                     CREATE TRIGGER r17_04_block_c3a BEFORE DELETE ON agent_queued_prompts
                     WHEN OLD.queue_id = '{qid_a}'
                     BEGIN SELECT RAISE(ABORT, 'r17_04 injected C3a queue delete fail'); END;"
            ))
            .expect("trig c3a 04");
            o1.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
                .await
                .expect_err("C3a fails after C2 committed AAA-prefix");

            // 3. Emit `AAA-middle` -> main timeline now holds `AAA-prefixAAA-middle` at cursor 4
            //    while stale `.jsonl` on disk STILL holds only `AAA-prefix`!
            std::fs::write(ctrl.join("release_a_mid"), "AAA-middle").expect("rel mid 04");
            for _ in 0..150 {
                let open = s1.list_open_streaming_assistant_segments(aid, None);
                if s1.get_agent_shim_cursor(aid) == Some(4)
                    && open.iter().any(|(_, t)| t == "AAA-prefixAAA-middle")
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            assert!(
                s1.list_open_streaming_assistant_segments(aid, None)
                    .iter()
                    .any(|(_, t)| t == "AAA-prefixAAA-middle"),
                "R17-04: pre-reattach main timeline must hold AAA-prefixAAA-middle"
            );
            assert_eq!(s1.get_agent_shim_cursor(aid), Some(4));

            // 4. Drop C3a trigger, cold detach & cold reattach, release `AAA-final` + `end_turn`!
            s1.execute_raw_sql_batch("DROP TRIGGER r17_04_block_c3a;")
                .expect("drop c3a trig");
            detach_daemon_keep_shim(o1, aid).await;
            drop(s1);

            let (o2, s2) = new_orch(&db_path, &format!("h2_{aid}")).await;
            o2.reattach_or_recover_agents().await;
            tokio::time::sleep(Duration::from_millis(100)).await;
            std::fs::write(ctrl.join("release_a"), "AAA-final").expect("rel final 04");
            for _ in 0..150 {
                if s2.get_agent_shim_cursor(aid) == Some(6)
                    && matches!(
                        s2.get_agent(aid).expect("ag").expect("ag").status,
                        AgentStatus::Idle
                    )
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            o2.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
                .await
                .expect("R17-04: settle flush succeeds");

            let wal = OrbitStore::open(&db_path).expect("wal 04");
            assert!(
                wal.get_agent(aid)
                    .expect("ag")
                    .expect("ag")
                    .queued_prompts
                    .is_empty()
            );
            let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl 04");
            let finals: Vec<_> = evs
                .iter()
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } => Some(text.clone()),
                    _ => None,
                })
                .collect();
            assert_eq!(
                finals,
                vec!["AAA-prefixAAA-middleAAA-final".to_string()],
                "R17-04: older JSONL MUST NOT shorten main-timeline AAA-prefixAAA-middle"
            );
            r17_04_outputs.push(finals[0].clone());
            o2.stop_and_wait_driver(aid).await;
        }
        kill_real_shim(sock, shim_handle).await;
    }
    assert_eq!(r17_04_outputs[0], r17_04_outputs[1]);

    // === R17-05 (P1): Compare continuous control vs (a) JSONL spilled + cursor=3 AND
    //     (b) SQLite replay tail ONLY + cursor frozen at 2 -> ALL THREE MUST produce
    //     byte-identical `AAA-prefixAAA-final` (zero duplicate prefix!) ===
    let mut r17_05_outputs: Vec<String> = Vec::new();
    for (aid, qid_a, mode_tag) in [
        ("ag_r17_05_cont", "q_r17_05_cont", "cont"),
        ("ag_r17_05_jsonl", "q_r17_05_jsonl", "jsonl_cursor3"),
        ("ag_r17_05_tail", "q_r17_05_tail", "sqlite_tail_cursor2"),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (o1, s1) = new_orch(&db_path, &format!("h1_{aid}")).await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 05");
        let sock = o1.shim_socket_path("a", aid).expect("sock 05");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
            &ag,
            PathBuf::from("true"),
            None,
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("wire 05");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        s1.enqueue_agent_prompt(aid, qid_a, "PROMPT_A", "PROMPT_A", &[])
            .expect("enq A 05");

        if mode_tag == "cont" {
            o1.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
                .await
                .expect("flush cont 05");
            for _ in 0..100 {
                if s1.get_agent_shim_cursor(aid) == Some(3) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            std::fs::write(ctrl.join("release_a"), "AAA-final").expect("rel cont 05");
            for _ in 0..150 {
                if s1.get_agent_shim_cursor(aid) == Some(5)
                    && matches!(
                        s1.get_agent(aid).expect("ag").expect("ag").status,
                        AgentStatus::Idle
                    )
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            let (evs, _) = s1.fetch_timeline_since(aid, 0, 50).expect("tl cont 05");
            let text = evs
                .iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } => Some(text.clone()),
                    _ => None,
                })
                .expect("final cont 05");
            r17_05_outputs.push(text);
            o1.stop_and_wait_driver(aid).await;
        } else {
            let trig = format!("r17_05_block_c1_{mode_tag}");
            s1.execute_raw_sql_batch(&format!(
                "CREATE TABLE IF NOT EXISTS r17_05_p (id INTEGER PRIMARY KEY);
                     CREATE TABLE IF NOT EXISTS r17_05_c (pid INTEGER NOT NULL REFERENCES r17_05_p(id) DEFERRABLE INITIALLY DEFERRED);
                     CREATE TRIGGER {trig} AFTER INSERT ON timeline_events
                     WHEN NEW.agent_id = '{aid}' AND NEW.event_type = 'user_prompt'
                     BEGIN INSERT INTO r17_05_c(pid) VALUES (999); END;"
            ))
            .expect("trig c1 05");
            let mid_a = format!("u_q_{qid_a}");
            let spill_dir_05 = o1.spill_dir();
            std::fs::create_dir_all(&spill_dir_05).expect("mkdir spill 05");

            if mode_tag == "sqlite_tail_cursor2" {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&spill_dir_05, std::fs::Permissions::from_mode(0o500))
                    .expect("chmod 500 spill 05");
            }

            o1.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
                .await
                .expect_err("C1 fails");

            if mode_tag == "jsonl_cursor3" {
                let jsonl_path = spill_jsonl_path(&spill_dir_05, aid, &mid_a);
                for _ in 0..150 {
                    let has_prefix = std::fs::read_to_string(&jsonl_path)
                        .map(|s| s.contains("AAA-prefix"))
                        .unwrap_or(false);
                    if has_prefix && s1.get_agent_shim_cursor(aid) == Some(3) {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
                assert_eq!(s1.get_agent_shim_cursor(aid), Some(3));
            } else {
                // Wait until `AAA-prefix` (frame 3) enters `mem_events` / `deferred_shim_seq=3`,
                // then drop C1 trigger and run flush while spill dir is STILL read-only so C2
                // fails disk spill and mirrors `AAA-prefix` into SQLite `pending_turn_replay_tail`
                // with `source_shim_seq = 3`, while `shim_cursor` stays frozen at `2`!
                for _ in 0..150 {
                    let def = o1
                        .live_agents
                        .read()
                        .await
                        .get(aid)
                        .map(|e| e.deferred_shim_seq.load(Ordering::Acquire))
                        .unwrap_or(0);
                    if def >= 3 {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
                s1.execute_raw_sql_batch(&format!("DROP TRIGGER {trig};"))
                    .expect("drop trig early");
                o1.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
                    .await
                    .expect_err("C2 fails disk spill and persists SQLite replay tail");

                let tail_rows = s1
                    .load_turn_replay_tail_after(aid, &mid_a, 0)
                    .expect("load tail 05");
                assert!(
                    tail_rows
                        .iter()
                        .any(|r| r.payload_json.contains("AAA-prefix")
                            && r.source_shim_seq == 3
                            && !r.source_shim_gen.is_empty()),
                    "R17-05: SQLite tail MUST hold AAA-prefix tagged with source_shim_seq=3, got {tail_rows:?}"
                );
                assert_eq!(
                    s1.get_agent_shim_cursor(aid),
                    Some(2),
                    "R17-05: shim_cursor MUST remain frozen at 2 while prefix is only in SQLite tail"
                );
                let (pre_evs, _) = s1.fetch_timeline_since(aid, 0, 50).expect("pre tl 05");
                assert!(
                    !pre_evs
                        .iter()
                        .any(|e| matches!(&e.payload, TimelinePayload::AssistantMessage { .. })),
                    "R17-05: main timeline must have 0 assistant rows pre-reattach"
                );
                {
                    use std::os::unix::fs::PermissionsExt;
                    std::fs::set_permissions(&spill_dir_05, std::fs::Permissions::from_mode(0o700))
                        .expect("chmod 700 spill 05");
                }
            }

            // Cold detach & cold reattach on SAME shim + DB!
            detach_daemon_keep_shim(o1, aid).await;
            drop(s1);

            let (o2, s2) = new_orch(&db_path, &format!("h2_{aid}")).await;
            o2.reattach_or_recover_agents().await;
            tokio::time::sleep(Duration::from_millis(120)).await;

            std::fs::write(ctrl.join("release_a"), "AAA-final").expect("rel final 05");
            for _ in 0..150 {
                let cur = s2.get_agent_shim_cursor(aid);
                let def = o2
                    .live_agents
                    .read()
                    .await
                    .get(aid)
                    .map(|e| e.deferred_shim_seq.load(Ordering::Acquire))
                    .unwrap_or(0);
                if cur == Some(5) || def >= 5 {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            if mode_tag == "jsonl_cursor3" {
                s2.execute_raw_sql_batch(&format!("DROP TRIGGER {trig};"))
                    .expect("drop trig late");
            }
            o2.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
                .await
                .expect("R17-05: settle flush succeeds");

            let wal = OrbitStore::open(&db_path).expect("wal 05");
            assert_eq!(wal.get_agent_shim_cursor(aid), Some(5));
            assert!(
                wal.get_agent(aid)
                    .expect("ag")
                    .expect("ag")
                    .queued_prompts
                    .is_empty()
            );
            assert_eq!(count_peer_prompts(&ctrl).0, 1);
            let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl 05");
            let finals: Vec<_> = evs
                .iter()
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } => Some(text.clone()),
                    _ => None,
                })
                .collect();
            assert_eq!(
                finals,
                vec!["AAA-prefixAAA-final".to_string()],
                "R17-05 ({mode_tag}): MUST produce exact AAA-prefixAAA-final with zero duplicate prefix"
            );
            r17_05_outputs.push(finals[0].clone());
            o2.stop_and_wait_driver(aid).await;
        }
        kill_real_shim(sock, shim_handle).await;
    }
    assert_eq!(r17_05_outputs[0], "AAA-prefixAAA-final");
    assert_eq!(r17_05_outputs[0], r17_05_outputs[1]);
    assert_eq!(r17_05_outputs[0], r17_05_outputs[2]);

    let _ = std::fs::remove_dir_all(&home_dir);
}
