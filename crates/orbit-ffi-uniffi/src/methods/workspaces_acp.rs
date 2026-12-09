#[uniffi::export]
impl OrbitMobileCore {
    pub fn reorder_projects(
        &self,
        ordered_keys: Vec<String>,
    ) -> Result<Vec<String>, FfiOrbitError> {
        self.inner
            .reorder_projects(ordered_keys)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    pub fn project_order(&self) -> Vec<String> {
        self.inner.project_order()
    }

    pub fn ui_preferences(&self) -> FfiClientUiPreferences {
        self.inner.ui_preferences().into()
    }

    pub fn update_ui_preferences(
        &self,
        patch: FfiClientUiPreferencesPatch,
    ) -> Result<FfiClientUiPreferences, FfiOrbitError> {
        self.inner
            .update_ui_preferences(patch.into())
            .map(Into::into)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    pub fn seed_ui_preferences(
        &self,
        patch: FfiClientUiPreferencesPatch,
    ) -> Result<FfiClientUiPreferences, FfiOrbitError> {
        self.inner
            .seed_ui_preferences_if_unset(patch.into())
            .map(Into::into)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    pub fn ui_preferences_json(&self) -> String {
        serde_json::to_string(&self.inner.ui_preferences()).unwrap_or_else(|_| "{}".to_string())
    }

    pub fn update_ui_preferences_json(&self, patch_json: String) -> Result<String, FfiOrbitError> {
        let patch: orbit_protocol::ClientUiPreferencesPatch = serde_json::from_str(&patch_json)
            .map_err(|e| FfiOrbitError::Core {
                detail: format!("invalid ui preferences patch JSON: {e}"),
            })?;
        let view = self
            .inner
            .update_ui_preferences(patch)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })?;
        serde_json::to_string(&view).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
    }

    pub fn seed_ui_preferences_json(&self, patch_json: String) -> Result<String, FfiOrbitError> {
        let patch: orbit_protocol::ClientUiPreferencesPatch = serde_json::from_str(&patch_json)
            .map_err(|e| FfiOrbitError::Core {
                detail: format!("invalid ui preferences seed JSON: {e}"),
            })?;
        let view = self
            .inner
            .seed_ui_preferences_if_unset(patch)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })?;
        serde_json::to_string(&view).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
    }

    pub fn reorder_pinned_agents(
        &self,
        ordered_keys: Vec<String>,
    ) -> Result<Vec<String>, FfiOrbitError> {
        self.inner
            .reorder_pinned_agents(ordered_keys)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    pub fn move_agent_to_workspace(
        &self,
        host_id: String,
        agent_id: String,
        target_workspace_id: Option<String>,
    ) {
        self.inner
            .move_agent_to_workspace(&host_id, &agent_id, target_workspace_id);
    }

    pub fn merge_workspaces(
        &self,
        host_id: String,
        source_workspace_id: String,
        target_workspace_id: String,
    ) {
        self.inner
            .merge_workspaces(&host_id, &source_workspace_id, &target_workspace_id);
    }

    pub fn dismiss_cluster_suggestion(&self, host_id: String, agent_id: String) {
        self.inner.dismiss_cluster_suggestion(&host_id, &agent_id);
    }

    pub fn create_session_in_workspace(
        &self,
        req: FfiCreateSessionRequest,
        workspace_id: Option<String>,
        handle: Option<String>,
        auto_cluster: Option<bool>,
    ) -> String {
        let mut core_req: CreateSessionRequest = req.into();
        core_req.workspace_id = workspace_id;
        core_req.handle = handle;
        core_req.auto_cluster = auto_cluster;
        self.inner.create_session(core_req)
    }

    pub fn rank_mention_candidates_with_workspace(
        &self,
        host_id: String,
        cwd: String,
        query: String,
        limit: u32,
        workspace_id: Option<String>,
        active_agent_id: Option<String>,
    ) -> Vec<FfiMentionCandidate> {
        let core_req = MentionRankRequest {
            host_id,
            cwd,
            query,
            limit: limit as usize,
            workspace_id,
            active_agent_id,
        };
        self.inner
            .rank_mention_candidates(&core_req)
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn unarchive_agent(&self, host_id: String, agent_id: String) {
        self.inner.unarchive_agent(&host_id, &agent_id);
    }

    pub fn delete_agent(&self, host_id: String, agent_id: String) {
        self.inner.delete_agent(&host_id, &agent_id);
    }

    pub fn detach_agent(&self, host_id: String, agent_id: String) {
        self.inner.detach_agent(&host_id, &agent_id);
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_agent_identity(
        &self,
        host_id: String,
        agent_id: String,
        handle: Option<String>,
        title: Option<String>,
        task_summary: Option<String>,
        lock_handle: bool,
        lock_title: bool,
    ) {
        self.inner.update_agent_identity(
            &host_id,
            &agent_id,
            handle,
            title,
            task_summary,
            lock_handle,
            lock_title,
        );
    }

    pub fn summarize_agent(&self, host_id: String, agent_id: String) {
        self.inner.summarize_agent(&host_id, &agent_id);
    }

    #[allow(clippy::too_many_arguments)]
    pub fn create_mission_workspace(
        &self,
        host_id: String,
        source_cwd: String,
        title: String,
        mission_goal: Option<String>,
        use_worktree: bool,
        worktree_branch: Option<String>,
        base_ref: Option<String>,
    ) {
        let isolation = if use_worktree {
            WorkspaceIsolation::Worktree
        } else {
            WorkspaceIsolation::Local
        };
        self.inner.create_mission_workspace(
            &host_id,
            &source_cwd,
            title,
            mission_goal,
            isolation,
            worktree_branch,
            base_ref,
        );
    }

    pub fn rename_workspace(&self, host_id: String, workspace_id: String, title: String) {
        self.inner.rename_workspace(&host_id, &workspace_id, &title);
    }

    pub fn update_workspace_goal(&self, host_id: String, workspace_id: String, goal: String) {
        self.inner
            .update_workspace_goal(&host_id, &workspace_id, goal);
    }

    pub fn archive_workspace(
        &self,
        host_id: String,
        workspace_id: String,
        keep_agents_unclassified: bool,
    ) {
        self.inner
            .archive_workspace_v2(&host_id, &workspace_id, keep_agents_unclassified);
    }

    pub fn move_agent_to_workspace_v2(
        &self,
        host_id: String,
        agent_id: String,
        target_workspace_id: Option<String>,
        new_workspace_title: Option<String>,
        make_unclassified: bool,
    ) {
        self.inner.move_agent_to_workspace_v2(
            &host_id,
            &agent_id,
            target_workspace_id,
            new_workspace_title,
            make_unclassified,
        );
    }

    pub fn organize_project_workspaces(
        &self,
        host_id: String,
        project_root: String,
        agent_ids: Vec<String>,
        auto_apply: bool,
    ) {
        self.inner
            .organize_project_workspaces(&host_id, &project_root, agent_ids, auto_apply);
    }

    pub fn spawn_workspace_peer(&self, req: FfiSpawnWorkspacePeerRequest) -> String {
        self.inner.spawn_workspace_peer(req.into())
    }

    pub fn fetch_workspace_board(&self, host_id: String, workspace_id: String) {
        self.inner.fetch_workspace_board(&host_id, &workspace_id);
    }

    pub fn workspace_board(
        &self,
        host_id: String,
        workspace_id: String,
    ) -> Option<FfiWorkspaceBoardSnapshot> {
        self.inner
            .workspace_board(&host_id, &workspace_id)
            .map(Into::into)
    }

    pub fn update_workspace_board(
        &self,
        host_id: String,
        workspace_id: String,
        content: String,
        section: Option<String>,
        updated_by: Option<String>,
    ) {
        self.inner
            .update_workspace_board(&host_id, &workspace_id, content, section, updated_by);
    }

    pub fn fetch_workspace_events(
        &self,
        host_id: String,
        workspace_id: String,
        limit: Option<u32>,
    ) {
        self.inner
            .fetch_workspace_events(&host_id, &workspace_id, limit);
    }

    pub fn workspace_events(
        &self,
        host_id: String,
        workspace_id: String,
    ) -> Vec<FfiWorkspaceEvent> {
        self.inner
            .workspace_events(&host_id, &workspace_id)
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn request_git_repos_inspection(
        &self,
        host_id: String,
        path: String,
        extra_dirs: Vec<String>,
    ) {
        self.inner
            .request_git_repos_inspection(&host_id, &path, extra_dirs);
    }

    pub fn git_repos_inspection(
        &self,
        host_id: String,
        path: String,
    ) -> Option<FfiGitReposInspection> {
        self.inner
            .git_repos_inspection(&host_id, &path)
            .map(Into::into)
    }

    // --- First-Class Artifacts & SEP-1865 MCP Apps ---

    pub fn list_artifacts(
        &self,
        host_id: String,
        workspace_id: Option<String>,
        agent_id: Option<String>,
    ) -> Result<Vec<FfiArtifactSummary>, FfiOrbitError> {
        self.inner
            .list_artifacts_blocking(&host_id, workspace_id, agent_id)
            .map(|list| list.into_iter().map(Into::into).collect())
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn get_artifact(
        &self,
        host_id: String,
        artifact_id: String,
        version: Option<u32>,
    ) -> Result<FfiArtifactDetail, FfiOrbitError> {
        self.inner
            .get_artifact_blocking(&host_id, &artifact_id, version)
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn upsert_artifact(
        &self,
        req: FfiUpsertArtifactRequest,
    ) -> Result<FfiArtifactSummary, FfiOrbitError> {
        self.inner
            .upsert_artifact_blocking(req.into())
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn delete_artifact(
        &self,
        host_id: String,
        artifact_id: String,
    ) -> Result<String, FfiOrbitError> {
        self.inner
            .delete_artifact_blocking(&host_id, &artifact_id)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    // --- Universal ACP Agent Registry & Probing ---

    pub fn list_acp_agents(&self, host_id: String) -> Vec<FfiAcpAgentAvailability> {
        self.inner
            .list_acp_agents(&host_id)
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn refresh_acp_agents(&self, host_id: String) {
        self.inner.refresh_acp_agents(&host_id);
    }

    pub fn upsert_custom_acp_agent(
        &self,
        host_id: String,
        spec: FfiAcpAgentSpec,
    ) -> Result<Vec<FfiAcpAgentAvailability>, FfiOrbitError> {
        self.inner
            .upsert_custom_acp_agent_blocking(&host_id, spec.into())
            .map(|list| list.into_iter().map(Into::into).collect())
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn delete_custom_acp_agent(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<Vec<FfiAcpAgentAvailability>, FfiOrbitError> {
        self.inner
            .delete_custom_acp_agent_blocking(&host_id, &agent_id)
            .map(|list| list.into_iter().map(Into::into).collect())
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn test_acp_agent(
        &self,
        host_id: String,
        agent_id: String,
        cwd: Option<String>,
    ) -> Result<FfiAcpProbeResult, FfiOrbitError> {
        self.inner
            .test_acp_agent_blocking(&host_id, &agent_id, cwd)
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn refresh_acp_registry(
        &self,
        host_id: String,
        registry_url: Option<String>,
    ) -> Result<FfiAcpRegistryRefreshResult, FfiOrbitError> {
        self.inner
            .refresh_acp_registry_blocking(&host_id, registry_url)
            .map(|view| FfiAcpRegistryRefreshResult {
                agents: view.agents.into_iter().map(Into::into).collect(),
                warning: view.warning,
            })
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn list_provider_subagents(&self, host_id: String, parent_agent_id: String) {
        self.inner
            .list_provider_subagents(&host_id, &parent_agent_id);
    }

    pub fn open_provider_subagent_timeline(
        &self,
        host_id: String,
        parent_agent_id: String,
        subagent_id: String,
    ) {
        self.inner
            .open_provider_subagent_timeline(&host_id, &parent_agent_id, &subagent_id);
    }

    pub fn provider_subagent_timeline(
        &self,
        host_id: String,
        parent_agent_id: String,
        subagent_id: String,
    ) -> Vec<FfiProviderSubagentEvent> {
        self.inner
            .provider_subagent_timeline(&host_id, &parent_agent_id, &subagent_id)
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn provider_subagent_turns(
        &self,
        host_id: String,
        parent_agent_id: String,
        subagent_id: String,
        fallback_prompt: Option<String>,
    ) -> Vec<FfiStageTurn> {
        self.inner
            .provider_subagent_turns(
                &host_id,
                &parent_agent_id,
                &subagent_id,
                fallback_prompt.as_deref(),
            )
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn get_primary_router_selection(&self) -> Option<FfiPrimaryRouterSelection> {
        self.inner.get_primary_router_selection().map(Into::into)
    }

    pub fn set_primary_router_selection(
        &self,
        selection: Option<FfiPrimaryRouterSelection>,
    ) -> Result<Option<FfiPrimaryRouterSelection>, FfiOrbitError> {
        self.inner
            .set_primary_router_selection(selection.map(Into::into))
            .map(|opt| opt.map(Into::into))
            .map_err(|detail| FfiOrbitError::Core { detail })
    }
}
