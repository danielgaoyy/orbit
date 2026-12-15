//! Collaborative MCP tool dispatch (permissions, fleet discovery, workspace collaboration,
//! fork, artifacts, LSP).

use std::path::PathBuf;
use std::sync::Arc;

use orbit_protocol::{
    AgentMessageKind, AgentSummary, ArtifactKind, ForkTarget, TimelinePayload, ToolCallDetail,
    WireMessage,
};
use orbit_store::UpsertArtifactInput;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::manager::{AgentOrchestrator, CreateAgentSpec, ForkAgentSpec};
use crate::messaging::{AgentPromptSource, QueuedAgentMessage};

use super::*;

async fn run_orch_blocking<T: Send + 'static>(
    rt: &DaemonRuntime,
    op_name: &str,
    work: impl FnOnce(Arc<AgentOrchestrator>) -> anyhow::Result<T> + Send + 'static,
) -> anyhow::Result<T> {
    let orch = Arc::clone(&rt.orchestrator);
    tokio::task::spawn_blocking(move || work(orch))
        .await
        .map_err(|e| anyhow::anyhow!("{op_name} worker failed: {e}"))?
}

fn resolve_lsp_cwd(ctx: ToolCtx<'_>, args: &Value) -> anyhow::Result<String> {
    opt_str(args, "cwd")
        .or_else(|| {
            ctx.host
                .is_none()
                .then(|| ctx.caller.map(|c| c.cwd.clone()))
                .flatten()
        })
        .ok_or_else(|| {
            anyhow::anyhow!("missing required parameter `cwd` (workspace root directory)")
        })
}

async fn authorize_local_lsp_cwd(rt: &DaemonRuntime, cwd: &str) -> anyhow::Result<PathBuf> {
    let resolved = crate::expand_host_path(cwd);
    crate::authorize_workspace_mutation_cwd(&rt.store, &resolved)
        .await
        .map_err(anyhow::Error::msg)
}

fn parse_pos_u32(args: &Value, key: &str) -> anyhow::Result<u32> {
    opt_u32(args, key)
        .filter(|&v| v >= 1)
        .ok_or_else(|| anyhow::anyhow!("missing or invalid 1-based integer `{key}`"))
}

pub(super) async fn execute_tool_inner_collab(
    ctx: ToolCtx<'_>,
    name: &str,
    args: &Value,
) -> anyhow::Result<Value> {
    let rt = ctx.rt;

    match name {
        "list_pending_permissions" => {
            let agent_filter = opt_str(args, "agent_id");
            if let Some(remote) = ctx.host
                && let WireMessage::PendingPermissionsSnapshot { mut permissions, .. } = ctx
                    .rpc(remote, 15, |request_id| WireMessage::ListPendingPermissions {
                        request_id, agent_id: agent_filter.clone(),
                    })
                    .await?
            {
                if let Some(sc) = ctx.scope {
                    permissions.retain(|p| {
                        rt.store.get_agent(&p.agent_id).ok().flatten().is_none_or(|ag| {
                            ag.mesh_scope().is_none_or(|m| m.mesh_id == sc.mesh_id)
                        })
                    });
                }
                return Ok(json!({ "host_id": remote, "permissions": permissions }));
            }
            let mut perms = rt.orchestrator.list_pending_permissions(agent_filter.as_deref()).await;
            if let Some(sc) = ctx.scope {
                perms.retain(|p| {
                    rt.store.get_agent(&p.agent_id).ok().flatten().is_some_and(|ag| {
                        ag.mesh_scope().is_some_and(|m| m.mesh_id == sc.mesh_id)
                    })
                });
            }
            Ok(json!({ "host_id": rt.host_info.host_id, "permissions": perms }))
        }

        "respond_to_permission" => {
            let agent_id = str_arg(args, "agent_id")?;
            let request_id = opt_str_any(args, &["request_id", "permission_request_id"])
                .ok_or_else(|| anyhow::anyhow!("missing required string argument `request_id`"))?;
            let decision = str_arg(args, "decision")?;
            let decision_reason = opt_str(args, "reason");
            anyhow::ensure!(
                matches!(decision.as_str(), "allow" | "deny"),
                "agent permission resolution only permits `allow` or `deny` (persistent `allow_always` grants require explicit human approval)"
            );
            let caller_is_router = ctx.is_router();
            if let Some(cid) = ctx.caller_id
                && caller_is_router
                && !rt.personal_router.is_authorized_global_router(cid, ctx.host.is_some()).await
            {
                anyhow::bail!(
                    "Personal Router `{cid}` is not authorized to resolve permissions on {}",
                    if ctx.host.is_some() {
                        "remote hosts (enable Personal Router with Global Fleet scope)"
                    } else {
                        "this host (enable Personal Router first)"
                    }
                );
            }
            let mut resolved_pending_info = None;
            if let Some(remote) = ctx.host {
                if let Some(cid) = ctx.caller_id {
                    let agents = ctx.fetch_remote_agents(remote, false, 15).await?;
                    anyhow::ensure!(
                        is_remote_worker_spawned_by_caller(&agents, remote, &agent_id, cid, &rt.host_info.host_id),
                        "caller `{cid}` can only resolve permissions for workers it routed or spawned; escalate unrelated remote session `{agent_id}` to the human"
                    );
                }
                match ctx
                    .rpc(remote, 15, |rid| WireMessage::ListPendingPermissions {
                        request_id: rid, agent_id: Some(agent_id.clone()),
                    })
                    .await?
                {
                    WireMessage::PendingPermissionsSnapshot { permissions, .. } => {
                        if let Some(perm) = permissions.into_iter().find(|p| p.request_id == request_id) {
                            anyhow::ensure!(
                                perm.plan_approval.is_none()
                                    && !perm.human_only
                                    && !perm.guardian_assessment.as_ref().is_some_and(crate::guardian::assessment_requires_human_only),
                                "permission `{request_id}` requires explicit human review and cannot be resolved by an agent"
                            );
                            resolved_pending_info = Some(perm);
                        }
                    }
                    WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
                    _ => {}
                }
            } else if let Some(cid) = ctx.caller_id {
                anyhow::ensure!(
                    is_worker_spawned_by_caller(&rt.store, &rt.host_info.host_id, &agent_id, cid)?,
                    "caller `{cid}` can only resolve permissions for workers it routed or spawned; escalate unrelated session `{agent_id}` to the human"
                );
                resolved_pending_info = rt
                    .orchestrator
                    .list_pending_permissions(Some(&agent_id))
                    .await
                    .into_iter()
                    .find(|p| p.request_id == request_id);
            }
            if ctx.caller_id.is_some() && caller_is_router {
                let assess = resolved_pending_info.as_ref().and_then(|p| p.guardian_assessment.as_ref());
                rt.personal_router
                    .validate_router_permission_decision(&decision, assess)
                    .await
                    .map_err(anyhow::Error::msg)?;
            }
            if let Some(remote) = ctx.host {
                ctx.rpc_ok(remote, 15, |rid| WireMessage::ResolvePermission {
                    request_id: rid, agent_id: agent_id.clone(), permission_request_id: request_id.clone(),
                    decision: decision.clone(), agent_originated: true,
                })
                .await?;
            } else {
                if resolved_pending_info.is_none() {
                    resolved_pending_info = rt.orchestrator.get_pending_permission(&agent_id, &request_id).await;
                }
                rt.orchestrator
                    .resolve_permission_by_agent(&agent_id, request_id.clone(), decision.clone())
                    .await?;
            }
            if caller_is_router {
                let target_host_id = ctx.host_id();
                let agent_title = resolved_pending_info
                    .as_ref()
                    .map(|p| p.agent_title.clone())
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| ctx.host.is_none().then(|| rt.store.get_agent(&agent_id).ok().flatten().map(|a| a.title)).flatten())
                    .unwrap_or_else(|| agent_id.clone());
                let summary = resolved_pending_info
                    .as_ref()
                    .map(|p| crate::guardian::summarize_tool_request(&p.detail, &p.title).1)
                    .unwrap_or_else(|| request_id.clone());
                let assess = resolved_pending_info.as_ref().and_then(|p| p.guardian_assessment.as_ref());
                let details = json!({
                    "request_id": request_id, "agent_title": agent_title, "summary": summary,
                    "risk_level": assess.map(|a| a.risk_level.as_str().to_string()),
                    "classifier_tier": assess.map(|a| a.classifier_tier.clone()).unwrap_or_else(|| "personal_agent".into()),
                    "reason": decision_reason.unwrap_or_else(|| format!("Personal Agent decided `{decision}` during pre-review")),
                });
                let (store, action_log, agent_id_log) = (Arc::clone(&rt.store), decision.clone(), agent_id.clone());
                let _ = tokio::task::spawn_blocking(move || {
                    store.append_audit_event_with_host(
                        orbit_protocol::AUDIT_CATEGORY_PERSONAL_AGENT_DECISION,
                        &action_log, "personal_agent", Some(&target_host_id), Some(&agent_id_log), "applied", &details,
                    )
                })
                .await;
            }
            Ok(json!({ "ok": true, "agent_id": agent_id, "request_id": request_id, "decision": decision }))
        }

        "recommend_permission" => {
            let agent_id = str_arg(args, "agent_id")?;
            let request_id = opt_str_any(args, &["request_id", "permission_request_id"])
                .ok_or_else(|| anyhow::anyhow!("missing required string argument `request_id`"))?;
            let decision = str_arg(args, "decision")?.to_ascii_lowercase();
            anyhow::ensure!(matches!(decision.as_str(), "allow" | "deny"), "recommend_permission only permits `allow` or `deny`");
            let reason = str_arg(args, "reason")?;
            if let Some(cid) = ctx.caller_id {
                if let Some(remote) = ctx.host {
                    anyhow::ensure!(
                        rt.personal_router.is_authorized_global_router(cid, true).await,
                        "caller `{cid}` is not authorized to recommend permissions on remote host `{remote}`"
                    );
                    let agents = ctx.fetch_remote_agents(remote, false, 15).await?;
                    anyhow::ensure!(
                        is_remote_worker_spawned_by_caller(&agents, remote, &agent_id, cid, &rt.host_info.host_id),
                        "Personal Router can only recommend permissions for workers it spawned; unrelated remote session `{agent_id}` is not owned by `{cid}`"
                    );
                } else {
                    anyhow::ensure!(
                        rt.personal_router.is_authorized_global_router(cid, false).await,
                        "only the Personal Agent may recommend permission decisions; caller `{cid}` is not the authorized Personal Agent"
                    );
                    anyhow::ensure!(
                        is_worker_spawned_by_caller(&rt.store, &rt.host_info.host_id, &agent_id, cid)?,
                        "Personal Router can only recommend permissions for workers it spawned (`parent_agent_id == router_id`); unrelated session `{agent_id}` is not owned by `{cid}`"
                    );
                }
            }
            if let Some(remote) = ctx.host {
                ctx.rpc_ok(remote, 15, |rid| WireMessage::RecommendPermission {
                    request_id: rid, agent_id: agent_id.clone(), permission_request_id: request_id.clone(),
                    decision: decision.clone(), reason: reason.clone(),
                })
                .await?;
            } else {
                rt.orchestrator.recommend_permission(&agent_id, &request_id, decision.clone(), reason.clone()).await?;
            }
            Ok(json!({ "ok": true, "agent_id": agent_id, "request_id": request_id, "decision": decision, "reason": reason }))
        }

        "list_hosts" => {
            let mesh_id = rt.connected_hosts.resolve_effective_mesh_id(ctx.scope.map(|s| s.mesh_id.as_str()))?;
            let peers = rt.connected_hosts.try_list_summaries_for_scope(ctx.scope).await?;
            Ok(json!({ "mesh_id": mesh_id, "self": rt.effective_host_info().await, "connected_hosts": peers }))
        }

        "list_projects" => {
            let resolved_host = match opt_str(args, "host_id").as_deref() {
                Some("all" | "*") => Some("all"),
                _ => ctx.host,
            };
            let projects = rt.personal_router.list_fleet_projects_for_scope(ctx.scope, resolved_host).await;
            Ok(json!({ "projects": projects }))
        }

        "inspect_project_context" => {
            let packet = rt.personal_router.inspect_project_context_for_scope(ctx.scope, ctx.host, &str_arg(args, "cwd")?).await?;
            Ok(serde_json::to_value(packet)?)
        }

        "resolve_task_route" => {
            let prompt = opt_str(args, "prompt").unwrap_or_default();
            let role = opt_str_any(args, &["task_type", "role"]).map(|r| orbit_protocol::TaskRole::from_slug_or_custom(&r));
            let cwd = opt_str(args, "cwd").or_else(|| ctx.caller.map(|c| c.cwd.clone()));
            let decision = rt
                .resolve_task_route_for_runtime(
                    &prompt, role, cwd.as_deref(), None, None, None, None,
                    ctx.caller.map(|c| c.provider), ctx.caller.and_then(|c| c.model.as_deref()), None,
                )
                .await;
            Ok(serde_json::to_value(decision)?)
        }

        "get_task_routing_policy" => {
            let WireMessage::TaskRoutingPolicySnapshot { policy, effective_routes, ready_provider_count, distinct_family_count, .. } =
                rt.build_task_routing_snapshot(Uuid::new_v4()).await
            else {
                anyhow::bail!("unexpected task routing snapshot variant");
            };
            Ok(json!({
                "policy": *policy, "effective_routes": effective_routes,
                "ready_provider_count": ready_provider_count, "distinct_family_count": distinct_family_count,
            }))
        }

        // ==================== MISSION WORKSPACE COLLABORATION ====================
        "workspace_peers" => {
            let ws_id = opt_str(args, "workspace_id")
                .or_else(|| ctx.caller.map(|c| c.workspace_id.clone()))
                .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required when called outside an agent session"))?;
            let ws = rt.store.get_workspace(&ws_id)?.ok_or_else(|| anyhow::anyhow!("workspace `{ws_id}` not found"))?;
            let peers: Vec<AgentSummary> = rt
                .store
                .list_agents_filtered(Some(&ws_id), false, false, None)?
                .into_iter()
                .filter(|p| p.is_primary_conversation() || p.labels.contains_key("orbit.workspace_helper") || ctx.caller_id == Some(p.agent_id.as_str()))
                .collect();
            let board = rt.orchestrator.get_workspace_board(&ws_id).ok();
            let events = rt.orchestrator.list_active_workspace_events(&ws_id, 20)?;
            let active_conflicts = orbit_protocol::compute_active_workspace_conflicts(&events, 0, None, false);
            let workspace_edited_files = rt.store.list_workspace_edited_files(&ws_id, 20).unwrap_or_default();
            let caller_cwd = ctx.caller.map(|c| c.cwd.as_str());
            let mut shared_checkout_peers = Vec::new();
            let peer_cards: Vec<Value> = peers
                .iter()
                .map(|p| {
                    let is_self = ctx.caller_id == Some(p.agent_id.as_str());
                    let handle = p.handle.as_deref().unwrap_or("peer");
                    if !is_self && caller_cwd.is_some_and(|cwd| !cwd.is_empty() && cwd == p.cwd) {
                        shared_checkout_peers.push(format!("@{handle}"));
                    }
                    let last_reply = rt.store.last_assistant_message_text(&p.agent_id).ok().flatten().map(|s| truncate_chars(&s, 280));
                    json!({
                        "agent_id": p.agent_id, "handle": handle, "is_self": is_self, "title": p.title,
                        "task_summary": p.task_summary,
                        "provider": p.provider, "model": p.model, "mode": p.mode, "status": p.status, "cwd": p.cwd,
                        "worktree_branch": p.labels.get("orbit.worktree_branch"),
                        "is_worktree_isolated": p.labels.contains_key("orbit.worktree_source_cwd"),
                        "last_summary": last_reply, "updated_at": p.updated_at,
                    })
                })
                .collect();
            let mut res = json!({
                "workspace": ws, "peers": peer_cards, "shared_checkout_peers": shared_checkout_peers,
                "board_revision": board.as_ref().map(|b| b.revision).unwrap_or(0),
                "board_path": board.as_ref().and_then(|b| b.board_path.clone()),
                "workspace_edited_files": workspace_edited_files,
                "active_conflicts": active_conflicts,
                "recent_events": events,
            });
            attach_roster_inspection_guidance(
                rt,
                ctx.caller_id,
                ctx.is_side_read_only,
                None,
                None,
                &peers,
                &mut res,
            )
            .await;
            Ok(res)
        }

        "message_peer" => {
            let ws_id = ctx.local_ws_id(args)?;
            let handle_raw = str_arg(args, "handle")?;
            let prompt = opt_str_any(args, &["message", "prompt"]).ok_or_else(|| anyhow::anyhow!("missing required parameter `message`"))?;
            let behavior = parse_turn_behavior(opt_str(args, "active_turn_behavior").as_deref());
            let notify_on_finish = bool_or(args, "notify_on_finish", false);
            let clean_target = handle_raw.trim().trim_start_matches('@');
            let targets: Vec<AgentSummary> = if clean_target.eq_ignore_ascii_case("all") {
                rt.store
                    .list_agents_filtered(Some(&ws_id), false, false, None)?
                    .into_iter()
                    .filter(|a| ctx.caller_id != Some(a.agent_id.as_str()) && (a.is_primary_conversation() || a.labels.contains_key("orbit.workspace_helper")))
                    .collect()
            } else {
                vec![rt.orchestrator.resolve_peer_in_workspace(&ws_id, clean_target)?.ok_or_else(|| {
                    anyhow::anyhow!("peer `@{clean_target}` not found in workspace `{ws_id}` (call `workspace_peers` to see available handles)")
                })?]
            };
            anyhow::ensure!(!targets.is_empty(), "no sibling peers available in workspace `{ws_id}`");

            let sender_handle = ctx.caller.and_then(|c| c.handle.clone()).unwrap_or_else(|| "peer".into());
            let sender_source_title = ctx
                .caller
                .map(|c| if c.is_personal_router() { c.title.clone() } else { format!("@{sender_handle}") })
                .unwrap_or_else(|| format!("@{sender_handle}"));
            let mut delivered = Vec::new();
            let mut any_subscribed = false;
            for peer in targets {
                let baseline = Some(local_agent_max_seq(rt, &peer));
                let qmsg = QueuedAgentMessage {
                    recipient_id: peer.agent_id.clone(),
                    message_id: format!("pm_{}", Uuid::new_v4().simple()),
                    source: AgentPromptSource {
                        kind: AgentMessageKind::DirectMessage,
                        source_agent_id: ctx.caller_id.map(ToOwned::to_owned),
                        source_host_id: Some(rt.host_info.host_id.clone()),
                        source_title: Some(sender_source_title.clone()),
                        event: Some("peer_message".into()),
                        permission_context: None,
                    },
                    body: prompt.clone(), active_turn_behavior: behavior, session_mode: None, unarchive: true,
                };
                let (mid, ack_rx) = rt.delivery.enqueue(qmsg).await?;
                if notify_on_finish
                    && let Some(cid) = ctx.caller_id
                    && cid != peer.agent_id
                    && rt
                        .finish_subs
                        .register_with_baseline(
                            cid.to_string(),
                            peer.agent_id.clone(),
                            None,
                            false,
                            baseline,
                            Some(ack_rx),
                        )
                        .await
                        .is_ok()
                {
                    any_subscribed = true;
                }
                let peer_h = peer.handle.clone().unwrap_or_else(|| "peer".into());
                if let Ok(ws_ev) = rt.store.append_workspace_event(
                    &ws_id, ctx.caller_id, Some(&sender_handle), orbit_protocol::WorkspaceEventKind::PeerMessage,
                    &format!("@{sender_handle} -> @{peer_h}: {}", truncate_chars(&prompt, 120)), None,
                ) {
                    let _ = rt.orchestrator.broadcast_tx.send(crate::manager::DaemonBroadcast::WorkspaceEventRecorded(ws_ev));
                }
                let mut entry = json!({ "agent_id": peer.agent_id, "handle": peer_h, "message_id": mid });
                if !clean_target.eq_ignore_ascii_case("all") && !clean_target.eq_ignore_ascii_case(&peer_h) && clean_target != peer.agent_id {
                    entry["resolved_via_alias"] = json!(true);
                }
                delivered.push(entry);
            }
            let mut res = json!({ "ok": true, "workspace_id": ws_id, "delivered": delivered, "notify_on_finish": any_subscribed });
            if any_subscribed {
                attach_next_step(&mut res, ASYNC_MULTI_DISPATCH_NEXT_STEP);
            }
            Ok(res)
        }

        "read_peer_context" => {
            let ws_id = ctx.local_ws_id(args)?;
            let handle_raw = str_arg(args, "handle")?;
            let limit = opt_u64(args, "limit").unwrap_or(20).clamp(1, 100) as usize;
            let peer = rt.orchestrator.resolve_peer_in_workspace(&ws_id, &handle_raw)?
                .ok_or_else(|| anyhow::anyhow!("peer `{handle_raw}` not found in workspace `{ws_id}`"))?;
            let (events, _) = rt.store.fetch_timeline_since(&peer.agent_id, 0, 500)?;
            let mut edited_files = Vec::new();
            for ev in &events {
                if let TimelinePayload::ToolCall { detail: ToolCallDetail::FileEdit { path, .. }, .. } = &ev.payload
                    && !edited_files.contains(path)
                {
                    edited_files.push(path.clone());
                }
            }
            let entries: Vec<Value> = events[events.len().saturating_sub(limit)..].iter().map(summarize_timeline_event).collect();
            let last_summary = rt.store.last_assistant_message_text(&peer.agent_id)?.map(|s| truncate_chars(&s, 2000));
            let has_pending_async = rt.orchestrator.cached_has_pending_async_work(&peer);
            let mut res = json!({
                "workspace_id": ws_id, "agent_id": peer.agent_id, "handle": peer.handle.as_deref().unwrap_or("peer"),
                "title": peer.title, "task_summary": peer.task_summary,
                "provider": peer.provider, "cwd": peer.cwd, "status": peer.status,
                "edited_files": edited_files, "last_summary": last_summary, "recent_entries": entries,
            });
            attach_active_inspection_guidance(
                rt,
                ctx.caller_id,
                ctx.is_side_read_only,
                None,
                None,
                &peer.agent_id,
                &peer.status,
                peer.archived_at.is_some(),
                has_pending_async,
                &mut res,
            )
            .await;
            Ok(res)
        }

        "workspace_board_read" => {
            let ws_id = ctx.local_ws_id(args)?;
            Ok(json!({ "board": rt.orchestrator.get_workspace_board(&ws_id)? }))
        }

        "workspace_board_update" => {
            let ws_id = ctx.local_ws_id(args)?;
            let content = str_arg(args, "content")?;
            let expected_revision = match args.get("expected_revision") {
                None | Some(Value::Null) => None,
                Some(v) => Some(v.as_u64().ok_or_else(|| anyhow::anyhow!("`expected_revision` must be an integer"))?),
            };
            let updated_by = ctx.caller.and_then(|c| c.handle.clone()).or_else(|| opt_str(args, "updated_by")).unwrap_or_else(|| "peer".into());
            match rt.orchestrator.update_workspace_board_cas(
                &ws_id, &content, opt_str(args, "section").as_deref(), expected_revision, Some(&updated_by), ctx.caller_id,
            )? {
                Ok(board) => Ok(json!({ "board": board })),
                Err(current_board) => Err(anyhow::Error::new(BoardCasConflictError {
                    expected: expected_revision.unwrap_or(0), current_board,
                })),
            }
        }

        "spawn_workspace_peer" => Box::pin(async move {
            let ws_id = ctx.local_ws_id(args)?;
            let creates_primary = ctx.caller_id.is_none() || ctx.is_router();
            if !creates_primary {
                ctx.enforce_subagent_depth_limit().await?;
            }
            let max_duration_secs = opt_u64(args, "max_duration_secs")
                .filter(|&v| v > 0)
                .map(|v| v.clamp(10, 14_400));
            let ws = rt.store.get_workspace(&ws_id)?.ok_or_else(|| anyhow::anyhow!("workspace `{ws_id}` not found"))?;
            let cfg = ctx.resolve_spawn_config(args, false, Some(Some(&ws.cwd)), true).await?;
            let initial_prompt = opt_str_any(args, &["initial_prompt", "prompt"]).unwrap_or_default();
            let has_initial_prompt = !initial_prompt.trim().is_empty();
            let (wait, explicit_notify, mut notify_on_finish) = resolve_wait_notify(args, ctx.caller_id);
            let cwd = opt_str(args, "cwd").or_else(|| ws.source_cwd.clone()).unwrap_or_else(|| ws.cwd.clone());
            let peer_labels = ctx.spawn_labels(creates_primary, true, cfg.task_route_decision.as_ref());
            let peer = Box::pin(rt.orchestrator.create_and_start_agent_with_labels(
                CreateAgentSpec {
                    cwd, extra_dirs: Vec::new(), title: opt_str(args, "title"), provider: cfg.provider,
                    model: cfg.model, effort: cfg.effort, fast_mode: cfg.fast_mode, mode: cfg.mode,
                    profile_mode_resolution: crate::manager::ProfileModeResolution::Exact,
                    initial_prompt, initial_display_prompt: None, initial_badges: Vec::new(),
                    worktree: bool_or(args, "worktree", false), workspace_id: Some(ws_id.clone()),
                    parent_agent_id: (!creates_primary).then(|| ctx.caller_id.map(ToOwned::to_owned)).flatten(),
                    parent_host_id: None, initial_prompt_source: ctx.initial_prompt_source(Some("initial_prompt")),
                    initial_prompt_from_human: false, profile_id: cfg.profile_id, background: false, auto_archive: false,
                    base_ref: opt_str(args, "base_ref"), worktree_mode: parse_worktree_mode(opt_str(args, "worktree_mode").as_deref()),
                    branch: opt_str(args, "branch"), pr_number: None, handle: opt_str(args, "handle"),
                    auto_cluster: Some(false), acp_agent_id: cfg.acp_agent_id, mesh_scope: ctx.scope.cloned(),
                    max_duration_secs,
                },
                peer_labels,
            ))
            .await?;
            notify_on_finish = if has_initial_prompt
                && notify_on_finish
                && let Some(cid) = ctx.caller_id
            {
                rt.finish_subs
                    .register_with_baseline(
                        cid.to_string(),
                        peer.agent_id.clone(),
                        None,
                        false,
                        Some(0),
                        None,
                    )
                    .await
                    .is_ok()
            } else {
                false
            };
            let mut res = json!({
                "ok": true, "workspace_id": ws_id, "agent_id": peer.agent_id,
                "handle": peer.handle, "cwd": peer.cwd, "agent": peer, "notify_on_finish": notify_on_finish,
            });
            if wait {
                let local_ctx = ToolCtx { mesh: None, host: None, ..ctx };
                local_ctx.attach_inline_wait(&peer.agent_id, has_initial_prompt.then_some(0), None, explicit_notify, false, false, args, &mut notify_on_finish, &mut res).await?;
            } else if notify_on_finish || has_initial_prompt {
                attach_async_dispatch_next_step(&mut res, notify_on_finish, ctx.caller_id.is_some(), &peer.agent_id, None, None);
            }
            Ok(res)
        })
        .await,

        "fork_agent" => {
            let source_agent_id = opt_str_any(args, &["source_agent_id", "agent_id"])
                .or_else(|| ctx.caller_id.map(ToOwned::to_owned))
                .ok_or_else(|| anyhow::anyhow!("missing required string argument `source_agent_id`"))?;
            let up_to_seq = opt_u64(args, "up_to_seq");
            let (worktree, branch, base_ref) = (bool_or(args, "worktree", false), opt_str(args, "branch"), opt_str(args, "base_ref"));
            let target = if worktree || branch.is_some() || base_ref.is_some() {
                ForkTarget::NewWorktree { branch, base_ref }
            } else {
                ForkTarget::SameDirectory
            };
            let (title, initial_prompt, notify_on_finish) = (
                opt_str(args, "title"), opt_str_any(args, &["initial_prompt", "prompt"]), bool_or(args, "notify_on_finish", false),
            );
            let has_initial_prompt = initial_prompt
                .as_deref()
                .is_some_and(|p| !p.trim().is_empty());
            let caller_is_router = ctx.is_router();
            let fork_as_subagent = ctx.caller_id.is_some() && !caller_is_router;
            if let Some(cid) = ctx.caller_id {
                let account_default = rt.orch_config.read().await.default_session_mode.clone();
                let caller_ceiling = resolve_caller_authority_ceiling(Some(cid), ctx.caller, account_default)?;
                let src_mode = if let Some(remote) = ctx.host {
                    let remote_agents = ctx.fetch_remote_agents(remote, true, 15).await?;
                    if !caller_is_router
                        && !is_remote_worker_spawned_by_caller(&remote_agents, remote, &source_agent_id, cid, &rt.host_info.host_id)
                    {
                        anyhow::bail!("fork_forbidden: caller `{cid}` cannot fork unrelated remote agent `{source_agent_id}`");
                    }
                    remote_agents.into_iter().find(|a| a.agent_id == source_agent_id).map(|a| a.mode)
                } else {
                    let src = rt.store.get_agent(&source_agent_id)?
                        .ok_or_else(|| anyhow::anyhow!("source agent `{source_agent_id}` not found"))?;
                    if !caller_is_router && source_agent_id != cid
                        && !is_worker_spawned_by_caller(&rt.store, &rt.host_info.host_id, &source_agent_id, cid)?
                    {
                        anyhow::bail!("fork_forbidden: caller `{cid}` can only fork itself or workers it spawned; cannot fork unrelated agent `{source_agent_id}`");
                    }
                    Some(src.mode)
                };
                if let (Some(src_mode), Some(ceiling)) = (src_mode, caller_ceiling)
                    && !crate::workflows::session_mode_ceiling_allows(&ceiling, &src_mode)
                {
                    anyhow::bail!("mode_escalation_denied: caller mode `{ceiling:?}` cannot fork source `{source_agent_id}` with wider mode `{src_mode:?}`");
                }
            }

            let (agent, workspace) = if let Some(remote) = ctx.host {
                let (mut ag, ws) = peer_rpc!(
                    ctx, remote, 30,
                    |request_id| WireMessage::ForkAgent(Box::new(orbit_protocol::ForkAgentRequest {
                        request_id, source_agent_id, up_to_seq, target, title, initial_prompt,
                        parent_agent_id: fork_as_subagent.then(|| ctx.caller_id.map(ToOwned::to_owned)).flatten(),
                        parent_host_id: fork_as_subagent.then(|| rt.host_info.host_id.clone()),
                    })) => WireMessage::AgentForked { agent, workspace, .. } => (*agent, workspace.map(|w| *w)),
                    "fork_agent"
                );
                if fork_as_subagent {
                    let mut sub_labels = ag.labels.clone();
                    sub_labels.insert(orbit_protocol::LABEL_SESSION_TIER.into(), orbit_protocol::SESSION_TIER_SUBAGENT.into());
                    sub_labels.insert("orbit.workspace_helper".into(), "1".into());
                    ctx.update_remote_labels(remote, ag.agent_id.clone(), sub_labels.clone()).await;
                    ag.labels = sub_labels;
                }
                (ag, ws)
            } else {
                let outcome = Box::pin(rt.orchestrator.fork_agent_with_parent(
                    ForkAgentSpec { source_agent_id, up_to_seq, target, title, initial_prompt, initial_prompt_from_human: false },
                    fork_as_subagent.then(|| ctx.caller_id.map(ToOwned::to_owned)).flatten(),
                    None,
                ))
                .await?;
                (outcome.agent, outcome.workspace)
            };
            let subscribed = if has_initial_prompt
                && notify_on_finish
                && ctx.host.is_none()
                && let Some(cid) = ctx.caller_id
            {
                let baseline = Some(agent.latest_seq.saturating_sub(1));
                rt.finish_subs
                    .register_with_baseline(
                        cid.to_string(),
                        agent.agent_id.clone(),
                        None,
                        false,
                        baseline,
                        None,
                    )
                    .await
                    .is_ok()
            } else {
                false
            };
            let mut res = json!({
                "ok": true, "agent_id": agent.agent_id, "handle": agent.handle, "workspace_id": agent.workspace_id,
                "cwd": agent.cwd, "worktree_branch": agent.labels.get("orbit.worktree_branch"),
                "forked_from_agent_id": agent.forked_from_agent_id, "forked_at_seq": agent.forked_at_seq,
                "agent": agent, "workspace": workspace, "notify_on_finish": subscribed,
            });
            if subscribed || has_initial_prompt {
                attach_async_dispatch_next_step(&mut res, subscribed, ctx.caller_id.is_some(), &agent.agent_id, ctx.host, ctx.mesh);
            }
            Ok(res)
        }

        "move_agent_to_workspace" => {
            let agent_id = opt_str(args, "agent_id")
                .or_else(|| ctx.caller_id.map(ToOwned::to_owned))
                .ok_or_else(|| anyhow::anyhow!("`agent_id` is required"))?;
            let updated = rt
                .orchestrator
                .move_agent_to_workspace(&agent_id, opt_str(args, "target_workspace_id"), opt_str(args, "new_workspace_title"))
                .await?;
            Ok(json!({ "ok": true, "agent": updated }))
        }

        // ==================== ARTIFACTS & SEP-1865 MCP APPS ====================
        "publish_artifact" => {
            let title = str_arg(args, "title")?;
            let kind_raw = str_arg(args, "kind")?;
            let kind = ArtifactKind::from_slug(&kind_raw).ok_or_else(|| {
                anyhow::anyhow!("unsupported artifact kind `{kind_raw}` (expected: markdown, html, code, svg, mermaid, mcp_app)")
            })?;
            let content = args.get("content").and_then(Value::as_str)
                .ok_or_else(|| anyhow::anyhow!("missing required parameter `content`"))?.to_string();
            let (artifact_id, language, mime_type, resource_uri, summary_note) = (
                opt_str(args, "artifact_id"), opt_str(args, "language"), opt_str(args, "mime_type"),
                opt_str(args, "resource_uri"), opt_str(args, "summary_note"),
            );
            let agent_id = opt_str(args, "agent_id")
                .or_else(|| ctx.host.is_none().then(|| ctx.caller_id.map(ToOwned::to_owned)).flatten());
            let artifact = if let Some(remote) = ctx.host {
                let workspace_id = opt_str(args, "workspace_id")
                    .ok_or_else(|| anyhow::anyhow!("remote `publish_artifact` requires `workspace_id` on host `{remote}`"))?;
                peer_rpc!(
                    ctx, remote, 20,
                    |request_id| WireMessage::UpsertArtifact(Box::new(orbit_protocol::UpsertArtifactRequest {
                        request_id, artifact_id, workspace_id, agent_id, title, kind, language,
                        mime_type, resource_uri, mcp_server_name: None, content, summary_note,
                    })) => WireMessage::ArtifactUpdated { artifact, .. } => artifact,
                    "publish_artifact"
                )
            } else {
                let workspace_id = opt_str(args, "workspace_id")
                    .or_else(|| ctx.caller.map(|c| c.workspace_id.clone()))
                    .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required when called outside an agent session"))?;
                Box::new(
                    run_orch_blocking(rt, "publish_artifact", move |orch| {
                        orch.upsert_artifact(UpsertArtifactInput {
                            artifact_id, workspace_id, agent_id, title, kind, language,
                            mime_type, resource_uri, mcp_server_name: None, content, summary_note,
                        })
                    })
                    .await?,
                )
            };
            Ok(json!({ "host_id": ctx.host_id(), "artifact": artifact }))
        }

        "list_artifacts" => {
            let (workspace_id, agent_id) = (opt_str(args, "workspace_id"), opt_str(args, "agent_id"));
            let artifacts = if let Some(remote) = ctx.host {
                peer_rpc!(
                    ctx, remote, 15,
                    |request_id| WireMessage::ListArtifacts { request_id, workspace_id, agent_id }
                        => WireMessage::ArtifactsSnapshot { artifacts, .. } => artifacts,
                    "list_artifacts"
                )
            } else {
                run_orch_blocking(rt, "list_artifacts", move |orch| orch.list_artifacts(workspace_id.as_deref(), agent_id.as_deref())).await?
            };
            Ok(json!({ "host_id": ctx.host_id(), "artifacts": artifacts }))
        }

        "read_artifact" => {
            let artifact_id = str_arg(args, "artifact_id")?;
            let version = match args.get("version") {
                None | Some(Value::Null) => None,
                Some(v) => {
                    let raw = v.as_u64().ok_or_else(|| anyhow::anyhow!("`version` must be a positive integer"))?;
                    anyhow::ensure!(raw > 0, "`version` must be >= 1");
                    Some(u32::try_from(raw).map_err(|_| anyhow::anyhow!("`version` exceeds u32 range"))?)
                }
            };
            let artifact = if let Some(remote) = ctx.host {
                peer_rpc!(
                    ctx, remote, 15,
                    |request_id| WireMessage::GetArtifact { request_id, artifact_id: artifact_id.clone(), version }
                        => WireMessage::ArtifactContent { artifact, .. } => artifact,
                    "read_artifact"
                )
            } else {
                let aid = artifact_id.clone();
                Box::new(
                    run_orch_blocking(rt, "read_artifact", move |orch| orch.get_artifact(&aid, version))
                        .await?
                        .ok_or_else(|| anyhow::anyhow!("artifact `{artifact_id}` not found"))?,
                )
            };
            Ok(json!({ "host_id": ctx.host_id(), "artifact": artifact }))
        }

        "delete_artifact" => {
            let artifact_id = str_arg(args, "artifact_id")?;
            let deleted = if let Some(remote) = ctx.host {
                peer_rpc!(
                    ctx, remote, 15,
                    |request_id| WireMessage::DeleteArtifact { request_id, artifact_id: artifact_id.clone() }
                        => WireMessage::ArtifactDeleted { .. } => true,
                    "delete_artifact"
                )
            } else {
                let aid = artifact_id.clone();
                run_orch_blocking(rt, "delete_artifact", move |orch| orch.delete_artifact(&aid)).await?
            };
            Ok(json!({ "ok": true, "deleted": deleted, "artifact_id": artifact_id, "host_id": ctx.host_id() }))
        }

        // ==================== LSP INTELLIGENCE ====================
        "lsp_diagnostics" => {
            let (path, cwd) = (opt_str(args, "path"), resolve_lsp_cwd(ctx, args)?);
            let diagnostics = if let Some(remote) = ctx.host {
                peer_rpc!(
                    ctx, remote, 20,
                    |request_id| WireMessage::LspGetDiagnostics { request_id, cwd: cwd.clone(), path: path.clone() }
                        => WireMessage::LspDiagnosticsResponse { diagnostics, .. } => diagnostics,
                    "lsp_diagnostics"
                )
            } else {
                let auth_cwd = authorize_local_lsp_cwd(rt, &cwd).await?;
                rt.lsp.get_diagnostics(&auth_cwd, path.as_deref()).await.map_err(anyhow::Error::msg)?
            };
            Ok(json!({ "host_id": ctx.host_id(), "cwd": cwd, "path": path, "count": diagnostics.len(), "diagnostics": diagnostics }))
        }

        "lsp_symbols" => {
            let (query, path) = (opt_str(args, "query").unwrap_or_default(), opt_str(args, "path"));
            let limit = opt_u32(args, "limit").unwrap_or(50).clamp(1, 200);
            let cwd = resolve_lsp_cwd(ctx, args)?;
            let symbols = if let Some(remote) = ctx.host {
                peer_rpc!(
                    ctx, remote, 20,
                    |request_id| WireMessage::LspQuerySymbols { request_id, cwd: cwd.clone(), query: query.clone(), path: path.clone(), limit }
                        => WireMessage::LspSymbolsResponse { symbols, .. } => symbols,
                    "lsp_symbols"
                )
            } else {
                let auth_cwd = authorize_local_lsp_cwd(rt, &cwd).await?;
                rt.lsp.query_symbols(&auth_cwd, &query, path.as_deref(), limit).await.map_err(anyhow::Error::msg)?
            };
            Ok(json!({ "host_id": ctx.host_id(), "cwd": cwd, "query": query, "path": path, "count": symbols.len(), "symbols": symbols }))
        }

        "lsp_goto_definition" => {
            let (path, line, col, cwd) = (
                str_arg(args, "path")?, parse_pos_u32(args, "line")?,
                parse_pos_u32(args, "col")?, resolve_lsp_cwd(ctx, args)?,
            );
            let locations = if let Some(remote) = ctx.host {
                peer_rpc!(
                    ctx, remote, 20,
                    |request_id| WireMessage::LspGotoDefinition { request_id, cwd: cwd.clone(), path: path.clone(), line, col }
                        => WireMessage::LspLocationsResponse { locations, .. } => locations,
                    "lsp_goto_definition"
                )
            } else {
                let auth_cwd = authorize_local_lsp_cwd(rt, &cwd).await?;
                rt.lsp.goto_definition(&auth_cwd, &path, line, col).await.map_err(anyhow::Error::msg)?
            };
            Ok(json!({ "host_id": ctx.host_id(), "cwd": cwd, "path": path, "line": line, "col": col, "locations": locations }))
        }

        other => Box::pin(execute_tool_inner_ops(ctx, other, args)).await,
    }
}
