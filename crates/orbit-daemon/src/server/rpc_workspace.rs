use std::path::PathBuf;
use std::sync::Arc;

use orbit_protocol::{MeshScope, WireMessage};
use orbit_providers::catalogs_to_model_map;
use orbit_store::ReceiptOutcome;
use tokio::sync::mpsc;

use crate::DaemonRuntime;
use crate::git::{self, compute_git_diff, inspect_git_status, list_workspace_files};
use crate::manager::CreateWorkspaceSpec;
use crate::server::auth::SessionAuth;
use crate::server::session::{SessionContext, SessionFrame, rpc_err, run_blocking_store};
use crate::server::upgrade::{
    authorize_git_repo_root_mutation, authorize_workspace_mutation_cwd, expand_host_path,
    hash_payload, inspect_git_status_for_request_cwd,
};
use crate::workspace_files::{
    create_workspace_entry, delete_workspace_entry, rename_workspace_entry, write_workspace_file,
};

#[allow(clippy::too_many_lines, clippy::too_many_arguments)]
pub(crate) async fn handle_wire_rpc_workspace_and_git(
    runtime: &Arc<DaemonRuntime>,
    session: &SessionContext,
    auth: &SessionAuth,
    session_scope: &mut Option<MeshScope>,
    req: WireMessage,
    use_zstd: &mut bool,
    out_tx: &mpsc::Sender<SessionFrame>,
) -> Result<Option<WireMessage>, Box<WireMessage>> {
    let reply = match req {
        WireMessage::Hello {
            supports_zstd,
            mesh_id,
            mesh_hosts,
            ..
        } => {
            *use_zstd = supports_zstd;
            match auth {
                SessionAuth::MeshToken { scope, .. } => {
                    let req_scope = mesh_id
                        .as_deref()
                        .and_then(|mid| MeshScope::new(mid, mesh_hosts.clone().unwrap_or_default()))
                        .or_else(|| {
                            mesh_hosts
                                .as_ref()
                                .and_then(|hs| MeshScope::new(scope.mesh_id.clone(), hs.clone()))
                        });
                    match scope.attenuate(req_scope.as_ref()) {
                        Ok(att) => {
                            *session_scope = Some(att);
                        }
                        Err(e) => {
                            return Ok(Some(WireMessage::RpcError {
                                request_id: None,
                                code: "mesh_scope_forbidden".to_string(),
                                message: e,
                            }));
                        }
                    }
                }
                SessionAuth::Master { .. } => {
                    *session_scope =
                        mesh_id.and_then(|mid| MeshScope::new(mid, mesh_hosts.unwrap_or_default()));
                }
            }
            let host_info = runtime.effective_host_info().await;
            if !auth.is_mesh_token() {
                let drafts = runtime.orchestrator.snapshot_live_composer_drafts();
                let zstd = *use_zstd;
                // Always send `Welcome` strictly BEFORE `ComposerDraftsSnapshot` in FIFO order,
                // and emit the snapshot even when empty so reconnecting clients reconcile drafts
                // that were cleared while offline.
                if out_tx
                    .send(SessionFrame::Wire {
                        msg: WireMessage::Welcome {
                            host: Box::new(host_info),
                        },
                        zstd,
                    })
                    .await
                    .is_ok()
                {
                    return Ok(Some(WireMessage::ComposerDraftsSnapshot { drafts }));
                }
                return Ok(None);
            }
            Some(WireMessage::Welcome {
                host: Box::new(host_info),
            })
        }
        WireMessage::Ping { ts_ms } => Some(WireMessage::Pong { ts_ms }),
        WireMessage::ConfigureHostRelay {
            request_id,
            relay_url,
        } => match runtime.set_outbound_relay(relay_url, true).await {
            Ok(effective) => Some(WireMessage::HostRelayConfigured {
                request_id,
                relay_url: effective,
            }),
            Err(e) => Some(rpc_err(request_id, "configure_relay_failed", e)),
        },

        // Workspaces & Git
        WireMessage::DiscoverProjects { request_id } => {
            let store = runtime.store.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let projects = tokio::task::spawn_blocking(move || {
                    crate::discovery::discover_host_projects(&store)
                })
                .await
                .unwrap_or_default();
                let _ = tx
                    .send(SessionFrame::Wire {
                        msg: WireMessage::DiscoveredProjectsSnapshot {
                            request_id,
                            projects,
                        },
                        zstd,
                    })
                    .await;
            });
            None
        }
        WireMessage::ListDirectory { request_id, path } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let (current_path, parent_path, entries) = tokio::task::spawn_blocking(move || {
                    crate::discovery::list_directory_entries(path.as_deref())
                })
                .await
                .unwrap_or_else(|_| ("/".into(), None, Vec::new()));
                let _ = tx
                    .send(SessionFrame::Wire {
                        msg: WireMessage::DirectoryEntriesResponse {
                            request_id,
                            current_path,
                            parent_path,
                            entries,
                        },
                        zstd,
                    })
                    .await;
            });
            None
        }
        WireMessage::ListModels { request_id } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let catalogs = rt.get_or_probe_provider_catalogs(false).await;
                let _ = tx
                    .send(SessionFrame::Wire {
                        msg: WireMessage::ModelsSnapshot {
                            request_id,
                            models: catalogs_to_model_map(&catalogs),
                        },
                        zstd,
                    })
                    .await;
            });
            None
        }
        WireMessage::ListWorkspaces {
            request_id,
            include_archived,
            include_background,
        } => match run_blocking_store(&runtime.store, move |s| {
            s.list_workspaces_filtered(include_archived, include_background)
        })
        .await
        {
            Ok(workspaces) => Some(WireMessage::WorkspacesSnapshot {
                request_id,
                workspaces,
            }),
            Err(e) => Some(rpc_err(request_id, "store_error", e)),
        },
        WireMessage::CreateWorkspace(__boxed_req) => {
            let orbit_protocol::CreateWorkspaceRequest {
                request_id,
                source_cwd,
                title,
                worktree_branch,
                base_ref,
                isolation,
                worktree_mode,
                pr_number,
                parent_workspace_id,
                background,
                idempotency_key,
                is_curated,
                mission_goal,
                project_root,
            } = *__boxed_req;

            let mut reserved_key: Option<String> = None;
            if let Some(ref idem) = idempotency_key
                && !idem.trim().is_empty()
            {
                let hash = hash_payload(&serde_json::json!({
                    "source_cwd": source_cwd,
                    "title": title,
                    "worktree_branch": worktree_branch,
                    "base_ref": base_ref,
                    "isolation": isolation,
                    "worktree_mode": worktree_mode,
                    "pr_number": pr_number,
                    "background": background,
                    "is_curated": is_curated,
                }));
                match runtime
                    .store
                    .check_or_reserve_receipt("ws_create", idem, &hash)
                {
                    Ok(ReceiptOutcome::Committed(json)) => {
                        if let Ok(ws) = serde_json::from_str(&json) {
                            return Ok(Some(WireMessage::WorkspaceCreated {
                                request_id,
                                workspace: ws,
                            }));
                        }
                    }
                    Ok(ReceiptOutcome::Conflict) => {
                        return Ok(Some(rpc_err(
                            request_id,
                            "idempotency_conflict",
                            "idempotency_key was reused with different parameters",
                        )));
                    }
                    Ok(ReceiptOutcome::PendingInFlight) => {
                        return Ok(Some(rpc_err(
                            request_id,
                            "idempotency_pending",
                            "a request with this idempotency_key is already in flight",
                        )));
                    }
                    Ok(ReceiptOutcome::Reserved) => {
                        reserved_key = Some(idem.clone());
                    }
                    Err(e) => return Ok(Some(rpc_err(request_id, "store_error", e))),
                }
            }

            let effective_curated = is_curated.unwrap_or(false);
            match runtime
                .orchestrator
                .create_workspace_v2(CreateWorkspaceSpec {
                    source_cwd,
                    title,
                    worktree_branch,
                    base_ref,
                    isolation,
                    worktree_mode,
                    pr_number,
                    parent_workspace_id,
                    background,
                    project_root,
                    mission_goal,
                    allow_reuse_existing: !effective_curated,
                    is_curated: effective_curated,
                })
                .await
            {
                Ok(workspace) => {
                    if let Some(ref k) = reserved_key
                        && let Ok(raw) = serde_json::to_string(&workspace)
                    {
                        let k_bg = k.clone();
                        let _ = run_blocking_store(&runtime.store, move |s| {
                            s.commit_receipt("ws_create", &k_bg, &raw)
                        })
                        .await;
                    }
                    Some(WireMessage::WorkspaceCreated {
                        request_id,
                        workspace: Box::new(workspace),
                    })
                }
                Err(e) => {
                    if let Some(ref k) = reserved_key {
                        let k_bg = k.clone();
                        let _ = run_blocking_store(&runtime.store, move |s| {
                            s.delete_pending_receipt("ws_create", &k_bg)
                        })
                        .await;
                    }
                    let err_code = if e.to_string().contains("not_a_git_repo") {
                        "not_a_git_repo"
                    } else {
                        "workspace_error"
                    };
                    Some(rpc_err(request_id, err_code, e))
                }
            }
        }
        WireMessage::RenameWorkspace {
            request_id,
            workspace_id,
            title,
        } => match runtime
            .orchestrator
            .rename_workspace(&workspace_id, &title)
            .await
        {
            Ok(_) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "rename_workspace_failed", e)),
        },
        WireMessage::ArchiveWorkspace {
            request_id,
            workspace_id,
            keep_agents_unclassified,
        } => match runtime
            .orchestrator
            .archive_workspace_with_options(&workspace_id, keep_agents_unclassified)
            .await
        {
            Ok(()) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "archive_workspace_failed", e)),
        },
        WireMessage::UnarchiveWorkspace {
            request_id,
            workspace_id,
        } => match runtime
            .orchestrator
            .unarchive_workspace(&workspace_id)
            .await
        {
            Ok(_) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "unarchive_workspace_failed", e)),
        },
        WireMessage::ListWorkspaceScripts {
            request_id,
            workspace_id,
        } => match runtime
            .orchestrator
            .list_workspace_scripts(&workspace_id)
            .await
        {
            Ok(scripts) => Some(WireMessage::WorkspaceScriptsSnapshot {
                request_id,
                workspace_id,
                scripts,
            }),
            Err(e) => Some(rpc_err(request_id, "list_scripts_failed", e)),
        },
        WireMessage::StartWorkspaceScript {
            request_id,
            workspace_id,
            script_name,
        } => match runtime
            .orchestrator
            .start_workspace_script(&workspace_id, &script_name)
            .await
        {
            Ok(_) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "start_script_failed", e)),
        },
        WireMessage::StopWorkspaceScript {
            request_id,
            workspace_id,
            script_name,
        } => match runtime
            .orchestrator
            .stop_workspace_script(&workspace_id, &script_name)
            .await
        {
            Ok(_) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "stop_script_failed", e)),
        },
        WireMessage::PreviewWorktreeHandoff {
            request_id,
            workspace_id,
            source_agent_id,
            direction,
            target_workspace_id,
            include_committed,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match orch
                    .preview_worktree_handoff_with_agent(
                        &workspace_id,
                        source_agent_id.as_deref(),
                        direction,
                        target_workspace_id.as_deref(),
                        include_committed,
                    )
                    .await
                {
                    Ok(preview) => WireMessage::WorktreeHandoffPreviewResult {
                        request_id,
                        preview: Box::new(preview),
                    },
                    Err(e) => {
                        let msg = e.to_string();
                        let code = if msg.contains("unrelated_git_repo") {
                            "unrelated_git_repo"
                        } else if msg.contains("not_a_git_repo") {
                            "not_a_git_repo"
                        } else if msg.contains("not_a_worktree") {
                            "not_a_worktree"
                        } else if msg.contains("same_directory") {
                            "same_directory"
                        } else if msg.contains("directory_not_found") {
                            "directory_not_found"
                        } else {
                            "handoff_preview_failed"
                        };
                        rpc_err(request_id, code, e)
                    }
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ExecuteWorktreeHandoff {
            request_id,
            workspace_id,
            source_agent_id,
            direction,
            mode,
            target_workspace_id,
            include_committed,
            branch,
            allow_three_way_conflicts,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match orch
                    .execute_worktree_handoff(crate::manager::ExecuteWorktreeHandoffSpec {
                        workspace_id,
                        source_agent_id,
                        direction,
                        mode,
                        target_workspace_id,
                        include_committed,
                        branch,
                        allow_three_way_conflicts,
                    })
                    .await
                {
                    Ok(outcome) => WireMessage::WorktreeHandoffExecuted {
                        request_id,
                        outcome: Box::new(outcome),
                    },
                    Err(e) => {
                        let msg = e.to_string();
                        let code = if msg.contains("handoff_conflict") {
                            "handoff_conflict"
                        } else if msg.contains("escaping_symlink") {
                            "escaping_symlink"
                        } else if msg.contains("unrelated_git_repo") {
                            "unrelated_git_repo"
                        } else if msg.contains("invalid_git_ref") {
                            "invalid_git_ref"
                        } else if msg.contains("not_a_git_repo") {
                            "not_a_git_repo"
                        } else if msg.contains("not_a_worktree") {
                            "not_a_worktree"
                        } else if msg.contains("same_directory") {
                            "same_directory"
                        } else if msg.contains("directory_not_found") {
                            "directory_not_found"
                        } else {
                            "handoff_execute_failed"
                        };
                        rpc_err(request_id, code, e)
                    }
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GetGitStatus { request_id, cwd } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let mut status = inspect_git_status(&resolved).await;
                status.cwd = cwd;
                let _ = tx
                    .send(SessionFrame::Wire {
                        msg: WireMessage::GitStatusResponse {
                            request_id,
                            status: Box::new(status),
                        },
                        zstd,
                    })
                    .await;
            });
            None
        }
        WireMessage::InspectGitRepos {
            request_id,
            cwd,
            extra_dirs,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let extra_paths: Vec<PathBuf> =
                    extra_dirs.iter().map(|d| expand_host_path(d)).collect();
                let (is_git_repo, git_branch, repos) = tokio::task::spawn_blocking(move || {
                    crate::discovery::inspect_project_git_repos(&resolved, &extra_paths)
                })
                .await
                .unwrap_or((false, None, Vec::new()));
                let _ = tx
                    .send(SessionFrame::Wire {
                        msg: WireMessage::GitReposResponse {
                            request_id,
                            cwd,
                            is_git_repo,
                            git_branch,
                            repos,
                        },
                        zstd,
                    })
                    .await;
            });
            None
        }
        WireMessage::GetGitDiff {
            request_id,
            cwd,
            path,
            staged,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match compute_git_diff(&resolved, path.as_deref(), staged).await {
                    Ok(unified_diff) => {
                        let (repo_root, repo_prefix) =
                            match crate::git::resolve_git_scope(&resolved).await {
                                Some((canon_root, subdir_scope)) => (
                                    Some(canon_root.to_string_lossy().into_owned()),
                                    Some(subdir_scope.unwrap_or_default()),
                                ),
                                None => (None, None),
                            };
                        WireMessage::GitDiffResponse {
                            request_id,
                            cwd,
                            path,
                            unified_diff,
                            repo_root,
                            repo_prefix,
                        }
                    }
                    Err(e) => rpc_err(request_id, "git_diff_error", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitStageFiles {
            request_id,
            cwd,
            paths,
            all,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved).await {
                    Ok(authorized_cwd) => {
                        match crate::git_write::stage_files(&authorized_cwd, &paths, all).await {
                            Ok(result) => {
                                let mut status = inspect_git_status(&authorized_cwd).await;
                                status.cwd = cwd.clone();
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(result),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "git_mutation_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitUnstageFiles {
            request_id,
            cwd,
            paths,
            all,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved).await {
                    Ok(authorized_cwd) => {
                        match crate::git_write::unstage_files(&authorized_cwd, &paths, all).await {
                            Ok(result) => {
                                let mut status = inspect_git_status(&authorized_cwd).await;
                                status.cwd = cwd.clone();
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(result),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "git_mutation_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitApplyHunk {
            request_id,
            cwd,
            patch,
            reverse,
            cached,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved).await {
                    Ok(authorized_cwd) => {
                        match crate::git_write::apply_hunk(&authorized_cwd, &patch, reverse, cached)
                            .await
                        {
                            Ok(result) => {
                                if !cached {
                                    symbol_index.invalidate(&authorized_cwd);
                                }
                                let mut status = inspect_git_status(&authorized_cwd).await;
                                status.cwd = cwd.clone();
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(result),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "git_mutation_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitDiscardFiles {
            request_id,
            cwd,
            paths,
            include_untracked,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved).await {
                    Ok(authorized_cwd) => {
                        match crate::git_write::discard_files(
                            &authorized_cwd,
                            &paths,
                            include_untracked,
                        )
                        .await
                        {
                            Ok(result) => {
                                symbol_index.invalidate(&authorized_cwd);
                                let mut status = inspect_git_status(&authorized_cwd).await;
                                status.cwd = cwd.clone();
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(result),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "git_mutation_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitCommit {
            request_id,
            cwd,
            message,
            amend,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_git_repo_root_mutation(&store, &resolved).await {
                    Ok(repo_root) => {
                        match crate::git_write::commit_changes(&repo_root, &message, amend).await {
                            Ok(commit_res) => {
                                let status =
                                    inspect_git_status_for_request_cwd(&resolved, &repo_root, &cwd)
                                        .await;
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(
                                        orbit_protocol::GitMutationOutcome::Committed(commit_res),
                                    ),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err((msg, code)) => rpc_err(request_id, code, msg),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitPush {
            request_id,
            cwd,
            remote,
            branch,
            set_upstream,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_git_repo_root_mutation(&store, &resolved).await {
                    Ok(repo_root) => {
                        match crate::git_write::push_branch(
                            &repo_root,
                            remote.as_deref(),
                            branch.as_deref(),
                            set_upstream,
                        )
                        .await
                        {
                            Ok(push_res) => {
                                let status =
                                    inspect_git_status_for_request_cwd(&resolved, &repo_root, &cwd)
                                        .await;
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(orbit_protocol::GitMutationOutcome::Pushed(
                                        push_res,
                                    )),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err((msg, code)) => rpc_err(request_id, code, msg),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitCreatePr {
            request_id,
            cwd,
            title,
            body,
            base,
            draft,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_git_repo_root_mutation(&store, &resolved).await {
                    Ok(repo_root) => {
                        match crate::git_write::create_pull_request(
                            &repo_root,
                            &title,
                            &body,
                            base.as_deref(),
                            draft,
                        )
                        .await
                        {
                            Ok(pr_res) => {
                                let status =
                                    inspect_git_status_for_request_cwd(&resolved, &repo_root, &cwd)
                                        .await;
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(
                                        orbit_protocol::GitMutationOutcome::PrCreated(pr_res),
                                    ),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err((msg, code)) => rpc_err(request_id, code, msg),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitStashList { request_id, cwd } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved).await {
                    Ok(auth_cwd) => match crate::git_collab::git_stash_list(&auth_cwd).await {
                        Ok(res) => WireMessage::GitCollabResponse {
                            request_id,
                            cwd,
                            payload: Box::new(orbit_protocol::GitCollabQueryResult::StashList(res)),
                        },
                        Err(e) => rpc_err(request_id, e.code(), e),
                    },
                    Err(e) => rpc_err(request_id, "git_mutation_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitStashPush {
            request_id,
            cwd,
            message,
            include_untracked,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_git_repo_root_mutation(&store, &resolved).await {
                    Ok(repo_root) => {
                        match crate::git_collab::git_stash_push(
                            &repo_root,
                            message.as_deref(),
                            include_untracked,
                        )
                        .await
                        {
                            Ok(res) => {
                                symbol_index.invalidate(&repo_root);
                                let status =
                                    inspect_git_status_for_request_cwd(&resolved, &repo_root, &cwd)
                                        .await;
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(
                                        orbit_protocol::GitMutationOutcome::StashMutated(res),
                                    ),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err((msg, code)) => rpc_err(request_id, code, msg),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitStashApply {
            request_id,
            cwd,
            stash_ref,
            expected_oid,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_git_repo_root_mutation(&store, &resolved).await {
                    Ok(repo_root) => {
                        match crate::git_collab::git_stash_apply(
                            &repo_root,
                            &stash_ref,
                            expected_oid.as_deref(),
                        )
                        .await
                        {
                            Ok(res) => {
                                symbol_index.invalidate(&repo_root);
                                let status =
                                    inspect_git_status_for_request_cwd(&resolved, &repo_root, &cwd)
                                        .await;
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(
                                        orbit_protocol::GitMutationOutcome::StashMutated(res),
                                    ),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err((msg, code)) => rpc_err(request_id, code, msg),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitStashPop {
            request_id,
            cwd,
            stash_ref,
            expected_oid,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_git_repo_root_mutation(&store, &resolved).await {
                    Ok(repo_root) => {
                        match crate::git_collab::git_stash_pop(
                            &repo_root,
                            &stash_ref,
                            expected_oid.as_deref(),
                        )
                        .await
                        {
                            Ok(res) => {
                                symbol_index.invalidate(&repo_root);
                                let status =
                                    inspect_git_status_for_request_cwd(&resolved, &repo_root, &cwd)
                                        .await;
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(
                                        orbit_protocol::GitMutationOutcome::StashMutated(res),
                                    ),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err((msg, code)) => rpc_err(request_id, code, msg),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitStashDrop {
            request_id,
            cwd,
            stash_ref,
            expected_oid,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_git_repo_root_mutation(&store, &resolved).await {
                    Ok(repo_root) => {
                        match crate::git_collab::git_stash_drop(
                            &repo_root,
                            &stash_ref,
                            expected_oid.as_deref(),
                        )
                        .await
                        {
                            Ok(res) => {
                                let status =
                                    inspect_git_status_for_request_cwd(&resolved, &repo_root, &cwd)
                                        .await;
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(
                                        orbit_protocol::GitMutationOutcome::StashMutated(res),
                                    ),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err((msg, code)) => rpc_err(request_id, code, msg),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitRebaseStatus { request_id, cwd } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved).await {
                    Ok(auth_cwd) => match crate::git_collab::git_rebase_status(&auth_cwd).await {
                        Ok(res) => WireMessage::GitCollabResponse {
                            request_id,
                            cwd,
                            payload: Box::new(orbit_protocol::GitCollabQueryResult::RebaseStatus(
                                res,
                            )),
                        },
                        Err(e) => rpc_err(request_id, e.code(), e),
                    },
                    Err(e) => rpc_err(request_id, "git_mutation_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitRebaseStart {
            request_id,
            cwd,
            onto_ref,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_git_repo_root_mutation(&store, &resolved).await {
                    Ok(repo_root) => {
                        match crate::git_collab::git_rebase_start(&repo_root, &onto_ref).await {
                            Ok(res) => {
                                symbol_index.invalidate(&repo_root);
                                let status =
                                    inspect_git_status_for_request_cwd(&resolved, &repo_root, &cwd)
                                        .await;
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(
                                        orbit_protocol::GitMutationOutcome::RebaseAction(res),
                                    ),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err((msg, code)) => rpc_err(request_id, code, msg),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitRebaseContinue { request_id, cwd } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_git_repo_root_mutation(&store, &resolved).await {
                    Ok(repo_root) => match crate::git_collab::git_rebase_continue(&repo_root).await
                    {
                        Ok(res) => {
                            symbol_index.invalidate(&repo_root);
                            let status =
                                inspect_git_status_for_request_cwd(&resolved, &repo_root, &cwd)
                                    .await;
                            WireMessage::GitMutationResult {
                                request_id,
                                cwd,
                                result: Box::new(orbit_protocol::GitMutationOutcome::RebaseAction(
                                    res,
                                )),
                                status: Some(Box::new(status)),
                            }
                        }
                        Err(e) => rpc_err(request_id, e.code(), e),
                    },
                    Err((msg, code)) => rpc_err(request_id, code, msg),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitRebaseAbort { request_id, cwd } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_git_repo_root_mutation(&store, &resolved).await {
                    Ok(repo_root) => match crate::git_collab::git_rebase_abort(&repo_root).await {
                        Ok(res) => {
                            symbol_index.invalidate(&repo_root);
                            let status =
                                inspect_git_status_for_request_cwd(&resolved, &repo_root, &cwd)
                                    .await;
                            WireMessage::GitMutationResult {
                                request_id,
                                cwd,
                                result: Box::new(orbit_protocol::GitMutationOutcome::RebaseAction(
                                    res,
                                )),
                                status: Some(Box::new(status)),
                            }
                        }
                        Err(e) => rpc_err(request_id, e.code(), e),
                    },
                    Err((msg, code)) => rpc_err(request_id, code, msg),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitRebaseSkip {
            request_id,
            cwd,
            expected_step,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_git_repo_root_mutation(&store, &resolved).await {
                    Ok(repo_root) => {
                        match crate::git_collab::git_rebase_skip(&repo_root, expected_step).await {
                            Ok(res) => {
                                symbol_index.invalidate(&repo_root);
                                let status =
                                    inspect_git_status_for_request_cwd(&resolved, &repo_root, &cwd)
                                        .await;
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(
                                        orbit_protocol::GitMutationOutcome::RebaseAction(res),
                                    ),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err((msg, code)) => rpc_err(request_id, code, msg),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitListConflicts { request_id, cwd } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved).await {
                    Ok(auth_cwd) => match crate::git_collab::git_list_conflicts(&auth_cwd).await {
                        Ok(res) => WireMessage::GitCollabResponse {
                            request_id,
                            cwd,
                            payload: Box::new(orbit_protocol::GitCollabQueryResult::ConflictList(
                                res,
                            )),
                        },
                        Err(e) => rpc_err(request_id, e.code(), e),
                    },
                    Err(e) => rpc_err(request_id, "git_mutation_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitResolveConflict {
            request_id,
            cwd,
            path,
            block_index,
            resolution,
            auto_stage,
            expected_sha256,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved).await {
                    Ok(auth_cwd) => {
                        match crate::git_collab::git_resolve_conflict(
                            &auth_cwd,
                            &path,
                            block_index,
                            &resolution,
                            auto_stage,
                            expected_sha256.as_deref(),
                        )
                        .await
                        {
                            Ok(res) => {
                                symbol_index.invalidate(&auth_cwd);
                                let mut status = inspect_git_status(&auth_cwd).await;
                                status.cwd = cwd.clone();
                                WireMessage::GitMutationResult {
                                    request_id,
                                    cwd,
                                    result: Box::new(
                                        orbit_protocol::GitMutationOutcome::ConflictResolved(res),
                                    ),
                                    status: Some(Box::new(status)),
                                }
                            }
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "git_mutation_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitPrStatus { request_id, cwd } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved).await {
                    Ok(auth_cwd) => match crate::git_collab::git_pr_status(&auth_cwd).await {
                        Ok(res) => WireMessage::GitCollabResponse {
                            request_id,
                            cwd,
                            payload: Box::new(orbit_protocol::GitCollabQueryResult::PrStatus(res)),
                        },
                        Err(e) => rpc_err(request_id, e.code(), e),
                    },
                    Err(e) => rpc_err(request_id, "git_mutation_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GitGenerateCommitMessage { request_id, cwd } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved).await {
                    Ok(auth_cwd) => {
                        match crate::git_collab::git_generate_commit_message(&auth_cwd).await {
                            Ok(res) => WireMessage::GitCollabResponse {
                                request_id,
                                cwd,
                                payload: Box::new(
                                    orbit_protocol::GitCollabQueryResult::CommitMessage(res),
                                ),
                            },
                            Err(e) => rpc_err(request_id, e.code(), e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "git_mutation_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ListProjectMemories {
            request_id,
            cwd,
            status,
            category,
            query,
            limit,
        } => {
            runtime.spawn_memory_rpc(
                session,
                request_id,
                expand_host_path(&cwd),
                out_tx,
                *use_zstd,
                move |engine, root| async move {
                    let items = engine.list(&root, status, category, query, limit).await?;
                    Ok(WireMessage::ProjectMemoriesList {
                        request_id,
                        cwd,
                        items,
                    })
                },
            );
            None
        }
        WireMessage::UpsertProjectMemory(__boxed_req) => {
            let orbit_protocol::UpsertProjectMemoryRequest {
                request_id,
                cwd,
                id,
                title,
                content,
                category,
                status,
                file_paths,
                tags,
            } = *__boxed_req;

            runtime.spawn_memory_rpc(
                session,
                request_id,
                expand_host_path(&cwd),
                out_tx,
                *use_zstd,
                move |engine, root| async move {
                    let item = engine
                        .save(
                            &root,
                            crate::memory::MemoryDraft {
                                id,
                                title,
                                content,
                                category,
                                status,
                                file_paths,
                                tags,
                            },
                            None,
                        )
                        .await?;
                    Ok(WireMessage::ProjectMemorySaved {
                        request_id,
                        item: Box::new(item),
                    })
                },
            );
            None
        }
        WireMessage::ConfirmProjectMemory {
            request_id,
            cwd,
            id,
        } => {
            runtime.spawn_memory_rpc(
                session,
                request_id,
                expand_host_path(&cwd),
                out_tx,
                *use_zstd,
                move |engine, root| async move {
                    let item = engine.confirm(&root, id).await?;
                    Ok(WireMessage::ProjectMemorySaved {
                        request_id,
                        item: Box::new(item),
                    })
                },
            );
            None
        }
        WireMessage::DeleteProjectMemory {
            request_id,
            cwd,
            id,
        } => {
            runtime.spawn_memory_rpc(
                session,
                request_id,
                expand_host_path(&cwd),
                out_tx,
                *use_zstd,
                move |engine, root| async move {
                    let deleted = engine.forget(&root, id.clone()).await?;
                    Ok(WireMessage::ProjectMemoryDeleted {
                        request_id,
                        id,
                        deleted,
                    })
                },
            );
            None
        }
        WireMessage::RecallProjectMemories {
            request_id,
            cwd,
            query,
            limit,
            include_unconfirmed,
        } => {
            runtime.spawn_memory_rpc(
                session,
                request_id,
                expand_host_path(&cwd),
                out_tx,
                *use_zstd,
                move |engine, root| async move {
                    let hits = engine
                        .recall(&root, query, limit, include_unconfirmed.unwrap_or(false))
                        .await?;
                    Ok(WireMessage::ProjectMemoryRecallResult {
                        request_id,
                        cwd,
                        hits,
                    })
                },
            );
            None
        }
        WireMessage::ListWorkspaceFiles { request_id, cwd } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let files = list_workspace_files(&resolved, 2500).await;
                let _ = tx
                    .send(SessionFrame::Wire {
                        msg: WireMessage::WorkspaceFilesResponse {
                            request_id,
                            cwd,
                            files,
                        },
                        zstd,
                    })
                    .await;
            });
            None
        }
        WireMessage::SearchWorkspaceSymbols {
            request_id,
            cwd,
            query,
            limit,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved).await {
                    Ok(authorized_cwd) => {
                        match symbol_index
                            .search(&authorized_cwd, &query, limit as usize)
                            .await
                        {
                            Ok(res) => WireMessage::WorkspaceSymbolsResponse {
                                request_id,
                                cwd,
                                symbols: res.symbols,
                                truncated: res.truncated,
                            },
                            Err(e) => rpc_err(request_id, "search_symbols_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "search_symbols_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::SearchMessages {
            request_id,
            query,
            agent_id,
            limit,
        } => {
            let trimmed_query = query.trim().to_string();
            let scoped_agent_id = agent_id
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let effective_limit = match limit {
                Some(0) => 0usize,
                Some(n) => (n as usize).min(100),
                None => {
                    if scoped_agent_id.is_some() {
                        100
                    } else {
                        20
                    }
                }
            };
            if trimmed_query.is_empty() || effective_limit == 0 {
                return Ok(Some(WireMessage::SearchMessagesResult {
                    request_id,
                    hits: Vec::new(),
                }));
            }

            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let outcome = tokio::task::spawn_blocking(move || {
                    store.search_daemon_messages_scoped(
                        &trimmed_query,
                        scoped_agent_id.as_deref(),
                        effective_limit,
                    )
                })
                .await;
                let reply = match outcome {
                    Ok(Ok(rows)) => WireMessage::SearchMessagesResult {
                        request_id,
                        hits: rows
                            .into_iter()
                            .map(|h| orbit_protocol::RemoteMessageSearchHit {
                                agent_id: h.agent_id,
                                seq: h.seq,
                                turn_id: h.turn_id,
                                role: h.role,
                                snippet: h.snippet,
                                timestamp: h.timestamp,
                                bm25_score: h.bm25_score,
                                agent_title: h.agent_title,
                                cwd: h.cwd,
                            })
                            .collect(),
                    },
                    Ok(Err(e)) => rpc_err(request_id, "search_messages_failed", e),
                    Err(e) => rpc_err(request_id, "search_messages_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ReadWorkspaceFile {
            request_id,
            cwd,
            path,
            max_bytes,
            offset_bytes,
            expected_etag,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let attachments_dir = runtime.attachments.attachments_dir().to_path_buf();
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match git::read_workspace_file_chunk_with_attachments_dir(
                    &resolved_cwd,
                    &path,
                    offset_bytes,
                    max_bytes,
                    expected_etag.as_deref(),
                    Some(&attachments_dir),
                )
                .await
                {
                    Ok(file_data) => WireMessage::WorkspaceFileContentResponse(Box::new(
                        orbit_protocol::WorkspaceFileContentResponsePayload {
                            request_id,
                            cwd,
                            path,
                            resolved_path: file_data.resolved_path,
                            content_kind: file_data.content_kind,
                            mime_type: file_data.mime_type,
                            content: file_data.content,
                            size_bytes: file_data.size_bytes,
                            truncated: file_data.truncated,
                            etag: file_data.etag,
                            mtime_unix_ms: file_data.mtime_unix_ms,
                            writable: file_data.writable,
                            line_ending: file_data.line_ending,
                            offset_bytes: file_data.offset_bytes,
                            next_offset_bytes: file_data.next_offset_bytes,
                            etag_mismatch: file_data.etag_mismatch,
                        },
                    )),
                    Err(e) => rpc_err(request_id, "read_file_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::WriteWorkspaceFile {
            request_id,
            cwd,
            path,
            content,
            expected_etag,
            force,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            let lsp = Arc::clone(&runtime.lsp);
            let hooks = Arc::clone(&runtime.hooks);
            let inner_session = session.clone();
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => match write_workspace_file(
                        &authorized_cwd,
                        &path,
                        &content,
                        expected_etag.as_deref(),
                        force,
                    )
                    .await
                    {
                        Ok(outcome) => {
                            if outcome.conflict.is_none() {
                                symbol_index.invalidate(&authorized_cwd);
                                let lsp_cwd = authorized_cwd.clone();
                                let lsp_path = path.clone();
                                let lsp_content = content.clone();
                                inner_session.spawn_tracked(async move {
                                    lsp.notify_file_saved(&lsp_cwd, &lsp_path, &lsp_content)
                                        .await;
                                });
                                let hook_cwd = authorized_cwd.clone();
                                let hook_path = path.clone();
                                let hook_payload = serde_json::json!({
                                    "event": "post_file_edit",
                                    "cwd": hook_cwd.to_string_lossy().to_string(),
                                    "path": &hook_path,
                                    "source": "workspace_editor",
                                });
                                let _ = hooks.dispatch_event_async_with_targets(
                                    orbit_protocol::HookEventKind::PostFileEdit,
                                    Some(hook_cwd),
                                    vec![hook_path],
                                    hook_payload,
                                );
                            }
                            WireMessage::WorkspaceFileWritten {
                                request_id,
                                cwd,
                                path,
                                etag: outcome.etag,
                                size_bytes: outcome.size_bytes,
                                mtime_unix_ms: outcome.mtime_unix_ms,
                                conflict: outcome.conflict.map(Box::new),
                            }
                        }
                        Err(e) => rpc_err(request_id, "write_file_failed", e),
                    },
                    Err(e) => rpc_err(request_id, "write_file_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::CreateWorkspaceEntry {
            request_id,
            cwd,
            path,
            is_dir,
            initial_content,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => match create_workspace_entry(
                        &authorized_cwd,
                        &path,
                        is_dir,
                        initial_content.as_deref(),
                    )
                    .await
                    {
                        Ok(outcome) => {
                            symbol_index.invalidate(&authorized_cwd);
                            WireMessage::WorkspaceEntryMutated {
                                request_id,
                                cwd,
                                path: outcome.path,
                                new_path: outcome.new_path,
                                action: outcome.action,
                            }
                        }
                        Err(e) => rpc_err(request_id, "create_entry_failed", e),
                    },
                    Err(e) => rpc_err(request_id, "create_entry_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::RenameWorkspaceEntry {
            request_id,
            cwd,
            old_path,
            new_path,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => {
                        match rename_workspace_entry(&authorized_cwd, &old_path, &new_path).await {
                            Ok(outcome) => {
                                symbol_index.invalidate(&authorized_cwd);
                                WireMessage::WorkspaceEntryMutated {
                                    request_id,
                                    cwd,
                                    path: outcome.path,
                                    new_path: outcome.new_path,
                                    action: outcome.action,
                                }
                            }
                            Err(e) => rpc_err(request_id, "rename_entry_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "rename_entry_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::DeleteWorkspaceEntry {
            request_id,
            cwd,
            path,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let symbol_index = runtime.symbol_index.clone();
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => {
                        match delete_workspace_entry(&authorized_cwd, &path).await {
                            Ok(outcome) => {
                                symbol_index.invalidate(&authorized_cwd);
                                WireMessage::WorkspaceEntryMutated {
                                    request_id,
                                    cwd,
                                    path: outcome.path,
                                    new_path: outcome.new_path,
                                    action: outcome.action,
                                }
                            }
                            Err(e) => rpc_err(request_id, "delete_entry_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "delete_entry_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        other => return Err(Box::new(other)),
    };
    Ok(reply)
}
