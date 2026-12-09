#[uniffi::export]
impl OrbitMobileCore {
    pub fn create_agent(
        &self,
        host_id: String,
        cwd: String,
        provider: FfiProviderKind,
        mode: FfiSessionMode,
        initial_prompt: String,
        worktree_branch: Option<String>,
    ) {
        self.inner.create_agent(
            &host_id,
            &cwd,
            provider.into(),
            mode.into(),
            &initial_prompt,
            worktree_branch.as_deref(),
        );
    }

    #[allow(clippy::too_many_arguments)]
    pub fn create_agent_full(
        &self,
        host_id: String,
        cwd: String,
        extra_dirs: Vec<String>,
        provider: FfiProviderKind,
        acp_agent_id: Option<String>,
        model: Option<String>,
        effort: Option<FfiReasoningEffort>,
        mode: FfiSessionMode,
        initial_prompt: String,
        initial_display_prompt: Option<String>,
        initial_badges: Vec<FfiPromptBadge>,
        worktree_branch: Option<String>,
    ) -> String {
        self.inner.create_agent_with_config(CreateAgentRequest {
            host_id: &host_id,
            cwd: &cwd,
            extra_dirs,
            provider: provider.into(),
            acp_agent_id,
            model,
            effort: effort.map(Into::into),
            fast_mode: None,
            mode: mode.into(),
            initial_prompt: &initial_prompt,
            initial_display_prompt,
            initial_badges: initial_badges.into_iter().map(Into::into).collect(),
            worktree_branch: worktree_branch.as_deref(),
            workspace_id: None,
            handle: None,
            auto_cluster: None,
        })
    }

    pub fn open_agent_timeline(&self, host_id: String, agent_id: String) {
        self.inner.open_agent_timeline(&host_id, &agent_id);
    }

    pub fn load_older_agent_timeline(
        &self,
        host_id: String,
        agent_id: String,
        limit_events: u32,
    ) -> bool {
        self.inner
            .load_older_agent_timeline(&host_id, &agent_id, limit_events)
    }

    pub fn get_tool_call_diff(
        &self,
        host_id: String,
        agent_id: String,
        seq: u64,
    ) -> Vec<FfiDiffFile> {
        self.inner
            .get_tool_call_diff(&host_id, &agent_id, seq)
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn send_prompt(&self, host_id: String, agent_id: String, prompt: String) {
        self.inner.send_prompt(&host_id, &agent_id, &prompt);
    }

    pub fn set_account_default_mode(&self, mode: FfiSessionMode, updated_at_ms: i64) {
        self.inner
            .set_account_default_mode(mode.into(), updated_at_ms);
    }

    pub fn send_prompt_with_meta(
        &self,
        host_id: String,
        agent_id: String,
        prompt: String,
        display_prompt: Option<String>,
        badges: Vec<FfiPromptBadge>,
    ) {
        self.inner.send_prompt_with_meta(
            &host_id,
            &agent_id,
            &prompt,
            display_prompt,
            badges.into_iter().map(Into::into).collect(),
        );
    }

    pub fn enqueue_prompt(
        &self,
        host_id: String,
        agent_id: String,
        prompt: String,
        display_prompt: Option<String>,
        badges: Vec<FfiPromptBadge>,
        queue_id: Option<String>,
    ) -> String {
        self.inner.enqueue_prompt(
            &host_id,
            &agent_id,
            &prompt,
            display_prompt,
            badges.into_iter().map(Into::into).collect(),
            queue_id,
        )
    }

    pub fn remove_queued_prompt(&self, host_id: String, agent_id: String, queue_id: String) {
        self.inner
            .remove_queued_prompt(&host_id, &agent_id, &queue_id);
    }

    pub fn flush_queued_prompt_now(&self, host_id: String, agent_id: String, queue_id: String) {
        self.inner
            .flush_queued_prompt_now(&host_id, &agent_id, &queue_id);
    }

    pub fn reorder_queued_prompts(
        &self,
        host_id: String,
        agent_id: String,
        queue_ids: Vec<String>,
    ) {
        self.inner
            .reorder_queued_prompts(&host_id, &agent_id, queue_ids);
    }

    pub fn upgrade_host_daemon_over_wire(
        &self,
        host_id: String,
        target_version: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.inner
            .upgrade_host_daemon_over_wire_blocking(&host_id, target_version)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn interrupt_agent(&self, host_id: String, agent_id: String) {
        self.inner.interrupt_agent(&host_id, &agent_id);
    }

    pub fn interrupt_agent_and_continue(&self, host_id: String, agent_id: String) {
        self.inner.interrupt_agent_and_continue(&host_id, &agent_id);
    }

    pub fn set_session_mode(&self, host_id: String, agent_id: String, mode: FfiSessionMode) {
        self.inner
            .set_session_mode(&host_id, &agent_id, mode.into());
    }

    pub fn set_agent_config(
        &self,
        host_id: String,
        agent_id: String,
        model: Option<String>,
        effort: Option<FfiReasoningEffort>,
    ) {
        self.inner
            .set_agent_config(&host_id, &agent_id, model, effort.map(Into::into));
    }

    pub fn set_agent_config_with_fast_mode(
        &self,
        host_id: String,
        agent_id: String,
        model: Option<String>,
        effort: Option<FfiReasoningEffort>,
        fast_mode: Option<bool>,
    ) {
        self.inner.set_agent_config_with_fast_mode(
            &host_id,
            &agent_id,
            model,
            effort.map(Into::into),
            fast_mode,
        );
    }

    pub fn sync_composer_draft(
        &self,
        host_id: String,
        scope_key: String,
        text: String,
        config: Option<FfiComposerDraftConfig>,
        immediate: bool,
    ) {
        self.inner.sync_composer_draft(
            &host_id,
            &scope_key,
            &text,
            config.map(Into::into),
            immediate,
        );
    }

    pub fn synced_composer_draft(
        &self,
        host_id: String,
        scope_key: String,
    ) -> Option<FfiComposerDraftState> {
        self.inner
            .synced_composer_draft(&host_id, &scope_key)
            .map(Into::into)
    }

    pub fn list_synced_composer_drafts(&self, host_id: String) -> Vec<FfiComposerDraftState> {
        self.inner
            .list_synced_composer_drafts(&host_id)
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn set_agent_fast_mode(&self, host_id: String, agent_id: String, fast_mode: bool) {
        self.inner
            .set_agent_fast_mode(&host_id, &agent_id, fast_mode);
    }

    pub fn switch_agent_provider(
        &self,
        host_id: String,
        agent_id: String,
        provider: FfiProviderKind,
        model: Option<String>,
        effort: Option<FfiReasoningEffort>,
        acp_agent_id: Option<String>,
    ) {
        self.inner.switch_agent_provider_with_config(
            &host_id,
            &agent_id,
            provider.into(),
            model,
            effort.map(Into::into),
            acp_agent_id,
        );
    }

    pub fn archive_agent(&self, host_id: String, agent_id: String) {
        self.inner.archive_agent(&host_id, &agent_id);
    }

    pub fn resolve_permission(
        &self,
        host_id: String,
        agent_id: String,
        permission_request_id: String,
        decision: String,
    ) {
        self.inner
            .resolve_permission(&host_id, &agent_id, &permission_request_id, &decision);
    }

    pub fn answer_question(
        &self,
        host_id: String,
        agent_id: String,
        question_request_id: String,
        answers: Vec<Vec<String>>,
    ) {
        self.inner
            .answer_question(&host_id, &agent_id, &question_request_id, answers);
    }

    pub fn fetch_git_status(&self, host_id: String, cwd: String) {
        self.inner.fetch_git_status(&host_id, &cwd);
    }

    pub fn fetch_git_diff(&self, host_id: String, cwd: String, path: Option<String>, staged: bool) {
        self.inner
            .fetch_git_diff(&host_id, &cwd, path.as_deref(), staged);
    }

    pub fn fetch_workspace_files(&self, host_id: String, cwd: String) {
        self.inner.fetch_workspace_files(&host_id, &cwd);
    }

    pub fn workspace_files(&self, host_id: String, cwd: String) -> Vec<String> {
        self.inner.workspace_files(&host_id, &cwd)
    }

    pub fn stage_attachment(
        &self,
        host_id: String,
        filename: String,
        mime_type: Option<String>,
        bytes: Vec<u8>,
    ) -> Result<FfiStagedAttachment, FfiOrbitError> {
        self.inner
            .stage_attachment(&host_id, &filename, mime_type.as_deref(), bytes)
            .map(Into::into)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    pub fn start_terminal(&self, host_id: String, cwd: String, cols: u16, rows: u16) {
        self.inner.start_terminal(&host_id, &cwd, cols, rows);
    }

    pub fn attach_terminal(&self, host_id: String, terminal_id: String, slot: u8) {
        self.inner.attach_terminal(&host_id, &terminal_id, slot);
    }

    pub fn kill_terminal(&self, host_id: String, terminal_id: String) {
        self.inner.kill_terminal(&host_id, &terminal_id);
    }

    pub fn send_terminal_keys(&self, host_id: String, keys: String) {
        self.inner.send_terminal_input(&host_id, keys.into_bytes());
    }

    pub fn send_terminal_keys_slot(&self, host_id: String, slot: u8, keys: String) {
        self.inner
            .send_terminal_input_slot(&host_id, slot, keys.into_bytes());
    }

    pub fn send_terminal_bytes(&self, host_id: String, slot: u8, bytes: Vec<u8>) {
        self.inner.send_terminal_input_slot(&host_id, slot, bytes);
    }

    pub fn resize_terminal(&self, host_id: String, cols: u16, rows: u16) {
        self.inner.resize_terminal(&host_id, cols, rows);
    }

    pub fn resize_terminal_slot(&self, host_id: String, slot: u8, cols: u16, rows: u16) {
        self.inner.resize_terminal_slot(&host_id, slot, cols, rows);
    }

    pub fn rewind_agent(
        &self,
        host_id: String,
        agent_id: String,
        to_before_seq: u64,
        restore_files: bool,
    ) -> Result<FfiRewindAgentResult, FfiOrbitError> {
        self.inner
            .rewind_agent_blocking(&host_id, &agent_id, to_before_seq, restore_files)
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn read_workspace_file(
        &self,
        host_id: String,
        cwd: String,
        path: String,
    ) -> Result<FfiWorkspaceFile, FfiOrbitError> {
        self.inner
            .read_workspace_file_blocking(&host_id, &cwd, &path)
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn write_workspace_file(
        &self,
        req: FfiWriteWorkspaceFileRequest,
    ) -> Result<FfiWorkspaceFileWriteResult, FfiOrbitError> {
        self.inner
            .write_workspace_file_blocking(req.into())
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn create_workspace_entry(
        &self,
        req: FfiCreateWorkspaceEntryRequest,
    ) -> Result<FfiWorkspaceEntryMutationResult, FfiOrbitError> {
        self.inner
            .create_workspace_entry_blocking(req.into())
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn rename_workspace_entry(
        &self,
        req: FfiRenameWorkspaceEntryRequest,
    ) -> Result<FfiWorkspaceEntryMutationResult, FfiOrbitError> {
        self.inner
            .rename_workspace_entry_blocking(req.into())
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn delete_workspace_entry(
        &self,
        req: FfiDeleteWorkspaceEntryRequest,
    ) -> Result<FfiWorkspaceEntryMutationResult, FfiOrbitError> {
        self.inner
            .delete_workspace_entry_blocking(req.into())
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn build_side_question_context(
        &self,
        host_id: String,
        agent_id: String,
        max_chars: Option<u32>,
    ) -> String {
        self.inner
            .build_side_question_context(&host_id, &agent_id, max_chars.map(|v| v as usize))
    }

    pub fn ask_side_question(
        &self,
        req: FfiAskSideQuestionRequest,
        listener: Arc<dyn SideQuestionListener>,
    ) -> Result<String, FfiOrbitError> {
        let context_summary = if req.context_summary.trim().is_empty() {
            req.agent_id
                .as_deref()
                .map(|ag_id| {
                    self.inner
                        .build_side_question_context(&req.host_id, ag_id, Some(3000))
                })
                .unwrap_or_default()
        } else {
            req.context_summary
        };
        self.inner
            .ask_side_question_with_callback(
                AskSideQuestionRequest {
                    host_id: req.host_id,
                    agent_id: req.agent_id,
                    cwd: req.cwd,
                    provider: req.provider.into(),
                    acp_agent_id: req.acp_agent_id,
                    model: req.model,
                    effort: req.effort.map(Into::into),
                    fast_mode: req.fast_mode,
                    question: req.question,
                    context_summary,
                    attachments: Vec::new(),
                    quotes: Vec::new(),
                    force_fresh_fork: req.force_fresh_fork,
                    entry_id: req.entry_id,
                },
                move |ev| {
                    listener.on_side_question_event(ev.into());
                },
            )
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn cancel_side_question(
        &self,
        host_id: String,
        request_id: String,
    ) -> Result<(), FfiOrbitError> {
        self.inner
            .cancel_side_question_blocking(&host_id, &request_id)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn warm_side_session_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: orbit_client_core::app_core::WarmSideSessionRequest =
            serde_json::from_str(&req_json).map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })?;
        let res = self
            .inner
            .warm_side_session_blocking(req)
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&res).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
    }

    pub fn get_side_question_thread_json(
        &self,
        host_id: String,
        agent_id: Option<String>,
        cwd: String,
    ) -> Result<Option<String>, FfiOrbitError> {
        let res = self
            .inner
            .get_side_question_thread_blocking(&host_id, agent_id, cwd)
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        res.map(|t| {
            serde_json::to_string(&t).map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
        })
        .transpose()
    }

    pub fn reset_side_question_thread(
        &self,
        host_id: String,
        agent_id: Option<String>,
        cwd: String,
        clear_history: bool,
    ) -> Result<(), FfiOrbitError> {
        self.inner
            .reset_side_question_thread_blocking(&host_id, agent_id, cwd, clear_history)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn promote_side_question_to_session_json(
        &self,
        req_json: String,
    ) -> Result<String, FfiOrbitError> {
        let req: orbit_client_core::app_core::PromoteSideQuestionRequest =
            serde_json::from_str(&req_json).map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })?;
        let res = self
            .inner
            .promote_side_question_to_session_blocking(req)
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&res).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
    }

    pub fn on_app_foreground(&self) {
        self.inner.on_app_foreground();
    }

    pub fn on_app_background(&self) {
        self.inner.on_app_background();
    }

    pub fn on_network_changed(&self) {
        self.inner.on_network_changed();
    }

    pub fn render_diagram(&self, req: FfiRenderDiagramRequest) -> FfiRenderDiagramView {
        self.inner.render_diagram(req.into()).into()
    }
}
