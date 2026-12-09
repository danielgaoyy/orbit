use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use orbit_protocol::{MeshScope, WireMessage};
use tokio::sync::mpsc;
use uuid::Uuid;

use crate::manager::DaemonBroadcast;
use crate::server::auth::SessionAuth;
use crate::server::policy::{is_agent_id_visible_to_session_async, is_agent_visible_to_session};
use crate::server::session::{
    BindTerminalStreamOutcome, SessionContext, SessionFrame, bind_terminal_stream_to_client,
    rpc_err, run_blocking_rpc, run_blocking_store,
};
use crate::server::upgrade::{
    audit_entry_to_personal_agent_activity, authorize_optional_mcp_cwd,
    authorize_workspace_mutation_cwd, expand_host_path,
};
use crate::{DaemonRuntime, plugins};

#[allow(clippy::too_many_lines, clippy::too_many_arguments)]
pub(crate) async fn handle_wire_rpc_workspace_collab_and_lsp(
    runtime: &Arc<DaemonRuntime>,
    session_id: Uuid,
    session: &SessionContext,
    auth: &SessionAuth,
    session_scope: &Option<MeshScope>,
    req: WireMessage,
    use_zstd: &bool,
    subscribed_agents: &Arc<std::sync::Mutex<HashSet<String>>>,
    slot_to_terminal: &mut HashMap<u8, (String, tokio::task::AbortHandle)>,
    out_tx: &mpsc::Sender<SessionFrame>,
) -> Result<Option<WireMessage>, Box<WireMessage>> {
    let reply = match req {
        WireMessage::UpdateAgent(req) => {
            let orbit_protocol::UpdateAgentRequest {
                request_id,
                agent_id,
                title,
                model,
                effort,
                fast_mode,
                mode,
                labels,
                handle,
                task_summary,
            } = *req;
            match Box::pin(runtime.orchestrator.update_agent(
                &agent_id,
                title,
                model,
                effort,
                fast_mode,
                mode,
                labels,
                handle,
                task_summary,
            ))
            .await
            {
                Ok(_) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "update_agent_failed", e)),
            }
        }
        WireMessage::GetHostSyncState { request_id } => {
            let orch = Arc::clone(&runtime.orchestrator);
            match run_blocking_rpc(move || orch.get_host_sync_state()).await {
                Ok(state) => Some(WireMessage::HostSyncStateSnapshot {
                    request_id,
                    state: Box::new(state),
                }),
                Err(e) => Some(rpc_err(request_id, "host_sync_error", e)),
            }
        }
        WireMessage::UpsertHostProject {
            request_id,
            project,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            match run_blocking_rpc(move || orch.upsert_host_project(project)).await {
                Ok(state) => Some(WireMessage::HostSyncStateSnapshot {
                    request_id,
                    state: Box::new(state),
                }),
                Err(e) => Some(rpc_err(request_id, "upsert_host_project_failed", e)),
            }
        }
        WireMessage::DeleteHostProject {
            request_id,
            project_id,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            match run_blocking_rpc(move || orch.delete_host_project(&project_id)).await {
                Ok(state) => Some(WireMessage::HostSyncStateSnapshot {
                    request_id,
                    state: Box::new(state),
                }),
                Err(e) => Some(rpc_err(request_id, "delete_host_project_failed", e)),
            }
        }
        WireMessage::SetHostProjectOrder {
            request_id,
            project_order,
            project_sort_mode,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            match run_blocking_rpc(move || {
                orch.set_host_project_order(project_order, project_sort_mode)
            })
            .await
            {
                Ok(state) => Some(WireMessage::HostSyncStateSnapshot {
                    request_id,
                    state: Box::new(state),
                }),
                Err(e) => Some(rpc_err(request_id, "set_project_order_failed", e)),
            }
        }
        WireMessage::MergeHostClientUiPrefs { request_id, prefs } => {
            let orch = Arc::clone(&runtime.orchestrator);
            match run_blocking_rpc(move || orch.merge_host_client_ui_prefs(*prefs)).await {
                Ok(state) => Some(WireMessage::HostSyncStateSnapshot {
                    request_id,
                    state: Box::new(state),
                }),
                Err(e) => Some(rpc_err(request_id, "merge_ui_prefs_failed", e)),
            }
        }
        WireMessage::ReorderPinnedAgents {
            request_id,
            ordered_agent_ids,
            updated_at_ms,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            match run_blocking_rpc(move || {
                orch.reorder_pinned_agents(ordered_agent_ids, updated_at_ms)
            })
            .await
            {
                Ok(_) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "reorder_pinned_agents_failed", e)),
            }
        }
        WireMessage::GetWorkspaceBoard {
            request_id,
            workspace_id,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            match run_blocking_rpc(move || orch.get_workspace_board(&workspace_id)).await {
                Ok(board) => Some(WireMessage::WorkspaceBoardSnapshot {
                    request_id,
                    board,
                    conflict: false,
                }),
                Err(e) => Some(rpc_err(request_id, "get_board_failed", e)),
            }
        }
        WireMessage::UpdateWorkspaceBoard {
            request_id,
            workspace_id,
            content,
            section,
            updated_by,
            expected_revision,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            match run_blocking_rpc(move || {
                orch.update_workspace_board_cas(
                    &workspace_id,
                    &content,
                    section.as_deref(),
                    expected_revision,
                    updated_by.as_deref().or(Some("user")),
                    None,
                )
            })
            .await
            {
                Ok(Ok(board)) => Some(WireMessage::WorkspaceBoardSnapshot {
                    request_id,
                    board,
                    conflict: false,
                }),
                Ok(Err(current)) => Some(WireMessage::WorkspaceBoardSnapshot {
                    request_id,
                    board: current,
                    conflict: true,
                }),
                Err(e) => Some(rpc_err(request_id, "update_board_failed", e)),
            }
        }
        WireMessage::ListWorkspaceEvents {
            request_id,
            workspace_id,
            limit,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            let ws_for_err = workspace_id.clone();
            match run_blocking_rpc(move || {
                orch.list_active_workspace_events(&workspace_id, limit.unwrap_or(50) as usize)
            })
            .await
            {
                Ok(events) => Some(WireMessage::WorkspaceEventsSnapshot {
                    request_id,
                    workspace_id: ws_for_err,
                    events,
                }),
                Err(e) => Some(rpc_err(request_id, "list_ws_events_failed", e)),
            }
        }
        WireMessage::UpdateWorkspaceGoal {
            request_id,
            workspace_id,
            title,
            mission_goal,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            match run_blocking_rpc(move || {
                orch.update_workspace_goal(&workspace_id, title, mission_goal)
            })
            .await
            {
                Ok(_) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "update_ws_goal_failed", e)),
            }
        }
        WireMessage::ResetWorkspaceBoard {
            request_id,
            workspace_id,
            new_goal,
            keep_notes,
            updated_by,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            match run_blocking_rpc(move || {
                orch.reset_workspace_board(
                    &workspace_id,
                    new_goal,
                    keep_notes,
                    updated_by.as_deref().or(Some("user")),
                    None,
                )
            })
            .await
            {
                Ok(board) => Some(WireMessage::WorkspaceBoardSnapshot {
                    request_id,
                    board,
                    conflict: false,
                }),
                Err(e) => Some(rpc_err(request_id, "reset_board_failed", e)),
            }
        }
        WireMessage::HarvestConversation {
            request_id,
            agent_id,
            summary_note,
            append_to_workspace_board,
        } => {
            runtime.finish_subs.cancel_for_caller(&agent_id).await;
            match runtime
                .orchestrator
                .harvest_conversation(
                    &agent_id,
                    summary_note,
                    append_to_workspace_board,
                    Some("user"),
                )
                .await
            {
                Ok((summary, workspace_id)) => Some(WireMessage::ConversationHarvested {
                    request_id,
                    agent_id,
                    workspace_id,
                    summary,
                }),
                Err(e) => Some(rpc_err(request_id, "harvest_conversation_failed", e)),
            }
        }
        WireMessage::MoveAgentToWorkspace {
            request_id,
            agent_id,
            target_workspace_id,
            new_workspace_title,
            make_unclassified,
        } => match runtime
            .orchestrator
            .move_agent_to_workspace_v2(
                &agent_id,
                target_workspace_id,
                new_workspace_title,
                make_unclassified,
            )
            .await
        {
            Ok(_) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "move_agent_failed", e)),
        },
        WireMessage::MergeWorkspaces {
            request_id,
            source_workspace_id,
            target_workspace_id,
        } => match runtime
            .orchestrator
            .merge_workspaces(&source_workspace_id, &target_workspace_id)
            .await
        {
            Ok(_) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "merge_workspaces_failed", e)),
        },
        WireMessage::DismissClusterSuggestion {
            request_id,
            agent_id,
        } => match runtime.orchestrator.dismiss_cluster_suggestion(&agent_id) {
            Ok(()) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "dismiss_cluster_failed", e)),
        },
        WireMessage::OrganizeProjectWorkspaces {
            request_id,
            project_root,
            agent_ids,
            auto_apply,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match orch
                    .organize_project_workspaces(
                        Some(request_id),
                        &project_root,
                        agent_ids,
                        auto_apply,
                    )
                    .await
                {
                    Ok(_) => WireMessage::Ack { request_id },
                    Err(e) => rpc_err(request_id, "organize_workspaces_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::SummarizeAgent {
            request_id,
            agent_id,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match orch.summarize_agent(&agent_id).await {
                    Ok(_) => WireMessage::Ack { request_id },
                    Err(e) => rpc_err(request_id, "summarize_agent_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ListPendingPermissions {
            request_id,
            agent_id,
        } => {
            if let Some(ref target_aid) = agent_id {
                let target_lookup = target_aid.clone();
                if let Ok(Some(ag)) =
                    run_blocking_store(&runtime.store, move |s| s.get_agent(&target_lookup)).await
                    && !is_agent_visible_to_session(auth, session_scope.as_ref(), &ag)
                {
                    return Ok(Some(rpc_err(
                        request_id,
                        "mesh_scope_forbidden",
                        format!("agent `{target_aid}` is outside this session's mesh scope"),
                    )));
                }
            }
            let mut permissions = runtime
                .orchestrator
                .list_pending_permissions(agent_id.as_deref())
                .await;
            if auth.is_mesh_token() {
                let mut visible = Vec::with_capacity(permissions.len());
                for p in permissions {
                    if is_agent_id_visible_to_session_async(
                        runtime,
                        auth,
                        session_scope.as_ref(),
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
        WireMessage::PreviewRewindAgent {
            request_id,
            agent_id,
            to_seq,
        } => match runtime
            .orchestrator
            .preview_rewind_agent(&agent_id, to_seq)
            .await
        {
            Ok(outcome) => Some(WireMessage::RewindPreviewResult {
                request_id,
                agent_id: outcome.agent_id,
                to_seq: outcome.to_seq,
                checkpoint_kind: outcome.checkpoint_kind,
                files: outcome.files,
                external_conflicts: outcome.external_conflicts,
            }),
            Err(e) => Some(rpc_err(request_id, "preview_rewind_failed", e)),
        },
        WireMessage::RewindAgent {
            request_id,
            agent_id,
            to_before_seq,
            restore_files,
            restore_paths,
        } => match runtime
            .orchestrator
            .rewind_agent(
                &agent_id,
                to_before_seq,
                restore_files,
                restore_paths,
                session_id,
            )
            .await
        {
            Ok(outcome) => Some(WireMessage::AgentRewound {
                request_id: Some(request_id),
                agent: Box::new(outcome.agent),
                to_before_seq: outcome.to_before_seq,
                events: outcome.events,
                restored_files: outcome.restored_files,
                restored_prompt: outcome.restored_prompt,
                notice: outcome.notice,
            }),
            Err(e) => Some(rpc_err(request_id, "rewind_failed", e)),
        },
        WireMessage::ResolvePermission {
            request_id,
            agent_id,
            permission_request_id,
            decision,
            agent_originated,
        } => {
            let res = if agent_originated {
                Box::pin(runtime.orchestrator.resolve_permission_by_agent(
                    &agent_id,
                    permission_request_id,
                    decision,
                ))
                .await
            } else {
                Box::pin(runtime.orchestrator.resolve_permission(
                    &agent_id,
                    permission_request_id,
                    decision,
                ))
                .await
            };
            match res {
                Ok(()) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "resolve_permission_failed", e)),
            }
        }
        WireMessage::RecommendPermission {
            request_id,
            agent_id,
            permission_request_id,
            decision,
            reason,
        } => match runtime
            .orchestrator
            .recommend_permission(&agent_id, &permission_request_id, decision, reason)
            .await
        {
            Ok(_) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "recommend_permission_failed", e)),
        },
        WireMessage::ListPersonalAgentActivity {
            request_id,
            limit,
            since_ms,
        } => {
            let store = Arc::clone(&runtime.store);
            let clamped = limit.min(200);
            Some(
                match tokio::task::spawn_blocking(move || {
                    store.list_audit_events_since(
                        clamped,
                        Some(orbit_protocol::AUDIT_CATEGORY_PERSONAL_AGENT_DECISION),
                        since_ms,
                    )
                })
                .await
                {
                    Ok(Ok(rows)) => {
                        let entries = rows
                            .into_iter()
                            .map(audit_entry_to_personal_agent_activity)
                            .collect();
                        WireMessage::PersonalAgentActivitySnapshot {
                            request_id,
                            entries,
                        }
                    }
                    Ok(Err(e)) => rpc_err(request_id, "list_personal_agent_activity_failed", e),
                    Err(e) => rpc_err(request_id, "list_personal_agent_activity_failed", e),
                },
            )
        }
        WireMessage::ResolvePlanApproval {
            request_id,
            agent_id,
            permission_request_id,
            action,
            edited_plan_markdown,
            feedback,
            target_mode,
        } => match Box::pin(runtime.orchestrator.resolve_plan_approval(
            &agent_id,
            permission_request_id,
            action,
            edited_plan_markdown,
            feedback,
            target_mode,
        ))
        .await
        {
            Ok(()) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "resolve_plan_approval_failed", e)),
        },
        WireMessage::AnswerQuestion {
            request_id,
            agent_id,
            question_request_id,
            answers,
        } => match runtime
            .orchestrator
            .answer_question(&agent_id, question_request_id, answers)
            .await
        {
            Ok(()) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "answer_question_failed", e)),
        },
        WireMessage::SubscribeTimeline {
            request_id,
            agent_id,
            since_seq,
            tail_limit,
        } => {
            let aid_bg = agent_id.clone();
            let result = run_blocking_store(&runtime.store, move |s| -> anyhow::Result<_> {
                if let Some(tail) = tail_limit.filter(|&n| n > 0) {
                    let capped = (tail as usize).clamp(1, 2000);
                    if since_seq == 0 {
                        let (events, has_older) = s.fetch_timeline_tail_budgeted(
                            &aid_bg,
                            capped,
                            orbit_protocol::MAX_WIRE_TIMELINE_PAGE_BYTES,
                        )?;
                        let outline_prompts = s
                            .fetch_timeline_outline_prompts(&aid_bg)
                            .unwrap_or_default();
                        Ok((events, outline_prompts, false, has_older, true))
                    } else {
                        match s.fetch_timeline_since_budgeted(
                            &aid_bg,
                            since_seq,
                            capped,
                            orbit_protocol::MAX_WIRE_TIMELINE_PAGE_BYTES,
                        )? {
                            (events, false) => {
                                let outline_prompts = s
                                    .fetch_timeline_outline_prompts(&aid_bg)
                                    .unwrap_or_default();
                                Ok((events, outline_prompts, false, false, true))
                            }
                            (_, true) => {
                                // Stale cursor gap exceeds tail_limit/byte budget: jump directly to newest tail.
                                let (tail_events, has_older) = s.fetch_timeline_tail_budgeted(
                                    &aid_bg,
                                    capped,
                                    orbit_protocol::MAX_WIRE_TIMELINE_PAGE_BYTES,
                                )?;
                                let outline_prompts = s
                                    .fetch_timeline_outline_prompts(&aid_bg)
                                    .unwrap_or_default();
                                Ok((tail_events, outline_prompts, false, has_older, true))
                            }
                        }
                    }
                } else {
                    let (events, has_more) = s.fetch_timeline_since_budgeted(
                        &aid_bg,
                        since_seq,
                        2000,
                        orbit_protocol::MAX_WIRE_TIMELINE_PAGE_BYTES,
                    )?;
                    let outline_prompts = if since_seq == 0 {
                        s.fetch_timeline_outline_prompts(&aid_bg)
                            .unwrap_or_default()
                    } else {
                        Vec::new()
                    };
                    Ok((events, outline_prompts, has_more, false, !has_more))
                }
            })
            .await;
            match result {
                Ok((events, outline_prompts, has_more, has_older_history, subscribe_live)) => {
                    if subscribe_live {
                        subscribed_agents
                            .lock()
                            .unwrap_or_else(|p| p.into_inner())
                            .insert(agent_id.clone());
                    }
                    Some(WireMessage::TimelineCatchup {
                        request_id,
                        outline_prompts,
                        agent_id,
                        events,
                        has_more,
                        has_older_history,
                    })
                }
                Err(e) => Some(rpc_err(request_id, "timeline_error", e)),
            }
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
            match run_blocking_store(&runtime.store, move |s| {
                s.fetch_timeline_before_budgeted(
                    &aid_bg,
                    before_seq,
                    capped,
                    orbit_protocol::MAX_WIRE_TIMELINE_PAGE_BYTES,
                )
            })
            .await
            {
                Ok((events, has_more_older)) => Some(WireMessage::TimelineHistoryPage {
                    request_id,
                    agent_id,
                    events,
                    has_more_older,
                }),
                Err(e) => Some(rpc_err(request_id, "timeline_history_error", e)),
            }
        }

        // Terminals
        WireMessage::ListTerminals { request_id } => {
            let terminals = runtime.orchestrator.list_live_terminals().await;
            Some(WireMessage::TerminalsSnapshot {
                request_id,
                terminals,
            })
        }
        WireMessage::CreateTerminal {
            request_id,
            cwd,
            title,
            cols,
            rows,
            slot: requested_slot,
        } => match runtime
            .orchestrator
            .create_terminal(cwd, title, cols, rows)
            .await
        {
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
                    *use_zstd,
                    slot_to_terminal,
                    out_tx,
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
        } => match bind_terminal_stream_to_client(
            runtime,
            &terminal_id,
            slot,
            request_id,
            *use_zstd,
            slot_to_terminal,
            out_tx,
        )
        .await
        {
            BindTerminalStreamOutcome::Bound | BindTerminalStreamOutcome::SessionClosed => None,
            BindTerminalStreamOutcome::NotFound => Some(rpc_err(
                request_id,
                "terminal_not_found",
                "terminal does not exist",
            )),
        },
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
            match runtime.orchestrator.kill_terminal(&terminal_id).await {
                Ok(()) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "kill_terminal_failed", e)),
            }
        }
        WireMessage::CaptureTerminal {
            request_id,
            terminal_id,
            lines,
        } => match runtime
            .orchestrator
            .capture_terminal_text(&terminal_id, lines)
            .await
        {
            Ok(text) => Some(WireMessage::TerminalCaptured {
                request_id,
                terminal_id,
                text,
            }),
            Err(e) => Some(rpc_err(request_id, "capture_terminal_failed", e)),
        },
        WireMessage::SendTerminalKeys {
            request_id,
            terminal_id,
            text,
            keys,
        } => match runtime
            .orchestrator
            .send_terminal_keys(&terminal_id, text.as_deref(), &keys)
            .await
        {
            Ok(()) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "send_terminal_keys_failed", e)),
        },

        // Agent Profiles
        WireMessage::ListProfiles { request_id } => {
            match run_blocking_store(&runtime.store, |s| s.list_profiles()).await {
                Ok(profiles) => Some(WireMessage::ProfilesSnapshot {
                    request_id,
                    profiles,
                }),
                Err(e) => Some(rpc_err(request_id, "store_error", e)),
            }
        }
        WireMessage::UpsertProfile {
            request_id,
            mut profile,
        } => {
            if profile.profile_id.trim().is_empty() {
                profile.profile_id =
                    format!("prof_{}", &uuid::Uuid::new_v4().simple().to_string()[..8]);
            }
            profile.updated_at = chrono::Utc::now();
            let profile_bg = profile.clone();
            match run_blocking_store(&runtime.store, move |s| s.upsert_profile(&profile_bg)).await {
                Ok(()) => Some(WireMessage::ProfileUpserted {
                    request_id,
                    profile,
                }),
                Err(e) => Some(rpc_err(request_id, "upsert_profile_failed", e)),
            }
        }
        WireMessage::DeleteProfile {
            request_id,
            profile_id,
        } => match run_blocking_store(&runtime.store, move |s| s.delete_profile(&profile_id)).await
        {
            Ok(()) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "delete_profile_failed", e)),
        },

        // Universal ACP Agent Registry & Live Probing
        WireMessage::ListAcpAgents { request_id } => {
            let home = runtime.home_dir.clone();
            match tokio::task::spawn_blocking(move || orbit_providers::list_acp_agents(&home)).await
            {
                Ok(agents) => Some(WireMessage::AcpAgentsSnapshot {
                    request_id,
                    agents,
                    warning: None,
                }),
                Err(e) => Some(rpc_err(request_id, "list_acp_agents_failed", e)),
            }
        }
        WireMessage::UpsertCustomAcpAgent { request_id, spec } => {
            let home = runtime.home_dir.clone();
            match tokio::task::spawn_blocking(move || {
                orbit_providers::upsert_custom_acp_agent(&home, *spec)?;
                Ok::<_, String>(orbit_providers::list_acp_agents(&home))
            })
            .await
            {
                Ok(Ok(agents)) => {
                    let _ = runtime
                        .orchestrator
                        .broadcast_tx
                        .send(DaemonBroadcast::AcpAgentsUpdated(agents.clone()));
                    Some(WireMessage::AcpAgentsSnapshot {
                        request_id,
                        agents,
                        warning: None,
                    })
                }
                Ok(Err(e)) => Some(rpc_err(request_id, "upsert_acp_agent_failed", e)),
                Err(e) => Some(rpc_err(request_id, "upsert_acp_agent_failed", e)),
            }
        }
        WireMessage::DeleteCustomAcpAgent {
            request_id,
            agent_id,
        } => {
            let home = runtime.home_dir.clone();
            let id_for_task = agent_id.clone();
            match tokio::task::spawn_blocking(move || {
                let removed = orbit_providers::delete_custom_acp_agent(&home, &id_for_task)?;
                Ok::<_, String>((removed, orbit_providers::list_acp_agents(&home)))
            })
            .await
            {
                Ok(Ok((true, agents))) => {
                    let _ = runtime
                        .orchestrator
                        .broadcast_tx
                        .send(DaemonBroadcast::AcpAgentsUpdated(agents.clone()));
                    Some(WireMessage::AcpAgentsSnapshot {
                        request_id,
                        agents,
                        warning: None,
                    })
                }
                Ok(Ok((false, _))) => Some(rpc_err(
                    request_id,
                    "not_found",
                    format!("custom ACP agent `{agent_id}` not found"),
                )),
                Ok(Err(e)) => Some(rpc_err(request_id, "delete_acp_agent_failed", e)),
                Err(e) => Some(rpc_err(request_id, "delete_acp_agent_failed", e)),
            }
        }
        WireMessage::TestAcpAgent {
            request_id,
            agent_id,
            cwd,
        } => {
            let home = runtime.home_dir.clone();
            let id_clone = agent_id.clone();
            let spec_opt = tokio::task::spawn_blocking(move || {
                orbit_providers::get_acp_agent_spec(&home, &id_clone)
            })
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
        WireMessage::RefreshAcpRegistry {
            request_id,
            registry_url,
        } => {
            match orbit_providers::refresh_acp_registry(&runtime.home_dir, registry_url.as_deref())
                .await
            {
                Ok((agents, warning)) => {
                    let _ = runtime
                        .orchestrator
                        .broadcast_tx
                        .send(DaemonBroadcast::AcpAgentsUpdated(agents.clone()));
                    Some(WireMessage::AcpAgentsSnapshot {
                        request_id,
                        agents,
                        warning,
                    })
                }
                Err(e) => Some(rpc_err(request_id, "refresh_acp_registry_failed", e)),
            }
        }

        // External MCP Server Manager (stdio + Streamable HTTP/SSE + live probe)
        WireMessage::ListExternalMcpServers { request_id, cwd } => {
            let home = runtime.home_dir.clone();
            let store = Arc::clone(&runtime.store);
            let cache_lock = Arc::clone(&runtime.mcp_probe_cache);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let authorized_cwd = match authorize_optional_mcp_cwd(&store, cwd).await {
                    Ok(dir) => dir,
                    Err(e) => {
                        let _ = tx
                            .send(SessionFrame::Wire {
                                msg: rpc_err(request_id, "unauthorized_workspace_cwd", e),
                                zstd,
                            })
                            .await;
                        return;
                    }
                };
                let cache = cache_lock.read().await.clone();
                let reply = match tokio::task::spawn_blocking(move || {
                    crate::mcp_servers::list_external_mcp_servers(
                        &home,
                        authorized_cwd.as_deref(),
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
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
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
            let home = runtime.home_dir.clone();
            let store = Arc::clone(&runtime.store);
            let cache_lock = Arc::clone(&runtime.mcp_probe_cache);
            let config_lock = Arc::clone(&runtime.mcp_config_lock);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let server_id_to_clear = match scope {
                orbit_protocol::McpWriteScope::User => format!("orbit_user:{}", name.trim()),
                orbit_protocol::McpWriteScope::Project => {
                    format!("project_dot_mcp:{}", name.trim())
                }
            };
            session.spawn_tracked(async move {
                let authorized_cwd = match authorize_optional_mcp_cwd(&store, cwd).await {
                    Ok(dir) => dir,
                    Err(e) => {
                        let _ = tx
                            .send(SessionFrame::Wire {
                                msg: rpc_err(request_id, "unauthorized_workspace_cwd", e),
                                zstd,
                            })
                            .await;
                        return;
                    }
                };
                let _config_guard = config_lock.lock().await;
                let cache_key = crate::mcp_servers::probe_cache_key(
                    &server_id_to_clear,
                    authorized_cwd.as_deref(),
                );
                let mut cache_snapshot = cache_lock.read().await.clone();
                cache_snapshot.remove(&cache_key);
                let input = crate::mcp_servers::UpsertExternalMcpInput {
                    scope,
                    cwd: authorized_cwd,
                    name,
                    transport: *transport,
                    env,
                    headers,
                    keep_existing_secrets,
                    enabled,
                    create_only,
                };
                let reply = match tokio::task::spawn_blocking(move || {
                    crate::mcp_servers::upsert_external_mcp_server(&home, input, &cache_snapshot)
                })
                .await
                {
                    Ok(Ok(servers)) => {
                        cache_lock.write().await.remove(&cache_key);
                        WireMessage::ExternalMcpServersSnapshot {
                            request_id,
                            servers,
                        }
                    }
                    Ok(Err(e)) => rpc_err(request_id, "upsert_external_mcp_server_failed", e),
                    Err(e) => rpc_err(request_id, "upsert_external_mcp_server_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ToggleExternalMcpServer {
            request_id,
            server_id,
            enabled,
            cwd,
        } => {
            let home = runtime.home_dir.clone();
            let store = Arc::clone(&runtime.store);
            let cache_lock = Arc::clone(&runtime.mcp_probe_cache);
            let config_lock = Arc::clone(&runtime.mcp_config_lock);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let authorized_cwd = match authorize_optional_mcp_cwd(&store, cwd).await {
                    Ok(dir) => dir,
                    Err(e) => {
                        let _ = tx
                            .send(SessionFrame::Wire {
                                msg: rpc_err(request_id, "unauthorized_workspace_cwd", e),
                                zstd,
                            })
                            .await;
                        return;
                    }
                };
                let _config_guard = config_lock.lock().await;
                let cache = cache_lock.read().await.clone();
                let reply = match tokio::task::spawn_blocking(move || {
                    crate::mcp_servers::toggle_external_mcp_server(
                        &home,
                        &server_id,
                        enabled,
                        authorized_cwd.as_deref(),
                        &cache,
                    )
                })
                .await
                {
                    Ok(Ok(servers)) => WireMessage::ExternalMcpServersSnapshot {
                        request_id,
                        servers,
                    },
                    Ok(Err(e)) => rpc_err(request_id, "toggle_external_mcp_server_failed", e),
                    Err(e) => rpc_err(request_id, "toggle_external_mcp_server_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::DeleteExternalMcpServer {
            request_id,
            server_id,
            cwd,
        } => {
            let home = runtime.home_dir.clone();
            let store = Arc::clone(&runtime.store);
            let cache_lock = Arc::clone(&runtime.mcp_probe_cache);
            let config_lock = Arc::clone(&runtime.mcp_config_lock);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let authorized_cwd = match authorize_optional_mcp_cwd(&store, cwd).await {
                    Ok(dir) => dir,
                    Err(e) => {
                        let _ = tx
                            .send(SessionFrame::Wire {
                                msg: rpc_err(request_id, "unauthorized_workspace_cwd", e),
                                zstd,
                            })
                            .await;
                        return;
                    }
                };
                let _config_guard = config_lock.lock().await;
                let cache_key =
                    crate::mcp_servers::probe_cache_key(&server_id, authorized_cwd.as_deref());
                let mut cache_snapshot = cache_lock.read().await.clone();
                cache_snapshot.remove(&cache_key);
                let reply = match tokio::task::spawn_blocking(move || {
                    crate::mcp_servers::delete_external_mcp_server(
                        &home,
                        &server_id,
                        authorized_cwd.as_deref(),
                        &cache_snapshot,
                    )
                })
                .await
                {
                    Ok(Ok(servers)) => {
                        cache_lock.write().await.remove(&cache_key);
                        WireMessage::ExternalMcpServersSnapshot {
                            request_id,
                            servers,
                        }
                    }
                    Ok(Err(e)) => rpc_err(request_id, "delete_external_mcp_server_failed", e),
                    Err(e) => rpc_err(request_id, "delete_external_mcp_server_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ProbeExternalMcpServer {
            request_id,
            server_id,
            cwd,
        } => {
            let home = runtime.home_dir.clone();
            let store = Arc::clone(&runtime.store);
            let cache_lock = Arc::clone(&runtime.mcp_probe_cache);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let authorized_cwd = match authorize_optional_mcp_cwd(&store, cwd).await {
                    Ok(dir) => dir,
                    Err(e) => {
                        let _ = tx
                            .send(SessionFrame::Wire {
                                msg: rpc_err(request_id, "unauthorized_workspace_cwd", e),
                                zstd,
                            })
                            .await;
                        return;
                    }
                };
                let result = crate::mcp_servers::probe_external_mcp_server(
                    &home,
                    &server_id,
                    authorized_cwd.as_deref(),
                )
                .await;
                let cache_key =
                    crate::mcp_servers::probe_cache_key(&server_id, authorized_cwd.as_deref());
                {
                    let mut guard = cache_lock.write().await;
                    crate::mcp_servers::insert_probe_cache(&mut guard, cache_key, result.clone());
                }
                let reply = WireMessage::ExternalMcpProbeResponse {
                    request_id,
                    server_id,
                    result: Box::new(result),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::ListPlugins { request_id }
        | WireMessage::InstallPlugin { request_id, .. }
        | WireMessage::SetPluginEnabled { request_id, .. }
        | WireMessage::UninstallPlugin { request_id, .. }
        | WireMessage::InvokePluginOp { request_id, .. }
        | WireMessage::RenderPluginUi { request_id, .. } => {
            let runtime = runtime.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let msg = plugins::handle_rpc(&runtime, req, request_id)
                    .await
                    .unwrap_or_else(|e| rpc_err(request_id, "plugin_error", e));
                let _ = tx.send(SessionFrame::Wire { msg, zstd }).await;
            });
            None
        }

        // Pure-Rust LSP Language Server Integration (offloaded async + strict workspace cwd authorization)
        WireMessage::ListLspServers { request_id, cwd } => {
            let lsp = Arc::clone(&runtime.lsp);
            let store = runtime.store.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => match lsp.list_servers(&authorized_cwd).await {
                        Ok(servers) => WireMessage::LspServersSnapshot {
                            request_id,
                            cwd,
                            servers,
                        },
                        Err(e) => rpc_err(request_id, "list_lsp_servers_failed", e),
                    },
                    Err(e) => rpc_err(request_id, "lsp_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::LspQuerySymbols {
            request_id,
            cwd,
            query,
            path,
            limit,
        } => {
            let lsp = Arc::clone(&runtime.lsp);
            let store = runtime.store.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => match lsp
                        .query_symbols(&authorized_cwd, &query, path.as_deref(), limit)
                        .await
                    {
                        Ok(symbols) => WireMessage::LspSymbolsResponse {
                            request_id,
                            cwd,
                            symbols,
                        },
                        Err(e) => rpc_err(request_id, "lsp_query_symbols_failed", e),
                    },
                    Err(e) => rpc_err(request_id, "lsp_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        other => return Err(Box::new(other)),
    };
    Ok(reply)
}
