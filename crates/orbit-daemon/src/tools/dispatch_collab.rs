//! Collaborative MCP tool dispatch (worktree handoff, artifacts, LSP, terminals, workspace ops).

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use orbit_protocol::{
    AgentMessageKind, ArtifactKind, ForkTarget, MeshScope, ProviderKind, ReasoningEffort,
    TimelinePayload, ToolCallDetail, WireMessage,
};
use orbit_store::UpsertArtifactInput;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::manager::{CreateAgentSpec, ForkAgentSpec};
use crate::messaging::{AgentPromptSource, QueuedAgentMessage};

use super::*;

#[allow(clippy::too_many_arguments)]
pub(super) async fn execute_tool_inner_collab(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    caller: Option<orbit_protocol::AgentSummary>,
    caller_scope: Option<MeshScope>,
    target_mesh_id: Option<String>,
    target_host: Option<String>,
    name: &str,
    args: &Value,
) -> anyhow::Result<Value> {
    match name {
        "list_pending_permissions" => {
            let agent_filter = opt_str(args, "agent_id");
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::ListPendingPermissions {
                        request_id: req_id,
                        agent_id: agent_filter.clone(),
                    },
                    Duration::from_secs(15),
                )
                .await?;
                if let WireMessage::PendingPermissionsSnapshot {
                    mut permissions, ..
                } = resp
                {
                    if let Some(ref sc) = caller_scope {
                        permissions.retain(|p| {
                            rt.store
                                .get_agent(&p.agent_id)
                                .ok()
                                .flatten()
                                .is_none_or(|ag| {
                                    ag.mesh_scope().is_none_or(|m| m.mesh_id == sc.mesh_id)
                                })
                        });
                    }
                    return Ok(json!({ "host_id": remote_host_id, "permissions": permissions }));
                }
            }
            let mut perms = rt
                .orchestrator
                .list_pending_permissions(agent_filter.as_deref())
                .await;
            if let Some(ref sc) = caller_scope {
                perms.retain(|p| {
                    rt.store
                        .get_agent(&p.agent_id)
                        .ok()
                        .flatten()
                        .is_some_and(|ag| ag.mesh_scope().is_some_and(|m| m.mesh_id == sc.mesh_id))
                });
            }
            Ok(json!({ "host_id": rt.host_info.host_id, "permissions": perms }))
        }

        "respond_to_permission" => {
            let agent_id = str_arg(args, "agent_id")?;
            let request_id = opt_str(args, "request_id")
                .or_else(|| opt_str(args, "permission_request_id"))
                .ok_or_else(|| anyhow::anyhow!("missing required string argument `request_id`"))?;
            let decision = str_arg(args, "decision")?;
            let decision_reason = opt_str(args, "reason");
            if !matches!(decision.as_str(), "allow" | "deny") {
                anyhow::bail!(
                    "agent permission resolution only permits `allow` or `deny` (persistent `allow_always` grants require explicit human approval)"
                );
            }
            let caller_is_router = caller.as_ref().is_some_and(|c| c.is_personal_router());
            if let Some(cid) = caller_agent_id
                && caller_is_router
                && !rt
                    .personal_router
                    .is_authorized_global_router(cid, target_host.is_some())
                    .await
            {
                anyhow::bail!(
                    "Personal Router `{cid}` is not authorized to resolve permissions on {}",
                    if target_host.is_some() {
                        "remote hosts (enable Personal Router with Global Fleet scope)"
                    } else {
                        "this host (enable Personal Router first)"
                    }
                );
            }
            let mut resolved_pending_info: Option<orbit_protocol::PendingPermissionSummary> = None;
            if let Some(ref remote_host_id) = target_host {
                // Unconditionally verify worker ownership on the remote host for EVERY agent caller
                // (PersonalRouter OR regular parent agent) before resolving or validating.
                if let Some(cid) = caller_agent_id {
                    let agents_req_id = Uuid::new_v4();
                    let agents_resp = send_scoped_peer_rpc(
                        rt,
                        target_mesh_id.as_deref(),
                        remote_host_id,
                        agents_req_id,
                        WireMessage::ListAgents {
                            request_id: agents_req_id,
                            workspace_id: None,
                            parent_agent_id: None,
                            include_background: true,
                            include_archived: false,
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
                    let owns_remote = match agents_resp {
                        WireMessage::AgentsSnapshot { agents, .. } => {
                            is_remote_worker_spawned_by_caller(
                                &agents,
                                remote_host_id,
                                &agent_id,
                                cid,
                                &rt.host_info.host_id,
                            )
                        }
                        WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
                        _ => false,
                    };
                    if !owns_remote {
                        anyhow::bail!(
                            "caller `{cid}` can only resolve permissions for workers it routed or spawned; escalate unrelated remote session `{agent_id}` to the human"
                        );
                    }
                }
                // Fetch remote pending permission metadata BEFORE Guardian ceiling validation so
                // Tier-2 remote `allow` decisions receive the real Guardian risk assessment and
                // agents/routers can never resolve human-only / plan approval gates.
                let list_req_id = Uuid::new_v4();
                let list_resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    list_req_id,
                    WireMessage::ListPendingPermissions {
                        request_id: list_req_id,
                        agent_id: Some(agent_id.clone()),
                    },
                    Duration::from_secs(15),
                )
                .await?;
                match list_resp {
                    WireMessage::PendingPermissionsSnapshot { permissions, .. } => {
                        if let Some(matched_perm) =
                            permissions.into_iter().find(|p| p.request_id == request_id)
                        {
                            if matched_perm.plan_approval.is_some()
                                || matched_perm.human_only
                                || matched_perm
                                    .guardian_assessment
                                    .as_ref()
                                    .is_some_and(crate::guardian::assessment_requires_human_only)
                            {
                                anyhow::bail!(
                                    "permission `{request_id}` requires explicit human review and cannot be resolved by an agent"
                                );
                            }
                            resolved_pending_info = Some(matched_perm);
                        }
                    }
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("{message}");
                    }
                    _ => {}
                }
            } else if let Some(cid) = caller_agent_id {
                // Unconditionally verify local worker ownership for EVERY agent caller.
                if !is_worker_spawned_by_caller(&rt.store, &rt.host_info.host_id, &agent_id, cid)? {
                    anyhow::bail!(
                        "caller `{cid}` can only resolve permissions for workers it routed or spawned; escalate unrelated session `{agent_id}` to the human"
                    );
                }
                resolved_pending_info = rt
                    .orchestrator
                    .list_pending_permissions(Some(&agent_id))
                    .await
                    .into_iter()
                    .find(|p| p.request_id == request_id);
            }
            // Enforce 3-Tier Guardian + Personal Router Pre-Review ceiling for both local and remote hosts.
            if caller_agent_id.is_some() && caller_is_router {
                let pending_assessment = resolved_pending_info
                    .as_ref()
                    .and_then(|p| p.guardian_assessment.as_ref());
                if let Err(reason) = rt
                    .personal_router
                    .validate_router_permission_decision(&decision, pending_assessment)
                    .await
                {
                    anyhow::bail!("{reason}");
                }
            }
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::ResolvePermission {
                        request_id: req_id,
                        agent_id: agent_id.clone(),
                        permission_request_id: request_id.clone(),
                        decision: decision.clone(),
                        agent_originated: true,
                    },
                    Duration::from_secs(15),
                )
                .await?;
                if let WireMessage::RpcError { message, .. } = resp {
                    anyhow::bail!("{message}");
                }
            } else {
                if resolved_pending_info.is_none() {
                    resolved_pending_info = rt
                        .orchestrator
                        .get_pending_permission(&agent_id, &request_id)
                        .await;
                }
                rt.orchestrator
                    .resolve_permission_by_agent(&agent_id, request_id.clone(), decision.clone())
                    .await?;
            }
            if caller_is_router {
                let target_host_id = target_host
                    .clone()
                    .unwrap_or_else(|| rt.host_info.host_id.clone());
                let agent_title = resolved_pending_info
                    .as_ref()
                    .map(|p| p.agent_title.clone())
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| {
                        if target_host.is_none() {
                            rt.store
                                .get_agent(&agent_id)
                                .ok()
                                .flatten()
                                .map(|a| a.title)
                        } else {
                            None
                        }
                    })
                    .unwrap_or_else(|| agent_id.clone());
                let summary = resolved_pending_info
                    .as_ref()
                    .map(|p| crate::guardian::summarize_tool_request(&p.detail, &p.title).1)
                    .unwrap_or_else(|| request_id.clone());
                let risk_level = resolved_pending_info
                    .as_ref()
                    .and_then(|p| p.guardian_assessment.as_ref())
                    .map(|a| a.risk_level.as_str().to_string());
                let classifier_tier = resolved_pending_info
                    .as_ref()
                    .and_then(|p| p.guardian_assessment.as_ref())
                    .map(|a| a.classifier_tier.clone())
                    .unwrap_or_else(|| "personal_agent".to_string());
                let reason = decision_reason.unwrap_or_else(|| {
                    format!("Personal Agent decided `{decision}` during pre-review")
                });
                let store = Arc::clone(&rt.store);
                let action_log = decision.clone();
                let agent_id_log = agent_id.clone();
                let details = json!({
                    "request_id": request_id,
                    "agent_title": agent_title,
                    "summary": summary,
                    "risk_level": risk_level,
                    "classifier_tier": classifier_tier,
                    "reason": reason,
                });
                let _ = tokio::task::spawn_blocking(move || {
                    store.append_audit_event_with_host(
                        orbit_protocol::AUDIT_CATEGORY_PERSONAL_AGENT_DECISION,
                        &action_log,
                        "personal_agent",
                        Some(target_host_id.as_str()),
                        Some(agent_id_log.as_str()),
                        "applied",
                        &details,
                    )
                })
                .await;
            }
            Ok(json!({
                "ok": true,
                "agent_id": agent_id,
                "request_id": request_id,
                "decision": decision,
            }))
        }

        "recommend_permission" => {
            let agent_id = str_arg(args, "agent_id")?;
            let request_id = opt_str(args, "request_id")
                .or_else(|| opt_str(args, "permission_request_id"))
                .ok_or_else(|| anyhow::anyhow!("missing required string argument `request_id`"))?;
            let decision = str_arg(args, "decision")?.trim().to_ascii_lowercase();
            if !matches!(decision.as_str(), "allow" | "deny") {
                anyhow::bail!("recommend_permission only permits `allow` or `deny`");
            }
            let reason = str_arg(args, "reason")?;
            if reason.trim().is_empty() {
                anyhow::bail!("missing required non-empty string argument `reason`");
            }

            // Enforce worker ownership: caller can only attach recommendations for workers it spawned.
            if let Some(cid) = caller_agent_id {
                if let Some(ref remote_host_id) = target_host {
                    if !rt
                        .personal_router
                        .is_authorized_global_router(cid, true)
                        .await
                    {
                        anyhow::bail!(
                            "caller `{cid}` is not authorized to recommend permissions on remote host `{remote_host_id}`"
                        );
                    }
                    let list_req_id = Uuid::new_v4();
                    let list_resp = send_scoped_peer_rpc(
                        rt,
                        target_mesh_id.as_deref(),
                        remote_host_id,
                        list_req_id,
                        WireMessage::ListAgents {
                            request_id: list_req_id,
                            workspace_id: None,
                            include_archived: false,
                            include_background: true,
                            parent_agent_id: None,
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
                    match list_resp {
                        WireMessage::AgentsSnapshot { agents, .. } => {
                            if !is_remote_worker_spawned_by_caller(
                                &agents,
                                remote_host_id,
                                &agent_id,
                                cid,
                                &rt.host_info.host_id,
                            ) {
                                anyhow::bail!(
                                    "Personal Router can only recommend permissions for workers it spawned; unrelated remote session `{agent_id}` is not owned by `{cid}`"
                                );
                            }
                        }
                        WireMessage::RpcError { message, .. } => {
                            anyhow::bail!("{message}");
                        }
                        _ => {
                            anyhow::bail!(
                                "failed to verify remote worker ownership for `{agent_id}` on host `{remote_host_id}`"
                            );
                        }
                    }
                } else {
                    // Recommendations surface in every client as "Personal Agent recommends", so only
                    // the authorized Personal Agent may attach them (not arbitrary parent workers).
                    if !rt
                        .personal_router
                        .is_authorized_global_router(cid, false)
                        .await
                    {
                        anyhow::bail!(
                            "only the Personal Agent may recommend permission decisions; caller `{cid}` is not the authorized Personal Agent"
                        );
                    }
                    if !is_worker_spawned_by_caller(
                        &rt.store,
                        &rt.host_info.host_id,
                        &agent_id,
                        cid,
                    )? {
                        anyhow::bail!(
                            "Personal Router can only recommend permissions for workers it spawned (`parent_agent_id == router_id`); unrelated session `{agent_id}` is not owned by `{cid}`"
                        );
                    }
                }
            }

            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::RecommendPermission {
                        request_id: req_id,
                        agent_id: agent_id.clone(),
                        permission_request_id: request_id.clone(),
                        decision: decision.clone(),
                        reason: reason.trim().to_string(),
                    },
                    Duration::from_secs(15),
                )
                .await?;
                if let WireMessage::RpcError { message, .. } = resp {
                    anyhow::bail!("{message}");
                }
            } else {
                rt.orchestrator
                    .recommend_permission(&agent_id, &request_id, decision.clone(), reason.clone())
                    .await?;
            }
            Ok(json!({
                "ok": true,
                "agent_id": agent_id,
                "request_id": request_id,
                "decision": decision,
                "reason": reason.trim(),
            }))
        }

        "list_hosts" => {
            let mesh_id = rt
                .connected_hosts
                .resolve_effective_mesh_id(caller_scope.as_ref().map(|s| s.mesh_id.as_str()))?;
            let peers = rt
                .connected_hosts
                .try_list_summaries_for_scope(caller_scope.as_ref())
                .await?;
            Ok(json!({
                "mesh_id": mesh_id,
                "self": rt.effective_host_info().await,
                "connected_hosts": peers,
            }))
        }

        "list_projects" => {
            let requested_host = opt_str(args, "host_id");
            let resolved_host = match requested_host.as_deref() {
                Some("all") | Some("*") => Some("all".to_string()),
                _ => target_host.clone(),
            };
            let projects = rt
                .personal_router
                .list_fleet_projects_for_scope(caller_scope.as_ref(), resolved_host.as_deref())
                .await;
            Ok(json!({
                "projects": projects,
            }))
        }

        "inspect_project_context" => {
            let cwd = str_arg(args, "cwd")?;
            let packet = rt
                .personal_router
                .inspect_project_context_for_scope(
                    caller_scope.as_ref(),
                    target_host.as_deref(),
                    &cwd,
                )
                .await?;
            Ok(serde_json::to_value(packet)?)
        }

        "resolve_task_route" => {
            let prompt = opt_str(args, "prompt").unwrap_or_default();
            let explicit_role = opt_str(args, "task_type")
                .or_else(|| opt_str(args, "role"))
                .map(|r| orbit_protocol::TaskRole::from_slug_or_custom(&r));
            let workspace_cwd =
                opt_str(args, "cwd").or_else(|| caller.as_ref().map(|c| c.cwd.clone()));
            let decision = rt
                .resolve_task_route_for_runtime(
                    &prompt,
                    explicit_role,
                    workspace_cwd.as_deref(),
                    None,
                    None,
                    None,
                    None,
                    caller.as_ref().map(|c| c.provider),
                    caller.as_ref().and_then(|c| c.model.as_deref()),
                    None,
                )
                .await;
            Ok(serde_json::to_value(decision)?)
        }

        "get_task_routing_policy" => {
            let WireMessage::TaskRoutingPolicySnapshot {
                policy,
                effective_routes,
                ready_provider_count,
                distinct_family_count,
                ..
            } = rt.build_task_routing_snapshot(Uuid::new_v4()).await
            else {
                anyhow::bail!("unexpected task routing snapshot variant");
            };
            Ok(json!({
                "policy": policy,
                "effective_routes": effective_routes,
                "ready_provider_count": ready_provider_count,
                "distinct_family_count": distinct_family_count,
            }))
        }

        "run_qa_verification" => {
            let target_agent_id = opt_str(args, "agent_id")
                .or_else(|| caller_agent_id.map(ToOwned::to_owned))
                .ok_or_else(|| anyhow::anyhow!("`agent_id` is required for run_qa_verification"))?;
            let cwd = opt_str(args, "cwd")
                .or_else(|| caller.as_ref().map(|c| c.cwd.clone()))
                .ok_or_else(|| anyhow::anyhow!("`cwd` is required for run_qa_verification"))?;
            let deterministic_only = args
                .get("deterministic_only")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let verdict = rt
                .run_qa_verification_for_agent(
                    &target_agent_id,
                    &cwd,
                    None,
                    None,
                    deterministic_only,
                )
                .await
                .map_err(|msg| anyhow::anyhow!("{msg}"))?;
            Ok(serde_json::to_value(verdict)?)
        }

        // ==================== MISSION WORKSPACE COLLABORATION ====================
        "workspace_peers" => {
            let ws_id = opt_str(args, "workspace_id")
                .or_else(|| caller.as_ref().map(|c| c.workspace_id.clone()))
                .ok_or_else(|| {
                    anyhow::anyhow!(
                        "`workspace_id` is required when called outside an agent session"
                    )
                })?;
            let ws = rt
                .store
                .get_workspace(&ws_id)?
                .ok_or_else(|| anyhow::anyhow!("workspace `{ws_id}` not found"))?;
            let peers: Vec<orbit_protocol::AgentSummary> = rt
                .store
                .list_agents_filtered(Some(&ws_id), false, false, None)?
                .into_iter()
                .filter(|p| {
                    p.is_primary_conversation()
                        || p.labels.contains_key("orbit.workspace_helper")
                        || caller_agent_id == Some(p.agent_id.as_str())
                })
                .collect();
            let board = rt.orchestrator.get_workspace_board(&ws_id).ok();
            let events = rt.orchestrator.list_active_workspace_events(&ws_id, 20)?;
            let workspace_edited_files = rt
                .store
                .list_workspace_edited_files(&ws_id, 20)
                .unwrap_or_default();
            let caller_cwd = caller.as_ref().map(|c| c.cwd.as_str());
            let mut shared_checkout_peers: Vec<String> = Vec::new();
            let peer_cards: Vec<Value> = peers
                .iter()
                .map(|p| {
                    let is_self = caller_agent_id == Some(p.agent_id.as_str());
                    let handle = p.handle.as_deref().unwrap_or("peer");
                    if !is_self && caller_cwd.is_some_and(|cwd| !cwd.is_empty() && cwd == p.cwd) {
                        shared_checkout_peers.push(format!("@{handle}"));
                    }
                    let last_reply = rt
                        .store
                        .last_assistant_message_text(&p.agent_id)
                        .ok()
                        .flatten()
                        .map(|s| truncate_chars(&s, 280));
                    json!({
                        "agent_id": p.agent_id,
                        "handle": handle,
                        "is_self": is_self,
                        "title": p.title,
                        "provider": p.provider,
                        "model": p.model,
                        "mode": p.mode,
                        "status": p.status,
                        "cwd": p.cwd,
                        "worktree_branch": p.labels.get("orbit.worktree_branch"),
                        "is_worktree_isolated": p.labels.contains_key("orbit.worktree_source_cwd"),
                        "last_summary": last_reply,
                        "updated_at": p.updated_at,
                    })
                })
                .collect();
            Ok(json!({
                "workspace": ws,
                "peers": peer_cards,
                "shared_checkout_peers": shared_checkout_peers,
                "board_revision": board.as_ref().map(|b| b.revision).unwrap_or(0),
                "board_path": board.as_ref().and_then(|b| b.board_path.clone()),
                "workspace_edited_files": workspace_edited_files,
                "recent_events": events,
            }))
        }

        "message_peer" => {
            let ws_id = opt_str(args, "workspace_id")
                .or_else(|| caller.as_ref().map(|c| c.workspace_id.clone()))
                .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required"))?;
            let handle_raw = str_arg(args, "handle")?;
            let prompt = opt_str(args, "message")
                .or_else(|| opt_str(args, "prompt"))
                .ok_or_else(|| anyhow::anyhow!("missing required parameter `message`"))?;
            let behavior = parse_turn_behavior(opt_str(args, "active_turn_behavior").as_deref());
            let notify_on_finish = args
                .get("notify_on_finish")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let clean_target = handle_raw.trim().trim_start_matches('@');

            let targets: Vec<orbit_protocol::AgentSummary> = if clean_target
                .eq_ignore_ascii_case("all")
            {
                rt.store
                    .list_agents_filtered(Some(&ws_id), false, false, None)?
                    .into_iter()
                    .filter(|a| {
                        caller_agent_id != Some(a.agent_id.as_str())
                            && (a.is_primary_conversation()
                                || a.labels.contains_key("orbit.workspace_helper"))
                    })
                    .collect()
            } else {
                match rt
                    .orchestrator
                    .resolve_peer_in_workspace(&ws_id, clean_target)?
                {
                    Some(p) => vec![p],
                    None => anyhow::bail!(
                        "peer `@{clean_target}` not found in workspace `{ws_id}` (call `workspace_peers` to see available handles)"
                    ),
                }
            };
            if targets.is_empty() {
                anyhow::bail!("no sibling peers available in workspace `{ws_id}`");
            }

            let sender_handle = caller
                .as_ref()
                .and_then(|c| c.handle.clone())
                .unwrap_or_else(|| "peer".into());
            let sender_source_title = caller
                .as_ref()
                .map(|c| {
                    if c.is_personal_router() {
                        c.title.clone()
                    } else {
                        format!("@{sender_handle}")
                    }
                })
                .unwrap_or_else(|| format!("@{sender_handle}"));
            let mut delivered = Vec::new();
            for peer in targets {
                let registered_sub = if notify_on_finish
                    && let Some(cid) = caller_agent_id
                    && cid != peer.agent_id
                {
                    rt.finish_subs
                        .register(cid.to_string(), peer.agent_id.clone(), None, false)
                        .await
                        .is_ok()
                } else {
                    false
                };
                let msg_id = format!("pm_{}", Uuid::new_v4().simple());
                let qmsg = QueuedAgentMessage {
                    recipient_id: peer.agent_id.clone(),
                    message_id: msg_id.clone(),
                    source: AgentPromptSource {
                        kind: AgentMessageKind::DirectMessage,
                        source_agent_id: caller_agent_id.map(ToOwned::to_owned),
                        source_host_id: Some(rt.host_info.host_id.clone()),
                        source_title: Some(sender_source_title.clone()),
                        event: Some("peer_message".into()),
                        permission_context: None,
                    },
                    body: prompt.clone(),
                    active_turn_behavior: behavior,
                    session_mode: None,
                    unarchive: true,
                };
                let (mid, _) = match rt.delivery.enqueue(qmsg).await {
                    Ok(v) => v,
                    Err(e) => {
                        if registered_sub && let Some(cid) = caller_agent_id {
                            rt.finish_subs
                                .cancel_for_pair(cid, &peer.agent_id, None)
                                .await;
                        }
                        return Err(e);
                    }
                };
                let peer_h = peer.handle.clone().unwrap_or_else(|| "peer".into());
                if let Ok(ws_ev) = rt.store.append_workspace_event(
                    &ws_id,
                    caller_agent_id,
                    Some(&sender_handle),
                    orbit_protocol::WorkspaceEventKind::PeerMessage,
                    &format!(
                        "@{sender_handle} -> @{peer_h}: {}",
                        truncate_chars(&prompt, 120)
                    ),
                    None,
                ) {
                    let _ = rt.orchestrator.broadcast_tx.send(
                        crate::manager::DaemonBroadcast::WorkspaceEventRecorded(ws_ev),
                    );
                }
                let mut entry = json!({
                    "agent_id": peer.agent_id,
                    "handle": peer_h,
                    "message_id": mid,
                });
                if !clean_target.eq_ignore_ascii_case("all")
                    && !clean_target.eq_ignore_ascii_case(&peer_h)
                    && clean_target != peer.agent_id
                {
                    entry["resolved_via_alias"] = json!(true);
                }
                delivered.push(entry);
            }
            Ok(json!({
                "ok": true,
                "workspace_id": ws_id,
                "delivered": delivered,
                "notify_on_finish": notify_on_finish,
            }))
        }

        "read_peer_context" => {
            let ws_id = opt_str(args, "workspace_id")
                .or_else(|| caller.as_ref().map(|c| c.workspace_id.clone()))
                .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required"))?;
            let handle_raw = str_arg(args, "handle")?;
            let limit = args
                .get("limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(20)
                .clamp(1, 100) as usize;
            let peer = rt
                .orchestrator
                .resolve_peer_in_workspace(&ws_id, &handle_raw)?
                .ok_or_else(|| {
                    anyhow::anyhow!("peer `{handle_raw}` not found in workspace `{ws_id}`")
                })?;
            let (events, _) = rt.store.fetch_timeline_since(&peer.agent_id, 0, 500)?;
            let mut edited_files: Vec<String> = Vec::new();
            let mut entries: Vec<Value> = Vec::new();
            for ev in &events {
                if let TimelinePayload::ToolCall {
                    detail: ToolCallDetail::FileEdit { path, .. },
                    ..
                } = &ev.payload
                    && !edited_files.contains(path)
                {
                    edited_files.push(path.clone());
                }
            }
            let start = events.len().saturating_sub(limit);
            for ev in &events[start..] {
                entries.push(summarize_timeline_event(ev));
            }
            let last_summary = rt
                .store
                .last_assistant_message_text(&peer.agent_id)?
                .map(|s| truncate_chars(&s, 2000));
            Ok(json!({
                "workspace_id": ws_id,
                "agent_id": peer.agent_id,
                "handle": peer.handle.as_deref().unwrap_or("peer"),
                "title": peer.title,
                "provider": peer.provider,
                "cwd": peer.cwd,
                "status": peer.status,
                "edited_files": edited_files,
                "last_summary": last_summary,
                "recent_entries": entries,
            }))
        }

        "workspace_board_read" => {
            let ws_id = opt_str(args, "workspace_id")
                .or_else(|| caller.as_ref().map(|c| c.workspace_id.clone()))
                .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required"))?;
            let board = rt.orchestrator.get_workspace_board(&ws_id)?;
            Ok(json!({ "board": board }))
        }

        "workspace_board_update" => {
            let ws_id = opt_str(args, "workspace_id")
                .or_else(|| caller.as_ref().map(|c| c.workspace_id.clone()))
                .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required"))?;
            let content = str_arg(args, "content")?;
            let section = opt_str(args, "section");
            let expected_revision = match args.get("expected_revision") {
                None | Some(Value::Null) => None,
                Some(v) => Some(
                    v.as_u64()
                        .ok_or_else(|| anyhow::anyhow!("`expected_revision` must be an integer"))?,
                ),
            };
            let updated_by = caller
                .as_ref()
                .and_then(|c| c.handle.clone())
                .or_else(|| opt_str(args, "updated_by"))
                .unwrap_or_else(|| "peer".into());
            match rt.orchestrator.update_workspace_board_cas(
                &ws_id,
                &content,
                section.as_deref(),
                expected_revision,
                Some(&updated_by),
                caller_agent_id,
            )? {
                Ok(board) => Ok(json!({ "board": board })),
                Err(current_board) => Err(anyhow::Error::new(BoardCasConflictError {
                    expected: expected_revision.unwrap_or(0),
                    current_board,
                })),
            }
        }

        "spawn_workspace_peer" => {
            Box::pin(async move {
                let ws_id = opt_str(args, "workspace_id")
                    .or_else(|| caller.as_ref().map(|c| c.workspace_id.clone()))
                    .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required"))?;
                let ws = rt
                    .store
                    .get_workspace(&ws_id)?
                    .ok_or_else(|| anyhow::anyhow!("workspace `{ws_id}` not found"))?;
                let handle = opt_str(args, "handle");
                let profile_id = opt_str(args, "profile_id").or_else(|| opt_str(args, "profile"));
                let local_profile = if let Some(pid) = profile_id.as_deref() {
                    let found = match rt.store.get_profile(pid)? {
                        Some(p) => Some(p),
                        None => rt.store.get_profile_by_name(pid)?,
                    }
                    .ok_or_else(|| anyhow::anyhow!("profile `{pid}` not found"))?;
                    Some(found)
                } else {
                    None
                };
                let explicit_provider = opt_str(args, "provider");
                let explicit_acp_agent_id = opt_str(args, "acp_agent_id");
                let task_type_arg =
                    opt_str(args, "task_type").or_else(|| opt_str(args, "task_role"));
                let prompt_for_route = opt_str(args, "initial_prompt")
                    .or_else(|| opt_str(args, "prompt"))
                    .unwrap_or_default();
                let task_route_decision = if let Some(ref role_raw) = task_type_arg {
                    let decision = rt
                        .resolve_task_route_for_runtime(
                            &prompt_for_route,
                            Some(orbit_protocol::TaskRole::from_slug_or_custom(role_raw)),
                            Some(&ws.cwd),
                            None,
                            None,
                            None,
                            None,
                            caller.as_ref().map(|c| c.provider),
                            caller.as_ref().and_then(|c| c.model.as_deref()),
                            None,
                        )
                        .await;
                    if let Some(ref blocked) = decision.blocked_reason {
                        anyhow::bail!("{blocked}");
                    }
                    Some(decision)
                } else {
                    None
                };
                let caller_is_router = caller.as_ref().is_some_and(|c| c.is_personal_router());
                let (provider, inline_model) = if let Some(provider_raw) = explicit_provider {
                    parse_provider_and_model(&provider_raw)?
                } else if let Some(ref prof) = local_profile {
                    (prof.provider, None)
                } else if let Some(ref decision) = task_route_decision
                    && let Some(routed_provider) = decision.resolved_provider
                {
                    (routed_provider, None)
                } else if caller_is_router
                    && caller
                        .as_ref()
                        .is_some_and(|c| c.provider == ProviderKind::Acp)
                {
                    (
                        pick_router_fallback_coding_provider(rt, target_mesh_id.as_deref(), None)
                            .await,
                        None,
                    )
                } else if let Some(ref c) = caller {
                    (c.provider, None)
                } else {
                    (ProviderKind::ClaudeCode, None)
                };
                let resolved_acp_agent_id = explicit_acp_agent_id.or_else(|| {
                    (provider == ProviderKind::Acp)
                        .then(|| caller.as_ref().and_then(|c| c.acp_agent_id.clone()))
                        .flatten()
                });
                let model = opt_str(args, "model")
                    .or(inline_model)
                    .or_else(|| local_profile.as_ref().and_then(|p| p.model.clone()))
                    .or_else(|| {
                        task_route_decision
                            .as_ref()
                            .and_then(|d| d.resolved_model.clone())
                    });
                let effort = opt_str(args, "effort")
                    .and_then(|s| ReasoningEffort::from_slug(&s))
                    .or_else(|| local_profile.as_ref().and_then(|p| p.effort))
                    .or_else(|| task_route_decision.as_ref().and_then(|d| d.resolved_effort));
                let fast_mode = args.get("fast_mode").and_then(|v| v.as_bool());
                let account_default_mode = rt.orch_config.read().await.default_session_mode.clone();
                let caller_ceiling = resolve_caller_authority_ceiling(
                    caller_agent_id,
                    caller.as_ref(),
                    account_default_mode.clone(),
                )?;
                let explicit_mode_req = parse_spawn_mode_arg(opt_str(args, "mode").as_deref());
                let resolved_mode = resolve_spawned_session_mode(
                    explicit_mode_req.clone(),
                    local_profile.as_ref().map(|p| p.mode.clone()),
                    caller.as_ref(),
                    account_default_mode,
                );
                let mode = enforce_spawn_mode_authority(
                    &explicit_mode_req,
                    resolved_mode,
                    caller_ceiling.as_ref(),
                )?;
                let initial_prompt = opt_str(args, "initial_prompt")
                    .or_else(|| opt_str(args, "prompt"))
                    .unwrap_or_default();
                let title = opt_str(args, "title");
                let worktree = args
                    .get("worktree")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let wait = args.get("wait").and_then(Value::as_bool).unwrap_or(false);
                let explicit_notify = args.get("notify_on_finish").and_then(Value::as_bool);
                let mut notify_on_finish = if wait {
                    explicit_notify.unwrap_or(false)
                } else {
                    explicit_notify.unwrap_or(caller_agent_id.is_some())
                };
                let cwd = opt_str(args, "cwd")
                    .or_else(|| ws.source_cwd.clone())
                    .unwrap_or_else(|| ws.cwd.clone());

                let initial_prompt_source = caller_agent_id.map(|cid| AgentPromptSource {
                    kind: AgentMessageKind::DirectMessage,
                    source_agent_id: Some(cid.to_string()),
                    source_host_id: Some(rt.host_info.host_id.clone()),
                    source_title: caller.as_ref().map(|c| {
                        if c.is_personal_router() {
                            c.title.clone()
                        } else {
                            c.handle
                                .as_deref()
                                .map(str::trim)
                                .filter(|h| !h.is_empty())
                                .map(|h| format!("@{h}"))
                                .unwrap_or_else(|| c.title.clone())
                        }
                    }),
                    event: Some("initial_prompt".into()),
                    permission_context: None,
                });
                let caller_is_router = caller.as_ref().is_some_and(|c| c.is_personal_router());
                let creates_primary = caller_agent_id.is_none() || caller_is_router;
                let mut peer_labels = HashMap::new();
                if let Some(ref decision) = task_route_decision {
                    peer_labels.insert(
                        orbit_protocol::LABEL_TASK_ROLE.to_string(),
                        decision.role.slug(),
                    );
                    if let Some(ref slot_id) = decision.resolved_account_slot_id {
                        peer_labels.insert(
                            orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
                            slot_id.clone(),
                        );
                    }
                }
                if caller_is_router && let Some(cid) = caller_agent_id {
                    peer_labels.insert(
                        orbit_protocol::LABEL_ROUTED_BY_AGENT.to_string(),
                        cid.to_string(),
                    );
                    peer_labels.insert(
                        orbit_protocol::LABEL_SESSION_TIER.to_string(),
                        orbit_protocol::SESSION_TIER_CONVERSATION.to_string(),
                    );
                } else if !creates_primary {
                    peer_labels.insert(
                        orbit_protocol::LABEL_SESSION_TIER.to_string(),
                        orbit_protocol::SESSION_TIER_SUBAGENT.to_string(),
                    );
                    peer_labels.insert("orbit.workspace_helper".to_string(), "1".to_string());
                }

                let peer = Box::pin(rt.orchestrator.create_and_start_agent_with_labels(
                    CreateAgentSpec {
                        cwd,
                        extra_dirs: Vec::new(),
                        title,
                        provider,
                        model,
                        effort,
                        fast_mode,
                        mode,
                        profile_mode_resolution: crate::manager::ProfileModeResolution::Exact,
                        initial_prompt,
                        initial_display_prompt: None,
                        initial_badges: Vec::new(),
                        worktree,
                        workspace_id: Some(ws_id.clone()),
                        // Only Human / PersonalRouter create top-level Sidebar Conversations;
                        // worker-spawned peers stay hidden as Subagents in the Sidebar while retaining `@handle` coordination.
                        parent_agent_id: if creates_primary {
                            None
                        } else {
                            caller_agent_id.map(ToOwned::to_owned)
                        },
                        parent_host_id: None,
                        initial_prompt_source,
                        initial_prompt_from_human: false,
                        profile_id,
                        background: false,
                        auto_archive: false,
                        base_ref: opt_str(args, "base_ref"),
                        worktree_mode: parse_worktree_mode(
                            opt_str(args, "worktree_mode").as_deref(),
                        ),
                        branch: opt_str(args, "branch"),
                        pr_number: None,
                        handle,
                        auto_cluster: Some(false),
                        acp_agent_id: resolved_acp_agent_id,
                        mesh_scope: caller_scope.clone(),
                    },
                    peer_labels,
                ))
                .await?;
                if notify_on_finish && let Some(cid) = caller_agent_id {
                    let _ = rt
                        .finish_subs
                        .register(cid.to_string(), peer.agent_id.clone(), None, false)
                        .await;
                }
                let wait_payload = if wait {
                    let (barrier, reg_fallback) = Box::pin(run_inline_wait_with_fallback(
                        rt,
                        caller_agent_id,
                        None,
                        None,
                        &peer.agent_id,
                        None,
                        explicit_notify,
                        false,
                        args,
                    ))
                    .await?;
                    if reg_fallback {
                        notify_on_finish = true;
                    }
                    Some(barrier)
                } else {
                    None
                };
                let mut res = json!({
                    "ok": true,
                    "workspace_id": ws_id,
                    "agent_id": peer.agent_id,
                    "handle": peer.handle,
                    "cwd": peer.cwd,
                    "agent": peer,
                    "notify_on_finish": notify_on_finish,
                });
                if let Some(wait_res) = wait_payload {
                    merge_inline_wait_fields(&mut res, wait_res, false);
                }
                Ok(res)
            })
            .await
        }

        "fork_agent" => {
            let source_agent_id = opt_str(args, "source_agent_id")
                .or_else(|| opt_str(args, "agent_id"))
                .or_else(|| caller_agent_id.map(ToOwned::to_owned))
                .ok_or_else(|| {
                    anyhow::anyhow!("missing required string argument `source_agent_id`")
                })?;
            let up_to_seq = args.get("up_to_seq").and_then(|v| v.as_u64());
            let worktree = args
                .get("worktree")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let branch = opt_str(args, "branch");
            let base_ref = opt_str(args, "base_ref");
            let target = if worktree || branch.is_some() || base_ref.is_some() {
                ForkTarget::NewWorktree { branch, base_ref }
            } else {
                ForkTarget::SameDirectory
            };
            let title = opt_str(args, "title");
            let initial_prompt =
                opt_str(args, "initial_prompt").or_else(|| opt_str(args, "prompt"));
            let notify_on_finish = args
                .get("notify_on_finish")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);

            let caller_is_router = caller.as_ref().is_some_and(|c| c.is_personal_router());
            let fork_as_subagent = caller_agent_id.is_some() && !caller_is_router;
            if let Some(cid) = caller_agent_id {
                let account_default_mode = rt.orch_config.read().await.default_session_mode.clone();
                let caller_ceiling = resolve_caller_authority_ceiling(
                    Some(cid),
                    caller.as_ref(),
                    account_default_mode,
                )?;
                if let Some(ref remote_host_id) = target_host {
                    let agents_req_id = Uuid::new_v4();
                    let agents_resp = send_scoped_peer_rpc(
                        rt,
                        target_mesh_id.as_deref(),
                        remote_host_id,
                        agents_req_id,
                        WireMessage::ListAgents {
                            request_id: agents_req_id,
                            workspace_id: None,
                            parent_agent_id: None,
                            include_background: true,
                            include_archived: true,
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
                    let remote_agents = match agents_resp {
                        WireMessage::AgentsSnapshot { agents, .. } => agents,
                        WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
                        _ => anyhow::bail!("unexpected remote reply while authorizing fork_agent"),
                    };
                    if !caller_is_router
                        && !is_remote_worker_spawned_by_caller(
                            &remote_agents,
                            remote_host_id,
                            &source_agent_id,
                            cid,
                            &rt.host_info.host_id,
                        )
                    {
                        anyhow::bail!(
                            "fork_forbidden: caller `{cid}` cannot fork unrelated remote agent `{source_agent_id}`"
                        );
                    }
                    if let Some(src) = remote_agents.iter().find(|a| a.agent_id == source_agent_id)
                        && let Some(ref ceiling) = caller_ceiling
                        && !crate::workflows::session_mode_ceiling_allows(ceiling, &src.mode)
                    {
                        anyhow::bail!(
                            "mode_escalation_denied: caller mode `{ceiling:?}` cannot fork source `{source_agent_id}` with wider mode `{:?}`",
                            src.mode
                        );
                    }
                } else {
                    let src = rt.store.get_agent(&source_agent_id)?.ok_or_else(|| {
                        anyhow::anyhow!("source agent `{source_agent_id}` not found")
                    })?;
                    if !caller_is_router
                        && source_agent_id != cid
                        && !is_worker_spawned_by_caller(
                            &rt.store,
                            &rt.host_info.host_id,
                            &source_agent_id,
                            cid,
                        )?
                    {
                        anyhow::bail!(
                            "fork_forbidden: caller `{cid}` can only fork itself or workers it spawned; cannot fork unrelated agent `{source_agent_id}`"
                        );
                    }
                    if let Some(ref ceiling) = caller_ceiling
                        && !crate::workflows::session_mode_ceiling_allows(ceiling, &src.mode)
                    {
                        anyhow::bail!(
                            "mode_escalation_denied: caller mode `{ceiling:?}` cannot fork source `{source_agent_id}` with wider mode `{:?}`",
                            src.mode
                        );
                    }
                }
            }

            let (agent, workspace) = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let (mut ag, ws) = match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::ForkAgent(Box::new(orbit_protocol::ForkAgentRequest {
                        request_id: req_id,
                        source_agent_id,
                        up_to_seq,
                        target,
                        title,
                        initial_prompt,
                        parent_agent_id: if fork_as_subagent {
                            caller_agent_id.map(ToOwned::to_owned)
                        } else {
                            None
                        },
                        parent_host_id: if fork_as_subagent {
                            Some(rt.host_info.host_id.clone())
                        } else {
                            None
                        },
                    })),
                    Duration::from_secs(30),
                )
                .await?
                {
                    WireMessage::AgentForked {
                        agent, workspace, ..
                    } => (*agent, workspace.map(|w| *w)),
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}");
                    }
                    _ => anyhow::bail!("unexpected remote reply to fork_agent"),
                };
                if fork_as_subagent {
                    let mut sub_labels = ag.labels.clone();
                    sub_labels.insert(
                        orbit_protocol::LABEL_SESSION_TIER.to_string(),
                        orbit_protocol::SESSION_TIER_SUBAGENT.to_string(),
                    );
                    sub_labels.insert("orbit.workspace_helper".to_string(), "1".to_string());
                    let upd_req_id = Uuid::new_v4();
                    let _ = send_scoped_peer_rpc(
                        rt,
                        target_mesh_id.as_deref(),
                        remote_host_id,
                        upd_req_id,
                        WireMessage::UpdateAgent(Box::new(orbit_protocol::UpdateAgentRequest {
                            request_id: upd_req_id,
                            agent_id: ag.agent_id.clone(),
                            title: None,
                            model: None,
                            effort: None,
                            fast_mode: None,
                            mode: None,
                            labels: Some(sub_labels.clone()),
                            handle: None,
                            task_summary: None,
                        })),
                        Duration::from_secs(10),
                    )
                    .await;
                    ag.labels = sub_labels;
                }
                (ag, ws)
            } else {
                let outcome = Box::pin(rt.orchestrator.fork_agent_with_parent(
                    ForkAgentSpec {
                        source_agent_id,
                        up_to_seq,
                        target,
                        title,
                        initial_prompt,
                        initial_prompt_from_human: false,
                    },
                    if fork_as_subagent {
                        caller_agent_id.map(ToOwned::to_owned)
                    } else {
                        None
                    },
                    None,
                ))
                .await?;
                (outcome.agent, outcome.workspace)
            };

            if notify_on_finish
                && target_host.is_none()
                && let Some(cid) = caller_agent_id
            {
                let _ = rt
                    .finish_subs
                    .register(cid.to_string(), agent.agent_id.clone(), None, false)
                    .await;
            }

            Ok(json!({
                "ok": true,
                "agent_id": agent.agent_id,
                "handle": agent.handle,
                "workspace_id": agent.workspace_id,
                "cwd": agent.cwd,
                "worktree_branch": agent.labels.get("orbit.worktree_branch"),
                "forked_from_agent_id": agent.forked_from_agent_id,
                "forked_at_seq": agent.forked_at_seq,
                "agent": agent,
                "workspace": workspace,
            }))
        }

        "move_agent_to_workspace" => {
            let agent_id = opt_str(args, "agent_id")
                .or_else(|| caller_agent_id.map(ToOwned::to_owned))
                .ok_or_else(|| anyhow::anyhow!("`agent_id` is required"))?;
            let target_workspace_id = opt_str(args, "target_workspace_id");
            let new_title = opt_str(args, "new_workspace_title");
            let updated = rt
                .orchestrator
                .move_agent_to_workspace(&agent_id, target_workspace_id, new_title)
                .await?;
            Ok(json!({
                "ok": true,
                "agent": updated,
            }))
        }

        // ==================== ARTIFACTS & SEP-1865 MCP APPS ====================
        "publish_artifact" => {
            let title = str_arg(args, "title")?;
            let kind_raw = str_arg(args, "kind")?;
            let kind = ArtifactKind::from_slug(&kind_raw).ok_or_else(|| {
                anyhow::anyhow!(
                    "unsupported artifact kind `{kind_raw}` (expected: markdown, html, code, svg, mermaid, mcp_app)"
                )
            })?;
            let content = args
                .get("content")
                .and_then(|v| v.as_str())
                .ok_or_else(|| anyhow::anyhow!("missing required parameter `content`"))?
                .to_string();
            let artifact_id = opt_str(args, "artifact_id");
            let language = opt_str(args, "language");
            let mime_type = opt_str(args, "mime_type");
            let resource_uri = opt_str(args, "resource_uri");
            let summary_note = opt_str(args, "summary_note");
            let agent_id = opt_str(args, "agent_id").or_else(|| {
                if target_host.is_none() {
                    caller_agent_id.map(ToOwned::to_owned)
                } else {
                    None
                }
            });

            let artifact = if let Some(ref remote_host_id) = target_host {
                let workspace_id = opt_str(args, "workspace_id").ok_or_else(|| {
                    anyhow::anyhow!(
                        "remote `publish_artifact` requires `workspace_id` on host `{remote_host_id}`"
                    )
                })?;
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::UpsertArtifact(Box::new(orbit_protocol::UpsertArtifactRequest {
                        request_id: req_id,
                        artifact_id,
                        workspace_id,
                        agent_id,
                        title,
                        kind,
                        language,
                        mime_type,
                        resource_uri,
                        // SECURITY: never allow agent tool calls to spoof MCP server ownership.
                        mcp_server_name: None,
                        content,
                        summary_note,
                    })),
                    Duration::from_secs(20),
                )
                .await?
                {
                    WireMessage::ArtifactUpdated { artifact, .. } => artifact,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}");
                    }
                    _ => anyhow::bail!("unexpected remote reply to publish_artifact"),
                }
            } else {
                let workspace_id = opt_str(args, "workspace_id")
                    .or_else(|| caller.as_ref().map(|c| c.workspace_id.clone()))
                    .ok_or_else(|| {
                        anyhow::anyhow!(
                            "`workspace_id` is required when called outside an agent session"
                        )
                    })?;
                let orch = Arc::clone(&rt.orchestrator);
                Box::new(
                    tokio::task::spawn_blocking(move || {
                        orch.upsert_artifact(UpsertArtifactInput {
                            artifact_id,
                            workspace_id,
                            agent_id,
                            title,
                            kind,
                            language,
                            mime_type,
                            resource_uri,
                            // SECURITY: never allow agent tool calls to spoof MCP server ownership.
                            mcp_server_name: None,
                            content,
                            summary_note,
                        })
                    })
                    .await
                    .map_err(|e| anyhow::anyhow!("publish_artifact worker failed: {e}"))??,
                )
            };

            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "artifact": artifact,
            }))
        }

        "list_artifacts" => {
            let workspace_id = opt_str(args, "workspace_id");
            let agent_id = opt_str(args, "agent_id");
            let artifacts = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::ListArtifacts {
                        request_id: req_id,
                        workspace_id,
                        agent_id,
                    },
                    Duration::from_secs(15),
                )
                .await?
                {
                    WireMessage::ArtifactsSnapshot { artifacts, .. } => artifacts,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}");
                    }
                    _ => anyhow::bail!("unexpected remote reply to list_artifacts"),
                }
            } else {
                let orch = Arc::clone(&rt.orchestrator);
                tokio::task::spawn_blocking(move || {
                    orch.list_artifacts(workspace_id.as_deref(), agent_id.as_deref())
                })
                .await
                .map_err(|e| anyhow::anyhow!("list_artifacts worker failed: {e}"))??
            };
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "artifacts": artifacts,
            }))
        }

        "read_artifact" => {
            let artifact_id = str_arg(args, "artifact_id")?;
            let version = match args.get("version") {
                None | Some(Value::Null) => None,
                Some(v) => {
                    let raw = v
                        .as_u64()
                        .ok_or_else(|| anyhow::anyhow!("`version` must be a positive integer"))?;
                    if raw == 0 {
                        anyhow::bail!("`version` must be >= 1");
                    }
                    let parsed = u32::try_from(raw)
                        .map_err(|_| anyhow::anyhow!("`version` exceeds u32 range"))?;
                    Some(parsed)
                }
            };
            let artifact = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::GetArtifact {
                        request_id: req_id,
                        artifact_id: artifact_id.clone(),
                        version,
                    },
                    Duration::from_secs(15),
                )
                .await?
                {
                    WireMessage::ArtifactContent { artifact, .. } => artifact,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}");
                    }
                    _ => anyhow::bail!("unexpected remote reply to read_artifact"),
                }
            } else {
                let orch = Arc::clone(&rt.orchestrator);
                let aid_owned = artifact_id.clone();
                Box::new(
                    tokio::task::spawn_blocking(move || orch.get_artifact(&aid_owned, version))
                        .await
                        .map_err(|e| anyhow::anyhow!("read_artifact worker failed: {e}"))??
                        .ok_or_else(|| anyhow::anyhow!("artifact `{artifact_id}` not found"))?,
                )
            };
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "artifact": artifact,
            }))
        }

        "delete_artifact" => {
            let artifact_id = str_arg(args, "artifact_id")?;
            let deleted = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::DeleteArtifact {
                        request_id: req_id,
                        artifact_id: artifact_id.clone(),
                    },
                    Duration::from_secs(15),
                )
                .await?
                {
                    WireMessage::ArtifactDeleted { .. } => true,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}");
                    }
                    _ => anyhow::bail!("unexpected remote reply to delete_artifact"),
                }
            } else {
                let orch = Arc::clone(&rt.orchestrator);
                let aid_owned = artifact_id.clone();
                tokio::task::spawn_blocking(move || orch.delete_artifact(&aid_owned))
                    .await
                    .map_err(|e| anyhow::anyhow!("delete_artifact worker failed: {e}"))??
            };
            Ok(json!({
                "ok": true,
                "deleted": deleted,
                "artifact_id": artifact_id,
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
            }))
        }

        "lsp_diagnostics" => {
            let path = opt_str(args, "path");
            let cwd = opt_str(args, "cwd")
                .or_else(|| {
                    if target_host.is_none() {
                        caller.as_ref().map(|c| c.cwd.clone())
                    } else {
                        None
                    }
                })
                .ok_or_else(|| {
                    anyhow::anyhow!("missing required parameter `cwd` (workspace root directory)")
                })?;

            let diagnostics = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::LspGetDiagnostics {
                        request_id: req_id,
                        cwd: cwd.clone(),
                        path: path.clone(),
                    },
                    Duration::from_secs(20),
                )
                .await?
                {
                    WireMessage::LspDiagnosticsResponse { diagnostics, .. } => diagnostics,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}");
                    }
                    _ => anyhow::bail!("unexpected remote reply to lsp_diagnostics"),
                }
            } else {
                let resolved_cwd = crate::expand_host_path(&cwd);
                let authorized_cwd =
                    crate::authorize_workspace_mutation_cwd(&rt.store, &resolved_cwd)
                        .await
                        .map_err(|e| anyhow::anyhow!("{e}"))?;
                rt.lsp
                    .get_diagnostics(&authorized_cwd, path.as_deref())
                    .await
                    .map_err(|e| anyhow::anyhow!("{e}"))?
            };

            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "cwd": cwd,
                "path": path,
                "count": diagnostics.len(),
                "diagnostics": diagnostics,
            }))
        }

        "lsp_symbols" => {
            let query = opt_str(args, "query").unwrap_or_default();
            let path = opt_str(args, "path");
            let limit = args
                .get("limit")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok())
                .unwrap_or(50)
                .clamp(1, 200);
            let cwd = opt_str(args, "cwd")
                .or_else(|| {
                    if target_host.is_none() {
                        caller.as_ref().map(|c| c.cwd.clone())
                    } else {
                        None
                    }
                })
                .ok_or_else(|| {
                    anyhow::anyhow!("missing required parameter `cwd` (workspace root directory)")
                })?;

            let symbols = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::LspQuerySymbols {
                        request_id: req_id,
                        cwd: cwd.clone(),
                        query: query.clone(),
                        path: path.clone(),
                        limit,
                    },
                    Duration::from_secs(20),
                )
                .await?
                {
                    WireMessage::LspSymbolsResponse { symbols, .. } => symbols,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}");
                    }
                    _ => anyhow::bail!("unexpected remote reply to lsp_symbols"),
                }
            } else {
                let resolved_cwd = crate::expand_host_path(&cwd);
                let authorized_cwd =
                    crate::authorize_workspace_mutation_cwd(&rt.store, &resolved_cwd)
                        .await
                        .map_err(|e| anyhow::anyhow!("{e}"))?;
                rt.lsp
                    .query_symbols(&authorized_cwd, &query, path.as_deref(), limit)
                    .await
                    .map_err(|e| anyhow::anyhow!("{e}"))?
            };

            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "cwd": cwd,
                "query": query,
                "path": path,
                "count": symbols.len(),
                "symbols": symbols,
            }))
        }

        "lsp_goto_definition" => {
            let path = str_arg(args, "path")?;
            let line = args
                .get("line")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok())
                .filter(|&v| v >= 1)
                .ok_or_else(|| anyhow::anyhow!("missing or invalid 1-based integer `line`"))?;
            let col = args
                .get("col")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok())
                .filter(|&v| v >= 1)
                .ok_or_else(|| anyhow::anyhow!("missing or invalid 1-based integer `col`"))?;
            let cwd = opt_str(args, "cwd")
                .or_else(|| {
                    if target_host.is_none() {
                        caller.as_ref().map(|c| c.cwd.clone())
                    } else {
                        None
                    }
                })
                .ok_or_else(|| {
                    anyhow::anyhow!("missing required parameter `cwd` (workspace root directory)")
                })?;

            let locations = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::LspGotoDefinition {
                        request_id: req_id,
                        cwd: cwd.clone(),
                        path: path.clone(),
                        line,
                        col,
                    },
                    Duration::from_secs(20),
                )
                .await?
                {
                    WireMessage::LspLocationsResponse { locations, .. } => locations,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}");
                    }
                    _ => anyhow::bail!("unexpected remote reply to lsp_goto_definition"),
                }
            } else {
                let resolved_cwd = crate::expand_host_path(&cwd);
                let authorized_cwd =
                    crate::authorize_workspace_mutation_cwd(&rt.store, &resolved_cwd)
                        .await
                        .map_err(|e| anyhow::anyhow!("{e}"))?;
                rt.lsp
                    .goto_definition(&authorized_cwd, &path, line, col)
                    .await
                    .map_err(|e| anyhow::anyhow!("{e}"))?
            };

            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "cwd": cwd,
                "path": path,
                "line": line,
                "col": col,
                "locations": locations,
            }))
        }

        other => {
            Box::pin(execute_tool_inner_ops(
                rt,
                caller_agent_id,
                target_mesh_id,
                target_host,
                other,
                args,
            ))
            .await
        }
    }
}
