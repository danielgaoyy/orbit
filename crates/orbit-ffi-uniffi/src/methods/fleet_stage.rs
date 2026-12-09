#[uniffi::export]
impl OrbitMobileCore {
    #[uniffi::constructor]
    pub fn new_with_master_key(
        db_path: String,
        master_key_bytes: Vec<u8>,
    ) -> Result<Arc<Self>, FfiOrbitError> {
        let raw = zeroize::Zeroizing::new(master_key_bytes);
        let key: [u8; 32] = raw.as_slice().try_into().map_err(|_| FfiOrbitError::Core {
            detail: "expected a 32-byte master key".into(),
        })?;
        let key = zeroize::Zeroizing::new(key);
        let inner = OrbitAppCore::open_with_master_key(db_path, Some(*key)).map_err(|e| {
            FfiOrbitError::Core {
                detail: e.to_string(),
            }
        })?;
        Ok(Arc::new(Self { inner }))
    }

    #[uniffi::constructor]
    pub fn open(db_path: String) -> Result<Arc<Self>, FfiOrbitError> {
        let inner = OrbitAppCore::open(&db_path, false).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })?;
        Ok(Arc::new(Self { inner }))
    }

    #[uniffi::constructor]
    pub fn open_with_options(
        db_path: String,
        auto_discover_local: bool,
    ) -> Result<Arc<Self>, FfiOrbitError> {
        let inner =
            OrbitAppCore::open(&db_path, auto_discover_local).map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })?;
        Ok(Arc::new(Self { inner }))
    }

    #[uniffi::constructor]
    pub fn open_in_memory() -> Result<Arc<Self>, FfiOrbitError> {
        let inner = OrbitAppCore::open_in_memory().map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })?;
        Ok(Arc::new(Self { inner }))
    }

    pub fn subscribe(&self, listener: Arc<dyn MobileCoreListener>) {
        self.inner.replace_subscribers(
            SubscribeOptions::default(),
            Arc::new(BridgeSubscriber { foreign: listener }),
        );
    }

    pub fn subscribe_throttled(&self, listener: Arc<dyn MobileCoreListener>, interval_ms: u32) {
        self.inner.replace_subscribers(
            SubscribeOptions {
                min_interval_ms: u64::from(interval_ms),
                include_terminal_raw_bytes: false,
            },
            Arc::new(BridgeSubscriber { foreign: listener }),
        );
    }

    pub fn discover_local_daemon_uri(&self) -> Option<String> {
        self.inner.discover_local_daemon_uri()
    }

    pub fn fleet_overview(&self) -> FfiFleetOverview {
        self.inner.fleet_overview().into()
    }

    pub fn bridge_info(&self) -> FfiBridgeInfo {
        self.inner.bridge_info().into()
    }

    pub fn search_messages(&self, query: String, limit: u32) -> Vec<FfiConversationSearchHit> {
        self.inner
            .search_messages(query, limit)
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn export_agent_transcript(
        &self,
        host_id: String,
        agent_id: String,
        options: FfiExportOptions,
    ) -> Result<FfiExportedTranscript, FfiOrbitError> {
        let core_opts: ExportOptions = options.into();
        self.inner
            .export_agent_transcript(&host_id, &agent_id, &core_opts)
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn list_agent_code_blocks(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<Vec<FfiExtractedCodeBlock>, FfiOrbitError> {
        self.inner
            .list_agent_code_blocks(&host_id, &agent_id)
            .map(|list| list.into_iter().map(Into::into).collect())
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn fleet_sidebar_request(&self, req: FfiFleetSidebarRequest) -> FfiFleetSidebar {
        let core_req: FleetSidebarRequest = req.into();
        self.inner.fleet_sidebar_by_request(&core_req).into()
    }

    pub fn agent_stage_delta_request(&self, req: FfiAgentStageDeltaRequest) -> FfiAgentStageDelta {
        let core_req: AgentStageDeltaRequest = req.into();
        self.inner.agent_stage_delta_by_request(&core_req).into()
    }

    pub fn agent_stage_delta_with_aux(
        &self,
        host_id: String,
        agent_id: String,
        since_revision: u64,
        since_aux_revision: Option<u64>,
    ) -> FfiAgentStageDelta {
        self.inner
            .agent_stage_delta_with_aux(&host_id, &agent_id, since_revision, since_aux_revision)
            .into()
    }

    pub fn create_session(&self, req: FfiCreateSessionRequest) -> String {
        self.inner.create_session(req.into())
    }

    pub fn send_prompt_request(&self, req: FfiSendPromptRequest) {
        self.inner.send_prompt_request(req.into());
    }

    pub fn update_host_config_request(
        &self,
        req: FfiUpdateHostConfigRequest,
    ) -> Result<FfiHostCard, FfiOrbitError> {
        self.inner
            .update_host_config_request(req.into())
            .map(Into::into)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    pub fn rewind_agent_request(
        &self,
        req: FfiRewindAgentRequest,
    ) -> Result<FfiRewindAgentResult, FfiOrbitError> {
        self.rewind_agent(
            req.host_id,
            req.agent_id,
            req.to_before_seq,
            req.restore_files,
        )
    }

    pub fn fork_agent_request(
        &self,
        req: FfiForkAgentRequest,
    ) -> Result<FfiForkAgentResult, FfiOrbitError> {
        self.inner
            .fork_agent_blocking(req.into())
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn preview_worktree_handoff(
        &self,
        req: FfiPreviewWorktreeHandoffRequest,
    ) -> Result<FfiWorktreeHandoffPreview, FfiOrbitError> {
        self.inner
            .preview_worktree_handoff_blocking(req.into())
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn execute_worktree_handoff(
        &self,
        req: FfiExecuteWorktreeHandoffRequest,
    ) -> Result<FfiWorktreeHandoffOutcome, FfiOrbitError> {
        self.inner
            .execute_worktree_handoff_blocking(req.into())
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn read_workspace_file_request(
        &self,
        mut req: FfiReadWorkspaceFileRequest,
    ) -> Result<FfiWorkspaceFile, FfiOrbitError> {
        req.host_id = harmony_parity::normalize_required_id(&req.host_id, "host_id")?;
        req.cwd = harmony_parity::validate_required_path(&req.cwd, "cwd")?;
        req.path = harmony_parity::validate_required_path(&req.path, "path")?;
        self.inner
            .run_mobile_rpc(
                self.inner
                    .read_workspace_file_request_on_host(req.into(), true),
            )
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn resolve_model_selection(
        &self,
        req: FfiModelSelectionRequest,
    ) -> FfiResolvedModelSelection {
        let core_req: ModelSelectionRequest = req.into();
        self.inner.resolve_model_selection(&core_req).into()
    }

    pub fn slash_commands(
        &self,
        platform: FfiClientPlatform,
        query: Option<String>,
    ) -> Vec<FfiSlashCommand> {
        self.inner
            .slash_commands(platform.into(), query.as_deref())
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn compose_prompt(&self, req: FfiComposePromptRequest) -> FfiComposedPrompt {
        let core_req: ComposePromptRequest = req.into();
        self.inner.compose_prompt_for_host(&core_req).into()
    }

    pub fn rank_mention_candidates(&self, req: FfiMentionRankRequest) -> Vec<FfiMentionCandidate> {
        let core_req: MentionRankRequest = req.into();
        self.inner
            .rank_mention_candidates(&core_req)
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn host_detail(&self, host_id: String) -> Option<FfiHostDetail> {
        self.inner.host_detail(&host_id).map(Into::into)
    }

    pub fn agent_timeline(&self, host_id: String, agent_id: String) -> FfiAgentTimeline {
        self.inner.agent_timeline(&host_id, &agent_id).into()
    }

    pub fn agent_timeline_delta(
        &self,
        host_id: String,
        agent_id: String,
        since_seq: u64,
    ) -> FfiAgentTimelineDelta {
        self.inner
            .agent_timeline_delta(&host_id, &agent_id, since_seq)
            .into()
    }

    pub fn agent_stage(&self, host_id: String, agent_id: String) -> FfiAgentStage {
        self.inner.agent_stage(&host_id, &agent_id).into()
    }

    pub fn agent_stage_delta(
        &self,
        host_id: String,
        agent_id: String,
        since_revision: u64,
    ) -> FfiAgentStageDelta {
        self.inner
            .agent_stage_delta(&host_id, &agent_id, since_revision)
            .into()
    }

    #[allow(clippy::too_many_arguments)]
    pub fn fleet_sidebar(
        &self,
        sort: FfiSidebarProjectSort,
        filter: FfiSidebarThreadFilter,
        query: String,
        active_host_id: Option<String>,
        active_agent_id: Option<String>,
        active_cwd: Option<String>,
    ) -> FfiFleetSidebar {
        self.inner
            .fleet_sidebar(
                sort.into(),
                filter.into(),
                &query,
                active_host_id.as_deref(),
                active_agent_id.as_deref(),
                active_cwd.as_deref(),
            )
            .into()
    }

    pub fn mark_agent_seen(&self, host_id: String, agent_id: String, seq: u64) {
        self.inner.mark_agent_seen(&host_id, &agent_id, seq);
    }

    pub fn mark_agent_unread(&self, host_id: String, agent_id: String) {
        self.inner.mark_agent_unread(&host_id, &agent_id);
    }

    pub fn set_agent_pinned(&self, host_id: String, agent_id: String, pinned: bool) {
        self.inner.set_agent_pinned(&host_id, &agent_id, pinned);
    }

    pub fn toggle_pin_agent(&self, host_id: String, agent_id: String) -> bool {
        self.inner.toggle_pin_agent(&host_id, &agent_id)
    }

    pub fn seed_thread_prefs(&self, seeds: Vec<FfiThreadPrefSeed>) {
        self.inner
            .seed_thread_prefs(seeds.into_iter().map(Into::into).collect());
    }

    pub fn fallback_provider_catalogs(&self) -> Vec<FfiProviderModelCatalog> {
        self.inner
            .fallback_provider_catalogs()
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn describe_tool_item(
        &self,
        item: FfiTimelineItem,
        cwd: Option<String>,
    ) -> Option<FfiToolStepDescriptor> {
        match item {
            FfiTimelineItem::ToolCall {
                status,
                summary_title,
                detail,
                diff_files,
                ..
            } => {
                let core_detail: ToolCallDetail = detail.into();
                let core_diffs: Vec<DiffFileView> =
                    diff_files.into_iter().map(Into::into).collect();
                Some(
                    describe_tool_detail(
                        status.into(),
                        &summary_title,
                        &core_detail,
                        &core_diffs,
                        cwd.as_deref(),
                    )
                    .into(),
                )
            }
            _ => None,
        }
    }

    pub fn git_review(&self, host_id: String, cwd: String, path: Option<String>) -> FfiGitReview {
        self.inner
            .git_review(&host_id, &cwd, path.as_deref())
            .into()
    }

    pub fn terminal_screen(&self, host_id: String) -> Option<FfiTerminalScreen> {
        self.inner.terminal_screen(&host_id).map(Into::into)
    }

    pub fn terminal_scrollback(&self, host_id: String) -> Vec<String> {
        self.inner.terminal_scrollback(&host_id)
    }

    pub fn terminal_screen_slot(&self, host_id: String, slot: u8) -> Option<FfiTerminalScreen> {
        self.inner
            .terminal_screen_slot(&host_id, slot)
            .map(Into::into)
    }

    pub fn pair_host(&self, pairing_uri: String) -> Result<FfiHostCard, FfiOrbitError> {
        self.inner
            .pair_host(&pairing_uri)
            .map(Into::into)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    pub fn remove_host(&self, host_id: String) -> Result<(), FfiOrbitError> {
        self.inner
            .remove_host(&host_id)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    pub fn update_host_relay(
        &self,
        host_id: String,
        relay_url: Option<String>,
    ) -> Result<(), FfiOrbitError> {
        self.inner
            .update_host_relay(&host_id, relay_url.as_deref())
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    pub fn apply_relay_to_fleet(&self, raw_relay_url: String) -> Result<u32, FfiOrbitError> {
        self.inner
            .apply_relay_to_fleet(&raw_relay_url)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_host_config(
        &self,
        host_id: String,
        custom_name: Option<String>,
        route_mode: Option<FfiHostRouteMode>,
        ssh_alias: Option<String>,
        remote_daemon_port: Option<u16>,
        custom_direct_endpoint: Option<String>,
        relay_url: Option<String>,
        reconnect: bool,
    ) -> Result<FfiHostCard, FfiOrbitError> {
        self.inner
            .update_host_config(
                &host_id,
                custom_name,
                route_mode.map(Into::into),
                ssh_alias,
                remote_daemon_port,
                custom_direct_endpoint,
                relay_url,
                reconnect,
            )
            .map(Into::into)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    pub fn set_host_mesh_participate(
        &self,
        host_id: String,
        participate: bool,
    ) -> Result<FfiHostCard, FfiOrbitError> {
        self.inner
            .set_host_mesh_participate(&host_id, participate)
            .map(Into::into)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    pub fn upsert_project(
        &self,
        project_id: Option<String>,
        host_id: String,
        name: String,
        directories: Vec<String>,
    ) -> Result<FfiClientProject, FfiOrbitError> {
        self.inner
            .upsert_project(project_id.as_deref(), &host_id, &name, directories)
            .map(Into::into)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    pub fn remove_project(&self, project_id: String) -> Result<(), FfiOrbitError> {
        self.inner
            .remove_project(&project_id)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    pub fn list_directory(&self, host_id: String, path: Option<String>) {
        self.inner.list_directory(&host_id, path);
    }

    pub fn list_directory_confirmed(
        &self,
        host_id: String,
        path: Option<String>,
    ) -> Result<FfiDirectoryListing, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        self.inner
            .run_mobile_rpc(self.inner.list_directory_confirmed(&host_id, path))
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn connect_all_hosts(&self) {
        self.inner.connect_all_hosts();
    }

    pub fn connect_host(&self, host_id: String) {
        self.inner.reconnect_host_async(host_id);
    }

    pub fn refresh_host(&self, host_id: String) {
        self.inner.refresh_host(&host_id);
    }

    pub fn refresh_quotas(&self, host_id: String) {
        self.inner.refresh_quotas(&host_id);
    }

    pub fn refresh_provider_models(&self, host_id: String, force_refresh: bool) {
        self.inner.refresh_provider_models(&host_id, force_refresh);
    }
}
