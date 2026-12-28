//! Workspace/worktree lifecycle, shared board CAS, handoffs, scripts, and conflict radar.

#[allow(unused_imports)]
use super::*;

pub(super) struct DeferredWorktreeSetup {
    pub(super) workspace_id: String,
    pub(super) source_cwd: PathBuf,
    pub(super) worktree_cwd: PathBuf,
    pub(super) branch_name: Option<String>,
}

impl AgentOrchestrator {
    pub(super) async fn acquire_repo_handoff_lock(
        &self,
        checkout_dir: &Path,
    ) -> WeakLockHandle<PathBuf> {
        let key = match resolve_git_checkout_info(checkout_dir).await {
            Ok(info) => info.common_dir,
            Err(_) => PathBuf::from(self.resolve_canonical_repo_key(checkout_dir).await),
        };
        self.repo_handoff_locks.get_or_create(key)
    }

    pub async fn ensure_workspace(
        &self,
        source_cwd: &str,
        title: Option<String>,
        worktree_branch: Option<String>,
        base_ref: Option<String>,
    ) -> anyhow::Result<WorkspaceSummary> {
        let isolation = if worktree_branch.is_some() {
            WorkspaceIsolation::Worktree
        } else {
            WorkspaceIsolation::Local
        };
        self.create_workspace_v2(CreateWorkspaceSpec {
            source_cwd: source_cwd.to_string(),
            title,
            worktree_branch,
            base_ref,
            isolation,
            worktree_mode: WorktreeCreateMode::BranchOff,
            pr_number: None,
            parent_workspace_id: None,
            background: false,
            project_root: None,
            mission_goal: None,
            allow_reuse_existing: true,
            is_curated: false,
        })
        .await
    }

    pub async fn create_workspace_v2(
        &self,
        spec: CreateWorkspaceSpec,
    ) -> anyhow::Result<WorkspaceSummary> {
        let (ws, _) = self.create_workspace_v2_inner(spec, false).await?;
        Ok(ws)
    }

    pub(super) async fn create_workspace_v2_inner(
        &self,
        spec: CreateWorkspaceSpec,
        defer_setup: bool,
    ) -> anyhow::Result<(WorkspaceSummary, Option<DeferredWorktreeSetup>)> {
        let src_path = crate::expand_host_path(&spec.source_cwd);
        let use_worktree =
            spec.isolation == WorkspaceIsolation::Worktree || spec.worktree_branch.is_some();

        let (final_path, mut is_worktree, created_branch) = if use_worktree {
            if resolve_git_scope(&src_path).await.is_none() {
                anyhow::bail!(
                    "not_a_git_repo: `{}` is not a Git repository. Omit `--worktree` (use standard directory mode) or pick a nested Git repository inside this project.",
                    src_path.display()
                );
            }
            let (wt_path, br) = create_worktree_with_mode_pooled(
                &self.home_dir,
                &src_path,
                spec.worktree_mode,
                spec.worktree_branch.as_deref(),
                spec.base_ref.as_deref(),
                spec.pr_number,
                Some(&self.worktree_pool),
            )
            .await?;
            (wt_path, true, br)
        } else {
            (src_path.clone(), false, None)
        };

        let cwd_str = final_path.to_string_lossy().to_string();
        if !is_worktree && !spec.background && spec.allow_reuse_existing {
            let cwd_lookup = cwd_str.clone();
            if let Ok(Some(existing)) = self
                .try_store(move |s| s.find_workspace_by_cwd(&cwd_lookup))
                .await
            {
                if let Some(watcher) = self.workspace_watcher.read().await.clone() {
                    watcher.watch_workspace_async(&existing.workspace_id, Path::new(&existing.cwd));
                }
                return Ok((existing, None));
            }
        }

        // If creating a fresh workspace record targeting a direct 1-level child inside Orbit's
        // managed `$ORBIT_HOME/worktrees/<dir>` (excluding `_pool`) with a linked `.git` worktree
        // file, classify `is_worktree = true` so subsequent archival runs `teardown_and_remove_worktree`
        // instead of orphaning multi-GB worktree checkouts on disk (without re-running setup hooks).
        if !is_worktree {
            let managed_wt_root =
                crate::platform::canonicalize_clean(&self.home_dir.join("worktrees"))
                    .unwrap_or_else(|_| self.home_dir.join("worktrees"));
            let canon_final = crate::platform::canonicalize_clean(&final_path)
                .unwrap_or_else(|_| final_path.clone());
            if let Ok(rel) = canon_final.strip_prefix(&managed_wt_root) {
                let mut comps = rel.components();
                let is_direct_managed_child = comps.next().is_some_and(
                    |c| matches!(c, std::path::Component::Normal(name) if name != "_pool"),
                ) && comps.next().is_none();
                if is_direct_managed_child && canon_final.join(".git").is_file() {
                    is_worktree = true;
                }
            }
        }

        let git_stat = inspect_git_status(&final_path).await;
        let branch_final = created_branch.or(git_stat.branch);
        let default_title = if is_worktree {
            branch_final
                .clone()
                .or_else(|| {
                    final_path
                        .file_name()
                        .and_then(|s| s.to_str())
                        .map(ToOwned::to_owned)
                })
                .unwrap_or_else(|| "worktree".into())
        } else {
            final_path
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("workspace")
                .to_string()
        };

        let has_setup = use_worktree
            && load_workspace_manifest_with_fallback(&final_path, Some(&src_path))
                .worktree
                .setup
                .is_some();

        let main_checkout_root = if is_worktree {
            resolve_git_main_checkout_root(&src_path)
                .await
                .unwrap_or_else(|| src_path.clone())
        } else {
            src_path.clone()
        };

        let title_locked = spec.title.as_deref().is_some_and(|t| !t.trim().is_empty());
        let project_root = spec
            .project_root
            .filter(|s| !s.trim().is_empty())
            .or_else(|| Some(main_checkout_root.to_string_lossy().to_string()));
        let ws = WorkspaceSummary {
            workspace_id: format!("ws_{}", Uuid::new_v4().simple()),
            title: spec.title.unwrap_or(default_title),
            cwd: cwd_str,
            git_branch: branch_final.clone(),
            is_worktree,
            updated_at: Utc::now(),
            source_cwd: if is_worktree {
                Some(main_checkout_root.to_string_lossy().to_string())
            } else {
                None
            },
            base_ref: spec.base_ref,
            parent_workspace_id: spec.parent_workspace_id,
            archived_at: None,
            background: spec.background,
            setup_status: if has_setup && !defer_setup {
                WorkspaceSetupStatus::Running
            } else {
                WorkspaceSetupStatus::Idle
            },
            mission_goal: spec.mission_goal,
            project_root,
            board_revision: 0,
            title_locked,
            auto_clustered: false,
            is_curated: spec.is_curated,
        };
        let ws_for_store = ws.clone();
        self.try_store(move |s| s.upsert_workspace(&ws_for_store))
            .await?;
        // Share existing parent workspace scratch/artifacts directories in O(1) via reference link
        if let Some(ref parent_ws_id) = ws.parent_workspace_id {
            let parent_dir = board_file_path(&self.home_dir, parent_ws_id)
                .parent()
                .map(Path::to_path_buf);
            let child_dir = board_file_path(&self.home_dir, &ws.workspace_id)
                .parent()
                .map(Path::to_path_buf);
            if let (Some(p_dir), Some(c_dir)) = (parent_dir, child_dir) {
                let _ = tokio::task::spawn_blocking(move || {
                    for folder in ["scratch", "artifacts"] {
                        let src_folder = p_dir.join(folder);
                        if src_folder.is_dir() {
                            let _ = link_or_clone_dir(
                                &src_folder,
                                &c_dir.join(folder),
                                DirShareMode::ReferenceLink,
                            );
                        }
                    }
                })
                .await;
            }
        }
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::WorkspaceUpdated(ws.clone()));
        if let Some(watcher) = self.workspace_watcher.read().await.clone() {
            watcher.watch_workspace_async(&ws.workspace_id, Path::new(&ws.cwd));
        }

        let deferred = if has_setup {
            let hook = DeferredWorktreeSetup {
                workspace_id: ws.workspace_id.clone(),
                source_cwd: src_path,
                worktree_cwd: final_path,
                branch_name: branch_final,
            };
            if defer_setup {
                Some(hook)
            } else {
                self.spawn_deferred_worktree_setup(hook, false);
                None
            }
        } else {
            None
        };

        Ok((ws, deferred))
    }

    pub(super) fn spawn_deferred_worktree_setup(
        &self,
        hook: DeferredWorktreeSetup,
        mark_running: bool,
    ) {
        if mark_running {
            let _ = self
                .store
                .set_workspace_setup_status(&hook.workspace_id, WorkspaceSetupStatus::Running);
            if let Ok(Some(updated_ws)) = self.store.get_workspace(&hook.workspace_id) {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::WorkspaceUpdated(updated_ws));
            }
        }
        let store_bg = Arc::clone(&self.store);
        let bcast_bg = self.broadcast_tx.clone();
        tokio::spawn(async move {
            let res = run_worktree_setup_hooks(
                &hook.workspace_id,
                &hook.source_cwd,
                &hook.worktree_cwd,
                hook.branch_name.as_deref(),
                |progress| {
                    let _ = bcast_bg.send(DaemonBroadcast::WorkspaceSetupProgress(progress));
                },
            )
            .await;
            let final_status = if res.is_ok() {
                WorkspaceSetupStatus::Succeeded
            } else {
                WorkspaceSetupStatus::Failed
            };
            let ws_id_bg = hook.workspace_id.clone();
            if let Ok(Some(updated_ws)) = with_store(&store_bg, move |s| {
                let _ = s.set_workspace_setup_status(&ws_id_bg, final_status);
                s.get_workspace(&ws_id_bg).ok().flatten()
            })
            .await
            {
                let _ = bcast_bg.send(DaemonBroadcast::WorkspaceUpdated(updated_ws));
            }
        });
    }

    pub async fn rename_workspace(
        &self,
        workspace_id: &str,
        title: &str,
    ) -> anyhow::Result<WorkspaceSummary> {
        let ws_id = workspace_id.to_string();
        let title_owned = title.to_string();
        let ws = self
            .try_store(move |s| -> anyhow::Result<WorkspaceSummary> {
                s.rename_workspace(&ws_id, &title_owned)?;
                s.get_workspace(&ws_id)?
                    .ok_or_else(|| anyhow::anyhow!("workspace `{ws_id}` not found"))
            })
            .await?;
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::WorkspaceUpdated(ws.clone()));
        Ok(ws)
    }

    pub(super) async fn resolve_handoff_source_and_target(
        &self,
        workspace_id: &str,
        source_agent_id: Option<&str>,
        direction: WorktreeHandoffDirection,
        target_workspace_id: Option<&str>,
    ) -> anyhow::Result<(
        WorkspaceSummary,
        Option<AgentSummary>,
        PathBuf,
        Option<PathBuf>,
    )> {
        let ws_id_owned = workspace_id.to_string();
        let src_aid_owned = source_agent_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        let tgt_ws_id_owned = target_workspace_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        let (source_ws, source_agent, explicit_target_ws) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let source_ws = s
                    .get_workspace(&ws_id_owned)?
                    .ok_or_else(|| anyhow::anyhow!("workspace `{ws_id_owned}` not found"))?;
                let source_agent = match src_aid_owned {
                    Some(aid) => {
                        let ag = s
                            .get_agent(&aid)?
                            .ok_or_else(|| anyhow::anyhow!("agent `{aid}` not found"))?;
                        if ag.workspace_id != source_ws.workspace_id {
                            anyhow::bail!(
                                "agent `{}` belongs to workspace `{}`, not `{}`",
                                ag.agent_id,
                                ag.workspace_id,
                                source_ws.workspace_id
                            );
                        }
                        Some(ag)
                    }
                    None => None,
                };
                let target_ws = match tgt_ws_id_owned {
                    Some(tid) => Some(
                        s.get_workspace(&tid)?
                            .ok_or_else(|| anyhow::anyhow!("target workspace `{tid}` not found"))?,
                    ),
                    None => None,
                };
                Ok((source_ws, source_agent, target_ws))
            })
            .await?;

        let source_cwd = match source_agent.as_ref() {
            Some(ag) => crate::expand_host_path(&ag.cwd),
            None => crate::expand_host_path(&source_ws.cwd),
        };

        let target_cwd = if let Some(target_ws) = explicit_target_ws {
            Some(crate::expand_host_path(&target_ws.cwd))
        } else if direction == WorktreeHandoffDirection::WorktreeToLocal {
            let agent_wt_src = source_agent
                .as_ref()
                .and_then(|ag| ag.labels.get("orbit.worktree_source_cwd"))
                .map(String::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(crate::expand_host_path)
                .filter(|p| *p != source_cwd);
            if let Some(candidate) = agent_wt_src
                && tokio::fs::try_exists(&candidate).await.unwrap_or(false)
            {
                Some(candidate)
            } else if let Some(candidate) = source_ws
                .source_cwd
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(crate::expand_host_path)
                .filter(|p| *p != source_cwd)
                && tokio::fs::try_exists(&candidate).await.unwrap_or(false)
            {
                Some(candidate)
            } else {
                None
            }
        } else {
            None
        };

        Ok((source_ws, source_agent, source_cwd, target_cwd))
    }

    /// Preview a bidirectional Git Worktree <-> Local checkout handoff without mutating disk.
    pub async fn preview_worktree_handoff(
        &self,
        workspace_id: &str,
        direction: WorktreeHandoffDirection,
        target_workspace_id: Option<&str>,
        include_committed: bool,
    ) -> anyhow::Result<WorktreeHandoffPreview> {
        self.preview_worktree_handoff_with_agent(
            workspace_id,
            None,
            direction,
            target_workspace_id,
            include_committed,
        )
        .await
    }

    /// Preview a bidirectional Git Worktree <-> Local checkout handoff, optionally scoped to a
    /// specific sibling peer's isolated worktree inside a Mission Workspace.
    pub async fn preview_worktree_handoff_with_agent(
        &self,
        workspace_id: &str,
        source_agent_id: Option<&str>,
        direction: WorktreeHandoffDirection,
        target_workspace_id: Option<&str>,
        include_committed: bool,
    ) -> anyhow::Result<WorktreeHandoffPreview> {
        let (source_ws, _source_agent, source_cwd, target_cwd) = self
            .resolve_handoff_source_and_target(
                workspace_id,
                source_agent_id,
                direction,
                target_workspace_id,
            )
            .await?;

        preview_worktree_handoff_paths(HandoffPreviewPathsSpec {
            source_cwd,
            target_cwd,
            direction,
            include_committed,
            base_ref: source_ws.base_ref.clone(),
        })
        .await
    }

    /// Execute a backup-protected bidirectional Git Worktree <-> Local checkout handoff.
    pub async fn execute_worktree_handoff(
        self: &Arc<Self>,
        spec: ExecuteWorktreeHandoffSpec,
    ) -> anyhow::Result<WorktreeHandoffOutcome> {
        let (source_ws, _source_agent, source_cwd, resolved_target_cwd) = self
            .resolve_handoff_source_and_target(
                &spec.workspace_id,
                spec.source_agent_id.as_deref(),
                spec.direction,
                spec.target_workspace_id.as_deref(),
            )
            .await?;

        // Serialize concurrent handoffs touching the same underlying Git repository so parallel
        // worktree peers merging back into local checkout never race on `.git` or partial patches.
        let repo_lock = self.acquire_repo_handoff_lock(&source_cwd).await;
        let _repo_guard = repo_lock.lock().await;

        match spec.direction {
            WorktreeHandoffDirection::WorktreeToLocal => {
                let target_cwd = match resolved_target_cwd {
                    Some(dir) => dir,
                    None => {
                        crate::worktree_handoff::resolve_primary_local_checkout(&source_cwd).await?
                    }
                };

                let outcome = execute_worktree_handoff_paths(HandoffExecutePathsSpec {
                    source_cwd,
                    target_cwd,
                    direction: WorktreeHandoffDirection::WorktreeToLocal,
                    mode: spec.mode,
                    include_committed: spec.include_committed,
                    base_ref: source_ws.base_ref.clone(),
                    allow_three_way_conflicts: spec.allow_three_way_conflicts,
                    target_workspace: None,
                    backup_source_as_primary: false,
                })
                .await?;
                if !outcome.had_conflicts
                    && outcome.conflict_files.is_empty()
                    && outcome.applied_files > 0
                {
                    let _ = self
                        .resolve_workspace_conflict(
                            &source_ws.workspace_id,
                            None,
                            Some("Resolved via clean worktree handoff"),
                            Some("handoff"),
                            spec.source_agent_id.as_deref(),
                        )
                        .await;
                }
                Ok(outcome)
            }
            WorktreeHandoffDirection::LocalToWorktree => {
                if let Some(tid) = spec
                    .target_workspace_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    let tid_owned = tid.to_string();
                    let target_ws = self
                        .try_store(move |s| -> anyhow::Result<WorkspaceSummary> {
                            s.get_workspace(&tid_owned)?.ok_or_else(|| {
                                anyhow::anyhow!("target workspace `{tid_owned}` not found")
                            })
                        })
                        .await?;
                    let target_ws_id = target_ws.workspace_id.clone();
                    let target_cwd = resolved_target_cwd
                        .unwrap_or_else(|| crate::expand_host_path(&target_ws.cwd));
                    let outcome = execute_worktree_handoff_paths(HandoffExecutePathsSpec {
                        source_cwd,
                        target_cwd,
                        direction: WorktreeHandoffDirection::LocalToWorktree,
                        mode: spec.mode,
                        include_committed: false,
                        base_ref: None,
                        allow_three_way_conflicts: spec.allow_three_way_conflicts,
                        target_workspace: Some(target_ws),
                        backup_source_as_primary: false,
                    })
                    .await?;
                    if !outcome.had_conflicts
                        && outcome.conflict_files.is_empty()
                        && outcome.applied_files > 0
                        && spec.mode == WorktreeHandoffMode::Move
                    {
                        let _ = self
                            .resolve_workspace_conflict(
                                &source_ws.workspace_id,
                                None,
                                Some("Isolated conflicting edits via worktree handoff"),
                                Some("handoff"),
                                spec.source_agent_id.as_deref(),
                            )
                            .await;
                        if target_ws_id != source_ws.workspace_id {
                            let _ = self
                                .resolve_workspace_conflict(
                                    &target_ws_id,
                                    None,
                                    Some("Isolated conflicting edits via worktree handoff"),
                                    Some("handoff"),
                                    spec.source_agent_id.as_deref(),
                                )
                                .await;
                        }
                    }
                    return Ok(outcome);
                }

                // Provision a fresh isolated worktree off current local HEAD.
                // Validate branch & tracked/untracked symlinks BEFORE provisioning the worktree!
                let source_info = resolve_git_checkout_info(&source_cwd).await?;
                let validated_branch = match spec
                    .branch
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    Some(b) => Some(validate_handoff_branch_name(&source_info.toplevel, b).await?),
                    None => None,
                };
                preflight_validate_source_safety(&source_info.toplevel).await?;

                let project_root = source_ws
                    .project_root
                    .clone()
                    .or_else(|| Some(source_info.toplevel.to_string_lossy().to_string()));
                let (new_ws, deferred_setup) = self
                    .create_workspace_v2_inner(
                        CreateWorkspaceSpec {
                            source_cwd: source_info.toplevel.to_string_lossy().to_string(),
                            title: validated_branch.clone(),
                            worktree_branch: validated_branch,
                            base_ref: source_info.head_oid.clone(),
                            isolation: WorkspaceIsolation::Worktree,
                            worktree_mode: WorktreeCreateMode::BranchOff,
                            pr_number: None,
                            parent_workspace_id: Some(source_ws.workspace_id.clone()),
                            background: source_ws.background,
                            project_root,
                            mission_goal: None,
                            allow_reuse_existing: false,
                            is_curated: false,
                        },
                        true,
                    )
                    .await?;
                let new_ws_id = new_ws.workspace_id.clone();
                let new_ws_branch = new_ws.git_branch.clone();
                let target_cwd = crate::expand_host_path(&new_ws.cwd);

                let exec_res = execute_worktree_handoff_paths(HandoffExecutePathsSpec {
                    source_cwd: source_info.toplevel.clone(),
                    target_cwd,
                    direction: WorktreeHandoffDirection::LocalToWorktree,
                    mode: spec.mode,
                    include_committed: false,
                    base_ref: None,
                    allow_three_way_conflicts: spec.allow_three_way_conflicts,
                    target_workspace: Some(new_ws),
                    backup_source_as_primary: true,
                })
                .await;

                match exec_res {
                    Ok(mut outcome) => {
                        if let Some(hook) = deferred_setup {
                            self.spawn_deferred_worktree_setup(hook, true);
                            if let Some(ref mut ws_out) = outcome.target_workspace {
                                ws_out.setup_status = WorkspaceSetupStatus::Running;
                            }
                        }
                        if !outcome.had_conflicts
                            && outcome.conflict_files.is_empty()
                            && outcome.applied_files > 0
                            && spec.mode == WorktreeHandoffMode::Move
                        {
                            let _ = self
                                .resolve_workspace_conflict(
                                    &source_ws.workspace_id,
                                    None,
                                    Some("Isolated conflicting edits via worktree handoff"),
                                    Some("handoff"),
                                    spec.source_agent_id.as_deref(),
                                )
                                .await;
                        }
                        Ok(outcome)
                    }
                    Err(err) => {
                        // Roll back the orphaned workspace, worktree directory, and newly generated branch
                        let _ = self.archive_workspace(&new_ws_id).await;
                        if let Some(ref br) = new_ws_branch {
                            force_delete_git_branch(&source_info.toplevel, br).await;
                        }
                        Err(err)
                    }
                }
            }
        }
    }

    pub async fn archive_workspace(self: &Arc<Self>, workspace_id: &str) -> anyhow::Result<()> {
        self.archive_workspace_with_options(workspace_id, false)
            .await
    }

    pub async fn archive_workspace_with_options(
        self: &Arc<Self>,
        workspace_id: &str,
        keep_agents_unclassified: bool,
    ) -> anyhow::Result<()> {
        let ws_id_owned = workspace_id.to_string();
        let ws = self
            .try_store(move |s| -> anyhow::Result<WorkspaceSummary> {
                s.get_workspace(&ws_id_owned)?
                    .ok_or_else(|| anyhow::anyhow!("workspace `{ws_id_owned}` not found"))
            })
            .await?;

        // 1. Stop any running scripts/services in this workspace
        let stopped_scripts = self
            .scripts
            .unregister_all_for_workspace(workspace_id)
            .await;
        for st in stopped_scripts {
            if let Some(ref tid) = st.info.terminal_id {
                let _ = self.kill_terminal(tid).await;
            }
            let mut updated = st.info;
            updated.status = WorkspaceScriptStatus::Stopped;
            updated.terminal_id = None;
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceScriptUpdated(updated));
        }

        // 2. Either disband (move active conversations to unfiled inbox) or soft-archive all active agents
        let ws_id_agents = workspace_id.to_string();
        let agents = self
            .try_store(move |s| s.list_agents_filtered(Some(&ws_id_agents), false, true, None))
            .await?;
        if keep_agents_unclassified {
            for ag in agents {
                if ag.background {
                    let _ = self.archive_agent(&ag.agent_id).await;
                } else {
                    let _ = self
                        .move_agent_to_workspace_v2(&ag.agent_id, None, None, true)
                        .await;
                }
            }
        } else {
            for ag in agents {
                let _ = self.archive_agent(&ag.agent_id).await;
            }
        }

        // 3. Mark workspace archived & check if worktree cwd still has active workspace refs
        let ws_id_arch = workspace_id.to_string();
        let ws_cwd_check = ws.cwd.clone();
        let is_wt = ws.is_worktree;
        let (updated_ws_opt, active_cwd_refs) = self
            .try_store(
                move |s| -> anyhow::Result<(Option<WorkspaceSummary>, usize)> {
                    s.archive_workspace_soft(&ws_id_arch)?;
                    let updated = s.get_workspace(&ws_id_arch).ok().flatten();
                    let refs = if is_wt {
                        s.count_active_workspaces_for_cwd(&ws_cwd_check)
                            .unwrap_or(1)
                    } else {
                        1
                    };
                    Ok((updated, refs))
                },
            )
            .await?;
        if let Some(updated_ws) = updated_ws_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceUpdated(updated_ws));
        }
        if let Some(watcher) = self.workspace_watcher.read().await.clone() {
            watcher.unwatch_workspace(workspace_id);
        }

        // 4. If managed worktree and NO other active workspace references its directory -> teardown & remove
        if ws.is_worktree && active_cwd_refs == 0 {
            let src_opt = ws.source_cwd.as_deref().map(PathBuf::from);
            let wt_path = PathBuf::from(&ws.cwd);
            let br_opt = ws.git_branch.clone();
            teardown_and_remove_worktree(src_opt.as_deref(), &wt_path, br_opt.as_deref()).await;
            if let Some(ref src) = src_opt {
                self.reconcile_worktree_pool_after_archive(src).await;
            }
        }

        Ok(())
    }

    pub(super) async fn resolve_canonical_repo_key(&self, path: &Path) -> String {
        if let Ok((repo_hash, _)) = self.worktree_pool.repo_pool_dir(path).await {
            return format!("git:{repo_hash}");
        }
        crate::platform::canonicalize_clean_async(path)
            .await
            .unwrap_or_else(|_| crate::platform::strip_windows_verbatim_prefix(path))
            .to_string_lossy()
            .into_owned()
    }

    pub(super) async fn reconcile_worktree_pool_after_archive(&self, source_cwd: &Path) {
        let target_key = self.resolve_canonical_repo_key(source_cwd).await;

        let (ws_candidates, agent_candidates) = self
            .with_store(|s| {
                let mut ws_cands = std::collections::HashSet::new();
                for w in s.list_workspaces_filtered(false, true).unwrap_or_default() {
                    ws_cands.insert(w.cwd);
                    if let Some(src) = w.source_cwd {
                        ws_cands.insert(src);
                    }
                }
                let mut ag_cands = std::collections::HashSet::new();
                for a in s
                    .list_agents_filtered(None, false, true, None)
                    .unwrap_or_default()
                {
                    if let Some(src) = a.labels.get("orbit.worktree_source_cwd") {
                        ag_cands.insert(src.clone());
                    }
                }
                (ws_cands, ag_cands)
            })
            .await
            .unwrap_or_default();

        let mut has_active_ref = false;
        for candidate in ws_candidates {
            if self.resolve_canonical_repo_key(Path::new(&candidate)).await == target_key {
                has_active_ref = true;
                break;
            }
        }

        if !has_active_ref {
            for candidate in agent_candidates {
                if self.resolve_canonical_repo_key(Path::new(&candidate)).await == target_key {
                    has_active_ref = true;
                    break;
                }
            }
        }

        if !has_active_ref {
            let _ = self.worktree_pool.cleanup_repo_pool(source_cwd).await;
        } else {
            let _ = self.worktree_pool.prune_repo_pool(source_cwd).await;
        }
    }

    pub async fn unarchive_workspace(
        &self,
        workspace_id: &str,
    ) -> anyhow::Result<WorkspaceSummary> {
        let ws_id = workspace_id.to_string();
        let ws = self
            .try_store(move |s| -> anyhow::Result<WorkspaceSummary> {
                s.unarchive_workspace(&ws_id)?;
                s.get_workspace(&ws_id)?
                    .ok_or_else(|| anyhow::anyhow!("workspace `{ws_id}` not found"))
            })
            .await?;
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::WorkspaceUpdated(ws.clone()));
        if let Some(watcher) = self.workspace_watcher.read().await.clone() {
            watcher.watch_workspace_async(&ws.workspace_id, Path::new(&ws.cwd));
        }
        Ok(ws)
    }

    /// Reconcile OS filesystem watching for `workspace_id` based on whether the workspace remains
    /// unarchived and currently hosts at least one non-archived, non-`Closed` agent.
    pub(crate) async fn reconcile_workspace_watch(&self, workspace_id: &str) {
        if workspace_id.trim().is_empty() {
            return;
        }
        let Some(watcher) = self.workspace_watcher.read().await.clone() else {
            return;
        };
        let ws_id = workspace_id.to_string();
        let watch_target = self
            .with_store(move |s| {
                let ws = s.get_workspace(&ws_id).ok().flatten()?;
                if ws.archived_at.is_some() {
                    return None;
                }
                let has_active_agent = s
                    .list_agents_filtered(Some(&ws_id), false, true, None)
                    .unwrap_or_default()
                    .into_iter()
                    .any(|a| !matches!(a.status, AgentStatus::Closed));
                has_active_agent.then_some(ws.cwd)
            })
            .await
            .unwrap_or(None);
        match watch_target {
            Some(cwd) => watcher.watch_workspace_async(workspace_id, Path::new(&cwd)),
            None => watcher.unwatch_workspace(workspace_id),
        }
    }

    // --- Workspace Scripts & Services ---

    pub async fn list_workspace_scripts(
        &self,
        workspace_id: &str,
    ) -> anyhow::Result<Vec<WorkspaceScriptInfo>> {
        let ws_id = workspace_id.to_string();
        let ws = self
            .try_store(move |s| -> anyhow::Result<WorkspaceSummary> {
                s.get_workspace(&ws_id)?
                    .ok_or_else(|| anyhow::anyhow!("workspace `{ws_id}` not found"))
            })
            .await?;
        Ok(self
            .scripts
            .list_for_workspace(
                workspace_id,
                Path::new(&ws.cwd),
                ws.source_cwd.as_deref().map(Path::new),
            )
            .await)
    }

    pub async fn start_workspace_script(
        self: &Arc<Self>,
        workspace_id: &str,
        script_name: &str,
    ) -> anyhow::Result<WorkspaceScriptInfo> {
        let ws_id = workspace_id.to_string();
        let ws = self
            .try_store(move |s| -> anyhow::Result<WorkspaceSummary> {
                s.get_workspace(&ws_id)?
                    .ok_or_else(|| anyhow::anyhow!("workspace `{ws_id}` not found"))
            })
            .await?;
        let ws_path = PathBuf::from(&ws.cwd);
        let manifest = load_workspace_manifest_with_fallback(
            &ws_path,
            ws.source_cwd.as_deref().map(Path::new),
        );
        let entry = manifest
            .scripts
            .get(script_name)
            .ok_or_else(|| {
                anyhow::anyhow!("script `{script_name}` not found in orbit.json/paseo.json")
            })?
            .clone();

        // Stop previous instance if already running
        if let Some(prev) = self.scripts.unregister(workspace_id, script_name).await
            && let Some(tid) = prev.info.terminal_id
        {
            let _ = self.kill_terminal(&tid).await;
        }

        let kind = entry.script_kind();
        let daemon_port = *self.listen_port.read().await;
        let repo_name = ws
            .source_cwd
            .as_deref()
            .and_then(|s| Path::new(s).file_name().and_then(|n| n.to_str()))
            .or_else(|| ws_path.file_name().and_then(|n| n.to_str()))
            .unwrap_or("workspace");

        let (assigned_port, proxy_host, proxy_url) = if kind == WorkspaceScriptKind::Service {
            let port = match entry.port {
                Some(p) => p,
                None => allocate_ephemeral_port()?,
            };
            let host = build_service_proxy_host(script_name, ws.git_branch.as_deref(), repo_name);
            let url = format!("http://{host}:{daemon_port}");
            (Some(port), Some(host), Some(url))
        } else {
            (None, None, None)
        };

        // Build service environment variables (including peer services + Paseo compatibility aliases)
        let mut env = HashMap::new();
        env.insert("ORBIT_WORKSPACE_ID".into(), workspace_id.to_string());
        env.insert("ORBIT_WORKTREE_PATH".into(), ws.cwd.clone());
        env.insert("PASEO_WORKTREE_PATH".into(), ws.cwd.clone());
        if let Some(ref src) = ws.source_cwd {
            env.insert("ORBIT_SOURCE_CHECKOUT_PATH".into(), src.clone());
            env.insert("PASEO_SOURCE_CHECKOUT_PATH".into(), src.clone());
        }
        if let Some(ref br) = ws.git_branch {
            env.insert("ORBIT_BRANCH_NAME".into(), br.clone());
            env.insert("PASEO_BRANCH_NAME".into(), br.clone());
        }
        if let Some(p) = assigned_port {
            env.insert("PORT".into(), p.to_string());
            env.insert("ORBIT_PORT".into(), p.to_string());
            env.insert("PASEO_PORT".into(), p.to_string());
        }
        if let Some(ref u) = proxy_url {
            env.insert("ORBIT_URL".into(), u.clone());
            env.insert("PASEO_URL".into(), u.clone());
        }
        // Inject sibling running services
        for sib in self
            .scripts
            .list_for_workspace(
                workspace_id,
                &ws_path,
                ws.source_cwd.as_deref().map(Path::new),
            )
            .await
        {
            if sib.kind == WorkspaceScriptKind::Service
                && sib.status == WorkspaceScriptStatus::Running
            {
                let norm: String = sib
                    .name
                    .chars()
                    .map(|c| {
                        if c.is_ascii_alphanumeric() {
                            c.to_ascii_uppercase()
                        } else {
                            '_'
                        }
                    })
                    .collect();
                if let Some(sp) = sib.port {
                    env.insert(format!("ORBIT_SERVICE_{norm}_PORT"), sp.to_string());
                    env.insert(format!("PASEO_SERVICE_{norm}_PORT"), sp.to_string());
                }
                if let Some(su) = sib.proxy_url {
                    env.insert(format!("ORBIT_SERVICE_{norm}_URL"), su.clone());
                    env.insert(format!("PASEO_SERVICE_{norm}_URL"), su);
                }
            }
        }

        let term = self
            .create_terminal_with_command(
                ws.cwd.clone(),
                Some(format!("script:{script_name}")),
                120,
                32,
                Some(entry.effective_command().to_string()),
                env,
            )
            .await?;

        let terminal_id = term.terminal_id;
        let info = WorkspaceScriptInfo {
            workspace_id: workspace_id.to_string(),
            name: script_name.to_string(),
            command: entry.effective_command().to_string(),
            kind,
            status: WorkspaceScriptStatus::Running,
            terminal_id: Some(terminal_id.clone()),
            port: assigned_port,
            proxy_url,
            last_error: None,
        };
        self.scripts
            .register_running(workspace_id, script_name, info.clone(), proxy_host)
            .await;
        if !self.live_terminals.read().await.contains_key(&terminal_id)
            && let Some(mut exited) = self.scripts.unregister(workspace_id, script_name).await
        {
            exited.info.status = WorkspaceScriptStatus::Stopped;
            exited.info.terminal_id = None;
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceScriptUpdated(exited.info.clone()));
            return Ok(exited.info);
        }
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::WorkspaceScriptUpdated(info.clone()));
        Ok(info)
    }

    pub async fn stop_workspace_script(
        &self,
        workspace_id: &str,
        script_name: &str,
    ) -> anyhow::Result<WorkspaceScriptInfo> {
        let removed = self.scripts.unregister(workspace_id, script_name).await;
        if let Some(st) = removed {
            if let Some(ref tid) = st.info.terminal_id {
                let _ = self.kill_terminal(tid).await;
            }
            let mut info = st.info;
            info.status = WorkspaceScriptStatus::Stopped;
            info.terminal_id = None;
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceScriptUpdated(info.clone()));
            return Ok(info);
        }
        let scripts = self.list_workspace_scripts(workspace_id).await?;
        scripts
            .into_iter()
            .find(|s| s.name == script_name)
            .ok_or_else(|| anyhow::anyhow!("script `{script_name}` not found"))
    }

    // --- Agent Lifecycle & Orchestration ---

    pub fn get_host_sync_state(&self) -> anyhow::Result<HostSyncState> {
        Ok(self.store.get_host_sync_state()?)
    }

    pub fn upsert_host_project(&self, project: HostProjectEntry) -> anyhow::Result<HostSyncState> {
        let state = self.store.upsert_host_project(&project)?;
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::HostSyncStateUpdated(state.clone()));
        Ok(state)
    }

    pub fn delete_host_project(&self, project_id: &str) -> anyhow::Result<HostSyncState> {
        let state = self.store.delete_host_project(project_id)?;
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::HostSyncStateUpdated(state.clone()));
        Ok(state)
    }

    pub fn set_host_project_order(
        &self,
        project_order: Vec<String>,
        project_sort_mode: Option<String>,
    ) -> anyhow::Result<HostSyncState> {
        let state = self
            .store
            .set_host_project_order(&project_order, project_sort_mode.as_deref())?;
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::HostSyncStateUpdated(state.clone()));
        Ok(state)
    }

    pub fn merge_host_client_ui_prefs(
        &self,
        prefs: orbit_protocol::ClientUiPrefsState,
    ) -> anyhow::Result<HostSyncState> {
        let (state, changed) = self.store.merge_host_client_ui_prefs(&prefs)?;
        if changed {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::HostSyncStateUpdated(state.clone()));
        }
        Ok(state)
    }

    pub fn reorder_pinned_agents(
        &self,
        ordered_agent_ids: Vec<String>,
        updated_at_ms: i64,
    ) -> anyhow::Result<usize> {
        let updated = self
            .store
            .reorder_pinned_agents(&ordered_agent_ids, updated_at_ms)?;
        let count = updated.len();
        for ag in updated {
            let _ = self.broadcast_tx.send(DaemonBroadcast::AgentUpdated(ag));
        }
        Ok(count)
    }

    // --- Mission Workspace Shared Blackboard, Peer Collaboration & Conflict Radar ---

    pub fn get_workspace_board(
        &self,
        workspace_id: &str,
    ) -> anyhow::Result<WorkspaceBoardSnapshot> {
        if let Some(existing) = self.store.get_workspace_board(workspace_id)? {
            return Ok(existing);
        }
        let ws = self
            .store
            .get_workspace(workspace_id)?
            .ok_or_else(|| anyhow::anyhow!("workspace `{workspace_id}` not found"))?;
        let path_str = board_file_path(&self.home_dir, workspace_id)
            .to_string_lossy()
            .to_string();
        Ok(WorkspaceBoardSnapshot {
            workspace_id: workspace_id.to_string(),
            content: default_board_template(&ws.title, ws.mission_goal.as_deref()),
            revision: ws.board_revision,
            updated_by: None,
            updated_at: ws.updated_at,
            board_path: Some(path_str),
        })
    }

    pub fn update_workspace_board(
        &self,
        workspace_id: &str,
        content: &str,
        section: Option<&str>,
        updated_by: Option<&str>,
        editor_agent_id: Option<&str>,
    ) -> anyhow::Result<WorkspaceBoardSnapshot> {
        match self.update_workspace_board_cas(
            workspace_id,
            content,
            section,
            None,
            updated_by,
            editor_agent_id,
        )? {
            Ok(snap) | Err(snap) => Ok(snap),
        }
    }

    /// Atomically update `BOARD.md` in SQLite and on disk, optionally enforcing an optimistic lock
    /// via `expected_revision`. Returns `Ok(Err(current_snapshot))` when the revision is stale.
    pub fn update_workspace_board_cas(
        &self,
        workspace_id: &str,
        content: &str,
        section: Option<&str>,
        expected_revision: Option<u64>,
        updated_by: Option<&str>,
        editor_agent_id: Option<&str>,
    ) -> anyhow::Result<Result<WorkspaceBoardSnapshot, WorkspaceBoardSnapshot>> {
        let ws = self
            .store
            .get_workspace(workspace_id)?
            .ok_or_else(|| anyhow::anyhow!("workspace `{workspace_id}` not found"))?;
        let clean_section = section.map(str::trim).filter(|s| !s.is_empty());
        let target_disk_path = board_file_path(&self.home_dir, workspace_id)
            .to_string_lossy()
            .to_string();

        let cas_res = self.store.upsert_workspace_board_with_cas(
            workspace_id,
            expected_revision,
            updated_by,
            Some(&target_disk_path),
            |existing_content| match clean_section {
                Some(sec) => {
                    let base = existing_content.map(ToOwned::to_owned).unwrap_or_else(|| {
                        default_board_template(&ws.title, ws.mission_goal.as_deref())
                    });
                    upsert_markdown_section(&base, sec, content)
                }
                None => content.to_string(),
            },
        )?;

        let snap = match cas_res {
            Ok(s) => s,
            Err(current) => return Ok(Err(current)),
        };

        let _ = write_board_file(&self.home_dir, workspace_id, &snap.content);
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::WorkspaceBoardUpdated(snap.clone()));
        let event_summary = match clean_section {
            Some(sec) => format!(
                "Updated Shared Board section `{sec}` (rev {})",
                snap.revision
            ),
            None => format!("Updated Shared Board (rev {})", snap.revision),
        };
        if let Ok(ev) = self.store.append_workspace_event(
            workspace_id,
            editor_agent_id,
            updated_by,
            WorkspaceEventKind::BoardUpdated,
            &event_summary,
            None,
        ) {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceEventRecorded(ev));
        }
        if let Ok(Some(updated_ws)) = self.store.get_workspace(workspace_id) {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceUpdated(updated_ws));
        }
        Ok(Ok(snap))
    }

    pub fn list_workspace_events(
        &self,
        workspace_id: &str,
        limit: usize,
    ) -> anyhow::Result<Vec<WorkspaceEventRecord>> {
        Ok(self.store.list_workspace_events(workspace_id, limit)?)
    }

    pub fn list_active_workspace_events(
        &self,
        workspace_id: &str,
        limit: usize,
    ) -> anyhow::Result<Vec<WorkspaceEventRecord>> {
        Ok(self
            .store
            .list_active_workspace_events(workspace_id, limit)?)
    }

    pub fn update_workspace_goal(
        &self,
        workspace_id: &str,
        title: Option<String>,
        mission_goal: Option<String>,
    ) -> anyhow::Result<WorkspaceSummary> {
        let title_locked = title.as_deref().is_some_and(|t| !t.trim().is_empty());
        let (updated_opt, synced_board_opt) = self.store.update_workspace_goal_and_board(
            workspace_id,
            title.as_deref(),
            mission_goal.as_deref(),
            title_locked.then_some(true),
            None,
        )?;
        let updated =
            updated_opt.ok_or_else(|| anyhow::anyhow!("workspace `{workspace_id}` not found"))?;
        if let Some(board) = synced_board_opt {
            let _ = write_board_file(&self.home_dir, workspace_id, &board.content);
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceBoardUpdated(board));
        }
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::WorkspaceUpdated(updated.clone()));
        Ok(updated)
    }

    /// Archive the workspace's previous `BOARD.md` onto `BOARD.history.md` on disk, write a clean
    /// board with `new_goal` and optional `keep_notes`, and advance the conflict-radar watermark
    /// while leaving all Left Sidebar Conversations untouched.
    pub fn reset_workspace_board(
        &self,
        workspace_id: &str,
        new_goal: Option<String>,
        keep_notes: Option<String>,
        updated_by: Option<&str>,
        editor_agent_id: Option<&str>,
    ) -> anyhow::Result<WorkspaceBoardSnapshot> {
        let target_disk_path = board_file_path(&self.home_dir, workspace_id)
            .to_string_lossy()
            .to_string();
        let outcome = self.store.reset_workspace_board(
            workspace_id,
            new_goal.as_deref(),
            keep_notes.as_deref(),
            updated_by,
            Some(&target_disk_path),
        )?;
        let archived_to_history = if let Some(ref prev) = outcome.previous_content {
            append_board_history_file(
                &self.home_dir,
                workspace_id,
                outcome.previous_revision,
                prev,
            )
            .is_some()
        } else {
            false
        };
        let _ = write_board_file(&self.home_dir, workspace_id, &outcome.board.content);
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::WorkspaceBoardUpdated(
                outcome.board.clone(),
            ));
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::WorkspaceUpdated(outcome.workspace));

        let summary = if archived_to_history {
            format!(
                "Reset Shared Board (rev {}, archived rev {} to BOARD.history.md)",
                outcome.board.revision, outcome.previous_revision
            )
        } else {
            format!("Reset Shared Board (rev {})", outcome.board.revision)
        };
        if let Ok(ev) = self.store.append_workspace_event(
            workspace_id,
            editor_agent_id,
            updated_by,
            WorkspaceEventKind::BoardUpdated,
            &summary,
            None,
        ) {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceEventRecorded(ev));
        }
        if let Ok(ws_agents) = self
            .store
            .list_agents_filtered(Some(workspace_id), true, true, None)
        {
            for ag in ws_agents {
                self.slots.with_existing_state_mut(&ag.agent_id, |st| {
                    st.roster_state = None;
                });
            }
        }
        Ok(outcome.board)
    }

    /// Explicitly harvest/reclaim a completed `Conversation` (triggered ONLY by user instruction or button):
    /// distills a concise takeaway (optionally appending to `BOARD.md`) and archives the thread from the sidebar.
    pub async fn harvest_conversation(
        self: &Arc<Self>,
        agent_id: &str,
        summary_note: Option<String>,
        append_to_workspace_board: bool,
        actor: Option<&str>,
    ) -> anyhow::Result<(String, Option<String>)> {
        let aid = agent_id.to_string();
        let (ag, fallback_reply, ws_opt) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let ag = s
                    .get_agent(&aid)?
                    .ok_or_else(|| anyhow::anyhow!("agent `{aid}` not found"))?;
                let reply = s.last_assistant_message_text(&aid).ok().flatten();
                let ws = s.get_workspace(&ag.workspace_id).ok().flatten();
                Ok((ag, reply, ws))
            })
            .await?;

        if ag.is_personal_router() {
            anyhow::bail!("cannot harvest/archive the canonical Personal Router session");
        }

        let summary = summary_note
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .or_else(|| {
                ag.task_summary
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned)
            })
            .or_else(|| {
                fallback_reply.map(|r| {
                    let collapsed = r.split_whitespace().collect::<Vec<_>>().join(" ");
                    if collapsed.chars().count() <= 240 {
                        collapsed
                    } else {
                        let mut s: String = collapsed.chars().take(239).collect();
                        s.push('…');
                        s
                    }
                })
            })
            .unwrap_or_else(|| format!("Completed `{}`", ag.title));

        let ws_id = ag.workspace_id.clone();
        if append_to_workspace_board && ws_opt.as_ref().is_some_and(|w| w.is_curated) {
            let handle = ag.handle.as_deref().unwrap_or("peer");
            let entry_line = format!("- **@{handle} ({})**: {summary}", ag.title);
            let existing_board = self.get_workspace_board(&ws_id).ok();
            let merged_findings = match existing_board {
                Some(ref b) => {
                    // Append to existing `## Findings` without clobbering prior findings in this phase
                    let updated = upsert_markdown_section(
                        &b.content,
                        "Findings",
                        &Self::append_finding_line(&b.content, &entry_line),
                    );
                    Some(updated)
                }
                None => None,
            };
            if let Some(full_md) = merged_findings {
                let _ = self.update_workspace_board(
                    &ws_id,
                    &full_md,
                    None,
                    actor.or(Some("router")),
                    None,
                );
            }
        }

        self.archive_agent(agent_id).await?;
        Ok((summary, Some(ws_id)))
    }

    pub(super) fn append_finding_line(board_md: &str, entry_line: &str) -> String {
        let mut in_findings = false;
        let mut kept = Vec::new();
        for line in board_md.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("## ") {
                if in_findings {
                    break;
                }
                if rest.trim().eq_ignore_ascii_case("findings") {
                    in_findings = true;
                    continue;
                }
            } else if in_findings && trimmed.starts_with("# ") {
                break;
            } else if in_findings {
                let body = trimmed.trim_start_matches(['-', '*', '•']).trim();
                if !trimmed.is_empty()
                    && !body
                        .to_ascii_lowercase()
                        .starts_with("(record review findings")
                {
                    kept.push(line.to_string());
                }
            }
        }
        kept.push(entry_line.to_string());
        kept.join("\n")
    }

    pub async fn move_agent_to_workspace(
        &self,
        agent_id: &str,
        target_workspace_id: Option<String>,
        new_workspace_title: Option<String>,
    ) -> anyhow::Result<AgentSummary> {
        self.move_agent_to_workspace_v2(agent_id, target_workspace_id, new_workspace_title, false)
            .await
    }

    pub async fn move_agent_to_workspace_v2(
        &self,
        agent_id: &str,
        target_workspace_id: Option<String>,
        new_workspace_title: Option<String>,
        make_unclassified: bool,
    ) -> anyhow::Result<AgentSummary> {
        let aid = agent_id.to_string();
        let (agent, old_ws) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let ag = s
                    .get_agent(&aid)?
                    .ok_or_else(|| anyhow::anyhow!("agent `{aid}` not found"))?;
                let old_ws = s.get_workspace(&ag.workspace_id).ok().flatten();
                Ok((ag, old_ws))
            })
            .await?;
        let target_ws = if make_unclassified {
            self.create_workspace_v2(CreateWorkspaceSpec {
                source_cwd: agent.cwd.clone(),
                title: Some(agent.title.clone()),
                worktree_branch: None,
                base_ref: None,
                isolation: WorkspaceIsolation::Local,
                worktree_mode: WorktreeCreateMode::BranchOff,
                pr_number: None,
                parent_workspace_id: None,
                background: agent.background,
                project_root: old_ws.and_then(|w| w.project_root),
                mission_goal: None,
                allow_reuse_existing: false,
                is_curated: false,
            })
            .await?
        } else {
            match target_workspace_id {
                Some(ref ws_id) if !ws_id.trim().is_empty() => {
                    let ws_id_owned = ws_id.clone();
                    self.try_store(move |s| -> anyhow::Result<WorkspaceSummary> {
                        let ws = s.get_workspace(&ws_id_owned)?.ok_or_else(|| {
                            anyhow::anyhow!("workspace `{ws_id_owned}` not found")
                        })?;
                        if !ws.is_curated {
                            Ok(s.set_workspace_curated(&ws.workspace_id, true)?
                                .unwrap_or(ws))
                        } else {
                            Ok(ws)
                        }
                    })
                    .await?
                }
                _ => {
                    let title = new_workspace_title
                        .filter(|s| !s.trim().is_empty())
                        .unwrap_or_else(|| agent.title.clone());
                    self.create_workspace_v2(CreateWorkspaceSpec {
                        source_cwd: agent.cwd.clone(),
                        title: Some(title),
                        worktree_branch: None,
                        base_ref: None,
                        isolation: WorkspaceIsolation::Local,
                        worktree_mode: WorktreeCreateMode::BranchOff,
                        pr_number: None,
                        parent_workspace_id: None,
                        background: agent.background,
                        project_root: old_ws.and_then(|w| w.project_root),
                        mission_goal: None,
                        allow_reuse_existing: false,
                        is_curated: true,
                    })
                    .await?
                }
            }
        };

        // Ensure unique handle in the destination workspace and move atomically off the async thread
        let aid_move = agent_id.to_string();
        let target_ws_id = target_ws.workspace_id.clone();
        let target_ws_title = target_ws.title.clone();
        let target_ws_curated = target_ws.is_curated;
        let (updated, peer_ev_opt, refreshed_ws_opt) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let dest_peers: Vec<AgentSummary> = s
                    .list_agents_filtered(Some(&target_ws_id), false, false, None)
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|p| p.agent_id != aid_move)
                    .collect();
                let next_handle = allocate_unique_handle(
                    agent.handle.as_deref(),
                    agent.provider,
                    None,
                    Some(&agent.title),
                    &dest_peers,
                );
                let _ = s.set_agent_handle(&aid_move, Some(&next_handle));
                let updated = s
                    .move_agent_to_workspace(&aid_move, &target_ws_id, true)?
                    .ok_or_else(|| anyhow::anyhow!("agent `{aid_move}` not found"))?;
                let peer_ev = if target_ws_curated {
                    s.append_workspace_event(
                        &target_ws_id,
                        Some(&aid_move),
                        Some(&next_handle),
                        WorkspaceEventKind::PeerJoined,
                        &format!("@{next_handle} joined workspace `{target_ws_title}`"),
                        None,
                    )
                    .ok()
                } else {
                    None
                };
                let refreshed_ws = s.get_workspace(&target_ws_id).ok().flatten();
                Ok((updated, peer_ev, refreshed_ws))
            })
            .await?;
        // Reset cached roster state so next turn reflects the new workspace peers
        self.slots.with_existing_state_mut(agent_id, |st| {
            st.roster_state = None;
        });
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(updated.clone()));
        if let Some(ev) = peer_ev_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceEventRecorded(ev));
        }
        if let Some(refreshed_ws) = refreshed_ws_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceUpdated(refreshed_ws));
        }
        if agent.workspace_id != updated.workspace_id {
            self.auto_resolve_stale_workspace_conflicts(
                &agent.workspace_id,
                "Conflicting peer moved out of workspace",
            )
            .await;
            self.reconcile_workspace_watch(&agent.workspace_id).await;
            self.reconcile_workspace_watch(&updated.workspace_id).await;
        }
        Ok(updated)
    }

    pub async fn organize_project_workspaces(
        self: &Arc<Self>,
        request_id: Option<Uuid>,
        project_root: &str,
        agent_ids: Vec<String>,
        auto_apply: bool,
    ) -> anyhow::Result<WorkspaceOrganizeEvent> {
        crate::workspace_organizer::organize_project_workspaces(
            self,
            request_id,
            project_root,
            agent_ids,
            auto_apply,
        )
        .await
    }

    pub async fn compact_agent(&self, agent_id: &str, threshold: Option<u8>) -> anyhow::Result<()> {
        self.compact_agent_inner(agent_id, threshold, None, None, None)
            .await
    }

    pub async fn compact_agent_with_options(
        self: &Arc<Self>,
        agent_id: &str,
        threshold: Option<u8>,
        focus: Option<String>,
        follow_up_prompt: Option<String>,
    ) -> anyhow::Result<()> {
        self.compact_agent_inner(agent_id, threshold, focus, follow_up_prompt, Some(self))
            .await
    }

    async fn compact_agent_inner(
        &self,
        agent_id: &str,
        threshold: Option<u8>,
        focus: Option<String>,
        follow_up_prompt: Option<String>,
        arc_self: Option<&Arc<Self>>,
    ) -> anyhow::Result<()> {
        let id = agent_id.to_owned();
        let home = self.home_dir.clone();
        let telemetry = self.latest_single_call_prompt_tokens(agent_id).await;
        let (agent, pct, last_prompt) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let ag = s
                    .get_agent(&id)?
                    .ok_or_else(|| anyhow::anyhow!("unknown agent"))?;
                let pct = if threshold.is_some() {
                    crate::usage::compute_context_occupancy(
                        s,
                        &home,
                        &crate::resolve_user_home(),
                        &id,
                        telemetry,
                    )?
                    .occupancy_percent
                } else {
                    100.
                };
                let last_prompt = s.latest_user_prompt_seq(&id)?;
                Ok((ag, pct, last_prompt))
            })
            .await?;
        let busy = {
            let pending = self.pending_permissions.read().await;
            pending.keys().any(|(aid, _)| aid == agent_id)
                || self.pending_questions.read().await.contains_key(agent_id)
                || self
                    .evaluating_permissions
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .iter()
                    .any(|(aid, _)| aid == agent_id)
        };
        let cooldown = if threshold.is_some() {
            self.slots
                .with_existing_state(agent_id, |st| {
                    st.last_compaction.is_some_and(|(t, seq)| {
                        seq == last_prompt || t.elapsed() < std::time::Duration::from_secs(300)
                    })
                })
                .unwrap_or(false)
        } else {
            false
        };
        anyhow::ensure!(
            crate::usage::may_compact(
                &agent.status,
                busy || agent.attention == AttentionState::Permission,
                cooldown,
                pct,
                threshold
            ) && agent.archived_at.is_none()
                && agent.queued_prompts.is_empty(),
            "agent is ineligible for compaction"
        );
        let tx = self
            .live_agent_tx(agent_id)
            .await
            .ok_or_else(|| anyhow::anyhow!("agent is offline"))?;
        let aid = agent_id.to_string();
        let clean_focus = focus
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let clean_follow_up = follow_up_prompt
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let native = matches!(
            agent.provider,
            ProviderKind::Codex
                | ProviderKind::ClaudeCode
                | ProviderKind::Pi
                | ProviderKind::Antigravity
        );
        if native {
            let mut pre_sub = clean_follow_up
                .as_ref()
                .zip(arc_self)
                .map(|_| self.broadcast_tx.subscribe());
            let compact_cmd = match clean_focus {
                Some(ref f) => format!("/compact {f}"),
                None => "/compact".into(),
            };
            tx.try_send(DriverCommand::SendPrompt {
                turn_id: Uuid::new_v4().to_string(),
                prompt: compact_cmd,
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Agent,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })?;
            if let (Some(follow_up), Some(orch_arc), Some(mut rx)) =
                (clean_follow_up.clone(), arc_self.cloned(), pre_sub.take())
            {
                let aid_bg = aid.clone();
                tokio::spawn(async move {
                    let deadline =
                        tokio::time::Instant::now() + std::time::Duration::from_secs(180);
                    let mut saw_busy = false;
                    loop {
                        let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
                        if rem.is_zero() {
                            return;
                        }
                        match tokio::time::timeout(rem, rx.recv()).await {
                            Ok(Ok(DaemonBroadcast::TimelineLive(ev)))
                                if ev.agent_id == aid_bg
                                    && matches!(
                                        &ev.payload,
                                        TimelinePayload::Notice { level, .. } if level == "compaction"
                                    ) =>
                            {
                                break;
                            }
                            Ok(Ok(DaemonBroadcast::AgentUpdated(ag))) if ag.agent_id == aid_bg => {
                                if ag.status.is_foreground_busy() {
                                    saw_busy = true;
                                } else if saw_busy && matches!(ag.status, AgentStatus::Idle) {
                                    break;
                                }
                            }
                            Ok(Err(tokio::sync::broadcast::error::RecvError::Closed)) => return,
                            _ => {}
                        }
                    }
                    let _ = orch_arc
                        .send_prompt_with_options(
                            &aid_bg,
                            follow_up,
                            None,
                            Vec::new(),
                            ActiveTurnBehavior::Queue,
                            None,
                        )
                        .await;
                });
            }
        } else {
            self.stop_and_wait_driver(agent_id).await;
            let id = agent_id.to_owned();
            self.try_store(move |s| s.clear_context_for_handoff(&id))
                .await?;
            self.record_context_telemetry(agent_id, 0, None, Utc::now().timestamp_millis())
                .await;
        }
        self.slots.with_state_mut(&aid, |st| {
            st.last_compaction = Some((std::time::Instant::now(), last_prompt));
        });
        if agent.is_personal_router()
            && let Some(router) = self.personal_router().await
        {
            router.reset_fleet_context_state().await;
        }
        let ev = self
            .try_store(move |s| -> anyhow::Result<_> {
                s.append_audit_event(
                    "compaction",
                    "dispatch",
                    "daemon",
                    Some(&aid),
                    "requested",
                    &serde_json::Value::Null,
                )?;
                let epoch = s
                    .get_agent(&aid)
                    .ok()
                    .flatten()
                    .map(|a| u32::try_from(a.timeline_epoch.max(1)).unwrap_or(u32::MAX))
                    .unwrap_or(1);
                Ok(s.append_timeline_event(
                    &aid,
                    epoch,
                    None,
                    TimelinePayload::Notice {
                        level: if native {
                            "compaction_live".into()
                        } else {
                            "compaction".into()
                        },
                        message: if native {
                            "Compacting context…".into()
                        } else {
                            "Context compacted for summary handoff on the next turn".into()
                        },
                    },
                )?)
            })
            .await?;
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::TimelineLive(ev.into()));
        if !native && let (Some(follow_up), Some(orch_arc)) = (clean_follow_up, arc_self) {
            let _ = orch_arc
                .send_prompt_with_options(
                    agent_id,
                    follow_up,
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Queue,
                    None,
                )
                .await;
        }
        Ok(())
    }

    pub async fn summarize_agent(self: &Arc<Self>, agent_id: &str) -> anyhow::Result<AgentSummary> {
        crate::workspace_organizer::summarize_agent_context(self, agent_id).await
    }

    pub async fn merge_workspaces(
        &self,
        source_workspace_id: &str,
        target_workspace_id: &str,
    ) -> anyhow::Result<usize> {
        let src_id = source_workspace_id.to_string();
        let dst_id = target_workspace_id.to_string();
        let (src_ws, dst_ws, src_agents, src_board_opt) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let src_ws = s
                    .get_workspace(&src_id)?
                    .ok_or_else(|| anyhow::anyhow!("source workspace `{src_id}` not found"))?;
                let dst_ws = s
                    .get_workspace(&dst_id)?
                    .ok_or_else(|| anyhow::anyhow!("target workspace `{dst_id}` not found"))?;
                let src_agents = s.list_agents_filtered(Some(&src_id), false, true, None)?;
                let mut dst_peers = s.list_agents_filtered(Some(&dst_id), false, false, None)?;
                for ag in &src_agents {
                    let unique_handle = allocate_unique_handle(
                        ag.handle.as_deref(),
                        ag.provider,
                        None,
                        Some(&ag.title),
                        &dst_peers,
                    );
                    let _ = s.set_agent_handle(&ag.agent_id, Some(&unique_handle));
                    let mut moved_copy = ag.clone();
                    moved_copy.handle = Some(unique_handle);
                    dst_peers.push(moved_copy);
                }
                let src_board = s
                    .get_workspace_board(&src_id)
                    .ok()
                    .flatten()
                    .filter(|b| !b.content.trim().is_empty());
                Ok((src_ws, dst_ws, src_agents, src_board))
            })
            .await?;

        for ag in &src_agents {
            self.slots.with_existing_state_mut(&ag.agent_id, |st| {
                st.roster_state = None;
            });
        }
        // Merge non-empty source board into target board if present (via blocking pool)
        if let Some(src_board) = src_board_opt {
            let dst_id_b = target_workspace_id.to_string();
            let home_b = self.home_dir.clone();
            let bcast_b = self.broadcast_tx.clone();
            let store_b = Arc::clone(&self.store);
            let section_name = format!("Merged from {}", src_ws.title);
            let board_content = src_board.content;
            let _ = with_store(&store_b, move |s| {
                if let Ok(Some(ws)) = s.get_workspace(&dst_id_b) {
                    let target_disk_path = board_file_path(&home_b, &dst_id_b)
                        .to_string_lossy()
                        .to_string();
                    if let Ok(Ok(snap)) = s.upsert_workspace_board_with_cas(
                        &dst_id_b,
                        None,
                        Some("workspace"),
                        Some(&target_disk_path),
                        |existing_content| {
                            let base =
                                existing_content.map(ToOwned::to_owned).unwrap_or_else(|| {
                                    default_board_template(&ws.title, ws.mission_goal.as_deref())
                                });
                            upsert_markdown_section(&base, &section_name, &board_content)
                        },
                    ) {
                        let _ = write_board_file(&home_b, &dst_id_b, &snap.content);
                        let _ = bcast_b.send(DaemonBroadcast::WorkspaceBoardUpdated(snap.clone()));
                        if let Ok(ev) = s.append_workspace_event(
                            &dst_id_b,
                            None,
                            Some("workspace"),
                            WorkspaceEventKind::BoardUpdated,
                            &format!(
                                "Updated Shared Board section `{section_name}` (rev {})",
                                snap.revision
                            ),
                            None,
                        ) {
                            let _ = bcast_b.send(DaemonBroadcast::WorkspaceEventRecorded(ev));
                        }
                        if let Ok(Some(updated_ws)) = s.get_workspace(&dst_id_b) {
                            let _ = bcast_b.send(DaemonBroadcast::WorkspaceUpdated(updated_ws));
                        }
                    }
                }
            })
            .await;
        }

        let src_id_m = source_workspace_id.to_string();
        let dst_id_m = target_workspace_id.to_string();
        let src_title = src_ws.title;
        let dst_title = dst_ws.title;
        let moved_agent_ids: Vec<String> = src_agents.into_iter().map(|a| a.agent_id).collect();
        let (moved, merge_ev_opt, updated_agents, updated_src, updated_dst) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let moved = s.merge_workspaces(&src_id_m, &dst_id_m)?;
                let merge_ev = s
                    .append_workspace_event(
                        &dst_id_m,
                        None,
                        None,
                        WorkspaceEventKind::WorkspaceMerged,
                        &format!(
                            "Merged workspace `{src_title}` ({moved} peer(s)) into `{dst_title}`"
                        ),
                        None,
                    )
                    .ok();
                let mut updated_agents = Vec::new();
                for aid in moved_agent_ids {
                    if let Ok(Some(updated)) = s.get_agent(&aid) {
                        updated_agents.push(updated);
                    }
                }
                let updated_src = s.get_workspace(&src_id_m).ok().flatten();
                let updated_dst = s.get_workspace(&dst_id_m).ok().flatten();
                Ok((moved, merge_ev, updated_agents, updated_src, updated_dst))
            })
            .await?;
        if let Some(ev) = merge_ev_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceEventRecorded(ev));
        }
        for updated in updated_agents {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        if let Some(updated_src) = updated_src {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceUpdated(updated_src));
        }
        if let Some(updated_dst) = updated_dst {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceUpdated(updated_dst));
        }
        Ok(moved)
    }

    pub fn dismiss_cluster_suggestion(&self, agent_id: &str) -> anyhow::Result<()> {
        if let Some(updated) = self.store.set_agent_cluster_suggestion(agent_id, None)? {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        Ok(())
    }

    /// Resolve a sibling peer inside `workspace_id` by `@handle`, `agent_id`, historical handle
    /// aliases (`orbit.handle_aliases`), or case-insensitive title substring.
    pub fn resolve_peer_in_workspace(
        &self,
        workspace_id: &str,
        target: &str,
    ) -> anyhow::Result<Option<AgentSummary>> {
        let clean = target.trim().trim_start_matches('@');
        if clean.is_empty() {
            return Ok(None);
        }
        let peers = self
            .store
            .list_agents_filtered(Some(workspace_id), false, true, None)?;
        if let Some(exact_id) = peers.iter().find(|a| a.agent_id == clean) {
            return Ok(Some(exact_id.clone()));
        }
        if let Some(exact_handle) = peers.iter().find(|a| {
            a.handle
                .as_deref()
                .is_some_and(|h| h.eq_ignore_ascii_case(clean))
        }) {
            return Ok(Some(exact_handle.clone()));
        }
        let sanitized = crate::workspace_cluster::sanitize_handle(clean);
        if !sanitized.is_empty()
            && let Some(norm_handle) = peers.iter().find(|a| {
                a.handle
                    .as_deref()
                    .is_some_and(|h| h.eq_ignore_ascii_case(&sanitized))
            })
        {
            return Ok(Some(norm_handle.clone()));
        }
        if let Some(alias_match) = peers.iter().find(|a| {
            a.labels
                .get(orbit_store::LABEL_HANDLE_ALIASES)
                .is_some_and(|raw| {
                    raw.split(',')
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .any(|alias| {
                            alias.eq_ignore_ascii_case(clean)
                                || (!sanitized.is_empty()
                                    && (alias.eq_ignore_ascii_case(&sanitized)
                                        || crate::workspace_cluster::sanitize_handle(alias)
                                            .eq_ignore_ascii_case(&sanitized)))
                        })
                })
        }) {
            return Ok(Some(alias_match.clone()));
        }
        let lower = clean.to_ascii_lowercase();
        Ok(peers
            .into_iter()
            .find(|a| a.title.to_ascii_lowercase().contains(&lower)))
    }

    pub(super) async fn send_conflict_steer_if_active(&self, target_agent_id: &str, body: String) {
        let tid = target_agent_id.to_string();
        let Ok(Some(ag)) = self.try_store(move |s| s.get_agent(&tid)).await else {
            return;
        };
        if ag.archived_at.is_some()
            || ag.background
            || !matches!(
                ag.status,
                AgentStatus::Running { .. } | AgentStatus::AutonomousWakeup { .. }
            )
        {
            return;
        }
        let Some(delivery) = self.message_delivery().await else {
            return;
        };
        let _ = delivery
            .enqueue(QueuedAgentMessage {
                recipient_id: target_agent_id.to_string(),
                message_id: format!("cr_{}", Uuid::new_v4().simple()),
                source: AgentPromptSource {
                    kind: AgentMessageKind::FinishNotification,
                    source_agent_id: None,
                    source_host_id: Some(self.host_id.clone()),
                    source_title: Some("Conflict Radar".to_string()),
                    event: Some("conflict_warning".to_string()),
                    permission_context: None,
                },
                body,
                active_turn_behavior: ActiveTurnBehavior::Steer,
                session_mode: None,
                unarchive: false,
            })
            .await;
    }

    pub(super) async fn check_conflict_cooldown(
        &self,
        workspace_id: &str,
        key_suffix: &str,
        cooldown_secs: u64,
    ) -> bool {
        let key = (workspace_id.to_string(), key_suffix.to_string());
        let mut guard = self.conflict_cooldowns.write().await;
        let now = std::time::Instant::now();
        guard.retain(|_, prev| now.duration_since(*prev) < Duration::from_secs(120));
        match guard.get(&key) {
            Some(prev) if now.duration_since(*prev) < Duration::from_secs(cooldown_secs) => false,
            _ => {
                guard.insert(key, now);
                true
            }
        }
    }

    /// Resolve active Conflict Radar alert(s) in `workspace_id`.
    ///
    /// - `file_path = Some(path)`: resolves active warning(s) matching `path` (normalized for
    ///   POSIX/Windows paths).
    /// - `file_path = None` (or blank): resolves all active warnings in `workspace_id`.
    /// - Idempotent: if no matching active unresolved warning exists, returns `Ok(None)` without
    ///   appending duplicate resolution events.
    pub async fn resolve_workspace_conflict(
        &self,
        workspace_id: &str,
        file_path: Option<&str>,
        resolution: Option<&str>,
        resolved_by: Option<&str>,
        resolver_agent_id: Option<&str>,
    ) -> anyhow::Result<Option<WorkspaceEventRecord>> {
        let ws_id = workspace_id.trim().to_string();
        anyhow::ensure!(!ws_id.is_empty(), "workspace_id is required");
        let raw_file = file_path
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        let clean_resolution = resolution
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.chars().take(240).collect::<String>());
        let actor = resolved_by
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("user")
            .to_string();
        let aid_opt = resolver_agent_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);

        let ws_id_s = ws_id.clone();
        let actor_s = actor.clone();
        let aid_s = aid_opt.clone();
        let (event_opt, cleared_path_key, ws_agent_ids) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let ws = s
                    .get_workspace(&ws_id_s)?
                    .ok_or_else(|| anyhow::anyhow!("workspace `{ws_id_s}` not found"))?;
                let events = s.list_active_workspace_events(&ws_id_s, 200)?;
                let active =
                    orbit_protocol::compute_active_workspace_conflicts(&events, 0, None, false);
                if active.is_empty() {
                    return Ok((None, None, Vec::new()));
                }

                let target_norm_path: Option<String> = if let Some(ref raw) = raw_file {
                    let norm = crate::platform::normalize_workspace_file_path(raw, &ws.cwd);
                    let target_key = orbit_protocol::conflict_file_path_key(&norm, cfg!(windows));
                    // Prefer the exact `file_path` stored on the matching active warning so
                    // case-folding on Windows resolves the warning cleanly across all clients.
                    let matched_exact = active.iter().find_map(|ev| {
                        let fp = ev.file_path.as_deref()?;
                        let k = orbit_protocol::conflict_file_path_key(fp, cfg!(windows));
                        (k == target_key).then(|| fp.to_string())
                    });
                    let Some(resolved_path) = matched_exact else {
                        return Ok((None, None, Vec::new()));
                    };
                    Some(resolved_path)
                } else {
                    None
                };

                let summary = match (&target_norm_path, &clean_resolution) {
                    (Some(p), Some(note)) => {
                        format!("Resolved conflict on `{p}`: {note}")
                    }
                    (Some(p), None) => format!("Resolved conflict on `{p}`"),
                    (None, Some(note)) => format!("Resolved workspace conflicts: {note}"),
                    (None, None) => "Resolved workspace conflicts".to_string(),
                };

                let ev = s.append_workspace_event(
                    &ws_id_s,
                    aid_s.as_deref(),
                    Some(&actor_s),
                    WorkspaceEventKind::ConflictResolved,
                    &summary,
                    target_norm_path.as_deref(),
                )?;
                let peer_ids: Vec<String> = s
                    .list_agents_filtered(Some(&ws_id_s), true, true, None)
                    .unwrap_or_default()
                    .into_iter()
                    .map(|a| a.agent_id)
                    .collect();
                let key_out = target_norm_path
                    .as_deref()
                    .map(|p| orbit_protocol::conflict_file_path_key(p, cfg!(windows)));
                Ok((Some(ev), key_out, peer_ids))
            })
            .await?;

        if let Some(ev) = event_opt {
            // Clear matching cooldown entries so a brand new future conflict re-triggers promptly.
            {
                let mut guard = self.conflict_cooldowns.write().await;
                match cleared_path_key {
                    Some(ref path_key) => {
                        let xwt_key = format!("xwt:{path_key}");
                        guard
                            .retain(|(w, k), _| !(w == &ws_id && (k == path_key || k == &xwt_key)));
                    }
                    None => {
                        guard.retain(|(w, _), _| w != &ws_id);
                    }
                }
            }
            for pid in ws_agent_ids {
                self.slots.with_existing_state_mut(&pid, |st| {
                    st.roster_state = None;
                });
            }
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceEventRecorded(ev.clone()));
            Ok(Some(ev))
        } else {
            Ok(None)
        }
    }

    /// Automatically resolve stale Conflict Radar alerts when a peer leaves a workspace
    /// (archived, killed, or moved) so <= 1 active peer remains in the workspace (or in a
    /// conflicted shared checkout).
    pub(super) async fn auto_resolve_stale_workspace_conflicts(
        &self,
        workspace_id: &str,
        reason: &str,
    ) {
        let ws_id = workspace_id.trim().to_string();
        if ws_id.is_empty() {
            return;
        }
        let ws_id_s = ws_id.clone();
        let Ok((active_conflicts, active_peers)) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let events = s.list_active_workspace_events(&ws_id_s, 200)?;
                let active =
                    orbit_protocol::compute_active_workspace_conflicts(&events, 0, None, false);
                if active.is_empty() {
                    return Ok((Vec::new(), Vec::new()));
                }
                let peers: Vec<AgentSummary> = s
                    .list_agents_filtered(Some(&ws_id_s), false, false, None)
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|a| {
                        a.archived_at.is_none()
                            && !a.background
                            && !matches!(a.status, AgentStatus::Closed)
                    })
                    .collect();
                Ok((active, peers))
            })
            .await
        else {
            return;
        };
        if active_conflicts.is_empty() {
            return;
        }
        // If <= 1 live peer remains in the entire workspace, no multi-peer file conflict can remain.
        if active_peers.len() <= 1 {
            let _ = self
                .resolve_workspace_conflict(&ws_id, None, Some(reason), Some("system"), None)
                .await;
            return;
        }
        // Check if any remaining pair of live peers still share the same checkout directory.
        let mut cwd_counts: std::collections::HashMap<String, usize> =
            std::collections::HashMap::new();
        for p in &active_peers {
            let key = crate::platform::normalize_workspace_cwd_key(&p.cwd);
            if !key.is_empty() {
                *cwd_counts.entry(key).or_insert(0) += 1;
            }
        }
        let any_shared_checkout = cwd_counts.values().any(|&c| c > 1);
        if !any_shared_checkout {
            // Only resolve same-checkout warnings (`Conflict Radar: ... in the same checkout`),
            // keeping cross-worktree warnings intact until merged via `handoff_worktree` or resolved.
            for ev in active_conflicts {
                if ev.summary.contains("in the same checkout")
                    && let Some(fp) = ev.file_path.as_deref()
                {
                    let _ = self
                        .resolve_workspace_conflict(
                            &ws_id,
                            Some(fp),
                            Some(reason),
                            Some("system"),
                            None,
                        )
                        .await;
                }
            }
        }
    }

    /// Track file edits inside a Mission Workspace and emit live Conflict Radar alerts:
    /// - Same-directory edits within 10m emit `ConflictWarning` + UI Notice + active `Steer`
    ///   (strictly to currently `Running` / `AutonomousWakeup` peers — never wakes `Idle` agents).
    /// - Cross-worktree edits on the same path emit an early-warning `ConflictWarning` + active `Steer`.
    pub async fn record_file_edit_and_check_conflict(&self, agent_id: &str, raw_path: &str) {
        let trimmed = raw_path.trim().to_string();
        if trimmed.is_empty() {
            return;
        }
        let aid = agent_id.to_string();
        let Ok(Some((agent, norm_path, edit_ev_opt, same_dir_peers, cross_wt_peers))) = self
            .with_store(move |s| {
                let agent = s.get_agent(&aid).ok().flatten()?;
                if agent.background {
                    return None;
                }
                let norm_path =
                    crate::platform::normalize_workspace_file_path(&trimmed, &agent.cwd);
                if norm_path.is_empty() {
                    return None;
                }

                let handle = agent.handle.as_deref().unwrap_or("peer");
                let edit_ev = s
                    .append_workspace_event(
                        &agent.workspace_id,
                        Some(&aid),
                        Some(handle),
                        WorkspaceEventKind::FileEdited,
                        &format!("@{handle} edited `{norm_path}`"),
                        Some(&norm_path),
                    )
                    .ok();

                let since = Utc::now() - chrono::Duration::minutes(10);
                let other_editors = s
                    .recent_workspace_file_editors(&agent.workspace_id, &norm_path, &aid, since)
                    .unwrap_or_default();
                let mut same_dir_peers: Vec<(String, String)> = Vec::new();
                let mut cross_wt_peers: Vec<(String, String)> = Vec::new();
                for (other_id, other_handle) in other_editors {
                    if let Ok(Some(other_ag)) = s.get_agent(&other_id)
                        && other_ag.archived_at.is_none()
                        && !other_ag.background
                        && !matches!(other_ag.status, AgentStatus::Closed)
                    {
                        let label = other_handle
                            .or(other_ag.handle)
                            .unwrap_or_else(|| other_ag.title.clone());
                        if crate::platform::workspace_cwds_equivalent(&other_ag.cwd, &agent.cwd) {
                            same_dir_peers.push((other_id, label));
                        } else {
                            cross_wt_peers.push((other_id, label));
                        }
                    }
                }
                Some((agent, norm_path, edit_ev, same_dir_peers, cross_wt_peers))
            })
            .await
        else {
            return;
        };
        if let Some(ev) = edit_ev_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceEventRecorded(ev));
        }
        if same_dir_peers.is_empty() && cross_wt_peers.is_empty() {
            return;
        }
        let handle = agent.handle.as_deref().unwrap_or("peer");
        let cooldown_path_key = orbit_protocol::conflict_file_path_key(&norm_path, cfg!(windows));

        if !same_dir_peers.is_empty()
            && self
                .check_conflict_cooldown(&agent.workspace_id, &cooldown_path_key, 60)
                .await
        {
            let others_str = same_dir_peers
                .iter()
                .map(|(_, h)| format!("@{h}"))
                .collect::<Vec<_>>()
                .join(", ");
            let msg = format!(
                "Conflict Radar: @{handle} and {others_str} both edited `{norm_path}` in the same checkout (`{}`). Unless hard-blocked, isolate one track into its own git worktree via `orbit_agent(action=\"fork\", worktree=true, branch=..., initial_prompt=...)` or `spawn_workspace_peer(worktree=true, ...)` and continue in parallel; rebase/merge via `handoff_worktree` later. Once coordinated, isolated, or merged, clear this alert via `orbit_workspace(action=\"resolve_conflict\", file_path=\"{norm_path}\", resolution=\"...\")`.",
                agent.cwd
            );
            let ws_id_c = agent.workspace_id.clone();
            let aid_c = agent_id.to_string();
            let handle_c = handle.to_string();
            let msg_c = msg.clone();
            let norm_c = norm_path.clone();
            if let Ok((ws_ev_opt, notice_ev_opt)) = self
                .with_store(move |s| {
                    let ws_ev = s
                        .append_workspace_event(
                            &ws_id_c,
                            Some(&aid_c),
                            Some(&handle_c),
                            WorkspaceEventKind::ConflictWarning,
                            &msg_c,
                            Some(&norm_c),
                        )
                        .ok();
                    let notice_ev = s
                        .append_timeline_event(
                            &aid_c,
                            1,
                            None,
                            TimelinePayload::Notice {
                                level: "warning".into(),
                                message: msg_c,
                            },
                        )
                        .ok();
                    (ws_ev, notice_ev)
                })
                .await
            {
                if let Some(ev) = ws_ev_opt {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::WorkspaceEventRecorded(ev));
                }
                if let Some(notice_ev) = notice_ev_opt {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::TimelineLive(notice_ev.into()));
                }
            }
            self.send_conflict_steer_if_active(agent_id, msg.clone())
                .await;
            for (other_id, _) in &same_dir_peers {
                self.send_conflict_steer_if_active(other_id, msg.clone())
                    .await;
            }
        }

        if !cross_wt_peers.is_empty()
            && self
                .check_conflict_cooldown(
                    &agent.workspace_id,
                    &format!("xwt:{cooldown_path_key}"),
                    120,
                )
                .await
        {
            let others_str = cross_wt_peers
                .iter()
                .map(|(_, h)| format!("@{h}"))
                .collect::<Vec<_>>()
                .join(", ");
            let msg = format!(
                "Cross-worktree conflict heads-up: @{handle} and {others_str} both edited `{norm_path}` in separate checkouts. Align contracts on `workspace_board` and merge with `handoff_worktree(allow_three_way_conflicts=true)`. Once resolved or merged, clear this alert via `orbit_workspace(action=\"resolve_conflict\", file_path=\"{norm_path}\", resolution=\"...\")`."
            );
            let ws_id_c = agent.workspace_id.clone();
            let aid_c = agent_id.to_string();
            let handle_c = handle.to_string();
            let msg_c = msg.clone();
            let norm_c = norm_path.clone();
            if let Ok(Some(ev)) = self
                .with_store(move |s| {
                    s.append_workspace_event(
                        &ws_id_c,
                        Some(&aid_c),
                        Some(&handle_c),
                        WorkspaceEventKind::ConflictWarning,
                        &msg_c,
                        Some(&norm_c),
                    )
                    .ok()
                })
                .await
            {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::WorkspaceEventRecorded(ev));
            }
            self.send_conflict_steer_if_active(agent_id, msg.clone())
                .await;
            for (other_id, _) in &cross_wt_peers {
                self.send_conflict_steer_if_active(other_id, msg.clone())
                    .await;
            }
        }
    }
}
