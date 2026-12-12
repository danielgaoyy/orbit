use super::{OhosCoreFacade, from_json_ctx, opt_trimmed, require_non_empty, to_json};
use crate::dto::{
    OhosCreateWorkspaceV2Payload, OhosHighlightWorkspaceCodePayload,
    OhosUpdateWorkspaceBoardCasPayload,
};
use orbit_client_core::contract::{
    CreateWorkspaceEntryRequest, DeleteWorkspaceEntryRequest, ExecuteWorktreeHandoffRequest,
    PreviewWorktreeHandoffRequest, ReadWorkspaceFileRequest, RenameWorkspaceEntryRequest,
    SpawnWorkspacePeerRequest, UpsertArtifactRequest, WriteWorkspaceFileRequest,
};
use orbit_client_core::render::{
    MAX_WORKSPACE_HIGHLIGHT_LINES, highlight_workspace_code_capped_with_plain_lines,
};
use orbit_protocol::{WorkspaceIsolation, WorktreeCreateMode};

impl OhosCoreFacade {
    ohos_forward! {
        pub fn list_directory(&self, host_id: &str, path: Option<String>) => self.inner.list_directory(host_id, path);
        pub fn fetch_workspace_files(&self, host_id: &str, cwd: &str) => self.inner.fetch_workspace_files(host_id, cwd);
        pub fn move_agent_to_workspace(&self, host_id: &str, agent_id: &str, target_workspace_id: Option<String>) =>
            self.inner.move_agent_to_workspace(host_id, agent_id, target_workspace_id);
        pub fn merge_workspaces(&self, host_id: &str, source_workspace_id: &str, target_workspace_id: &str) =>
            self.inner.merge_workspaces(host_id, source_workspace_id, target_workspace_id);
        pub fn dismiss_cluster_suggestion(&self, host_id: &str, agent_id: &str) =>
            self.inner.dismiss_cluster_suggestion(host_id, agent_id);
        pub fn delete_artifact(&self, host_id: &str, artifact_id: &str) -> Result<String, String> =>
            self.inner.delete_artifact_blocking(host_id, artifact_id);
        pub fn fetch_workspace_board(&self, host_id: &str, workspace_id: &str) =>
            self.inner.fetch_workspace_board(host_id, workspace_id);
        pub fn update_workspace_board(&self, host_id: &str, workspace_id: &str, content: String, section: Option<String>, updated_by: Option<String>) =>
            self.inner.update_workspace_board(host_id, workspace_id, content, section, updated_by);
        pub fn fetch_workspace_events(&self, host_id: &str, workspace_id: &str, limit: Option<u32>) =>
            self.inner.fetch_workspace_events(host_id, workspace_id, limit);
        pub fn resolve_workspace_conflict(
            &self,
            host_id: &str,
            workspace_id: &str,
            file_path: Option<String>,
            resolution: Option<String>,
        ) => self.inner.resolve_workspace_conflict(host_id, workspace_id, file_path, resolution);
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
        ) => self.inner.create_mission_workspace(
            &host_id,
            &source_cwd,
            title,
            mission_goal,
            if use_worktree { WorkspaceIsolation::Worktree } else { WorkspaceIsolation::Local },
            worktree_branch,
            base_ref,
        );
        pub fn rename_workspace(&self, host_id: String, workspace_id: String, title: String) =>
            self.inner.rename_workspace(&host_id, &workspace_id, &title);
        pub fn update_workspace_goal(&self, host_id: String, workspace_id: String, goal: String) =>
            self.inner.update_workspace_goal(&host_id, &workspace_id, goal);
        pub fn archive_workspace(&self, host_id: String, workspace_id: String, keep_agents_unclassified: bool) =>
            self.inner.archive_workspace_v2(&host_id, &workspace_id, keep_agents_unclassified);
        pub fn move_agent_to_workspace_v2(
            &self,
            host_id: String,
            agent_id: String,
            target_workspace_id: Option<String>,
            new_workspace_title: Option<String>,
            make_unclassified: bool,
        ) => self.inner.move_agent_to_workspace_v2(
            &host_id,
            &agent_id,
            target_workspace_id,
            new_workspace_title,
            make_unclassified,
        );
        pub fn organize_project_workspaces(&self, host_id: String, project_root: String, agent_ids: Vec<String>, auto_apply: bool) =>
            self.inner.organize_project_workspaces(&host_id, &project_root, agent_ids, auto_apply);
    }

    ohos_sync_json! {
        pub fn workspace_files_json(&self, host_id: &str, cwd: &str) => self.inner.workspace_files(host_id, cwd);
        pub fn workspace_board_json(&self, host_id: &str, workspace_id: &str) =>
            self.inner.workspace_board(host_id, workspace_id);
        pub fn workspace_events_json(&self, host_id: &str, workspace_id: &str) =>
            self.inner.workspace_events(host_id, workspace_id);
    }

    ohos_res_json! {
        pub fn stage_attachment_json(&self, host_id: &str, filename: &str, mime_type: Option<&str>, bytes: Vec<u8>) =>
            self.inner.stage_attachment(host_id, filename, mime_type, bytes);
        pub fn read_workspace_file_json(&self, host_id: &str, cwd: &str, path: &str) =>
            self.inner.read_workspace_file_prefix_blocking(host_id, cwd, path);
        pub fn list_artifacts_json(&self, host_id: &str, workspace_id: Option<String>, agent_id: Option<String>) =>
            self.inner.list_artifacts_blocking(host_id, workspace_id, agent_id);
        pub fn get_artifact_json(&self, host_id: &str, artifact_id: &str, version: Option<u32>) =>
            self.inner.get_artifact_blocking(host_id, artifact_id, version);
    }

    ohos_req_blocking_json! {
        pub fn preview_worktree_handoff_json(&self, req_json: &str): PreviewWorktreeHandoffRequest, "PreviewWorktreeHandoffRequest" =>
            |req| self.inner.preview_worktree_handoff_blocking(req);
        pub fn execute_worktree_handoff_json(&self, req_json: &str): ExecuteWorktreeHandoffRequest, "ExecuteWorktreeHandoffRequest" =>
            |req| self.inner.execute_worktree_handoff_blocking(req);
        pub fn write_workspace_file_json(&self, req_json: &str): WriteWorkspaceFileRequest, "WriteWorkspaceFileRequest" =>
            |req| self.inner.write_workspace_file_blocking(req);
        pub fn create_workspace_entry_json(&self, req_json: &str): CreateWorkspaceEntryRequest, "CreateWorkspaceEntryRequest" =>
            |req| self.inner.create_workspace_entry_blocking(req);
        pub fn rename_workspace_entry_json(&self, req_json: &str): RenameWorkspaceEntryRequest, "RenameWorkspaceEntryRequest" =>
            |req| self.inner.rename_workspace_entry_blocking(req);
        pub fn delete_workspace_entry_json(&self, req_json: &str): DeleteWorkspaceEntryRequest, "DeleteWorkspaceEntryRequest" =>
            |req| self.inner.delete_workspace_entry_blocking(req);
        pub fn upsert_artifact_json(&self, req_json: &str): UpsertArtifactRequest =>
            |req| self.inner.upsert_artifact_blocking(req);
        pub fn read_workspace_file_request_json(&self, req_json: String): ReadWorkspaceFileRequest =>
            |req| self.inner.read_workspace_file_request_blocking(req);
    }

    pub fn spawn_workspace_peer_json(&self, req_json: &str) -> Result<String, String> {
        let req: SpawnWorkspacePeerRequest = from_json_ctx(req_json, "SpawnWorkspacePeerRequest")?;
        Ok(self.inner.spawn_workspace_peer(req))
    }

    pub fn highlight_workspace_code_json(&self, req_json: &str) -> Result<String, String> {
        let req: OhosHighlightWorkspaceCodePayload =
            from_json_ctx(req_json, "highlight_workspace_code request JSON")?;
        let capped = req
            .max_lines
            .map(|n| n as usize)
            .filter(|&n| n > 0)
            .unwrap_or(MAX_WORKSPACE_HIGHLIGHT_LINES)
            .min(MAX_WORKSPACE_HIGHLIGHT_LINES);
        to_json(&highlight_workspace_code_capped_with_plain_lines(
            &req.language,
            &req.code,
            capped,
            &req.plain_line_numbers,
        ))
    }

    pub fn create_workspace_v2_json(&self, req_json: &str) -> Result<(), String> {
        let req: OhosCreateWorkspaceV2Payload =
            from_json_ctx(req_json, "create_workspace_v2 request JSON")?;
        require_non_empty("create_workspace_v2", &req.host_id, "host_id")?;
        require_non_empty("create_workspace_v2", &req.source_cwd, "source_cwd")?;
        let isolation = match req.isolation.as_deref().map(str::trim) {
            None | Some("") | Some("local") => WorkspaceIsolation::Local,
            Some("worktree") => WorkspaceIsolation::Worktree,
            Some(other) => return Err(format!("unsupported workspace isolation `{other}`")),
        };
        let worktree_mode = match req.worktree_mode.as_deref().map(str::trim) {
            None | Some("") | Some("branch_off") => WorktreeCreateMode::BranchOff,
            Some("checkout_branch") => WorktreeCreateMode::CheckoutBranch,
            Some("checkout_pr") => WorktreeCreateMode::CheckoutPr,
            Some(other) => return Err(format!("unsupported worktree_mode `{other}`")),
        };
        self.inner.create_workspace_v2(
            &req.host_id,
            &req.source_cwd,
            opt_trimmed(req.title),
            isolation,
            worktree_mode,
            opt_trimmed(req.worktree_branch),
            opt_trimmed(req.base_ref),
            req.pr_number,
        );
        Ok(())
    }

    pub fn archive_workspace_v2_json(
        &self,
        host_id: &str,
        workspace_id: &str,
        keep_agents_unclassified: bool,
    ) -> Result<String, String> {
        require_non_empty("archive_workspace_v2", host_id, "host_id")?;
        require_non_empty("archive_workspace_v2", workspace_id, "workspace_id")?;
        self.inner
            .run_mobile_rpc(self.inner.archive_workspace_confirmed(
                host_id,
                workspace_id,
                keep_agents_unclassified,
            ))?;
        Ok(r#"{"ok":true}"#.to_string())
    }

    pub fn unarchive_workspace_json(
        &self,
        host_id: &str,
        workspace_id: &str,
    ) -> Result<String, String> {
        require_non_empty("unarchive_workspace", host_id, "host_id")?;
        require_non_empty("unarchive_workspace", workspace_id, "workspace_id")?;
        self.inner.run_mobile_rpc(
            self.inner
                .unarchive_workspace_confirmed(host_id, workspace_id),
        )?;
        Ok(r#"{"ok":true}"#.to_string())
    }

    pub fn rename_workspace_confirmed_json(
        &self,
        host_id: &str,
        workspace_id: &str,
        title: &str,
    ) -> Result<String, String> {
        require_non_empty("rename_workspace_confirmed", host_id, "host_id")?;
        require_non_empty("rename_workspace_confirmed", workspace_id, "workspace_id")?;
        require_non_empty("rename_workspace_confirmed", title, "title")?;
        self.inner
            .run_mobile_rpc(self.inner.rename_workspace_confirmed(
                host_id,
                workspace_id,
                title.trim(),
            ))?;
        Ok(r#"{"ok":true}"#.to_string())
    }

    pub fn request_workspace_scripts(
        &self,
        host_id: &str,
        workspace_id: &str,
    ) -> Result<(), String> {
        require_non_empty("request_workspace_scripts", host_id, "host_id")?;
        require_non_empty("request_workspace_scripts", workspace_id, "workspace_id")?;
        self.inner.list_workspace_scripts(host_id, workspace_id);
        Ok(())
    }

    pub fn start_workspace_script_json(
        &self,
        host_id: &str,
        workspace_id: &str,
        script_name: &str,
    ) -> Result<(), String> {
        require_non_empty("start_workspace_script", host_id, "host_id")?;
        require_non_empty("start_workspace_script", workspace_id, "workspace_id")?;
        require_non_empty("start_workspace_script", script_name, "script_name")?;
        self.inner
            .start_workspace_script(host_id, workspace_id, script_name);
        Ok(())
    }

    pub fn stop_workspace_script_json(
        &self,
        host_id: &str,
        workspace_id: &str,
        script_name: &str,
    ) -> Result<(), String> {
        require_non_empty("stop_workspace_script", host_id, "host_id")?;
        require_non_empty("stop_workspace_script", workspace_id, "workspace_id")?;
        require_non_empty("stop_workspace_script", script_name, "script_name")?;
        self.inner
            .stop_workspace_script(host_id, workspace_id, script_name);
        Ok(())
    }

    pub fn update_workspace_board_cas_json(&self, req_json: &str) -> Result<String, String> {
        let req: OhosUpdateWorkspaceBoardCasPayload =
            from_json_ctx(req_json, "update_workspace_board_cas request JSON")?;
        require_non_empty("update_workspace_board_cas", &req.host_id, "host_id")?;
        require_non_empty(
            "update_workspace_board_cas",
            &req.workspace_id,
            "workspace_id",
        )?;
        self.rpc_json(self.inner.update_workspace_board_cas_on_host(
            &req.host_id,
            &req.workspace_id,
            req.content,
            req.section,
            req.expected_revision,
            req.updated_by,
        ))
    }

    pub fn resolve_media_url_json(
        &self,
        host_id: &str,
        cwd: &str,
        path: &str,
    ) -> Result<String, String> {
        require_non_empty("resolve_media_url", host_id, "host_id")?;
        require_non_empty("resolve_media_url", path, "path")?;
        let view = self.inner.resolve_media_url(host_id, cwd, path)?;
        to_json(&view)
    }
}
