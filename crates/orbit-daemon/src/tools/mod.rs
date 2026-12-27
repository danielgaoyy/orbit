//! Transport-neutral Orbit Orchestration Tool Catalog.
//!
//! Exposed to agents via the built-in MCP Server (`POST /mcp/agents`) and `orbit mcp` stdio bridge.
//! Exposes a compact Core Pack (13 tools, including `orbit_tool_search`) plus 7 deferred Capability
//! Packs (20 total composite tools) discovered and invoked on demand via `orbit_tool_search`.

mod dispatch_collab;
mod dispatch_core;
mod dispatch_ops;
mod registry;
#[cfg(test)]
mod tests;
mod wait_barrier;

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use anyhow::Context as _;
use chrono::{DateTime, Utc};
use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageKind, AgentProfile, AgentStatus, AgentSummary, McpToolPack,
    McpToolPolicy, MeshScope, ProviderKind, ReasoningEffort, SessionMode, TaskRouteDecision,
    TimelinePayload, ToolCallDetail, WireMessage, WorktreeCreateMode,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::manager::DaemonBroadcast;
use crate::messaging::AgentPromptSource;

use dispatch_collab::execute_tool_inner_collab;
use dispatch_core::execute_tool_inner;
use dispatch_ops::execute_tool_inner_ops;
pub use registry::{
    default_startup_mcp_packs, format_mcp_packs_label, is_read_only_mcp_invocation,
    list_tool_definitions, list_tool_definitions_for_caller, parse_mcp_packs_label,
    resolve_caller_policy, resolve_effective_packs,
};
use registry::{resolve_composite_dispatch, search_deferred_tools, tool_pack_for_canonical_name};
use wait_barrier::*;

pub const LABEL_MCP_PACKS: &str = "orbit.mcp_packs";

#[derive(Debug, Clone)]
pub struct ToolDefinition {
    pub name: &'static str,
    pub description: &'static str,
    pub input_schema: Value,
}

#[derive(Debug, Clone)]
pub(super) struct PackToolDefinition {
    pub(super) pack: McpToolPack,
    pub(super) def: ToolDefinition,
}

#[derive(Debug, Clone)]
pub struct ToolExecResult {
    pub is_error: bool,
    pub structured: Value,
    pub text: String,
}

impl ToolExecResult {
    pub fn ok(structured: Value) -> Self {
        let text = serde_json::to_string_pretty(&structured).unwrap_or_else(|_| "{}".into());
        Self {
            is_error: false,
            structured,
            text,
        }
    }

    pub fn err(message: impl Into<String>) -> Self {
        let msg = message.into();
        Self {
            is_error: true,
            structured: json!({ "error": msg }),
            text: msg,
        }
    }
}

#[derive(Debug)]
struct BoardCasConflictError {
    expected: u64,
    current_board: orbit_protocol::WorkspaceBoardSnapshot,
}

impl std::fmt::Display for BoardCasConflictError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "board_revision_conflict: expected revision {} but current revision is {}",
            self.expected, self.current_board.revision
        )
    }
}
impl std::error::Error for BoardCasConflictError {}

macro_rules! peer_rpc {
    ($ctx:expr, $host:expr, $secs:expr, |$rid:ident| $msg:expr => $pat:pat => $out:expr, $label:expr) => {{
        match $ctx.rpc($host, $secs, |$rid| $msg).await? {
            $pat => $out,
            ::orbit_protocol::WireMessage::RpcError { message, .. } => {
                ::anyhow::bail!("remote host `{}` error: {message}", $host)
            }
            _ => ::anyhow::bail!("unexpected remote reply to {}", $label),
        }
    }};
    (plain $ctx:expr, $host:expr, $secs:expr, |$rid:ident| $msg:expr => $pat:pat => $out:expr, $label:expr) => {{
        match $ctx.rpc($host, $secs, |$rid| $msg).await? {
            $pat => $out,
            ::orbit_protocol::WireMessage::RpcError { message, .. } => ::anyhow::bail!("{message}"),
            _ => ::anyhow::bail!("unexpected remote reply to {}", $label),
        }
    }};
}
pub(super) use peer_rpc;

#[derive(Clone, Copy)]
pub(super) struct ToolCtx<'a> {
    pub(super) rt: &'a Arc<DaemonRuntime>,
    pub(super) caller_id: Option<&'a str>,
    pub(super) caller: Option<&'a AgentSummary>,
    pub(super) scope: Option<&'a MeshScope>,
    pub(super) mesh: Option<&'a str>,
    pub(super) host: Option<&'a str>,
    pub(super) is_side_read_only: bool,
}

impl<'a> ToolCtx<'a> {
    pub(super) fn host_id(&self) -> String {
        self.host
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| self.rt.host_info.host_id.clone())
    }

    pub(super) fn is_router(&self) -> bool {
        self.caller.is_some_and(AgentSummary::is_personal_router)
    }

    pub(super) fn ws_id(&self, args: &Value) -> anyhow::Result<String> {
        opt_str(args, "workspace_id")
            .or_else(|| {
                self.host
                    .is_none()
                    .then(|| self.caller.map(|c| c.workspace_id.clone()))
                    .flatten()
            })
            .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required"))
    }

    pub(super) fn local_ws_id(&self, args: &Value) -> anyhow::Result<String> {
        opt_str(args, "workspace_id")
            .or_else(|| self.caller.map(|c| c.workspace_id.clone()))
            .ok_or_else(|| anyhow::anyhow!("`workspace_id` is required"))
    }

    pub(super) async fn rpc(
        &self,
        remote: &str,
        secs: u64,
        build: impl FnOnce(Uuid) -> WireMessage,
    ) -> anyhow::Result<WireMessage> {
        let rid = Uuid::new_v4();
        send_scoped_peer_rpc(
            self.rt,
            self.mesh,
            remote,
            rid,
            build(rid),
            Duration::from_secs(secs),
        )
        .await
    }

    pub(super) async fn rpc_ok(
        &self,
        remote: &str,
        secs: u64,
        build: impl FnOnce(Uuid) -> WireMessage,
    ) -> anyhow::Result<()> {
        if let WireMessage::RpcError { message, .. } = self.rpc(remote, secs, build).await? {
            anyhow::bail!("{message}");
        }
        Ok(())
    }

    pub(super) async fn fetch_remote_agents(
        &self,
        remote: &str,
        include_archived: bool,
        secs: u64,
    ) -> anyhow::Result<Vec<AgentSummary>> {
        fetch_remote_agents(self.rt, self.mesh, remote, include_archived, secs).await
    }

    pub(super) async fn update_remote_labels(
        &self,
        remote: &str,
        agent_id: String,
        labels: HashMap<String, String>,
    ) {
        let _ = self
            .rpc(remote, 10, |request_id| {
                WireMessage::UpdateAgent(Box::new(orbit_protocol::UpdateAgentRequest {
                    request_id,
                    agent_id,
                    title: None,
                    model: None,
                    effort: None,
                    fast_mode: None,
                    mode: None,
                    labels: Some(labels),
                    handle: None,
                    task_summary: None,
                }))
            })
            .await;
    }

    pub(super) async fn authorize_remote_control(
        &self,
        remote: &str,
        target_agent_id: &str,
    ) -> anyhow::Result<()> {
        authorize_remote_agent_control(self.rt, self.mesh, remote, self.caller_id, target_agent_id)
            .await
    }

    pub(super) async fn authorize_ownership(
        &self,
        target_agent_id: &str,
        error_code: &str,
    ) -> anyhow::Result<()> {
        let Some(cid) = self.caller_id else {
            return Ok(());
        };
        let Some(c) = self.caller else {
            anyhow::bail!("unknown_caller_agent: caller `{cid}` not found");
        };
        if c.is_personal_router() {
            return Ok(());
        }
        if let Some(remote) = self.host {
            let agents = self.fetch_remote_agents(remote, true, 15).await?;
            let owns = is_remote_worker_spawned_by_caller(
                &agents,
                remote,
                target_agent_id,
                cid,
                &self.rt.host_info.host_id,
            );
            anyhow::ensure!(
                owns,
                "{error_code}: caller `{cid}` can only modify workers it spawned; cannot modify unrelated remote agent `{target_agent_id}`"
            );
        } else if target_agent_id != cid
            && !is_worker_spawned_by_caller(
                &self.rt.store,
                &self.rt.host_info.host_id,
                target_agent_id,
                cid,
            )?
        {
            anyhow::bail!(
                "{error_code}: caller `{cid}` can only modify itself or workers it spawned; cannot modify unrelated agent `{target_agent_id}`"
            );
        }
        Ok(())
    }

    pub(super) async fn authorize_mode_mutation(
        &self,
        target_agent_id: &str,
        requested_mode: &SessionMode,
    ) -> anyhow::Result<()> {
        let Some(cid) = self.caller_id else {
            return Ok(());
        };
        let account_default = self
            .rt
            .orch_config
            .read()
            .await
            .default_session_mode
            .clone();
        let ceiling = resolve_caller_authority_ceiling(Some(cid), self.caller, account_default)?;
        if let Some(ref c_mode) = ceiling
            && !crate::workflows::session_mode_ceiling_allows(c_mode, requested_mode)
        {
            anyhow::bail!(
                "mode_escalation_denied: caller `{cid}` with ceiling `{c_mode:?}` cannot set agent `{target_agent_id}` to `{requested_mode:?}`"
            );
        }
        self.authorize_ownership(target_agent_id, "mode_change_forbidden")
            .await
    }

    pub(super) fn initial_prompt_source(&self, event: Option<&str>) -> Option<AgentPromptSource> {
        self.caller_id.map(|cid| AgentPromptSource {
            kind: AgentMessageKind::DirectMessage,
            source_agent_id: Some(cid.to_string()),
            source_host_id: Some(self.rt.host_info.host_id.clone()),
            source_title: self.caller.map(caller_display_title),
            event: event.map(ToOwned::to_owned),
            permission_context: None,
        })
    }

    pub(super) fn spawn_labels(
        &self,
        creates_primary: bool,
        workspace_helper: bool,
        route: Option<&TaskRouteDecision>,
    ) -> HashMap<String, String> {
        let mut labels = HashMap::new();
        if let Some(d) = route {
            labels.insert(orbit_protocol::LABEL_TASK_ROLE.into(), d.role.slug());
            if let Some(ref slot_id) = d.resolved_account_slot_id {
                labels.insert(
                    orbit_protocol::LABEL_ACCOUNT_SLOT_ID.into(),
                    slot_id.clone(),
                );
            }
        }
        if self.is_router()
            && let Some(cid) = self.caller_id
        {
            labels.insert(orbit_protocol::LABEL_ROUTED_BY_AGENT.into(), cid.into());
            labels.insert(
                orbit_protocol::LABEL_SESSION_TIER.into(),
                orbit_protocol::SESSION_TIER_CONVERSATION.into(),
            );
        } else if !creates_primary {
            labels.insert(
                orbit_protocol::LABEL_SESSION_TIER.into(),
                orbit_protocol::SESSION_TIER_SUBAGENT.into(),
            );
            if workspace_helper {
                labels.insert("orbit.workspace_helper".into(), "1".into());
            }
        }
        labels
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn attach_inline_wait(
        &self,
        child_agent_id: &str,
        min_settled_seq: Option<u64>,
        delivery_ack: Option<tokio::sync::oneshot::Receiver<Result<(), String>>>,
        explicit_notify: Option<bool>,
        require_parent_owner: bool,
        update_status: bool,
        args: &Value,
        notify_on_finish: &mut bool,
        result: &mut Value,
    ) -> anyhow::Result<()> {
        let (barrier, reg_fallback) = Box::pin(run_inline_wait_with_fallback(
            self.rt,
            self.caller_id,
            self.mesh,
            self.host,
            child_agent_id,
            min_settled_seq,
            delivery_ack,
            explicit_notify,
            require_parent_owner,
            args,
        ))
        .await?;
        if reg_fallback {
            *notify_on_finish = true;
            if let Some(obj) = result.as_object_mut() {
                obj.insert("notify_on_finish".into(), Value::Bool(true));
            }
        }
        let timed_out = barrier["timed_out"].as_bool() == Some(true);
        let pending_count = barrier["pending_count"].as_u64().unwrap_or(0);
        let broken_on_perm = barrier["broken_on_permission"].as_bool() == Some(true);
        let barrier_next_step = barrier
            .get("next_step")
            .and_then(Value::as_str)
            .map(ToOwned::to_owned);
        merge_inline_wait_fields(result, barrier, update_status);
        if broken_on_perm {
            attach_next_step(result, PERMISSION_NEXT_STEP);
        } else if timed_out && pending_count > 0 {
            if let Some(step) = barrier_next_step {
                attach_next_step(result, &step);
            } else if *notify_on_finish && self.caller_id.is_some() {
                attach_next_step(result, INLINE_WAIT_TIMEOUT_ASYNC_NEXT_STEP);
            } else {
                let wait_call = format_wait_call(&[child_agent_id], self.host, self.mesh);
                attach_next_step(
                    result,
                    &format!(
                        "Inline wait timed out while the agent is still running without async finish notification. Do NOT poll status in a tight loop — call `{wait_call}` once to continue waiting."
                    ),
                );
            }
        }
        Ok(())
    }

    pub(super) async fn enforce_subagent_depth_limit(&self) -> anyhow::Result<()> {
        let Some(cid) = self.caller_id else {
            return Ok(());
        };
        enforce_subagent_depth_limit_for_caller(
            &self.rt.store,
            &self.rt.orch_config,
            cid,
            self.is_router(),
        )
        .await
    }

    pub(super) async fn resolve_spawn_config(
        &self,
        args: &Value,
        allow_remote: bool,
        route_cwd_opt: Option<Option<&str>>,
        fallback_claude: bool,
    ) -> anyhow::Result<ResolvedSpawnConfig> {
        let remote_host = allow_remote.then_some(self.host).flatten();
        let account_default = self
            .rt
            .orch_config
            .read()
            .await
            .default_session_mode
            .clone();
        let caller_ceiling =
            resolve_caller_authority_ceiling(self.caller_id, self.caller, account_default.clone())?;
        let profile_id = opt_str_any(args, &["profile_id", "profile"]);
        let profile = match (remote_host, profile_id.as_deref()) {
            (Some(remote), Some(pid)) => {
                let resp = self
                    .rpc(remote, 10, |request_id| WireMessage::ListProfiles {
                        request_id,
                    })
                    .await
                    .with_context(|| {
                        format!("failed to resolve profile `{pid}` on remote host `{remote}`")
                    })?;
                let profiles = match resp {
                    WireMessage::ProfilesSnapshot { profiles, .. } => profiles,
                    WireMessage::RpcError { message, .. } => anyhow::bail!(
                        "failed to resolve profile `{pid}` on remote host `{remote}`: {message}"
                    ),
                    other => anyhow::bail!(
                        "unexpected reply while resolving profile `{pid}` on remote host `{remote}`: {other:?}"
                    ),
                };
                Some(
                    profiles
                        .into_iter()
                        .find(|p| p.profile_id == pid || p.name == pid)
                        .ok_or_else(|| {
                            anyhow::anyhow!("profile `{pid}` not found on remote host `{remote}`")
                        })?,
                )
            }
            (None, Some(pid)) => Some(lookup_local_profile(&self.rt.store, pid)?),
            (_, None) => None,
        };

        let task_route_decision = if let Some(route_cwd) = route_cwd_opt
            && let Some(role_raw) = opt_str_any(args, &["task_type", "task_role"])
        {
            let prompt = opt_str_any(args, &["initial_prompt", "prompt"]).unwrap_or_default();
            let d = self
                .rt
                .resolve_task_route_for_runtime(
                    &prompt,
                    Some(orbit_protocol::TaskRole::from_slug_or_custom(&role_raw)),
                    route_cwd,
                    None,
                    None,
                    None,
                    None,
                    self.caller.map(|c| c.provider),
                    self.caller.and_then(|c| c.model.as_deref()),
                    None,
                )
                .await;
            if let Some(ref blocked) = d.blocked_reason {
                anyhow::bail!("{blocked}");
            }
            Some(d)
        } else {
            None
        };

        let (provider, inline_model) = if let Some(p_raw) = opt_str(args, "provider") {
            parse_provider_and_model(&p_raw)?
        } else if let Some(ref prof) = profile {
            (prof.provider, None)
        } else if let Some(routed) = task_route_decision
            .as_ref()
            .and_then(|d| d.resolved_provider)
        {
            (routed, None)
        } else if self.is_router() && self.caller.is_some_and(|c| c.provider == ProviderKind::Acp) {
            (
                pick_router_fallback_coding_provider(self.rt, self.mesh, remote_host).await,
                None,
            )
        } else if let Some(c) = self.caller {
            (c.provider, None)
        } else if fallback_claude {
            (ProviderKind::ClaudeCode, None)
        } else {
            anyhow::bail!("missing required string argument `provider` (or supply `profile_id`)");
        };

        let acp_agent_id = opt_str(args, "acp_agent_id").or_else(|| {
            (provider == ProviderKind::Acp)
                .then(|| {
                    profile
                        .as_ref()
                        .and_then(|p| p.acp_agent_id.clone())
                        .or_else(|| self.caller.and_then(|c| c.acp_agent_id.clone()))
                })
                .flatten()
        });
        let model = opt_str(args, "model")
            .or(inline_model)
            .or_else(|| profile.as_ref().and_then(|p| p.model.clone()))
            .or_else(|| {
                task_route_decision
                    .as_ref()
                    .and_then(|d| d.resolved_model.clone())
            });
        let effort = opt_str(args, "effort")
            .and_then(|s| ReasoningEffort::from_slug(&s))
            .or_else(|| profile.as_ref().and_then(|p| p.effort))
            .or_else(|| task_route_decision.as_ref().and_then(|d| d.resolved_effort));
        let explicit_mode = parse_spawn_mode_arg(opt_str(args, "mode").as_deref());
        let resolved_mode = resolve_spawned_session_mode(
            explicit_mode.clone(),
            profile.as_ref().map(|p| p.mode.clone()),
            self.caller,
            account_default,
        );
        let mode =
            enforce_spawn_mode_authority(&explicit_mode, resolved_mode, caller_ceiling.as_ref())?;

        Ok(ResolvedSpawnConfig {
            provider,
            acp_agent_id,
            model,
            effort,
            fast_mode: opt_bool(args, "fast_mode"),
            mode,
            profile_id,
            profile,
            task_route_decision,
        })
    }
}

pub(super) struct ResolvedSpawnConfig {
    pub(super) provider: ProviderKind,
    pub(super) acp_agent_id: Option<String>,
    pub(super) model: Option<String>,
    pub(super) effort: Option<ReasoningEffort>,
    pub(super) fast_mode: Option<bool>,
    pub(super) mode: SessionMode,
    pub(super) profile_id: Option<String>,
    pub(super) profile: Option<AgentProfile>,
    pub(super) task_route_decision: Option<TaskRouteDecision>,
}

async fn pick_router_fallback_coding_provider(
    rt: &Arc<DaemonRuntime>,
    target_mesh_id: Option<&str>,
    target_host: Option<&str>,
) -> ProviderKind {
    const PREFERRED: [ProviderKind; 4] = [
        ProviderKind::ClaudeCode,
        ProviderKind::Codex,
        ProviderKind::Antigravity,
        ProviderKind::Pi,
    ];
    if let Some(remote_host_id) = target_host {
        let summaries = if let Some(mid) = target_mesh_id {
            rt.connected_hosts.list_summaries_for_mesh(mid).await
        } else {
            rt.connected_hosts.list_summaries().await
        };
        if let Some(remote) = summaries
            .iter()
            .find(|h| h.host_id.as_deref() == Some(remote_host_id))
            && !remote.available_providers.is_empty()
            && let Some(found) = PREFERRED
                .iter()
                .copied()
                .find(|p| remote.available_providers.contains(p))
        {
            return found;
        }
        return ProviderKind::ClaudeCode;
    }
    PREFERRED
        .into_iter()
        .find(|p| orbit_providers::find_provider_executable(*p).is_some())
        .unwrap_or(ProviderKind::Acp)
}

async fn emit_caller_warning_notice(
    runtime: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    message: String,
) {
    let Some(cid) = caller_agent_id else {
        return;
    };
    let notice = TimelinePayload::Notice {
        level: "warning".into(),
        message,
    };
    let (store, cid_owned) = (Arc::clone(&runtime.store), cid.to_string());
    if let Ok(Ok((saved_ev, true))) = tokio::task::spawn_blocking(move || {
        store.append_timeline_event_deduped(&cid_owned, 1, None, notice)
    })
    .await
    {
        let _ = runtime
            .orchestrator
            .broadcast_tx
            .send(DaemonBroadcast::TimelineLive(saved_ev.into()));
    }
}

/// Execute any Orbit orchestration tool by name with caller scoping & policy checks.
pub async fn execute_tool(
    runtime: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    name: &str,
    args: Value,
) -> ToolExecResult {
    execute_tool_with_context(
        runtime,
        caller_agent_id,
        name,
        args,
        &crate::hooks::HookOriginContext::default(),
    )
    .await
}

/// Execute any Orbit orchestration tool with verified hook-origin provenance.
pub async fn execute_tool_with_context(
    runtime: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    name: &str,
    args: Value,
    hook_origin: &crate::hooks::HookOriginContext,
) -> ToolExecResult {
    execute_tool_with_scope_and_context(runtime, caller_agent_id, false, name, args, hook_origin)
        .await
}

/// Execute any Orbit orchestration tool with verified caller scope (`is_side_read_only` for `/btw`)
/// and hook-origin provenance.
pub async fn execute_tool_with_scope_and_context(
    runtime: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    is_side_read_only: bool,
    name: &str,
    args: Value,
    hook_origin: &crate::hooks::HookOriginContext,
) -> ToolExecResult {
    Box::pin(execute_tool_with_context_inner(
        runtime,
        caller_agent_id,
        is_side_read_only,
        name,
        args,
        hook_origin,
    ))
    .await
}

async fn execute_tool_with_context_inner(
    runtime: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    is_side_read_only: bool,
    name: &str,
    args: Value,
    hook_origin: &crate::hooks::HookOriginContext,
) -> ToolExecResult {
    let (policy, caller) = match caller_agent_id {
        None => (McpToolPolicy::default(), None),
        Some(cid) => {
            let (store, cid_owned) = (Arc::clone(&runtime.store), cid.to_string());
            tokio::task::spawn_blocking(move || {
                let ag = store.get_agent(&cid_owned).ok().flatten();
                let pol = ag
                    .as_ref()
                    .and_then(|a| a.profile_id.as_deref())
                    .and_then(|pid| store.get_profile(pid).ok().flatten())
                    .map(|p| p.mcp_policy)
                    .unwrap_or_default();
                (pol, ag)
            })
            .await
            .unwrap_or_else(|_| (McpToolPolicy::default(), None))
        }
    };
    if !policy.enabled || policy.disabled_tools.iter().any(|d| d == name) {
        return ToolExecResult::err(format!(
            "tool `{name}` is disabled by this agent's profile policy"
        ));
    }

    if name == "orbit_tool_search"
        && opt_str(&args, "action").is_some_and(|a| a.eq_ignore_ascii_case("call"))
    {
        let Some(target_tool) = opt_str(&args, "tool") else {
            return ToolExecResult::err(
                "missing required parameter `tool` for `orbit_tool_search(action=\"call\")`",
            );
        };
        if target_tool == "orbit_tool_search" {
            return ToolExecResult::err("recursive `orbit_tool_search` invocation is not allowed");
        }
        let target_args = match parse_json_object_arg(&args, "arguments") {
            Ok(v) => v,
            Err(e) => return ToolExecResult::err(e.to_string()),
        };
        return Box::pin(execute_tool_with_scope_and_context(
            runtime,
            caller_agent_id,
            is_side_read_only,
            &target_tool,
            target_args,
            hook_origin,
        ))
        .await;
    }

    let resolved = match resolve_composite_dispatch(name, &args) {
        Ok("") => name.to_string(),
        Ok(mapped) => mapped.to_string(),
        Err(e) => return ToolExecResult::err(e.to_string()),
    };
    if policy.disabled_tools.iter().any(|d| d == &resolved) {
        return ToolExecResult::err(format!(
            "tool `{resolved}` is disabled by this agent's profile policy"
        ));
    }
    let pack = tool_pack_for_canonical_name(&resolved);
    if policy.disabled_packs.contains(&pack)
        || policy
            .enabled_packs
            .as_ref()
            .is_some_and(|allowed| !allowed.contains(&pack))
    {
        return ToolExecResult::err(format!(
            "tool pack `{}` for `{resolved}` is disabled by this agent's profile policy",
            pack.slug()
        ));
    }

    let hook_cwd = caller.as_ref().map(|c| PathBuf::from(&c.cwd));
    let provider_slug = caller.as_ref().map(|c| c.provider.slug().to_string());
    let mut hook_targets = vec![resolved.clone()];
    if name != resolved {
        hook_targets.push(name.to_string());
    }
    let skip_rule_id = hook_origin
        .from_hook
        .then_some(hook_origin.origin_rule_id.as_deref())
        .flatten();
    let pre_payload = json!({
        "event": "pre_tool_use", "agent_id": caller_agent_id,
        "workspace_id": caller.as_ref().map(|c| c.workspace_id.as_str()),
        "cwd": hook_cwd.as_ref().map(|p| p.to_string_lossy().to_string()),
        "tool_name": &resolved, "raw_tool_name": name, "tool_input": &args,
        "tool_detail": { "kind": "mcp", "tool_name": &resolved, "arguments": &args },
        "provider": provider_slug.as_deref(),
    });
    let pre = runtime
        .hooks
        .dispatch_event_with_options(
            orbit_protocol::HookEventKind::PreToolUse,
            hook_cwd.as_deref(),
            &hook_targets,
            pre_payload,
            skip_rule_id,
        )
        .await;
    if pre.decision == orbit_protocol::HookDecision::Block {
        let hook_name = pre
            .blocking_hook_name
            .as_deref()
            .unwrap_or("lifecycle hook");
        let reason = pre
            .reason
            .as_deref()
            .unwrap_or("blocked by PreToolUse hook");
        emit_caller_warning_notice(
            runtime,
            caller_agent_id,
            format!("PreToolUse hook `{hook_name}` blocked `{resolved}`: {reason}"),
        )
        .await;
        return ToolExecResult::err(format!(
            "Tool `{resolved}` blocked by PreToolUse hook `{hook_name}`: {reason}"
        ));
    }

    let effective_args = match pre.updated_input {
        Some(updated) if updated.is_object() => updated,
        Some(_) => {
            let reason =
                "PreToolUse hook returned malformed non-object `updated_input` (fail-closed)";
            emit_caller_warning_notice(
                runtime,
                caller_agent_id,
                format!("Blocked `{resolved}`: {reason}"),
            )
            .await;
            return ToolExecResult::err(format!("Tool `{resolved}` blocked: {reason}"));
        }
        None => args,
    };

    let exec_result = match Box::pin(execute_tool_inner(
        runtime,
        caller_agent_id,
        is_side_read_only,
        &resolved,
        &effective_args,
    ))
    .await
    {
        Ok(val) => ToolExecResult::ok(val),
        Err(e) => {
            if let Some(cas) = e.downcast_ref::<BoardCasConflictError>() {
                let structured = json!({
                    "error": cas.to_string(), "conflict": true,
                    "expected_revision": cas.expected,
                    "current_revision": cas.current_board.revision,
                    "current_board": cas.current_board,
                });
                let text =
                    serde_json::to_string_pretty(&structured).unwrap_or_else(|_| e.to_string());
                ToolExecResult {
                    is_error: true,
                    structured,
                    text,
                }
            } else {
                ToolExecResult::err(e.to_string())
            }
        }
    };

    if !hook_origin.from_hook {
        let post_payload = json!({
            "event": "post_tool_use", "agent_id": caller_agent_id,
            "workspace_id": caller.as_ref().map(|c| c.workspace_id.as_str()),
            "cwd": hook_cwd.as_ref().map(|p| p.to_string_lossy().to_string()),
            "provider": provider_slug.as_deref(), "tool_name": &resolved, "raw_tool_name": name,
            "status": if exec_result.is_error { "failed" } else { "completed" },
            "exit_code": if exec_result.is_error { Some(1) } else { Some(0) },
            "output_preview": crate::hooks::truncate_hook_preview(&exec_result.text, 2048),
            "modified_files": Vec::<String>::new(),
        });
        let _ = runtime.hooks.dispatch_event_async_with_targets(
            orbit_protocol::HookEventKind::PostToolUse,
            hook_cwd,
            hook_targets,
            post_payload,
        );
    }
    exec_result
}

pub(super) fn send_scoped_peer_rpc<'a>(
    rt: &'a DaemonRuntime,
    target_mesh_id: Option<&'a str>,
    target_host_id: &'a str,
    request_id: Uuid,
    msg: WireMessage,
    timeout: Duration,
) -> std::pin::Pin<Box<dyn std::future::Future<Output = anyhow::Result<WireMessage>> + Send + 'a>> {
    Box::pin(async move {
        let mesh_id = rt
            .connected_hosts
            .resolve_effective_mesh_id(target_mesh_id)?;
        rt.connected_hosts
            .send_rpc_in_mesh(&mesh_id, target_host_id, request_id, msg, timeout)
            .await
    })
}

pub(super) fn send_agent_scoped_rpc<'a>(
    rt: &'a DaemonRuntime,
    target_mesh_id: Option<&'a str>,
    caller_agent_id: Option<&'a str>,
    target_host_id: &'a str,
    request_id: Uuid,
    msg: WireMessage,
    timeout: Duration,
) -> std::pin::Pin<Box<dyn std::future::Future<Output = anyhow::Result<WireMessage>> + Send + 'a>> {
    Box::pin(async move {
        let caller_scope = caller_agent_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .and_then(|id| rt.store.get_agent(id).ok().flatten())
            .and_then(|ag| ag.mesh_scope());
        let requested_mid = target_mesh_id.map(str::trim).filter(|s| !s.is_empty());
        if let Some(ref sc) = caller_scope {
            if let Some(req_mid) = requested_mid {
                anyhow::ensure!(
                    req_mid == sc.mesh_id,
                    "mesh_scope_forbidden: caller is bound to mesh `{}` and cannot access mesh `{req_mid}`",
                    sc.mesh_id
                );
            }
            anyhow::ensure!(
                sc.allows_host(target_host_id),
                "mesh_scope violation: host `{target_host_id}` is not permitted in mesh `{}`",
                sc.mesh_id
            );
        }
        let eff_req = caller_scope
            .as_ref()
            .map(|s| s.mesh_id.as_str())
            .or(requested_mid);
        let mesh_id = rt.connected_hosts.resolve_effective_mesh_id(eff_req)?;
        rt.connected_hosts
            .send_rpc_in_mesh(&mesh_id, target_host_id, request_id, msg, timeout)
            .await
    })
}

pub(super) async fn fetch_remote_agents(
    rt: &DaemonRuntime,
    mesh_id: Option<&str>,
    remote_host_id: &str,
    include_archived: bool,
    timeout_secs: u64,
) -> anyhow::Result<Vec<AgentSummary>> {
    let request_id = Uuid::new_v4();
    match send_scoped_peer_rpc(
        rt,
        mesh_id,
        remote_host_id,
        request_id,
        WireMessage::ListAgents {
            request_id,
            workspace_id: None,
            include_archived,
            include_background: true,
            parent_agent_id: None,
        },
        Duration::from_secs(timeout_secs),
    )
    .await?
    {
        WireMessage::AgentsSnapshot { agents, .. } => Ok(agents),
        WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
        _ => anyhow::bail!("unexpected remote reply to ListAgents"),
    }
}

fn ensure_schedule_visible_to_caller(
    rt: &DaemonRuntime,
    caller_scope: Option<&MeshScope>,
    schedule_id: &str,
) -> anyhow::Result<orbit_protocol::ScheduleSpec> {
    let sched = rt
        .store
        .get_schedule(schedule_id)?
        .ok_or_else(|| anyhow::anyhow!("schedule `{schedule_id}` not found"))?;
    if let Some(sc) = caller_scope
        && sched
            .mesh_scope
            .as_ref()
            .is_none_or(|m| m.mesh_id != sc.mesh_id)
    {
        anyhow::bail!(
            "mesh_scope violation: schedule `{schedule_id}` is outside mesh `{}`",
            sc.mesh_id
        );
    }
    Ok(sched)
}

async fn authorize_remote_agent_control(
    rt: &DaemonRuntime,
    target_mesh_id: Option<&str>,
    remote_host_id: &str,
    caller_agent_id: Option<&str>,
    target_agent_id: &str,
) -> anyhow::Result<()> {
    let Some(caller_id) = caller_agent_id.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(());
    };
    let caller_scope = rt
        .store
        .get_agent(caller_id)
        .ok()
        .flatten()
        .and_then(|a| a.mesh_scope());
    let req_id = Uuid::new_v4();
    let agents = match send_agent_scoped_rpc(
        rt,
        target_mesh_id,
        Some(caller_id),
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
    .await?
    {
        WireMessage::AgentsSnapshot { agents, .. } => agents,
        WireMessage::RpcError { message, .. } => {
            anyhow::bail!("remote host `{remote_host_id}` error: {message}")
        }
        _ => anyhow::bail!("unexpected remote reply while verifying agent ownership"),
    };
    let target = agents
        .into_iter()
        .find(|a| a.agent_id == target_agent_id)
        .ok_or_else(|| {
            anyhow::anyhow!("target agent `{target_agent_id}` not found on host `{remote_host_id}`")
        })?;
    if let Some(ref sc) = caller_scope
        && target
            .mesh_scope()
            .is_none_or(|tm| tm.mesh_id != sc.mesh_id)
    {
        anyhow::bail!(
            "mesh_scope violation: target agent `{target_agent_id}` on host `{remote_host_id}` is outside mesh `{}`",
            sc.mesh_id
        );
    }
    if (target.parent_agent_id.as_deref() == Some(caller_id)
        && target.parent_host_id.as_deref() == Some(rt.host_info.host_id.as_str()))
        || rt
            .personal_router
            .is_authorized_global_router(caller_id, true)
            .await
    {
        return Ok(());
    }
    anyhow::bail!(
        "caller agent `{caller_id}` is not authorized to control remote agent `{target_agent_id}` on host `{remote_host_id}`"
    )
}

async fn resolve_target_host_id(
    rt: &DaemonRuntime,
    caller_scope: Option<&MeshScope>,
    requested: Option<&str>,
) -> anyhow::Result<Option<(String, String)>> {
    let Some(raw) = requested.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(None);
    };
    if raw == rt.host_info.host_id
        || raw.eq_ignore_ascii_case("self")
        || raw.eq_ignore_ascii_case("local")
    {
        return Ok(None);
    }
    let mesh_id = rt
        .connected_hosts
        .resolve_effective_mesh_id(caller_scope.map(|s| s.mesh_id.as_str()))?;
    if let Some(resolved) = rt
        .connected_hosts
        .resolve_host_id_for_scope(caller_scope, raw)
        .await?
    {
        return Ok(Some((mesh_id, resolved)));
    }
    anyhow::bail!(
        "connected host `{raw}` not found or disabled in mesh `{mesh_id}` (call `list_hosts` to inspect available hosts)"
    )
}

// ==================== ARG EXTRACTION & CALLER HELPERS ====================

fn str_arg(args: &Value, key: &str) -> anyhow::Result<String> {
    opt_str(args, key).ok_or_else(|| anyhow::anyhow!("missing required parameter `{key}`"))
}
fn opt_str(args: &Value, key: &str) -> Option<String> {
    args.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}
fn opt_str_any(args: &Value, keys: &[&str]) -> Option<String> {
    keys.iter().find_map(|k| opt_str(args, k))
}
fn opt_bool(args: &Value, key: &str) -> Option<bool> {
    args.get(key).and_then(Value::as_bool)
}
fn bool_or(args: &Value, key: &str, default: bool) -> bool {
    opt_bool(args, key).unwrap_or(default)
}
fn opt_u64(args: &Value, key: &str) -> Option<u64> {
    args.get(key).and_then(Value::as_u64)
}
fn opt_u32(args: &Value, key: &str) -> Option<u32> {
    opt_u64(args, key).and_then(|v| u32::try_from(v).ok())
}
fn opt_f64(args: &Value, key: &str) -> Option<f64> {
    args.get(key).and_then(Value::as_f64)
}
fn str_list(args: &Value, key: &str) -> Vec<String> {
    args.get(key)
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(ToOwned::to_owned))
                .collect()
        })
        .unwrap_or_default()
}
fn opt_rfc3339(args: &Value, key: &str) -> Option<DateTime<Utc>> {
    opt_str(args, key)
        .and_then(|s| DateTime::parse_from_rfc3339(&s).ok())
        .map(|dt| dt.with_timezone(&Utc))
}

pub(super) fn parse_json_object_arg(args: &Value, key: &str) -> anyhow::Result<Value> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(json!({})),
        Some(Value::Object(map)) => Ok(Value::Object(map.clone())),
        Some(Value::String(raw)) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                return Ok(json!({}));
            }
            match serde_json::from_str::<Value>(trimmed) {
                Ok(Value::Object(map)) => Ok(Value::Object(map)),
                Ok(_) => anyhow::bail!("`{key}` JSON must decode to a JSON object"),
                Err(e) => anyhow::bail!("invalid JSON in `{key}`: {e}"),
            }
        }
        Some(_) => anyhow::bail!("`{key}` must be a JSON-encoded object string or JSON object"),
    }
}

fn caller_display_title(c: &AgentSummary) -> String {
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
}

fn lookup_local_profile(
    store: &orbit_store::OrbitStore,
    pid: &str,
) -> anyhow::Result<AgentProfile> {
    match store.get_profile(pid)? {
        Some(p) => Ok(p),
        None => store
            .get_profile_by_name(pid)?
            .ok_or_else(|| anyhow::anyhow!("profile `{pid}` not found")),
    }
}

fn resolve_wait_notify(args: &Value, caller_agent_id: Option<&str>) -> (bool, Option<bool>, bool) {
    let wait = bool_or(args, "wait", false);
    let explicit = opt_bool(args, "notify_on_finish");
    let notify = explicit.unwrap_or(!wait && caller_agent_id.is_some());
    (wait, explicit, notify)
}

pub(super) const PERMISSION_NEXT_STEP: &str = "Agent is awaiting tool permission. Inspect `pending_permissions` and call `orbit_control(action=\"respond_permission\", ...)` if safe and aligned with scope, or escalate to the user.";

pub(super) const INLINE_WAIT_TIMEOUT_ASYNC_NEXT_STEP: &str = "Inline wait checkpoint reached while the agent is still running (NOT killed); async finish notification is active (`notify_on_finish=true`). Do NOT kill an active worker or poll `orbit_agent(status/activity)` in a loop — end your turn now (call no more tools) and Orbit will automatically wake you with the result when it finishes.";

pub(super) fn attach_next_step(result: &mut Value, next_step: &str) {
    if let Some(obj) = result.as_object_mut() {
        obj.insert("next_step".into(), Value::String(next_step.to_string()));
    }
}

pub(super) fn format_wait_call(
    agent_ids: &[&str],
    target_host: Option<&str>,
    target_mesh: Option<&str>,
) -> String {
    let ids_json = serde_json::to_string(agent_ids).unwrap_or_else(|_| "[]".to_string());
    let mut params = vec!["action=\"wait\"".to_string()];
    if let Some(host) = target_host.map(str::trim).filter(|s| !s.is_empty()) {
        let host_json = serde_json::to_string(host).unwrap_or_else(|_| format!("\"{host}\""));
        params.push(format!("host_id={host_json}"));
        if let Some(mesh) = target_mesh.map(str::trim).filter(|s| !s.is_empty()) {
            let mesh_json = serde_json::to_string(mesh).unwrap_or_else(|_| format!("\"{mesh}\""));
            params.push(format!("mesh_id={mesh_json}"));
        }
    }
    params.push(format!("agent_ids={ids_json}"));
    format!("orbit_agent({})", params.join(", "))
}

pub(super) fn async_dispatch_next_step(
    notify_on_finish: bool,
    has_caller: bool,
    agent_id: &str,
    target_host: Option<&str>,
    target_mesh: Option<&str>,
) -> String {
    if notify_on_finish && has_caller {
        "Async finish notification is active (`notify_on_finish=true`). Do NOT poll `orbit_agent(status/activity)` in a loop — continue independent work or end your turn now (call no more tools), and Orbit will automatically wake you with the result (or any permission request) when this agent finishes.".to_string()
    } else if !has_caller {
        let wait_call = format_wait_call(&[agent_id], target_host, target_mesh);
        format!(
            "Standalone MCP caller has no async push wakeup (`notify_on_finish=false`). Do NOT poll status in a tight loop — call `{wait_call}` once to wait for completion."
        )
    } else {
        let wait_call = format_wait_call(&[agent_id], target_host, target_mesh);
        format!(
            "Async finish notification is disabled (`notify_on_finish=false`). Avoid polling status in a loop — await completion with a single `{wait_call}` call."
        )
    }
}

pub(super) fn attach_async_dispatch_next_step(
    result: &mut Value,
    notify_on_finish: bool,
    has_caller: bool,
    agent_id: &str,
    target_host: Option<&str>,
    target_mesh: Option<&str>,
) {
    let hint = async_dispatch_next_step(
        notify_on_finish,
        has_caller,
        agent_id,
        target_host,
        target_mesh,
    );
    attach_next_step(result, &hint);
}

pub(super) const ASYNC_MULTI_DISPATCH_NEXT_STEP: &str = "Async finish notification is active (`notify_on_finish=true`) for the messaged peer(s). Do NOT poll `workspace_peers` or `orbit_agent(status/activity)` in a loop — continue independent work or end your turn now, and Orbit will automatically wake you when they finish.";

pub(super) fn is_agent_active_status(status: &AgentStatus, has_pending_async_work: bool) -> bool {
    matches!(
        status,
        AgentStatus::Initializing
            | AgentStatus::Running { .. }
            | AgentStatus::AutonomousWakeup { .. }
            | AgentStatus::Waiting { .. }
    ) || (matches!(status, AgentStatus::Idle) && has_pending_async_work)
}

fn attach_active_poll_fields(
    result: &mut Value,
    agent_id: &str,
    target_host: Option<&str>,
    target_mesh: Option<&str>,
    has_sub: bool,
    poll_count: u32,
) {
    let Some(obj) = result.as_object_mut() else {
        return;
    };
    obj.insert("notify_on_finish".into(), Value::Bool(has_sub));
    if poll_count >= 2 {
        obj.insert("polling_detected".into(), Value::Bool(true));
        obj.insert("poll_count".into(), json!(poll_count));
    }
    let wait_call = format_wait_call(&[agent_id], target_host, target_mesh);
    let next_step = match (has_sub, poll_count >= 2) {
        (true, false) => "Agent is still running and you already have an active finish notification subscription (`notify_on_finish=true`). Do NOT poll `orbit_agent(status/activity)` again — continue independent work or end your turn now (call no more tools), and Orbit will automatically wake you with the result as soon as it finishes. (Finish notifications queue while your turn is active and deliver once your turn ends.)".to_string(),
        (true, true) => format!(
            "STOP POLLING: Repeated active inspection (#{poll_count}) while agent `{agent_id}` is still running with an active finish notification subscription. Because Orbit queues finish notifications until your current turn ends, continuing to poll delays delivery. End your turn now (call no more tools) to receive the automatic wakeup, or call `{wait_call}` once if you must block."
        ),
        (false, false) => format!(
            "Agent is still running without an active finish notification subscription. Do NOT poll `orbit_agent(status/activity)` in a loop — call `{wait_call}` once to wait for completion."
        ),
        (false, true) => format!(
            "STOP POLLING: Repeated active inspection (#{poll_count}) while agent `{agent_id}` is still running. Call `{wait_call}` once instead of polling in a loop."
        ),
    };
    obj.insert("next_step".into(), Value::String(next_step));
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn attach_active_inspection_guidance(
    rt: &Arc<DaemonRuntime>,
    caller_id: Option<&str>,
    is_side_read_only: bool,
    target_host: Option<&str>,
    target_mesh: Option<&str>,
    agent_id: &str,
    status: &AgentStatus,
    archived: bool,
    has_pending_async_work: bool,
    result: &mut Value,
) {
    if is_side_read_only || (target_host.is_none() && caller_id == Some(agent_id)) {
        return;
    }
    if archived {
        rt.finish_subs
            .clear_status_poll(caller_id, agent_id, target_host)
            .await;
        return;
    }
    if matches!(status, AgentStatus::AwaitingPermission { .. }) {
        rt.finish_subs
            .clear_status_poll(caller_id, agent_id, target_host)
            .await;
        attach_next_step(result, PERMISSION_NEXT_STEP);
        return;
    }
    if is_agent_active_status(status, has_pending_async_work) {
        let has_sub = match caller_id {
            Some(cid) => {
                rt.finish_subs
                    .has_active_watch(cid, agent_id, target_host)
                    .await
            }
            None => false,
        };
        let poll_count = rt
            .finish_subs
            .record_active_status_poll(caller_id, agent_id, target_host)
            .await;
        attach_active_poll_fields(
            result,
            agent_id,
            target_host,
            target_mesh,
            has_sub,
            poll_count,
        );
    } else {
        rt.finish_subs
            .clear_status_poll(caller_id, agent_id, target_host)
            .await;
    }
}

pub(super) async fn attach_roster_inspection_guidance(
    rt: &Arc<DaemonRuntime>,
    caller_id: Option<&str>,
    is_side_read_only: bool,
    target_host: Option<&str>,
    target_mesh: Option<&str>,
    agents: &[AgentSummary],
    result: &mut Value,
) {
    if is_side_read_only {
        return;
    }
    let Some(cid) = caller_id else {
        return;
    };
    let mut watched_ids: Vec<String> = Vec::new();
    let mut max_poll_count = 0u32;
    for ag in agents {
        if target_host.is_none() && ag.agent_id == cid {
            continue;
        }
        let has_pending_async = if target_host.is_some() {
            ag.has_pending_async_work
        } else {
            rt.orchestrator.cached_has_pending_async_work(ag)
        };
        if ag.archived_at.is_none()
            && is_agent_active_status(&ag.status, has_pending_async)
            && rt
                .finish_subs
                .has_active_watch(cid, &ag.agent_id, target_host)
                .await
        {
            let count = rt
                .finish_subs
                .record_active_status_poll(Some(cid), &ag.agent_id, target_host)
                .await;
            max_poll_count = max_poll_count.max(count);
            watched_ids.push(ag.agent_id.clone());
        }
    }
    if watched_ids.is_empty() {
        return;
    }
    let Some(obj) = result.as_object_mut() else {
        return;
    };
    obj.insert("notify_on_finish".into(), Value::Bool(true));
    if max_poll_count >= 2 {
        obj.insert("polling_detected".into(), Value::Bool(true));
        obj.insert("poll_count".into(), json!(max_poll_count));
        let id_refs: Vec<&str> = watched_ids.iter().map(String::as_str).collect();
        let wait_call = format_wait_call(&id_refs, target_host, target_mesh);
        obj.insert(
            "next_step".into(),
            Value::String(format!(
                "STOP POLLING: Repeated active inspection (#{max_poll_count}) while watched agent(s) are still running with active finish notification subscriptions. Because Orbit queues finish notifications until your current turn ends, continuing to poll delays delivery. End your turn now (call no more tools) to receive the automatic wakeup, or call `{wait_call}` once if you must block."
            )),
        );
    } else {
        obj.insert(
            "next_step".into(),
            Value::String(
                "Active finish notification subscription(s) are already watching your running agent(s) (`notify_on_finish=true`). Do NOT poll `orbit_agent(list/status/activity)` or `workspace_peers` in a loop — end your turn now (call no more tools) and Orbit will automatically wake you when they finish.".to_string(),
            ),
        );
    }
}

fn parse_provider_and_model(raw: &str) -> anyhow::Result<(ProviderKind, Option<String>)> {
    let (prov_part, model_part) = match raw.split_once('/') {
        Some((p, m)) => (
            p.trim(),
            Some(m.trim().to_string()).filter(|s| !s.is_empty()),
        ),
        None => (raw.trim(), None),
    };
    let provider = ProviderKind::from_slug(prov_part).ok_or_else(|| {
        let supported: Vec<&str> = ProviderKind::all().iter().map(|p| p.slug()).collect();
        anyhow::anyhow!(
            "unsupported provider `{prov_part}` (expected one of: {}, optionally as `provider/model`)",
            supported.join(", ")
        )
    })?;
    Ok((provider, model_part))
}

fn parse_concrete_session_mode(lower: &str) -> SessionMode {
    match lower {
        "default" | "ask" | "always_ask" | "always-ask" => SessionMode::Default,
        "auto" | "guardian" => SessionMode::Auto,
        "plan" => SessionMode::Plan,
        "accept_edits" | "accept-edits" => SessionMode::AcceptEdits,
        "full_access" | "full-access" | "bypass" => SessionMode::FullAccess,
        other => SessionMode::Custom(other.to_string()),
    }
}

/// Parsed `mode` parameter for agent/peer/schedule/workflow spawn tools.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SpawnModeRequest {
    Inherit,
    AmbiguousDefault,
    Explicit(SessionMode),
}

pub(crate) fn parse_spawn_mode_arg(raw: Option<&str>) -> SpawnModeRequest {
    let Some(s) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return SpawnModeRequest::Inherit;
    };
    match s.to_ascii_lowercase().as_str() {
        "inherit" => SpawnModeRequest::Inherit,
        "default" => SpawnModeRequest::AmbiguousDefault,
        other => SpawnModeRequest::Explicit(parse_concrete_session_mode(other)),
    }
}

/// Resolve the effective `SessionMode` when spawning a new agent/peer/schedule/workflow via Orbit MCP.
pub fn resolve_spawned_session_mode(
    explicit_mode: SpawnModeRequest,
    profile_mode: Option<SessionMode>,
    caller: Option<&AgentSummary>,
    account_default_mode: Option<SessionMode>,
) -> SessionMode {
    let clean_default = account_default_mode.filter(|m| !matches!(m, SessionMode::Plan));
    let baseline = match caller {
        Some(c) if c.is_personal_router() => clean_default
            .or_else(|| (!matches!(c.mode, SessionMode::Plan)).then(|| c.mode.clone()))
            .unwrap_or(SessionMode::AcceptEdits),
        Some(c) => c.mode.clone(),
        None => clean_default.unwrap_or(SessionMode::AcceptEdits),
    };
    match explicit_mode {
        SpawnModeRequest::Explicit(m) => return m,
        SpawnModeRequest::AmbiguousDefault if !matches!(baseline, SessionMode::FullAccess) => {
            return SessionMode::Default;
        }
        SpawnModeRequest::AmbiguousDefault | SpawnModeRequest::Inherit => {}
    }
    if let Some(pm) = profile_mode
        && (matches!(pm, SessionMode::Plan) || !matches!(baseline, SessionMode::FullAccess))
    {
        return pm;
    }
    baseline
}

fn parse_runtime_session_mode(raw: &str) -> anyhow::Result<SessionMode> {
    let trimmed = raw.trim();
    anyhow::ensure!(
        !trimmed.is_empty(),
        "`mode` must be a non-empty permission mode string"
    );
    let lower = trimmed.to_ascii_lowercase();
    anyhow::ensure!(
        lower != "inherit",
        "`mode: \"inherit\"` is only supported when spawning new sessions/schedules/workflows; omit `mode`/`session_mode` to preserve the target agent's existing mode"
    );
    Ok(parse_concrete_session_mode(&lower))
}

/// Enforce host-configured `max_subagent_depth` for any local non-router parent agent
/// (shared across Orbit MCP `create_agent`/`spawn_workspace_peer` and WS `CreateAgent`/`ForkAgent`).
pub(crate) async fn enforce_subagent_depth_limit_for_caller(
    store: &Arc<orbit_store::OrbitStore>,
    orch_config: &Arc<tokio::sync::RwLock<orbit_protocol::OrchestrationConfig>>,
    caller_id: &str,
    caller_is_router: bool,
) -> anyhow::Result<()> {
    if caller_is_router {
        return Ok(());
    }
    let max_depth = orch_config.read().await.max_subagent_depth;
    if max_depth == 0 {
        return Ok(());
    }
    let store = Arc::clone(store);
    let start_id = caller_id.to_string();
    let caller_depth = tokio::task::spawn_blocking(move || -> u32 {
        let mut depth: u32 = 0;
        let mut visited = HashSet::new();
        let mut cur_id = start_id;
        while visited.insert(cur_id.clone()) && depth < 16 {
            let Ok(Some(ag)) = store.get_agent(&cur_id) else {
                break;
            };
            match ag.parent_agent_id {
                Some(pid) if !pid.trim().is_empty() => {
                    depth = depth.saturating_add(1);
                    if ag.parent_host_id.is_some() {
                        break;
                    }
                    cur_id = pid;
                }
                _ => break,
            }
        }
        depth
    })
    .await
    .unwrap_or(0);
    let child_depth = caller_depth.saturating_add(1);
    if child_depth > max_depth {
        anyhow::bail!(
            "subagent_depth_limit_exceeded: spawning a subagent from `{caller_id}` would reach depth {child_depth}, exceeding max_subagent_depth ({max_depth}); complete the task directly or report findings back to your parent agent"
        );
    }
    Ok(())
}

/// Resolve the maximum `SessionMode` authority ceiling for an MCP tool caller.
pub fn resolve_caller_authority_ceiling(
    caller_agent_id: Option<&str>,
    caller: Option<&AgentSummary>,
    account_default_mode: Option<SessionMode>,
) -> anyhow::Result<Option<SessionMode>> {
    let Some(cid) = caller_agent_id else {
        return Ok(None);
    };
    let Some(c) = caller else {
        anyhow::bail!(
            "unknown_caller_agent: caller `{cid}` not found; refusing privileged mode operation"
        );
    };
    if !c.is_personal_router() {
        return Ok(Some(c.mode.clone()));
    }
    let baseline = account_default_mode
        .filter(|m| !matches!(m, SessionMode::Plan))
        .unwrap_or(SessionMode::AcceptEdits);
    let ceiling = if !matches!(c.mode, SessionMode::Plan)
        && crate::workflows::session_mode_privilege_rank(&c.mode)
            > crate::workflows::session_mode_privilege_rank(&baseline)
    {
        c.mode.clone()
    } else {
        baseline
    };
    Ok(Some(ceiling))
}

/// Enforce the caller's authority ceiling when spawning a new agent, peer, or schedule.
pub fn enforce_spawn_mode_authority(
    explicit_req: &SpawnModeRequest,
    resolved_mode: SessionMode,
    caller_ceiling: Option<&SessionMode>,
) -> anyhow::Result<SessionMode> {
    let Some(ceiling) = caller_ceiling else {
        return Ok(resolved_mode);
    };
    if crate::workflows::session_mode_ceiling_allows(ceiling, &resolved_mode) {
        return Ok(resolved_mode);
    }
    if matches!(explicit_req, SpawnModeRequest::Explicit(_)) {
        anyhow::bail!(
            "mode_escalation_denied: caller ceiling `{ceiling:?}` cannot grant explicit mode `{resolved_mode:?}`"
        );
    }
    Ok(ceiling.clone())
}

fn parse_turn_behavior(raw: Option<&str>) -> ActiveTurnBehavior {
    match raw.map(str::trim).map(str::to_ascii_lowercase).as_deref() {
        Some("steer") => ActiveTurnBehavior::Steer,
        Some("interrupt") => ActiveTurnBehavior::Interrupt,
        _ => ActiveTurnBehavior::Queue,
    }
}

fn parse_worktree_mode(raw: Option<&str>) -> WorktreeCreateMode {
    match raw.map(str::to_ascii_lowercase).as_deref() {
        Some("checkout_branch" | "checkout-branch") => WorktreeCreateMode::CheckoutBranch,
        Some("checkout_pr" | "checkout-pr") => WorktreeCreateMode::CheckoutPr,
        _ => WorktreeCreateMode::BranchOff,
    }
}

fn sha256_json(val: &Value) -> String {
    let mut h = Sha256::new();
    h.update(serde_json::to_vec(val).unwrap_or_default());
    h.finalize().iter().map(|b| format!("{b:02x}")).collect()
}

fn truncate_chars(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        s.to_string()
    } else {
        format!("{}… [truncated]", s.chars().take(max).collect::<String>())
    }
}

fn summarize_timeline_event(ev: &orbit_protocol::TimelineEvent) -> Value {
    match &ev.payload {
        TimelinePayload::UserPrompt { text, .. } => json!({
            "seq": ev.seq, "type": "user_prompt", "timestamp": ev.timestamp, "text": truncate_chars(text, 800),
        }),
        TimelinePayload::AssistantMessage {
            text, streaming, ..
        } => json!({
            "seq": ev.seq, "type": "assistant_message", "timestamp": ev.timestamp, "streaming": streaming, "text": truncate_chars(text, 1600),
        }),
        TimelinePayload::ToolCall { status, detail, .. } => {
            let label = match detail {
                ToolCallDetail::Shell {
                    command, exit_code, ..
                } => {
                    format!(
                        "shell: {} (exit={exit_code:?})",
                        truncate_chars(command, 160)
                    )
                }
                ToolCallDetail::FileEdit { path, .. } => format!("edit: {path}"),
                ToolCallDetail::FileRead { path, .. } => format!("read: {path}"),
                ToolCallDetail::Search { query, .. } => format!("search: {query}"),
                ToolCallDetail::Subagent { role, .. } => format!("subagent: {role}"),
                ToolCallDetail::Generic { tool_name, .. } => format!("tool: {tool_name}"),
            };
            json!({ "seq": ev.seq, "type": "tool_call", "timestamp": ev.timestamp, "status": status, "summary": label })
        }
        TimelinePayload::AgentMessage {
            kind,
            source_agent_id,
            event,
            text,
            ..
        } => json!({
            "seq": ev.seq, "type": "agent_message", "kind": kind, "source_agent_id": source_agent_id, "event": event, "text": truncate_chars(text, 1000),
        }),
        TimelinePayload::PermissionRequest {
            request_id, title, ..
        } => json!({
            "seq": ev.seq, "type": "permission_request", "request_id": request_id, "title": title,
        }),
        TimelinePayload::StatusChanged { status } => json!({
            "seq": ev.seq, "type": "status_changed", "timestamp": ev.timestamp, "status": status,
        }),
        TimelinePayload::Notice { level, message } => json!({
            "seq": ev.seq, "type": "notice", "level": level, "message": message,
        }),
        _ => json!({ "seq": ev.seq, "type": "other", "timestamp": ev.timestamp }),
    }
}

fn lineage_owned_by_caller(
    target_agent_id: &str,
    target_host_id: &str,
    caller_agent_id: &str,
    caller_host_id: &str,
    mut lookup: impl FnMut(&str) -> anyhow::Result<Option<AgentSummary>>,
) -> anyhow::Result<bool> {
    let mut visited = HashSet::new();
    let mut current = target_agent_id.to_string();
    for _ in 0..32 {
        if !visited.insert(current.clone()) {
            return Ok(false);
        }
        let Some(agent) = lookup(&current)? else {
            return Ok(false);
        };
        if agent.routed_by_agent_id() == Some(caller_agent_id)
            && agent.routed_by_host_id().unwrap_or(target_host_id) == caller_host_id
        {
            return Ok(true);
        }
        let Some(parent_id) = agent.parent_agent_id else {
            return Ok(false);
        };
        let eff_parent_host = agent.parent_host_id.as_deref().unwrap_or(target_host_id);
        if parent_id == caller_agent_id && eff_parent_host == caller_host_id {
            return Ok(true);
        }
        if eff_parent_host != target_host_id {
            return Ok(false);
        }
        current = parent_id;
    }
    Ok(false)
}

fn is_worker_spawned_by_caller(
    store: &orbit_store::OrbitStore,
    local_host_id: &str,
    target_agent_id: &str,
    caller_agent_id: &str,
) -> anyhow::Result<bool> {
    if target_agent_id == caller_agent_id {
        return Ok(false);
    }
    lineage_owned_by_caller(
        target_agent_id,
        local_host_id,
        caller_agent_id,
        local_host_id,
        |id| Ok(store.get_agent(id)?),
    )
}

fn is_remote_worker_spawned_by_caller(
    remote_agents: &[AgentSummary],
    remote_host_id: &str,
    target_agent_id: &str,
    caller_agent_id: &str,
    caller_host_id: &str,
) -> bool {
    let by_id: HashMap<&str, &AgentSummary> = remote_agents
        .iter()
        .map(|a| (a.agent_id.as_str(), a))
        .collect();
    lineage_owned_by_caller(
        target_agent_id,
        remote_host_id,
        caller_agent_id,
        caller_host_id,
        |id| Ok(by_id.get(id).copied().cloned()),
    )
    .unwrap_or(false)
}
