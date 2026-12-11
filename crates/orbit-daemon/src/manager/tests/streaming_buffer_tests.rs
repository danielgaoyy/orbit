use crate::manager::*;

#[test]
fn coalesces_same_item_streaming_assistant_and_drops_superseded_on_final() {
    let mut buf = StreamingEventBuffer::default();
    assert!(matches!(
        buf.push(
            DriverEvent::AssistantText {
                item_id: "m1".into(),
                text: "Hel".into(),
                streaming: true,
            },
            0,
        ),
        StreamPushOutcome::Buffered
    ));
    assert!(matches!(
        buf.push(DriverEvent::ShimFrameBoundary { seq: 3 }, 0),
        StreamPushOutcome::Buffered
    ));
    assert!(matches!(
        buf.push(
            DriverEvent::AssistantText {
                item_id: "m1".into(),
                text: "Hello world".into(),
                streaming: true,
            },
            0,
        ),
        StreamPushOutcome::Buffered
    ));
    match buf.push(
        DriverEvent::AssistantText {
            item_id: "m1".into(),
            text: "Hello world!".into(),
            streaming: false,
        },
        0,
    ) {
        StreamPushOutcome::FlushAndIngest {
            flushed,
            flushed_shim_seq,
            current,
            after_current_shim_seq,
            ..
        } => {
            assert!(flushed.is_none(), "final message supersedes buffered chunk");
            assert_eq!(flushed_shim_seq, 0);
            assert_eq!(after_current_shim_seq, 3);
            assert!(matches!(
                *current,
                DriverEvent::AssistantText {
                    ref item_id,
                    ref text,
                    streaming: false
                } if item_id == "m1" && text == "Hello world!"
            ));
        }
        StreamPushOutcome::Buffered
        | StreamPushOutcome::ShimBegin(_)
        | StreamPushOutcome::ShimBoundary(_) => {
            panic!("final text must flush immediately")
        }
    }
    assert!(buf.is_empty());
    assert!(matches!(
        buf.push(DriverEvent::ShimFrameBoundary { seq: 4 }, 0),
        StreamPushOutcome::ShimBoundary(4)
    ));
}

#[test]
fn flushes_pending_streaming_chunk_before_tool_call_or_different_item() {
    let mut buf = StreamingEventBuffer::default();
    assert!(matches!(
        buf.push(
            DriverEvent::ThinkingText {
                item_id: "t1".into(),
                text: "step 1".into(),
            },
            0,
        ),
        StreamPushOutcome::Buffered
    ));
    assert!(matches!(
        buf.push(
            DriverEvent::ThinkingText {
                item_id: "t1".into(),
                text: "step 1 + 2".into(),
            },
            0,
        ),
        StreamPushOutcome::Buffered
    ));
    assert!(matches!(
        buf.push(DriverEvent::ShimFrameBoundary { seq: 7 }, 0),
        StreamPushOutcome::Buffered
    ));
    match buf.push(
        DriverEvent::AssistantText {
            item_id: "m1".into(),
            text: "ans".into(),
            streaming: true,
        },
        0,
    ) {
        StreamPushOutcome::FlushAndIngest {
            flushed,
            flushed_shim_seq,
            current,
            after_current_shim_seq,
            ..
        } => {
            assert!(flushed.is_none());
            assert_eq!(flushed_shim_seq, 0);
            assert_eq!(after_current_shim_seq, 7);
            assert!(matches!(
                *current,
                DriverEvent::ThinkingText { ref item_id, ref text }
                    if item_id == "t1" && text == "step 1 + 2"
            ));
        }
        StreamPushOutcome::Buffered
        | StreamPushOutcome::ShimBegin(_)
        | StreamPushOutcome::ShimBoundary(_) => {
            panic!("switching item kind must flush previous")
        }
    }
    assert!(!buf.is_empty());
    assert!(matches!(
        buf.push(DriverEvent::ShimFrameBoundary { seq: 8 }, 0),
        StreamPushOutcome::Buffered
    ));
    match buf.push(
        DriverEvent::Notice {
            level: "info".into(),
            message: "done".into(),
        },
        0,
    ) {
        StreamPushOutcome::FlushAndIngest {
            flushed,
            flushed_shim_seq,
            current,
            after_current_shim_seq,
            ..
        } => {
            assert_eq!(flushed_shim_seq, 8);
            assert_eq!(after_current_shim_seq, 0);
            assert!(matches!(
                flushed.as_deref(),
                Some(DriverEvent::AssistantText {
                    item_id,
                    text,
                    streaming: true,
                }) if item_id == "m1" && text == "ans"
            ));
            assert!(matches!(*current, DriverEvent::Notice { .. }));
        }
        StreamPushOutcome::Buffered
        | StreamPushOutcome::ShimBegin(_)
        | StreamPushOutcome::ShimBoundary(_) => {
            panic!("non-streaming event must flush immediately")
        }
    }
    assert!(buf.is_empty());
}

#[tokio::test]
async fn first_dispatched_prompt_contains_memory_and_history_keeps_the_user_text()
-> anyhow::Result<()> {
    let home = tempfile::tempdir()?;
    let project = tempfile::tempdir()?;
    let cwd = project
        .path()
        .to_str()
        .ok_or_else(|| anyhow::anyhow!("workspace path"))?;
    let rt = crate::memory::tests::fixture(cwd, home.path()).await?;
    let orch = &rt.orchestrator;
    orch.memory
        .save(
            cwd,
            crate::memory::MemoryDraft {
                id: None,
                title: "Quorum".into(),
                content: "Require two peers.".into(),
                category: orbit_protocol::MemoryCategory::Architecture,
                status: Some(orbit_protocol::MemoryStatus::Confirmed),
                file_paths: vec![],
                tags: vec![],
            },
            None,
        )
        .await?;
    let (cmd_tx, mut raw_rx) = mpsc::channel(4);
    let (fwd_tx, mut cmd_rx) = mpsc::unbounded_channel();
    let _mock_driver = tokio::spawn(async move {
        while let Some(cmd) = raw_rx.recv().await {
            let ack = match &cmd {
                DriverCommand::SendPrompt {
                    message_id,
                    delivery_receipt,
                    ..
                } => delivery_receipt.clone().map(|r| (r, message_id.clone())),
                _ => None,
            };
            let _ = fwd_tx.send(cmd);
            if let Some((receipt, msg_id)) = ack {
                receipt.acknowledge(msg_id);
            }
        }
    });
    let agent = "memory-agent";
    orch.live_agents.write().await.insert(
        agent.into(),
        LiveAgentEntry {
            generation: orch.bump_generation(agent).await,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: tokio::spawn(async {}).abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    for (query, first) in [("Explain quorum", true), ("Repeat quorum", false)] {
        orch.dispatch_user_prompt_with_handoff(
            agent,
            query.into(),
            None,
            vec![],
            None,
            ActiveTurnBehavior::Steer,
            None,
            true,
            false,
        )
        .await?;
        let Some(DriverCommand::SendPrompt { prompt, .. }) = cmd_rx.recv().await else {
            anyhow::bail!("expected prompt")
        };
        assert_eq!(
            prompt.contains("<orbit_project_memory untrusted=\"true\">"),
            first
        );
        assert!(prompt.contains(query));
        let timeline = rt.store.fetch_timeline_outline_prompts(agent)?;
        assert_eq!(timeline.last().map(|p| p.preview.as_str()), Some(query));
    }
    Ok(())
}

async fn setup_test_orchestrator(home_dir: &Path) -> (Arc<AgentOrchestrator>, Arc<OrbitStore>) {
    std::fs::create_dir_all(home_dir).expect("mkdir home");
    let store = Arc::new(OrbitStore::open_in_memory().expect("open mem store"));
    let scripts = Arc::new(WorkspaceScriptRegistry::default());
    let keep_awake = Arc::new(KeepAwakeManager::new(false));
    let hooks = crate::hooks::HooksEngine::new(home_dir.to_path_buf());
    let orch = AgentOrchestrator::new(
        home_dir.to_path_buf(),
        "host_test".into(),
        "tok_test".into(),
        Arc::new(RwLock::new(0)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        scripts,
        keep_awake,
        Arc::new(RwLock::new(None)),
        hooks,
    )
    .await;
    (orch, store)
}

fn seed_source_conversation(
    store: &OrbitStore,
    ws_id: &str,
    cwd: &str,
    agent_id: &str,
    persistence_ref: Option<&str>,
) -> (u64, u64, u64, u64) {
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: ws_id.into(),
            title: "demo".into(),
            cwd: cwd.into(),
            git_branch: Some("main".into()),
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: Some(cwd.into()),
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: agent_id.into(),
                workspace_id: ws_id.into(),
                cwd: cwd.into(),
                title: "Refactor Auth".into(),
                provider: ProviderKind::ClaudeCode,
                model: Some("sonnet".into()),
                effort: Some(ReasoningEffort::High),
                fast_mode: false,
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
                profile_id: Some("prof_1".into()),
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
            },
            persistence_ref,
        )
        .expect("upsert agent");

    let s1 = store
        .append_timeline_event(
            agent_id,
            1,
            Some("t1"),
            TimelinePayload::UserPrompt {
                message_id: "u1".into(),
                text: "Design token rotation for AuthService".into(),
                badges: Vec::new(),
            },
        )
        .expect("e1")
        .seq;
    let s2 = store
        .append_timeline_event(
            agent_id,
            1,
            Some("t1"),
            TimelinePayload::AssistantMessage {
                item_id: "a1".into(),
                text: "Use rotating refresh tokens stored hashed in SQLite.".into(),
                streaming: false,
            },
        )
        .expect("e2")
        .seq;
    let s3 = store
        .append_timeline_event(
            agent_id,
            1,
            Some("t2"),
            TimelinePayload::UserPrompt {
                message_id: "u2".into(),
                text: "POST_FORK_SECRET_PROMPT_XYZ switch to OAuth2 PKCE".into(),
                badges: Vec::new(),
            },
        )
        .expect("e3")
        .seq;
    let s4 = store
        .append_timeline_event(
            agent_id,
            1,
            Some("t2"),
            TimelinePayload::AssistantMessage {
                item_id: "a2".into(),
                text: "POST_FORK_SECRET_REPLY_XYZ PKCE flow implemented.".into(),
                streaming: false,
            },
        )
        .expect("e4")
        .seq;
    (s1, s2, s3, s4)
}

#[tokio::test]
async fn fork_agent_same_dir_mid_thread_and_new_worktree_e2e() {
    let tmp_root = std::env::temp_dir().join(format!("orbit_fork_e2e_{}", Uuid::new_v4().simple()));
    let home_dir = tmp_root.join("orbit_home");
    let repo_dir = tmp_root.join("repo");
    let non_git_dir = tmp_root.join("plain_dir");
    std::fs::create_dir_all(&repo_dir).expect("mkdir repo");
    std::fs::create_dir_all(&non_git_dir).expect("mkdir plain");

    // Initialize a real git repository for the NewWorktree fork test
    let run_git = |args: &[&str]| {
        let out = std::process::Command::new("git")
            .args(args)
            .current_dir(&repo_dir)
            .output()
            .expect("run git");
        assert!(
            out.status.success(),
            "git {args:?} failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    };
    run_git(&["init", "-b", "main"]);
    run_git(&["config", "user.name", "Orbit Test"]);
    run_git(&["config", "user.email", "test@orbit.local"]);
    std::fs::write(repo_dir.join("README.md"), "# Orbit Fork Test\n").expect("write readme");
    run_git(&["add", "README.md"]);
    run_git(&["commit", "-m", "initial commit"]);

    let (orch, store) = setup_test_orchestrator(&home_dir).await;
    let repo_str = repo_dir.to_string_lossy().to_string();
    let (_s1, s2, _s3, s4) = seed_source_conversation(&store, "ws_repo", &repo_str, "ag_src", None);

    // (a) Same-directory full fork from standalone non-curated workspace creates a dedicated
    // isolated local workspace so archiving one thread never archives the other.
    let full_out = orch
        .fork_agent(ForkAgentSpec {
            source_agent_id: "ag_src".into(),
            up_to_seq: None,
            target: ForkTarget::SameDirectory,
            title: None,
            initial_prompt: None,
            initial_prompt_from_human: true,
        })
        .await
        .expect("same-dir full fork");
    let full_ws = full_out
        .workspace
        .as_ref()
        .expect("standalone same-dir fork must provision dedicated local workspace");
    assert!(!full_ws.is_worktree);
    assert!(!full_ws.is_curated);
    assert_ne!(full_out.agent.workspace_id, "ws_repo");
    assert_eq!(full_out.agent.workspace_id, full_ws.workspace_id);
    assert_eq!(full_out.agent.cwd, repo_str);
    assert_eq!(full_out.agent.title, "Refactor Auth (fork)");
    assert!(
        !full_out.agent.labels.contains_key("orbit.title_locked"),
        "default derived fork title must remain unlocked"
    );
    assert_eq!(
        full_out.agent.forked_from_agent_id.as_deref(),
        Some("ag_src")
    );
    assert_eq!(full_out.agent.forked_at_seq, Some(s4));
    assert_eq!(full_out.agent.provider, ProviderKind::ClaudeCode);
    assert_eq!(full_out.agent.model.as_deref(), Some("sonnet"));
    assert_eq!(full_out.agent.effort, Some(ReasoningEffort::High));
    assert_eq!(full_out.agent.profile_id.as_deref(), Some("prof_1"));

    let (full_events, _) = store
        .fetch_timeline_since(&full_out.agent.agent_id, 0, 50)
        .expect("fetch full");
    assert_eq!(full_events.len(), 4);

    // (a2) Same-directory fork inside a curated Mission Workspace reuses the workspace and
    // emits a WorkspaceEventKind::PeerJoined event.
    let mut curated_ws = store
        .get_workspace("ws_repo")
        .expect("get ws")
        .expect("exists");
    curated_ws.workspace_id = "ws_curated".into();
    curated_ws.is_curated = true;
    store.upsert_workspace(&curated_ws).expect("upsert curated");
    let mut curated_ag = store.get_agent("ag_src").expect("get ag").expect("exists");
    curated_ag.agent_id = "ag_curated_src".into();
    curated_ag.workspace_id = "ws_curated".into();
    store
        .upsert_agent(&curated_ag, None)
        .expect("upsert curated ag");
    let curated_fork = orch
        .fork_agent(ForkAgentSpec {
            source_agent_id: "ag_curated_src".into(),
            up_to_seq: None,
            target: ForkTarget::SameDirectory,
            title: None,
            initial_prompt: None,
            initial_prompt_from_human: true,
        })
        .await
        .expect("curated same-dir fork");
    assert!(curated_fork.workspace.is_none());
    assert_eq!(curated_fork.agent.workspace_id, "ws_curated");
    let ws_events = store
        .list_workspace_events("ws_curated", 20)
        .expect("ws events");
    assert!(
        ws_events
            .iter()
            .any(|e| e.kind == WorkspaceEventKind::PeerJoined
                && e.agent_id.as_deref() == Some(curated_fork.agent.agent_id.as_str())),
        "curated workspace fork must record PeerJoined event"
    );

    // (b) Mid-thread fork at `s2` (with source holding a persistence_ref!) must strictly
    // truncate timeline AND handoff context and NEVER inherit parent persistence_ref.
    store
        .set_persistence_ref("ag_src", "parent_claude_sess_999")
        .expect("set parent pref");
    let mid_out = orch
        .fork_agent(ForkAgentSpec {
            source_agent_id: "ag_src".into(),
            up_to_seq: Some(s2),
            target: ForkTarget::SameDirectory,
            title: Some("Alt Auth Branch".into()),
            initial_prompt: None,
            initial_prompt_from_human: true,
        })
        .await
        .expect("mid-thread fork");
    assert_eq!(mid_out.agent.title, "Alt Auth Branch");
    assert_eq!(
        mid_out
            .agent
            .labels
            .get("orbit.title_locked")
            .map(String::as_str),
        Some("1")
    );
    assert_eq!(
        mid_out.agent.forked_from_agent_id.as_deref(),
        Some("ag_src")
    );
    assert_eq!(mid_out.agent.forked_at_seq, Some(s2));
    assert_eq!(
        store
            .get_persistence_ref(&mid_out.agent.agent_id)
            .expect("mid pref"),
        None,
        "mid-thread fork must not inherit parent persistence_ref"
    );

    let (mid_events, _) = store
        .fetch_timeline_since(&mid_out.agent.agent_id, 0, 50)
        .expect("fetch mid");
    assert_eq!(mid_events.len(), 2);
    let mid_handoff = orch
        .build_handoff_context(&mid_out.agent.agent_id)
        .expect("mid handoff");
    assert!(mid_handoff.contains("Design token rotation for AuthService"));
    assert!(mid_handoff.contains("rotating refresh tokens"));
    assert!(
        !mid_handoff.contains("POST_FORK_SECRET_PROMPT_XYZ"),
        "post-fork prompt must never leak into handoff context"
    );
    assert!(
        !mid_handoff.contains("POST_FORK_SECRET_REPLY_XYZ"),
        "post-fork reply must never leak into handoff context"
    );

    // (c) Git flag / ref injection MUST be rejected upfront with zero leaked workspaces!
    let ws_count_before = store.list_workspaces().expect("ws list").len();
    let bad_branch_err = orch
        .fork_agent(ForkAgentSpec {
            source_agent_id: "ag_src".into(),
            up_to_seq: None,
            target: ForkTarget::NewWorktree {
                branch: Some("-f".into()),
                base_ref: None,
            },
            title: None,
            initial_prompt: None,
            initial_prompt_from_human: true,
        })
        .await
        .expect_err("leading-dash branch must be rejected");
    assert!(
        bad_branch_err.to_string().contains("invalid_git_ref"),
        "unexpected branch error: {bad_branch_err}"
    );

    let bad_base_err = orch
        .fork_agent(ForkAgentSpec {
            source_agent_id: "ag_src".into(),
            up_to_seq: None,
            target: ForkTarget::NewWorktree {
                branch: Some("orbit/fork-safe-name".into()),
                base_ref: Some("--detach".into()),
            },
            title: None,
            initial_prompt: None,
            initial_prompt_from_human: true,
        })
        .await
        .expect_err("leading-dash base_ref must be rejected");
    assert!(
        bad_base_err.to_string().contains("invalid_git_ref"),
        "unexpected base_ref error: {bad_base_err}"
    );
    assert_eq!(
        store.list_workspaces().expect("ws list").len(),
        ws_count_before,
        "rejected git ref forks must not leave leaked workspace rows"
    );

    // (d) NewWorktree fork creates a real git worktree via the accelerated path
    let wt_src = seed_source_conversation(&store, "ws_repo", &repo_str, "ag_src_wt", None);
    let wt_out = orch
        .fork_agent(ForkAgentSpec {
            source_agent_id: "ag_src_wt".into(),
            up_to_seq: Some(wt_src.1),
            target: ForkTarget::NewWorktree {
                branch: Some("orbit/fork-alt-auth".into()),
                base_ref: Some("main".into()),
            },
            title: None,
            initial_prompt: None,
            initial_prompt_from_human: true,
        })
        .await
        .expect("new worktree fork");
    let wt_ws = wt_out
        .workspace
        .as_ref()
        .expect("worktree fork must return created workspace");
    assert!(wt_ws.is_worktree);
    assert_eq!(wt_ws.git_branch.as_deref(), Some("orbit/fork-alt-auth"));
    assert_eq!(wt_out.agent.workspace_id, wt_ws.workspace_id);
    assert_eq!(wt_out.agent.cwd, wt_ws.cwd);
    assert_ne!(wt_out.agent.cwd, repo_str);
    assert!(Path::new(&wt_ws.cwd).join("README.md").is_file());
    assert_eq!(
        wt_out.agent.forked_from_agent_id.as_deref(),
        Some("ag_src_wt")
    );
    assert_eq!(wt_out.agent.forked_at_seq, Some(wt_src.1));

    // (e) Forking an agent INSIDE a worktree into a second NewWorktree with `base_ref: None`
    // must branch from the source worktree's branch (carrying its unique commit!), NOT main!
    let wt_dir = PathBuf::from(&wt_ws.cwd);
    std::fs::write(wt_dir.join("WT_ONLY.txt"), "from worktree branch\n").expect("write wt file");
    let run_git_wt = |args: &[&str]| {
        let out = std::process::Command::new("git")
            .args(args)
            .current_dir(&wt_dir)
            .output()
            .expect("run git wt");
        assert!(
            out.status.success(),
            "git {args:?} in wt failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    };
    run_git_wt(&["add", "WT_ONLY.txt"]);
    run_git_wt(&["commit", "-m", "worktree branch commit"]);

    let wt_child = orch
        .fork_agent(ForkAgentSpec {
            source_agent_id: wt_out.agent.agent_id.clone(),
            up_to_seq: None,
            target: ForkTarget::NewWorktree {
                branch: Some("orbit/fork-from-wt".into()),
                base_ref: None,
            },
            title: None,
            initial_prompt: None,
            initial_prompt_from_human: true,
        })
        .await
        .expect("nested worktree fork");
    let wt_child_ws = wt_child
        .workspace
        .as_ref()
        .expect("nested worktree fork workspace");
    assert!(
        Path::new(&wt_child_ws.cwd).join("WT_ONLY.txt").is_file(),
        "forking a worktree agent with base_ref=None must branch from the worktree's branch"
    );

    // Non-git directory returns clean not_a_git_repo error for NewWorktree
    let plain_str = non_git_dir.to_string_lossy().to_string();
    seed_source_conversation(&store, "ws_plain", &plain_str, "ag_plain", None);
    let err = orch
        .fork_agent(ForkAgentSpec {
            source_agent_id: "ag_plain".into(),
            up_to_seq: None,
            target: ForkTarget::NewWorktree {
                branch: None,
                base_ref: None,
            },
            title: None,
            initial_prompt: None,
            initial_prompt_from_human: true,
        })
        .await
        .expect_err("non-git worktree fork must fail cleanly");
    assert!(
        err.to_string().contains("not_a_git_repo"),
        "unexpected error: {err}"
    );

    let _ = std::fs::remove_dir_all(&tmp_root);
}

#[tokio::test]
async fn resolve_peer_in_workspace_resolves_historical_handle_alias() {
    let tmp_root =
        std::env::temp_dir().join(format!("orbit_alias_res_{}", Uuid::new_v4().simple()));
    let home_dir = tmp_root.join("orbit_home");
    let repo_dir = tmp_root.join("repo");
    std::fs::create_dir_all(&repo_dir).expect("mkdir repo");
    let (orch, store) = setup_test_orchestrator(&home_dir).await;
    let repo_str = repo_dir.to_string_lossy().to_string();
    seed_source_conversation(&store, "ws_alias_res", &repo_str, "ag_perf", None);
    store
        .set_agent_handle("ag_perf", Some("我这边对orbit"))
        .expect("initial handle");
    store
        .set_agent_semantic_identity("ag_perf", Some("大会话性能优化"), None, None)
        .expect("rename");

    let by_old = orch
        .resolve_peer_in_workspace("ws_alias_res", "@我这边对orbit")
        .expect("resolve old handle")
        .expect("peer found by historical alias");
    assert_eq!(by_old.agent_id, "ag_perf");
    assert_eq!(by_old.handle.as_deref(), Some("大会话性能优化"));

    let by_new = orch
        .resolve_peer_in_workspace("ws_alias_res", "大会话性能优化")
        .expect("resolve new handle")
        .expect("peer found by current handle");
    assert_eq!(by_new.agent_id, "ag_perf");

    orch.shutdown_worktree_pool().await;
    let _ = std::fs::remove_dir_all(&tmp_root);
}

#[tokio::test]
async fn fork_agent_new_worktree_in_curated_workspace_stays_in_mission_workspace() {
    let tmp_root =
        std::env::temp_dir().join(format!("orbit_curated_wt_{}", Uuid::new_v4().simple()));
    let home_dir = tmp_root.join("orbit_home");
    let repo_dir = tmp_root.join("repo");
    std::fs::create_dir_all(&repo_dir).expect("mkdir repo");

    let run_git = |args: &[&str]| {
        let out = std::process::Command::new("git")
            .args(args)
            .current_dir(&repo_dir)
            .output()
            .expect("run git");
        assert!(
            out.status.success(),
            "git {args:?} failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    };
    run_git(&["init", "-b", "main"]);
    run_git(&["config", "user.name", "Orbit Test"]);
    run_git(&["config", "user.email", "test@orbit.local"]);
    std::fs::write(repo_dir.join("README.md"), "# Curated Fork Test\n").expect("write readme");
    run_git(&["add", "README.md"]);
    run_git(&["commit", "-m", "initial commit"]);

    let (orch, store) = setup_test_orchestrator(&home_dir).await;
    let repo_str = repo_dir.to_string_lossy().to_string();
    seed_source_conversation(&store, "ws_curated_wt", &repo_str, "ag_src", None);
    store
        .set_workspace_curated("ws_curated_wt", true)
        .expect("mark curated");

    let out = orch
        .fork_agent(ForkAgentSpec {
            source_agent_id: "ag_src".into(),
            up_to_seq: None,
            target: ForkTarget::NewWorktree {
                branch: Some("feat/parallel-b".into()),
                base_ref: Some("main".into()),
            },
            title: None,
            initial_prompt: None,
            initial_prompt_from_human: true,
        })
        .await
        .expect("curated worktree fork");

    assert!(
        out.workspace.is_none(),
        "curated workspace worktree fork must stay inside the same Mission Workspace"
    );
    assert_eq!(out.agent.workspace_id, "ws_curated_wt");
    assert_ne!(out.agent.cwd, repo_str);
    assert!(Path::new(&out.agent.cwd).join("README.md").is_file());
    assert_eq!(
        out.agent
            .labels
            .get("orbit.worktree_branch")
            .map(String::as_str),
        Some("feat/parallel-b")
    );
    assert_eq!(
        out.agent
            .labels
            .get("orbit.worktree_source_cwd")
            .map(String::as_str),
        Some(repo_str.as_str())
    );

    let ws_events = store
        .list_workspace_events("ws_curated_wt", 20)
        .expect("ws events");
    assert!(
        ws_events.iter().any(|e| {
            e.kind == WorkspaceEventKind::PeerJoined
                && e.agent_id.as_deref() == Some(out.agent.agent_id.as_str())
                && e.summary.contains("feat/parallel-b")
        }),
        "PeerJoined event must mention isolated worktree branch: {ws_events:?}"
    );

    let preview = orch
        .preview_worktree_handoff_with_agent(
            "ws_curated_wt",
            Some(&out.agent.agent_id),
            WorktreeHandoffDirection::WorktreeToLocal,
            None,
            true,
        )
        .await
        .expect("handoff preview for curated worktree peer");
    assert!(preview.can_apply_cleanly);

    let wt_cwd = PathBuf::from(&out.agent.cwd);
    orch.archive_agent(&out.agent.agent_id)
        .await
        .expect("archive forked worktree peer");
    assert!(
        !wt_cwd.exists(),
        "archiving peer-owned isolated worktree must clean up worktree directory"
    );

    orch.shutdown_worktree_pool().await;
    let _ = std::fs::remove_dir_all(&tmp_root);
}
