//! Workspaces, boards, scripts, files, instructions, path rules, LSP, ACP, MCP, artifacts, skills, and preview tunnels.

use super::*;

pub(super) const EAGER_FILE_HIGHLIGHT_LINES: usize = 250;

pub(super) fn build_workspace_file_view(
    host_id: &str,
    cwd: &str,
    path: &str,
    raw: RawFileReadResponse,
    prefix_highlight_only: bool,
) -> WorkspaceFileView {
    let language = detect_language_for_path(path).to_string();
    let (highlighted_lines, markdown_blocks, highlight_truncated) = if raw.content_kind == "text"
        && raw.offset_bytes == 0
        && !raw.etag_mismatch
    {
        if language == "markdown" {
            // Markdown opens in Preview mode by default; skip expensive upfront `syntect`
            // source highlighting so large Markdown artifacts open instantaneously.
            // Source view falls back cleanly to raw content and lazily highlights on demand.
            let md = parse_markdown_blocks(&raw.content, false);
            (Vec::new(), md, false)
        } else if language == "text" {
            // Plain text / log files need neither syntax highlighting nor duplicate line wrappers.
            (Vec::new(), Vec::new(), false)
        } else if prefix_highlight_only {
            // Highlight one virtualized 250-line chunk eagerly with the shared per-line (4 KiB)
            // and total (64 KiB) preview budget so minified single-line files never explode JSON
            // payload size or falsely report `truncated = false`.
            let (lines, truncated) = highlight_code_lines_prefix_bounded(
                &language,
                &raw.content,
                EAGER_FILE_HIGHLIGHT_LINES,
            );
            (lines, Vec::new(), truncated)
        } else {
            let lines =
                highlight_code_lines_capped(&language, &raw.content, EAGER_FILE_HIGHLIGHT_LINES);
            (lines, Vec::new(), false)
        }
    } else {
        (Vec::new(), Vec::new(), false)
    };

    WorkspaceFileView {
        host_id: host_id.to_string(),
        cwd: cwd.to_string(),
        path: path.to_string(),
        resolved_path: raw.resolved_path,
        language,
        content_kind: raw.content_kind,
        mime_type: raw.mime_type,
        content: raw.content,
        size_bytes: raw.size_bytes,
        truncated: raw.truncated,
        etag: raw.etag,
        mtime_unix_ms: raw.mtime_unix_ms,
        writable: raw.writable,
        line_ending: raw.line_ending,
        offset_bytes: raw.offset_bytes,
        next_offset_bytes: raw.next_offset_bytes,
        etag_mismatch: raw.etag_mismatch,
        highlight_truncated,
        highlighted_lines,
        markdown_blocks,
    }
}

struct OwnedLocalReadScope {
    extra_allowed_roots: Vec<std::path::PathBuf>,
    extra_allowed_temp_files: Vec<std::path::PathBuf>,
}

impl OrbitAppCore {
    pub fn list_directory(self: &Arc<Self>, host_id: &str, path: Option<String>) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ListDirectory {
                request_id: Uuid::new_v4(),
                path,
            },
        );
    }

    pub async fn list_directory_confirmed(
        &self,
        host_id: &str,
        path: Option<String>,
    ) -> Result<DirectoryListingView, String> {
        let view = host_rpc_match!(
            self,
            host_id,
            15,
            "list_directory",
            |request_id| WireMessage::ListDirectory { request_id, path },
            DirectoryEntriesResponse { current_path, parent_path, entries } => {
                DirectoryListingView { current_path, parent_path, entries }
            }
        )?;
        self.update_confirmed_host(host_id, |state| {
            state.directory_listing = Some(view.clone());
        });
        Ok(view)
    }

    pub fn fetch_workspace_board(self: &Arc<Self>, host_id: &str, workspace_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::GetWorkspaceBoard {
                request_id: Uuid::new_v4(),
                workspace_id: workspace_id.to_string(),
            },
        );
    }

    pub fn workspace_board(
        &self,
        host_id: &str,
        workspace_id: &str,
    ) -> Option<WorkspaceBoardSnapshot> {
        self.hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id)?.workspace_boards.get(workspace_id).cloned())
    }

    pub fn update_workspace_board(
        self: &Arc<Self>,
        host_id: &str,
        workspace_id: &str,
        content: String,
        section: Option<String>,
        updated_by: Option<String>,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::UpdateWorkspaceBoard {
                request_id: Uuid::new_v4(),
                workspace_id: workspace_id.to_string(),
                content,
                section,
                updated_by,
                expected_revision: None,
            },
        );
    }

    /// Update a workspace's Shared Blackboard (`BOARD.md`) with authoritative daemon-side
    /// optimistic concurrency (`expected_revision`). Normal edits pass `Some(base_revision)`
    /// (including `Some(0)`); only explicit force overwrites pass `None`.
    pub async fn update_workspace_board_cas_on_host(
        &self,
        host_id: &str,
        workspace_id: &str,
        content: String,
        section: Option<String>,
        expected_revision: Option<u64>,
        updated_by: Option<String>,
    ) -> Result<crate::contract::WorkspaceBoardUpdateOutcome, String> {
        // R2-P0-A: Never send a guarded CAS write (`expected_revision: Some(_)`) to a daemon that
        // did not explicitly advertise `board_cas_supported = true` in `WireMessage::Welcome`.
        // Older protocol-v4 daemons ignore `expected_revision` and would silently overwrite the board.
        // Explicit force overwrites (`expected_revision: None`) remain allowed on all daemons.
        if expected_revision.is_some() {
            let cas_supported = self
                .hosts
                .read()
                .ok()
                .and_then(|g| g.get(host_id).map(|h| h.board_cas_supported))
                .unwrap_or(false);
            if !cas_supported {
                return Err(
                    "board_cas_unsupported: connected daemon does not support server-side Board CAS; upgrade daemon or use explicit Force Overwrite"
                        .into(),
                );
            }
        }
        let (board, conflict) = host_rpc_match!(
            self,
            host_id,
            20,
            "update_workspace_board_cas",
            |request_id| WireMessage::UpdateWorkspaceBoard {
                request_id,
                workspace_id: workspace_id.to_string(),
                content,
                section,
                updated_by,
                expected_revision,
            },
            WorkspaceBoardSnapshot { board, conflict } => (board, conflict)
        )?;
        if let Ok(mut guard) = self.hosts.write()
            && let Some(state) = guard.get_mut(host_id)
        {
            let ws_id = board.workspace_id.clone();
            let rev = board.revision;
            if let Some(ws) = state
                .workspaces
                .iter_mut()
                .find(|w| w.workspace_id == ws_id)
            {
                ws.board_revision = rev;
            }
            state.workspace_boards.insert(ws_id, board.clone());
        }
        self.emit_fleet_and_host_changed(host_id);
        Ok(crate::contract::WorkspaceBoardUpdateOutcome {
            ok: !conflict,
            conflict,
            board,
        })
    }

    pub fn fetch_workspace_events(
        self: &Arc<Self>,
        host_id: &str,
        workspace_id: &str,
        limit: Option<u32>,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ListWorkspaceEvents {
                request_id: Uuid::new_v4(),
                workspace_id: workspace_id.to_string(),
                limit,
            },
        );
    }

    pub fn workspace_events(&self, host_id: &str, workspace_id: &str) -> Vec<WorkspaceEventRecord> {
        self.hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id)?.workspace_events.get(workspace_id).cloned())
            .unwrap_or_default()
    }

    pub fn update_workspace_goal(
        self: &Arc<Self>,
        host_id: &str,
        workspace_id: &str,
        goal: String,
    ) {
        let trimmed = goal.trim();
        let next_goal = (!trimmed.is_empty()).then(|| trimmed.to_string());
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ws) = h
                .workspaces
                .iter_mut()
                .find(|w| w.workspace_id == workspace_id)
        {
            ws.mission_goal = next_goal.clone();
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::UpdateWorkspaceGoal {
                request_id: Uuid::new_v4(),
                workspace_id: workspace_id.to_string(),
                title: None,
                mission_goal: Some(goal),
            },
        );
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    pub fn reset_workspace_board(
        self: &Arc<Self>,
        host_id: &str,
        workspace_id: &str,
        new_goal: Option<String>,
        keep_notes: Option<String>,
    ) {
        if let Some(ref raw_goal) = new_goal {
            let trimmed = raw_goal.trim();
            let next_goal = (!trimmed.is_empty()).then(|| trimmed.to_string());
            if let Ok(mut guard) = self.hosts.write()
                && let Some(h) = guard.get_mut(host_id)
                && let Some(ws) = h
                    .workspaces
                    .iter_mut()
                    .find(|w| w.workspace_id == workspace_id)
            {
                ws.mission_goal = next_goal;
            }
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ResetWorkspaceBoard {
                request_id: Uuid::new_v4(),
                workspace_id: workspace_id.to_string(),
                new_goal,
                keep_notes,
                updated_by: Some("human".to_string()),
            },
        );
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    pub fn resolve_workspace_conflict(
        self: &Arc<Self>,
        host_id: &str,
        workspace_id: &str,
        file_path: Option<String>,
        resolution: Option<String>,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ResolveWorkspaceConflict {
                request_id: Uuid::new_v4(),
                workspace_id: workspace_id.to_string(),
                file_path,
                resolution,
                resolved_by: Some("human".to_string()),
            },
        );
    }

    pub async fn resolve_workspace_conflict_confirmed(
        &self,
        host_id: &str,
        workspace_id: &str,
        file_path: Option<String>,
        resolution: Option<String>,
    ) -> Result<(), String> {
        let ws_id = workspace_id.trim();
        if ws_id.is_empty() {
            return Err("resolve_workspace_conflict requires a non-empty workspace_id".into());
        }
        host_rpc_ack!(
            self,
            host_id,
            20,
            "resolve_workspace_conflict",
            |request_id| {
                WireMessage::ResolveWorkspaceConflict {
                    request_id,
                    workspace_id: ws_id.to_string(),
                    file_path: file_path.clone(),
                    resolution: resolution.clone(),
                    resolved_by: Some("human".to_string()),
                }
            }
        )?;
        self.emit_fleet_and_host_changed(host_id);
        Ok(())
    }

    pub fn move_agent_to_workspace(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        target_workspace_id: Option<String>,
    ) {
        self.move_agent_to_workspace_v2(host_id, agent_id, target_workspace_id, None, false);
    }

    pub fn move_agent_to_workspace_v2(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        target_workspace_id: Option<String>,
        new_workspace_title: Option<String>,
        make_unclassified: bool,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::MoveAgentToWorkspace {
                request_id: Uuid::new_v4(),
                agent_id: agent_id.to_string(),
                target_workspace_id,
                new_workspace_title,
                make_unclassified,
            },
        );
    }

    pub fn organize_project_workspaces(
        self: &Arc<Self>,
        host_id: &str,
        project_root: &str,
        agent_ids: Vec<String>,
        auto_apply: bool,
    ) {
        let req_id = Uuid::new_v4();
        let running = WorkspaceOrganizeEvent {
            request_id: Some(req_id),
            project_root: project_root.to_string(),
            phase: orbit_protocol::WorkspaceOrganizePhase::Running,
            message: "Analyzing conversation context and organizing workspaces…".into(),
            created_workspaces: 0,
            grouped_agents: 0,
            summarized_agents: 0,
        };
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            let norm = crate::sidebar::normalize_project_path(project_root);
            h.workspace_organize_status.insert(norm, running.clone());
            h.workspace_organize_status
                .insert(project_root.to_string(), running);
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::OrganizeProjectWorkspaces {
                request_id: req_id,
                project_root: project_root.to_string(),
                agent_ids,
                auto_apply,
            },
        );
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    pub fn summarize_agent(self: &Arc<Self>, host_id: &str, agent_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::SummarizeAgent {
                request_id: Uuid::new_v4(),
                agent_id: agent_id.to_string(),
            },
        );
    }

    pub fn merge_workspaces(
        self: &Arc<Self>,
        host_id: &str,
        source_workspace_id: &str,
        target_workspace_id: &str,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::MergeWorkspaces {
                request_id: Uuid::new_v4(),
                source_workspace_id: source_workspace_id.to_string(),
                target_workspace_id: target_workspace_id.to_string(),
            },
        );
    }

    pub fn dismiss_cluster_suggestion(self: &Arc<Self>, host_id: &str, agent_id: &str) {
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ag) = h.agents.get_mut(agent_id)
        {
            ag.cluster_suggestion = None;
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::DismissClusterSuggestion {
                request_id: Uuid::new_v4(),
                agent_id: agent_id.to_string(),
            },
        );
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    pub fn spawn_workspace_peer(self: &Arc<Self>, req: SpawnWorkspacePeerRequest) -> String {
        self.create_agent_with_profile(
            CreateAgentRequest {
                host_id: &req.host_id,
                cwd: &req.cwd,
                extra_dirs: req.extra_dirs,
                provider: req.provider,
                acp_agent_id: req.acp_agent_id,
                model: req.model,
                effort: req.effort,
                fast_mode: req.fast_mode,
                mode: req.mode,
                initial_prompt: &req.initial_prompt,
                initial_display_prompt: None,
                initial_badges: Vec::new(),
                worktree_branch: req.worktree_branch.as_deref(),
                workspace_id: Some(&req.workspace_id),
                handle: req.handle,
                auto_cluster: Some(false),
            },
            req.profile_id,
        )
    }

    // --- Workspace Orchestration & Scripts ---

    #[allow(clippy::too_many_arguments)]
    pub fn create_workspace_v2(
        self: &Arc<Self>,
        host_id: &str,
        source_cwd: &str,
        title: Option<String>,
        isolation: WorkspaceIsolation,
        worktree_mode: WorktreeCreateMode,
        worktree_branch: Option<String>,
        base_ref: Option<String>,
        pr_number: Option<u32>,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::CreateWorkspace(Box::new(orbit_protocol::CreateWorkspaceRequest {
                request_id: Uuid::new_v4(),
                source_cwd: source_cwd.to_string(),
                title,
                worktree_branch,
                base_ref,
                isolation,
                worktree_mode,
                pr_number,
                parent_workspace_id: None,
                background: false,
                idempotency_key: None,
                is_curated: Some(true),
                mission_goal: None,
                project_root: None,
            })),
        );
    }

    #[allow(clippy::too_many_arguments)]
    pub fn create_mission_workspace(
        self: &Arc<Self>,
        host_id: &str,
        source_cwd: &str,
        title: String,
        mission_goal: Option<String>,
        isolation: WorkspaceIsolation,
        worktree_branch: Option<String>,
        base_ref: Option<String>,
    ) {
        let clean_title = title.trim();
        let final_title = (!clean_title.is_empty()).then(|| clean_title.to_string());
        let clean_goal = mission_goal
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        self.dispatch_wire_queued(
            host_id,
            WireMessage::CreateWorkspace(Box::new(orbit_protocol::CreateWorkspaceRequest {
                request_id: Uuid::new_v4(),
                source_cwd: source_cwd.to_string(),
                title: final_title,
                worktree_branch,
                base_ref,
                isolation,
                worktree_mode: WorktreeCreateMode::BranchOff,
                pr_number: None,
                parent_workspace_id: None,
                background: false,
                idempotency_key: None,
                is_curated: Some(true),
                mission_goal: clean_goal,
                project_root: Some(source_cwd.to_string()),
            })),
        );
    }

    pub fn rename_workspace(self: &Arc<Self>, host_id: &str, workspace_id: &str, title: &str) {
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ws) = h
                .workspaces
                .iter_mut()
                .find(|w| w.workspace_id == workspace_id)
        {
            ws.title = title.to_string();
            ws.title_locked = true;
            ws.is_curated = true;
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::RenameWorkspace {
                request_id: Uuid::new_v4(),
                workspace_id: workspace_id.to_string(),
                title: title.to_string(),
            },
        );
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    pub fn archive_workspace(self: &Arc<Self>, host_id: &str, workspace_id: &str) {
        self.archive_workspace_v2(host_id, workspace_id, false);
    }

    pub fn archive_workspace_v2(
        self: &Arc<Self>,
        host_id: &str,
        workspace_id: &str,
        keep_agents_unclassified: bool,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ArchiveWorkspace {
                request_id: Uuid::new_v4(),
                workspace_id: workspace_id.to_string(),
                keep_agents_unclassified,
            },
        );
    }

    pub async fn archive_workspace_confirmed(
        &self,
        host_id: &str,
        workspace_id: &str,
        keep_agents_unclassified: bool,
    ) -> Result<(), String> {
        host_rpc_ack!(self, host_id, 30, "archive_workspace", |request_id| {
            WireMessage::ArchiveWorkspace {
                request_id,
                workspace_id: workspace_id.to_string(),
                keep_agents_unclassified,
            }
        })?;
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            let now = chrono::Utc::now();
            if let Some(ws) = h
                .workspaces
                .iter_mut()
                .find(|w| w.workspace_id == workspace_id)
                && ws.archived_at.is_none()
            {
                ws.archived_at = Some(now);
            }
            if !keep_agents_unclassified {
                for ag in h.agents.values_mut() {
                    if ag.workspace_id == workspace_id && ag.archived_at.is_none() {
                        ag.archived_at = Some(now);
                    }
                }
            }
        }
        self.emit_fleet_and_host_changed(host_id);
        Ok(())
    }

    pub fn unarchive_workspace(self: &Arc<Self>, host_id: &str, workspace_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::UnarchiveWorkspace {
                request_id: Uuid::new_v4(),
                workspace_id: workspace_id.to_string(),
            },
        );
    }

    pub async fn unarchive_workspace_confirmed(
        &self,
        host_id: &str,
        workspace_id: &str,
    ) -> Result<(), String> {
        host_rpc_ack!(self, host_id, 30, "unarchive_workspace", |request_id| {
            WireMessage::UnarchiveWorkspace {
                request_id,
                workspace_id: workspace_id.to_string(),
            }
        })?;
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ws) = h
                .workspaces
                .iter_mut()
                .find(|w| w.workspace_id == workspace_id)
        {
            ws.archived_at = None;
        }
        self.emit_fleet_and_host_changed(host_id);
        Ok(())
    }

    pub async fn rename_workspace_confirmed(
        &self,
        host_id: &str,
        workspace_id: &str,
        title: &str,
    ) -> Result<(), String> {
        let trimmed = title.trim();
        if trimmed.is_empty() {
            return Err("rename_workspace requires a non-empty title".into());
        }
        host_rpc_ack!(self, host_id, 30, "rename_workspace", |request_id| {
            WireMessage::RenameWorkspace {
                request_id,
                workspace_id: workspace_id.to_string(),
                title: trimmed.to_string(),
            }
        })?;
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ws) = h
                .workspaces
                .iter_mut()
                .find(|w| w.workspace_id == workspace_id)
        {
            ws.title = trimmed.to_string();
            ws.title_locked = true;
            ws.is_curated = true;
        }
        self.emit_fleet_and_host_changed(host_id);
        Ok(())
    }

    pub fn list_workspace_scripts(self: &Arc<Self>, host_id: &str, workspace_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ListWorkspaceScripts {
                request_id: Uuid::new_v4(),
                workspace_id: workspace_id.to_string(),
            },
        );
    }

    pub fn start_workspace_script(
        self: &Arc<Self>,
        host_id: &str,
        workspace_id: &str,
        script_name: &str,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::StartWorkspaceScript {
                request_id: Uuid::new_v4(),
                workspace_id: workspace_id.to_string(),
                script_name: script_name.to_string(),
            },
        );
    }

    pub fn stop_workspace_script(
        self: &Arc<Self>,
        host_id: &str,
        workspace_id: &str,
        script_name: &str,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::StopWorkspaceScript {
                request_id: Uuid::new_v4(),
                workspace_id: workspace_id.to_string(),
                script_name: script_name.to_string(),
            },
        );
    }

    pub async fn list_workspace_scripts_confirmed(
        &self,
        host_id: &str,
        workspace_id: &str,
    ) -> Result<Vec<WorkspaceScriptInfo>, String> {
        let request_id = Uuid::new_v4();
        if let Ok(mut hosts) = self.hosts.write()
            && let Some(state) = hosts.get_mut(host_id)
        {
            state
                .pending_workspace_scripts_requests
                .insert(request_id, state.next_workspace_scripts_ver);
        }
        let requested_workspace_id = workspace_id.to_string();
        let reply = self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::ListWorkspaceScripts { request_id, workspace_id: requested_workspace_id.clone() },
                Duration::from_secs(15),
                move |m| matches!(m, WireMessage::WorkspaceScriptsSnapshot { request_id: rid, workspace_id, .. }
                    if *rid == request_id && *workspace_id == requested_workspace_id),
            )
            .await;
        match reply {
            Ok(WireMessage::WorkspaceScriptsSnapshot {
                workspace_id,
                scripts,
                ..
            }) => {
                let (did_mutate, scripts) = if let Ok(mut hosts) = self.hosts.write()
                    && let Some(state) = hosts.get_mut(host_id)
                {
                    state.commit_workspace_scripts_reply(
                        Some(request_id),
                        workspace_id,
                        scripts,
                        false,
                    )
                } else {
                    (false, scripts)
                };
                if did_mutate {
                    self.emit_confirmed_host_changed(host_id);
                }
                Ok(scripts)
            }
            other => {
                if let Ok(mut hosts) = self.hosts.write()
                    && let Some(state) = hosts.get_mut(host_id)
                {
                    state.pending_workspace_scripts_requests.remove(&request_id);
                    state
                        .applied_workspace_scripts_request_ids
                        .remove(&request_id);
                }
                Err(other
                    .err()
                    .unwrap_or_else(|| "unexpected daemon reply for list_workspace_scripts".into()))
            }
        }
    }

    pub async fn start_workspace_script_confirmed(
        &self,
        host_id: &str,
        workspace_id: &str,
        script_name: &str,
    ) -> Result<(), String> {
        let request_id = Uuid::new_v4();
        self.confirm_host_ack(
            host_id,
            request_id,
            WireMessage::StartWorkspaceScript {
                request_id,
                workspace_id: workspace_id.to_string(),
                script_name: script_name.to_string(),
            },
        )
        .await?;
        self.emit_confirmed_host_changed(host_id);
        Ok(())
    }

    pub async fn stop_workspace_script_confirmed(
        &self,
        host_id: &str,
        workspace_id: &str,
        script_name: &str,
    ) -> Result<(), String> {
        let request_id = Uuid::new_v4();
        self.confirm_host_ack(
            host_id,
            request_id,
            WireMessage::StopWorkspaceScript {
                request_id,
                workspace_id: workspace_id.to_string(),
                script_name: script_name.to_string(),
            },
        )
        .await?;
        self.emit_confirmed_host_changed(host_id);
        Ok(())
    }

    // --- Profiles, Schedules, Connected Hosts, Orchestration Config & Skills ---

    pub fn upsert_profile(self: &Arc<Self>, host_id: &str, profile: AgentProfile) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::UpsertProfile {
                request_id: Uuid::new_v4(),
                profile: Box::new(profile),
            },
        );
    }

    pub fn delete_profile(self: &Arc<Self>, host_id: &str, profile_id: &str) {
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.profiles.retain(|p| p.profile_id != profile_id);
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::DeleteProfile {
                request_id: Uuid::new_v4(),
                profile_id: profile_id.to_string(),
            },
        );
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    // --- First-Class Artifacts & SEP-1865 MCP Apps ---

    pub fn cached_artifacts(
        &self,
        host_id: &str,
        workspace_id: Option<&str>,
        agent_id: Option<&str>,
    ) -> Vec<ArtifactSummary> {
        let ws = workspace_id.map(str::trim).filter(|s| !s.is_empty());
        let ag = agent_id.map(str::trim).filter(|s| !s.is_empty());
        self.hosts
            .read()
            .ok()
            .and_then(|guard| {
                guard.get(host_id).map(|h| {
                    h.artifacts
                        .iter()
                        .filter(|a| ws.is_none_or(|w| a.workspace_id == w))
                        .filter(|a| ag.is_none_or(|id| a.agent_id.as_deref() == Some(id)))
                        .cloned()
                        .collect()
                })
            })
            .unwrap_or_default()
    }

    pub async fn list_artifacts_async(
        self: &Arc<Self>,
        host_id: &str,
        workspace_id: Option<String>,
        agent_id: Option<String>,
    ) -> Result<Vec<ArtifactSummary>, String> {
        if self.require_online_session(host_id).is_err() {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            if !guard.contains_key(host_id) {
                return Err(format!("host `{host_id}` not found"));
            }
            drop(guard);
            return Ok(self.cached_artifacts(
                host_id,
                workspace_id.as_deref(),
                agent_id.as_deref(),
            ));
        }
        let unfiltered = workspace_id.as_deref().is_none_or(|s| s.trim().is_empty())
            && agent_id.as_deref().is_none_or(|s| s.trim().is_empty());
        self.send_custom_rpc(
            host_id,
            move |h, req_id, tx| {
                h.pending_artifact_lists.insert(req_id, (unfiltered, tx));
            },
            |h, req_id| {
                h.pending_artifact_lists.remove(&req_id);
            },
            move |request_id| WireMessage::ListArtifacts {
                request_id,
                workspace_id,
                agent_id,
            },
            "list artifacts",
            Duration::from_secs(15),
        )
        .await
    }

    define_host_rpcs! {
        pub async fn get_artifact_async(self: &Arc<Self>, host_id: &str, artifact_id: &str, version: Option<u32>) -> ArtifactDetail
            [host_id, 15, "send GetArtifact"] own(artifact_id) => |request_id| WireMessage::GetArtifact { request_id, artifact_id, version };
        pub async fn upsert_artifact_async(self: &Arc<Self>, req: UpsertArtifactRequest) -> ArtifactSummary
            [&req.host_id, 60, "send UpsertArtifact"] => |request_id| WireMessage::UpsertArtifact(Box::new(orbit_protocol::UpsertArtifactRequest {
                request_id, artifact_id: req.artifact_id, workspace_id: req.workspace_id, agent_id: req.agent_id,
                title: req.title, kind: req.kind, language: req.language, mime_type: req.mime_type,
                resource_uri: req.resource_uri, mcp_server_name: req.mcp_server_name,
                content: req.content, summary_note: req.summary_note,
            }));
        pub async fn read_mcp_resource_async(self: &Arc<Self>, host_id: &str, artifact_id: &str, artifact_version: Option<u32>, uri: &str) -> McpResourceContent
            [host_id, 15, "send ReadMcpResource"] own(artifact_id, uri) => |request_id| WireMessage::ReadMcpResource { request_id, artifact_id, artifact_version, uri };
        pub async fn call_artifact_mcp_tool_async(self: &Arc<Self>, host_id: &str, artifact_id: &str, artifact_version: Option<u32>, tool_name: &str, arguments: serde_json::Value) -> McpToolCallOutcome
            [host_id, 60, "send CallArtifactMcpTool"] own(artifact_id, tool_name) => |request_id| WireMessage::CallArtifactMcpTool { request_id, artifact_id, artifact_version, tool_name, arguments };
        pub async fn delete_artifact_async(self: &Arc<Self>, host_id: &str, artifact_id: &str) -> String
            [host_id, 15, "send DeleteArtifact"] own(artifact_id) => |request_id| WireMessage::DeleteArtifact { request_id, artifact_id };
        pub async fn test_acp_agent_async(self: &Arc<Self>, host_id: &str, agent_id: &str, cwd: Option<String>) -> AcpProbeResult
            [host_id, 15, "send TestAcpAgent"] own(agent_id) => |request_id| WireMessage::TestAcpAgent { request_id, agent_id, cwd };
        pub async fn list_external_mcp_servers_async(self: &Arc<Self>, host_id: &str, cwd: Option<String>) -> Vec<ExternalMcpServerRecord>
            [host_id, 10, "update MCP servers"] => |request_id| WireMessage::ListExternalMcpServers { request_id, cwd };
        pub async fn upsert_external_mcp_server_async(self: &Arc<Self>, req: UpsertExternalMcpServerRequest) -> Vec<ExternalMcpServerRecord>
            [&req.host_id, 10, "update MCP servers"] => |request_id| WireMessage::UpsertExternalMcpServer {
                request_id, scope: req.scope, cwd: req.cwd, name: req.name, transport: Box::new(req.transport),
                env: req.env, headers: req.headers, keep_existing_secrets: req.keep_existing_secrets,
                enabled: req.enabled, create_only: req.create_only,
            };
        pub async fn toggle_external_mcp_server_async(self: &Arc<Self>, host_id: &str, server_id: &str, enabled: bool, cwd: Option<String>) -> Vec<ExternalMcpServerRecord>
            [host_id, 10, "update MCP servers"] own(server_id) => |request_id| WireMessage::ToggleExternalMcpServer { request_id, server_id, enabled, cwd };
        pub async fn delete_external_mcp_server_async(self: &Arc<Self>, host_id: &str, server_id: &str, cwd: Option<String>) -> Vec<ExternalMcpServerRecord>
            [host_id, 10, "update MCP servers"] own(server_id) => |request_id| WireMessage::DeleteExternalMcpServer { request_id, server_id, cwd };
        pub async fn probe_external_mcp_server_async(self: &Arc<Self>, host_id: &str, server_id: &str, cwd: Option<String>) -> McpProbeResult
            [host_id, 12, "send ProbeExternalMcpServer"] own(server_id) => |request_id| WireMessage::ProbeExternalMcpServer { request_id, server_id, cwd };
    }

    define_blocking_rpcs! {
        pub fn list_artifacts_blocking(self: &Arc<Self>, host_id: &str, workspace_id: Option<String>, agent_id: Option<String>) -> Vec<ArtifactSummary> =>
            self.run_mobile_rpc(self.list_artifacts_async(host_id, workspace_id, agent_id));
        pub fn get_artifact_blocking(self: &Arc<Self>, host_id: &str, artifact_id: &str, version: Option<u32>) -> ArtifactDetail =>
            self.run_mobile_rpc(self.get_artifact_async(host_id, artifact_id, version));
        pub fn upsert_artifact_blocking(self: &Arc<Self>, req: UpsertArtifactRequest) -> ArtifactSummary =>
            self.run_mobile_rpc(self.upsert_artifact_async(req));
        pub fn delete_artifact_blocking(self: &Arc<Self>, host_id: &str, artifact_id: &str) -> String =>
            self.run_mobile_rpc(self.delete_artifact_async(host_id, artifact_id));
        pub fn upsert_custom_acp_agent_blocking(self: &Arc<Self>, host_id: &str, spec: AcpAgentSpec) -> Vec<AcpAgentAvailability> =>
            self.run_mobile_rpc(self.upsert_custom_acp_agent_async(host_id, spec));
        pub fn delete_custom_acp_agent_blocking(self: &Arc<Self>, host_id: &str, agent_id: &str) -> Vec<AcpAgentAvailability> =>
            self.run_mobile_rpc(self.delete_custom_acp_agent_async(host_id, agent_id));
        pub fn refresh_acp_registry_blocking(self: &Arc<Self>, host_id: &str, registry_url: Option<String>) -> crate::contract::AcpRegistryRefreshView =>
            self.run_mobile_rpc(self.refresh_acp_registry_async(host_id, registry_url));
        pub fn test_acp_agent_blocking(self: &Arc<Self>, host_id: &str, agent_id: &str, cwd: Option<String>) -> AcpProbeResult =>
            self.run_mobile_rpc(self.test_acp_agent_async(host_id, agent_id, cwd));
    }

    // --- Universal ACP Agent Registry & Live Probing ---

    pub fn list_acp_agents(&self, host_id: &str) -> Vec<AcpAgentAvailability> {
        self.hosts
            .read()
            .ok()
            .and_then(|guard| guard.get(host_id).map(|h| h.acp_agents.clone()))
            .unwrap_or_default()
    }

    pub fn refresh_acp_agents(self: &Arc<Self>, host_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ListAcpAgents {
                request_id: Uuid::new_v4(),
            },
        );
    }

    pub(super) async fn send_acp_snapshot_rpc(
        self: &Arc<Self>,
        host_id: &str,
        make_msg: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
        timeout_secs: u64,
    ) -> Result<crate::contract::AcpRegistryRefreshView, String> {
        self.send_rpc(
            host_id,
            make_msg,
            "update ACP registry",
            Duration::from_secs(timeout_secs),
        )
        .await
    }

    pub async fn upsert_custom_acp_agent_async(
        self: &Arc<Self>,
        host_id: &str,
        spec: AcpAgentSpec,
    ) -> Result<Vec<AcpAgentAvailability>, String> {
        self.send_acp_snapshot_rpc(
            host_id,
            move |request_id| WireMessage::UpsertCustomAcpAgent {
                request_id,
                spec: Box::new(spec),
            },
            10,
        )
        .await
        .map(|v| v.agents)
    }

    pub async fn delete_custom_acp_agent_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
    ) -> Result<Vec<AcpAgentAvailability>, String> {
        let agent_id = agent_id.to_string();
        self.send_acp_snapshot_rpc(
            host_id,
            move |request_id| WireMessage::DeleteCustomAcpAgent {
                request_id,
                agent_id,
            },
            10,
        )
        .await
        .map(|v| v.agents)
    }

    pub async fn refresh_acp_registry_async(
        self: &Arc<Self>,
        host_id: &str,
        registry_url: Option<String>,
    ) -> Result<crate::contract::AcpRegistryRefreshView, String> {
        self.send_acp_snapshot_rpc(
            host_id,
            move |request_id| WireMessage::RefreshAcpRegistry {
                request_id,
                registry_url,
            },
            20,
        )
        .await
    }

    pub(super) fn normalize_managed_skills_cwd(cwd: Option<&str>) -> Option<String> {
        cwd.filter(|s| !s.trim().is_empty() && *s != "~")
            .map(ToString::to_string)
    }

    pub(super) async fn request_managed_skills_snapshot(
        self: &Arc<Self>,
        host_id: &str,
        cwd: Option<String>,
        build_wire: impl FnOnce(Uuid, Option<String>) -> WireMessage + Send + 'static,
    ) -> Result<Vec<ManagedSkillRecord>, String> {
        let normalized_cwd = Self::normalize_managed_skills_cwd(cwd.as_deref());
        let reg_cwd = normalized_cwd.clone();
        self.send_custom_rpc(
            host_id,
            move |h, req_id, tx| {
                h.active_managed_skills_cwd = reg_cwd.clone();
                h.pending_managed_skills_lists.insert(req_id, (reg_cwd, tx));
            },
            |h, req_id| {
                h.pending_managed_skills_lists.remove(&req_id);
            },
            move |request_id| build_wire(request_id, normalized_cwd),
            "update managed skills",
            Duration::from_secs(15),
        )
        .await
    }

    pub async fn list_managed_skills_async(
        self: &Arc<Self>,
        host_id: &str,
        cwd: Option<String>,
    ) -> Result<Vec<ManagedSkillRecord>, String> {
        self.request_managed_skills_snapshot(host_id, cwd, move |request_id, cwd| {
            WireMessage::ListManagedSkills { request_id, cwd }
        })
        .await
    }

    pub async fn read_managed_skill_async(
        self: &Arc<Self>,
        host_id: &str,
        skill_id: &str,
        cwd: Option<String>,
    ) -> Result<ManagedSkillContentView, String> {
        let cwd = Self::normalize_managed_skills_cwd(cwd.as_deref());
        let skill_id = skill_id.to_string();
        host_rpc!(self, host_id, 15, "send ReadManagedSkill", |request_id| {
            WireMessage::ReadManagedSkill {
                request_id,
                skill_id,
                cwd,
            }
        })
    }

    pub async fn upsert_managed_skill_async(
        self: &Arc<Self>,
        req: UpsertManagedSkillRequest,
    ) -> Result<Vec<ManagedSkillRecord>, String> {
        let host_id = req.host_id.clone();
        let cwd = req.cwd.clone();
        self.request_managed_skills_snapshot(&host_id, cwd, move |request_id, cwd| {
            WireMessage::UpsertManagedSkill(Box::new(orbit_protocol::UpsertManagedSkillRequest {
                request_id,
                scope: req.scope,
                cwd,
                slug: req.slug,
                name: req.name,
                description: req.description,
                content: req.content,
                enabled: req.enabled,
                expected_etag: req.expected_etag,
                create_only: req.create_only,
            }))
        })
        .await
    }

    pub async fn toggle_managed_skill_async(
        self: &Arc<Self>,
        host_id: &str,
        skill_id: &str,
        enabled: bool,
        cwd: Option<String>,
    ) -> Result<Vec<ManagedSkillRecord>, String> {
        let skill_id = skill_id.to_string();
        self.request_managed_skills_snapshot(host_id, cwd, move |request_id, cwd| {
            WireMessage::ToggleManagedSkill {
                request_id,
                skill_id,
                enabled,
                cwd,
            }
        })
        .await
    }

    pub async fn delete_managed_skill_async(
        self: &Arc<Self>,
        host_id: &str,
        skill_id: &str,
        cwd: Option<String>,
    ) -> Result<Vec<ManagedSkillRecord>, String> {
        let skill_id = skill_id.to_string();
        self.request_managed_skills_snapshot(host_id, cwd, move |request_id, cwd| {
            WireMessage::DeleteManagedSkill {
                request_id,
                skill_id,
                cwd,
            }
        })
        .await
    }

    pub async fn import_managed_skill_async(
        self: &Arc<Self>,
        req: ImportManagedSkillRequest,
    ) -> Result<Vec<ManagedSkillRecord>, String> {
        let host_id = req.host_id.clone();
        let cwd = req.cwd.clone();
        self.request_managed_skills_snapshot(&host_id, cwd, move |request_id, cwd| {
            WireMessage::ImportManagedSkill {
                request_id,
                scope: req.scope,
                cwd,
                source_markdown_or_path: req.source_markdown_or_path,
                slug_override: req.slug_override,
                expected_etag: req.expected_etag,
                create_only: req.create_only,
            }
        })
        .await
    }

    pub fn fetch_workspace_files(self: &Arc<Self>, host_id: &str, cwd: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ListWorkspaceFiles {
                request_id: Uuid::new_v4(),
                cwd: cwd.to_string(),
            },
        );
    }

    pub fn workspace_files(&self, host_id: &str, cwd: &str) -> Vec<String> {
        let Ok(guard) = self.hosts.read() else {
            return Vec::new();
        };
        guard
            .get(host_id)
            .and_then(|h| {
                h.workspace_files.get(cwd).or_else(|| {
                    h.workspace_files
                        .iter()
                        .find_map(|(k, v)| cwd_paths_equivalent(k, cwd).then_some(v))
                })
            })
            .cloned()
            .unwrap_or_default()
    }

    /// Non-mutating dry-run preview of a bidirectional Worktree <-> Local handoff on `req.host_id`.
    pub async fn preview_worktree_handoff_on_host(
        self: &Arc<Self>,
        req: PreviewWorktreeHandoffRequest,
    ) -> Result<WorktreeHandoffPreview, String> {
        let rpc_host_id = req.host_id;
        self.send_rpc(
            &rpc_host_id,
            move |req_id| WireMessage::PreviewWorktreeHandoff {
                request_id: req_id,
                workspace_id: req.workspace_id,
                source_agent_id: req.source_agent_id,
                direction: req.direction,
                target_workspace_id: req.target_workspace_id,
                include_committed: req.include_committed,
            },
            "send handoff preview request",
            Duration::from_secs(30),
        )
        .await
    }

    /// Execute a backup-protected bidirectional Worktree <-> Local handoff on `req.host_id`.
    pub async fn execute_worktree_handoff_on_host(
        self: &Arc<Self>,
        req: ExecuteWorktreeHandoffRequest,
    ) -> Result<WorktreeHandoffOutcome, String> {
        let rpc_host_id = req.host_id;
        self.send_rpc(
            &rpc_host_id,
            move |req_id| WireMessage::ExecuteWorktreeHandoff {
                request_id: req_id,
                workspace_id: req.workspace_id,
                source_agent_id: req.source_agent_id,
                direction: req.direction,
                mode: req.mode,
                target_workspace_id: req.target_workspace_id,
                include_committed: req.include_committed,
                branch: req.branch,
                allow_three_way_conflicts: req.allow_three_way_conflicts,
            },
            "send handoff execute request",
            Duration::from_secs(60),
        )
        .await
    }

    /// Read a workspace file from a local or remote Orbit host and pre-render syntax highlighting / Markdown AST.
    pub async fn read_workspace_file_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
    ) -> Result<WorkspaceFileView, String> {
        self.read_workspace_file_on_host_options(host_id, cwd, path, None, None, None, false)
            .await
    }

    /// Desktop-optimized workspace file read: returns only the eagerly highlighted prefix
    /// (first 250 lines) so large files avoid duplicating trailing plain-text lines across IPC
    /// while virtualized viewers lazily highlight deeper chunks on scroll.
    pub async fn read_workspace_file_on_host_prefix(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
    ) -> Result<WorkspaceFileView, String> {
        self.read_workspace_file_on_host_options(host_id, cwd, path, None, None, None, true)
            .await
    }

    /// Read a workspace file or bounded chunk (`offset_bytes`, `max_bytes`, `expected_etag`)
    /// with prefix-only syntax highlighting on initial reads and zero redundant highlighting on
    /// continuation chunks.
    pub async fn read_workspace_file_request_on_host(
        self: &Arc<Self>,
        req: crate::contract::ReadWorkspaceFileRequest,
        prefix_highlight_only: bool,
    ) -> Result<WorkspaceFileView, String> {
        self.read_workspace_file_on_host_options(
            &req.host_id,
            &req.cwd,
            &req.path,
            req.offset_bytes,
            req.max_bytes,
            req.expected_etag,
            prefix_highlight_only,
        )
        .await
    }

    async fn collect_authorized_local_temp_files(
        self: &Arc<Self>,
        host_id: &str,
        raw_path: &str,
    ) -> Vec<std::path::PathBuf> {
        let trimmed = raw_path.trim();
        if !std::path::Path::new(trimmed).is_absolute() {
            return Vec::new();
        }
        let raw_owned = trimmed.to_string();
        let Ok(Some((canon_tmp, matcher))) = tokio::task::spawn_blocking(move || {
            orbit_store::temp_refs::validate_temp_file_candidate(&raw_owned).and_then(|canon| {
                orbit_store::temp_refs::TempFileMatcher::new(&canon).map(|m| (canon, m))
            })
        })
        .await
        else {
            return Vec::new();
        };

        let mut fallback_candidates = Vec::new();
        let referenced_in_mem = {
            let Ok(guard) = self.hosts.read() else {
                return Vec::new();
            };
            guard.get(host_id).is_some_and(|h| {
                h.timelines
                    .values()
                    .flat_map(|tl| tl.events.iter())
                    .any(|ev| matcher.matches_payload_fast(&ev.payload, &mut fallback_candidates))
                    || h.provider_subagent_timelines
                        .values()
                        .flat_map(|evs| evs.iter())
                        .any(|ev| {
                            matcher.matches_payload_fast(&ev.payload, &mut fallback_candidates)
                        })
            })
        };
        if referenced_in_mem {
            return vec![canon_tmp];
        }
        if !fallback_candidates.is_empty() {
            let matcher_fallback = matcher;
            let matched_fallback = tokio::task::spawn_blocking(move || {
                fallback_candidates
                    .into_iter()
                    .any(|candidate| matcher_fallback.matches_fallback_candidate(&candidate))
            })
            .await
            .unwrap_or(false);
            if matched_fallback {
                return vec![canon_tmp];
            }
        }

        let store = Arc::clone(&self.store);
        let host_id_owned = host_id.to_string();
        let canon_check = canon_tmp.clone();
        let referenced_in_store = tokio::task::spawn_blocking(move || {
            store
                .client_replica_references_temp_file(&host_id_owned, &canon_check)
                .unwrap_or(false)
        })
        .await
        .unwrap_or(false);
        if referenced_in_store {
            vec![canon_tmp]
        } else {
            Vec::new()
        }
    }

    async fn read_local_raw_file(
        cwd: String,
        path: String,
        offset_bytes: Option<u64>,
        max_bytes: Option<u64>,
        expected_etag: Option<String>,
        writable: bool,
        local_scope: OwnedLocalReadScope,
    ) -> Result<RawFileReadResponse, String> {
        tokio::task::spawn_blocking(move || {
            let scope = crate::desktop_ops::LocalFileReadScope {
                extra_allowed_roots: &local_scope.extra_allowed_roots,
                extra_allowed_temp_files: &local_scope.extra_allowed_temp_files,
            };
            let local = crate::desktop_ops::read_local_workspace_file_chunk_with_scope(
                &cwd,
                &path,
                offset_bytes,
                max_bytes,
                expected_etag.as_deref(),
                writable,
                scope,
            )?;
            Ok(RawFileReadResponse {
                resolved_path: local.resolved_path,
                content_kind: local.content_kind,
                mime_type: local.mime_type,
                content: local.content,
                size_bytes: local.size_bytes,
                truncated: local.truncated,
                etag: local.etag,
                mtime_unix_ms: local.mtime_unix_ms,
                writable: local.writable,
                line_ending: local.line_ending,
                offset_bytes: local.offset_bytes,
                next_offset_bytes: local.next_offset_bytes,
                etag_mismatch: local.etag_mismatch,
            })
        })
        .await
        .map_err(|_| "local file read task cancelled".to_string())?
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn read_workspace_file_on_host_options(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
        offset_bytes: Option<u64>,
        max_bytes: Option<u64>,
        expected_etag: Option<String>,
        prefix_highlight_only: bool,
    ) -> Result<WorkspaceFileView, String> {
        let (has_session, is_local) = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            (h.session.is_some(), h.is_local)
        };

        let trimmed_path = path.trim();
        let extra_local_roots = if is_local
            && (std::path::Path::new(trimmed_path).is_absolute()
                || trimmed_path.starts_with("~/")
                || trimmed_path.starts_with(r"~\"))
        {
            self.collect_registered_local_roots(host_id)
        } else {
            Vec::new()
        };
        let extra_local_temp_files = if is_local && std::path::Path::new(trimmed_path).is_absolute()
        {
            self.collect_authorized_local_temp_files(host_id, trimmed_path)
                .await
        } else {
            Vec::new()
        };

        if is_local {
            let local_raw = Self::read_local_raw_file(
                cwd.to_string(),
                path.to_string(),
                offset_bytes,
                max_bytes,
                expected_etag.clone(),
                has_session,
                OwnedLocalReadScope {
                    extra_allowed_roots: extra_local_roots.clone(),
                    extra_allowed_temp_files: extra_local_temp_files.clone(),
                },
            )
            .await;
            match local_raw {
                Ok(raw) => {
                    let (h, c, p) = (host_id.to_string(), cwd.to_string(), path.to_string());
                    return tokio::task::spawn_blocking(move || {
                        build_workspace_file_view(&h, &c, &p, raw, prefix_highlight_only)
                    })
                    .await
                    .map_err(|_| "file highlight task cancelled".to_string());
                }
                Err(err) if !has_session => return Err(err),
                Err(_) => {}
            }
        }

        let timeout_secs = if is_local { 8 } else { 45 };
        let (rpc_cwd, rpc_path, rpc_etag) =
            (cwd.to_string(), path.to_string(), expected_etag.clone());
        let raw_res: Result<RawFileReadResponse, String> = host_rpc!(
            self,
            host_id,
            timeout_secs,
            "read workspace file",
            |request_id| {
                WireMessage::ReadWorkspaceFile {
                    request_id,
                    cwd: rpc_cwd,
                    path: rpc_path,
                    max_bytes,
                    offset_bytes,
                    expected_etag: rpc_etag,
                }
            }
        );
        let raw = match raw_res {
            Ok(raw) => raw,
            Err(err) if is_local && err.contains("outside the workspace directory") => {
                Self::read_local_raw_file(
                    cwd.to_string(),
                    path.to_string(),
                    offset_bytes,
                    max_bytes,
                    expected_etag,
                    false,
                    OwnedLocalReadScope {
                        extra_allowed_roots: extra_local_roots,
                        extra_allowed_temp_files: extra_local_temp_files,
                    },
                )
                .await
                .map_err(|_| err)?
            }
            Err(err) if is_local && err.starts_with("Timed out") => {
                Self::read_local_raw_file(
                    cwd.to_string(),
                    path.to_string(),
                    offset_bytes,
                    max_bytes,
                    expected_etag,
                    false,
                    OwnedLocalReadScope {
                        extra_allowed_roots: extra_local_roots,
                        extra_allowed_temp_files: extra_local_temp_files,
                    },
                )
                .await?
            }
            Err(err) => return Err(err),
        };
        let (h, c, p) = (host_id.to_string(), cwd.to_string(), path.to_string());
        tokio::task::spawn_blocking(move || {
            build_workspace_file_view(&h, &c, &p, raw, prefix_highlight_only)
        })
        .await
        .map_err(|_| "file highlight task cancelled".to_string())
    }

    /// Fuzzy-search workspace code symbols on any connected local or remote Orbit host.
    pub async fn search_workspace_symbols_on_host(
        self: &Arc<Self>,
        req: crate::contract::SearchWorkspaceSymbolsRequest,
    ) -> Result<crate::contract::WorkspaceSymbolsView, String> {
        let (has_session, is_local) = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&req.host_id)
                .ok_or_else(|| format!("host `{}` not found", req.host_id))?;
            (h.session.is_some(), h.is_local)
        };
        if !has_session {
            return Ok(crate::contract::WorkspaceSymbolsView {
                host_id: req.host_id,
                cwd: req.cwd,
                symbols: Vec::new(),
                truncated: false,
            });
        }
        let limit = if req.limit == 0 {
            30
        } else {
            req.limit.min(100)
        };
        let timeout_secs = if is_local { 6 } else { 15 };
        let cwd_wire = req.cwd.clone();
        let query = req.query;
        let (symbols, truncated): (Vec<orbit_protocol::WorkspaceSymbolEntry>, bool) = host_rpc!(
            self,
            &req.host_id,
            timeout_secs,
            "search workspace symbols",
            |request_id| WireMessage::SearchWorkspaceSymbols {
                request_id,
                cwd: cwd_wire,
                query,
                limit,
            }
        )?;
        Ok(crate::contract::WorkspaceSymbolsView {
            host_id: req.host_id,
            cwd: req.cwd,
            symbols,
            truncated,
        })
    }

    define_host_rpcs! {
        pub async fn write_workspace_file_on_host(self: &Arc<Self>, req: WriteWorkspaceFileRequest) -> WorkspaceFileWriteResultView
            [&req.host_id, 20, "save file"] => |request_id| WireMessage::WriteWorkspaceFile {
                request_id, cwd: req.cwd, path: req.path, content: req.content, expected_etag: req.expected_etag, force: req.force,
            };
        pub async fn list_path_rules_on_host(self: &Arc<Self>, host_id: String, cwd: String) -> PathRulesSnapshotView
            [&host_id, 15, "list path rules"] => |request_id| WireMessage::ListPathRules { request_id, cwd };
        pub async fn upsert_path_rule_on_host(self: &Arc<Self>, req: UpsertPathRuleRequest) -> PathRulesSnapshotView
            [&req.host_id, 15, "save path rule"] => |request_id| WireMessage::UpsertPathRule(Box::new(orbit_protocol::UpsertPathRuleRequest {
                request_id, cwd: req.cwd, scope: req.scope, name: req.name, description: req.description,
                trigger_mode: req.trigger_mode, globs: req.globs, enabled: req.enabled,
                body: req.body, expected_etag: req.expected_etag,
            }));
        pub async fn delete_path_rule_on_host(self: &Arc<Self>, req: DeletePathRuleRequest) -> PathRulesSnapshotView
            [&req.host_id, 15, "delete path rule"] => |request_id| WireMessage::DeletePathRule { request_id, cwd: req.cwd, path: req.path };
        pub async fn match_path_rules_on_host(self: &Arc<Self>, req: MatchPathRulesRequest) -> MatchedPathRulesView
            [&req.host_id, 15, "match path rules"] => |request_id| WireMessage::MatchPathRules {
                request_id, cwd: req.cwd, active_paths: req.active_paths, manual_rule_names: req.manual_rule_names,
            };
        pub async fn list_lsp_servers_on_host(self: &Arc<Self>, host_id: &str, cwd: &str) -> Vec<LspServerStatus>
            [host_id, 20, "list LSP servers"] own(cwd) => |request_id| WireMessage::ListLspServers { request_id, cwd };
        pub async fn restart_lsp_server_on_host(self: &Arc<Self>, host_id: &str, cwd: &str, server_id: &str) -> Vec<LspServerStatus>
            [host_id, 20, "restart LSP server"] own(cwd, server_id) => |request_id| WireMessage::RestartLspServer { request_id, cwd, server_id };
        pub async fn lsp_query_symbols_on_host(self: &Arc<Self>, host_id: &str, cwd: &str, query: &str, path: Option<String>, limit: u32) -> Vec<LspSymbolInfo>
            [host_id, 20, "send LSP symbol query"] own(cwd, query) => |request_id| WireMessage::LspQuerySymbols { request_id, cwd, query, path, limit };
        pub async fn lsp_get_diagnostics_on_host(self: &Arc<Self>, host_id: &str, cwd: &str, path: Option<String>) -> Vec<LspDiagnostic>
            [host_id, 20, "send LSP diagnostics request"] own(cwd) => |request_id| WireMessage::LspGetDiagnostics { request_id, cwd, path };
        pub async fn lsp_goto_definition_on_host(self: &Arc<Self>, host_id: &str, cwd: &str, path: &str, line: u32, col: u32) -> Vec<LspLocation>
            [host_id, 20, "resolve LSP definition"] own(cwd, path) => |request_id| WireMessage::LspGotoDefinition { request_id, cwd, path, line, col };
        pub async fn lsp_hover_on_host(self: &Arc<Self>, host_id: &str, cwd: &str, path: &str, line: u32, col: u32, content: Option<String>) -> Option<LspHoverInfo>
            [host_id, 12, "send LSP hover request"] own(cwd, path) => |request_id| WireMessage::LspHover { request_id, cwd, path, line, col, content };
        #[allow(clippy::too_many_arguments)]
        pub async fn lsp_references_on_host(self: &Arc<Self>, host_id: &str, cwd: &str, path: &str, line: u32, col: u32, include_declaration: bool, content: Option<String>) -> Vec<LspReferenceLocation>
            [host_id, 20, "send LSP references request"] own(cwd, path) => |request_id| WireMessage::LspReferences { request_id, cwd, path, line, col, include_declaration, content };
        #[allow(clippy::too_many_arguments)]
        pub async fn lsp_completion_on_host(self: &Arc<Self>, host_id: &str, cwd: &str, path: &str, line: u32, col: u32, trigger_character: Option<String>, content: Option<String>) -> Vec<LspCompletionItem>
            [host_id, 12, "send LSP completion request"] own(cwd, path) => |request_id| WireMessage::LspCompletion { request_id, cwd, path, line, col, trigger_character, content };
        #[allow(clippy::too_many_arguments)]
        pub async fn lsp_code_action_on_host(self: &Arc<Self>, host_id: &str, cwd: &str, path: &str, line: u32, col: u32, end_line: u32, end_col: u32, diagnostics: Vec<LspDiagnostic>, content: Option<String>) -> Vec<LspCodeAction>
            [host_id, 15, "send LSP codeAction request"] own(cwd, path) => |request_id| WireMessage::LspCodeActionRequest { request_id, cwd, path, line, col, end_line, end_col, diagnostics, content };
        #[allow(clippy::too_many_arguments)]
        pub async fn lsp_rename_on_host(self: &Arc<Self>, host_id: &str, cwd: &str, path: &str, line: u32, col: u32, new_name: &str, content: Option<String>) -> LspWorkspaceEditResult
            [host_id, 20, "send LSP rename request"] own(cwd, path, new_name) => |request_id| WireMessage::LspRename { request_id, cwd, path, line, col, new_name, content };
        pub async fn lsp_apply_workspace_edit_on_host(self: &Arc<Self>, host_id: &str, cwd: &str, edit: LspWorkspaceEdit) -> LspWorkspaceEditResult
            [host_id, 20, "apply workspace edit"] own(cwd) => |request_id| WireMessage::LspApplyWorkspaceEdit { request_id, cwd, edit };
    }

    /// Open (or reuse) an automatic local loopback preview forwarder for a running workspace
    /// service on a remote connected Orbit host over the existing Noise_NK E2EE session.
    ///
    /// Local hosts return their direct local URL (`is_tunneled = false`). Remote hosts validate
    /// the strict workspace-service allowlist on the daemon before binding `127.0.0.1:0`.
    pub async fn open_remote_preview_tunnel(
        self: &Arc<Self>,
        host_id: &str,
        target_port: u16,
        proxy_host: Option<String>,
    ) -> Result<RemotePreviewTunnelView, String> {
        let host_id_owned = host_id.to_string();
        let norm_proxy_host = proxy_host
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.split(':').next().unwrap_or(s).trim().to_ascii_lowercase());

        // 1. Check local host fast-path and existing active listener cache.
        let (session, session_gen) = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id_owned)
                .ok_or_else(|| format!("host `{host_id_owned}` not found"))?;
            if h.is_local {
                let matched_proxy = h
                    .workspace_scripts
                    .values()
                    .flatten()
                    .find(|s| {
                        s.port == Some(target_port)
                            || (norm_proxy_host.is_some()
                                && s.proxy_url.as_deref().is_some_and(|u| {
                                    norm_proxy_host.as_deref().is_some_and(|ph| u.contains(ph))
                                }))
                    })
                    .and_then(|s| s.proxy_url.clone());
                let local_url =
                    matched_proxy.unwrap_or_else(|| format!("http://127.0.0.1:{target_port}"));
                return Ok(RemotePreviewTunnelView {
                    host_id: host_id_owned,
                    target_port,
                    proxy_host: norm_proxy_host,
                    local_port: target_port,
                    local_url,
                    is_tunneled: false,
                });
            }
            let key = (target_port, norm_proxy_host.clone());
            if let Some(existing) = h.active_preview_listeners.get(&key)
                && existing.session_gen == h.session_gen
                && !existing.task.is_finished()
            {
                return Ok(RemotePreviewTunnelView {
                    host_id: host_id_owned,
                    target_port: existing.target_port,
                    proxy_host: existing.proxy_host.clone(),
                    local_port: existing.local_port,
                    local_url: existing.local_url.clone(),
                    is_tunneled: true,
                });
            }
            let sess = h
                .session
                .clone()
                .ok_or_else(|| format!("host `{host_id_owned}` is currently offline"))?;
            (sess, h.session_gen)
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            // 2. Preflight-verify allowlist on remote daemon via PreviewTunnelOpen + immediate close.
            let probe_req_id = Uuid::new_v4();
            let probe_tunnel_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let reg_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id_owned) {
                    Some(h) if h.session.is_some() && h.session_gen == session_gen => {
                        h.pending_rpcs.insert_typed(probe_req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before opening preview tunnel".to_string()),
                    None => Some(format!("host `{host_id_owned}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = reg_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::PreviewTunnelOpen {
                    request_id: probe_req_id,
                    tunnel_id: probe_tunnel_id,
                    target_port,
                    proxy_host: norm_proxy_host.clone(),
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id_owned)
                {
                    h.pending_rpcs.remove(&probe_req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send PreviewTunnelOpen: {e}")));
                return;
            }
            let resolved_port = match await_preview_tunnel_open_ack(
                &core,
                &host_id_owned,
                &session,
                probe_req_id,
                probe_tunnel_id,
                ack_rx,
                PREVIEW_TUNNEL_OPEN_TIMEOUT,
            )
            .await
            {
                Ok(port) => {
                    let _ = session
                        .send_wire(WireMessage::PreviewTunnelClose {
                            tunnel_id: probe_tunnel_id,
                            reason: Some("preflight".to_string()),
                        })
                        .await;
                    port
                }
                Err(err) => {
                    let _ = res_tx.send(Err(err));
                    return;
                }
            };

            // 3. Bind ephemeral loopback-only listener and spawn E2EE stream multiplexer.
            let listener = match tokio::net::TcpListener::bind(("127.0.0.1", 0)).await {
                Ok(l) => l,
                Err(e) => {
                    let _ = res_tx.send(Err(format!(
                        "failed to bind local loopback preview listener: {e}"
                    )));
                    return;
                }
            };
            let local_port = match listener.local_addr() {
                Ok(addr) => addr.port(),
                Err(e) => {
                    let _ = res_tx.send(Err(format!(
                        "failed to read local preview listener port: {e}"
                    )));
                    return;
                }
            };
            let local_url = format!("http://127.0.0.1:{local_port}");

            let connections =
                Arc::new(std::sync::Mutex::new(PreviewListenerConnections::default()));
            let accept_core = Arc::clone(&core);
            let accept_host_id = host_id_owned.clone();
            let accept_session = session.clone();
            let accept_proxy_host = norm_proxy_host.clone();
            let accept_connections = Arc::clone(&connections);
            let accept_task = tokio::spawn(async move {
                loop {
                    let (stream, _) = match listener.accept().await {
                        Ok(pair) => pair,
                        Err(_) => break,
                    };
                    let _ = stream.set_nodelay(true);
                    let request_id = Uuid::new_v4();
                    let tunnel_id = Uuid::new_v4();

                    let conn_core = Arc::clone(&accept_core);
                    let conn_host_id = accept_host_id.clone();
                    let conn_session = accept_session.clone();
                    let conn_proxy_host = accept_proxy_host.clone();
                    let conn_tracker = Arc::clone(&accept_connections);
                    let conn_handle = tokio::spawn(async move {
                        pump_remote_preview_connection(
                            conn_core,
                            conn_host_id,
                            session_gen,
                            conn_session,
                            request_id,
                            tunnel_id,
                            resolved_port,
                            conn_proxy_host,
                            conn_tracker,
                            stream,
                        )
                        .await;
                    });
                    let abort_handle = conn_handle.abort_handle();
                    let closed_now = match accept_connections.lock() {
                        Ok(mut guard) => {
                            if guard.closed {
                                true
                            } else {
                                guard.conns.insert(
                                    tunnel_id,
                                    TrackedPreviewConnection {
                                        request_id,
                                        abort_handle: abort_handle.clone(),
                                    },
                                );
                                false
                            }
                        }
                        Err(_) => true,
                    };
                    if closed_now {
                        abort_handle.abort();
                        break;
                    }
                }
            });

            let view = RemotePreviewTunnelView {
                host_id: host_id_owned.clone(),
                target_port: resolved_port,
                proxy_host: norm_proxy_host.clone(),
                local_port,
                local_url: local_url.clone(),
                is_tunneled: true,
            };

            let runtime_handle = core.runtime.clone();
            if let Ok(mut guard) = core.hosts.write() {
                if let Some(h) = guard.get_mut(&host_id_owned)
                    && h.session_gen == session_gen
                {
                    let key = (target_port, norm_proxy_host.clone());
                    let new_listener = ActivePreviewListener {
                        session_gen,
                        target_port: resolved_port,
                        proxy_host: norm_proxy_host,
                        local_port,
                        local_url,
                        session: session.clone(),
                        runtime: runtime_handle,
                        connections,
                        task: accept_task.abort_handle(),
                    };
                    if let Some(prev) = h.active_preview_listeners.insert(key, new_listener) {
                        let closed = prev.shutdown_connections();
                        let mut closed_tids = Vec::with_capacity(closed.len());
                        for (req_id, tid) in closed {
                            h.pending_rpcs.remove(&req_id);
                            h.active_preview_tunnels.remove(&tid);
                            closed_tids.push(tid);
                        }
                        prev.notify_remote_close(closed_tids, "listener_replaced");
                    }
                    let _ = res_tx.send(Ok(view));
                } else {
                    accept_task.abort();
                    if let Ok(mut cg) = connections.lock() {
                        cg.closed = true;
                        for (_, entry) in cg.conns.drain() {
                            entry.abort_handle.abort();
                        }
                    }
                    let _ = res_tx.send(Err(
                        "Host session changed before preview tunnel became active".to_string(),
                    ));
                }
            } else {
                accept_task.abort();
                if let Ok(mut cg) = connections.lock() {
                    cg.closed = true;
                    for (_, entry) in cg.conns.drain() {
                        entry.abort_handle.abort();
                    }
                }
                let _ = res_tx.send(Err("host state lock poisoned".to_string()));
            }
        });
        res_rx
            .await
            .map_err(|_| "open_remote_preview_tunnel task cancelled".to_string())?
    }

    /// Close an active remote preview loopback listener for `(host_id, target_port, proxy_host)`.
    pub fn close_remote_preview_tunnel(
        &self,
        host_id: &str,
        target_port: u16,
        proxy_host: Option<String>,
    ) -> Result<bool, String> {
        let norm_proxy_host = proxy_host
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.split(':').next().unwrap_or(s).trim().to_ascii_lowercase());
        let mut guard = self
            .hosts
            .write()
            .map_err(|_| "host state lock poisoned".to_string())?;
        let Some(h) = guard.get_mut(host_id) else {
            return Ok(false);
        };
        let key = (target_port, norm_proxy_host);
        if let Some(removed) = h.active_preview_listeners.remove(&key) {
            let closed = removed.shutdown_connections();
            let mut closed_tids = Vec::with_capacity(closed.len());
            for (req_id, tid) in closed {
                h.pending_rpcs.remove(&req_id);
                h.active_preview_tunnels.remove(&tid);
                closed_tids.push(tid);
            }
            removed.notify_remote_close(closed_tids, "listener_closed");
            return Ok(true);
        }
        Ok(false)
    }

    define_host_rpcs! {
        pub async fn create_workspace_entry_on_host(self: &Arc<Self>, req: CreateWorkspaceEntryRequest) -> WorkspaceEntryMutationResultView
            [&req.host_id, 15, "create workspace entry"] => |request_id| WireMessage::CreateWorkspaceEntry {
                request_id, cwd: req.cwd, path: req.path, is_dir: req.is_dir, initial_content: req.initial_content,
            };
        pub async fn rename_workspace_entry_on_host(self: &Arc<Self>, req: RenameWorkspaceEntryRequest) -> WorkspaceEntryMutationResultView
            [&req.host_id, 15, "rename workspace entry"] => |request_id| WireMessage::RenameWorkspaceEntry {
                request_id, cwd: req.cwd, old_path: req.old_path, new_path: req.new_path,
            };
        pub async fn delete_workspace_entry_on_host(self: &Arc<Self>, req: DeleteWorkspaceEntryRequest) -> WorkspaceEntryMutationResultView
            [&req.host_id, 15, "delete workspace entry"] => |request_id| WireMessage::DeleteWorkspaceEntry {
                request_id, cwd: req.cwd, path: req.path,
            };
        pub async fn list_instruction_files_on_host(self: &Arc<Self>, req: ListInstructionFilesRequest) -> InstructionFilesSnapshotView
            [&req.host_id, 15, "list instruction files"] => |request_id| WireMessage::ListInstructionFiles { request_id, cwd: req.cwd };
        pub async fn read_instruction_file_on_host(self: &Arc<Self>, req: ReadInstructionFileRequest) -> InstructionFileContentView
            [&req.host_id, 15, "read instruction file"] => |request_id| WireMessage::ReadInstructionFile { request_id, cwd: req.cwd, path: req.path };
        pub async fn save_instruction_file_on_host(self: &Arc<Self>, req: SaveInstructionFileRequest) -> InstructionFileSavedView
            [&req.host_id, 20, "save instruction file"] => |request_id| WireMessage::SaveInstructionFile {
                request_id, cwd: req.cwd, path: req.path, content: req.content, expected_etag: req.expected_etag,
            };
    }

    define_blocking_rpcs! {
        pub fn preview_worktree_handoff_blocking(self: &Arc<Self>, req: PreviewWorktreeHandoffRequest) -> WorktreeHandoffPreview =>
            self.run_mobile_rpc(self.preview_worktree_handoff_on_host(req));
        pub fn execute_worktree_handoff_blocking(self: &Arc<Self>, req: ExecuteWorktreeHandoffRequest) -> WorktreeHandoffOutcome =>
            self.run_mobile_rpc(self.execute_worktree_handoff_on_host(req));
        pub fn read_workspace_file_blocking(self: &Arc<Self>, host_id: &str, cwd: &str, path: &str) -> WorkspaceFileView =>
            self.run_mobile_rpc(self.read_workspace_file_on_host(host_id, cwd, path));
        pub fn read_workspace_file_prefix_blocking(self: &Arc<Self>, host_id: &str, cwd: &str, path: &str) -> WorkspaceFileView =>
            self.run_mobile_rpc(self.read_workspace_file_on_host_prefix(host_id, cwd, path));
        pub fn read_workspace_file_request_blocking(self: &Arc<Self>, req: crate::contract::ReadWorkspaceFileRequest) -> WorkspaceFileView =>
            self.run_mobile_rpc(self.read_workspace_file_request_on_host(req, true));
        pub fn search_workspace_symbols_blocking(self: &Arc<Self>, req: crate::contract::SearchWorkspaceSymbolsRequest) -> crate::contract::WorkspaceSymbolsView =>
            self.run_mobile_rpc(self.search_workspace_symbols_on_host(req));
        pub fn write_workspace_file_blocking(self: &Arc<Self>, req: WriteWorkspaceFileRequest) -> WorkspaceFileWriteResultView =>
            self.run_mobile_rpc(self.write_workspace_file_on_host(req));
        pub fn create_workspace_entry_blocking(self: &Arc<Self>, req: CreateWorkspaceEntryRequest) -> WorkspaceEntryMutationResultView =>
            self.run_mobile_rpc(self.create_workspace_entry_on_host(req));
        pub fn rename_workspace_entry_blocking(self: &Arc<Self>, req: RenameWorkspaceEntryRequest) -> WorkspaceEntryMutationResultView =>
            self.run_mobile_rpc(self.rename_workspace_entry_on_host(req));
        pub fn delete_workspace_entry_blocking(self: &Arc<Self>, req: DeleteWorkspaceEntryRequest) -> WorkspaceEntryMutationResultView =>
            self.run_mobile_rpc(self.delete_workspace_entry_on_host(req));
        pub fn list_instruction_files_blocking(self: &Arc<Self>, req: ListInstructionFilesRequest) -> InstructionFilesSnapshotView =>
            self.run_mobile_rpc(self.list_instruction_files_on_host(req));
        pub fn read_instruction_file_blocking(self: &Arc<Self>, req: ReadInstructionFileRequest) -> InstructionFileContentView =>
            self.run_mobile_rpc(self.read_instruction_file_on_host(req));
        pub fn save_instruction_file_blocking(self: &Arc<Self>, req: SaveInstructionFileRequest) -> InstructionFileSavedView =>
            self.run_mobile_rpc(self.save_instruction_file_on_host(req));
    }

    /// Instant (<1 ms) loopback HTTP/1.1 Range URL for zero-Base64 multimodal viewing &
    /// progressive video/audio streaming across Desktop, iOS, Android, and HarmonyOS.
    pub fn resolve_media_url(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
    ) -> Result<MediaUrlView, String> {
        self.media_server
            .resolve_media_url(self, &self.runtime, host_id, cwd, path)
    }

    /// Stream a local, remote (via pipelined `ReadMediaRange` / `ReadWorkspaceFile`), `data:`, or
    /// external `http(s)://` media/workspace file directly to `dest_path` on the current machine.
    pub async fn download_media_to_local_path_async(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
        dest_path: &std::path::Path,
    ) -> Result<u64, String> {
        self.media_server
            .download_media_to_local_file(self, host_id, cwd, path, dest_path)
            .await
    }

    pub(crate) fn is_host_local(&self, host_id: &str) -> bool {
        self.hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id).map(|h| h.is_local))
            .unwrap_or(false)
    }

    pub(crate) fn connected_session_for_host(&self, host_id: &str) -> Option<HostSessionHandle> {
        self.hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id).and_then(|h| h.session.clone()))
    }

    pub(crate) async fn read_workspace_file_request_async(
        self: &Arc<Self>,
        req: crate::contract::ReadWorkspaceFileRequest,
    ) -> Result<WorkspaceFileView, String> {
        self.read_workspace_file_request_on_host(req, true).await
    }

    pub(crate) async fn resolve_local_media_file_async(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
    ) -> Result<crate::desktop_ops::LocalMediaFileResolved, String> {
        let trimmed_path = path.trim();
        let extra_local_roots = if std::path::Path::new(trimmed_path).is_absolute()
            || trimmed_path.starts_with("~/")
            || trimmed_path.starts_with(r"~\")
        {
            self.collect_registered_local_roots(host_id)
        } else {
            Vec::new()
        };
        let extra_local_temp_files = if std::path::Path::new(trimmed_path).is_absolute() {
            self.collect_authorized_local_temp_files(host_id, trimmed_path)
                .await
        } else {
            Vec::new()
        };
        let cwd_owned = cwd.to_string();
        let path_owned = path.to_string();
        tokio::task::spawn_blocking(move || {
            crate::desktop_ops::resolve_local_media_file_with_scope(
                &cwd_owned,
                &path_owned,
                crate::desktop_ops::LocalFileReadScope {
                    extra_allowed_roots: &extra_local_roots,
                    extra_allowed_temp_files: &extra_local_temp_files,
                },
            )
        })
        .await
        .map_err(|_| "local media resolve task cancelled".to_string())?
    }
}
