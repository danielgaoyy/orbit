//! Unit & end-to-end resilience test suite for `crate::manager`.

mod p1_primitives;
mod prompt_delivery;
mod streaming_buffer_tests;

mod fast_mode_orchestrator_tests {
    use super::super::*;
    use std::sync::OnceLock;

    pub(super) fn ensure_mock_provider_binaries() {
        static INIT: OnceLock<()> = OnceLock::new();
        INIT.get_or_init(|| {
            let exe = if cfg!(windows) {
                std::env::current_exe().expect("current test exe")
            } else if Path::new("/usr/bin/true").exists() {
                PathBuf::from("/usr/bin/true")
            } else {
                PathBuf::from("/bin/true")
            };
            orbit_providers::set_provider_executable_override(
                ProviderKind::ClaudeCode,
                exe.clone(),
            );
            orbit_providers::set_provider_executable_override(ProviderKind::Codex, exe.clone());
            orbit_providers::set_provider_executable_override(ProviderKind::Antigravity, exe);
        });
    }

    pub(super) async fn test_orchestrator(
        tag: &str,
    ) -> (PathBuf, Arc<OrbitStore>, Arc<AgentOrchestrator>) {
        ensure_mock_provider_binaries();
        let dir =
            std::env::temp_dir().join(format!("orbit_mgr_fast_{tag}_{}", Uuid::new_v4().simple()));
        std::fs::create_dir_all(dir.join("shims")).expect("create shims dir");
        let store = Arc::new(OrbitStore::open(dir.join("orbit.db")).expect("open store"));
        let listen_port = Arc::new(RwLock::new(0u16));
        let orch_config = Arc::new(RwLock::new(OrchestrationConfig::default()));
        let scripts = WorkspaceScriptRegistry::new();
        let keep_awake = Arc::new(KeepAwakeManager::new(false));
        let provider_catalogs = Arc::new(RwLock::new(None));
        let hooks = crate::hooks::HooksEngine::new(dir.clone());
        let orch = AgentOrchestrator::new(
            dir.clone(),
            "host_test".into(),
            "tok_test".into(),
            listen_port,
            orch_config,
            store.clone(),
            scripts,
            keep_awake,
            provider_catalogs,
            hooks,
        )
        .await;
        (dir, store, orch)
    }

    /// Spawns a lightweight mock driver receiving loop backed by a bounded `mpsc::channel(capacity)`.
    /// Mirrors all 6 real provider driver `tokio::select!` loops by recording each received command
    /// in the returned `UnboundedReceiver<DriverCommand>` and immediately acknowledging any embedded
    /// `PromptDeliveryReceipt` with the command's `message_id`. Exits cleanly on `Shutdown` or close.
    pub(super) fn spawn_acking_mock_driver(
        capacity: usize,
    ) -> (
        mpsc::Sender<DriverCommand>,
        mpsc::UnboundedReceiver<DriverCommand>,
        tokio::task::JoinHandle<()>,
    ) {
        let (cmd_tx, mut cmd_rx) = mpsc::channel::<DriverCommand>(capacity);
        let (out_tx, out_rx) = mpsc::unbounded_channel::<DriverCommand>();
        let handle = tokio::spawn(async move {
            while let Some(cmd) = cmd_rx.recv().await {
                let is_shutdown = matches!(cmd, DriverCommand::Shutdown);
                let ack = match &cmd {
                    DriverCommand::SendPrompt {
                        message_id,
                        delivery_receipt,
                        ..
                    } => delivery_receipt.clone().map(|r| (r, message_id.clone())),
                    _ => None,
                };
                let _ = out_tx.send(cmd);
                if let Some((receipt, msg_id)) = ack {
                    receipt.acknowledge(msg_id);
                }
                if is_shutdown {
                    break;
                }
            }
        });
        (cmd_tx, out_rx, handle)
    }

    pub(super) fn mk_spec(
        cwd: &Path,
        provider: ProviderKind,
        model: Option<&str>,
        profile_id: Option<&str>,
        fast_mode: Option<bool>,
    ) -> CreateAgentSpec {
        CreateAgentSpec {
            cwd: cwd.to_string_lossy().to_string(),
            extra_dirs: Vec::new(),
            title: Some("Test Agent".into()),
            provider,
            model: model.map(ToOwned::to_owned),
            effort: None,
            fast_mode,
            mode: SessionMode::AcceptEdits,
            profile_mode_resolution: ProfileModeResolution::FallbackIfDefault,
            initial_prompt: String::new(),
            initial_display_prompt: None,
            initial_badges: Vec::new(),
            worktree: false,
            workspace_id: None,
            parent_agent_id: None,
            parent_host_id: None,
            initial_prompt_source: None,
            initial_prompt_from_human: false,
            profile_id: profile_id.map(ToOwned::to_owned),
            background: false,
            auto_archive: false,
            base_ref: None,
            worktree_mode: WorktreeCreateMode::BranchOff,
            branch: None,
            pr_number: None,
            handle: None,
            auto_cluster: Some(false),
            acp_agent_id: None,
            mesh_scope: None,
            max_duration_secs: None,
        }
    }

    mod part1;
    mod part2;
    #[cfg(unix)]
    mod part3;
    mod part4;
}
