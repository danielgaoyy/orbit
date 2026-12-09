use std::collections::HashSet;
use std::sync::Arc;

use orbit_protocol::{AgentMessageKind, MeshScope, WireMessage};
use orbit_store::ReceiptOutcome;
use tokio::sync::mpsc;
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::goals::StartGoalSpec;
use crate::manager::CreateAgentSpec;
use crate::messaging::{AgentPromptSource, QueuedAgentMessage};
use crate::server::auth::SessionAuth;
use crate::server::policy::is_agent_visible_to_session;
use crate::server::session::{
    SessionContext, SessionFrame, extract_slash_goal_objective,
    maybe_adopt_session_mesh_scope_for_legacy_agent_async, rpc_err, run_blocking_store,
};
use crate::server::upgrade::hash_payload;

#[allow(clippy::too_many_lines, clippy::too_many_arguments)]
pub(crate) async fn handle_wire_rpc_agents_and_prompts(
    runtime: &Arc<DaemonRuntime>,
    session_id: Uuid,
    session: &SessionContext,
    auth: &SessionAuth,
    session_scope: &Option<MeshScope>,
    req: WireMessage,
    use_zstd: &bool,
    subscribed_agents: &Arc<std::sync::Mutex<HashSet<String>>>,
    out_tx: &mpsc::Sender<SessionFrame>,
) -> Result<Option<WireMessage>, Box<WireMessage>> {
    let reply = match req {
        // Agents
        WireMessage::ListAgents {
            request_id,
            workspace_id,
            include_archived,
            include_background,
            parent_agent_id,
        } => match run_blocking_store(&runtime.store, move |s| {
            s.list_agents_filtered(
                workspace_id.as_deref(),
                include_archived,
                include_background,
                parent_agent_id.as_deref(),
            )
        })
        .await
        {
            Ok(mut agents) => {
                if auth.is_mesh_token() || session_scope.is_some() {
                    agents
                        .retain(|ag| is_agent_visible_to_session(auth, session_scope.as_ref(), ag));
                }
                let agents = runtime
                    .orchestrator
                    .enrich_agent_summaries_async_work(agents)
                    .await;
                Some(WireMessage::AgentsSnapshot { request_id, agents })
            }
            Err(e) => Some(rpc_err(request_id, "store_error", e)),
        },
        WireMessage::CreateAgent(__boxed_req) => {
            let orbit_protocol::CreateAgentRequest {
                request_id,
                cwd,
                extra_dirs,
                title,
                provider,
                model,
                effort,
                fast_mode,
                mode,
                initial_prompt,
                initial_display_prompt,
                initial_badges,
                worktree,
                workspace_id,
                parent_agent_id,
                parent_host_id,
                parent_title,
                profile_id,
                background,
                auto_archive,
                notify_on_finish,
                idempotency_key,
                base_ref,
                worktree_mode,
                branch,
                handle,
                auto_cluster,
                acp_agent_id,
                labels,
                mesh_scope,
            } = *__boxed_req;

            if let Some(ref pid) = parent_agent_id
                && parent_host_id
                    .as_deref()
                    .is_none_or(|h| h == runtime.host_info.host_id)
            {
                let pid_lookup = pid.clone();
                if let Ok(Some(parent_ag)) =
                    run_blocking_store(&runtime.store, move |s| s.get_agent(&pid_lookup)).await
                    && !is_agent_visible_to_session(auth, session_scope.as_ref(), &parent_ag)
                {
                    return Ok(Some(rpc_err(
                        request_id,
                        "mesh_scope_forbidden",
                        format!("parent agent `{pid}` is outside this session's mesh scope"),
                    )));
                }
            }
            let labels_scope = MeshScope::from_labels(&labels);
            let scope_step = match crate::manager::attenuate_mesh_scope(
                session_scope.as_ref(),
                mesh_scope.as_ref(),
            ) {
                Ok(s) => s,
                Err(e) => return Ok(Some(rpc_err(request_id, "mesh_scope_forbidden", e))),
            };
            let effective_mesh_scope = match crate::manager::attenuate_mesh_scope(
                scope_step.as_ref(),
                labels_scope.as_ref(),
            ) {
                Ok(s) => s,
                Err(e) => return Ok(Some(rpc_err(request_id, "mesh_scope_forbidden", e))),
            };

            let mut reserved_key: Option<String> = None;
            if let Some(ref idem) = idempotency_key
                && !idem.trim().is_empty()
            {
                let hash = hash_payload(&serde_json::json!({
                    "cwd": cwd,
                    "title": title,
                    "provider": provider,
                    "acp_agent_id": acp_agent_id,
                    "model": model,
                    "fast_mode": fast_mode,
                    "mode": mode,
                    "initial_prompt": initial_prompt,
                    "worktree": worktree,
                    "workspace_id": workspace_id,
                    "profile_id": profile_id,
                    "mesh_scope": effective_mesh_scope,
                }));
                match runtime
                    .store
                    .check_or_reserve_receipt("agent_create", idem, &hash)
                {
                    Ok(ReceiptOutcome::Committed(json)) => {
                        if let Ok(agent) =
                            serde_json::from_str::<orbit_protocol::AgentSummary>(&json)
                        {
                            if !is_agent_visible_to_session(auth, session_scope.as_ref(), &agent) {
                                return Ok(Some(rpc_err(
                                    request_id,
                                    "mesh_scope_forbidden",
                                    "cached idempotent agent is outside this session's mesh scope",
                                )));
                            }
                            subscribed_agents
                                .lock()
                                .unwrap_or_else(|p| p.into_inner())
                                .insert(agent.agent_id.clone());
                            return Ok(Some(WireMessage::AgentCreated {
                                request_id,
                                agent: Box::new(agent),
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

            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let subs = Arc::clone(subscribed_agents);
            let parent_id_for_watch = parent_agent_id.clone();
            let parent_host_for_watch = parent_host_id.clone();
            let initial_goal_objective = extract_slash_goal_objective(
                &initial_badges,
                initial_display_prompt.as_deref(),
                &initial_prompt,
            );
            session.spawn_tracked(async move {
                let is_human_create = parent_agent_id.is_none();
                let initial_prompt_source = parent_agent_id.as_ref().map(|pid| {
                    let resolved_title = parent_title.clone().or_else(|| {
                        let is_local_parent = parent_host_id
                            .as_deref()
                            .is_none_or(|h| h == rt.host_info.host_id);
                        if is_local_parent {
                            rt.store.get_agent(pid).ok().flatten().map(|a| {
                                if a.is_personal_router() {
                                    a.title
                                } else {
                                    a.handle
                                        .as_deref()
                                        .map(str::trim)
                                        .filter(|h| !h.is_empty())
                                        .map(|h| format!("@{h}"))
                                        .unwrap_or(a.title)
                                }
                            })
                        } else {
                            None
                        }
                    });
                    AgentPromptSource {
                        kind: AgentMessageKind::DirectMessage,
                        source_agent_id: Some(pid.clone()),
                        source_host_id: parent_host_id
                            .clone()
                            .or_else(|| Some(rt.host_info.host_id.clone())),
                        source_title: resolved_title,
                        event: Some("initial_prompt".into()),
                        permission_context: None,
                    }
                });
                // SECURITY: `orbit.role` (e.g. `personal_router`) is strictly server-owned and
                // may only be assigned locally by `PersonalRouterManager`, never via wire RPC.
                let mut labels = labels;
                labels.remove(orbit_protocol::LABEL_AGENT_ROLE);
                // Ensure `orbit_goal` is exposed in the provider's initial `tools/list` handshake
                // when a new session starts directly in `/goal` mode (the Goal record itself is
                // created right after `create_and_start_agent_with_labels` returns `agent_id`).
                if initial_goal_objective.is_some()
                    && !labels.contains_key(crate::tools::LABEL_MCP_PACKS)
                {
                    labels.insert(crate::tools::LABEL_MCP_PACKS.into(), "core,goals".into());
                }
                let reply = match Box::pin(rt.orchestrator.create_and_start_agent_with_labels(
                    CreateAgentSpec {
                        cwd,
                        extra_dirs,
                        title,
                        provider,
                        model,
                        effort,
                        fast_mode,
                        mode,
                        profile_mode_resolution:
                            crate::manager::ProfileModeResolution::FallbackIfDefault,
                        initial_prompt,
                        initial_display_prompt,
                        initial_badges,
                        worktree,
                        workspace_id,
                        parent_agent_id,
                        parent_host_id,
                        initial_prompt_source,
                        initial_prompt_from_human: is_human_create,
                        profile_id,
                        background,
                        auto_archive,
                        base_ref,
                        worktree_mode,
                        branch,
                        pr_number: None,
                        handle,
                        auto_cluster,
                        acp_agent_id,
                        mesh_scope: effective_mesh_scope,
                    },
                    labels,
                ))
                .await
                {
                    Ok(agent) => {
                        if let Some(goal_obj) = initial_goal_objective {
                            let _ = Box::pin(rt.goals.start_goal(StartGoalSpec {
                                agent_id: agent.agent_id.clone(),
                                objective: goal_obj,
                                criteria: Vec::new(),
                                verify_command: None,
                                max_iterations: None,
                                max_duration_secs: None,
                                dispatch_initial_prompt: false,
                                replace_existing: false,
                                from_human: true,
                            }))
                            .await;
                        }
                        // Subscribe before sending `AgentCreated` so no subsequent `TimelineLive`
                        // frames for the newly created agent are filtered out on this session.
                        subs.lock()
                            .unwrap_or_else(|p| p.into_inner())
                            .insert(agent.agent_id.clone());
                        // Register durable local finish subscription if caller is a local parent agent
                        if notify_on_finish == Some(true)
                            && let Some(caller_id) = parent_id_for_watch
                        {
                            let is_local_parent = parent_host_for_watch
                                .as_deref()
                                .is_none_or(|h| h == rt.host_info.host_id);
                            if is_local_parent
                                && rt.store.get_agent(&caller_id).ok().flatten().is_some()
                            {
                                let _ = rt
                                    .finish_subs
                                    .register(caller_id, agent.agent_id.clone(), None, true)
                                    .await;
                            }
                        }
                        if let Some(ref k) = reserved_key
                            && let Ok(raw) = serde_json::to_string(&agent)
                        {
                            let _ = rt.store.commit_receipt("agent_create", k, &raw);
                        }
                        if !agent.background {
                            rt.orchestrator.clear_live_composer_draft(
                                session_id,
                                orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE,
                                true,
                            );
                        }
                        WireMessage::AgentCreated {
                            request_id,
                            agent: Box::new(agent),
                        }
                    }
                    Err(e) => {
                        if let Some(ref k) = reserved_key {
                            let _ = rt.store.delete_pending_receipt("agent_create", k);
                        }
                        let err_code = if e.to_string().contains("not_a_git_repo") {
                            "not_a_git_repo"
                        } else {
                            "create_agent_failed"
                        };
                        rpc_err(request_id, err_code, e)
                    }
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ForkAgent(__boxed_req) => {
            let orbit_protocol::ForkAgentRequest {
                request_id,
                source_agent_id,
                up_to_seq,
                target,
                title,
                initial_prompt,
                parent_agent_id,
                parent_host_id,
            } = *__boxed_req;

            if let Some(ref pid) = parent_agent_id
                && parent_host_id
                    .as_deref()
                    .is_none_or(|h| h == runtime.host_info.host_id)
            {
                let pid_lookup = pid.clone();
                if let Ok(Some(parent_ag)) =
                    run_blocking_store(&runtime.store, move |s| s.get_agent(&pid_lookup)).await
                    && !is_agent_visible_to_session(auth, session_scope.as_ref(), &parent_ag)
                {
                    return Ok(Some(rpc_err(
                        request_id,
                        "mesh_scope_forbidden",
                        format!("parent agent `{pid}` is outside this session's mesh scope"),
                    )));
                }
            }
            match runtime
                .orchestrator
                .fork_agent_with_parent(
                    crate::manager::ForkAgentSpec {
                        source_agent_id,
                        up_to_seq,
                        target,
                        title,
                        initial_prompt,
                        initial_prompt_from_human: parent_agent_id.is_none(),
                    },
                    parent_agent_id,
                    parent_host_id,
                )
                .await
            {
                Ok(outcome) => {
                    subscribed_agents
                        .lock()
                        .unwrap_or_else(|p| p.into_inner())
                        .insert(outcome.agent.agent_id.clone());
                    Some(WireMessage::AgentForked {
                        request_id,
                        agent: Box::new(outcome.agent),
                        workspace: outcome.workspace.map(Box::new),
                    })
                }
                Err(e) => {
                    let err_code = if e.to_string().contains("not_a_git_repo") {
                        "not_a_git_repo"
                    } else {
                        "fork_agent_failed"
                    };
                    Some(rpc_err(request_id, err_code, e))
                }
            }
        }
        WireMessage::SendPrompt(__boxed_req) => {
            let orbit_protocol::SendPromptRequest {
                request_id,
                agent_id,
                prompt,
                display_prompt,
                badges,
                active_turn_behavior,
                message_id,
                caller_agent_id,
                caller_host_id,
                caller_title,
                notify_on_finish,
            } = *__boxed_req;

            subscribed_agents
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .insert(agent_id.clone());
            if let Some(caller_id) = caller_agent_id {
                let is_local_caller = caller_host_id
                    .as_deref()
                    .is_none_or(|h| h == runtime.host_info.host_id);
                let local_caller_agent = if is_local_caller {
                    let cid_bg = caller_id.clone();
                    run_blocking_store(&runtime.store, move |s| s.get_agent(&cid_bg))
                        .await
                        .ok()
                        .flatten()
                } else {
                    None
                };
                let resolved_title = caller_title.or_else(|| {
                    local_caller_agent.as_ref().map(|a| {
                        if a.is_personal_router() {
                            a.title.clone()
                        } else {
                            a.handle
                                .as_deref()
                                .map(str::trim)
                                .filter(|h| !h.is_empty())
                                .map(|h| format!("@{h}"))
                                .unwrap_or_else(|| a.title.clone())
                        }
                    })
                });
                if notify_on_finish == Some(true)
                    && is_local_caller
                    && caller_id != agent_id
                    && local_caller_agent.is_some()
                {
                    let _ = runtime
                        .finish_subs
                        .register(caller_id.clone(), agent_id.clone(), None, false)
                        .await;
                }
                let qmsg = QueuedAgentMessage {
                    message_id: message_id
                        .unwrap_or_else(|| format!("am_{}", uuid::Uuid::new_v4().simple())),
                    recipient_id: agent_id,
                    body: prompt,
                    active_turn_behavior,
                    session_mode: None,
                    unarchive: true,
                    source: AgentPromptSource {
                        kind: AgentMessageKind::DirectMessage,
                        source_agent_id: Some(caller_id),
                        source_host_id: Some(
                            caller_host_id.unwrap_or_else(|| runtime.host_info.host_id.clone()),
                        ),
                        source_title: resolved_title,
                        event: None,
                        permission_context: None,
                    },
                };
                match runtime.delivery.enqueue(qmsg).await {
                    Ok(_) => Some(WireMessage::Ack { request_id }),
                    Err(e) => Some(rpc_err(request_id, "send_prompt_failed", e)),
                }
            } else {
                maybe_adopt_session_mesh_scope_for_legacy_agent_async(
                    runtime,
                    session_scope.as_ref(),
                    &agent_id,
                )
                .await;
                let slash_goal_objective =
                    extract_slash_goal_objective(&badges, display_prompt.as_deref(), &prompt);
                // Support `@all <message>` human broadcast to all sibling peers in the same Mission Workspace
                let broadcast_body = prompt
                    .trim_start()
                    .strip_prefix("@all ")
                    .or_else(|| prompt.trim_start().strip_prefix("@ALL "))
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned);
                match Box::pin(runtime.orchestrator.send_prompt_with_options(
                    &agent_id,
                    prompt,
                    display_prompt,
                    badges,
                    active_turn_behavior,
                    message_id,
                ))
                .await
                {
                    Ok(()) => {
                        runtime
                            .orchestrator
                            .clear_live_composer_draft(session_id, &agent_id, false);
                        if let Some(goal_obj) = slash_goal_objective {
                            let aid_goal = agent_id.clone();
                            let has_active_goal = run_blocking_store(&runtime.store, move |s| {
                                s.get_active_goal_for_agent(&aid_goal)
                            })
                            .await
                            .ok()
                            .flatten()
                            .is_some();
                            if !has_active_goal {
                                let _ = Box::pin(runtime.goals.start_goal(StartGoalSpec {
                                    agent_id: agent_id.clone(),
                                    objective: goal_obj,
                                    criteria: Vec::new(),
                                    verify_command: None,
                                    max_iterations: None,
                                    max_duration_secs: None,
                                    dispatch_initial_prompt: false,
                                    replace_existing: false,
                                    from_human: true,
                                }))
                                .await;
                            } else {
                                runtime.goals.on_user_prompt_sent(&agent_id).await;
                            }
                        } else {
                            runtime.goals.on_user_prompt_sent(&agent_id).await;
                        }
                        if let Some(body) = broadcast_body {
                            let aid_bc = agent_id.clone();
                            let peers =
                                run_blocking_store(&runtime.store, move |s| -> anyhow::Result<_> {
                                    if let Some(cur_ag) = s.get_agent(&aid_bc)? {
                                        Ok(s.list_agents_filtered(
                                            Some(&cur_ag.workspace_id),
                                            false,
                                            false,
                                            None,
                                        )?)
                                    } else {
                                        Ok(Vec::new())
                                    }
                                })
                                .await
                                .unwrap_or_default();
                            for peer in peers {
                                if peer.agent_id == agent_id {
                                    continue;
                                }
                                let _ = runtime
                                    .delivery
                                    .enqueue(QueuedAgentMessage {
                                        recipient_id: peer.agent_id,
                                        message_id: format!("bc_{}", uuid::Uuid::new_v4().simple()),
                                        source: AgentPromptSource {
                                            kind: AgentMessageKind::DirectMessage,
                                            source_agent_id: Some(agent_id.clone()),
                                            source_host_id: Some(runtime.host_info.host_id.clone()),
                                            source_title: Some("Workspace @all".into()),
                                            event: Some("workspace_broadcast".into()),
                                            permission_context: None,
                                        },
                                        body: body.clone(),
                                        active_turn_behavior,
                                        session_mode: None,
                                        unarchive: true,
                                    })
                                    .await;
                            }
                        }
                        Some(WireMessage::Ack { request_id })
                    }
                    Err(e) => Some(rpc_err(request_id, "send_prompt_failed", e)),
                }
            }
        }
        WireMessage::EnqueuePrompt {
            request_id,
            agent_id,
            prompt,
            display_prompt,
            badges,
            queue_id,
        } => {
            subscribed_agents
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .insert(agent_id.clone());
            maybe_adopt_session_mesh_scope_for_legacy_agent_async(
                runtime,
                session_scope.as_ref(),
                &agent_id,
            )
            .await;
            let slash_goal_objective =
                extract_slash_goal_objective(&badges, display_prompt.as_deref(), &prompt);
            match runtime
                .orchestrator
                .enqueue_user_prompt(&agent_id, prompt, display_prompt, badges, queue_id)
                .await
            {
                Ok(()) => {
                    runtime
                        .orchestrator
                        .clear_live_composer_draft(session_id, &agent_id, false);
                    if let Some(goal_obj) = slash_goal_objective
                        && runtime
                            .store
                            .get_active_goal_for_agent(&agent_id)
                            .ok()
                            .flatten()
                            .is_none()
                    {
                        let _ = Box::pin(runtime.goals.start_goal(StartGoalSpec {
                            agent_id: agent_id.clone(),
                            objective: goal_obj,
                            criteria: Vec::new(),
                            verify_command: None,
                            max_iterations: None,
                            max_duration_secs: None,
                            dispatch_initial_prompt: false,
                            replace_existing: false,
                            from_human: true,
                        }))
                        .await;
                    } else {
                        runtime.goals.on_user_prompt_sent(&agent_id).await;
                    }
                    Some(WireMessage::Ack { request_id })
                }
                Err(e) => Some(rpc_err(request_id, "enqueue_prompt_failed", e)),
            }
        }
        WireMessage::RemoveQueuedPrompt {
            request_id,
            agent_id,
            queue_id,
        } => {
            match runtime
                .orchestrator
                .remove_queued_user_prompt(&agent_id, &queue_id)
                .await
            {
                Ok(()) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "remove_queued_prompt_failed", e)),
            }
        }
        WireMessage::FlushQueuedPromptNow {
            request_id,
            agent_id,
            queue_id,
            steer_only_if_no_pending_gates,
        } => {
            subscribed_agents
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .insert(agent_id.clone());
            match Box::pin(
                runtime
                    .orchestrator
                    .flush_queued_user_prompt_now_with_policy(
                        &agent_id,
                        &queue_id,
                        steer_only_if_no_pending_gates,
                    ),
            )
            .await
            {
                Ok(()) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "flush_queued_prompt_failed", e)),
            }
        }
        WireMessage::ReorderQueuedPrompts {
            request_id,
            agent_id,
            queue_ids,
        } => {
            match runtime
                .orchestrator
                .reorder_queued_user_prompts(&agent_id, &queue_ids)
                .await
            {
                Ok(()) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "reorder_queued_prompts_failed", e)),
            }
        }
        WireMessage::UpgradeDaemon {
            request_id,
            target_version,
        } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match rt.self_upgrade_and_restart(target_version).await {
                    Ok(()) => WireMessage::Ack { request_id },
                    Err(e) => rpc_err(request_id, "upgrade_daemon_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::InterruptTurn {
            request_id,
            agent_id,
            preserve_queue,
        } => match runtime
            .orchestrator
            .interrupt_agent_with_options(&agent_id, preserve_queue)
            .await
        {
            Ok(()) => {
                if !preserve_queue {
                    runtime.goals.on_agent_interrupted(&agent_id).await;
                }
                Some(WireMessage::Ack { request_id })
            }
            Err(e) => Some(rpc_err(request_id, "interrupt_failed", e)),
        },
        WireMessage::SetSessionMode {
            request_id,
            agent_id,
            mode,
        } => match Box::pin(runtime.orchestrator.set_session_mode(&agent_id, mode)).await {
            Ok(()) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "set_mode_failed", e)),
        },
        WireMessage::SetAgentConfig {
            request_id,
            agent_id,
            model,
            effort,
            fast_mode,
        } => match runtime
            .orchestrator
            .set_agent_config_with_fast_mode(&agent_id, model, effort, fast_mode)
            .await
        {
            Ok(()) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "set_config_failed", e)),
        },
        WireMessage::SetAgentModel {
            request_id,
            agent_id,
            model,
        } => match runtime.orchestrator.set_agent_model(&agent_id, model).await {
            Ok(()) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "set_model_failed", e)),
        },
        WireMessage::SwitchAgentProvider {
            request_id,
            agent_id,
            provider,
            model,
            effort,
            acp_agent_id,
        } => match runtime
            .orchestrator
            .switch_agent_provider(&agent_id, provider, model, effort, acp_agent_id)
            .await
        {
            Ok(()) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "switch_provider_failed", e)),
        },
        WireMessage::ArchiveAgent {
            request_id,
            agent_id,
        } => {
            runtime
                .orchestrator
                .clear_live_composer_draft(session_id, &agent_id, false);
            subscribed_agents
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .remove(&agent_id);
            runtime.finish_subs.cancel_for_caller(&agent_id).await;
            match runtime.orchestrator.archive_agent(&agent_id).await {
                Ok(()) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "archive_failed", e)),
            }
        }
        WireMessage::UnarchiveAgent {
            request_id,
            agent_id,
        } => match runtime.orchestrator.unarchive_agent(&agent_id).await {
            Ok(_) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "unarchive_failed", e)),
        },
        WireMessage::DeleteAgent {
            request_id,
            agent_id,
        } => {
            runtime
                .orchestrator
                .clear_live_composer_draft(session_id, &agent_id, false);
            subscribed_agents
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .remove(&agent_id);
            runtime.finish_subs.cancel_for_caller(&agent_id).await;
            match runtime.orchestrator.delete_agent(&agent_id).await {
                Ok(()) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "delete_agent_failed", e)),
            }
        }
        WireMessage::DetachAgent {
            request_id,
            agent_id,
        } => match runtime.orchestrator.detach_agent(&agent_id).await {
            Ok(_) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "detach_agent_failed", e)),
        },
        WireMessage::MarkAgentRead {
            request_id,
            agent_id,
            seen_seq,
        } => match runtime
            .orchestrator
            .mark_agent_read(&agent_id, seen_seq)
            .await
        {
            Ok(()) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "mark_read_failed", e)),
        },
        WireMessage::MarkAgentUnread {
            request_id,
            agent_id,
        } => match runtime.orchestrator.mark_agent_unread(&agent_id).await {
            Ok(()) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "mark_unread_failed", e)),
        },
        WireMessage::SetAgentPinned {
            request_id,
            agent_id,
            pinned,
            pinned_order,
        } => match runtime
            .orchestrator
            .set_agent_pinned(&agent_id, pinned, pinned_order)
            .await
        {
            Ok(()) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "set_pinned_failed", e)),
        },
        other => return Err(Box::new(other)),
    };
    Ok(reply)
}
