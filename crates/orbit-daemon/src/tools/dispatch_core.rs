//! Core MCP tool dispatch (`orbit_tool_search`, `orbit_memory`, `orbit_control`, agent messaging & workspace board).

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use anyhow::Context as _;
use chrono::{DateTime, Utc};
use orbit_protocol::{
    AgentMessageKind, ProviderKind, ReasoningEffort, ScheduleNewAgentConfig, ScheduleStatus,
    ScheduleTarget, SessionMode, WireMessage, WorkspaceIsolation, WorktreeHandoffDirection,
    WorktreeHandoffMode,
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
    name: &str,
    args: &Value,
) -> anyhow::Result<Value> {
    let caller = match caller_agent_id {
        Some(id) => {
            let store = Arc::clone(&rt.store);
            let id_owned = id.to_string();
            tokio::task::spawn_blocking(move || store.get_agent(&id_owned).ok().flatten())
                .await
                .ok()
                .flatten()
        }
        None => None,
    };
    let bound_scope = caller.as_ref().and_then(|c| c.mesh_scope());
    let requested_mesh_id = opt_str(args, "mesh_id");
    let caller_scope = match (bound_scope.as_ref(), requested_mesh_id.as_deref()) {
        (Some(sc), Some(req_mid)) if req_mid != sc.mesh_id => {
            anyhow::bail!(
                "mesh_scope_forbidden: caller is bound to mesh `{}` and cannot access mesh `{req_mid}`",
                sc.mesh_id
            );
        }
        (Some(sc), _) => Some(sc.clone()),
        (None, Some(req_mid)) => orbit_protocol::MeshScope::new(req_mid, Vec::<String>::new()),
        (None, None) => None,
    };
    let resolved_target = if name == "list_projects"
        && matches!(
            args.get("host_id").and_then(|v| v.as_str()),
            Some("all") | Some("*")
        ) {
        None
    } else {
        resolve_target_host_id(
            rt,
            caller_scope.as_ref(),
            args.get("host_id").and_then(|v| v.as_str()),
        )
        .await?
    };
    let target_mesh_id: Option<String> = resolved_target.as_ref().map(|(m, _)| m.clone());
    let target_host: Option<String> = resolved_target.as_ref().map(|(_, h)| h.clone());

    match name {
        "orbit_tool_search" => {
            let action = opt_str(args, "action")
                .map(|s| s.to_ascii_lowercase())
                .unwrap_or_else(|| "search".into());
            anyhow::ensure!(
                action == "search",
                "unsupported `orbit_tool_search` action `{action}` (expected `search` or `call`)"
            );
            let policy = resolve_caller_policy(rt, caller_agent_id);
            let is_subagent = caller
                .as_ref()
                .is_some_and(|c| c.parent_agent_id.is_some() || c.background);
            let query = opt_str(args, "query").unwrap_or_default();
            let max_results = args
                .get("max_results")
                .and_then(Value::as_u64)
                .map(|v| v.clamp(1, 20) as usize)
                .unwrap_or(5);
            Ok(search_deferred_tools(
                &policy,
                is_subagent,
                &query,
                max_results,
                None,
            ))
        }
        "orbit_memory" => {
            let caller = caller
                .ok_or_else(|| anyhow::anyhow!("orbit_memory requires a workspace-bound caller"))?;
            Box::pin(async move {
                if caller.is_personal_router() {
                    let personal_root = rt.home_dir.join("router_memory");
                    tokio::fs::create_dir_all(&personal_root).await?;
                    let root_str = personal_root.to_string_lossy().to_string();
                    crate::memory::execute_tool_for_root(
                        &rt.orchestrator.memory,
                        &root_str,
                        &caller,
                        args,
                    )
                    .await
                } else {
                    crate::memory::execute_tool(&rt.orchestrator.memory, &caller, args).await
                }
            })
            .await
        }
        "orbit_plugin" => {
            anyhow::ensure!(
                target_host.is_none() && rt.plugins.has_ops(),
                "plugin tool unavailable on this host"
            );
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
                    let id = str_arg(args, "plugin")?;
                    let op = str_arg(args, "op")?;
                    let root = if caller.as_ref().is_some_and(|a| a.is_personal_router()) {
                        None
                    } else {
                        crate::authorize_optional_mcp_cwd(&rt.store, caller.map(|a| a.cwd))
                            .await
                            .map_err(anyhow::Error::msg)?
                    };
                    let parsed_input = match args.get("input") {
                        Some(Value::String(raw)) => {
                            let trimmed = raw.trim();
                            if trimmed.is_empty() {
                                Value::Null
                            } else {
                                serde_json::from_str::<Value>(trimmed)
                                    .unwrap_or_else(|_| Value::String(raw.clone()))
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
            let account_default_mode = rt.orch_config.read().await.default_session_mode.clone();
            let caller_ceiling = resolve_caller_authority_ceiling(
                caller_agent_id,
                caller.as_ref(),
                account_default_mode.clone(),
            )?;
            let caller_is_router = caller.as_ref().is_some_and(|c| c.is_personal_router());
            let creates_primary_conversation = caller_agent_id.is_none() || caller_is_router;
            let profile_id = opt_str(args, "profile_id").or_else(|| opt_str(args, "profile"));
            let selected_profile = if let Some(ref remote_host_id) = target_host {
                if let Some(pid) = profile_id.as_deref() {
                    let req_id = Uuid::new_v4();
                    let resp = send_scoped_peer_rpc(
                        rt,
                        target_mesh_id.as_deref(),
                        remote_host_id,
                        req_id,
                        WireMessage::ListProfiles { request_id: req_id },
                        Duration::from_secs(10),
                    )
                    .await
                    .with_context(|| {
                        format!(
                            "failed to resolve profile `{pid}` on remote host `{remote_host_id}`"
                        )
                    })?;
                    let profiles = match resp {
                        WireMessage::ProfilesSnapshot { profiles, .. } => profiles,
                        WireMessage::RpcError { message, .. } => {
                            anyhow::bail!(
                                "failed to resolve profile `{pid}` on remote host `{remote_host_id}`: {message}"
                            );
                        }
                        other => {
                            anyhow::bail!(
                                "unexpected reply while resolving profile `{pid}` on remote host `{remote_host_id}`: {other:?}"
                            );
                        }
                    };
                    let found = profiles
                        .into_iter()
                        .find(|p| p.profile_id == pid || p.name == pid)
                        .ok_or_else(|| {
                            anyhow::anyhow!(
                                "profile `{pid}` not found on remote host `{remote_host_id}`"
                            )
                        })?;
                    Some(found)
                } else {
                    None
                }
            } else if let Some(pid) = profile_id.as_deref() {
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
            let task_type_arg = opt_str(args, "task_type").or_else(|| opt_str(args, "task_role"));
            let prompt_for_route = opt_str(args, "initial_prompt")
                .or_else(|| opt_str(args, "prompt"))
                .unwrap_or_default();
            let route_cwd = opt_str(args, "cwd");
            let task_route_decision = if let Some(ref role_raw) = task_type_arg {
                let decision = rt
                    .resolve_task_route_for_runtime(
                        &prompt_for_route,
                        Some(orbit_protocol::TaskRole::from_slug_or_custom(role_raw)),
                        route_cwd.as_deref(),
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
            let (provider, inline_model) = if let Some(provider_raw) = explicit_provider {
                parse_provider_and_model(&provider_raw)?
            } else if let Some(ref prof) = selected_profile {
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
                let fallback_provider = pick_router_fallback_coding_provider(
                    rt,
                    target_mesh_id.as_deref(),
                    target_host.as_deref(),
                )
                .await;
                (fallback_provider, None)
            } else if let Some(ref c) = caller {
                (c.provider, None)
            } else {
                anyhow::bail!(
                    "missing required string argument `provider` (or supply `profile_id`)"
                );
            };
            let resolved_acp_agent_id = explicit_acp_agent_id
                .or_else(|| {
                    (provider == ProviderKind::Acp)
                        .then(|| {
                            selected_profile
                                .as_ref()
                                .and_then(|p| p.acp_agent_id.clone())
                        })
                        .flatten()
                })
                .or_else(|| {
                    (provider == ProviderKind::Acp)
                        .then(|| caller.as_ref().and_then(|c| c.acp_agent_id.clone()))
                        .flatten()
                });
            let model = opt_str(args, "model")
                .or(inline_model)
                .or_else(|| selected_profile.as_ref().and_then(|p| p.model.clone()))
                .or_else(|| {
                    task_route_decision
                        .as_ref()
                        .and_then(|d| d.resolved_model.clone())
                });
            let effort = opt_str(args, "effort")
                .and_then(|s| ReasoningEffort::from_slug(&s))
                .or_else(|| selected_profile.as_ref().and_then(|p| p.effort))
                .or_else(|| {
                    task_route_decision
                        .as_ref()
                        .and_then(|d| d.resolved_effort)
                });
            let fast_mode = args.get("fast_mode").and_then(|v| v.as_bool());
            let explicit_mode_req = parse_spawn_mode_arg(opt_str(args, "mode").as_deref());
            let resolved_mode = resolve_spawned_session_mode(
                explicit_mode_req.clone(),
                selected_profile.as_ref().map(|p| p.mode.clone()),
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
            let workspace_id = opt_str(args, "workspace_id");
            let background = args
                .get("background")
                .and_then(|v| v.as_bool())
                .unwrap_or_else(|| caller.as_ref().is_some_and(|c| c.background));
            let auto_archive = args
                .get("auto_archive")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let wait = args.get("wait").and_then(Value::as_bool).unwrap_or(false);
            let explicit_notify = args.get("notify_on_finish").and_then(Value::as_bool);
            let mut notify_on_finish = if wait {
                explicit_notify.unwrap_or(false)
            } else {
                explicit_notify.unwrap_or(caller_agent_id.is_some())
            };
            let idempotency_key = opt_str(args, "idempotency_key");

            // Check local idempotency receipt when supplied
            if let Some(ref idem) = idempotency_key {
                let hash = sha256_json(args);
                match rt
                    .store
                    .check_or_reserve_receipt("create_agent", idem, &hash)?
                {
                    ReceiptOutcome::Committed(cached_json) => {
                        return Ok(serde_json::from_str(&cached_json)?);
                    }
                    ReceiptOutcome::Conflict => {
                        anyhow::bail!("idempotency_key `{idem}` reused with different arguments");
                    }
                    ReceiptOutcome::PendingInFlight => {
                        anyhow::bail!(
                            "create_agent with idempotency_key `{idem}` is already in flight"
                        );
                    }
                    ReceiptOutcome::Reserved => {}
                }
            }

            let caller_source_title = caller.as_ref().map(|c| {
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
            });
            let effective_parent_id = if creates_primary_conversation {
                None
            } else {
                caller_agent_id.map(ToOwned::to_owned)
            };
            let effective_parent_host = if creates_primary_conversation || target_host.is_none() {
                None
            } else {
                caller_agent_id.map(|_| rt.host_info.host_id.clone())
            };
            let effective_auto_cluster = if creates_primary_conversation {
                args.get("auto_cluster").and_then(|v| v.as_bool())
            } else {
                Some(false)
            };

            let created_agent = if let Some(ref remote_host_id) = target_host {
                let cwd = opt_str(args, "cwd").unwrap_or_default();
                if workspace_id.is_none() && cwd.is_empty() {
                    anyhow::bail!(
                        "remote `create_agent` requires `workspace_id` or `cwd` on host `{remote_host_id}`"
                    );
                }
                // Pre-flight capability guard: older remote daemons ignore `orbit.mode_exact` and
                // overwrite `SessionMode::Default` ("Ask") with a selected profile's mode. Check
                // unconditionally for any exact Ask + profile create so a concurrent remote profile
                // edit between `ListProfiles` and `CreateAgent` can never widen the session.
                if matches!(mode, SessionMode::Default)
                    && let Some(ref prof) = selected_profile
                    && !rt
                        .connected_hosts
                        .peer_supports_exact_create_mode(target_mesh_id.as_deref(), remote_host_id)
                        .await
                {
                    if let Some(ref idem) = idempotency_key {
                        let _ = rt.store.delete_pending_receipt("create_agent", idem);
                    }
                    anyhow::bail!(
                        "remote host `{remote_host_id}` does not support exact `default` (Ask) mode overrides with profile `{}` (profile mode `{:?}`); upgrade the remote host daemon or omit `profile_id`",
                        prof.profile_id,
                        prof.mode
                    );
                }
                let mut remote_init_labels = HashMap::new();
                remote_init_labels.insert(
                    crate::manager::LABEL_MODE_EXACT.to_string(),
                    "1".to_string(),
                );
                if let Some(ref sc) = caller_scope {
                    sc.write_labels(&mut remote_init_labels);
                }
                if caller_is_router && let Some(cid) = caller_agent_id {
                    remote_init_labels.insert(
                        orbit_protocol::LABEL_ROUTED_BY_AGENT.to_string(),
                        cid.to_string(),
                    );
                    remote_init_labels.insert(
                        orbit_protocol::LABEL_ROUTED_BY_HOST.to_string(),
                        rt.host_info.host_id.clone(),
                    );
                    remote_init_labels.insert(
                        orbit_protocol::LABEL_SESSION_TIER.to_string(),
                        orbit_protocol::SESSION_TIER_CONVERSATION.to_string(),
                    );
                }
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::CreateAgent(Box::new(orbit_protocol::CreateAgentRequest {
                        request_id: req_id,
                        cwd,
                        extra_dirs: Vec::new(),
                        title,
                        provider,
                        model,
                        effort,
                        fast_mode,
                        mode: mode.clone(),
                        initial_prompt,
                        initial_display_prompt: None,
                        initial_badges: Vec::new(),
                        worktree: args
                            .get("worktree")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(false),
                        workspace_id,
                        parent_agent_id: effective_parent_id,
                        parent_host_id: effective_parent_host,
                        parent_title: caller_source_title.clone(),
                        profile_id,
                        background,
                        auto_archive,
                        notify_on_finish: Some(false),
                        idempotency_key: idempotency_key.clone(),
                        base_ref: opt_str(args, "base_ref"),
                        worktree_mode: parse_worktree_mode(
                            opt_str(args, "worktree_mode").as_deref(),
                        ),
                        branch: opt_str(args, "branch"),
                        handle: opt_str(args, "handle"),
                        auto_cluster: effective_auto_cluster,
                        acp_agent_id: resolved_acp_agent_id.clone(),
                        labels: remote_init_labels.clone(),
                        mesh_scope: caller_scope.clone(),
                    })),
                    Duration::from_secs(30),
                )
                .await;
                let mut remote_agent = match resp {
                    Ok(WireMessage::AgentCreated { agent, .. }) => agent,
                    Ok(WireMessage::RpcError { message, .. }) => {
                        if let Some(ref idem) = idempotency_key {
                            let _ = rt.store.delete_pending_receipt("create_agent", idem);
                        }
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}");
                    }
                    Err(e) => {
                        if let Some(ref idem) = idempotency_key {
                            let _ = rt.store.delete_pending_receipt("create_agent", idem);
                        }
                        return Err(e);
                    }
                    _ => anyhow::bail!("unexpected remote reply to create_agent"),
                };
                // Defense-in-depth post-create verification: if a remote peer (or concurrent
                // profile edit) widened the spawned mode beyond the requested mode, abort and
                // delete the over-privileged remote agent immediately.
                if !crate::workflows::session_mode_ceiling_allows(&mode, &remote_agent.mode) {
                    let del_req_id = Uuid::new_v4();
                    let del_res = send_scoped_peer_rpc(
                        rt,
                        target_mesh_id.as_deref(),
                        remote_host_id,
                        del_req_id,
                        WireMessage::DeleteAgent {
                            request_id: del_req_id,
                            agent_id: remote_agent.agent_id.clone(),
                        },
                        Duration::from_secs(10),
                    )
                    .await;
                    let cleanup_status = match del_res {
                        Ok(WireMessage::Ack { .. }) => "aborted and removed".to_string(),
                        Ok(WireMessage::RpcError { message, .. }) => format!(
                            "aborted, but automatic remote deletion failed ({message}); delete `{}` on `{remote_host_id}` manually",
                            remote_agent.agent_id
                        ),
                        Ok(other) => format!(
                            "aborted, but automatic remote deletion returned unexpected reply `{other:?}`; verify `{}` on `{remote_host_id}` is removed",
                            remote_agent.agent_id
                        ),
                        Err(err) => format!(
                            "aborted, but automatic remote deletion failed ({err}); delete `{}` on `{remote_host_id}` manually",
                            remote_agent.agent_id
                        ),
                    };
                    if let Some(ref idem) = idempotency_key {
                        let _ = rt.store.delete_pending_receipt("create_agent", idem);
                    }
                    anyhow::bail!(
                        "remote host `{remote_host_id}` created agent `{}` with wider mode `{:?}` than requested `{:?}`; {cleanup_status}",
                        remote_agent.agent_id,
                        remote_agent.mode,
                        mode
                    );
                }
                // Backwards-compatible fallback for older remote daemons that do not yet honor
                // `CreateAgent.labels`: stamp routing labels immediately if missing.
                if caller_is_router
                    && !remote_init_labels.is_empty()
                    && !remote_agent
                        .labels
                        .contains_key(orbit_protocol::LABEL_ROUTED_BY_AGENT)
                {
                    let mut routed_labels = remote_agent.labels.clone();
                    routed_labels.extend(remote_init_labels);
                    let upd_req_id = Uuid::new_v4();
                    let _ = send_scoped_peer_rpc(
                        rt,
                        target_mesh_id.as_deref(),
                        remote_host_id,
                            upd_req_id,
                            WireMessage::UpdateAgent(Box::new(orbit_protocol::UpdateAgentRequest {
                                request_id: upd_req_id,
                                agent_id: remote_agent.agent_id.clone(),
                                title: None,
                                model: None,
                                effort: None,
                                fast_mode: None,
                                mode: None,
                                labels: Some(routed_labels.clone()),
                                handle: None,
                                task_summary: None,
                            })),
                            Duration::from_secs(10),
                        )
                        .await;
                    remote_agent.labels = routed_labels;
                }
                remote_agent
            } else {
                let cwd = opt_str(args, "cwd")
                    .or_else(|| caller.as_ref().map(|c| c.cwd.clone()))
                    .unwrap_or_else(|| "~".to_string());
                let initial_prompt_source = caller_agent_id.map(|cid| AgentPromptSource {
                    kind: AgentMessageKind::DirectMessage,
                    source_agent_id: Some(cid.to_string()),
                    source_host_id: Some(rt.host_info.host_id.clone()),
                    source_title: caller_source_title.clone(),
                    event: Some("initial_prompt".into()),
                    permission_context: None,
                });
                let mut init_labels = HashMap::new();
                if let Some(ref decision) = task_route_decision {
                    init_labels.insert(orbit_protocol::LABEL_TASK_ROLE.to_string(), decision.role.slug());
                    if let Some(ref slot_id) = decision.resolved_account_slot_id {
                        init_labels.insert(
                            orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
                            slot_id.clone(),
                        );
                    }
                }
                if caller_is_router && let Some(cid) = caller_agent_id {
                    init_labels.insert(
                        orbit_protocol::LABEL_ROUTED_BY_AGENT.to_string(),
                        cid.to_string(),
                    );
                    init_labels.insert(
                        orbit_protocol::LABEL_SESSION_TIER.to_string(),
                        orbit_protocol::SESSION_TIER_CONVERSATION.to_string(),
                    );
                } else if !creates_primary_conversation {
                    init_labels.insert(
                        orbit_protocol::LABEL_SESSION_TIER.to_string(),
                        orbit_protocol::SESSION_TIER_SUBAGENT.to_string(),
                    );
                }
                let res = Box::pin(
                    rt.orchestrator.create_and_start_agent_with_labels(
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
                            worktree: args
                                .get("worktree")
                                .and_then(|v| v.as_bool())
                                .unwrap_or(false),
                            workspace_id,
                            parent_agent_id: effective_parent_id,
                            parent_host_id: None,
                            initial_prompt_source,
                            initial_prompt_from_human: false,
                            profile_id,
                            background,
                            auto_archive,
                            base_ref: opt_str(args, "base_ref"),
                            worktree_mode: parse_worktree_mode(
                                opt_str(args, "worktree_mode").as_deref(),
                            ),
                            branch: opt_str(args, "branch"),
                            pr_number: args
                                .get("pr_number")
                                .and_then(|v| v.as_u64())
                                .map(|n| n as u32),
                            handle: opt_str(args, "handle"),
                            auto_cluster: effective_auto_cluster,
                            acp_agent_id: resolved_acp_agent_id,
                            mesh_scope: caller_scope.clone(),
                        },
                        init_labels,
                    ),
                )
                .await;
                Box::new(match res {
                    Ok(a) => a,
                    Err(e) => {
                        if let Some(ref idem) = idempotency_key {
                            let _ = rt.store.delete_pending_receipt("create_agent", idem);
                        }
                        return Err(e);
                    }
                })
            };

            // Commit durable Finish Subscription BEFORE returning tool acknowledgment
            if notify_on_finish && let Some(cid) = caller_agent_id {
                rt.finish_subs
                    .register(
                        cid.to_string(),
                        created_agent.agent_id.clone(),
                        target_host.clone(),
                        true,
                    )
                    .await?;
            }

            let wait_payload = if wait {
                let (barrier, reg_fallback) = Box::pin(run_inline_wait_with_fallback(
                    rt,
                    caller_agent_id,
                    target_mesh_id.as_deref(),
                    target_host.as_deref(),
                    &created_agent.agent_id,
                    None,
                    explicit_notify,
                    true,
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

            let mut result = json!({
                "agent_id": created_agent.agent_id,
                "workspace_id": created_agent.workspace_id,
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "cwd": created_agent.cwd,
                "title": created_agent.title,
                "provider": created_agent.provider,
                "model": created_agent.model,
                "mode": created_agent.mode,
                "status": created_agent.status,
                "notify_on_finish": notify_on_finish,
            });
            if let Some(wait_res) = wait_payload {
                merge_inline_wait_fields(&mut result, wait_res, true);
            }
            if let Some(ref idem) = idempotency_key {
                let _ = rt
                    .store
                    .commit_receipt("create_agent", idem, &result.to_string());
            }
            Ok(result)
        })
        .await,

        "send_agent_prompt" => Box::pin(async move {
            let agent_id = str_arg(args, "agent_id")?;
            let prompt = str_arg(args, "prompt")?;
            let behavior = parse_turn_behavior(opt_str(args, "active_turn_behavior").as_deref());
            let session_mode = match opt_str(args, "session_mode") {
                Some(raw) => Some(parse_runtime_session_mode(&raw)?),
                None => None,
            };
            if let Some(ref requested_mode) = session_mode {
                if target_host.is_some() {
                    anyhow::bail!(
                        "remote_session_mode_unsupported: remote `send_agent_prompt` cannot atomically switch `session_mode`; call `orbit_agent(action=\"set_mode\", host_id=...)` first"
                    );
                }
                let account_default_mode = rt.orch_config.read().await.default_session_mode.clone();
                authorize_mode_mutation(
                    rt,
                    caller_agent_id,
                    caller.as_ref(),
                    None,
                    target_mesh_id.as_deref(),
                    &agent_id,
                    requested_mode,
                    account_default_mode,
                )
                .await?;
            }
            let wait = args.get("wait").and_then(Value::as_bool).unwrap_or(false);
            let explicit_notify = args.get("notify_on_finish").and_then(Value::as_bool);
            let mut notify_on_finish = if wait {
                explicit_notify.unwrap_or(false)
            } else {
                explicit_notify.unwrap_or(caller_agent_id.is_some())
            };
            let message_id = opt_str(args, "message_id")
                .unwrap_or_else(|| format!("am_{}", Uuid::new_v4().simple()));

            let caller_source_title = caller.as_ref().map(|c| {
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
            });

            if let Some(ref remote_host_id) = target_host {
                let baseline_latest_seq = if wait {
                    let remote_ag = fetch_remote_agent_summary(
                        rt,
                        target_mesh_id.as_deref(),
                        remote_host_id,
                        &agent_id,
                    )
                    .await?;
                    Some(remote_ag.latest_seq)
                } else {
                    None
                };
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::SendPrompt(Box::new(orbit_protocol::SendPromptRequest {
                            request_id: req_id,
                            agent_id: agent_id.clone(),
                            prompt,
                            display_prompt: None,
                            badges: Vec::new(),
                            active_turn_behavior: behavior,
                            message_id: Some(message_id.clone()),
                            caller_agent_id: caller_agent_id.map(ToOwned::to_owned),
                            caller_host_id: caller_agent_id.map(|_| rt.host_info.host_id.clone()),
                            caller_title: caller_source_title.clone(),
                            notify_on_finish: Some(false),
                        })),
                        Duration::from_secs(30),
                    )
                    .await?;
                if let WireMessage::RpcError { message, .. } = resp {
                    anyhow::bail!("remote send_agent_prompt failed: {message}");
                }
                if notify_on_finish && let Some(cid) = caller_agent_id {
                    rt.finish_subs
                        .register(
                            cid.to_string(),
                            agent_id.clone(),
                            Some(remote_host_id.clone()),
                            false,
                        )
                        .await?;
                }
                let wait_payload = if wait {
                    let (barrier, reg_fallback) = Box::pin(run_inline_wait_with_fallback(
                        rt,
                        caller_agent_id,
                        target_mesh_id.as_deref(),
                        Some(remote_host_id.as_str()),
                        &agent_id,
                        baseline_latest_seq,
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
                    "status": "queued",
                    "agent_id": agent_id,
                    "host_id": remote_host_id,
                    "message_id": message_id,
                    "notify_on_finish": notify_on_finish,
                });
                if let Some(wait_res) = wait_payload {
                    merge_inline_wait_fields(&mut res, wait_res, false);
                }
                return Ok(res);
            }

            let target_agent = rt
                .store
                .get_agent(&agent_id)?
                .ok_or_else(|| anyhow::anyhow!("agent `{agent_id}` not found"))?;
            let baseline_latest_seq = if wait {
                Some(local_agent_max_seq(rt, &target_agent))
            } else {
                None
            };
            let registered_local_sub = if notify_on_finish
                && let Some(cid) = caller_agent_id
                && cid != agent_id
            {
                rt.finish_subs
                    .register(cid.to_string(), agent_id.clone(), None, false)
                    .await?;
                true
            } else {
                false
            };
            let (queued_id, _ack) = match rt
                .delivery
                .enqueue(QueuedAgentMessage {
                    recipient_id: agent_id.clone(),
                    message_id,
                    source: AgentPromptSource {
                        kind: AgentMessageKind::DirectMessage,
                        source_agent_id: caller_agent_id.map(ToOwned::to_owned),
                        source_host_id: Some(rt.host_info.host_id.clone()),
                        source_title: caller_source_title,
                        event: None,
                        permission_context: None,
                    },
                    body: prompt,
                    active_turn_behavior: behavior,
                    session_mode,
                    unarchive: true,
                })
                .await
            {
                Ok(v) => v,
                Err(e) => {
                    if registered_local_sub && let Some(cid) = caller_agent_id {
                        rt.finish_subs.cancel_for_pair(cid, &agent_id, None).await;
                    }
                    return Err(e);
                }
            };
            let wait_payload = if wait {
                let (barrier, reg_fallback) = Box::pin(run_inline_wait_with_fallback(
                    rt,
                    caller_agent_id,
                    None,
                    None,
                    &agent_id,
                    baseline_latest_seq,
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
                "status": "queued",
                "agent_id": agent_id,
                "host_id": rt.host_info.host_id,
                "message_id": queued_id,
                "notify_on_finish": notify_on_finish,
            });
            if let Some(wait_res) = wait_payload {
                merge_inline_wait_fields(&mut res, wait_res, false);
            }
            Ok(res)
        })
        .await,

        "wait_agents" | "wait_subagents" => Box::pin(async move {
            let mut targets = Vec::new();
            if let Some(arr) = args.get("agent_ids").and_then(Value::as_array) {
                for item in arr {
                    if let Some(id) = item.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                        targets.push(WaitTargetSpec {
                            agent_id: id.to_string(),
                            min_settled_seq: None,
                        });
                    }
                }
            }
            if targets.is_empty()
                && let Some(single) = opt_str(args, "agent_id")
            {
                targets.push(WaitTargetSpec {
                    agent_id: single,
                    min_settled_seq: None,
                });
            }
            let opts = WaitBarrierOptions::from_args(args, true)?;
            await_agents_barrier(
                rt,
                caller_agent_id,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                &targets,
                &opts,
            )
            .await
        })
        .await,

        "get_agent_status" => {
            let agent_id = str_arg(args, "agent_id")?;
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::ListAgents {
                            request_id: req_id,
                            workspace_id: None,
                            include_archived: true,
                            include_background: true,
                            parent_agent_id: None,
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
                if let WireMessage::AgentsSnapshot { agents, .. } = resp {
                    let ag = agents
                        .into_iter()
                        .find(|a| a.agent_id == agent_id)
                        .ok_or_else(|| anyhow::anyhow!("remote agent `{agent_id}` not found"))?;
                    return Ok(json!({ "host_id": remote_host_id, "agent": ag }));
                }
                anyhow::bail!("unexpected remote response to get_agent_status");
            }
            let ag = rt
                .store
                .get_agent(&agent_id)?
                .ok_or_else(|| anyhow::anyhow!("agent `{agent_id}` not found"))?;
            let pending_perms = rt
                .orchestrator
                .list_pending_permissions(Some(&agent_id))
                .await;
            let last_msg = rt.store.last_assistant_message_text(&agent_id)?;
            Ok(json!({
                "host_id": rt.host_info.host_id,
                "agent": ag,
                "pending_permissions": pending_perms,
                "last_assistant_message": last_msg.map(|s| truncate_chars(&s, 2000)),
            }))
        }

        "get_agent_activity" => {
            let agent_id = str_arg(args, "agent_id")?;
            let since_seq = args.get("since_seq").and_then(|v| v.as_u64()).unwrap_or(0);
            let limit = args
                .get("limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(40)
                .clamp(1, 200) as usize;
            let events = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::SubscribeTimeline {
                            request_id: req_id,
                            agent_id: agent_id.clone(),
                            since_seq,
                            tail_limit: None,
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
                match resp {
                    WireMessage::TimelineCatchup { events, .. } => events,
                    WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
                    _ => anyhow::bail!("unexpected remote reply"),
                }
            } else {
                let (evs, _) = rt.store.fetch_timeline_since(&agent_id, since_seq, 500)?;
                evs
            };

            let start = events.len().saturating_sub(limit);
            let summary: Vec<Value> = events[start..]
                .iter()
                .map(summarize_timeline_event)
                .collect();
            Ok(json!({
                "agent_id": agent_id,
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "count": summary.len(),
                "entries": summary,
            }))
        }

        "list_agents" => {
            let workspace_id = opt_str(args, "workspace_id");
            let cwd_filter = opt_str(args, "cwd");
            let parent_filter = opt_str(args, "parent_agent_id");
            let include_archived = args
                .get("include_archived")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let include_background = args
                .get("include_background")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);

            let mut agents = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::ListAgents {
                            request_id: req_id,
                            workspace_id: workspace_id.clone(),
                            include_archived,
                            include_background,
                            parent_agent_id: parent_filter.clone(),
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
                match resp {
                    WireMessage::AgentsSnapshot { agents, .. } => agents,
                    WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
                    _ => anyhow::bail!("unexpected remote reply"),
                }
            } else {
                rt.store.list_agents_filtered(
                    workspace_id.as_deref(),
                    include_archived,
                    include_background,
                    parent_filter.as_deref(),
                )?
            };
            if let Some(ref c) = cwd_filter {
                agents.retain(|a| a.cwd == *c);
            }
            if let Some(ref sc) = caller_scope {
                agents.retain(|a| a.mesh_scope().is_some_and(|m| m.mesh_id == sc.mesh_id));
            }
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "agents": agents,
            }))
        }

        "cancel_agent" => {
            let agent_id = str_arg(args, "agent_id")?;
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let _ = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::InterruptTurn {
                            request_id: req_id,
                            agent_id: agent_id.clone(),
                            preserve_queue: false,
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
            } else {
                rt.orchestrator.interrupt_agent(&agent_id).await?;
            }
            Ok(json!({ "ok": true, "agent_id": agent_id }))
        }

        "archive_agent" => {
            let agent_id = str_arg(args, "agent_id")?;
            if let Some(cid) = caller_agent_id {
                rt.finish_subs
                    .cancel_for_pair(cid, &agent_id, target_host.as_deref())
                    .await;
            }
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let _ = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::ArchiveAgent {
                            request_id: req_id,
                            agent_id: agent_id.clone(),
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
            } else {
                rt.finish_subs.cancel_for_caller(&agent_id).await;
                rt.orchestrator.archive_agent(&agent_id).await?;
            }
            Ok(json!({ "ok": true, "agent_id": agent_id, "archived": true }))
        }

        "reclaim_conversation" | "harvest_conversation" => {
            let agent_id = str_arg(args, "agent_id")?;
            let summary_note = opt_str(args, "summary_note");
            let append_to_board = args
                .get("append_to_workspace_board")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            if let Some(cid) = caller_agent_id {
                rt.finish_subs
                    .cancel_for_pair(cid, &agent_id, target_host.as_deref())
                    .await;
            }
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::HarvestConversation {
                            request_id: req_id,
                            agent_id: agent_id.clone(),
                            summary_note,
                            append_to_workspace_board: append_to_board,
                        },
                        Duration::from_secs(20),
                    )
                    .await?;
                return match resp {
                    WireMessage::ConversationHarvested {
                        agent_id,
                        workspace_id,
                        summary,
                        ..
                    } => Ok(json!({
                        "ok": true,
                        "host_id": remote_host_id,
                        "agent_id": agent_id,
                        "workspace_id": workspace_id,
                        "summary": summary,
                        "archived": true,
                    })),
                    WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
                    _ => anyhow::bail!("unexpected remote reply to reclaim_conversation"),
                };
            }
            rt.finish_subs.cancel_for_caller(&agent_id).await;
            let actor = caller
                .as_ref()
                .and_then(|c| c.handle.as_deref())
                .or(Some("router"));
            let (summary, workspace_id) = rt
                .orchestrator
                .harvest_conversation(&agent_id, summary_note, append_to_board, actor)
                .await?;
            Ok(json!({
                "ok": true,
                "host_id": rt.host_info.host_id,
                "agent_id": agent_id,
                "workspace_id": workspace_id,
                "summary": summary,
                "archived": true,
            }))
        }

        "kill_agent" => {
            let agent_id = str_arg(args, "agent_id")?;
            if let Some(cid) = caller_agent_id {
                rt.finish_subs
                    .cancel_for_pair(cid, &agent_id, target_host.as_deref())
                    .await;
            }
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let _ = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::DeleteAgent {
                            request_id: req_id,
                            agent_id: agent_id.clone(),
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
            } else {
                rt.finish_subs.cancel_for_caller(&agent_id).await;
                rt.orchestrator.kill_agent(&agent_id).await?;
            }
            Ok(json!({ "ok": true, "agent_id": agent_id, "killed": true }))
        }

        "update_agent" => {
            let agent_id = str_arg(args, "agent_id")?;
            let title = opt_str(args, "title");
            let model = opt_str(args, "model");
            let effort = opt_str(args, "effort").and_then(|s| ReasoningEffort::from_slug(&s));
            let fast_mode = args.get("fast_mode").and_then(|v| v.as_bool());
            let mode = match opt_str(args, "mode") {
                Some(raw) => Some(parse_runtime_session_mode(&raw)?),
                None => None,
            };
            if let Some(ref requested_mode) = mode {
                let account_default_mode = rt.orch_config.read().await.default_session_mode.clone();
                authorize_mode_mutation(
                    rt,
                    caller_agent_id,
                    caller.as_ref(),
                    target_host.as_deref(),
                    target_mesh_id.as_deref(),
                    &agent_id,
                    requested_mode,
                    account_default_mode,
                )
                .await?;
            } else {
                authorize_agent_ownership(
                    rt,
                    caller_agent_id,
                    caller.as_ref(),
                    target_host.as_deref(),
                    target_mesh_id.as_deref(),
                    &agent_id,
                    "agent_update_forbidden",
                )
                .await?;
            }
            let mut labels: Option<HashMap<String, String>> = args
                .get("labels")
                .and_then(|v| serde_json::from_value(v.clone()).ok());
            if let Some(ref mut map) = labels {
                crate::manager::strip_server_owned_agent_labels(map);
            }
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::UpdateAgent(Box::new(orbit_protocol::UpdateAgentRequest {
                        request_id: req_id,
                        agent_id: agent_id.clone(),
                        title,
                        model,
                        effort,
                        fast_mode,
                        mode,
                        labels,
                        handle: opt_str(args, "handle"),
                        task_summary: opt_str(args, "task_summary"),
                    })),
                    Duration::from_secs(15),
                )
                .await?;
                if let WireMessage::RpcError { message, .. } = resp {
                    anyhow::bail!("remote update_agent failed on `{remote_host_id}`: {message}");
                }
                return Ok(json!({ "ok": true, "agent_id": agent_id }));
            }
            let updated = Box::pin(rt.orchestrator.update_agent(
                &agent_id,
                title,
                model,
                effort,
                fast_mode,
                mode,
                labels,
                opt_str(args, "handle"),
                opt_str(args, "task_summary"),
            ))
            .await?;
            Ok(json!({ "agent": updated }))
        }

        "set_agent_mode" => {
            let agent_id = str_arg(args, "agent_id")?;
            let mode = parse_runtime_session_mode(&str_arg(args, "mode")?)?;
            let account_default_mode = rt.orch_config.read().await.default_session_mode.clone();
            authorize_mode_mutation(
                rt,
                caller_agent_id,
                caller.as_ref(),
                target_host.as_deref(),
                target_mesh_id.as_deref(),
                &agent_id,
                &mode,
                account_default_mode,
            )
            .await?;
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::SetSessionMode {
                        request_id: req_id,
                        agent_id: agent_id.clone(),
                        mode,
                    },
                    Duration::from_secs(15),
                )
                .await?;
                if let WireMessage::RpcError { message, .. } = resp {
                    anyhow::bail!("remote set_agent_mode failed on `{remote_host_id}`: {message}");
                }
            } else {
                Box::pin(rt.orchestrator.set_session_mode(&agent_id, mode)).await?;
            }
            Ok(json!({ "ok": true, "agent_id": agent_id }))
        }

        // ==================== WORKSPACES & SCRIPTS ====================
        "create_workspace" => {
            let source_cwd = opt_str(args, "source_cwd")
                .or_else(|| opt_str(args, "path"))
                .or_else(|| opt_str(args, "cwd"))
                .or_else(|| {
                    if target_host.is_none() {
                        caller.as_ref().map(|c| c.cwd.clone())
                    } else {
                        None
                    }
                })
                .ok_or_else(|| anyhow::anyhow!("`source_cwd` is required"))?;
            let isolation = match opt_str(args, "isolation").as_deref() {
                Some("worktree") => WorkspaceIsolation::Worktree,
                _ => {
                    if opt_str(args, "new_branch").is_some()
                        || opt_str(args, "branch").is_some()
                        || args.get("pr_number").is_some()
                    {
                        WorkspaceIsolation::Worktree
                    } else {
                        WorkspaceIsolation::Local
                    }
                }
            };
            let worktree_mode = parse_worktree_mode(opt_str(args, "worktree_mode").as_deref());
            let branch = opt_str(args, "new_branch").or_else(|| opt_str(args, "branch"));
            let base_ref = opt_str(args, "base_ref");
            let pr_number = args
                .get("pr_number")
                .and_then(|v| v.as_u64())
                .map(|n| n as u32);
            let title = opt_str(args, "title");
            let background = args
                .get("background")
                .and_then(|v| v.as_bool())
                .unwrap_or_else(|| caller.as_ref().is_some_and(|c| c.background));
            let parent_workspace_id = caller.as_ref().map(|c| c.workspace_id.clone());

            let ws = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::CreateWorkspace(Box::new(orbit_protocol::CreateWorkspaceRequest {
                            request_id: req_id,
                            source_cwd,
                            title,
                            worktree_branch: branch,
                            base_ref,
                            isolation,
                            worktree_mode,
                            pr_number,
                            parent_workspace_id: None,
                            background,
                            idempotency_key: opt_str(args, "idempotency_key"),
                            is_curated: Some(true),
                            mission_goal: opt_str(args, "mission_goal")
                                .or_else(|| opt_str(args, "goal")),
                            project_root: opt_str(args, "project_root"),
                        })),
                        Duration::from_secs(30),
                    )
                    .await?;
                match resp {
                    WireMessage::WorkspaceCreated { workspace, .. } => workspace,
                    WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
                    _ => anyhow::bail!("unexpected remote reply to create_workspace"),
                }
            } else {
                Box::new(rt.orchestrator
                    .create_workspace_v2(CreateWorkspaceSpec {
                        source_cwd,
                        title,
                        worktree_branch: branch,
                        base_ref,
                        isolation,
                        worktree_mode,
                        pr_number,
                        parent_workspace_id,
                        background,
                        project_root: opt_str(args, "project_root"),
                        mission_goal: opt_str(args, "mission_goal")
                            .or_else(|| opt_str(args, "goal")),
                        allow_reuse_existing: false,
                        is_curated: true,
                    })
                    .await?)
            };
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "workspace": ws,
            }))
        }

        "list_workspaces" => {
            let include_archived = args
                .get("include_archived")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let include_background = args
                .get("include_background")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let workspaces = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::ListWorkspaces {
                            request_id: req_id,
                            include_archived,
                            include_background,
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
                match resp {
                    WireMessage::WorkspacesSnapshot { workspaces, .. } => workspaces,
                    WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
                    _ => anyhow::bail!("unexpected remote reply"),
                }
            } else {
                rt.store
                    .list_workspaces_filtered(include_archived, include_background)?
            };
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "workspaces": workspaces,
            }))
        }

        "rename_workspace" => {
            let workspace_id = opt_str(args, "workspace_id")
                .or_else(|| caller.as_ref().map(|c| c.workspace_id.clone()))
                .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required"))?;
            let title = str_arg(args, "title")?;
            let ws = rt
                .orchestrator
                .rename_workspace(&workspace_id, &title)
                .await?;
            Ok(json!({ "workspace": ws }))
        }

        "update_workspace_goal" => {
            let workspace_id = opt_str(args, "workspace_id")
                .or_else(|| {
                    if target_host.is_none() {
                        caller.as_ref().map(|c| c.workspace_id.clone())
                    } else {
                        None
                    }
                })
                .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required"))?;
            let title = opt_str(args, "title");
            let goal = opt_str(args, "mission_goal")
                .or_else(|| opt_str(args, "new_goal"))
                .or_else(|| opt_str(args, "goal"));
            if title.is_none() && goal.is_none() {
                anyhow::bail!("supply `mission_goal` (or `title`) for `update_goal`");
            }
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::UpdateWorkspaceGoal {
                            request_id: req_id,
                            workspace_id: workspace_id.clone(),
                            title,
                            mission_goal: goal.clone(),
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
                if let WireMessage::RpcError { message, .. } = resp {
                    anyhow::bail!("{message}");
                }
                return Ok(json!({
                    "ok": true,
                    "host_id": remote_host_id,
                    "workspace_id": workspace_id,
                    "mission_goal": goal,
                }));
            }
            let ws = rt
                .orchestrator
                .update_workspace_goal(&workspace_id, title, goal)?;
            Ok(json!({
                "ok": true,
                "host_id": rt.host_info.host_id,
                "workspace": ws,
            }))
        }

        "reset_workspace_board" => {
            let workspace_id = opt_str(args, "workspace_id")
                .or_else(|| {
                    if target_host.is_none() {
                        caller.as_ref().map(|c| c.workspace_id.clone())
                    } else {
                        None
                    }
                })
                .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required"))?;
            let new_goal = opt_str(args, "new_goal")
                .or_else(|| opt_str(args, "mission_goal"))
                .or_else(|| opt_str(args, "goal"));
            let keep_notes = opt_str(args, "keep_notes");
            let updated_by = caller
                .as_ref()
                .and_then(|c| c.handle.clone())
                .or_else(|| opt_str(args, "updated_by"))
                .unwrap_or_else(|| "router".into());
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::ResetWorkspaceBoard {
                            request_id: req_id,
                            workspace_id: workspace_id.clone(),
                            new_goal,
                            keep_notes,
                            updated_by: Some(updated_by),
                        },
                        Duration::from_secs(20),
                    )
                    .await?;
                return match resp {
                    WireMessage::WorkspaceBoardSnapshot { board, .. } => Ok(json!({
                        "ok": true,
                        "host_id": remote_host_id,
                        "board": board,
                    })),
                    WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
                    _ => anyhow::bail!("unexpected remote reply to reset_workspace_board"),
                };
            }
            let board = rt.orchestrator.reset_workspace_board(
                &workspace_id,
                new_goal,
                keep_notes,
                Some(&updated_by),
                caller_agent_id,
            )?;
            Ok(json!({
                "ok": true,
                "host_id": rt.host_info.host_id,
                "board": board,
            }))
        }

        "archive_workspace" => {
            let workspace_id = str_arg(args, "workspace_id")?;
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let _ = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::ArchiveWorkspace {
                            request_id: req_id,
                            workspace_id: workspace_id.clone(),
                            keep_agents_unclassified: false,
                        },
                        Duration::from_secs(20),
                    )
                    .await?;
            } else {
                rt.orchestrator.archive_workspace(&workspace_id).await?;
            }
            Ok(json!({ "ok": true, "workspace_id": workspace_id, "archived": true }))
        }

        "handoff_worktree" => {
            let requested_ws_id = opt_str(args, "workspace_id");
            let requested_agent = opt_str(args, "agent_id");
            let fallback_ws_id = requested_ws_id
                .clone()
                .or_else(|| caller.as_ref().map(|c| c.workspace_id.clone()));

            let resolved_agent_id: Option<String> = if let Some(ref raw_ag) = requested_agent {
                if target_host.is_some() {
                    Some(raw_ag.clone())
                } else if let Ok(Some(exact)) = rt.store.get_agent(raw_ag) {
                    Some(exact.agent_id)
                } else if let Some(ref ws_ctx) = fallback_ws_id {
                    let resolved = rt
                        .orchestrator
                        .resolve_peer_in_workspace(ws_ctx, raw_ag)?
                        .ok_or_else(|| {
                            anyhow::anyhow!("peer `{raw_ag}` not found in workspace `{ws_ctx}`")
                        })?;
                    Some(resolved.agent_id)
                } else {
                    Some(raw_ag.clone())
                }
            } else if target_host.is_none()
                && caller.as_ref().is_some_and(|c| {
                    c.labels.contains_key("orbit.worktree_source_cwd")
                        && requested_ws_id
                            .as_deref()
                            .is_none_or(|ws| ws == c.workspace_id)
                })
            {
                caller_agent_id.map(ToOwned::to_owned)
            } else {
                None
            };

            let workspace_id = requested_ws_id
                .or_else(|| {
                    if target_host.is_none() {
                        resolved_agent_id
                            .as_deref()
                            .and_then(|aid| rt.store.get_agent(aid).ok().flatten())
                            .map(|a| a.workspace_id)
                    } else {
                        None
                    }
                })
                .or_else(|| caller.as_ref().map(|c| c.workspace_id.clone()))
                .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required"))?;

            let direction = match opt_str(args, "direction")
                .as_deref()
                .unwrap_or("worktree_to_local")
                .to_ascii_lowercase()
                .as_str()
            {
                "worktree_to_local" | "to_local" | "to-local" => {
                    WorktreeHandoffDirection::WorktreeToLocal
                }
                "local_to_worktree" | "to_worktree" | "to-worktree" => {
                    WorktreeHandoffDirection::LocalToWorktree
                }
                other => anyhow::bail!(
                    "invalid `direction` `{other}` (expected `worktree_to_local` or `local_to_worktree`)"
                ),
            };
            let mode = match opt_str(args, "mode")
                .as_deref()
                .unwrap_or("apply")
                .to_ascii_lowercase()
                .as_str()
            {
                "apply" => WorktreeHandoffMode::Apply,
                "move" => WorktreeHandoffMode::Move,
                other => anyhow::bail!("invalid `mode` `{other}` (expected `apply` or `move`)"),
            };
            let target_workspace_id = opt_str(args, "target_workspace_id");
            let include_committed = args
                .get("include_committed")
                .and_then(|v| v.as_bool())
                .unwrap_or(direction == WorktreeHandoffDirection::WorktreeToLocal);
            let dry_run = args
                .get("dry_run")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let branch = opt_str(args, "branch");
            let allow_three_way_conflicts = args
                .get("allow_three_way_conflicts")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);

            let resolved_host_id = target_host
                .clone()
                .unwrap_or_else(|| rt.host_info.host_id.clone());

            if dry_run {
                let preview = if let Some(ref remote_host_id) = target_host {
                    let req_id = Uuid::new_v4();
                    match send_scoped_peer_rpc(
                        rt,
                        target_mesh_id.as_deref(),
                        remote_host_id,
                            req_id,
                            WireMessage::PreviewWorktreeHandoff {
                                request_id: req_id,
                                workspace_id,
                                source_agent_id: resolved_agent_id.clone(),
                                direction,
                                target_workspace_id,
                                include_committed,
                            },
                            Duration::from_secs(30),
                        )
                        .await?
                    {
                        WireMessage::WorktreeHandoffPreviewResult { preview, .. } => preview,
                        WireMessage::RpcError { message, .. } => {
                            anyhow::bail!("remote host `{remote_host_id}` error: {message}");
                        }
                        _ => anyhow::bail!("unexpected remote reply to handoff_worktree preview"),
                    }
                } else {
                    Box::new(rt.orchestrator
                        .preview_worktree_handoff_with_agent(
                            &workspace_id,
                            resolved_agent_id.as_deref(),
                            direction,
                            target_workspace_id.as_deref(),
                            include_committed,
                        )
                        .await?)
                };
                return Ok(json!({
                    "host_id": resolved_host_id,
                    "dry_run": true,
                    "preview": preview,
                }));
            }

            let outcome = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::ExecuteWorktreeHandoff {
                            request_id: req_id,
                            workspace_id,
                            source_agent_id: resolved_agent_id,
                            direction,
                            mode,
                            target_workspace_id,
                            include_committed,
                            branch,
                            allow_three_way_conflicts,
                        },
                        Duration::from_secs(60),
                    )
                    .await?
                {
                    WireMessage::WorktreeHandoffExecuted { outcome, .. } => outcome,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}");
                    }
                    _ => anyhow::bail!("unexpected remote reply to handoff_worktree execute"),
                }
            } else {
                Box::new(rt.orchestrator
                    .execute_worktree_handoff(ExecuteWorktreeHandoffSpec {
                        workspace_id,
                        source_agent_id: resolved_agent_id,
                        direction,
                        mode,
                        target_workspace_id,
                        include_committed,
                        branch,
                        allow_three_way_conflicts,
                    })
                    .await?)
            };
            Ok(json!({
                "host_id": resolved_host_id,
                "dry_run": false,
                "outcome": outcome,
            }))
        }

        "list_workspace_scripts" => {
            let workspace_id = opt_str(args, "workspace_id")
                .or_else(|| caller.as_ref().map(|c| c.workspace_id.clone()))
                .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required"))?;
            let scripts = rt
                .orchestrator
                .list_workspace_scripts(&workspace_id)
                .await?;
            Ok(json!({ "workspace_id": workspace_id, "scripts": scripts }))
        }

        "start_workspace_script" => {
            let workspace_id = str_arg(args, "workspace_id")?;
            let script_name = str_arg(args, "script_name")?;
            let info = rt
                .orchestrator
                .start_workspace_script(&workspace_id, &script_name)
                .await?;
            Ok(json!({ "script": info }))
        }

        "stop_workspace_script" => {
            let workspace_id = str_arg(args, "workspace_id")?;
            let script_name = str_arg(args, "script_name")?;
            let info = rt
                .orchestrator
                .stop_workspace_script(&workspace_id, &script_name)
                .await?;
            Ok(json!({ "script": info }))
        }

        // ==================== TERMINALS ====================
        "list_terminals" => {
            let cwd_filter = opt_str(args, "cwd");
            let mut terms = rt.orchestrator.list_live_terminals().await;
            if let Some(ref c) = cwd_filter {
                terms.retain(|t| t.cwd == *c);
            }
            Ok(json!({ "terminals": terms }))
        }

        "create_terminal" => {
            let cwd = opt_str(args, "cwd")
                .or_else(|| caller.as_ref().map(|c| c.cwd.clone()))
                .unwrap_or_else(|| "~".to_string());
            let title = opt_str(args, "title");
            let cols = args.get("cols").and_then(|v| v.as_u64()).unwrap_or(120) as u16;
            let rows = args.get("rows").and_then(|v| v.as_u64()).unwrap_or(36) as u16;
            let initial_command = opt_str(args, "initial_command");
            let term = rt
                .orchestrator
                .create_terminal_with_command(
                    cwd,
                    title,
                    cols,
                    rows,
                    initial_command,
                    HashMap::new(),
                )
                .await?;
            Ok(json!({ "terminal": term }))
        }

        "capture_terminal" => {
            let terminal_id = str_arg(args, "terminal_id")?;
            let lines = args.get("lines").and_then(|v| v.as_u64()).map(|n| n as u32);
            let text = rt
                .orchestrator
                .capture_terminal_text(&terminal_id, lines)
                .await?;
            Ok(json!({ "terminal_id": terminal_id, "text": text }))
        }

        "send_terminal_keys" => {
            let terminal_id = str_arg(args, "terminal_id")?;
            let text = opt_str(args, "text");
            let keys: Vec<String> = args
                .get("keys")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(ToOwned::to_owned))
                        .collect()
                })
                .unwrap_or_default();
            rt.orchestrator
                .send_terminal_keys(&terminal_id, text.as_deref(), &keys)
                .await?;
            Ok(json!({ "ok": true, "terminal_id": terminal_id }))
        }

        "kill_terminal" => {
            let terminal_id = str_arg(args, "terminal_id")?;
            rt.orchestrator.kill_terminal(&terminal_id).await?;
            Ok(json!({ "ok": true, "terminal_id": terminal_id }))
        }

        // ==================== SCHEDULES & HEARTBEATS ====================
        "create_schedule" => {
            let name = str_arg(args, "name")?;
            let cron = str_arg(args, "cron")?;
            let prompt = str_arg(args, "prompt")?;
            let account_default_mode = rt.orch_config.read().await.default_session_mode.clone();
            let caller_ceiling = resolve_caller_authority_ceiling(
                caller_agent_id,
                caller.as_ref(),
                account_default_mode.clone(),
            )?;
            let caller_is_router = caller.as_ref().is_some_and(|c| c.is_personal_router());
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
            let (provider, inline_model) = if let Some(provider_raw) = opt_str(args, "provider") {
                parse_provider_and_model(&provider_raw)?
            } else if let Some(ref prof) = local_profile {
                (prof.provider, None)
            } else if caller_is_router
                && caller
                    .as_ref()
                    .is_some_and(|c| c.provider == ProviderKind::Acp)
            {
                (
                    pick_router_fallback_coding_provider(rt, target_mesh_id.as_deref(), None).await,
                    None,
                )
            } else if let Some(ref c) = caller {
                (c.provider, None)
            } else {
                (ProviderKind::ClaudeCode, None)
            };
            let resolved_acp_agent_id = opt_str(args, "acp_agent_id")
                .or_else(|| {
                    (provider == ProviderKind::Acp)
                        .then(|| local_profile.as_ref().and_then(|p| p.acp_agent_id.clone()))
                        .flatten()
                })
                .or_else(|| {
                    (provider == ProviderKind::Acp)
                        .then(|| caller.as_ref().and_then(|c| c.acp_agent_id.clone()))
                        .flatten()
                });
            let model = opt_str(args, "model")
                .or(inline_model)
                .or_else(|| local_profile.as_ref().and_then(|p| p.model.clone()));
            let effort = opt_str(args, "effort")
                .and_then(|s| ReasoningEffort::from_slug(&s))
                .or_else(|| local_profile.as_ref().and_then(|p| p.effort));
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
            let cwd = opt_str(args, "cwd")
                .or_else(|| caller.as_ref().map(|c| c.cwd.clone()))
                .ok_or_else(|| anyhow::anyhow!("`cwd` is required"))?;
            let max_runs = args
                .get("max_runs")
                .and_then(|v| v.as_u64())
                .map(|n| n as u32);
            let expires_at = opt_str(args, "expires_at")
                .and_then(|s| DateTime::parse_from_rfc3339(&s).ok())
                .map(|dt| dt.with_timezone(&Utc));
            let target = ScheduleTarget::NewAgent(ScheduleNewAgentConfig {
                cwd,
                workspace_id: opt_str(args, "workspace_id"),
                provider,
                acp_agent_id: resolved_acp_agent_id,
                model,
                effort,
                fast_mode: args
                    .get("fast_mode")
                    .and_then(|v| v.as_bool())
                    .unwrap_or_else(|| local_profile.as_ref().is_some_and(|p| p.fast_mode)),
                mode,
                mode_exact: true,
                profile_id,
                worktree: args
                    .get("worktree")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false),
                base_ref: opt_str(args, "base_ref"),
                archive_on_finish: true,
                background: args
                    .get("background")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false),
            });
            let sched = rt.scheduler.create_schedule_scoped(
                name,
                &cron,
                opt_str(args, "timezone"),
                prompt,
                target,
                max_runs,
                expires_at,
                caller_agent_id.map(ToOwned::to_owned),
                caller_scope.clone(),
            )?;
            Ok(json!({ "schedule": sched }))
        }

        "list_schedules" => {
            let include_completed = args
                .get("include_completed")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let mut all = rt.store.list_schedules(include_completed)?;
            if let Some(ref sc) = caller_scope {
                all.retain(|s| s.mesh_scope.as_ref().is_some_and(|m| m.mesh_id == sc.mesh_id));
            }
            Ok(json!({ "schedules": all }))
        }

        "inspect_schedule" => {
            let sid = str_arg(args, "schedule_id")?;
            let sched = ensure_schedule_visible_to_caller(rt, caller_scope.as_ref(), &sid)?;
            let runs = rt.store.list_schedule_runs(&sid, 20)?;
            Ok(json!({ "schedule": sched, "recent_runs": runs }))
        }

        "pause_schedule" => {
            let sid = str_arg(args, "schedule_id")?;
            ensure_schedule_visible_to_caller(rt, caller_scope.as_ref(), &sid)?;
            let s = rt
                .scheduler
                .set_schedule_status(&sid, ScheduleStatus::Paused)?;
            Ok(json!({ "schedule": s }))
        }

        "resume_schedule" => {
            let sid = str_arg(args, "schedule_id")?;
            ensure_schedule_visible_to_caller(rt, caller_scope.as_ref(), &sid)?;
            let s = rt
                .scheduler
                .set_schedule_status(&sid, ScheduleStatus::Active)?;
            Ok(json!({ "schedule": s }))
        }

        "update_schedule" => {
            let sid = str_arg(args, "schedule_id")?;
            ensure_schedule_visible_to_caller(rt, caller_scope.as_ref(), &sid)?;
            let expires_at = opt_str(args, "expires_at")
                .and_then(|s| DateTime::parse_from_rfc3339(&s).ok())
                .map(|dt| dt.with_timezone(&Utc));
            let timezone_update = match args.get("timezone") {
                None => None,
                Some(Value::String(s)) => Some(s.as_str()),
                Some(_) => anyhow::bail!("`timezone` must be a string"),
            };
            let s = rt.scheduler.update_schedule(
                &sid,
                opt_str(args, "name"),
                opt_str(args, "cron").as_deref(),
                timezone_update,
                opt_str(args, "prompt"),
                args.get("max_runs")
                    .and_then(|v| v.as_u64())
                    .map(|n| n as u32),
                expires_at,
                None,
            )?;
            Ok(json!({ "schedule": s }))
        }

        "schedule_logs" => {
            let sid = str_arg(args, "schedule_id")?;
            ensure_schedule_visible_to_caller(rt, caller_scope.as_ref(), &sid)?;
            let limit = args.get("limit").and_then(|v| v.as_u64()).unwrap_or(20) as usize;
            let runs = rt.store.list_schedule_runs(&sid, limit)?;
            Ok(json!({ "schedule_id": sid, "runs": runs }))
        }

        "run_schedule_once" => {
            let sid = str_arg(args, "schedule_id")?;
            ensure_schedule_visible_to_caller(rt, caller_scope.as_ref(), &sid)?;
            let run = rt.scheduler.run_once(&sid).await?;
            Ok(json!({ "run": run }))
        }

        "delete_schedule" => {
            let sid = str_arg(args, "schedule_id")?;
            ensure_schedule_visible_to_caller(rt, caller_scope.as_ref(), &sid)?;
            rt.scheduler.delete_schedule(&sid)?;
            Ok(json!({ "ok": true, "schedule_id": sid }))
        }

        "create_heartbeat" => {
            let target_agent = opt_str(args, "agent_id")
                .or_else(|| caller_agent_id.map(ToOwned::to_owned))
                .ok_or_else(|| {
                    anyhow::anyhow!(
                        "`create_heartbeat` requires an active caller agent or `agent_id`"
                    )
                })?;
            let cron = str_arg(args, "cron")?;
            let prompt = str_arg(args, "prompt")?;
            let name = opt_str(args, "name").unwrap_or_else(|| "Agent Heartbeat".to_string());
            let max_runs = args
                .get("max_runs")
                .and_then(|v| v.as_u64())
                .map(|n| n as u32);
            let expires_at = opt_str(args, "expires_at")
                .and_then(|s| DateTime::parse_from_rfc3339(&s).ok())
                .map(|dt| dt.with_timezone(&Utc));
            let hb = rt.scheduler.create_schedule_scoped(
                name,
                &cron,
                opt_str(args, "timezone"),
                prompt,
                ScheduleTarget::ExistingAgent {
                    agent_id: target_agent,
                },
                max_runs,
                expires_at,
                caller_agent_id.map(ToOwned::to_owned),
                caller_scope.clone(),
            )?;
            Ok(json!({ "heartbeat": hb }))
        }

        "delete_heartbeat" => {
            let hid = opt_str(args, "heartbeat_id")
                .or_else(|| opt_str(args, "schedule_id"))
                .ok_or_else(|| anyhow::anyhow!("`heartbeat_id` is required"))?;
            ensure_schedule_visible_to_caller(rt, caller_scope.as_ref(), &hid)?;
            rt.scheduler.delete_schedule(&hid)?;
            Ok(json!({ "ok": true, "heartbeat_id": hid }))
        }

        // ==================== ONE-SHOT CONDITIONAL TIMERS ====================
        "create_timer" => {
            let duration_seconds = args
                .get("duration_seconds")
                .and_then(|v| v.as_u64())
                .ok_or_else(|| anyhow::anyhow!("`duration_seconds` integer is required"))?;
            let prompt = str_arg(args, "prompt")?;
            let condition = match opt_str(args, "condition") {
                Some(raw) => raw
                    .parse::<orbit_protocol::TimerCondition>()
                    .map_err(|e| anyhow::anyhow!("{e}"))?,
                None => orbit_protocol::TimerCondition::Never,
            };
            if let Some(ref remote_host_id) = target_host {
                let target_agent = opt_str(args, "agent_id").ok_or_else(|| {
                    anyhow::anyhow!(
                        "`create_timer` requires an explicit `agent_id` when targeting a remote `host_id`"
                    )
                })?;
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::CreateConditionalTimer {
                            request_id: req_id,
                            agent_id: target_agent,
                            duration_seconds,
                            prompt,
                            condition,
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
                return match resp {
                    WireMessage::ConditionalTimerCreated { timer, .. } => {
                        Ok(json!({ "host_id": remote_host_id, "timer": timer }))
                    }
                    WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
                    other => anyhow::bail!("unexpected response from remote host: {other:?}"),
                };
            }
            let target_agent = opt_str(args, "agent_id")
                .or_else(|| caller_agent_id.map(ToOwned::to_owned))
                .ok_or_else(|| {
                    anyhow::anyhow!("`create_timer` requires an active caller agent or `agent_id`")
                })?;
            let timer = rt
                .conditional_timers
                .create_timer(&target_agent, duration_seconds, prompt, condition)
                .await?;
            Ok(json!({ "host_id": rt.host_info.host_id, "timer": timer }))
        }

        "list_timers" => {
            let include_resolved = args
                .get("include_resolved")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::ListConditionalTimers {
                            request_id: req_id,
                            agent_id: opt_str(args, "agent_id"),
                            include_resolved,
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
                return match resp {
                    WireMessage::ConditionalTimersSnapshot { timers, .. } => {
                        Ok(json!({ "host_id": remote_host_id, "timers": timers }))
                    }
                    WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
                    other => anyhow::bail!("unexpected response from remote host: {other:?}"),
                };
            }
            let target_agent =
                opt_str(args, "agent_id").or_else(|| caller_agent_id.map(ToOwned::to_owned));
            let timers = rt
                .conditional_timers
                .list_timers(target_agent.as_deref(), include_resolved)?;
            Ok(json!({ "host_id": rt.host_info.host_id, "timers": timers }))
        }

        "cancel_timer" => {
            let timer_id = str_arg(args, "timer_id")?;
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::CancelConditionalTimer {
                            request_id: req_id,
                            timer_id,
                        },
                        Duration::from_secs(15),
                    )
                    .await?;
                return match resp {
                    WireMessage::ConditionalTimerUpdated { timer, .. } => {
                        Ok(json!({ "host_id": remote_host_id, "timer": timer }))
                    }
                    WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
                    other => anyhow::bail!("unexpected response from remote host: {other:?}"),
                };
            }
            let timer = rt.conditional_timers.cancel_timer(&timer_id).await?;
            Ok(json!({ "host_id": rt.host_info.host_id, "timer": timer }))
        }

        // ==================== PROFILES / DISCOVERY / PERMISSIONS / HOSTS ====================
        "list_profiles" => {
            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::ListProfiles { request_id: req_id },
                        Duration::from_secs(15),
                    )
                    .await?;
                if let WireMessage::ProfilesSnapshot { profiles, .. } = resp {
                    return Ok(json!({ "host_id": remote_host_id, "profiles": profiles }));
                }
            }
            let profiles = rt.store.list_profiles()?;
            Ok(json!({ "host_id": rt.host_info.host_id, "profiles": profiles }))
        }

        "list_providers" => {
            let installed =
                tokio::task::spawn_blocking(orbit_providers::discover_installed_providers)
                    .await
                    .unwrap_or_default();
            let list: Vec<Value> = installed
                .into_iter()
                .map(|p| {
                    json!({
                        "provider": p.kind,
                        "display_name": p.kind.display_name(),
                        "binary": p.executable_path,
                        "transport": p.protocol_transport,
                        "modes": ["default", "auto", "plan", "accept_edits", "full_access"],
                    })
                })
                .collect();
            Ok(json!({ "host_id": rt.host_info.host_id, "providers": list }))
        }

        "list_models" => {
            let filter_provider = opt_str(args, "provider")
                .and_then(|s| parse_provider_and_model(&s).ok().map(|(p, _)| p));
            let catalogs = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let resp = send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                        req_id,
                        WireMessage::ListProviderModels {
                            request_id: req_id,
                            force_refresh: false,
                        },
                        Duration::from_secs(20),
                    )
                    .await?;
                match resp {
                    WireMessage::ProviderModelsSnapshot { catalogs, .. } => catalogs,
                    _ => Vec::new(),
                }
            } else {
                rt.get_or_probe_provider_catalogs(false).await
            };
            let filtered: Vec<_> = catalogs
                .into_iter()
                .filter(|c| filter_provider.is_none_or(|fp| fp == c.provider))
                .collect();
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "catalogs": filtered,
            }))
        }

        other => {
            Box::pin(execute_tool_inner_collab(
                rt,
                caller_agent_id,
                caller,
                caller_scope,
                target_mesh_id,
                target_host,
                other,
                args,
            ))
            .await
        }
    }
}
