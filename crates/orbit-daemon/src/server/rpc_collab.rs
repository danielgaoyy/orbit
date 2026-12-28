use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::path::PathBuf;
use std::sync::Arc;

use orbit_protocol::{MeshScope, WireMessage};
use uuid::Uuid;

use crate::manager::{AgentOrchestrator, DaemonBroadcast};
use crate::plugins;
use crate::server::auth::SessionAuth;
use crate::server::policy::is_agent_id_visible_to_session_async;
use crate::server::session::{
    BindTerminalStreamOutcome, RpcCtx, bind_terminal_stream_to_client, ensure_local_agent_visible,
    rpc_ack, rpc_blocking_map, rpc_dispatch_ack, rpc_dispatch_blocking_inline, rpc_dispatch_map,
    rpc_dispatch_spawn, rpc_err, rpc_map, rpc_store_map, run_blocking_ok, run_blocking_rpc,
    run_blocking_store,
};
use crate::server::upgrade::{
    audit_entry_to_personal_agent_activity, authorize_optional_mcp_cwd, expand_host_path,
};

async fn host_sync_rpc(
    orch: &Arc<AgentOrchestrator>,
    request_id: Uuid,
    err_code: &str,
    work: impl FnOnce(&AgentOrchestrator) -> anyhow::Result<orbit_protocol::HostSyncState>
    + Send
    + 'static,
) -> Option<WireMessage> {
    let orch = Arc::clone(orch);
    rpc_blocking_map(
        request_id,
        err_code,
        move || work(&orch),
        move |state| WireMessage::HostSyncStateSnapshot {
            request_id,
            state: Box::new(state),
        },
    )
    .await
}

fn spawn_external_mcp<Fut: Future<Output = WireMessage> + Send + 'static>(
    ctx: &RpcCtx<'_>,
    request_id: Uuid,
    cwd: Option<String>,
    run: impl FnOnce(PathBuf, Option<PathBuf>) -> Fut + Send + 'static,
) -> Option<WireMessage> {
    let (home, store) = (ctx.runtime.home_dir.clone(), Arc::clone(&ctx.runtime.store));
    ctx.spawn_wire(async move {
        match authorize_optional_mcp_cwd(&store, cwd).await {
            Ok(auth_cwd) => run(home, auth_cwd).await,
            Err(e) => rpc_err(request_id, "unauthorized_workspace_cwd", e),
        }
    })
}

macro_rules! dispatch_host_sync {
    ($orch:expr, $req:expr; $( $var:ident { request_id: $rid:ident $(, $f:ident)* } => $code:expr => |$o:ident| $call:expr );* $(;)?) => {
        match $req {
            $( WireMessage::$var { request_id: $rid $(, $f)* } => return Ok(host_sync_rpc($orch, $rid, $code, move |$o| $call).await), )*
            other => other,
        }
    };
}

#[allow(clippy::too_many_lines, clippy::too_many_arguments)]
pub(crate) async fn handle_wire_rpc_workspace_collab_and_lsp(
    ctx: &RpcCtx<'_>,
    session_id: Uuid,
    auth: &SessionAuth,
    session_scope: Option<&MeshScope>,
    req: WireMessage,
    subscribed_agents: &Arc<std::sync::Mutex<HashSet<String>>>,
    slot_to_terminal: &mut HashMap<u8, (String, tokio::task::AbortHandle)>,
) -> Result<Option<WireMessage>, Box<WireMessage>> {
    let runtime = ctx.runtime;
    let orch = &runtime.orchestrator;

    let req = dispatch_host_sync!(orch, req;
        GetHostSyncState { request_id: r } => "host_sync_error" => |o| o.get_host_sync_state();
        UpsertHostProject { request_id: r, project } => "upsert_host_project_failed" => |o| o.upsert_host_project(project);
        DeleteHostProject { request_id: r, project_id } => "delete_host_project_failed" => |o| o.delete_host_project(&project_id);
        SetHostProjectOrder { request_id: r, project_order, project_sort_mode } => "set_project_order_failed" => |o| o.set_host_project_order(project_order, project_sort_mode);
        MergeHostClientUiPrefs { request_id: r, prefs } => "merge_ui_prefs_failed" => |o| o.merge_host_client_ui_prefs(*prefs);
    );

    let req = rpc_dispatch_ack!(req;
        MoveAgentToWorkspace { request_id: r, agent_id, target_workspace_id, new_workspace_title, make_unclassified } => "move_agent_failed" => orch.move_agent_to_workspace_v2(&agent_id, target_workspace_id, new_workspace_title, make_unclassified).await;
        MergeWorkspaces { request_id: r, source_workspace_id, target_workspace_id } => "merge_workspaces_failed" => orch.merge_workspaces(&source_workspace_id, &target_workspace_id).await;
        ResolveWorkspaceConflict { request_id: r, workspace_id, file_path, resolution, resolved_by } => "resolve_conflict_failed" => orch.resolve_workspace_conflict(&workspace_id, file_path.as_deref(), resolution.as_deref(), resolved_by.as_deref().or(Some("user")), None).await.map(|_| ());
        DismissClusterSuggestion { request_id: r, agent_id } => "dismiss_cluster_failed" => orch.dismiss_cluster_suggestion(&agent_id);
        RecommendPermission { request_id: r, agent_id, permission_request_id, decision, reason } => "recommend_permission_failed" => orch.recommend_permission(&agent_id, &permission_request_id, decision, reason).await;
        ResolvePlanApproval { request_id: r, agent_id, permission_request_id, action, edited_plan_markdown, feedback, target_mode } => "resolve_plan_approval_failed" => Box::pin(orch.resolve_plan_approval(&agent_id, permission_request_id, action, edited_plan_markdown, feedback, target_mode)).await;
        AnswerQuestion { request_id: r, agent_id, question_request_id, answers } => "answer_question_failed" => orch.answer_question(&agent_id, question_request_id, answers).await;
        SendTerminalKeys { request_id: r, terminal_id, text, keys } => "send_terminal_keys_failed" => orch.send_terminal_keys(&terminal_id, text.as_deref(), &keys).await;
    );

    let req = rpc_dispatch_map!(req;
        PreviewRewindAgent { request_id: r, agent_id, to_seq } => "preview_rewind_failed" => orch.preview_rewind_agent(&agent_id, to_seq).await => |o| WireMessage::RewindPreviewResult { request_id: r, agent_id: o.agent_id, to_seq: o.to_seq, checkpoint_kind: o.checkpoint_kind, files: o.files, external_conflicts: o.external_conflicts, safety_warnings: o.safety_warnings.map(Box::new) };
        RewindAgent { request_id: r, agent_id, to_before_seq, restore_files, restore_paths } => "rewind_failed" => orch.rewind_agent(&agent_id, to_before_seq, restore_files, restore_paths, session_id).await => |o| WireMessage::AgentRewound { request_id: Some(r), agent: Box::new(o.agent), to_before_seq: o.to_before_seq, events: o.events, restored_files: o.restored_files, restored_prompt: o.restored_prompt, notice: o.notice };
        CaptureTerminal { request_id: r, terminal_id, lines } => "capture_terminal_failed" => orch.capture_terminal_text(&terminal_id, lines).await => |text| WireMessage::TerminalCaptured { request_id: r, terminal_id, text };
        RefreshAcpRegistry { request_id: r, registry_url } => "refresh_acp_registry_failed" => orbit_providers::refresh_acp_registry(&runtime.home_dir, registry_url.as_deref()).await => |(agents, warning)| { let _ = orch.broadcast_tx.send(DaemonBroadcast::AcpAgentsUpdated(agents.clone())); WireMessage::AcpAgentsSnapshot { request_id: r, agents, warning } };
    );

    let req = rpc_dispatch_blocking_inline!(req;
        ReorderPinnedAgents { request_id: r, ordered_agent_ids, updated_at_ms } [o = Arc::clone(orch)] => "reorder_pinned_agents_failed" => o.reorder_pinned_agents(ordered_agent_ids, updated_at_ms) => |_| WireMessage::Ack { request_id: r };
        GetWorkspaceBoard { request_id: r, workspace_id } [o = Arc::clone(orch)] => "get_board_failed" => o.get_workspace_board(&workspace_id) => |board| WireMessage::WorkspaceBoardSnapshot { request_id: r, board, conflict: false };
        UpdateWorkspaceBoard { request_id: r, workspace_id, content, section, updated_by, expected_revision } [o = Arc::clone(orch)] => "update_board_failed" => o.update_workspace_board_cas(&workspace_id, &content, section.as_deref(), expected_revision, updated_by.as_deref().or(Some("user")), None) => |res| { let (board, conflict) = match res { Ok(b) => (b, false), Err(b) => (b, true) }; WireMessage::WorkspaceBoardSnapshot { request_id: r, board, conflict } };
        ListWorkspaceEvents { request_id: r, workspace_id, limit } [o = Arc::clone(orch), ws = workspace_id.clone()] => "list_ws_events_failed" => o.list_active_workspace_events(&workspace_id, limit.unwrap_or(50) as usize) => |events| WireMessage::WorkspaceEventsSnapshot { request_id: r, workspace_id: ws, events };
        UpdateWorkspaceGoal { request_id: r, workspace_id, title, mission_goal } [o = Arc::clone(orch)] => "update_ws_goal_failed" => o.update_workspace_goal(&workspace_id, title, mission_goal) => |_| WireMessage::Ack { request_id: r };
        ResetWorkspaceBoard { request_id: r, workspace_id, new_goal, keep_notes, updated_by } [o = Arc::clone(orch)] => "reset_board_failed" => o.reset_workspace_board(&workspace_id, new_goal, keep_notes, updated_by.as_deref().or(Some("user")), None) => |board| WireMessage::WorkspaceBoardSnapshot { request_id: r, board, conflict: false };
        ListPersonalAgentActivity { request_id: r, limit, since_ms } [s = Arc::clone(&runtime.store), clamped = limit.min(200)] => "list_personal_agent_activity_failed" => s.list_audit_events_since(clamped, Some(orbit_protocol::AUDIT_CATEGORY_PERSONAL_AGENT_DECISION), since_ms) => |rows| WireMessage::PersonalAgentActivitySnapshot { request_id: r, entries: rows.into_iter().map(audit_entry_to_personal_agent_activity).collect() };
        ListProfiles { request_id: r } [s = Arc::clone(&runtime.store)] => "store_error" => s.list_profiles() => |profiles| WireMessage::ProfilesSnapshot { request_id: r, profiles };
        DeleteProfile { request_id: r, profile_id } [s = Arc::clone(&runtime.store)] => "delete_profile_failed" => s.delete_profile(&profile_id) => |()| WireMessage::Ack { request_id: r };
        UpsertCustomAcpAgent { request_id: r, spec } [home = runtime.home_dir.clone()] => "upsert_acp_agent_failed" => { orbit_providers::upsert_custom_acp_agent(&home, *spec)?; Ok::<_, String>(orbit_providers::list_acp_agents(&home)) } => |agents| { let _ = orch.broadcast_tx.send(DaemonBroadcast::AcpAgentsUpdated(agents.clone())); WireMessage::AcpAgentsSnapshot { request_id: r, agents, warning: None } };
    );

    let req = rpc_dispatch_spawn!(ctx, req;
        OrganizeProjectWorkspaces { request_id: r, project_root, agent_ids, auto_apply } [o = Arc::clone(orch)] => "organize_workspaces_failed" => o.organize_project_workspaces(Some(r), &project_root, agent_ids, auto_apply).await => |_| WireMessage::Ack { request_id: r };
        SummarizeAgent { request_id: r, agent_id } [o = Arc::clone(orch)] => "summarize_agent_failed" => o.summarize_agent(&agent_id).await => |_| WireMessage::Ack { request_id: r };
    );

    let reply = match req {
        WireMessage::UpdateAgent(boxed) => {
            let r = *boxed;
            rpc_ack(
                r.request_id,
                "update_agent_failed",
                Box::pin(orch.update_agent(
                    &r.agent_id,
                    r.title,
                    r.model,
                    r.effort,
                    r.fast_mode,
                    r.mode,
                    r.labels,
                    r.handle,
                    r.task_summary,
                ))
                .await,
            )
        }
        WireMessage::HarvestConversation {
            request_id,
            agent_id,
            summary_note,
            append_to_workspace_board,
        } => {
            runtime.finish_subs.cancel_for_caller(&agent_id).await;
            rpc_map(
                request_id,
                "harvest_conversation_failed",
                orch.harvest_conversation(
                    &agent_id,
                    summary_note,
                    append_to_workspace_board,
                    Some("user"),
                )
                .await,
                |(summary, workspace_id)| WireMessage::ConversationHarvested {
                    request_id,
                    agent_id,
                    workspace_id,
                    summary,
                },
            )
        }
        WireMessage::ListPendingPermissions {
            request_id,
            agent_id,
        } => {
            if let Some(ref target_aid) = agent_id
                && let Err(err) = ensure_local_agent_visible(
                    runtime,
                    auth,
                    session_scope,
                    request_id,
                    target_aid,
                    "agent",
                )
                .await
            {
                return Ok(Some(err));
            }
            let mut permissions = orch.list_pending_permissions(agent_id.as_deref()).await;
            if auth.is_mesh_token() {
                let mut visible = Vec::with_capacity(permissions.len());
                for p in permissions {
                    if is_agent_id_visible_to_session_async(
                        runtime,
                        auth,
                        session_scope,
                        &p.agent_id,
                    )
                    .await
                    {
                        visible.push(p);
                    }
                }
                permissions = visible;
            }
            Some(WireMessage::PendingPermissionsSnapshot {
                request_id,
                permissions,
            })
        }
        WireMessage::ResolvePermission {
            request_id,
            agent_id,
            permission_request_id,
            decision,
            agent_originated,
        } => {
            let res = if agent_originated {
                Box::pin(orch.resolve_permission_by_agent(
                    &agent_id,
                    permission_request_id,
                    decision,
                ))
                .await
            } else {
                Box::pin(orch.resolve_permission(&agent_id, permission_request_id, decision)).await
            };
            rpc_ack(request_id, "resolve_permission_failed", res)
        }
        WireMessage::SubscribeTimeline {
            request_id,
            agent_id,
            since_seq,
            tail_limit,
        } => {
            let aid_bg = agent_id.clone();
            let result = run_blocking_store(&runtime.store, move |s| -> anyhow::Result<_> {
                let page_bytes = orbit_protocol::MAX_WIRE_TIMELINE_PAGE_BYTES;
                if let Some(tail) = tail_limit.filter(|&n| n > 0) {
                    let capped = (tail as usize).clamp(1, 2000);
                    let (events, has_older) = if since_seq == 0 {
                        s.fetch_timeline_tail_budgeted(&aid_bg, capped, page_bytes)?
                    } else {
                        match s
                            .fetch_timeline_since_budgeted(&aid_bg, since_seq, capped, page_bytes)?
                        {
                            (events, false) => (events, false),
                            (_, true) => {
                                s.fetch_timeline_tail_budgeted(&aid_bg, capped, page_bytes)?
                            }
                        }
                    };
                    let outline = s
                        .fetch_timeline_outline_prompts(&aid_bg)
                        .unwrap_or_default();
                    Ok((events, outline, false, has_older, true))
                } else {
                    let (events, has_more) =
                        s.fetch_timeline_since_budgeted(&aid_bg, since_seq, 2000, page_bytes)?;
                    let outline = if since_seq == 0 {
                        s.fetch_timeline_outline_prompts(&aid_bg)
                            .unwrap_or_default()
                    } else {
                        Vec::new()
                    };
                    Ok((events, outline, has_more, false, !has_more))
                }
            })
            .await;
            rpc_map(
                request_id,
                "timeline_error",
                result,
                |(events, outline_prompts, has_more, has_older_history, sub_live)| {
                    if sub_live {
                        subscribed_agents
                            .lock()
                            .unwrap_or_else(|p| p.into_inner())
                            .insert(agent_id.clone());
                    }
                    WireMessage::TimelineCatchup {
                        request_id,
                        outline_prompts,
                        agent_id,
                        events,
                        has_more,
                        has_older_history,
                    }
                },
            )
        }
        WireMessage::FetchTimelineBefore {
            request_id,
            agent_id,
            before_seq,
            limit,
        } => {
            let capped = if limit == 0 {
                300
            } else {
                (limit as usize).clamp(1, 1000)
            };
            let aid_bg = agent_id.clone();
            rpc_store_map(
                &runtime.store,
                request_id,
                "timeline_history_error",
                move |s| {
                    s.fetch_timeline_before_budgeted(
                        &aid_bg,
                        before_seq,
                        capped,
                        orbit_protocol::MAX_WIRE_TIMELINE_PAGE_BYTES,
                    )
                },
                |(events, has_more_older)| WireMessage::TimelineHistoryPage {
                    request_id,
                    agent_id,
                    events,
                    has_more_older,
                },
            )
            .await
        }

        // Terminals
        WireMessage::ListTerminals { request_id } => Some(WireMessage::TerminalsSnapshot {
            request_id,
            terminals: orch.list_live_terminals().await,
        }),
        WireMessage::CreateTerminal {
            request_id,
            cwd,
            title,
            cols,
            rows,
            slot: requested_slot,
        } => match orch.create_terminal(cwd, title, cols, rows).await {
            Ok(terminal) => {
                let slot = requested_slot.map(|s| s.clamp(1, 250)).unwrap_or_else(|| {
                    (1u8..=250u8)
                        .find(|s| !slot_to_terminal.contains_key(s))
                        .unwrap_or(1u8)
                });
                match bind_terminal_stream_to_client(
                    runtime,
                    &terminal.terminal_id,
                    slot,
                    request_id,
                    ctx.zstd,
                    slot_to_terminal,
                    ctx.out_tx,
                )
                .await
                {
                    BindTerminalStreamOutcome::Bound | BindTerminalStreamOutcome::SessionClosed => {
                        None
                    }
                    BindTerminalStreamOutcome::NotFound => Some(rpc_err(
                        request_id,
                        "create_terminal_failed",
                        "terminal disappeared before stream attach",
                    )),
                }
            }
            Err(e) => Some(rpc_err(request_id, "create_terminal_failed", e)),
        },
        WireMessage::AttachTerminal {
            request_id,
            terminal_id,
            slot,
        } => {
            match bind_terminal_stream_to_client(
                runtime,
                &terminal_id,
                slot,
                request_id,
                ctx.zstd,
                slot_to_terminal,
                ctx.out_tx,
            )
            .await
            {
                BindTerminalStreamOutcome::Bound | BindTerminalStreamOutcome::SessionClosed => None,
                BindTerminalStreamOutcome::NotFound => Some(rpc_err(
                    request_id,
                    "terminal_not_found",
                    "terminal does not exist",
                )),
            }
        }
        WireMessage::KillTerminal {
            request_id,
            terminal_id,
        } => {
            slot_to_terminal.retain(|_, (tid, handle)| {
                if tid == &terminal_id {
                    handle.abort();
                    false
                } else {
                    true
                }
            });
            rpc_ack(
                request_id,
                "kill_terminal_failed",
                orch.kill_terminal(&terminal_id).await,
            )
        }
        WireMessage::UpsertProfile {
            request_id,
            mut profile,
        } => {
            if profile.profile_id.trim().is_empty() {
                profile.profile_id = format!("prof_{}", &Uuid::new_v4().simple().to_string()[..8]);
            }
            profile.updated_at = chrono::Utc::now();
            let profile_bg = profile.clone();
            rpc_store_map(
                &runtime.store,
                request_id,
                "upsert_profile_failed",
                move |s| s.upsert_profile(&profile_bg),
                |()| WireMessage::ProfileUpserted {
                    request_id,
                    profile,
                },
            )
            .await
        }

        // ACP Agent Registry
        WireMessage::ListAcpAgents { request_id } => {
            let home = runtime.home_dir.clone();
            rpc_map(
                request_id,
                "list_acp_agents_failed",
                run_blocking_ok(move || orbit_providers::list_acp_agents(&home)).await,
                |agents| WireMessage::AcpAgentsSnapshot {
                    request_id,
                    agents,
                    warning: None,
                },
            )
        }
        WireMessage::DeleteCustomAcpAgent {
            request_id,
            agent_id,
        } => {
            let (home, id_bg) = (runtime.home_dir.clone(), agent_id.clone());
            match run_blocking_rpc(move || {
                let removed = orbit_providers::delete_custom_acp_agent(&home, &id_bg)?;
                Ok::<_, String>((removed, orbit_providers::list_acp_agents(&home)))
            })
            .await
            {
                Ok((true, agents)) => {
                    let _ = orch
                        .broadcast_tx
                        .send(DaemonBroadcast::AcpAgentsUpdated(agents.clone()));
                    Some(WireMessage::AcpAgentsSnapshot {
                        request_id,
                        agents,
                        warning: None,
                    })
                }
                Ok((false, _)) => Some(rpc_err(
                    request_id,
                    "not_found",
                    format!("custom ACP agent `{agent_id}` not found"),
                )),
                Err(e) => Some(rpc_err(request_id, "delete_acp_agent_failed", e)),
            }
        }
        WireMessage::TestAcpAgent {
            request_id,
            agent_id,
            cwd,
        } => {
            let (home, id_bg) = (runtime.home_dir.clone(), agent_id.clone());
            let spec_opt =
                run_blocking_ok(move || orbit_providers::get_acp_agent_spec(&home, &id_bg))
                    .await
                    .ok()
                    .flatten();
            let result = match spec_opt {
                Some(spec) => {
                    let cwd_path = cwd
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(expand_host_path);
                    orbit_providers::probe_acp_agent(&spec, cwd_path.as_deref()).await
                }
                None => orbit_protocol::AcpProbeResult {
                    agent_id,
                    ok: false,
                    protocol_version: None,
                    server_name: None,
                    server_version: None,
                    capabilities_summary: Vec::new(),
                    auth_methods: Vec::new(),
                    latency_ms: 0,
                    error: Some("ACP agent not found in registry on this host".to_string()),
                },
            };
            Some(WireMessage::AcpAgentProbeResult {
                request_id,
                result: Box::new(result),
            })
        }

        // External MCP Server Manager
        WireMessage::ListExternalMcpServers { request_id, cwd } => {
            let cache_lock = Arc::clone(&runtime.mcp_probe_cache);
            spawn_external_mcp(ctx, request_id, cwd, move |home, auth_cwd| async move {
                let cache = cache_lock.read().await.clone();
                match run_blocking_ok(move || {
                    crate::mcp_servers::list_external_mcp_servers(
                        &home,
                        auth_cwd.as_deref(),
                        &cache,
                    )
                })
                .await
                {
                    Ok(servers) => WireMessage::ExternalMcpServersSnapshot {
                        request_id,
                        servers,
                    },
                    Err(e) => rpc_err(request_id, "list_external_mcp_servers_failed", e),
                }
            })
        }
        WireMessage::UpsertExternalMcpServer {
            request_id,
            scope,
            cwd,
            name,
            transport,
            env,
            headers,
            keep_existing_secrets,
            enabled,
            create_only,
        } => {
            let (cache_lock, config_lock) = (
                Arc::clone(&runtime.mcp_probe_cache),
                Arc::clone(&runtime.mcp_config_lock),
            );
            let server_id = match scope {
                orbit_protocol::McpWriteScope::User => format!("orbit_user:{}", name.trim()),
                orbit_protocol::McpWriteScope::Project => {
                    format!("project_dot_mcp:{}", name.trim())
                }
            };
            spawn_external_mcp(ctx, request_id, cwd, move |home, auth_cwd| async move {
                let _guard = config_lock.lock().await;
                let cache_key =
                    crate::mcp_servers::probe_cache_key(&server_id, auth_cwd.as_deref());
                let mut cache = cache_lock.read().await.clone();
                cache.remove(&cache_key);
                let input = crate::mcp_servers::UpsertExternalMcpInput {
                    scope,
                    cwd: auth_cwd,
                    name,
                    transport: *transport,
                    env,
                    headers,
                    keep_existing_secrets,
                    enabled,
                    create_only,
                };
                match run_blocking_rpc(move || {
                    crate::mcp_servers::upsert_external_mcp_server(&home, input, &cache)
                })
                .await
                {
                    Ok(servers) => {
                        cache_lock.write().await.remove(&cache_key);
                        WireMessage::ExternalMcpServersSnapshot {
                            request_id,
                            servers,
                        }
                    }
                    Err(e) => rpc_err(request_id, "upsert_external_mcp_server_failed", e),
                }
            })
        }
        WireMessage::ToggleExternalMcpServer {
            request_id,
            server_id,
            enabled,
            cwd,
        } => {
            let (cache_lock, config_lock) = (
                Arc::clone(&runtime.mcp_probe_cache),
                Arc::clone(&runtime.mcp_config_lock),
            );
            spawn_external_mcp(ctx, request_id, cwd, move |home, auth_cwd| async move {
                let _guard = config_lock.lock().await;
                let cache = cache_lock.read().await.clone();
                match run_blocking_rpc(move || {
                    crate::mcp_servers::toggle_external_mcp_server(
                        &home,
                        &server_id,
                        enabled,
                        auth_cwd.as_deref(),
                        &cache,
                    )
                })
                .await
                {
                    Ok(servers) => WireMessage::ExternalMcpServersSnapshot {
                        request_id,
                        servers,
                    },
                    Err(e) => rpc_err(request_id, "toggle_external_mcp_server_failed", e),
                }
            })
        }
        WireMessage::DeleteExternalMcpServer {
            request_id,
            server_id,
            cwd,
        } => {
            let (cache_lock, config_lock) = (
                Arc::clone(&runtime.mcp_probe_cache),
                Arc::clone(&runtime.mcp_config_lock),
            );
            spawn_external_mcp(ctx, request_id, cwd, move |home, auth_cwd| async move {
                let _guard = config_lock.lock().await;
                let cache_key =
                    crate::mcp_servers::probe_cache_key(&server_id, auth_cwd.as_deref());
                let mut cache = cache_lock.read().await.clone();
                cache.remove(&cache_key);
                match run_blocking_rpc(move || {
                    crate::mcp_servers::delete_external_mcp_server(
                        &home,
                        &server_id,
                        auth_cwd.as_deref(),
                        &cache,
                    )
                })
                .await
                {
                    Ok(servers) => {
                        cache_lock.write().await.remove(&cache_key);
                        WireMessage::ExternalMcpServersSnapshot {
                            request_id,
                            servers,
                        }
                    }
                    Err(e) => rpc_err(request_id, "delete_external_mcp_server_failed", e),
                }
            })
        }
        WireMessage::ProbeExternalMcpServer {
            request_id,
            server_id,
            cwd,
        } => {
            let cache_lock = Arc::clone(&runtime.mcp_probe_cache);
            spawn_external_mcp(ctx, request_id, cwd, move |home, auth_cwd| async move {
                let result = crate::mcp_servers::probe_external_mcp_server(
                    &home,
                    &server_id,
                    auth_cwd.as_deref(),
                )
                .await;
                let cache_key =
                    crate::mcp_servers::probe_cache_key(&server_id, auth_cwd.as_deref());
                crate::mcp_servers::insert_probe_cache(
                    &mut *cache_lock.write().await,
                    cache_key,
                    result.clone(),
                );
                WireMessage::ExternalMcpProbeResponse {
                    request_id,
                    server_id,
                    result: Box::new(result),
                }
            })
        }

        // Plugins
        WireMessage::ListPlugins { request_id }
        | WireMessage::InstallPlugin { request_id, .. }
        | WireMessage::SetPluginEnabled { request_id, .. }
        | WireMessage::UninstallPlugin { request_id, .. }
        | WireMessage::InvokePluginOp { request_id, .. }
        | WireMessage::RenderPluginUi { request_id, .. } => {
            let rt = Arc::clone(runtime);
            ctx.spawn_wire(async move {
                plugins::handle_rpc(&rt, req, request_id)
                    .await
                    .unwrap_or_else(|e| rpc_err(request_id, "plugin_error", e))
            })
        }
        other => return Err(Box::new(other)),
    };
    Ok(reply)
}
