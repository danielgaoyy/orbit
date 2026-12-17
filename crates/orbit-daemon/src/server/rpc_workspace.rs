use std::future::Future;
use std::path::PathBuf;
use std::sync::Arc;

use orbit_protocol::{
    GitCollabQueryResult, GitMutationOutcome, MeshScope, WireMessage, WorkspaceSummary,
};
use orbit_providers::catalogs_to_model_map;
use tokio::sync::mpsc;
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::git::{self, compute_git_diff, inspect_git_status, list_workspace_files};
use crate::git_write::GitWriteError;
use crate::manager::CreateWorkspaceSpec;
use crate::server::auth::SessionAuth;
use crate::server::session::{
    IdempotencyCheck, RpcCtx, SessionContext, SessionFrame, check_idempotency_receipt,
    rpc_dispatch_ack, rpc_dispatch_blocking_inline, rpc_dispatch_map, rpc_dispatch_wire, rpc_err,
    run_blocking_store,
};
use crate::server::upgrade::{
    authorize_git_repo_root_mutation, expand_host_path, hash_payload,
    inspect_git_status_for_request_cwd,
};
use crate::workspace_files::{
    MutateWorkspaceEntryOutcome, create_workspace_entry, delete_workspace_entry,
    rename_workspace_entry, write_workspace_file,
};

async fn directory_reply(
    request_id: Uuid,
    path: Option<String>,
    resolve_home: impl FnOnce() -> Option<PathBuf> + Send + 'static,
) -> WireMessage {
    let probe = path.as_deref() == Some("~");
    let result = tokio::task::spawn_blocking(move || {
        if probe {
            crate::discovery::home_directory_entries(resolve_home())
        } else {
            Some(crate::discovery::list_directory_entries(path.as_deref()))
        }
    })
    .await;
    let (current_path, parent_path, entries) = match result {
        Ok(Some(page)) => page,
        _ if probe => {
            return rpc_err(
                request_id,
                "home_unavailable",
                "host home directory unavailable",
            );
        }
        _ => ("/".into(), None, Vec::new()),
    };
    WireMessage::DirectoryEntriesResponse {
        request_id,
        current_path,
        parent_path,
        entries,
    }
}

#[tokio::test]
async fn explicit_home_probe_fails_on_missing_environment_or_failed_worker() {
    let id = Uuid::new_v4();
    let missing =
        || crate::platform::resolve_user_home_dir_from(None, None, None, None, cfg!(windows));
    for reply in [
        directory_reply(id, Some("~".into()), missing).await,
        directory_reply(id, Some("~".into()), || panic!("failed listing worker")).await,
    ] {
        assert!(
            matches!(reply, WireMessage::RpcError {request_id: Some(r), message, ..}
            if r == id && message == "host home directory unavailable")
        );
    }
}

fn handoff_err_code(
    err: &impl ToString,
    codes: &[&'static str],
    default: &'static str,
) -> &'static str {
    let msg = err.to_string();
    codes
        .iter()
        .copied()
        .find(|code| msg.contains(code))
        .unwrap_or(default)
}

fn spawn_git_cwd_mutation<
    Fut: Future<Output = Result<GitMutationOutcome, GitWriteError>> + Send + 'static,
>(
    ctx: &RpcCtx<'_>,
    request_id: Uuid,
    cwd: String,
    invalidate_symbols: bool,
    run: impl FnOnce(PathBuf) -> Fut + Send + 'static,
) -> Option<WireMessage> {
    let symbol_index = ctx.runtime.symbol_index.clone();
    ctx.spawn_auth_cwd(
        request_id,
        cwd,
        "git_mutation_denied",
        move |dir, cwd| async move {
            match run(dir.clone()).await {
                Ok(result) => {
                    if invalidate_symbols {
                        symbol_index.invalidate(&dir);
                    }
                    let mut status = inspect_git_status(&dir).await;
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
        },
    )
}

fn spawn_git_repo_mutation<
    Fut: Future<Output = Result<GitMutationOutcome, GitWriteError>> + Send + 'static,
>(
    ctx: &RpcCtx<'_>,
    request_id: Uuid,
    cwd: String,
    invalidate_symbols: bool,
    run: impl FnOnce(PathBuf) -> Fut + Send + 'static,
) -> Option<WireMessage> {
    let (store, symbol_index) = (
        Arc::clone(&ctx.runtime.store),
        ctx.runtime.symbol_index.clone(),
    );
    ctx.spawn_wire(async move {
        let resolved = expand_host_path(&cwd);
        match authorize_git_repo_root_mutation(&store, &resolved).await {
            Ok(root) => match run(root.clone()).await {
                Ok(result) => {
                    if invalidate_symbols {
                        symbol_index.invalidate(&root);
                    }
                    let status = inspect_git_status_for_request_cwd(&resolved, &root, &cwd).await;
                    WireMessage::GitMutationResult {
                        request_id,
                        cwd,
                        result: Box::new(result),
                        status: Some(Box::new(status)),
                    }
                }
                Err(e) => rpc_err(request_id, e.code(), e),
            },
            Err((msg, code)) => rpc_err(request_id, code, msg),
        }
    })
}

fn spawn_git_collab_query<
    Fut: Future<Output = Result<GitCollabQueryResult, GitWriteError>> + Send + 'static,
>(
    ctx: &RpcCtx<'_>,
    request_id: Uuid,
    cwd: String,
    run: impl FnOnce(PathBuf) -> Fut + Send + 'static,
) -> Option<WireMessage> {
    ctx.spawn_auth_cwd(
        request_id,
        cwd,
        "git_mutation_denied",
        move |dir, cwd| async move {
            match run(dir).await {
                Ok(payload) => WireMessage::GitCollabResponse {
                    request_id,
                    cwd,
                    payload: Box::new(payload),
                },
                Err(e) => rpc_err(request_id, e.code(), e),
            }
        },
    )
}

fn spawn_ws_entry_mutation<
    E: std::fmt::Display,
    Fut: Future<Output = Result<MutateWorkspaceEntryOutcome, E>> + Send + 'static,
>(
    ctx: &RpcCtx<'_>,
    request_id: Uuid,
    cwd: String,
    denied_code: &'static str,
    failed_code: &'static str,
    run: impl FnOnce(PathBuf) -> Fut + Send + 'static,
) -> Option<WireMessage> {
    let symbol_index = ctx.runtime.symbol_index.clone();
    ctx.spawn_auth_cwd(request_id, cwd, denied_code, move |dir, cwd| async move {
        match run(dir.clone()).await {
            Ok(o) => {
                symbol_index.invalidate(&dir);
                WireMessage::WorkspaceEntryMutated {
                    request_id,
                    cwd,
                    path: o.path,
                    new_path: o.new_path,
                    action: o.action,
                }
            }
            Err(e) => rpc_err(request_id, failed_code, e),
        }
    })
}

macro_rules! dispatch_git_table {
    ($ctx:expr, $req:expr;
     cwd_mut: [ $( $cv:ident { $($cf:ident),* } inv: $cinv:expr => |$cd:ident| $cc:expr );* $(;)? ];
     repo_mut: [ $( $rv:ident { $($rf:ident),* } inv: $rinv:expr => |$rr:ident| $rc:expr => $ro:ident );* $(;)? ];
     collab: [ $( $qv:ident => |$qd:ident| $qc:expr => $qo:ident );* $(;)? ];
     ws_entry: [ $( $ev:ident { $($ef:ident),* } => ($ed:expr, $efail:expr) => |$edir:ident| $ecall:expr );* $(;)? ];
    ) => {
        match $req {
            $( WireMessage::$cv { request_id, cwd $(, $cf)* } => {
                return Ok(spawn_git_cwd_mutation($ctx, request_id, cwd, $cinv, move |$cd| async move { $cc.await }));
            } )*
            $( WireMessage::$rv { request_id, cwd $(, $rf)* } => {
                return Ok(spawn_git_repo_mutation($ctx, request_id, cwd, $rinv, move |$rr| async move {
                    $rc.await.map(GitMutationOutcome::$ro)
                }));
            } )*
            $( WireMessage::$qv { request_id, cwd } => {
                return Ok(spawn_git_collab_query($ctx, request_id, cwd, move |$qd| async move {
                    $qc.await.map(GitCollabQueryResult::$qo)
                }));
            } )*
            $( WireMessage::$ev { request_id, cwd $(, $ef)* } => {
                return Ok(spawn_ws_entry_mutation($ctx, request_id, cwd, $ed, $efail, move |$edir| async move { $ecall.await }));
            } )*
            other => other,
        }
    };
}

macro_rules! dispatch_memory_table {
    ($rt:expr, $sess:expr, $tx:expr, $zstd:expr, $req:expr;
     $( $var:ident { request_id: $rid:ident, $cwd:ident $(, $f:ident)* } => |$eng:ident, $root:ident| $body:expr );* $(;)?
    ) => {
        match $req {
            $( WireMessage::$var { request_id: $rid, cwd: $cwd $(, $f)* } => {
                $rt.spawn_memory_rpc($sess, $rid, expand_host_path(&$cwd), $tx, $zstd, move |$eng, $root| async move { $body });
                return Ok(None);
            } )*
            other => other,
        }
    };
}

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
    if let WireMessage::Hello {
        client_name,
        supports_zstd,
        mesh_id,
        mesh_hosts,
        ..
    } = req
    {
        *use_zstd = supports_zstd;
        let is_media_lane = client_name == orbit_protocol::MEDIA_LANE_CLIENT_NAME;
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
                    Ok(att) => *session_scope = Some(att),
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
        if !auth.is_mesh_token() && !is_media_lane {
            let drafts = runtime.orchestrator.snapshot_live_composer_drafts();
            if out_tx
                .send(SessionFrame::Wire {
                    msg: WireMessage::Welcome {
                        host: Box::new(host_info),
                    },
                    zstd: *use_zstd,
                })
                .await
                .is_ok()
            {
                return Ok(Some(WireMessage::ComposerDraftsSnapshot { drafts }));
            }
            return Ok(None);
        }
        return Ok(Some(WireMessage::Welcome {
            host: Box::new(host_info),
        }));
    }

    let ctx = RpcCtx::new(runtime, session, out_tx, *use_zstd);
    let orch = &runtime.orchestrator;

    let req = rpc_dispatch_ack!(req;
        RenameWorkspace { request_id: r, workspace_id, title } => "rename_workspace_failed" => orch.rename_workspace(&workspace_id, &title).await;
        ArchiveWorkspace { request_id: r, workspace_id, keep_agents_unclassified } => "archive_workspace_failed" => orch.archive_workspace_with_options(&workspace_id, keep_agents_unclassified).await;
        UnarchiveWorkspace { request_id: r, workspace_id } => "unarchive_workspace_failed" => orch.unarchive_workspace(&workspace_id).await;
        StartWorkspaceScript { request_id: r, workspace_id, script_name } => "start_script_failed" => orch.start_workspace_script(&workspace_id, &script_name).await;
        StopWorkspaceScript { request_id: r, workspace_id, script_name } => "stop_script_failed" => orch.stop_workspace_script(&workspace_id, &script_name).await;
    );

    let req = rpc_dispatch_map!(req;
        ConfigureHostRelay { request_id: r, relay_url } => "configure_relay_failed" => runtime.set_outbound_relay(relay_url, true).await => |relay_url| WireMessage::HostRelayConfigured { request_id: r, relay_url };
        ListWorkspaceScripts { request_id: r, workspace_id } => "list_scripts_failed" => orch.list_workspace_scripts(&workspace_id).await => |scripts| WireMessage::WorkspaceScriptsSnapshot { request_id: r, workspace_id, scripts };
    );

    let req = rpc_dispatch_blocking_inline!(req;
        ListWorkspaces { request_id: r, include_archived, include_background } [s = Arc::clone(&runtime.store)] => "store_error" => s.list_workspaces_filtered(include_archived, include_background) => |workspaces| WireMessage::WorkspacesSnapshot { request_id: r, workspaces };
    );

    let req = rpc_dispatch_wire!(&ctx, req;
        DiscoverProjects { request_id: r } [s = Arc::clone(&runtime.store)] => WireMessage::DiscoveredProjectsSnapshot { request_id: r, projects: tokio::task::spawn_blocking(move || crate::discovery::discover_host_projects(&s)).await.unwrap_or_default() };
        ListDirectory { request_id: r, path } => directory_reply(r, path, crate::platform::resolve_user_home_dir).await;
        ListModels { request_id: r } [rt = Arc::clone(runtime)] => { let catalogs = rt.get_or_probe_provider_catalogs(false).await; WireMessage::ModelsSnapshot { request_id: r, models: catalogs_to_model_map(&catalogs) } };
        GetGitStatus { request_id: r, cwd } => { let mut status = inspect_git_status(&expand_host_path(&cwd)).await; status.cwd = cwd; WireMessage::GitStatusResponse { request_id: r, status: Box::new(status) } };
        InspectGitRepos { request_id: r, cwd, extra_dirs } => { let resolved = expand_host_path(&cwd); let extra: Vec<PathBuf> = extra_dirs.iter().map(|d| expand_host_path(d)).collect(); let (is_git_repo, git_branch, repos) = tokio::task::spawn_blocking(move || crate::discovery::inspect_project_git_repos(&resolved, &extra)).await.unwrap_or((false, None, Vec::new())); WireMessage::GitReposResponse { request_id: r, cwd, is_git_repo, git_branch, repos } };
        ListWorkspaceFiles { request_id: r, cwd } => WireMessage::WorkspaceFilesResponse { request_id: r, files: list_workspace_files(&expand_host_path(&cwd), 2500).await, cwd };
    );

    let req = dispatch_git_table!(&ctx, req;
        cwd_mut: [
            GitStageFiles { paths, all } inv: false => |d| crate::git_write::stage_files(&d, &paths, all);
            GitUnstageFiles { paths, all } inv: false => |d| crate::git_write::unstage_files(&d, &paths, all);
            GitApplyHunk { patch, reverse, cached } inv: !cached => |d| crate::git_write::apply_hunk(&d, &patch, reverse, cached);
            GitDiscardFiles { paths, include_untracked } inv: true => |d| crate::git_write::discard_files(&d, &paths, include_untracked);
            GitResolveConflict { path, block_index, resolution, auto_stage, expected_sha256 } inv: true => |d| async move {
                crate::git_collab::git_resolve_conflict(&d, &path, block_index, &resolution, auto_stage, expected_sha256.as_deref())
                    .await
                    .map(GitMutationOutcome::ConflictResolved)
            };
        ];
        repo_mut: [
            GitCommit { message, amend } inv: false => |r| crate::git_write::commit_changes(&r, &message, amend) => Committed;
            GitPush { remote, branch, set_upstream } inv: false => |r| crate::git_write::push_branch(&r, remote.as_deref(), branch.as_deref(), set_upstream) => Pushed;
            GitCreatePr { title, body, base, draft } inv: false => |r| crate::git_write::create_pull_request(&r, &title, &body, base.as_deref(), draft) => PrCreated;
            GitStashPush { message, include_untracked } inv: true => |r| crate::git_collab::git_stash_push(&r, message.as_deref(), include_untracked) => StashMutated;
            GitStashApply { stash_ref, expected_oid } inv: true => |r| crate::git_collab::git_stash_apply(&r, &stash_ref, expected_oid.as_deref()) => StashMutated;
            GitStashPop { stash_ref, expected_oid } inv: true => |r| crate::git_collab::git_stash_pop(&r, &stash_ref, expected_oid.as_deref()) => StashMutated;
            GitStashDrop { stash_ref, expected_oid } inv: false => |r| crate::git_collab::git_stash_drop(&r, &stash_ref, expected_oid.as_deref()) => StashMutated;
            GitRebaseStart { onto_ref } inv: true => |r| crate::git_collab::git_rebase_start(&r, &onto_ref) => RebaseAction;
            GitRebaseContinue {} inv: true => |r| crate::git_collab::git_rebase_continue(&r) => RebaseAction;
            GitRebaseAbort {} inv: true => |r| crate::git_collab::git_rebase_abort(&r) => RebaseAction;
            GitRebaseSkip { expected_step } inv: true => |r| crate::git_collab::git_rebase_skip(&r, expected_step) => RebaseAction;
        ];
        collab: [
            GitStashList => |d| crate::git_collab::git_stash_list(&d) => StashList;
            GitRebaseStatus => |d| crate::git_collab::git_rebase_status(&d) => RebaseStatus;
            GitListConflicts => |d| crate::git_collab::git_list_conflicts(&d) => ConflictList;
            GitPrStatus => |d| crate::git_collab::git_pr_status(&d) => PrStatus;
            GitGenerateCommitMessage => |d| crate::git_collab::git_generate_commit_message(&d) => CommitMessage;
            GitListBranches => |d| crate::git_collab::git_list_branches(&d) => Branches;
        ];
        ws_entry: [
            CreateWorkspaceEntry { path, is_dir, initial_content } => ("create_entry_denied", "create_entry_failed") => |d| create_workspace_entry(&d, &path, is_dir, initial_content.as_deref());
            RenameWorkspaceEntry { old_path, new_path } => ("rename_entry_denied", "rename_entry_failed") => |d| rename_workspace_entry(&d, &old_path, &new_path);
            DeleteWorkspaceEntry { path } => ("delete_entry_denied", "delete_entry_failed") => |d| delete_workspace_entry(&d, &path);
        ];
    );

    let req = dispatch_memory_table!(runtime, session, out_tx, ctx.zstd, req;
        ListProjectMemories { request_id: r, cwd, status, category, query, limit } => |eng, root| Ok(WireMessage::ProjectMemoriesList { request_id: r, cwd, items: eng.list(&root, status, category, query, limit).await? });
        ConfirmProjectMemory { request_id: r, cwd, id } => |eng, root| Ok(WireMessage::ProjectMemorySaved { request_id: r, item: Box::new(eng.confirm(&root, id).await?) });
        DeleteProjectMemory { request_id: r, cwd, id } => |eng, root| { let deleted = eng.forget(&root, id.clone()).await?; Ok(WireMessage::ProjectMemoryDeleted { request_id: r, id, deleted }) };
        RecallProjectMemories { request_id: r, cwd, query, limit, include_unconfirmed } => |eng, root| Ok(WireMessage::ProjectMemoryRecallResult { request_id: r, cwd, hits: eng.recall(&root, query, limit, include_unconfirmed.unwrap_or(false)).await? });
    );

    let reply = match req {
        WireMessage::Ping { ts_ms } => Some(WireMessage::Pong { ts_ms }),
        WireMessage::CreateWorkspace(boxed) => {
            let r = *boxed;
            let reserved_key = match check_idempotency_receipt::<Box<WorkspaceSummary>>(
                &runtime.store,
                "ws_create",
                r.idempotency_key.as_deref(),
                || {
                    hash_payload(&serde_json::json!({
                        "source_cwd": r.source_cwd, "title": r.title, "worktree_branch": r.worktree_branch,
                        "base_ref": r.base_ref, "isolation": r.isolation, "worktree_mode": r.worktree_mode,
                        "pr_number": r.pr_number, "background": r.background, "is_curated": r.is_curated,
                    }))
                },
                r.request_id,
            ) {
                Ok(IdempotencyCheck::Committed(workspace)) => {
                    return Ok(Some(WireMessage::WorkspaceCreated {
                        request_id: r.request_id,
                        workspace,
                    }));
                }
                Ok(IdempotencyCheck::Reserved(k)) => Some(k),
                Ok(IdempotencyCheck::None) => None,
                Err(err) => return Ok(Some(err)),
            };
            let curated = r.is_curated.unwrap_or(false);
            match orch
                .create_workspace_v2(CreateWorkspaceSpec {
                    source_cwd: r.source_cwd,
                    title: r.title,
                    worktree_branch: r.worktree_branch,
                    base_ref: r.base_ref,
                    isolation: r.isolation,
                    worktree_mode: r.worktree_mode,
                    pr_number: r.pr_number,
                    parent_workspace_id: r.parent_workspace_id,
                    background: r.background,
                    project_root: r.project_root,
                    mission_goal: r.mission_goal,
                    allow_reuse_existing: !curated,
                    is_curated: curated,
                })
                .await
            {
                Ok(workspace) => {
                    if let Some(k) = reserved_key
                        && let Ok(raw) = serde_json::to_string(&workspace)
                    {
                        let _ = run_blocking_store(&runtime.store, move |s| {
                            s.commit_receipt("ws_create", &k, &raw)
                        })
                        .await;
                    }
                    Some(WireMessage::WorkspaceCreated {
                        request_id: r.request_id,
                        workspace: Box::new(workspace),
                    })
                }
                Err(e) => {
                    if let Some(k) = reserved_key {
                        let _ = run_blocking_store(&runtime.store, move |s| {
                            s.delete_pending_receipt("ws_create", &k)
                        })
                        .await;
                    }
                    let code = if e.to_string().contains("not_a_git_repo") {
                        "not_a_git_repo"
                    } else {
                        "workspace_error"
                    };
                    Some(rpc_err(r.request_id, code, e))
                }
            }
        }
        WireMessage::PreviewWorktreeHandoff {
            request_id,
            workspace_id,
            source_agent_id,
            direction,
            target_workspace_id,
            include_committed,
        } => {
            let orch = Arc::clone(orch);
            ctx.spawn_wire(async move {
                match orch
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
                    Err(e) => rpc_err(
                        request_id,
                        handoff_err_code(
                            &e,
                            &[
                                "unrelated_git_repo",
                                "not_a_git_repo",
                                "not_a_worktree",
                                "same_directory",
                                "directory_not_found",
                            ],
                            "handoff_preview_failed",
                        ),
                        e,
                    ),
                }
            })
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
            let orch = Arc::clone(orch);
            ctx.spawn_wire(async move {
                match orch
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
                    Err(e) => rpc_err(
                        request_id,
                        handoff_err_code(
                            &e,
                            &[
                                "handoff_conflict",
                                "escaping_symlink",
                                "unrelated_git_repo",
                                "invalid_git_ref",
                                "not_a_git_repo",
                                "not_a_worktree",
                                "same_directory",
                                "directory_not_found",
                            ],
                            "handoff_execute_failed",
                        ),
                        e,
                    ),
                }
            })
        }
        WireMessage::GetGitDiff {
            request_id,
            cwd,
            path,
            staged,
        } => ctx.spawn_wire(async move {
            let resolved = expand_host_path(&cwd);
            match compute_git_diff(&resolved, path.as_deref(), staged).await {
                Ok(unified_diff) => {
                    let (repo_root, repo_prefix) =
                        match crate::git::resolve_git_scope(&resolved).await {
                            Some((canon, subdir)) => (
                                Some(canon.to_string_lossy().into_owned()),
                                Some(subdir.unwrap_or_default()),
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
            }
        }),
        WireMessage::UpsertProjectMemory(boxed) => {
            let r = *boxed;
            runtime.spawn_memory_rpc(
                session,
                r.request_id,
                expand_host_path(&r.cwd),
                out_tx,
                ctx.zstd,
                move |engine, root| async move {
                    let item = engine
                        .save(
                            &root,
                            crate::memory::MemoryDraft {
                                id: r.id,
                                title: r.title,
                                content: r.content,
                                category: r.category,
                                status: r.status,
                                file_paths: r.file_paths,
                                tags: r.tags,
                            },
                            None,
                        )
                        .await?;
                    Ok(WireMessage::ProjectMemorySaved {
                        request_id: r.request_id,
                        item: Box::new(item),
                    })
                },
            );
            None
        }
        WireMessage::SearchWorkspaceSymbols {
            request_id,
            cwd,
            query,
            limit,
        } => {
            let symbol_index = runtime.symbol_index.clone();
            ctx.spawn_auth_cwd(
                request_id,
                cwd,
                "search_symbols_denied",
                move |dir, cwd| async move {
                    match symbol_index.search(&dir, &query, limit as usize).await {
                        Ok(res) => WireMessage::WorkspaceSymbolsResponse {
                            request_id,
                            cwd,
                            symbols: res.symbols,
                            truncated: res.truncated,
                        },
                        Err(e) => rpc_err(request_id, "search_symbols_failed", e),
                    }
                },
            )
        }
        WireMessage::SearchMessages {
            request_id,
            query,
            agent_id,
            limit,
        } => {
            let trimmed = query.trim().to_string();
            let scoped_aid = agent_id
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let eff_limit = match limit {
                Some(0) => 0usize,
                Some(n) => (n as usize).min(100),
                None => {
                    if scoped_aid.is_some() {
                        100
                    } else {
                        20
                    }
                }
            };
            if trimmed.is_empty() || eff_limit == 0 {
                return Ok(Some(WireMessage::SearchMessagesResult {
                    request_id,
                    hits: Vec::new(),
                }));
            }
            let store = Arc::clone(&runtime.store);
            ctx.spawn_blocking_res(
                request_id,
                "search_messages_failed",
                move || {
                    store.search_daemon_messages_scoped(&trimmed, scoped_aid.as_deref(), eff_limit)
                },
                move |rows| WireMessage::SearchMessagesResult {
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
            )
        }
        WireMessage::ReadWorkspaceFile {
            request_id,
            cwd,
            path,
            max_bytes,
            offset_bytes,
            expected_etag,
        } => {
            let attachments_dir = runtime.attachments.attachments_dir().to_path_buf();
            let store = Arc::clone(&runtime.store);
            let roots_cache = Arc::clone(&runtime.media_preview.host_roots_cache);
            ctx.spawn_res(
                request_id,
                "read_file_failed",
                async move {
                    let extra = roots_cache
                        .resolve_extra_scope(
                            &store,
                            &path,
                            crate::media_preview::ExtraScopeRequestKind::WorkspaceFile,
                        )
                        .await;
                    let res = git::read_workspace_file_chunk_with_scope(
                        &expand_host_path(&cwd),
                        &path,
                        offset_bytes,
                        max_bytes,
                        expected_etag.as_deref(),
                        git::WorkspaceFileReadScope {
                            extra_attachments_dir: Some(&attachments_dir),
                            extra_allowed_roots: &extra.roots,
                            extra_allowed_temp_files: &[],
                            extra_allowed_referenced_files: &extra.referenced_files,
                            extra_allowed_media_files: &extra.media_files,
                        },
                    )
                    .await;
                    if let Err(ref err) = res {
                        tracing::warn!(
                            cwd = %cwd,
                            path = %path,
                            error = %err,
                            "ReadWorkspaceFile failed"
                        );
                    }
                    res.map(|f| (cwd, path, f))
                },
                move |(cwd, path, f)| {
                    WireMessage::WorkspaceFileContentResponse(Box::new(
                        orbit_protocol::WorkspaceFileContentResponsePayload {
                            request_id,
                            cwd,
                            path,
                            resolved_path: f.resolved_path,
                            content_kind: f.content_kind,
                            mime_type: f.mime_type,
                            content: f.content,
                            size_bytes: f.size_bytes,
                            truncated: f.truncated,
                            etag: f.etag,
                            mtime_unix_ms: f.mtime_unix_ms,
                            writable: f.writable,
                            line_ending: f.line_ending,
                            offset_bytes: f.offset_bytes,
                            next_offset_bytes: f.next_offset_bytes,
                            etag_mismatch: f.etag_mismatch,
                        },
                    ))
                },
            )
        }
        WireMessage::ReadMediaRange {
            request_id,
            cwd,
            path,
            offset_bytes,
            max_bytes,
            expected_etag,
            stream_id,
        } => {
            let attachments_dir = runtime.attachments.attachments_dir().to_path_buf();
            let store = Arc::clone(&runtime.store);
            let media_preview = Arc::clone(&runtime.media_preview);
            let out_tx = ctx.out_tx.clone();
            let zstd = ctx.zstd;
            let session_handle = ctx.session.clone();
            let high_priority =
                offset_bytes == 0 && max_bytes <= orbit_protocol::FAST_MEDIA_STREAM_CHUNK_BYTES;
            ctx.session.spawn_media_task(stream_id, async move {
                if session_handle.is_media_stream_cancelled(stream_id) {
                    return;
                }
                match media_preview
                    .read_media_range_fast(
                        &store,
                        &attachments_dir,
                        &expand_host_path(&cwd),
                        &cwd,
                        &path,
                        offset_bytes,
                        max_bytes,
                        expected_etag.as_deref(),
                    )
                    .await
                {
                    Ok(chunk) => {
                        let mut flags = 0u8;
                        if chunk.eof {
                            flags |= orbit_protocol::MEDIA_FRAME_FLAG_EOF;
                        }
                        if chunk.etag_mismatch {
                            flags |= orbit_protocol::MEDIA_FRAME_FLAG_ETAG_MISMATCH;
                        }
                        let frame = orbit_protocol::MediaBinaryFrame {
                            request_id,
                            offset_bytes: chunk.offset_bytes,
                            total_size_bytes: chunk.total_size_bytes,
                            flags,
                            mime_type: chunk.mime_type,
                            etag: chunk.etag,
                            data: chunk.data,
                        };
                        session_handle
                            .send_media_frame(frame, stream_id, high_priority, &out_tx)
                            .await;
                    }
                    Err(err) => {
                        tracing::warn!(
                            cwd = %cwd,
                            path = %path,
                            offset_bytes,
                            error = %err,
                            "ReadMediaRange failed"
                        );
                        let _ = out_tx
                            .send(SessionFrame::Wire {
                                msg: rpc_err(request_id, "read_media_failed", err),
                                zstd,
                            })
                            .await;
                    }
                }
            });
            None
        }
        WireMessage::ReadMediaPreview(req) => {
            let orbit_protocol::ReadMediaPreviewRequest {
                request_id,
                cwd,
                path,
                kind,
                offset_bytes,
                max_bytes,
                expected_etag,
                stream_id,
            } = *req;
            let attachments_dir = runtime.attachments.attachments_dir().to_path_buf();
            let store = Arc::clone(&runtime.store);
            let media_preview = Arc::clone(&runtime.media_preview);
            let out_tx = ctx.out_tx.clone();
            let zstd = ctx.zstd;
            let session_handle = ctx.session.clone();
            let high_priority = !matches!(kind, orbit_protocol::MediaPreviewKind::VideoFastStream)
                || offset_bytes == 0;
            ctx.session.spawn_media_task(stream_id, async move {
                if session_handle.is_media_stream_cancelled(stream_id) {
                    return;
                }
                match media_preview
                    .read_media_preview(
                        &store,
                        &attachments_dir,
                        &expand_host_path(&cwd),
                        &cwd,
                        &path,
                        kind,
                        offset_bytes,
                        max_bytes,
                        expected_etag.as_deref(),
                    )
                    .await
                {
                    Ok(result) => {
                        let chunk = result.payload;
                        let mut flags = 0u8;
                        if chunk.eof {
                            flags |= orbit_protocol::MEDIA_FRAME_FLAG_EOF;
                        }
                        if chunk.etag_mismatch {
                            flags |= orbit_protocol::MEDIA_FRAME_FLAG_ETAG_MISMATCH;
                        }
                        if result.passthrough_original {
                            flags |= orbit_protocol::MEDIA_FRAME_FLAG_PASSTHROUGH_ORIGINAL;
                        }
                        let frame = orbit_protocol::MediaBinaryFrame {
                            request_id,
                            offset_bytes: chunk.offset_bytes,
                            total_size_bytes: chunk.total_size_bytes,
                            flags,
                            mime_type: chunk.mime_type,
                            etag: chunk.etag,
                            data: chunk.data,
                        };
                        session_handle
                            .send_media_frame(frame, stream_id, high_priority, &out_tx)
                            .await;
                    }
                    Err(err) => {
                        let code = if err == "video_poster_unavailable" {
                            "video_poster_unavailable"
                        } else {
                            "read_media_failed"
                        };
                        if code != "video_poster_unavailable" {
                            tracing::warn!(
                                cwd = %cwd,
                                path = %path,
                                offset_bytes,
                                error = %err,
                                "ReadMediaPreview failed"
                            );
                        }
                        let _ = out_tx
                            .send(SessionFrame::Wire {
                                msg: rpc_err(request_id, code, err),
                                zstd,
                            })
                            .await;
                    }
                }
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
            let (symbol_index, lsp, hooks, inner_session) = (
                runtime.symbol_index.clone(),
                Arc::clone(&runtime.lsp),
                Arc::clone(&runtime.hooks),
                session.clone(),
            );
            ctx.spawn_auth_cwd(request_id, cwd, "write_file_denied", move |dir, cwd| async move {
                match write_workspace_file(&dir, &path, &content, expected_etag.as_deref(), force).await {
                    Ok(o) => {
                        if o.conflict.is_none() {
                            symbol_index.invalidate(&dir);
                            let (lsp_cwd, lsp_path, lsp_content) = (dir.clone(), path.clone(), content.clone());
                            inner_session.spawn_tracked(async move {
                                lsp.notify_file_saved(&lsp_cwd, &lsp_path, &lsp_content).await;
                            });
                            let hook_payload = serde_json::json!({
                                "event": "post_file_edit", "cwd": dir.to_string_lossy().to_string(),
                                "path": &path, "source": "workspace_editor",
                            });
                            let _ = hooks.dispatch_event_async_with_targets(
                                orbit_protocol::HookEventKind::PostFileEdit, Some(dir), vec![path.clone()], hook_payload,
                            );
                        }
                        WireMessage::WorkspaceFileWritten {
                            request_id, cwd, path, etag: o.etag, size_bytes: o.size_bytes,
                            mtime_unix_ms: o.mtime_unix_ms, conflict: o.conflict.map(Box::new),
                        }
                    }
                    Err(e) => rpc_err(request_id, "write_file_failed", e),
                }
            })
        }
        WireMessage::GitCheckoutBranch {
            request_id,
            cwd,
            branch,
            create,
            start_point,
        } => {
            let (store, symbol_index, bcast_tx) = (
                Arc::clone(&runtime.store),
                runtime.symbol_index.clone(),
                runtime.orchestrator.broadcast_tx.clone(),
            );
            ctx.spawn_wire(async move {
                let resolved = expand_host_path(&cwd);
                let root = match authorize_git_repo_root_mutation(&store, &resolved).await {
                    Ok(root) => root,
                    Err((msg, code)) => return rpc_err(request_id, code, msg),
                };
                match crate::git_collab::git_checkout_branch(
                    &resolved,
                    &branch,
                    create,
                    start_point.as_deref(),
                )
                .await
                {
                    Ok(res) => {
                        symbol_index.invalidate(&root);
                        let status =
                            inspect_git_status_for_request_cwd(&resolved, &root, &cwd).await;
                        let new_branch = status.branch.clone();
                        let canon_resolved = crate::platform::canonicalize_clean_async(&resolved)
                            .await
                            .unwrap_or_else(|_| resolved.clone());
                        let canon_root = crate::platform::canonicalize_clean_async(&root)
                            .await
                            .unwrap_or_else(|_| root.clone());
                        let store_for_ws = Arc::clone(&store);
                        let updated_workspaces = tokio::task::spawn_blocking(move || {
                            let mut out = Vec::new();
                            if let Ok(all_ws) = store_for_ws.list_workspaces() {
                                for mut ws in all_ws {
                                    if ws.archived_at.is_some() {
                                        continue;
                                    }
                                    let ws_path = expand_host_path(&ws.cwd);
                                    let canon_ws = crate::platform::canonicalize_clean(&ws_path)
                                        .unwrap_or(ws_path);
                                    if (canon_ws == canon_resolved || canon_ws == canon_root)
                                        && ws.git_branch != new_branch
                                    {
                                        ws.git_branch = new_branch.clone();
                                        ws.updated_at = chrono::Utc::now();
                                        if store_for_ws.upsert_workspace(&ws).is_ok() {
                                            out.push(ws);
                                        }
                                    }
                                }
                            }
                            out
                        })
                        .await
                        .unwrap_or_default();
                        for ws in updated_workspaces {
                            let _ = bcast_tx
                                .send(crate::manager::DaemonBroadcast::WorkspaceUpdated(ws));
                        }
                        WireMessage::GitBranchCheckedOut {
                            request_id,
                            cwd,
                            result: Box::new(res),
                            status: Some(Box::new(status)),
                        }
                    }
                    Err(e) => rpc_err(request_id, e.code(), e),
                }
            })
        }
        other => return Err(Box::new(other)),
    };
    Ok(reply)
}
