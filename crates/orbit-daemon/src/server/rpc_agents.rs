use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use orbit_protocol::{AgentMessageKind, AgentSummary, MeshScope, SessionTier, WireMessage};
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::goals::StartGoalSpec;
use crate::manager::CreateAgentSpec;
use crate::messaging::{AgentPromptSource, QueuedAgentMessage};
use crate::server::auth::SessionAuth;
use crate::server::policy::is_agent_visible_to_session;
use crate::server::session::{
    IdempotencyCheck, RpcCtx, agent_display_title, check_idempotency_receipt,
    ensure_local_agent_visible, extract_slash_goal_objective,
    maybe_adopt_session_mesh_scope_for_master_agent_async, rpc_ack, rpc_dispatch_ack, rpc_err,
    run_blocking_store,
};
use crate::server::upgrade::hash_payload;

fn subscribe_agent(subs: &std::sync::Mutex<HashSet<String>>, agent_id: &str) {
    subs.lock()
        .unwrap_or_else(|p| p.into_inner())
        .insert(agent_id.to_string());
}

/// Strip server-owned sovereignty & routing labels from untrusted wire `CreateAgent` payloads.
///
/// - `orbit.role` is strictly server-owned and NEVER assignable over wire RPC.
/// - Child sessions (`has_parent == true`) can NEVER smuggle `orbit.session_tier` or
///   `orbit.routed_by_*` to promote themselves into sidebar-visible `Conversation` threads
///   (local `PersonalRouter` dispatch is promoted strictly server-side in `lifecycle.rs`).
/// - Top-level sessions (`has_parent == false`) may narrow to `SessionTier::Automation` or carry
///   remote router `Conversation` provenance (`orbit.routed_by_agent`), but may never forge
///   `PersonalRouter` or arbitrary tiers.
pub(crate) fn sanitize_wire_create_agent_labels(
    labels: &mut HashMap<String, String>,
    has_parent: bool,
) {
    labels.remove(orbit_protocol::LABEL_AGENT_ROLE);
    if has_parent {
        labels.remove(orbit_protocol::LABEL_SESSION_TIER);
        labels.remove(orbit_protocol::LABEL_ROUTED_BY_AGENT);
        labels.remove(orbit_protocol::LABEL_ROUTED_BY_HOST);
        return;
    }
    if let Some(raw_tier) = labels.get(orbit_protocol::LABEL_SESSION_TIER) {
        let allowed = match SessionTier::from_slug(raw_tier) {
            Some(SessionTier::Automation) => true,
            Some(SessionTier::Conversation) => labels
                .get(orbit_protocol::LABEL_ROUTED_BY_AGENT)
                .is_some_and(|v| !v.trim().is_empty()),
            _ => false,
        };
        if !allowed {
            labels.remove(orbit_protocol::LABEL_SESSION_TIER);
        }
    }
}

async fn cleanup_removed_agent(
    runtime: &DaemonRuntime,
    session_id: Uuid,
    subs: &std::sync::Mutex<HashSet<String>>,
    agent_id: &str,
) {
    runtime
        .orchestrator
        .clear_live_composer_draft(session_id, agent_id, false);
    subs.lock()
        .unwrap_or_else(|p| p.into_inner())
        .remove(agent_id);
    runtime.finish_subs.cancel_for_caller(agent_id).await;
}

async fn handle_post_prompt_goal(
    runtime: &DaemonRuntime,
    agent_id: &str,
    slash_goal: Option<String>,
) {
    if let Some(objective) = slash_goal {
        let aid = agent_id.to_string();
        let has_active =
            run_blocking_store(&runtime.store, move |s| s.get_active_goal_for_agent(&aid))
                .await
                .ok()
                .flatten()
                .is_some();
        if !has_active {
            let _ = Box::pin(runtime.goals.start_goal(StartGoalSpec {
                agent_id: agent_id.to_string(),
                objective,
                criteria: Vec::new(),
                verify_command: None,
                max_iterations: None,
                max_duration_secs: None,
                dispatch_initial_prompt: false,
                replace_existing: false,
                from_human: true,
            }))
            .await;
            return;
        }
    }
    runtime.goals.on_user_prompt_sent(agent_id).await;
}

fn git_or_default_err(err: &impl ToString, default_code: &'static str) -> &'static str {
    if err.to_string().contains("not_a_git_repo") {
        "not_a_git_repo"
    } else {
        default_code
    }
}

#[allow(clippy::too_many_lines, clippy::too_many_arguments)]
pub(crate) async fn handle_wire_rpc_agents_and_prompts(
    ctx: &RpcCtx<'_>,
    session_id: Uuid,
    auth: &SessionAuth,
    session_scope: Option<&MeshScope>,
    req: WireMessage,
    subscribed_agents: &Arc<std::sync::Mutex<HashSet<String>>>,
) -> Result<Option<WireMessage>, Box<WireMessage>> {
    let runtime = ctx.runtime;
    let orch = &runtime.orchestrator;
    let req = rpc_dispatch_ack!(req;
        RemoveQueuedPrompt { request_id: r, agent_id, queue_id } => "remove_queued_prompt_failed" => orch.remove_queued_user_prompt(&agent_id, &queue_id).await;
        ReorderQueuedPrompts { request_id: r, agent_id, queue_ids } => "reorder_queued_prompts_failed" => orch.reorder_queued_user_prompts(&agent_id, &queue_ids).await;
        SetSessionMode { request_id: r, agent_id, mode } => "set_mode_failed" => Box::pin(orch.set_session_mode(&agent_id, mode)).await;
        SetAgentConfig { request_id: r, agent_id, model, effort, fast_mode } => "set_config_failed" => orch.set_agent_config_with_fast_mode(&agent_id, model, effort, fast_mode).await;
        SetAgentModel { request_id: r, agent_id, model } => "set_model_failed" => orch.set_agent_model(&agent_id, model).await;
        SwitchAgentProvider { request_id: r, agent_id, provider, model, effort, acp_agent_id } => "switch_provider_failed" => orch.switch_agent_provider(&agent_id, provider, model, effort, acp_agent_id).await;
        UnarchiveAgent { request_id: r, agent_id } => "unarchive_failed" => orch.unarchive_agent(&agent_id).await;
        DetachAgent { request_id: r, agent_id } => "detach_agent_failed" => orch.detach_agent(&agent_id).await;
        MarkAgentRead { request_id: r, agent_id, seen_seq } => "mark_read_failed" => orch.mark_agent_read(&agent_id, seen_seq).await;
        MarkAgentUnread { request_id: r, agent_id } => "mark_unread_failed" => orch.mark_agent_unread(&agent_id).await;
        SetAgentPinned { request_id: r, agent_id, pinned, pinned_order } => "set_pinned_failed" => orch.set_agent_pinned(&agent_id, pinned, pinned_order).await;
    );

    let reply = match req {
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
                    agents.retain(|ag| is_agent_visible_to_session(auth, session_scope, ag));
                }
                let agents = orch.enrich_agent_summaries_async_work(agents).await;
                Some(WireMessage::AgentsSnapshot { request_id, agents })
            }
            Err(e) => Some(rpc_err(request_id, "store_error", e)),
        },
        WireMessage::CreateAgent(boxed) => {
            let r = *boxed;
            let request_id = r.request_id;
            let local_parent = if let Some(ref pid) = r.parent_agent_id
                && r.parent_host_id
                    .as_deref()
                    .is_none_or(|h| h == runtime.host_info.host_id)
            {
                if let Err(err) = ensure_local_agent_visible(
                    runtime,
                    auth,
                    session_scope,
                    request_id,
                    pid,
                    "parent agent",
                )
                .await
                {
                    return Ok(Some(err));
                }
                let lookup_pid = pid.clone();
                let parent_opt =
                    run_blocking_store(&runtime.store, move |s| s.get_agent(&lookup_pid))
                        .await
                        .ok()
                        .flatten();
                if let Some(ref parent) = parent_opt {
                    if let Err(err) = crate::tools::enforce_subagent_depth_limit_for_caller(
                        &runtime.store,
                        &runtime.orch_config,
                        pid,
                        parent.is_personal_router(),
                    )
                    .await
                    {
                        return Ok(Some(rpc_err(
                            request_id,
                            "subagent_depth_limit_exceeded",
                            err,
                        )));
                    }
                    let account_default = runtime
                        .orch_config
                        .read()
                        .await
                        .default_session_mode
                        .clone();
                    let ceiling = match crate::tools::resolve_caller_authority_ceiling(
                        Some(pid.as_str()),
                        Some(parent),
                        account_default,
                    ) {
                        Ok(c) => c,
                        Err(err) => {
                            return Ok(Some(rpc_err(request_id, "mode_escalation_denied", err)));
                        }
                    };
                    let exact_mode_label = r
                        .labels
                        .get(crate::manager::LABEL_MODE_EXACT)
                        .is_some_and(|v| v == "1");
                    let effective_requested_mode = if !exact_mode_label
                        && matches!(r.mode, orbit_protocol::SessionMode::Default)
                        && let Some(ref profile_id) = r.profile_id
                    {
                        let pid_lookup = profile_id.clone();
                        run_blocking_store(&runtime.store, move |s| {
                            Ok::<_, anyhow::Error>(
                                s.get_profile(&pid_lookup)?
                                    .or_else(|| s.get_profile_by_name(&pid_lookup).ok().flatten())
                                    .map(|p| p.mode),
                            )
                        })
                        .await
                        .ok()
                        .flatten()
                        .unwrap_or_else(|| r.mode.clone())
                    } else {
                        r.mode.clone()
                    };
                    if let Err(err) = crate::tools::enforce_spawn_mode_authority(
                        &crate::tools::SpawnModeRequest::Explicit(effective_requested_mode.clone()),
                        effective_requested_mode,
                        ceiling.as_ref(),
                    ) {
                        return Ok(Some(rpc_err(request_id, "mode_escalation_denied", err)));
                    }
                }
                parent_opt
            } else {
                None
            };
            let _ = local_parent;
            let labels_scope = MeshScope::from_labels(&r.labels);
            let scope_step =
                match crate::manager::attenuate_mesh_scope(session_scope, r.mesh_scope.as_ref()) {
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
            let reserved_key = match check_idempotency_receipt::<Box<AgentSummary>>(
                &runtime.store,
                "agent_create",
                r.idempotency_key.as_deref(),
                || {
                    hash_payload(&serde_json::json!({
                        "cwd": r.cwd, "title": r.title, "provider": r.provider,
                        "acp_agent_id": r.acp_agent_id, "model": r.model, "fast_mode": r.fast_mode,
                        "mode": r.mode, "initial_prompt": r.initial_prompt, "worktree": r.worktree,
                        "workspace_id": r.workspace_id, "profile_id": r.profile_id,
                        "mesh_scope": effective_mesh_scope,
                    }))
                },
                request_id,
            ) {
                Ok(IdempotencyCheck::Committed(agent)) => {
                    if !is_agent_visible_to_session(auth, session_scope, &agent) {
                        return Ok(Some(rpc_err(
                            request_id,
                            "mesh_scope_forbidden",
                            "cached idempotent agent is outside this session's mesh scope",
                        )));
                    }
                    subscribe_agent(subscribed_agents, &agent.agent_id);
                    return Ok(Some(WireMessage::AgentCreated { request_id, agent }));
                }
                Ok(IdempotencyCheck::Reserved(k)) => Some(k),
                Ok(IdempotencyCheck::None) => None,
                Err(err) => return Ok(Some(err)),
            };

            let rt = Arc::clone(runtime);
            let subs = Arc::clone(subscribed_agents);
            ctx.spawn_wire(async move {
                let expanded_initial =
                    match crate::server::command_expansion::expand_wire_command_invocation(
                        &rt,
                        &r.cwd,
                        r.initial_prompt,
                        r.initial_display_prompt,
                        r.command_invocation.as_ref(),
                    )
                    .await
                    {
                        Ok(v) => v,
                        Err(e) => {
                            if let Some(ref k) = reserved_key {
                                let _ = rt.store.delete_pending_receipt("agent_create", k);
                            }
                            return rpc_err(request_id, "command_expansion_failed", e);
                        }
                    };
                let initial_prompt = expanded_initial.wire_prompt;
                let initial_display_prompt = expanded_initial.display_prompt;
                let initial_goal_objective = extract_slash_goal_objective(
                    &r.initial_badges,
                    initial_display_prompt.as_deref(),
                    &initial_prompt,
                );
                // SECURITY: Sanitize server-owned sovereignty & routing labels before evaluating
                // session tier or `initial_prompt_from_human`.
                let mut labels = r.labels;
                sanitize_wire_create_agent_labels(&mut labels, r.parent_agent_id.is_some());
                let mut requested_mode = r.mode;
                if orbit_protocol::badges_require_plan_mode(&r.initial_badges)
                    && !matches!(requested_mode, orbit_protocol::SessionMode::Plan)
                {
                    if let Ok(encoded) = serde_json::to_string(&requested_mode) {
                        labels.insert(orbit_protocol::LABEL_PRE_PLAN_MODE.into(), encoded);
                    }
                    labels.insert(orbit_protocol::LABEL_PLAN_FROM_SLASH.into(), "1".into());
                    labels.insert(crate::manager::LABEL_MODE_EXACT.into(), "1".into());
                    requested_mode = orbit_protocol::SessionMode::Plan;
                }
                let is_automation = r.background
                    || labels
                        .get(orbit_protocol::LABEL_SESSION_TIER)
                        .and_then(|v| SessionTier::from_slug(v))
                        == Some(SessionTier::Automation);
                let is_human_create = r.parent_agent_id.is_none() && !is_automation;
                let parent_id_for_watch = r.parent_agent_id.clone();
                let parent_host_for_watch = r.parent_host_id.clone();
                let initial_prompt_source = r.parent_agent_id.as_ref().map(|pid| {
                    let resolved_title = r.parent_title.clone().or_else(|| {
                        r.parent_host_id
                            .as_deref()
                            .is_none_or(|h| h == rt.host_info.host_id)
                            .then(|| {
                                rt.store
                                    .get_agent(pid)
                                    .ok()
                                    .flatten()
                                    .map(|a| agent_display_title(&a))
                            })
                            .flatten()
                    });
                    AgentPromptSource {
                        kind: AgentMessageKind::DirectMessage,
                        source_agent_id: Some(pid.clone()),
                        source_host_id: r
                            .parent_host_id
                            .clone()
                            .or_else(|| Some(rt.host_info.host_id.clone())),
                        source_title: resolved_title,
                        event: Some("initial_prompt".into()),
                        permission_context: None,
                    }
                });
                if initial_goal_objective.is_some()
                    && !labels.contains_key(crate::tools::LABEL_MCP_PACKS)
                {
                    labels.insert(crate::tools::LABEL_MCP_PACKS.into(), "core,goals".into());
                }
                match Box::pin(
                    rt.orchestrator.create_and_start_agent_with_labels(
                        CreateAgentSpec {
                            cwd: r.cwd,
                            extra_dirs: r.extra_dirs,
                            title: r.title,
                            provider: r.provider,
                            model: r.model,
                            effort: r.effort,
                            fast_mode: r.fast_mode,
                            mode: requested_mode,
                            profile_mode_resolution:
                                crate::manager::ProfileModeResolution::FallbackIfDefault,
                            initial_prompt,
                            initial_display_prompt,
                            initial_badges: r.initial_badges,
                            worktree: r.worktree,
                            workspace_id: r.workspace_id,
                            parent_agent_id: r.parent_agent_id,
                            parent_host_id: r.parent_host_id,
                            initial_prompt_source,
                            initial_prompt_from_human: is_human_create,
                            profile_id: r.profile_id,
                            background: r.background,
                            auto_archive: r.auto_archive,
                            base_ref: r.base_ref,
                            worktree_mode: r.worktree_mode,
                            branch: r.branch,
                            pr_number: None,
                            handle: r.handle,
                            auto_cluster: r.auto_cluster,
                            acp_agent_id: r.acp_agent_id,
                            mesh_scope: effective_mesh_scope,
                            max_duration_secs: r
                                .max_duration_secs
                                .filter(|&v| v > 0)
                                .map(|v| v.clamp(10, 14_400)),
                        },
                        labels,
                    ),
                )
                .await
                {
                    Ok(agent) => {
                        subscribe_agent(&subs, &agent.agent_id);
                        if let Some(objective) = initial_goal_objective {
                            let _ = Box::pin(rt.goals.start_goal(StartGoalSpec {
                                agent_id: agent.agent_id.clone(),
                                objective,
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
                        if r.notify_on_finish == Some(true)
                            && let Some(caller_id) = parent_id_for_watch
                            && parent_host_for_watch
                                .as_deref()
                                .is_none_or(|h| h == rt.host_info.host_id)
                            && rt.store.get_agent(&caller_id).ok().flatten().is_some()
                        {
                            let _ = rt
                                .finish_subs
                                .register(caller_id, agent.agent_id.clone(), None, true)
                                .await;
                        }
                        if let Some(ref k) = reserved_key
                            && let Ok(raw) = serde_json::to_string(&agent)
                        {
                            let _ = rt.store.commit_receipt("agent_create", k, &raw);
                        }
                        if !agent.background {
                            rt.orchestrator.clear_live_composer_draft_with_options(
                                session_id,
                                orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE,
                                true,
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
                        rpc_err(request_id, git_or_default_err(&e, "create_agent_failed"), e)
                    }
                }
            })
        }
        WireMessage::ForkAgent(boxed) => {
            let r = *boxed;
            if let Some(ref pid) = r.parent_agent_id
                && r.parent_host_id
                    .as_deref()
                    .is_none_or(|h| h == runtime.host_info.host_id)
            {
                if let Err(err) = ensure_local_agent_visible(
                    runtime,
                    auth,
                    session_scope,
                    r.request_id,
                    pid,
                    "parent agent",
                )
                .await
                {
                    return Ok(Some(err));
                }
                let lookup_pid = pid.clone();
                if let Ok(Some(parent)) =
                    run_blocking_store(&runtime.store, move |s| s.get_agent(&lookup_pid)).await
                    && let Err(err) = crate::tools::enforce_subagent_depth_limit_for_caller(
                        &runtime.store,
                        &runtime.orch_config,
                        pid,
                        parent.is_personal_router(),
                    )
                    .await
                {
                    return Ok(Some(rpc_err(
                        r.request_id,
                        "subagent_depth_limit_exceeded",
                        err,
                    )));
                }
            }
            match orch
                .fork_agent_with_parent(
                    crate::manager::ForkAgentSpec {
                        source_agent_id: r.source_agent_id,
                        up_to_seq: r.up_to_seq,
                        target: r.target,
                        title: r.title,
                        initial_prompt: r.initial_prompt,
                        initial_prompt_from_human: r.parent_agent_id.is_none(),
                    },
                    r.parent_agent_id,
                    r.parent_host_id,
                )
                .await
            {
                Ok(outcome) => {
                    subscribe_agent(subscribed_agents, &outcome.agent.agent_id);
                    Some(WireMessage::AgentForked {
                        request_id: r.request_id,
                        agent: Box::new(outcome.agent),
                        workspace: outcome.workspace.map(Box::new),
                    })
                }
                Err(e) => Some(rpc_err(
                    r.request_id,
                    git_or_default_err(&e, "fork_agent_failed"),
                    e,
                )),
            }
        }
        WireMessage::SendPrompt(boxed) => {
            let r = *boxed;
            subscribe_agent(subscribed_agents, &r.agent_id);
            if let Some(caller_id) = r.caller_agent_id {
                let is_local = r
                    .caller_host_id
                    .as_deref()
                    .is_none_or(|h| h == runtime.host_info.host_id);
                let local_caller = if is_local {
                    let cid = caller_id.clone();
                    run_blocking_store(&runtime.store, move |s| s.get_agent(&cid))
                        .await
                        .ok()
                        .flatten()
                } else {
                    None
                };
                let resolved_title = r
                    .caller_title
                    .or_else(|| local_caller.as_ref().map(agent_display_title));
                let wants_sub = r.notify_on_finish == Some(true)
                    && is_local
                    && caller_id != r.agent_id
                    && local_caller.is_some();
                let target_baseline = if wants_sub {
                    let target_id = r.agent_id.clone();
                    run_blocking_store(&runtime.store, move |s| {
                        let ag = s.get_agent(&target_id).ok().flatten();
                        let tail_seq = s
                            .fetch_timeline_tail_budgeted(&target_id, 4, usize::MAX)
                            .ok()
                            .and_then(|(evs, _)| evs.last().map(|e| e.seq))
                            .unwrap_or(0);
                        Ok::<_, anyhow::Error>(ag.map(|a| a.latest_seq.max(tail_seq)))
                    })
                    .await
                    .ok()
                    .flatten()
                } else {
                    None
                };
                let target_id = r.agent_id.clone();
                let qmsg = QueuedAgentMessage {
                    message_id: r
                        .message_id
                        .unwrap_or_else(|| format!("am_{}", Uuid::new_v4().simple())),
                    recipient_id: r.agent_id,
                    body: r.prompt,
                    active_turn_behavior: r.active_turn_behavior,
                    session_mode: None,
                    unarchive: true,
                    source: AgentPromptSource {
                        kind: AgentMessageKind::DirectMessage,
                        source_agent_id: Some(caller_id.clone()),
                        source_host_id: Some(
                            r.caller_host_id
                                .unwrap_or_else(|| runtime.host_info.host_id.clone()),
                        ),
                        source_title: resolved_title,
                        event: None,
                        permission_context: None,
                    },
                };
                let enqueue_res = runtime.delivery.enqueue(qmsg).await;
                match enqueue_res {
                    Ok((_, ack_rx)) => {
                        if wants_sub {
                            let _ = runtime
                                .finish_subs
                                .register_with_baseline(
                                    caller_id,
                                    target_id,
                                    None,
                                    false,
                                    target_baseline,
                                    Some(ack_rx),
                                )
                                .await;
                        }
                        rpc_ack::<(), anyhow::Error>(r.request_id, "send_prompt_failed", Ok(()))
                    }
                    Err(e) => {
                        rpc_ack::<(), anyhow::Error>(r.request_id, "send_prompt_failed", Err(e))
                    }
                }
            } else {
                maybe_adopt_session_mesh_scope_for_master_agent_async(
                    runtime,
                    auth,
                    session_scope,
                    &r.agent_id,
                )
                .await;
                let aid_lookup = r.agent_id.clone();
                let target_cwd =
                    run_blocking_store(&runtime.store, move |s| s.get_agent(&aid_lookup))
                        .await
                        .ok()
                        .flatten()
                        .map(|a| a.cwd)
                        .unwrap_or_default();
                let expanded_send =
                    match crate::server::command_expansion::expand_wire_command_invocation(
                        runtime,
                        &target_cwd,
                        r.prompt,
                        r.display_prompt,
                        r.command_invocation.as_ref(),
                    )
                    .await
                    {
                        Ok(v) => v,
                        Err(e) => {
                            return Ok(Some(rpc_err(r.request_id, "command_expansion_failed", e)));
                        }
                    };
                let prompt = expanded_send.wire_prompt;
                let display_prompt = expanded_send.display_prompt;
                let slash_goal =
                    extract_slash_goal_objective(&r.badges, display_prompt.as_deref(), &prompt);
                let broadcast_body = prompt
                    .trim_start()
                    .strip_prefix("@all ")
                    .or_else(|| prompt.trim_start().strip_prefix("@ALL "))
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned);
                let effective_mid = r
                    .message_id
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(|| format!("u_{}", Uuid::new_v4().simple()));
                match Box::pin(orch.send_prompt_with_options(
                    &r.agent_id,
                    prompt,
                    display_prompt,
                    r.badges,
                    r.active_turn_behavior,
                    Some(effective_mid.clone()),
                ))
                .await
                {
                    Ok(()) => {
                        orch.clear_live_composer_draft_with_options(
                            session_id,
                            &r.agent_id,
                            false,
                            true,
                        );
                        let aid_post = r.agent_id.clone();
                        let mid_chk = effective_mid;
                        let diverted_to_queue =
                            run_blocking_store(&runtime.store, move |s| s.get_agent(&aid_post))
                                .await
                                .ok()
                                .flatten()
                                .is_some_and(|ag| {
                                    ag.queued_prompts.iter().any(|q| q.queue_id == mid_chk)
                                });
                        if !diverted_to_queue {
                            handle_post_prompt_goal(runtime, &r.agent_id, slash_goal).await;
                        }
                        if let Some(body) = broadcast_body {
                            let aid_bc = r.agent_id.clone();
                            let peers =
                                run_blocking_store(&runtime.store, move |s| -> anyhow::Result<_> {
                                    Ok(match s.get_agent(&aid_bc)? {
                                        Some(cur) => s.list_agents_filtered(
                                            Some(&cur.workspace_id),
                                            false,
                                            false,
                                            None,
                                        )?,
                                        None => Vec::new(),
                                    })
                                })
                                .await
                                .unwrap_or_default();
                            for peer in peers.into_iter().filter(|p| p.agent_id != r.agent_id) {
                                let _ = runtime
                                    .delivery
                                    .enqueue(QueuedAgentMessage {
                                        recipient_id: peer.agent_id,
                                        message_id: format!("bc_{}", Uuid::new_v4().simple()),
                                        source: AgentPromptSource {
                                            kind: AgentMessageKind::DirectMessage,
                                            source_agent_id: Some(r.agent_id.clone()),
                                            source_host_id: Some(runtime.host_info.host_id.clone()),
                                            source_title: Some("Workspace @all".into()),
                                            event: Some("workspace_broadcast".into()),
                                            permission_context: None,
                                        },
                                        body: body.clone(),
                                        active_turn_behavior: r.active_turn_behavior,
                                        session_mode: None,
                                        unarchive: true,
                                    })
                                    .await;
                            }
                        }
                        Some(WireMessage::Ack {
                            request_id: r.request_id,
                        })
                    }
                    Err(e) => Some(rpc_err(r.request_id, "send_prompt_failed", e)),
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
            command_invocation,
        } => {
            subscribe_agent(subscribed_agents, &agent_id);
            maybe_adopt_session_mesh_scope_for_master_agent_async(
                runtime,
                auth,
                session_scope,
                &agent_id,
            )
            .await;
            let aid_lookup = agent_id.clone();
            let target_cwd = run_blocking_store(&runtime.store, move |s| s.get_agent(&aid_lookup))
                .await
                .ok()
                .flatten()
                .map(|a| a.cwd)
                .unwrap_or_default();
            let expanded_enq =
                match crate::server::command_expansion::expand_wire_command_invocation(
                    runtime,
                    &target_cwd,
                    prompt,
                    display_prompt,
                    command_invocation.as_deref(),
                )
                .await
                {
                    Ok(v) => v,
                    Err(e) => {
                        return Ok(Some(rpc_err(request_id, "command_expansion_failed", e)));
                    }
                };
            let prompt = expanded_enq.wire_prompt;
            let display_prompt = expanded_enq.display_prompt;
            let effective_qid = queue_id
                .filter(|s| !s.trim().is_empty())
                .unwrap_or_else(|| format!("q_{}", Uuid::new_v4().simple()));
            let slash_goal =
                extract_slash_goal_objective(&badges, display_prompt.as_deref(), &prompt);
            match orch
                .enqueue_user_prompt(
                    &agent_id,
                    prompt,
                    display_prompt,
                    badges,
                    Some(effective_qid.clone()),
                )
                .await
            {
                Ok(()) => {
                    orch.clear_live_composer_draft_with_options(session_id, &agent_id, false, true);
                    let aid_post_q = agent_id.clone();
                    let qid_chk = effective_qid;
                    let parked_in_queue =
                        run_blocking_store(&runtime.store, move |s| s.get_agent(&aid_post_q))
                            .await
                            .ok()
                            .flatten()
                            .is_some_and(|ag| {
                                ag.queued_prompts.iter().any(|q| q.queue_id == qid_chk)
                            });
                    if !parked_in_queue {
                        handle_post_prompt_goal(runtime, &agent_id, slash_goal).await;
                    }
                    Some(WireMessage::Ack { request_id })
                }
                Err(e) => Some(rpc_err(request_id, "enqueue_prompt_failed", e)),
            }
        }
        WireMessage::FlushQueuedPromptNow {
            request_id,
            agent_id,
            queue_id,
            steer_only_if_no_pending_gates,
        } => {
            subscribe_agent(subscribed_agents, &agent_id);
            rpc_ack(
                request_id,
                "flush_queued_prompt_failed",
                Box::pin(orch.flush_queued_user_prompt_now_with_policy(
                    &agent_id,
                    &queue_id,
                    steer_only_if_no_pending_gates,
                ))
                .await,
            )
        }
        WireMessage::UpgradeDaemon {
            request_id,
            target_version,
        } => {
            let rt = Arc::clone(runtime);
            ctx.spawn_ack(request_id, "upgrade_daemon_failed", async move {
                let target_for_log = target_version.clone();
                if let Err(err) = rt.self_upgrade_and_restart(target_version).await {
                    tracing::warn!(
                        target_version = ?target_for_log,
                        error = %err,
                        "Daemon self-upgrade RPC failed"
                    );
                    return Err(err);
                }
                Ok(())
            })
        }
        WireMessage::InterruptTurn {
            request_id,
            agent_id,
            preserve_queue,
        } => {
            match orch
                .interrupt_agent_with_options(&agent_id, preserve_queue)
                .await
            {
                Ok(()) => {
                    if !preserve_queue {
                        runtime.goals.on_agent_interrupted(&agent_id).await;
                        if !orch.has_pending_human_gates(&agent_id).await {
                            orch.restore_slash_plan_mode_if_active(&agent_id).await;
                        }
                    }
                    Some(WireMessage::Ack { request_id })
                }
                Err(e) => Some(rpc_err(request_id, "interrupt_failed", e)),
            }
        }
        WireMessage::RestartAgentRuntime {
            request_id,
            agent_id,
        } => match orch.restart_agent_runtime(&agent_id).await {
            Ok(_) => {
                runtime.goals.on_agent_interrupted(&agent_id).await;
                orch.restore_slash_plan_mode_if_active(&agent_id).await;
                Some(WireMessage::Ack { request_id })
            }
            Err(e) => Some(rpc_err(request_id, "restart_agent_runtime_failed", e)),
        },
        WireMessage::ArchiveAgent {
            request_id,
            agent_id,
        } => {
            cleanup_removed_agent(runtime, session_id, subscribed_agents, &agent_id).await;
            rpc_ack(
                request_id,
                "archive_failed",
                orch.archive_agent(&agent_id).await,
            )
        }
        WireMessage::KillAgent {
            request_id,
            agent_id,
        } => rpc_ack(
            request_id,
            "kill_agent_failed",
            orch.kill_agent(&agent_id).await,
        ),
        WireMessage::DeleteAgent {
            request_id,
            agent_id,
        } => {
            cleanup_removed_agent(runtime, session_id, subscribed_agents, &agent_id).await;
            rpc_ack(
                request_id,
                "delete_agent_failed",
                orch.delete_agent(&agent_id).await,
            )
        }
        other => return Err(Box::new(other)),
    };
    Ok(reply)
}
