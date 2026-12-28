//! Core MCP tool dispatch (`orbit_tool_search`, `orbit_memory`, `orbit_plugin`, agents,
//! workspaces, terminals, schedules, timers, discovery).

use std::collections::HashMap;
use std::sync::Arc;

use orbit_protocol::{
    AgentMessageKind, ReasoningEffort, ScheduleNewAgentConfig, ScheduleStatus, ScheduleTarget,
    SessionMode, WireMessage, WorkspaceIsolation, WorktreeHandoffDirection, WorktreeHandoffMode,
};
use orbit_store::ReceiptOutcome;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::manager::{CreateAgentSpec, CreateWorkspaceSpec, ExecuteWorktreeHandoffSpec};
use crate::messaging::{AgentPromptSource, QueuedAgentMessage};

use super::*;

pub(super) async fn execute_tool_inner(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    is_side_read_only: bool,
    name: &str,
    args: &Value,
) -> anyhow::Result<Value> {
    let caller = match caller_agent_id {
        Some(id) => {
            let (store, id_owned) = (Arc::clone(&rt.store), id.to_string());
            tokio::task::spawn_blocking(move || store.get_agent(&id_owned).ok().flatten())
                .await
                .ok()
                .flatten()
        }
        None => None,
    };
    let bound_scope = caller.as_ref().and_then(|c| c.mesh_scope());
    let caller_scope = match (bound_scope.as_ref(), opt_str(args, "mesh_id").as_deref()) {
        (Some(sc), Some(req_mid)) if req_mid != sc.mesh_id => anyhow::bail!(
            "mesh_scope_forbidden: caller is bound to mesh `{}` and cannot access mesh `{req_mid}`",
            sc.mesh_id
        ),
        (Some(sc), _) => Some(sc.clone()),
        (None, Some(req_mid)) => orbit_protocol::MeshScope::new(req_mid, Vec::<String>::new()),
        (None, None) => None,
    };
    let resolved_target = if name == "list_projects"
        && matches!(
            args.get("host_id").and_then(Value::as_str),
            Some("all" | "*")
        ) {
        None
    } else {
        resolve_target_host_id(
            rt,
            caller_scope.as_ref(),
            args.get("host_id").and_then(Value::as_str),
        )
        .await?
    };
    let ctx = ToolCtx {
        rt,
        caller_id: caller_agent_id,
        caller: caller.as_ref(),
        scope: caller_scope.as_ref(),
        mesh: resolved_target.as_ref().map(|(m, _)| m.as_str()),
        host: resolved_target.as_ref().map(|(_, h)| h.as_str()),
        is_side_read_only,
    };

    match name {
        "orbit_tool_search" => {
            let action = opt_str(args, "action").map(|s| s.to_ascii_lowercase()).unwrap_or_else(|| "search".into());
            anyhow::ensure!(
                action == "search",
                "unsupported `orbit_tool_search` action `{action}` (expected `search` or `call`)"
            );
            let policy = resolve_caller_policy(rt, ctx.caller_id);
            let is_subagent = ctx.caller.is_some_and(|c| c.parent_agent_id.is_some() || c.background);
            let max_results = opt_u64(args, "max_results").map(|v| v.clamp(1, 20) as usize).unwrap_or(5);
            Ok(search_deferred_tools(&policy, is_subagent, &opt_str(args, "query").unwrap_or_default(), max_results, None))
        }

        "orbit_memory" => {
            let c = ctx.caller.ok_or_else(|| anyhow::anyhow!("orbit_memory requires a workspace-bound caller"))?;
            Box::pin(async move {
                if c.is_personal_router() {
                    let root = rt.home_dir.join("router_memory");
                    tokio::fs::create_dir_all(&root).await?;
                    let root_str = root.to_string_lossy().to_string();
                    crate::memory::execute_tool_for_root(&rt.orchestrator.memory, &root_str, c, args).await
                } else {
                    crate::memory::execute_tool(&rt.orchestrator.memory, c, args).await
                }
            })
            .await
        }

        "orbit_plugin" => {
            anyhow::ensure!(ctx.host.is_none() && rt.plugins.has_ops(), "plugin tool unavailable on this host");
            match args.get("action").and_then(Value::as_str) {
                Some("list") => {
                    let plugins: Vec<_> = rt
                        .plugins
                        .list()?
                        .into_iter()
                        .filter(|p| p.enabled && !p.manifest.mcp_ops.is_empty())
                        .map(|p| json!({ "plugin": p.manifest.id, "ops": p.manifest.mcp_ops }))
                        .collect();
                    Ok(json!({ "plugins": plugins }))
                }
                Some("call") => {
                    let (id, op) = (str_arg(args, "plugin")?, str_arg(args, "op")?);
                    let root = if ctx.is_router() {
                        None
                    } else {
                        crate::authorize_optional_mcp_cwd(&rt.store, ctx.caller.map(|a| a.cwd.clone()))
                            .await
                            .map_err(anyhow::Error::msg)?
                    };
                    let parsed_input = match args.get("input") {
                        Some(Value::String(raw)) => {
                            let t = raw.trim();
                            if t.is_empty() {
                                Value::Null
                            } else {
                                serde_json::from_str::<Value>(t).unwrap_or_else(|_| Value::String(raw.clone()))
                            }
                        }
                        Some(other) => other.clone(),
                        None => Value::Null,
                    };
                    rt.plugins.invoke(&id, &op, root, &parsed_input).await
                }
                _ => anyhow::bail!("expected plugin action list or call"),
            }
        }

        // ==================== AGENTS ====================
        "create_agent" | "dispatch_conversation" => Box::pin(async move {
            let caller_is_router = ctx.is_router();
            let creates_primary = ctx.caller_id.is_none() || caller_is_router;
            if !creates_primary {
                ctx.enforce_subagent_depth_limit().await?;
            }
            let max_duration_secs = opt_u64(args, "max_duration_secs")
                .filter(|&v| v > 0)
                .map(|v| v.clamp(10, 14_400));
            let route_cwd = opt_str(args, "cwd");
            let cfg = ctx.resolve_spawn_config(args, true, Some(route_cwd.as_deref()), false).await?;
            let initial_prompt = opt_str_any(args, &["initial_prompt", "prompt"]).unwrap_or_default();
            let (title, workspace_id) = (opt_str(args, "title"), opt_str(args, "workspace_id"));
            let caller_is_background = ctx.caller.is_some_and(|c| c.background);
            let is_interactive_child = !creates_primary && !caller_is_background;
            // Interactive child subagents are already `SessionTier::Subagent` (hidden from the
            // Sidebar) and run asynchronously by default; never mark them `background = true`
            // (which hides them from client `ListAgents` resyncs and drops them from Overview).
            let background = if is_interactive_child {
                false
            } else {
                opt_bool(args, "background").unwrap_or(caller_is_background)
            };
            let auto_archive = bool_or(args, "auto_archive", false);
            // Older remote daemons still soft-archive interactive children on `auto_archive: true`;
            // suppress forwarding it for interactive remote children (remote IdleRuntimeCleanup
            // still reclaims idle processes without hiding completed subagents from Overview).
            let remote_auto_archive = if is_interactive_child { false } else { auto_archive };
            let (wait, explicit_notify, mut notify_on_finish) = resolve_wait_notify(args, ctx.caller_id);
            let idempotency_key = opt_str(args, "idempotency_key");

            if let Some(ref idem) = idempotency_key {
                match rt.store.check_or_reserve_receipt("create_agent", idem, &sha256_json(args))? {
                    ReceiptOutcome::Committed(cached) => return Ok(serde_json::from_str(&cached)?),
                    ReceiptOutcome::Conflict => anyhow::bail!("idempotency_key `{idem}` reused with different arguments"),
                    ReceiptOutcome::PendingInFlight => anyhow::bail!("create_agent with idempotency_key `{idem}` is already in flight"),
                    ReceiptOutcome::Reserved => {}
                }
            }
            let release_idem = |idem: &Option<String>| {
                if let Some(key) = idem { let _ = rt.store.delete_pending_receipt("create_agent", key); }
            };

            let effective_parent_id = (!creates_primary).then(|| ctx.caller_id.map(ToOwned::to_owned)).flatten();
            let effective_parent_host = (!creates_primary && ctx.host.is_some())
                .then(|| ctx.caller_id.map(|_| rt.host_info.host_id.clone()))
                .flatten();
            let effective_auto_cluster = if creates_primary { opt_bool(args, "auto_cluster") } else { Some(false) };

            let created_agent = if let Some(remote) = ctx.host {
                let cwd = route_cwd.unwrap_or_default();
                anyhow::ensure!(
                    workspace_id.is_some() || !cwd.is_empty(),
                    "remote `create_agent` requires `workspace_id` or `cwd` on host `{remote}`"
                );
                if matches!(cfg.mode, SessionMode::Default)
                    && let Some(ref prof) = cfg.profile
                    && !rt.connected_hosts.peer_supports_exact_create_mode(ctx.mesh, remote).await
                {
                    release_idem(&idempotency_key);
                    anyhow::bail!(
                        "remote host `{remote}` does not support exact `default` (Ask) mode overrides with profile `{}` (profile mode `{:?}`); upgrade the remote host daemon or omit `profile_id`",
                        prof.profile_id, prof.mode
                    );
                }
                let mut remote_init_labels = HashMap::new();
                remote_init_labels.insert(crate::manager::LABEL_MODE_EXACT.into(), "1".into());
                if let Some(sc) = ctx.scope { sc.write_labels(&mut remote_init_labels); }
                if caller_is_router && let Some(cid) = ctx.caller_id {
                    remote_init_labels.insert(orbit_protocol::LABEL_ROUTED_BY_AGENT.into(), cid.into());
                    remote_init_labels.insert(orbit_protocol::LABEL_ROUTED_BY_HOST.into(), rt.host_info.host_id.clone());
                    remote_init_labels.insert(orbit_protocol::LABEL_SESSION_TIER.into(), orbit_protocol::SESSION_TIER_CONVERSATION.into());
                }
                let resp = ctx
                    .rpc(remote, 30, |request_id| {
                        WireMessage::CreateAgent(Box::new(orbit_protocol::CreateAgentRequest {
                            request_id, cwd, extra_dirs: Vec::new(), title, provider: cfg.provider,
                            model: cfg.model, effort: cfg.effort, fast_mode: cfg.fast_mode, mode: cfg.mode.clone(),
                            initial_prompt, initial_display_prompt: None, initial_badges: Vec::new(),
                            worktree: bool_or(args, "worktree", false), workspace_id,
                            parent_agent_id: effective_parent_id, parent_host_id: effective_parent_host,
                            parent_title: ctx.caller.map(caller_display_title), profile_id: cfg.profile_id,
                            background, auto_archive: remote_auto_archive, notify_on_finish: Some(false),
                            idempotency_key: idempotency_key.clone(), base_ref: opt_str(args, "base_ref"),
                            worktree_mode: parse_worktree_mode(opt_str(args, "worktree_mode").as_deref()),
                            branch: opt_str(args, "branch"), handle: opt_str(args, "handle"),
                            auto_cluster: effective_auto_cluster, acp_agent_id: cfg.acp_agent_id,
                            labels: remote_init_labels.clone(), mesh_scope: ctx.scope.cloned(),
                            max_duration_secs, command_invocation: None,
                        }))
                    })
                    .await;
                let mut remote_agent = match resp {
                    Ok(WireMessage::AgentCreated { agent, .. }) => agent,
                    Ok(WireMessage::RpcError { message, .. }) => {
                        release_idem(&idempotency_key);
                        anyhow::bail!("remote host `{remote}` error: {message}");
                    }
                    Err(e) => { release_idem(&idempotency_key); return Err(e); }
                    _ => anyhow::bail!("unexpected remote reply to create_agent"),
                };
                if !crate::workflows::session_mode_ceiling_allows(&cfg.mode, &remote_agent.mode) {
                    let aid = remote_agent.agent_id.clone();
                    let del_res = ctx.rpc(remote, 10, |request_id| WireMessage::DeleteAgent { request_id, agent_id: aid.clone() }).await;
                    let cleanup = match del_res {
                        Ok(WireMessage::Ack { .. }) => "aborted and removed".into(),
                        Ok(WireMessage::RpcError { message, .. }) => format!("aborted, but automatic remote deletion failed ({message}); delete `{aid}` on `{remote}` manually"),
                        Ok(other) => format!("aborted, but automatic remote deletion returned unexpected reply `{other:?}`; verify `{aid}` on `{remote}` is removed"),
                        Err(err) => format!("aborted, but automatic remote deletion failed ({err}); delete `{aid}` on `{remote}` manually"),
                    };
                    release_idem(&idempotency_key);
                    anyhow::bail!(
                        "remote host `{remote}` created agent `{aid}` with wider mode `{:?}` than requested `{:?}`; {cleanup}",
                        remote_agent.mode, cfg.mode
                    );
                }
                if caller_is_router && !remote_init_labels.is_empty()
                    && !remote_agent.labels.contains_key(orbit_protocol::LABEL_ROUTED_BY_AGENT)
                {
                    let mut routed = remote_agent.labels.clone();
                    routed.extend(remote_init_labels);
                    ctx.update_remote_labels(remote, remote_agent.agent_id.clone(), routed.clone()).await;
                    remote_agent.labels = routed;
                }
                remote_agent
            } else {
                let cwd = route_cwd.or_else(|| ctx.caller.map(|c| c.cwd.clone())).unwrap_or_else(|| "~".into());
                let init_labels = ctx.spawn_labels(creates_primary, false, cfg.task_route_decision.as_ref());
                let res = Box::pin(rt.orchestrator.create_and_start_agent_with_labels(
                    CreateAgentSpec {
                        cwd, extra_dirs: Vec::new(), title, provider: cfg.provider, model: cfg.model,
                        effort: cfg.effort, fast_mode: cfg.fast_mode, mode: cfg.mode,
                        profile_mode_resolution: crate::manager::ProfileModeResolution::Exact,
                        initial_prompt, initial_display_prompt: None, initial_badges: Vec::new(),
                        worktree: bool_or(args, "worktree", false), workspace_id,
                        parent_agent_id: effective_parent_id, parent_host_id: None,
                        initial_prompt_source: ctx.initial_prompt_source(Some("initial_prompt")),
                        initial_prompt_from_human: false, profile_id: cfg.profile_id, background, auto_archive,
                        base_ref: opt_str(args, "base_ref"), worktree_mode: parse_worktree_mode(opt_str(args, "worktree_mode").as_deref()),
                        branch: opt_str(args, "branch"), pr_number: opt_u32(args, "pr_number"),
                        handle: opt_str(args, "handle"), auto_cluster: effective_auto_cluster,
                        acp_agent_id: cfg.acp_agent_id, mesh_scope: ctx.scope.cloned(),
                        max_duration_secs,
                    },
                    init_labels,
                ))
                .await;
                Box::new(match res {
                    Ok(a) => a,
                    Err(e) => { release_idem(&idempotency_key); return Err(e); }
                })
            };

            notify_on_finish = if notify_on_finish && let Some(cid) = ctx.caller_id {
                rt.finish_subs
                    .register(cid.to_string(), created_agent.agent_id.clone(), ctx.host.map(ToOwned::to_owned), true)
                    .await?;
                true
            } else {
                false
            };
            let mut result = json!({
                "agent_id": created_agent.agent_id, "workspace_id": created_agent.workspace_id,
                "host_id": ctx.host_id(), "cwd": created_agent.cwd, "title": created_agent.title,
                "provider": created_agent.provider, "model": created_agent.model, "mode": created_agent.mode,
                "status": created_agent.status, "notify_on_finish": notify_on_finish,
            });
            if wait {
                ctx.attach_inline_wait(&created_agent.agent_id, None, None, explicit_notify, true, true, args, &mut notify_on_finish, &mut result).await?;
            } else {
                attach_async_dispatch_next_step(&mut result, notify_on_finish, ctx.caller_id.is_some(), &created_agent.agent_id, ctx.host, ctx.mesh);
            }
            if let Some(ref idem) = idempotency_key {
                let _ = rt.store.commit_receipt("create_agent", idem, &result.to_string());
            }
            Ok(result)
        })
        .await,

        "send_agent_prompt" => Box::pin(async move {
            let (agent_id, prompt) = (str_arg(args, "agent_id")?, str_arg(args, "prompt")?);
            let behavior = parse_turn_behavior(opt_str(args, "active_turn_behavior").as_deref());
            let session_mode = opt_str(args, "session_mode").map(|r| parse_runtime_session_mode(&r)).transpose()?;
            if let Some(ref requested_mode) = session_mode {
                anyhow::ensure!(
                    ctx.host.is_none(),
                    "remote_session_mode_unsupported: remote `send_agent_prompt` cannot atomically switch `session_mode`; call `orbit_agent(action=\"set_mode\", host_id=...)` first"
                );
                ctx.authorize_mode_mutation(&agent_id, requested_mode).await?;
            }
            let (wait, explicit_notify, mut notify_on_finish) = resolve_wait_notify(args, ctx.caller_id);
            let message_id = opt_str(args, "message_id").unwrap_or_else(|| format!("am_{}", Uuid::new_v4().simple()));

            let (baseline_latest_seq, final_message_id, wait_delivery_ack, registered_notify) = if let Some(remote) = ctx.host {
                let needs_baseline = wait || (notify_on_finish && ctx.caller_id.is_some());
                let baseline = if needs_baseline {
                    Some(fetch_remote_agent_summary(rt, ctx.mesh, remote, &agent_id).await?.latest_seq)
                } else {
                    None
                };
                if let WireMessage::RpcError { message, .. } = ctx
                    .rpc(remote, 30, |request_id| {
                        WireMessage::SendPrompt(Box::new(orbit_protocol::SendPromptRequest {
                            request_id, agent_id: agent_id.clone(), prompt, display_prompt: None, badges: Vec::new(),
                            active_turn_behavior: behavior, message_id: Some(message_id.clone()),
                            caller_agent_id: ctx.caller_id.map(ToOwned::to_owned),
                            caller_host_id: ctx.caller_id.map(|_| rt.host_info.host_id.clone()),
                            caller_title: ctx.caller.map(caller_display_title), notify_on_finish: Some(false),
                            command_invocation: None,
                        }))
                    })
                    .await?
                {
                    anyhow::bail!("remote send_agent_prompt failed: {message}");
                }
                let reg = if notify_on_finish && let Some(cid) = ctx.caller_id {
                    rt.finish_subs
                        .register_with_baseline(
                            cid.to_string(),
                            agent_id.clone(),
                            Some(remote.to_string()),
                            false,
                            baseline,
                            None,
                        )
                        .await?;
                    true
                } else {
                    false
                };
                (baseline, message_id, None, reg)
            } else {
                let target_agent = rt.store.get_agent(&agent_id)?.ok_or_else(|| anyhow::anyhow!("agent `{agent_id}` not found"))?;
                let baseline = Some(local_agent_max_seq(rt, &target_agent));
                let wants_sub = notify_on_finish && ctx.caller_id.is_some_and(|cid| cid != agent_id);
                let (queued_id, ack_rx) = rt
                    .delivery
                    .enqueue(QueuedAgentMessage {
                        recipient_id: agent_id.clone(), message_id,
                        source: ctx.initial_prompt_source(None).unwrap_or(AgentPromptSource {
                            kind: AgentMessageKind::DirectMessage, source_agent_id: None,
                            source_host_id: Some(rt.host_info.host_id.clone()),
                            source_title: None, event: None, permission_context: None,
                        }),
                        body: prompt, active_turn_behavior: behavior, session_mode, unarchive: true,
                    })
                    .await?;
                let (sub_ack, wait_ack) = match (wants_sub, wait) {
                    (true, true) => {
                        let (tx1, rx1) = tokio::sync::oneshot::channel();
                        let (tx2, rx2) = tokio::sync::oneshot::channel();
                        tokio::spawn(async move {
                            if let Ok(res) = ack_rx.await {
                                let _ = tx1.send(res.clone());
                                let _ = tx2.send(res);
                            }
                        });
                        (Some(rx1), Some(rx2))
                    }
                    (true, false) => (Some(ack_rx), None),
                    (false, true) => (None, Some(ack_rx)),
                    (false, false) => (None, None),
                };
                let reg = if wants_sub && let Some(cid) = ctx.caller_id {
                    rt.finish_subs
                        .register_with_baseline(
                            cid.to_string(),
                            agent_id.clone(),
                            None,
                            false,
                            baseline,
                            sub_ack,
                        )
                        .await?;
                    true
                } else {
                    false
                };
                (baseline, queued_id, wait_ack, reg)
            };
            notify_on_finish = registered_notify;

            let mut res = json!({
                "status": "queued", "agent_id": agent_id, "host_id": ctx.host_id(),
                "message_id": final_message_id, "notify_on_finish": notify_on_finish,
            });
            if wait {
                ctx.attach_inline_wait(&agent_id, baseline_latest_seq, wait_delivery_ack, explicit_notify, false, false, args, &mut notify_on_finish, &mut res).await?;
            } else if ctx.host.is_some() || ctx.caller_id != Some(agent_id.as_str()) {
                attach_async_dispatch_next_step(&mut res, notify_on_finish, ctx.caller_id.is_some(), &agent_id, ctx.host, ctx.mesh);
            }
            Ok(res)
        })
        .await,

        "wait_agents" | "wait_subagents" => Box::pin(async move {
            let mut targets: Vec<WaitTargetSpec> = str_list(args, "agent_ids")
                .into_iter()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .map(|agent_id| WaitTargetSpec { agent_id, min_settled_seq: None, delivery_ack: None })
                .collect();
            if targets.is_empty() && let Some(single) = opt_str(args, "agent_id") {
                targets.push(WaitTargetSpec { agent_id: single, min_settled_seq: None, delivery_ack: None });
            }
            let opts = WaitBarrierOptions::from_args(args, true)?;
            await_agents_barrier(rt, ctx.caller_id, ctx.is_side_read_only, ctx.mesh, ctx.host, targets, &opts).await
        })
        .await,

        "get_agent_status" => {
            let agent_id = str_arg(args, "agent_id")?;
            if let Some(remote) = ctx.host {
                let ag = fetch_remote_agent_summary(rt, ctx.mesh, remote, &agent_id).await?;
                let mut res = json!({ "host_id": remote, "agent": ag });
                attach_active_inspection_guidance(
                    rt,
                    ctx.caller_id,
                    ctx.is_side_read_only,
                    Some(remote),
                    ctx.mesh,
                    &agent_id,
                    &ag.status,
                    ag.archived_at.is_some(),
                    ag.has_pending_async_work,
                    &mut res,
                )
                .await;
                return Ok(res);
            }
            let mut ag = rt.store.get_agent(&agent_id)?.ok_or_else(|| anyhow::anyhow!("agent `{agent_id}` not found"))?;
            let pending_perms = rt.orchestrator.list_pending_permissions(Some(&agent_id)).await;
            let last_msg = rt.store.last_assistant_message_text(&agent_id)?;
            let (has_pending_async, waiting_on) = rt.orchestrator.cached_async_work_snapshot(&ag);
            ag.has_pending_async_work = has_pending_async;
            ag.waiting_on = waiting_on;
            let mut res = json!({
                "host_id": rt.host_info.host_id, "agent": ag, "pending_permissions": pending_perms,
                "last_assistant_message": last_msg.map(|s| truncate_chars(&s, 2000)),
            });
            attach_active_inspection_guidance(
                rt,
                ctx.caller_id,
                ctx.is_side_read_only,
                None,
                None,
                &agent_id,
                &ag.status,
                ag.archived_at.is_some(),
                has_pending_async,
                &mut res,
            )
            .await;
            Ok(res)
        }

        "get_agent_activity" => {
            let agent_id = str_arg(args, "agent_id")?;
            let since_seq = opt_u64(args, "since_seq").unwrap_or(0);
            let limit = opt_u64(args, "limit").unwrap_or(40).clamp(1, 200) as usize;
            let events = if let Some(remote) = ctx.host {
                peer_rpc!(
                    plain ctx, remote, 15,
                    |request_id| WireMessage::SubscribeTimeline { request_id, agent_id: agent_id.clone(), since_seq, tail_limit: None }
                        => WireMessage::TimelineCatchup { events, .. } => events,
                    "get_agent_activity"
                )
            } else {
                rt.store.fetch_timeline_since(&agent_id, since_seq, 500)?.0
            };
            let summary: Vec<Value> = events[events.len().saturating_sub(limit)..].iter().map(summarize_timeline_event).collect();
            let mut res = json!({ "agent_id": agent_id, "host_id": ctx.host_id(), "count": summary.len(), "entries": summary });
            if let Some(remote) = ctx.host {
                if !ctx.is_side_read_only
                    && let Ok(ag) = fetch_remote_agent_summary(rt, ctx.mesh, remote, &agent_id).await
                {
                    attach_active_inspection_guidance(
                        rt,
                        ctx.caller_id,
                        ctx.is_side_read_only,
                        Some(remote),
                        ctx.mesh,
                        &agent_id,
                        &ag.status,
                        ag.archived_at.is_some(),
                        ag.has_pending_async_work,
                        &mut res,
                    )
                    .await;
                }
            } else if let Some(ag) = rt.store.get_agent(&agent_id)? {
                let has_pending_async = rt.orchestrator.cached_has_pending_async_work(&ag);
                attach_active_inspection_guidance(
                    rt,
                    ctx.caller_id,
                    ctx.is_side_read_only,
                    None,
                    None,
                    &agent_id,
                    &ag.status,
                    ag.archived_at.is_some(),
                    has_pending_async,
                    &mut res,
                )
                .await;
            }
            Ok(res)
        }

        "list_agents" => {
            let (workspace_id, cwd_filter, parent_filter) = (opt_str(args, "workspace_id"), opt_str(args, "cwd"), opt_str(args, "parent_agent_id"));
            let (include_archived, include_background) = (bool_or(args, "include_archived", false), bool_or(args, "include_background", false));
            let mut agents = if let Some(remote) = ctx.host {
                peer_rpc!(
                    plain ctx, remote, 15,
                    |request_id| WireMessage::ListAgents { request_id, workspace_id, include_archived, include_background, parent_agent_id: parent_filter }
                        => WireMessage::AgentsSnapshot { agents, .. } => agents,
                    "list_agents"
                )
            } else {
                rt.store.list_agents_filtered(workspace_id.as_deref(), include_archived, include_background, parent_filter.as_deref())?
            };
            if let Some(ref c) = cwd_filter { agents.retain(|a| a.cwd == *c); }
            if let Some(sc) = ctx.scope { agents.retain(|a| a.mesh_scope().is_some_and(|m| m.mesh_id == sc.mesh_id)); }
            let mut res = json!({ "host_id": ctx.host_id(), "agents": agents });
            attach_roster_inspection_guidance(
                rt,
                ctx.caller_id,
                ctx.is_side_read_only,
                ctx.host,
                ctx.mesh,
                &agents,
                &mut res,
            )
            .await;
            Ok(res)
        }

        "cancel_agent" => {
            let agent_id = str_arg(args, "agent_id")?;
            if let Some(remote) = ctx.host {
                let _ = ctx.rpc(remote, 15, |request_id| WireMessage::InterruptTurn {
                    request_id, agent_id: agent_id.clone(), preserve_queue: false,
                }).await?;
            } else {
                rt.orchestrator.interrupt_agent(&agent_id).await?;
            }
            Ok(json!({ "ok": true, "agent_id": agent_id }))
        }

        "archive_agent" | "kill_agent" => {
            let (agent_id, is_kill) = (str_arg(args, "agent_id")?, name == "kill_agent");
            if let Some(cid) = ctx.caller_id {
                rt.finish_subs.cancel_for_pair(cid, &agent_id, ctx.host).await;
            }
            if let Some(remote) = ctx.host {
                if is_kill {
                    // Match local `kill_agent` semantics: stop the process and mark `Closed` while
                    // preserving timeline history and parent dispatch linkage (fall back to
                    // `ArchiveAgent` on older remote daemons lacking `KillAgent`).
                    let kill_res = ctx
                        .rpc(remote, 15, |request_id| WireMessage::KillAgent {
                            request_id,
                            agent_id: agent_id.clone(),
                        })
                        .await;
                    let needs_fallback = match &kill_res {
                        Ok(WireMessage::Ack { .. }) => false,
                        Ok(WireMessage::RpcError { .. }) | Err(_) => true,
                        _ => false,
                    };
                    if needs_fallback {
                        let _ = ctx
                            .rpc(remote, 15, |request_id| WireMessage::ArchiveAgent {
                                request_id,
                                agent_id: agent_id.clone(),
                            })
                            .await?;
                    }
                } else {
                    let _ = ctx
                        .rpc(remote, 15, |request_id| WireMessage::ArchiveAgent {
                            request_id,
                            agent_id: agent_id.clone(),
                        })
                        .await?;
                }
            } else {
                rt.finish_subs.cancel_for_caller(&agent_id).await;
                if is_kill { rt.orchestrator.kill_agent(&agent_id).await?; } else { rt.orchestrator.archive_agent(&agent_id).await?; }
            }
            Ok(if is_kill { json!({ "ok": true, "agent_id": agent_id, "killed": true }) }
               else { json!({ "ok": true, "agent_id": agent_id, "archived": true }) })
        }

        "reclaim_conversation" | "harvest_conversation" => {
            let (agent_id, summary_note, append) = (
                str_arg(args, "agent_id")?, opt_str(args, "summary_note"), bool_or(args, "append_to_workspace_board", false),
            );
            if let Some(cid) = ctx.caller_id {
                rt.finish_subs.cancel_for_pair(cid, &agent_id, ctx.host).await;
            }
            if let Some(remote) = ctx.host {
                let (aid, workspace_id, summary) = peer_rpc!(
                    plain ctx, remote, 20,
                    |request_id| WireMessage::HarvestConversation {
                        request_id, agent_id: agent_id.clone(), summary_note, append_to_workspace_board: append,
                    } => WireMessage::ConversationHarvested { agent_id, workspace_id, summary, .. } => (agent_id, workspace_id, summary),
                    "reclaim_conversation"
                );
                return Ok(json!({ "ok": true, "host_id": remote, "agent_id": aid, "workspace_id": workspace_id, "summary": summary, "archived": true }));
            }
            rt.finish_subs.cancel_for_caller(&agent_id).await;
            let actor = ctx.caller.and_then(|c| c.handle.as_deref()).or(Some("router"));
            let (summary, workspace_id) = rt.orchestrator.harvest_conversation(&agent_id, summary_note, append, actor).await?;
            Ok(json!({ "ok": true, "host_id": rt.host_info.host_id, "agent_id": agent_id, "workspace_id": workspace_id, "summary": summary, "archived": true }))
        }

        "update_agent" => {
            let agent_id = str_arg(args, "agent_id")?;
            let (title, model) = (opt_str(args, "title"), opt_str(args, "model"));
            let effort = opt_str(args, "effort").and_then(|s| ReasoningEffort::from_slug(&s));
            let fast_mode = opt_bool(args, "fast_mode");
            let mode = opt_str(args, "mode").map(|r| parse_runtime_session_mode(&r)).transpose()?;
            if let Some(ref requested_mode) = mode {
                ctx.authorize_mode_mutation(&agent_id, requested_mode).await?;
            } else {
                ctx.authorize_ownership(&agent_id, "agent_update_forbidden").await?;
            }
            let mut labels: Option<HashMap<String, String>> = args.get("labels").and_then(|v| serde_json::from_value(v.clone()).ok());
            if let Some(ref mut map) = labels { crate::manager::strip_server_owned_agent_labels(map); }
            if let Some(remote) = ctx.host {
                if let WireMessage::RpcError { message, .. } = ctx
                    .rpc(remote, 15, |request_id| {
                        WireMessage::UpdateAgent(Box::new(orbit_protocol::UpdateAgentRequest {
                            request_id, agent_id: agent_id.clone(), title, model, effort, fast_mode, mode,
                            labels, handle: opt_str(args, "handle"), task_summary: opt_str(args, "task_summary"),
                        }))
                    })
                    .await?
                {
                    anyhow::bail!("remote update_agent failed on `{remote}`: {message}");
                }
                return Ok(json!({ "ok": true, "agent_id": agent_id }));
            }
            let updated = Box::pin(rt.orchestrator.update_agent(
                &agent_id, title, model, effort, fast_mode, mode, labels, opt_str(args, "handle"), opt_str(args, "task_summary"),
            ))
            .await?;
            Ok(json!({ "agent": updated }))
        }

        "set_agent_mode" => {
            let agent_id = str_arg(args, "agent_id")?;
            let mode = parse_runtime_session_mode(&str_arg(args, "mode")?)?;
            ctx.authorize_mode_mutation(&agent_id, &mode).await?;
            if let Some(remote) = ctx.host {
                if let WireMessage::RpcError { message, .. } = ctx
                    .rpc(remote, 15, |request_id| WireMessage::SetSessionMode { request_id, agent_id: agent_id.clone(), mode })
                    .await?
                {
                    anyhow::bail!("remote set_agent_mode failed on `{remote}`: {message}");
                }
            } else {
                Box::pin(rt.orchestrator.set_session_mode(&agent_id, mode)).await?;
            }
            Ok(json!({ "ok": true, "agent_id": agent_id }))
        }

        // ==================== WORKSPACES & SCRIPTS ====================
        "create_workspace" => {
            let source_cwd = opt_str_any(args, &["source_cwd", "path", "cwd"])
                .or_else(|| ctx.host.is_none().then(|| ctx.caller.map(|c| c.cwd.clone())).flatten())
                .ok_or_else(|| anyhow::anyhow!("`source_cwd` is required"))?;
            let branch = opt_str_any(args, &["new_branch", "branch"]);
            let isolation = if opt_str(args, "isolation").as_deref() == Some("worktree") || branch.is_some() || args.get("pr_number").is_some() {
                WorkspaceIsolation::Worktree
            } else {
                WorkspaceIsolation::Local
            };
            let (worktree_mode, base_ref, pr_number, title) = (
                parse_worktree_mode(opt_str(args, "worktree_mode").as_deref()),
                opt_str(args, "base_ref"), opt_u32(args, "pr_number"), opt_str(args, "title"),
            );
            let background = opt_bool(args, "background").unwrap_or_else(|| ctx.caller.is_some_and(|c| c.background));
            let (mission_goal, project_root) = (opt_str_any(args, &["mission_goal", "goal"]), opt_str(args, "project_root"));
            let ws = if let Some(remote) = ctx.host {
                peer_rpc!(
                    plain ctx, remote, 30,
                    |request_id| WireMessage::CreateWorkspace(Box::new(orbit_protocol::CreateWorkspaceRequest {
                        request_id, source_cwd, title, worktree_branch: branch, base_ref, isolation, worktree_mode,
                        pr_number, parent_workspace_id: None, background, idempotency_key: opt_str(args, "idempotency_key"),
                        is_curated: Some(true), mission_goal, project_root,
                    })) => WireMessage::WorkspaceCreated { workspace, .. } => workspace,
                    "create_workspace"
                )
            } else {
                Box::new(
                    rt.orchestrator
                        .create_workspace_v2(CreateWorkspaceSpec {
                            source_cwd, title, worktree_branch: branch, base_ref, isolation, worktree_mode,
                            pr_number, parent_workspace_id: ctx.caller.map(|c| c.workspace_id.clone()),
                            background, project_root, mission_goal, allow_reuse_existing: false, is_curated: true,
                        })
                        .await?,
                )
            };
            Ok(json!({ "host_id": ctx.host_id(), "workspace": ws }))
        }

        "list_workspaces" => {
            let (include_archived, include_background) = (bool_or(args, "include_archived", false), bool_or(args, "include_background", false));
            let workspaces = if let Some(remote) = ctx.host {
                peer_rpc!(
                    plain ctx, remote, 15,
                    |request_id| WireMessage::ListWorkspaces { request_id, include_archived, include_background }
                        => WireMessage::WorkspacesSnapshot { workspaces, .. } => workspaces,
                    "list_workspaces"
                )
            } else {
                rt.store.list_workspaces_filtered(include_archived, include_background)?
            };
            Ok(json!({ "host_id": ctx.host_id(), "workspaces": workspaces }))
        }

        "rename_workspace" => {
            let ws_id = ctx.local_ws_id(args)?;
            Ok(json!({ "workspace": rt.orchestrator.rename_workspace(&ws_id, &str_arg(args, "title")?).await? }))
        }

        "update_workspace_goal" => {
            let ws_id = ctx.ws_id(args)?;
            let (title, goal) = (opt_str(args, "title"), opt_str_any(args, &["mission_goal", "new_goal", "goal"]));
            anyhow::ensure!(title.is_some() || goal.is_some(), "supply `mission_goal` (or `title`) for `update_goal`");
            if let Some(remote) = ctx.host {
                ctx.rpc_ok(remote, 15, |request_id| WireMessage::UpdateWorkspaceGoal {
                    request_id, workspace_id: ws_id.clone(), title, mission_goal: goal.clone(),
                }).await?;
                return Ok(json!({ "ok": true, "host_id": remote, "workspace_id": ws_id, "mission_goal": goal }));
            }
            let ws = rt.orchestrator.update_workspace_goal(&ws_id, title, goal)?;
            Ok(json!({ "ok": true, "host_id": rt.host_info.host_id, "workspace": ws }))
        }

        "reset_workspace_board" => {
            let ws_id = ctx.ws_id(args)?;
            let new_goal = opt_str_any(args, &["new_goal", "mission_goal", "goal"]);
            let keep_notes = opt_str(args, "keep_notes");
            let updated_by = ctx.caller.and_then(|c| c.handle.clone()).or_else(|| opt_str(args, "updated_by")).unwrap_or_else(|| "router".into());
            let board = if let Some(remote) = ctx.host {
                peer_rpc!(
                    plain ctx, remote, 20,
                    |request_id| WireMessage::ResetWorkspaceBoard {
                        request_id, workspace_id: ws_id, new_goal, keep_notes, updated_by: Some(updated_by),
                    } => WireMessage::WorkspaceBoardSnapshot { board, .. } => board,
                    "reset_workspace_board"
                )
            } else {
                rt.orchestrator.reset_workspace_board(&ws_id, new_goal, keep_notes, Some(&updated_by), ctx.caller_id)?
            };
            Ok(json!({ "ok": true, "host_id": ctx.host_id(), "board": board }))
        }

        "resolve_workspace_conflict" => {
            let ws_id = ctx.ws_id(args)?;
            let file_path = opt_str_any(args, &["file_path", "path"]);
            let resolution = opt_str_any(args, &["resolution", "note", "reason"]);
            let resolved_by = ctx
                .caller
                .and_then(|c| c.handle.clone())
                .or_else(|| opt_str(args, "resolved_by"))
                .unwrap_or_else(|| "peer".into());
            if let Some(remote) = ctx.host {
                ctx.rpc_ok(remote, 15, |request_id| WireMessage::ResolveWorkspaceConflict {
                    request_id,
                    workspace_id: ws_id.clone(),
                    file_path: file_path.clone(),
                    resolution: resolution.clone(),
                    resolved_by: Some(resolved_by.clone()),
                })
                .await?;
                return Ok(json!({
                    "ok": true,
                    "host_id": remote,
                    "workspace_id": ws_id,
                    "file_path": file_path,
                    "resolved": true,
                }));
            }
            let event = rt
                .orchestrator
                .resolve_workspace_conflict(
                    &ws_id,
                    file_path.as_deref(),
                    resolution.as_deref(),
                    Some(&resolved_by),
                    ctx.caller_id,
                )
                .await?;
            Ok(json!({
                "ok": true,
                "host_id": rt.host_info.host_id,
                "workspace_id": ws_id,
                "file_path": file_path,
                "resolved": event.is_some(),
                "event": event,
            }))
        }

        "archive_workspace" => {
            let workspace_id = str_arg(args, "workspace_id")?;
            if let Some(remote) = ctx.host {
                let _ = ctx.rpc(remote, 20, |request_id| WireMessage::ArchiveWorkspace {
                    request_id, workspace_id: workspace_id.clone(), keep_agents_unclassified: false,
                }).await?;
            } else {
                rt.orchestrator.archive_workspace(&workspace_id).await?;
            }
            Ok(json!({ "ok": true, "workspace_id": workspace_id, "archived": true }))
        }

        "handoff_worktree" => {
            let (requested_ws_id, requested_agent) = (opt_str(args, "workspace_id"), opt_str(args, "agent_id"));
            let fallback_ws_id = requested_ws_id.clone().or_else(|| ctx.caller.map(|c| c.workspace_id.clone()));
            let resolved_agent_id = if let Some(ref raw_ag) = requested_agent {
                if ctx.host.is_some() {
                    Some(raw_ag.clone())
                } else if let Ok(Some(exact)) = rt.store.get_agent(raw_ag) {
                    Some(exact.agent_id)
                } else if let Some(ref ws_ctx) = fallback_ws_id {
                    Some(rt.orchestrator.resolve_peer_in_workspace(ws_ctx, raw_ag)?
                        .ok_or_else(|| anyhow::anyhow!("peer `{raw_ag}` not found in workspace `{ws_ctx}`"))?.agent_id)
                } else {
                    Some(raw_ag.clone())
                }
            } else if ctx.host.is_none()
                && ctx.caller.is_some_and(|c| c.labels.contains_key("orbit.worktree_source_cwd") && requested_ws_id.as_deref().is_none_or(|ws| ws == c.workspace_id))
            {
                ctx.caller_id.map(ToOwned::to_owned)
            } else {
                None
            };
            let workspace_id = requested_ws_id
                .or_else(|| ctx.host.is_none().then(|| resolved_agent_id.as_deref().and_then(|aid| rt.store.get_agent(aid).ok().flatten()).map(|a| a.workspace_id)).flatten())
                .or_else(|| ctx.caller.map(|c| c.workspace_id.clone()))
                .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required"))?;
            let direction = match opt_str(args, "direction").as_deref().unwrap_or("worktree_to_local").to_ascii_lowercase().as_str() {
                "worktree_to_local" | "to_local" | "to-local" => WorktreeHandoffDirection::WorktreeToLocal,
                "local_to_worktree" | "to_worktree" | "to-worktree" => WorktreeHandoffDirection::LocalToWorktree,
                other => anyhow::bail!("invalid `direction` `{other}` (expected `worktree_to_local` or `local_to_worktree`)"),
            };
            let mode = match opt_str(args, "mode").as_deref().unwrap_or("apply").to_ascii_lowercase().as_str() {
                "apply" => WorktreeHandoffMode::Apply,
                "move" => WorktreeHandoffMode::Move,
                other => anyhow::bail!("invalid `mode` `{other}` (expected `apply` or `move`)"),
            };
            let target_workspace_id = opt_str(args, "target_workspace_id");
            let include_committed = bool_or(args, "include_committed", direction == WorktreeHandoffDirection::WorktreeToLocal);
            let (dry_run, branch, allow_three_way_conflicts) =
                (bool_or(args, "dry_run", false), opt_str(args, "branch"), bool_or(args, "allow_three_way_conflicts", false));
            if dry_run {
                let preview = if let Some(remote) = ctx.host {
                    peer_rpc!(
                        ctx, remote, 30,
                        |request_id| WireMessage::PreviewWorktreeHandoff {
                            request_id, workspace_id, source_agent_id: resolved_agent_id, direction, target_workspace_id, include_committed,
                        } => WireMessage::WorktreeHandoffPreviewResult { preview, .. } => preview,
                        "handoff_worktree preview"
                    )
                } else {
                    Box::new(rt.orchestrator.preview_worktree_handoff_with_agent(
                        &workspace_id, resolved_agent_id.as_deref(), direction, target_workspace_id.as_deref(), include_committed,
                    ).await?)
                };
                return Ok(json!({ "host_id": ctx.host_id(), "dry_run": true, "preview": preview }));
            }
            let outcome = if let Some(remote) = ctx.host {
                peer_rpc!(
                    ctx, remote, 60,
                    |request_id| WireMessage::ExecuteWorktreeHandoff {
                        request_id, workspace_id, source_agent_id: resolved_agent_id, direction, mode,
                        target_workspace_id, include_committed, branch, allow_three_way_conflicts,
                    } => WireMessage::WorktreeHandoffExecuted { outcome, .. } => outcome,
                    "handoff_worktree execute"
                )
            } else {
                Box::new(rt.orchestrator.execute_worktree_handoff(ExecuteWorktreeHandoffSpec {
                    workspace_id, source_agent_id: resolved_agent_id, direction, mode,
                    target_workspace_id, include_committed, branch, allow_three_way_conflicts,
                }).await?)
            };
            Ok(json!({ "host_id": ctx.host_id(), "dry_run": false, "outcome": outcome }))
        }

        "list_workspace_scripts" => {
            let ws_id = ctx.local_ws_id(args)?;
            Ok(json!({ "workspace_id": ws_id, "scripts": rt.orchestrator.list_workspace_scripts(&ws_id).await? }))
        }

        "start_workspace_script" | "stop_workspace_script" => {
            let (ws_id, script) = (str_arg(args, "workspace_id")?, str_arg(args, "script_name")?);
            let info = if name == "start_workspace_script" {
                rt.orchestrator.start_workspace_script(&ws_id, &script).await?
            } else {
                rt.orchestrator.stop_workspace_script(&ws_id, &script).await?
            };
            Ok(json!({ "script": info }))
        }

        // ==================== TERMINALS ====================
        "list_terminals" => {
            let mut terms = rt.orchestrator.list_live_terminals().await;
            if let Some(ref c) = opt_str(args, "cwd") { terms.retain(|t| t.cwd == *c); }
            Ok(json!({ "terminals": terms }))
        }

        "create_terminal" => {
            let cwd = opt_str(args, "cwd").or_else(|| ctx.caller.map(|c| c.cwd.clone())).unwrap_or_else(|| "~".into());
            let term = rt
                .orchestrator
                .create_terminal_with_command(
                    cwd, opt_str(args, "title"), opt_u64(args, "cols").unwrap_or(120) as u16,
                    opt_u64(args, "rows").unwrap_or(36) as u16, opt_str(args, "initial_command"), HashMap::new(),
                )
                .await?;
            Ok(json!({ "terminal": term }))
        }

        "capture_terminal" => {
            let id = str_arg(args, "terminal_id")?;
            Ok(json!({ "terminal_id": id, "text": rt.orchestrator.capture_terminal_text(&id, opt_u32(args, "lines")).await? }))
        }

        "send_terminal_keys" => {
            let id = str_arg(args, "terminal_id")?;
            rt.orchestrator.send_terminal_keys(&id, opt_str(args, "text").as_deref(), &str_list(args, "keys")).await?;
            Ok(json!({ "ok": true, "terminal_id": id }))
        }

        "kill_terminal" => {
            let id = str_arg(args, "terminal_id")?;
            rt.orchestrator.kill_terminal(&id).await?;
            Ok(json!({ "ok": true, "terminal_id": id }))
        }

        // ==================== SCHEDULES & HEARTBEATS ====================
        "create_schedule" => {
            let (sched_name, cron, prompt) = (str_arg(args, "name")?, str_arg(args, "cron")?, str_arg(args, "prompt")?);
            let cfg = ctx.resolve_spawn_config(args, false, None, true).await?;
            let cwd = opt_str(args, "cwd").or_else(|| ctx.caller.map(|c| c.cwd.clone())).ok_or_else(|| anyhow::anyhow!("`cwd` is required"))?;
            let target = ScheduleTarget::NewAgent(ScheduleNewAgentConfig {
                cwd, workspace_id: opt_str(args, "workspace_id"), provider: cfg.provider, acp_agent_id: cfg.acp_agent_id,
                model: cfg.model, effort: cfg.effort,
                fast_mode: cfg.fast_mode.unwrap_or_else(|| cfg.profile.as_ref().is_some_and(|p| p.fast_mode)),
                mode: cfg.mode, mode_exact: true, profile_id: cfg.profile_id, worktree: bool_or(args, "worktree", false),
                base_ref: opt_str(args, "base_ref"), archive_on_finish: true, background: bool_or(args, "background", false),
            });
            let sched = rt.scheduler.create_schedule_scoped(
                sched_name, &cron, opt_str(args, "timezone"), prompt, target, opt_u32(args, "max_runs"),
                opt_rfc3339(args, "expires_at"), ctx.caller_id.map(ToOwned::to_owned), ctx.scope.cloned(),
            )?;
            Ok(json!({ "schedule": sched }))
        }

        "list_schedules" => {
            let mut all = rt.store.list_schedules(bool_or(args, "include_completed", false))?;
            if let Some(sc) = ctx.scope { all.retain(|s| s.mesh_scope.as_ref().is_some_and(|m| m.mesh_id == sc.mesh_id)); }
            Ok(json!({ "schedules": all }))
        }

        "inspect_schedule" | "pause_schedule" | "resume_schedule" | "update_schedule"
        | "schedule_logs" | "run_schedule_once" | "delete_schedule" => {
            let sid = str_arg(args, "schedule_id")?;
            let sched = ensure_schedule_visible_to_caller(rt, ctx.scope, &sid)?;
            match name {
                "inspect_schedule" => Ok(json!({ "schedule": sched, "recent_runs": rt.store.list_schedule_runs(&sid, 20)? })),
                "pause_schedule" => Ok(json!({ "schedule": rt.scheduler.set_schedule_status(&sid, ScheduleStatus::Paused)? })),
                "resume_schedule" => Ok(json!({ "schedule": rt.scheduler.set_schedule_status(&sid, ScheduleStatus::Active)? })),
                "update_schedule" => {
                    let tz = match args.get("timezone") {
                        None => None,
                        Some(Value::String(s)) => Some(s.as_str()),
                        Some(_) => anyhow::bail!("`timezone` must be a string"),
                    };
                    let s = rt.scheduler.update_schedule(
                        &sid, opt_str(args, "name"), opt_str(args, "cron").as_deref(), tz,
                        opt_str(args, "prompt"), opt_u32(args, "max_runs"), opt_rfc3339(args, "expires_at"), None,
                    )?;
                    Ok(json!({ "schedule": s }))
                }
                "schedule_logs" => Ok(json!({ "schedule_id": sid, "runs": rt.store.list_schedule_runs(&sid, opt_u64(args, "limit").unwrap_or(20) as usize)? })),
                "run_schedule_once" => Ok(json!({ "run": rt.scheduler.run_once(&sid).await? })),
                _ => { rt.scheduler.delete_schedule(&sid)?; Ok(json!({ "ok": true, "schedule_id": sid })) }
            }
        }

        "create_heartbeat" => {
            let target_agent = opt_str(args, "agent_id")
                .or_else(|| ctx.caller_id.map(ToOwned::to_owned))
                .ok_or_else(|| anyhow::anyhow!("`create_heartbeat` requires an active caller agent or `agent_id`"))?;
            let hb = rt.scheduler.create_schedule_scoped(
                opt_str(args, "name").unwrap_or_else(|| "Agent Heartbeat".into()),
                &str_arg(args, "cron")?, opt_str(args, "timezone"), str_arg(args, "prompt")?,
                ScheduleTarget::ExistingAgent { agent_id: target_agent },
                opt_u32(args, "max_runs"), opt_rfc3339(args, "expires_at"),
                ctx.caller_id.map(ToOwned::to_owned), ctx.scope.cloned(),
            )?;
            Ok(json!({ "heartbeat": hb }))
        }

        "delete_heartbeat" => {
            let hid = opt_str_any(args, &["heartbeat_id", "schedule_id"]).ok_or_else(|| anyhow::anyhow!("`heartbeat_id` is required"))?;
            ensure_schedule_visible_to_caller(rt, ctx.scope, &hid)?;
            rt.scheduler.delete_schedule(&hid)?;
            Ok(json!({ "ok": true, "heartbeat_id": hid }))
        }

        // ==================== ONE-SHOT CONDITIONAL TIMERS ====================
        "create_timer" => {
            let duration_seconds = opt_u64(args, "duration_seconds").ok_or_else(|| anyhow::anyhow!("`duration_seconds` integer is required"))?;
            let prompt = str_arg(args, "prompt")?;
            let condition = match opt_str(args, "condition") {
                Some(raw) => raw.parse::<orbit_protocol::TimerCondition>().map_err(anyhow::Error::msg)?,
                None => orbit_protocol::TimerCondition::Never,
            };
            let timer = if let Some(remote) = ctx.host {
                let target_agent = opt_str(args, "agent_id").ok_or_else(|| {
                    anyhow::anyhow!("`create_timer` requires an explicit `agent_id` when targeting a remote `host_id`")
                })?;
                peer_rpc!(
                    plain ctx, remote, 15,
                    |request_id| WireMessage::CreateConditionalTimer { request_id, agent_id: target_agent, duration_seconds, prompt, condition }
                        => WireMessage::ConditionalTimerCreated { timer, .. } => timer,
                    "create_timer"
                )
            } else {
                let target_agent = opt_str(args, "agent_id")
                    .or_else(|| ctx.caller_id.map(ToOwned::to_owned))
                    .ok_or_else(|| anyhow::anyhow!("`create_timer` requires an active caller agent or `agent_id`"))?;
                Box::new(rt.conditional_timers.create_timer(&target_agent, duration_seconds, prompt, condition).await?)
            };
            Ok(json!({ "host_id": ctx.host_id(), "timer": timer }))
        }

        "list_timers" => {
            let include_resolved = bool_or(args, "include_resolved", false);
            let timers = if let Some(remote) = ctx.host {
                peer_rpc!(
                    plain ctx, remote, 15,
                    |request_id| WireMessage::ListConditionalTimers { request_id, agent_id: opt_str(args, "agent_id"), include_resolved }
                        => WireMessage::ConditionalTimersSnapshot { timers, .. } => timers,
                    "list_timers"
                )
            } else {
                let target_agent = opt_str(args, "agent_id").or_else(|| ctx.caller_id.map(ToOwned::to_owned));
                rt.conditional_timers.list_timers(target_agent.as_deref(), include_resolved)?
            };
            Ok(json!({ "host_id": ctx.host_id(), "timers": timers }))
        }

        "cancel_timer" => {
            let timer_id = str_arg(args, "timer_id")?;
            let timer = if let Some(remote) = ctx.host {
                peer_rpc!(
                    plain ctx, remote, 15,
                    |request_id| WireMessage::CancelConditionalTimer { request_id, timer_id }
                        => WireMessage::ConditionalTimerUpdated { timer, .. } => timer,
                    "cancel_timer"
                )
            } else {
                Box::new(rt.conditional_timers.cancel_timer(&timer_id).await?)
            };
            Ok(json!({ "host_id": ctx.host_id(), "timer": timer }))
        }

        // ==================== PROFILES & DISCOVERY ====================
        "list_profiles" => {
            if let Some(remote) = ctx.host
                && let WireMessage::ProfilesSnapshot { profiles, .. } =
                    ctx.rpc(remote, 15, |request_id| WireMessage::ListProfiles { request_id }).await?
            {
                return Ok(json!({ "host_id": remote, "profiles": profiles }));
            }
            Ok(json!({ "host_id": rt.host_info.host_id, "profiles": rt.store.list_profiles()? }))
        }

        "list_providers" => {
            let installed = tokio::task::spawn_blocking(orbit_providers::discover_installed_providers).await.unwrap_or_default();
            let list: Vec<Value> = installed
                .into_iter()
                .map(|p| json!({
                    "provider": p.kind, "display_name": p.kind.display_name(), "binary": p.executable_path,
                    "transport": p.protocol_transport, "modes": ["default", "auto", "plan", "accept_edits", "full_access"],
                }))
                .collect();
            Ok(json!({ "host_id": rt.host_info.host_id, "providers": list }))
        }

        "list_models" => {
            let filter_provider = opt_str(args, "provider").and_then(|s| parse_provider_and_model(&s).ok().map(|(p, _)| p));
            let catalogs = if let Some(remote) = ctx.host {
                match ctx.rpc(remote, 20, |request_id| WireMessage::ListProviderModels { request_id, force_refresh: false }).await? {
                    WireMessage::ProviderModelsSnapshot { catalogs, .. } => catalogs,
                    _ => Vec::new(),
                }
            } else {
                rt.get_or_probe_provider_catalogs(false).await
            };
            let filtered: Vec<_> = catalogs.into_iter().filter(|c| filter_provider.is_none_or(|fp| fp == c.provider)).collect();
            Ok(json!({ "host_id": ctx.host_id(), "catalogs": filtered }))
        }

        other => Box::pin(execute_tool_inner_collab(ctx, other, args)).await,
    }
}
