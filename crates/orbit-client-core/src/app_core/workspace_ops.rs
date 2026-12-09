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
        let request_id = Uuid::new_v4();
        let WireMessage::DirectoryEntriesResponse {
            current_path,
            parent_path,
            entries,
            ..
        } = self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::ListDirectory { request_id, path },
                Duration::from_secs(15),
                move |m| matches!(m, WireMessage::DirectoryEntriesResponse { request_id: rid, .. } if *rid == request_id),
            )
            .await?
        else {
            return Err("unexpected daemon reply for list_directory".into());
        };
        let view = DirectoryListingView {
            current_path,
            parent_path,
            entries,
        };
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
        let request_id = Uuid::new_v4();
        let reply = self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::UpdateWorkspaceBoard {
                    request_id,
                    workspace_id: workspace_id.to_string(),
                    content,
                    section,
                    updated_by,
                    expected_revision,
                },
                Duration::from_secs(20),
                move |m| {
                    matches!(
                        m,
                        WireMessage::WorkspaceBoardSnapshot { request_id: rid, .. }
                            if *rid == request_id
                    )
                },
            )
            .await?;
        match reply {
            WireMessage::WorkspaceBoardSnapshot {
                board, conflict, ..
            } => {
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
                self.emit(|revision| CoreNotification::FleetChanged { revision });
                self.emit(|revision| CoreNotification::HostChanged {
                    revision,
                    host_id: host_id.to_string(),
                });
                Ok(crate::contract::WorkspaceBoardUpdateOutcome {
                    ok: !conflict,
                    conflict,
                    board,
                })
            }
            _ => Err("unexpected daemon reply for update_workspace_board_cas".into()),
        }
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
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::ArchiveWorkspace {
                    request_id,
                    workspace_id: workspace_id.to_string(),
                    keep_agents_unclassified,
                },
                Duration::from_secs(30),
                move |m| matches!(m, WireMessage::Ack { request_id: rid } if *rid == request_id),
            )
            .await?
        {
            WireMessage::Ack { .. } => {
                self.emit(|revision| CoreNotification::FleetChanged { revision });
                self.emit(|revision| CoreNotification::HostChanged {
                    revision,
                    host_id: host_id.to_string(),
                });
                Ok(())
            }
            _ => Err("unexpected daemon reply for archive_workspace".into()),
        }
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
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::UnarchiveWorkspace {
                    request_id,
                    workspace_id: workspace_id.to_string(),
                },
                Duration::from_secs(30),
                move |m| matches!(m, WireMessage::Ack { request_id: rid } if *rid == request_id),
            )
            .await?
        {
            WireMessage::Ack { .. } => {
                if let Ok(mut guard) = self.hosts.write()
                    && let Some(h) = guard.get_mut(host_id)
                    && let Some(ws) = h
                        .workspaces
                        .iter_mut()
                        .find(|w| w.workspace_id == workspace_id)
                {
                    ws.archived_at = None;
                }
                self.emit(|revision| CoreNotification::FleetChanged { revision });
                self.emit(|revision| CoreNotification::HostChanged {
                    revision,
                    host_id: host_id.to_string(),
                });
                Ok(())
            }
            _ => Err("unexpected daemon reply for unarchive_workspace".into()),
        }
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
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::RenameWorkspace {
                    request_id,
                    workspace_id: workspace_id.to_string(),
                    title: trimmed.to_string(),
                },
                Duration::from_secs(30),
                move |m| matches!(m, WireMessage::Ack { request_id: rid } if *rid == request_id),
            )
            .await?
        {
            WireMessage::Ack { .. } => {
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
                self.emit(|revision| CoreNotification::FleetChanged { revision });
                self.emit(|revision| CoreNotification::HostChanged {
                    revision,
                    host_id: host_id.to_string(),
                });
                Ok(())
            }
            _ => Err("unexpected daemon reply for rename_workspace".into()),
        }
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
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            guard
                .get(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?
                .session
                .clone()
        };
        let Some(session) = session else {
            return Ok(self.cached_artifacts(
                host_id,
                workspace_id.as_deref(),
                agent_id.as_deref(),
            ));
        };

        let unfiltered = workspace_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .is_none()
            && agent_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .is_none();
        let core = Arc::clone(self);
        let owned_host = host_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let reg_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host) {
                    Some(h) if h.session.is_some() => {
                        h.pending_artifact_lists
                            .insert(req_id, (unfiltered, ack_tx));
                        None
                    }
                    Some(_) => Some("Host disconnected".to_string()),
                    None => Some(format!("host `{owned_host}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = reg_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::ListArtifacts {
                    request_id: req_id,
                    workspace_id,
                    agent_id,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host)
                {
                    h.pending_artifact_lists.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send ListArtifacts: {e}")));
                return;
            }
            let outcome = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(Ok(list))) => Ok(list),
                Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                Ok(Err(_)) => Err("Host disconnected while listing artifacts".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host)
                    {
                        h.pending_artifact_lists.remove(&req_id);
                    }
                    Err("Timed out waiting for artifacts snapshot".to_string())
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "list_artifacts task cancelled".to_string())?
    }

    pub fn list_artifacts_blocking(
        self: &Arc<Self>,
        host_id: &str,
        workspace_id: Option<String>,
        agent_id: Option<String>,
    ) -> Result<Vec<ArtifactSummary>, String> {
        let core = Arc::clone(self);
        let host = host_id.to_string();
        self.runtime.block_on(async move {
            core.list_artifacts_async(&host, workspace_id, agent_id)
                .await
        })
    }

    pub async fn get_artifact_async(
        self: &Arc<Self>,
        host_id: &str,
        artifact_id: &str,
        version: Option<u32>,
    ) -> Result<ArtifactDetail, String> {
        let owned_id = artifact_id.to_string();
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::GetArtifact {
                request_id: req_id,
                artifact_id: owned_id,
                version,
            },
            "send GetArtifact",
            Duration::from_secs(15),
        )
        .await
    }

    pub fn get_artifact_blocking(
        self: &Arc<Self>,
        host_id: &str,
        artifact_id: &str,
        version: Option<u32>,
    ) -> Result<ArtifactDetail, String> {
        let core = Arc::clone(self);
        let host = host_id.to_string();
        let aid = artifact_id.to_string();
        self.runtime
            .block_on(async move { core.get_artifact_async(&host, &aid, version).await })
    }

    pub async fn upsert_artifact_async(
        self: &Arc<Self>,
        req: UpsertArtifactRequest,
    ) -> Result<ArtifactSummary, String> {
        let rpc_host_id = req.host_id;
        self.send_rpc(
            &rpc_host_id,
            move |req_id| {
                WireMessage::UpsertArtifact(Box::new(orbit_protocol::UpsertArtifactRequest {
                    request_id: req_id,
                    artifact_id: req.artifact_id,
                    workspace_id: req.workspace_id,
                    agent_id: req.agent_id,
                    title: req.title,
                    kind: req.kind,
                    language: req.language,
                    mime_type: req.mime_type,
                    resource_uri: req.resource_uri,
                    mcp_server_name: req.mcp_server_name,
                    content: req.content,
                    summary_note: req.summary_note,
                }))
            },
            "send UpsertArtifact",
            Duration::from_secs(60),
        )
        .await
    }

    pub fn upsert_artifact_blocking(
        self: &Arc<Self>,
        req: UpsertArtifactRequest,
    ) -> Result<ArtifactSummary, String> {
        let core = Arc::clone(self);
        self.runtime
            .block_on(async move { core.upsert_artifact_async(req).await })
    }

    /// Read a SEP-1865 `ui://` resource strictly bound to `artifact_id` (and optional `artifact_version`)
    /// resolved inside that artifact's persisted workspace on `host_id`.
    pub async fn read_mcp_resource_async(
        self: &Arc<Self>,
        host_id: &str,
        artifact_id: &str,
        artifact_version: Option<u32>,
        uri: &str,
    ) -> Result<McpResourceContent, String> {
        let owned_artifact = artifact_id.to_string();
        let owned_uri = uri.to_string();
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::ReadMcpResource {
                request_id: req_id,
                artifact_id: owned_artifact,
                artifact_version,
                uri: owned_uri,
            },
            "send ReadMcpResource",
            Duration::from_secs(15),
        )
        .await
    }

    /// Invoke a tool strictly scoped to the owning external MCP server and persisted workspace of
    /// `artifact_id` (and optional `artifact_version`).
    pub async fn call_artifact_mcp_tool_async(
        self: &Arc<Self>,
        host_id: &str,
        artifact_id: &str,
        artifact_version: Option<u32>,
        tool_name: &str,
        arguments: serde_json::Value,
    ) -> Result<McpToolCallOutcome, String> {
        let owned_artifact = artifact_id.to_string();
        let owned_tool = tool_name.to_string();
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::CallArtifactMcpTool {
                request_id: req_id,
                artifact_id: owned_artifact,
                artifact_version,
                tool_name: owned_tool,
                arguments,
            },
            "send CallArtifactMcpTool",
            Duration::from_secs(60),
        )
        .await
    }

    pub async fn delete_artifact_async(
        self: &Arc<Self>,
        host_id: &str,
        artifact_id: &str,
    ) -> Result<String, String> {
        let owned_id = artifact_id.to_string();
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::DeleteArtifact {
                request_id: req_id,
                artifact_id: owned_id,
            },
            "send DeleteArtifact",
            Duration::from_secs(15),
        )
        .await
    }

    pub fn delete_artifact_blocking(
        self: &Arc<Self>,
        host_id: &str,
        artifact_id: &str,
    ) -> Result<String, String> {
        let core = Arc::clone(self);
        let host = host_id.to_string();
        let aid = artifact_id.to_string();
        self.runtime
            .block_on(async move { core.delete_artifact_async(&host, &aid).await })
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
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            guard
                .get(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?
                .session
                .clone()
        };
        let Some(session) = session else {
            return Err("Host is disconnected".into());
        };

        let core = Arc::clone(self);
        let owned_host = host_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let reg_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected".to_string()),
                    None => Some(format!("host `{owned_host}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = reg_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session.send_wire(make_msg(req_id)).await {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send ACP RPC: {e}")));
                return;
            }
            let outcome =
                match tokio::time::timeout(Duration::from_secs(timeout_secs), ack_rx).await {
                    Ok(Ok(Ok(view))) => Ok(view),
                    Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                    Ok(Err(_)) => Err("Host disconnected while updating ACP registry".to_string()),
                    Err(_) => {
                        if let Ok(mut guard) = core.hosts.write()
                            && let Some(h) = guard.get_mut(&owned_host)
                        {
                            h.pending_rpcs.remove(&req_id);
                        }
                        Err("Timed out waiting for daemon ACP registry response".to_string())
                    }
                };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "ACP registry task cancelled".to_string())?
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

    pub fn upsert_custom_acp_agent_blocking(
        self: &Arc<Self>,
        host_id: &str,
        spec: AcpAgentSpec,
    ) -> Result<Vec<AcpAgentAvailability>, String> {
        self.runtime
            .block_on(self.upsert_custom_acp_agent_async(host_id, spec))
    }

    pub async fn delete_custom_acp_agent_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
    ) -> Result<Vec<AcpAgentAvailability>, String> {
        let owned_id = agent_id.to_string();
        self.send_acp_snapshot_rpc(
            host_id,
            move |request_id| WireMessage::DeleteCustomAcpAgent {
                request_id,
                agent_id: owned_id,
            },
            10,
        )
        .await
        .map(|v| v.agents)
    }

    pub fn delete_custom_acp_agent_blocking(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
    ) -> Result<Vec<AcpAgentAvailability>, String> {
        self.runtime
            .block_on(self.delete_custom_acp_agent_async(host_id, agent_id))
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

    pub fn refresh_acp_registry_blocking(
        self: &Arc<Self>,
        host_id: &str,
        registry_url: Option<String>,
    ) -> Result<crate::contract::AcpRegistryRefreshView, String> {
        self.runtime
            .block_on(self.refresh_acp_registry_async(host_id, registry_url))
    }

    pub async fn test_acp_agent_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        cwd: Option<String>,
    ) -> Result<AcpProbeResult, String> {
        let owned_id = agent_id.to_string();
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::TestAcpAgent {
                request_id: req_id,
                agent_id: owned_id,
                cwd,
            },
            "send TestAcpAgent",
            Duration::from_secs(15),
        )
        .await
    }

    pub fn test_acp_agent_blocking(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        cwd: Option<String>,
    ) -> Result<AcpProbeResult, String> {
        self.runtime
            .block_on(self.test_acp_agent_async(host_id, agent_id, cwd))
    }

    // --- External MCP Server Manager (stdio + Streamable HTTP/SSE + live probe) ---

    pub(super) async fn send_external_mcp_snapshot_rpc(
        self: &Arc<Self>,
        host_id: &str,
        make_msg: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
        timeout_secs: u64,
    ) -> Result<Vec<ExternalMcpServerRecord>, String> {
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            guard
                .get(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?
                .session
                .clone()
        };
        let Some(session) = session else {
            return Err("Host is disconnected".into());
        };

        let core = Arc::clone(self);
        let owned_host = host_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let reg_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected".to_string()),
                    None => Some(format!("host `{owned_host}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = reg_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session.send_wire(make_msg(req_id)).await {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send MCP server RPC: {e}")));
                return;
            }
            let outcome =
                match tokio::time::timeout(Duration::from_secs(timeout_secs), ack_rx).await {
                    Ok(Ok(Ok(servers))) => Ok(servers),
                    Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                    Ok(Err(_)) => Err("Host disconnected while updating MCP servers".to_string()),
                    Err(_) => {
                        if let Ok(mut guard) = core.hosts.write()
                            && let Some(h) = guard.get_mut(&owned_host)
                        {
                            h.pending_rpcs.remove(&req_id);
                        }
                        Err("Timed out waiting for daemon MCP servers response".to_string())
                    }
                };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "External MCP server task cancelled".to_string())?
    }

    pub async fn list_external_mcp_servers_async(
        self: &Arc<Self>,
        host_id: &str,
        cwd: Option<String>,
    ) -> Result<Vec<ExternalMcpServerRecord>, String> {
        self.send_external_mcp_snapshot_rpc(
            host_id,
            move |request_id| WireMessage::ListExternalMcpServers { request_id, cwd },
            10,
        )
        .await
    }

    pub async fn upsert_external_mcp_server_async(
        self: &Arc<Self>,
        req: UpsertExternalMcpServerRequest,
    ) -> Result<Vec<ExternalMcpServerRecord>, String> {
        let host_id = req.host_id.clone();
        self.send_external_mcp_snapshot_rpc(
            &host_id,
            move |request_id| WireMessage::UpsertExternalMcpServer {
                request_id,
                scope: req.scope,
                cwd: req.cwd,
                name: req.name,
                transport: Box::new(req.transport),
                env: req.env,
                headers: req.headers,
                keep_existing_secrets: req.keep_existing_secrets,
                enabled: req.enabled,
                create_only: req.create_only,
            },
            10,
        )
        .await
    }

    pub async fn toggle_external_mcp_server_async(
        self: &Arc<Self>,
        host_id: &str,
        server_id: &str,
        enabled: bool,
        cwd: Option<String>,
    ) -> Result<Vec<ExternalMcpServerRecord>, String> {
        let owned_id = server_id.to_string();
        self.send_external_mcp_snapshot_rpc(
            host_id,
            move |request_id| WireMessage::ToggleExternalMcpServer {
                request_id,
                server_id: owned_id,
                enabled,
                cwd,
            },
            10,
        )
        .await
    }

    pub async fn delete_external_mcp_server_async(
        self: &Arc<Self>,
        host_id: &str,
        server_id: &str,
        cwd: Option<String>,
    ) -> Result<Vec<ExternalMcpServerRecord>, String> {
        let owned_id = server_id.to_string();
        self.send_external_mcp_snapshot_rpc(
            host_id,
            move |request_id| WireMessage::DeleteExternalMcpServer {
                request_id,
                server_id: owned_id,
                cwd,
            },
            10,
        )
        .await
    }

    pub async fn probe_external_mcp_server_async(
        self: &Arc<Self>,
        host_id: &str,
        server_id: &str,
        cwd: Option<String>,
    ) -> Result<McpProbeResult, String> {
        let owned_id = server_id.to_string();
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::ProbeExternalMcpServer {
                request_id: req_id,
                server_id: owned_id,
                cwd,
            },
            "send ProbeExternalMcpServer",
            Duration::from_secs(12),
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
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };
        let Some(session) = session else {
            return Err("Host is disconnected; reconnect to manage skills".to_string());
        };

        let core = Arc::clone(self);
        let owned_host = host_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let reg_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host) {
                    Some(h) if h.session.is_some() => {
                        h.active_managed_skills_cwd = normalized_cwd.clone();
                        h.pending_managed_skills_lists
                            .insert(req_id, (normalized_cwd.clone(), ack_tx));
                        None
                    }
                    Some(_) => Some("Host disconnected".to_string()),
                    None => Some(format!("host `{owned_host}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = reg_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session.send_wire(build_wire(req_id, normalized_cwd)).await {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host)
                {
                    h.pending_managed_skills_lists.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send skills RPC: {e}")));
                return;
            }
            let outcome = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(Ok(skills))) => Ok(skills),
                Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                Ok(Err(_)) => Err("Host disconnected while updating skills".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host)
                    {
                        h.pending_managed_skills_lists.remove(&req_id);
                    }
                    Err("Timed out waiting for managed skills snapshot".to_string())
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "managed skills request cancelled".to_string())?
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
        let normalized_cwd = Self::normalize_managed_skills_cwd(cwd.as_deref());
        let owned_skill_id = skill_id.to_string();
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::ReadManagedSkill {
                request_id: req_id,
                skill_id: owned_skill_id,
                cwd: normalized_cwd,
            },
            "send ReadManagedSkill",
            Duration::from_secs(15),
        )
        .await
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
        let owned_skill_id = skill_id.to_string();
        self.request_managed_skills_snapshot(host_id, cwd, move |request_id, cwd| {
            WireMessage::ToggleManagedSkill {
                request_id,
                skill_id: owned_skill_id,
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
        let owned_skill_id = skill_id.to_string();
        self.request_managed_skills_snapshot(host_id, cwd, move |request_id, cwd| {
            WireMessage::DeleteManagedSkill {
                request_id,
                skill_id: owned_skill_id,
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
        let (session, is_local) = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            (h.session.clone(), h.is_local)
        };

        // Fast path for the local host: read directly from disk (with identical canonicalized
        // workspace & managed-root containment) to avoid WebSocket + Noise_NK + Zstd round-trips
        // and outside-cwd daemon rejection retries when clicking file/artifact links in chat.
        // Only advertise `writable: true` when a live local daemon session is connected to save edits.
        if is_local {
            let owned_host = host_id.to_string();
            let owned_cwd = cwd.to_string();
            let owned_path = path.to_string();
            let owned_expected_etag = expected_etag.clone();
            let has_session = session.is_some();
            let local_res = tokio::task::spawn_blocking(move || {
                let raw = crate::desktop_ops::read_local_workspace_file_chunk_with_writable(
                    &owned_cwd,
                    &owned_path,
                    offset_bytes,
                    max_bytes,
                    owned_expected_etag.as_deref(),
                    has_session,
                )?;
                Ok::<WorkspaceFileView, String>(build_workspace_file_view(
                    &owned_host,
                    &owned_cwd,
                    &owned_path,
                    RawFileReadResponse {
                        resolved_path: raw.resolved_path,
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
                    },
                    prefix_highlight_only,
                ))
            })
            .await
            .map_err(|_| "local file read task cancelled".to_string())?;

            match local_res {
                Ok(view) => return Ok(view),
                Err(err) if !has_session => return Err(err),
                Err(_) => {
                    // Fall through to connected daemon RPC (e.g. for custom daemon-side attachment roots)
                }
            }
        }

        let Some(session) = session else {
            return Err("Remote host is disconnected; reconnect to open files".into());
        };

        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_cwd = cwd.to_string();
        let owned_path = path.to_string();
        let owned_expected_etag = expected_etag;
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some("Host disconnected before reading file".to_string()),
                        None => Some(format!("host `{owned_host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            let send_res = session
                .send_wire(WireMessage::ReadWorkspaceFile {
                    request_id: req_id,
                    cwd: owned_cwd.clone(),
                    path: owned_path.clone(),
                    max_bytes,
                    offset_bytes,
                    expected_etag: owned_expected_etag.clone(),
                })
                .await;

            if let Err(e) = send_res {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to request file read: {e}")));
                return;
            }

            // Generous timeout on remote hosts for up to 25 MiB multimodal media previews
            let timeout_secs = if is_local { 8 } else { 45 };
            let raw_res = match tokio::time::timeout(Duration::from_secs(timeout_secs), ack_rx).await
            {
                Ok(Ok(Ok(raw))) => Ok(raw),
                Ok(Ok(Err(rpc_err))) => {
                    if is_local && rpc_err.contains("outside the workspace directory") {
                        let fallback_cwd = owned_cwd.clone();
                        let fallback_path = owned_path.clone();
                        let fallback_etag = owned_expected_etag.clone();
                        match tokio::task::spawn_blocking(move || {
                            crate::desktop_ops::read_local_workspace_file_chunk_with_writable(
                                &fallback_cwd,
                                &fallback_path,
                                offset_bytes,
                                max_bytes,
                                fallback_etag.as_deref(),
                                false,
                            )
                        })
                        .await
                        {
                            Ok(Ok(local)) => Ok(RawFileReadResponse {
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
                            }),
                            _ => Err(rpc_err),
                        }
                    } else {
                        Err(rpc_err)
                    }
                }
                Ok(Err(_)) => Err("Host disconnected while reading file".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    if is_local {
                        let fallback_cwd = owned_cwd.clone();
                        let fallback_path = owned_path.clone();
                        let fallback_etag = owned_expected_etag.clone();
                        match tokio::task::spawn_blocking(move || {
                            crate::desktop_ops::read_local_workspace_file_chunk_with_writable(
                                &fallback_cwd,
                                &fallback_path,
                                offset_bytes,
                                max_bytes,
                                fallback_etag.as_deref(),
                                false,
                            )
                        })
                        .await
                        {
                            Ok(Ok(local)) => Ok(RawFileReadResponse {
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
                            }),
                            Ok(Err(e)) => Err(e),
                            Err(_) => Err("local file read task cancelled".to_string()),
                        }
                    } else {
                        Err(
                            "Timed out waiting for remote daemon to read file (ensure remote orbit daemon is up to date)"
                                .to_string(),
                        )
                    }
                }
            };

            let final_view = match raw_res {
                Ok(raw) => tokio::task::spawn_blocking(move || {
                    build_workspace_file_view(
                        &owned_host_id,
                        &owned_cwd,
                        &owned_path,
                        raw,
                        prefix_highlight_only,
                    )
                })
                .await
                .map_err(|_| "file highlight task cancelled".to_string()),
                Err(e) => Err(e),
            };
            let _ = res_tx.send(final_view);
        });

        res_rx
            .await
            .map_err(|_| "file read task cancelled".to_string())?
    }

    /// Fuzzy-search workspace code symbols on any connected local or remote Orbit host.
    pub async fn search_workspace_symbols_on_host(
        self: &Arc<Self>,
        req: crate::contract::SearchWorkspaceSymbolsRequest,
    ) -> Result<crate::contract::WorkspaceSymbolsView, String> {
        let (session, is_local) = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&req.host_id)
                .ok_or_else(|| format!("host `{}` not found", req.host_id))?;
            (h.session.clone(), h.is_local)
        };

        let Some(session) = session else {
            return Ok(crate::contract::WorkspaceSymbolsView {
                host_id: req.host_id,
                cwd: req.cwd,
                symbols: Vec::new(),
                truncated: false,
            });
        };

        let core = Arc::clone(self);
        let owned_host_id = req.host_id.clone();
        let owned_cwd = req.cwd.clone();
        let owned_query = req.query.clone();
        let limit = if req.limit == 0 {
            30
        } else {
            req.limit.min(100)
        };
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some("Host disconnected before searching symbols".to_string()),
                        None => Some(format!("host `{owned_host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            let send_res = session
                .send_wire(WireMessage::SearchWorkspaceSymbols {
                    request_id: req_id,
                    cwd: owned_cwd.clone(),
                    query: owned_query,
                    limit,
                })
                .await;

            if let Err(e) = send_res {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to request symbol search: {e}")));
                return;
            }

            let timeout_secs = if is_local { 6 } else { 15 };
            let outcome =
                match tokio::time::timeout(Duration::from_secs(timeout_secs), ack_rx).await {
                    Ok(Ok(Ok((symbols, truncated)))) => Ok(crate::contract::WorkspaceSymbolsView {
                        host_id: owned_host_id,
                        cwd: owned_cwd,
                        symbols,
                        truncated,
                    }),
                    Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                    Ok(Err(_)) => Err("Host disconnected while searching symbols".to_string()),
                    Err(_) => {
                        if let Ok(mut guard) = core.hosts.write()
                            && let Some(h) = guard.get_mut(&owned_host_id)
                        {
                            h.pending_rpcs.remove(&req_id);
                        }
                        Err("Timed out waiting for workspace symbol search".to_string())
                    }
                };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "symbol search task cancelled".to_string())?
    }

    /// Atomically write UTF-8 content to a workspace file on any connected host with optimistic concurrency.
    pub async fn write_workspace_file_on_host(
        self: &Arc<Self>,
        req: WriteWorkspaceFileRequest,
    ) -> Result<WorkspaceFileWriteResultView, String> {
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&req.host_id)
                .ok_or_else(|| format!("host `{}` not found", req.host_id))?;
            h.session.clone()
        };

        let Some(session) = session else {
            return Err("Host is disconnected; reconnect to save files".into());
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&req.host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some("Host disconnected before saving file".to_string()),
                        None => Some(format!("host `{}` removed", req.host_id)),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            let send_res = session
                .send_wire(WireMessage::WriteWorkspaceFile {
                    request_id: req_id,
                    cwd: req.cwd,
                    path: req.path,
                    content: req.content,
                    expected_etag: req.expected_etag,
                    force: req.force,
                })
                .await;

            if let Err(e) = send_res {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&req.host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send file write: {e}")));
                return;
            }

            let out = match tokio::time::timeout(Duration::from_secs(20), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while saving file".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&req.host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err(
                        "Timed out waiting for daemon to save file (ensure orbit daemon is up to date)"
                            .to_string(),
                    )
                }
            };
            let _ = res_tx.send(out);
        });

        res_rx
            .await
            .map_err(|_| "file write task cancelled".to_string())?
    }

    pub(super) async fn dispatch_path_rules_snapshot_on_host(
        self: &Arc<Self>,
        host_id: String,
        build_wire: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
        op_label: &'static str,
    ) -> Result<PathRulesSnapshotView, String> {
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };

        let Some(session) = session else {
            return Err(format!("Host is disconnected; reconnect to {op_label}"));
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some(format!("Host disconnected before {op_label}")),
                        None => Some(format!("host `{host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            if let Err(e) = session.send_wire(build_wire(req_id)).await {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to {op_label}: {e}")));
                return;
            }

            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err(format!("Host disconnected while trying to {op_label}")),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err(format!(
                        "Timed out waiting for daemon to {op_label} (ensure orbit daemon is up to date)"
                    ))
                }
            };
            let _ = res_tx.send(out);
        });

        res_rx
            .await
            .map_err(|_| format!("{op_label} task cancelled"))?
    }

    pub async fn list_path_rules_on_host(
        self: &Arc<Self>,
        host_id: String,
        cwd: String,
    ) -> Result<PathRulesSnapshotView, String> {
        self.dispatch_path_rules_snapshot_on_host(
            host_id,
            move |request_id| WireMessage::ListPathRules { request_id, cwd },
            "list path rules",
        )
        .await
    }

    pub async fn upsert_path_rule_on_host(
        self: &Arc<Self>,
        req: UpsertPathRuleRequest,
    ) -> Result<PathRulesSnapshotView, String> {
        self.dispatch_path_rules_snapshot_on_host(
            req.host_id,
            move |request_id| {
                WireMessage::UpsertPathRule(Box::new(orbit_protocol::UpsertPathRuleRequest {
                    request_id,
                    cwd: req.cwd,
                    scope: req.scope,
                    name: req.name,
                    description: req.description,
                    trigger_mode: req.trigger_mode,
                    globs: req.globs,
                    enabled: req.enabled,
                    body: req.body,
                    expected_etag: req.expected_etag,
                }))
            },
            "save path rule",
        )
        .await
    }

    pub async fn delete_path_rule_on_host(
        self: &Arc<Self>,
        req: DeletePathRuleRequest,
    ) -> Result<PathRulesSnapshotView, String> {
        self.dispatch_path_rules_snapshot_on_host(
            req.host_id,
            move |request_id| WireMessage::DeletePathRule {
                request_id,
                cwd: req.cwd,
                path: req.path,
            },
            "delete path rule",
        )
        .await
    }

    pub async fn match_path_rules_on_host(
        self: &Arc<Self>,
        req: MatchPathRulesRequest,
    ) -> Result<MatchedPathRulesView, String> {
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&req.host_id)
                .ok_or_else(|| format!("host `{}` not found", req.host_id))?;
            h.session.clone()
        };

        let Some(session) = session else {
            return Err("Host is disconnected; reconnect to match path rules".into());
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&req.host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some("Host disconnected before matching path rules".to_string()),
                        None => Some(format!("host `{}` removed", req.host_id)),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            let send_res = session
                .send_wire(WireMessage::MatchPathRules {
                    request_id: req_id,
                    cwd: req.cwd,
                    active_paths: req.active_paths,
                    manual_rule_names: req.manual_rule_names,
                })
                .await;

            if let Err(e) = send_res {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&req.host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to match path rules: {e}")));
                return;
            }

            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while matching path rules".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&req.host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err(
                        "Timed out waiting for daemon to match path rules (ensure orbit daemon is up to date)"
                            .to_string(),
                    )
                }
            };
            let _ = res_tx.send(out);
        });

        res_rx
            .await
            .map_err(|_| "match path rules task cancelled".to_string())?
    }

    /// List discovered and active LSP language servers for a workspace on any connected host.
    pub async fn list_lsp_servers_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
    ) -> Result<Vec<LspServerStatus>, String> {
        self.dispatch_lsp_servers_rpc(
            host_id.to_string(),
            {
                let cwd = cwd.to_string();
                move |request_id| WireMessage::ListLspServers { request_id, cwd }
            },
            "list LSP servers",
            Duration::from_secs(20),
        )
        .await
    }

    /// Restart (or start fresh) a language server for a workspace on any connected host.
    pub async fn restart_lsp_server_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        server_id: &str,
    ) -> Result<Vec<LspServerStatus>, String> {
        self.dispatch_lsp_servers_rpc(
            host_id.to_string(),
            {
                let cwd = cwd.to_string();
                let server_id = server_id.to_string();
                move |request_id| WireMessage::RestartLspServer {
                    request_id,
                    cwd,
                    server_id,
                }
            },
            "restart LSP server",
            Duration::from_secs(20),
        )
        .await
    }

    pub(super) async fn dispatch_lsp_servers_rpc(
        self: &Arc<Self>,
        host_id: String,
        build_wire: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
        op_label: &'static str,
        timeout: Duration,
    ) -> Result<Vec<LspServerStatus>, String> {
        self.send_rpc(&host_id, build_wire, op_label, timeout).await
    }

    /// Query workspace or document symbols via LSP on any connected host.
    pub async fn lsp_query_symbols_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        query: &str,
        path: Option<String>,
        limit: u32,
    ) -> Result<Vec<LspSymbolInfo>, String> {
        let host_id = host_id.to_string();
        let cwd = cwd.to_string();
        let query = query.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::LspQuerySymbols {
                request_id: req_id,
                cwd,
                query,
                path,
                limit,
            },
            "send LSP symbol query",
            Duration::from_secs(20),
        )
        .await
    }

    /// Fetch LSP diagnostics for a file or workspace on any connected host.
    pub async fn lsp_get_diagnostics_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: Option<String>,
    ) -> Result<Vec<LspDiagnostic>, String> {
        let host_id = host_id.to_string();
        let cwd = cwd.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::LspGetDiagnostics {
                request_id: req_id,
                cwd,
                path,
            },
            "send LSP diagnostics request",
            Duration::from_secs(20),
        )
        .await
    }

    /// Resolve Go-to-Definition locations at a 1-based `(line, col)` on any connected host.
    pub async fn lsp_goto_definition_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
        line: u32,
        col: u32,
    ) -> Result<Vec<LspLocation>, String> {
        let host_id = host_id.to_string();
        let cwd = cwd.to_string();
        let path = path.to_string();
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };
        let Some(session) = session else {
            return Err("Host is disconnected; reconnect to resolve definitions".into());
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before resolving definition".to_string()),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::LspGotoDefinition {
                    request_id: req_id,
                    cwd,
                    path,
                    line,
                    col,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!(
                    "failed to send LSP goto-definition request: {e}"
                )));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(20), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while resolving definition".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for LSP definition".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "LSP goto-definition task cancelled".to_string())?
    }

    /// Resolve `textDocument/hover` documentation at a 1-based `(line, col)` on any connected host.
    pub async fn lsp_hover_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
        line: u32,
        col: u32,
        content: Option<String>,
    ) -> Result<Option<LspHoverInfo>, String> {
        let host_id = host_id.to_string();
        let cwd = cwd.to_string();
        let path = path.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::LspHover {
                request_id: req_id,
                cwd,
                path,
                line,
                col,
                content,
            },
            "send LSP hover request",
            Duration::from_secs(12),
        )
        .await
    }

    /// Resolve workspace-confined `textDocument/references` locations on any connected host.
    #[allow(clippy::too_many_arguments)]
    pub async fn lsp_references_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
        line: u32,
        col: u32,
        include_declaration: bool,
        content: Option<String>,
    ) -> Result<Vec<LspReferenceLocation>, String> {
        let host_id = host_id.to_string();
        let cwd = cwd.to_string();
        let path = path.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::LspReferences {
                request_id: req_id,
                cwd,
                path,
                line,
                col,
                include_declaration,
                content,
            },
            "send LSP references request",
            Duration::from_secs(20),
        )
        .await
    }

    /// Resolve `textDocument/completion` candidates on any connected host.
    #[allow(clippy::too_many_arguments)]
    pub async fn lsp_completion_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
        line: u32,
        col: u32,
        trigger_character: Option<String>,
        content: Option<String>,
    ) -> Result<Vec<LspCompletionItem>, String> {
        let host_id = host_id.to_string();
        let cwd = cwd.to_string();
        let path = path.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::LspCompletion {
                request_id: req_id,
                cwd,
                path,
                line,
                col,
                trigger_character,
                content,
            },
            "send LSP completion request",
            Duration::from_secs(12),
        )
        .await
    }

    /// Resolve `textDocument/codeAction` quick fixes and refactors on any connected host.
    #[allow(clippy::too_many_arguments)]
    pub async fn lsp_code_action_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
        line: u32,
        col: u32,
        end_line: u32,
        end_col: u32,
        diagnostics: Vec<LspDiagnostic>,
        content: Option<String>,
    ) -> Result<Vec<LspCodeAction>, String> {
        let host_id = host_id.to_string();
        let cwd = cwd.to_string();
        let path = path.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::LspCodeActionRequest {
                request_id: req_id,
                cwd,
                path,
                line,
                col,
                end_line,
                end_col,
                diagnostics,
                content,
            },
            "send LSP codeAction request",
            Duration::from_secs(15),
        )
        .await
    }

    /// Execute `textDocument/rename` atomically inside the workspace on any connected host.
    #[allow(clippy::too_many_arguments)]
    pub async fn lsp_rename_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
        line: u32,
        col: u32,
        new_name: &str,
        content: Option<String>,
    ) -> Result<LspWorkspaceEditResult, String> {
        let host_id = host_id.to_string();
        let cwd = cwd.to_string();
        let path = path.to_string();
        let new_name = new_name.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::LspRename {
                request_id: req_id,
                cwd,
                path,
                line,
                col,
                new_name,
                content,
            },
            "send LSP rename request",
            Duration::from_secs(20),
        )
        .await
    }

    /// Apply a workspace-confined `LspWorkspaceEdit` atomically on any connected host.
    pub async fn lsp_apply_workspace_edit_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        edit: LspWorkspaceEdit,
    ) -> Result<LspWorkspaceEditResult, String> {
        let host_id = host_id.to_string();
        let cwd = cwd.to_string();
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };
        let Some(session) = session else {
            return Err("Host is disconnected; reconnect to apply workspace edit".into());
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before applying workspace edit".to_string()),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::LspApplyWorkspaceEdit {
                    request_id: req_id,
                    cwd,
                    edit,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!(
                    "failed to send LSP apply-workspace-edit request: {e}"
                )));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(20), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while applying workspace edit".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for LSP workspace edit".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "LSP workspace edit task cancelled".to_string())?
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

            let runtime_handle = core.runtime.handle().clone();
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

    pub(super) async fn dispatch_workspace_entry_mutation_on_host(
        self: &Arc<Self>,
        host_id: String,
        build_wire: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
        op_label: &'static str,
    ) -> Result<WorkspaceEntryMutationResultView, String> {
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };

        let Some(session) = session else {
            return Err(format!("Host is disconnected; reconnect to {op_label}"));
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some(format!("Host disconnected before {op_label}")),
                        None => Some(format!("host `{host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            if let Err(e) = session.send_wire(build_wire(req_id)).await {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to {op_label}: {e}")));
                return;
            }

            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err(format!("Host disconnected while trying to {op_label}")),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err(format!(
                        "Timed out waiting for daemon to {op_label} (ensure orbit daemon is up to date)"
                    ))
                }
            };
            let _ = res_tx.send(out);
        });

        res_rx
            .await
            .map_err(|_| format!("{op_label} task cancelled"))?
    }

    pub async fn create_workspace_entry_on_host(
        self: &Arc<Self>,
        req: CreateWorkspaceEntryRequest,
    ) -> Result<WorkspaceEntryMutationResultView, String> {
        let host_id = req.host_id;
        let cwd = req.cwd;
        let path = req.path;
        let is_dir = req.is_dir;
        let initial_content = req.initial_content;
        self.dispatch_workspace_entry_mutation_on_host(
            host_id,
            move |request_id| WireMessage::CreateWorkspaceEntry {
                request_id,
                cwd,
                path,
                is_dir,
                initial_content,
            },
            "create workspace entry",
        )
        .await
    }

    pub async fn rename_workspace_entry_on_host(
        self: &Arc<Self>,
        req: RenameWorkspaceEntryRequest,
    ) -> Result<WorkspaceEntryMutationResultView, String> {
        let host_id = req.host_id;
        let cwd = req.cwd;
        let old_path = req.old_path;
        let new_path = req.new_path;
        self.dispatch_workspace_entry_mutation_on_host(
            host_id,
            move |request_id| WireMessage::RenameWorkspaceEntry {
                request_id,
                cwd,
                old_path,
                new_path,
            },
            "rename workspace entry",
        )
        .await
    }

    pub async fn delete_workspace_entry_on_host(
        self: &Arc<Self>,
        req: DeleteWorkspaceEntryRequest,
    ) -> Result<WorkspaceEntryMutationResultView, String> {
        let host_id = req.host_id;
        let cwd = req.cwd;
        let path = req.path;
        self.dispatch_workspace_entry_mutation_on_host(
            host_id,
            move |request_id| WireMessage::DeleteWorkspaceEntry {
                request_id,
                cwd,
                path,
            },
            "delete workspace entry",
        )
        .await
    }

    pub fn preview_worktree_handoff_blocking(
        self: &Arc<Self>,
        req: PreviewWorktreeHandoffRequest,
    ) -> Result<WorktreeHandoffPreview, String> {
        self.run_mobile_rpc(self.preview_worktree_handoff_on_host(req))
    }

    pub fn execute_worktree_handoff_blocking(
        self: &Arc<Self>,
        req: ExecuteWorktreeHandoffRequest,
    ) -> Result<WorktreeHandoffOutcome, String> {
        self.run_mobile_rpc(self.execute_worktree_handoff_on_host(req))
    }

    pub fn read_workspace_file_blocking(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
    ) -> Result<WorkspaceFileView, String> {
        self.run_mobile_rpc(self.read_workspace_file_on_host(host_id, cwd, path))
    }

    pub fn read_workspace_file_prefix_blocking(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: &str,
    ) -> Result<WorkspaceFileView, String> {
        self.run_mobile_rpc(self.read_workspace_file_on_host_prefix(host_id, cwd, path))
    }

    pub fn read_workspace_file_request_blocking(
        self: &Arc<Self>,
        req: crate::contract::ReadWorkspaceFileRequest,
    ) -> Result<WorkspaceFileView, String> {
        self.run_mobile_rpc(self.read_workspace_file_request_on_host(req, true))
    }

    pub fn search_workspace_symbols_blocking(
        self: &Arc<Self>,
        req: crate::contract::SearchWorkspaceSymbolsRequest,
    ) -> Result<crate::contract::WorkspaceSymbolsView, String> {
        self.run_mobile_rpc(self.search_workspace_symbols_on_host(req))
    }

    pub fn write_workspace_file_blocking(
        self: &Arc<Self>,
        req: WriteWorkspaceFileRequest,
    ) -> Result<WorkspaceFileWriteResultView, String> {
        self.run_mobile_rpc(self.write_workspace_file_on_host(req))
    }

    pub fn create_workspace_entry_blocking(
        self: &Arc<Self>,
        req: CreateWorkspaceEntryRequest,
    ) -> Result<WorkspaceEntryMutationResultView, String> {
        self.run_mobile_rpc(self.create_workspace_entry_on_host(req))
    }

    pub fn rename_workspace_entry_blocking(
        self: &Arc<Self>,
        req: RenameWorkspaceEntryRequest,
    ) -> Result<WorkspaceEntryMutationResultView, String> {
        self.run_mobile_rpc(self.rename_workspace_entry_on_host(req))
    }

    pub fn delete_workspace_entry_blocking(
        self: &Arc<Self>,
        req: DeleteWorkspaceEntryRequest,
    ) -> Result<WorkspaceEntryMutationResultView, String> {
        self.run_mobile_rpc(self.delete_workspace_entry_on_host(req))
    }

    /// Discover the full project instruction hierarchy (`CLAUDE.md` / `AGENTS.md` / `AGENTS.override.md` / etc.)
    /// for `cwd` on any connected host.
    pub async fn list_instruction_files_on_host(
        self: &Arc<Self>,
        req: ListInstructionFilesRequest,
    ) -> Result<InstructionFilesSnapshotView, String> {
        let rpc_host_id = req.host_id;
        self.send_rpc(
            &rpc_host_id,
            move |req_id| WireMessage::ListInstructionFiles {
                request_id: req_id,
                cwd: req.cwd,
            },
            "list instruction files",
            Duration::from_secs(15),
        )
        .await
    }

    /// Read an allowlisted instruction file on any connected host.
    pub async fn read_instruction_file_on_host(
        self: &Arc<Self>,
        req: ReadInstructionFileRequest,
    ) -> Result<InstructionFileContentView, String> {
        let rpc_host_id = req.host_id;
        self.send_rpc(
            &rpc_host_id,
            move |req_id| WireMessage::ReadInstructionFile {
                request_id: req_id,
                cwd: req.cwd,
                path: req.path,
            },
            "read instruction file",
            Duration::from_secs(15),
        )
        .await
    }

    /// Atomically save an allowlisted instruction file on any connected host with optimistic etag concurrency.
    pub async fn save_instruction_file_on_host(
        self: &Arc<Self>,
        req: SaveInstructionFileRequest,
    ) -> Result<InstructionFileSavedView, String> {
        let rpc_host_id = req.host_id;
        self.send_rpc(
            &rpc_host_id,
            move |req_id| WireMessage::SaveInstructionFile {
                request_id: req_id,
                cwd: req.cwd,
                path: req.path,
                content: req.content,
                expected_etag: req.expected_etag,
            },
            "save instruction file",
            Duration::from_secs(20),
        )
        .await
    }

    pub fn list_instruction_files_blocking(
        self: &Arc<Self>,
        req: ListInstructionFilesRequest,
    ) -> Result<InstructionFilesSnapshotView, String> {
        self.runtime
            .block_on(self.list_instruction_files_on_host(req))
    }

    pub fn read_instruction_file_blocking(
        self: &Arc<Self>,
        req: ReadInstructionFileRequest,
    ) -> Result<InstructionFileContentView, String> {
        self.runtime
            .block_on(self.read_instruction_file_on_host(req))
    }

    pub fn save_instruction_file_blocking(
        self: &Arc<Self>,
        req: SaveInstructionFileRequest,
    ) -> Result<InstructionFileSavedView, String> {
        self.runtime
            .block_on(self.save_instruction_file_on_host(req))
    }
}
