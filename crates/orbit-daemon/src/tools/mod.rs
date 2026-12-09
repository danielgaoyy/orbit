//! Transport-neutral Orbit Orchestration Tool Catalog.
//!
//! Exposed to agents via the built-in MCP Server (`POST /mcp/agents`) and `orbit mcp` stdio bridge.
//! Exposes a compact Core Pack (13 tools, including `orbit_tool_search`) plus 7 deferred Capability
//! Packs (20 total composite tools) discovered and invoked on demand via `orbit_tool_search`
//! (aligned with Claude Code `ToolSearch` / Codex `tool_search`) so `tools/list` never mutates
//! mid-conversation and normal chats never guess capability packs from prompt keywords. Enabled
//! plugin operations add one shared catalog entry. Legacy tool names remain available through
//! `execute_tool`.

mod dispatch_collab;
mod dispatch_core;
mod dispatch_ops;
mod registry;
#[cfg(test)]
mod tests;
mod wait_barrier;

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use orbit_protocol::{
    ActiveTurnBehavior, McpToolPack, McpToolPolicy, MeshScope, ProviderKind, SessionMode,
    TimelinePayload, ToolCallDetail, WireMessage, WorktreeCreateMode,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::manager::DaemonBroadcast;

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

/// When Personal Router runs on an ACP engine (e.g. Hermes) and omits `provider`,
/// pick an available coding provider on the target host (local or remote) instead of
/// inheriting `ProviderKind::Acp` without an `acp_agent_id`.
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

/// Execute any Orbit orchestration tool with verified hook-origin provenance so callbacks from a
/// running hook suppress recursive `PostToolUse` loops and self-rule re-entry without bypassing
/// unrelated `PreToolUse` security rules.
pub async fn execute_tool_with_context(
    runtime: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    name: &str,
    args: Value,
    hook_origin: &crate::hooks::HookOriginContext,
) -> ToolExecResult {
    Box::pin(execute_tool_with_context_inner(
        runtime,
        caller_agent_id,
        name,
        args,
        hook_origin,
    ))
    .await
}

async fn execute_tool_with_context_inner(
    runtime: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    name: &str,
    args: Value,
    hook_origin: &crate::hooks::HookOriginContext,
) -> ToolExecResult {
    let (policy, caller) = match caller_agent_id {
        None => (McpToolPolicy::default(), None),
        Some(cid) => {
            let store = Arc::clone(&runtime.store);
            let cid_owned = cid.to_string();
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

    // `orbit_tool_search(action="call")` acts as an on-demand proxy for deferred capability packs
    // (aligned with Claude Code `ToolSearch` / Codex `tool_search`). Unwrap here before hook and
    // policy enforcement so the target tool goes through the exact same `McpToolPolicy`,
    // `PreToolUse` (including `Block` and `updated_input`), `PostToolUse`, and ACL checks.
    if name == "orbit_tool_search"
        && args
            .get("action")
            .and_then(Value::as_str)
            .is_some_and(|a| a.trim().eq_ignore_ascii_case("call"))
    {
        let Some(target_tool) = args
            .get("tool")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            return ToolExecResult::err(
                "missing required parameter `tool` for `orbit_tool_search(action=\"call\")`",
            );
        };
        if target_tool == "orbit_tool_search" {
            return ToolExecResult::err("recursive `orbit_tool_search` invocation is not allowed");
        }
        let target_args = match args.get("arguments") {
            None | Some(Value::Null) => json!({}),
            Some(Value::Object(map)) => Value::Object(map.clone()),
            Some(Value::String(raw)) => {
                let trimmed = raw.trim();
                if trimmed.is_empty() {
                    json!({})
                } else {
                    match serde_json::from_str::<Value>(trimmed) {
                        Ok(Value::Object(map)) => Value::Object(map),
                        Ok(_) => {
                            return ToolExecResult::err(
                                "`arguments` JSON must decode to a JSON object",
                            );
                        }
                        Err(e) => {
                            return ToolExecResult::err(format!(
                                "invalid JSON in `arguments`: {e}"
                            ));
                        }
                    }
                }
            }
            Some(_) => {
                return ToolExecResult::err(
                    "`arguments` must be a JSON-encoded object string or JSON object",
                );
            }
        };
        return Box::pin(execute_tool_with_context(
            runtime,
            caller_agent_id,
            target_tool,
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

    // Security invariant: derive hook `cwd` strictly from the authorized caller agent's cwd
    // (NEVER from untrusted raw MCP `arguments.cwd`). When no authorized caller exists, `hook_cwd`
    // stays `None` so project-scoped hooks are never loaded from an untrusted path and global
    // hooks execute inside `$ORBIT_HOME`.
    let hook_cwd = caller.as_ref().map(|c| PathBuf::from(&c.cwd));
    let provider_slug = caller.as_ref().map(|c| c.provider.slug().to_string());
    let mut hook_targets = vec![resolved.clone()];
    if name != resolved {
        hook_targets.push(name.to_string());
    }

    // Synchronous PreToolUse lifecycle hook gate before executing any Orbit MCP tool.
    // When invoked from inside an active hook subprocess, skip only the originating rule ID so
    // unrelated PreToolUse security hooks still enforce policy while preventing self-recursion.
    let skip_rule_id = if hook_origin.from_hook {
        hook_origin.origin_rule_id.as_deref()
    } else {
        None
    };
    let pre_payload = json!({
        "event": "pre_tool_use",
        "agent_id": caller_agent_id,
        "workspace_id": caller.as_ref().map(|c| c.workspace_id.as_str()),
        "cwd": hook_cwd.as_ref().map(|p| p.to_string_lossy().to_string()),
        "tool_name": &resolved,
        "raw_tool_name": name,
        "tool_input": &args,
        "tool_detail": {
            "kind": "mcp",
            "tool_name": &resolved,
            "arguments": &args,
        },
        "provider": provider_slug.as_deref(),
    });
    let pre_outcome = runtime
        .hooks
        .dispatch_event_with_options(
            orbit_protocol::HookEventKind::PreToolUse,
            hook_cwd.as_deref(),
            &hook_targets,
            pre_payload,
            skip_rule_id,
        )
        .await;
    if pre_outcome.decision == orbit_protocol::HookDecision::Block {
        let hook_name = pre_outcome
            .blocking_hook_name
            .as_deref()
            .unwrap_or("lifecycle hook");
        let reason = pre_outcome
            .reason
            .as_deref()
            .unwrap_or("blocked by PreToolUse hook");
        if let Some(cid) = caller_agent_id {
            let notice = TimelinePayload::Notice {
                level: "warning".into(),
                message: format!("PreToolUse hook `{hook_name}` blocked `{resolved}`: {reason}"),
            };
            let store_bg = Arc::clone(&runtime.store);
            let cid_bg = cid.to_string();
            if let Ok(Ok((saved_ev, mutated))) = tokio::task::spawn_blocking(move || {
                store_bg.append_timeline_event_deduped(&cid_bg, 1, None, notice)
            })
            .await
                && mutated
            {
                let _ = runtime
                    .orchestrator
                    .broadcast_tx
                    .send(DaemonBroadcast::TimelineLive(saved_ev));
            }
        }
        return ToolExecResult::err(format!(
            "Tool `{resolved}` blocked by PreToolUse hook `{hook_name}`: {reason}"
        ));
    }

    // Strict `updated_input` enforcement: must be a JSON object (preserving tool-name immutability).
    // If a PreToolUse hook supplies a malformed / non-object `updated_input`, fail closed instead
    // of silently running the unrewritten arguments.
    let effective_args = match pre_outcome.updated_input {
        Some(updated) if updated.is_object() => updated,
        Some(_) => {
            let reason =
                "PreToolUse hook returned malformed non-object `updated_input` (fail-closed)";
            if let Some(cid) = caller_agent_id {
                let notice = TimelinePayload::Notice {
                    level: "warning".into(),
                    message: format!("Blocked `{resolved}`: {reason}"),
                };
                let store_bg = Arc::clone(&runtime.store);
                let cid_bg = cid.to_string();
                if let Ok(Ok((saved_ev, mutated))) = tokio::task::spawn_blocking(move || {
                    store_bg.append_timeline_event_deduped(&cid_bg, 1, None, notice)
                })
                .await
                    && mutated
                {
                    let _ = runtime
                        .orchestrator
                        .broadcast_tx
                        .send(DaemonBroadcast::TimelineLive(saved_ev));
                }
            }
            return ToolExecResult::err(format!("Tool `{resolved}` blocked: {reason}"));
        }
        None => args,
    };

    let exec_result = match Box::pin(execute_tool_inner(
        runtime,
        caller_agent_id,
        &resolved,
        &effective_args,
    ))
    .await
    {
        Ok(val) => ToolExecResult::ok(val),
        Err(e) => {
            if let Some(cas_err) = e.downcast_ref::<BoardCasConflictError>() {
                let structured = json!({
                    "error": cas_err.to_string(),
                    "conflict": true,
                    "expected_revision": cas_err.expected,
                    "current_revision": cas_err.current_board.revision,
                    "current_board": cas_err.current_board,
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

    // Bounded asynchronous PostToolUse hook dispatch after MCP tool completion.
    // Suppressed when this MCP call originated from an active hook subprocess to break
    // cross-MCP `PostToolUse -> orbit mcp -> PostToolUse` infinite loops.
    if !hook_origin.from_hook {
        let post_payload = json!({
            "event": "post_tool_use",
            "agent_id": caller_agent_id,
            "workspace_id": caller.as_ref().map(|c| c.workspace_id.as_str()),
            "cwd": hook_cwd.as_ref().map(|p| p.to_string_lossy().to_string()),
            "provider": provider_slug.as_deref(),
            "tool_name": &resolved,
            "raw_tool_name": name,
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

fn send_scoped_peer_rpc<'a>(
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

fn send_agent_scoped_rpc<'a>(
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
    let resp = send_agent_scoped_rpc(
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
    .await?;
    let agents = match resp {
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
    if target.parent_agent_id.as_deref() == Some(caller_id)
        && target.parent_host_id.as_deref() == Some(rt.host_info.host_id.as_str())
    {
        return Ok(());
    }
    if rt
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

fn str_arg(args: &Value, key: &str) -> anyhow::Result<String> {
    opt_str(args, key).ok_or_else(|| anyhow::anyhow!("missing required parameter `{key}`"))
}

fn opt_str(args: &Value, key: &str) -> Option<String> {
    args.get(key)
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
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

/// Parsed `mode` parameter for agent/peer/schedule/workflow spawn tools.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SpawnModeRequest {
    /// Omitted or explicitly `"inherit"`.
    Inherit,
    /// Caller passed `"default"`, which LLMs frequently mistake for "inherit default"
    /// even though Orbit's `SessionMode::Default` means Always Ask.
    AmbiguousDefault,
    /// Caller explicitly selected a concrete permission mode (e.g. `"plan"`, `"ask"`, `"auto"`).
    Explicit(SessionMode),
}

pub(crate) fn parse_spawn_mode_arg(raw: Option<&str>) -> SpawnModeRequest {
    let Some(s) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return SpawnModeRequest::Inherit;
    };
    match s.to_ascii_lowercase().as_str() {
        "inherit" => SpawnModeRequest::Inherit,
        "default" => SpawnModeRequest::AmbiguousDefault,
        "ask" | "always_ask" | "always-ask" => SpawnModeRequest::Explicit(SessionMode::Default),
        "auto" | "guardian" => SpawnModeRequest::Explicit(SessionMode::Auto),
        "plan" => SpawnModeRequest::Explicit(SessionMode::Plan),
        "accept_edits" | "accept-edits" => SpawnModeRequest::Explicit(SessionMode::AcceptEdits),
        "full_access" | "full-access" | "bypass" => {
            SpawnModeRequest::Explicit(SessionMode::FullAccess)
        }
        other => SpawnModeRequest::Explicit(SessionMode::Custom(other.to_string())),
    }
}

/// Resolve the effective `SessionMode` when spawning a new agent/peer/schedule/workflow via Orbit MCP.
///
/// Precedence:
/// 1. Explicit `mode` argument supplied by the caller (`"plan"`, `"ask"`, `"auto"`,
///    `"accept_edits"`, `"full_access"`, or custom).
/// 2. Ambiguous `"default"` string: under a `FullAccess` parent/global baseline, treat as inherit
///    so models that pass `"default"` expecting "use default" do not silently downgrade to
///    Always Ask (callers wanting Always Ask explicitly pass `"ask"`). Outside `FullAccess`,
///    preserve legacy `SessionMode::Default`.
/// 3. Selected `AgentProfile.mode`: explicit read-only `Plan` profiles ALWAYS apply; non-`Plan`
///    profile defaults (such as `"accept_edits"`) do NOT silently downgrade a `FullAccess`
///    parent/global baseline.
/// 4. Baseline mode:
///    - Regular `Conversation` / `Subagent` callers inherit `caller.mode`.
///    - `PersonalRouter` uses account-wide `default_session_mode` (excluding transient `Plan`),
///      falling back to its own non-`Plan` mode, then `SessionMode::AcceptEdits`.
///    - External callers without a caller session use account-wide `default_session_mode`
///      (excluding `Plan`), else `SessionMode::AcceptEdits`.
pub fn resolve_spawned_session_mode(
    explicit_mode: SpawnModeRequest,
    profile_mode: Option<SessionMode>,
    caller: Option<&orbit_protocol::AgentSummary>,
    account_default_mode: Option<SessionMode>,
) -> SessionMode {
    let clean_account_default = account_default_mode.filter(|m| !matches!(m, SessionMode::Plan));
    let caller_is_router = caller.is_some_and(orbit_protocol::AgentSummary::is_personal_router);
    let baseline = if let Some(c) = caller {
        if caller_is_router {
            clean_account_default
                .or_else(|| (!matches!(c.mode, SessionMode::Plan)).then(|| c.mode.clone()))
                .unwrap_or(SessionMode::AcceptEdits)
        } else {
            c.mode.clone()
        }
    } else {
        clean_account_default.unwrap_or(SessionMode::AcceptEdits)
    };

    match explicit_mode {
        SpawnModeRequest::Explicit(m) => return m,
        SpawnModeRequest::AmbiguousDefault => {
            if !matches!(baseline, SessionMode::FullAccess) {
                return SessionMode::Default;
            }
        }
        SpawnModeRequest::Inherit => {}
    }

    if let Some(pm) = profile_mode {
        if matches!(pm, SessionMode::Plan) {
            return SessionMode::Plan;
        }
        if !matches!(baseline, SessionMode::FullAccess) {
            return pm;
        }
    }

    baseline
}

fn parse_runtime_session_mode(raw: &str) -> anyhow::Result<SessionMode> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        anyhow::bail!("`mode` must be a non-empty permission mode string");
    }
    match trimmed.to_ascii_lowercase().as_str() {
        "inherit" => anyhow::bail!(
            "`mode: \"inherit\"` is only supported when spawning new sessions/schedules/workflows; omit `mode`/`session_mode` to preserve the target agent's existing mode"
        ),
        "default" | "ask" | "always_ask" | "always-ask" => Ok(SessionMode::Default),
        "auto" | "guardian" => Ok(SessionMode::Auto),
        "plan" => Ok(SessionMode::Plan),
        "accept_edits" | "accept-edits" => Ok(SessionMode::AcceptEdits),
        "full_access" | "full-access" | "bypass" => Ok(SessionMode::FullAccess),
        other => Ok(SessionMode::Custom(other.to_string())),
    }
}

/// Resolve the maximum `SessionMode` authority ceiling for an MCP tool caller.
///
/// - Human / external operator (`caller_agent_id == None`): `Ok(None)` (unrestricted).
/// - Agent caller (`Some(cid)`) whose agent record cannot be found: fails closed with an error.
/// - `PersonalRouter`: the higher privilege rank between the account-wide baseline
///   (`account_default_mode` excluding transient `Plan`, defaulting to `AcceptEdits`) and the
///   router's own non-`Plan` active `SessionMode`. Thus a fresh router running in default `Auto`
///   can dispatch `AcceptEdits` coding conversations, while `FullAccess` still requires either
///   an explicit `FullAccess` account default or switching the Personal Router itself to
///   `FullAccess`.
/// - Regular `Conversation` / `Subagent`: strictly the caller's own active `SessionMode`.
pub fn resolve_caller_authority_ceiling(
    caller_agent_id: Option<&str>,
    caller: Option<&orbit_protocol::AgentSummary>,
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
    if c.is_personal_router() {
        let account_baseline = account_default_mode
            .filter(|m| !matches!(m, SessionMode::Plan))
            .unwrap_or(SessionMode::AcceptEdits);
        let ceiling = if !matches!(c.mode, SessionMode::Plan)
            && crate::workflows::session_mode_privilege_rank(&c.mode)
                > crate::workflows::session_mode_privilege_rank(&account_baseline)
        {
            c.mode.clone()
        } else {
            account_baseline
        };
        Ok(Some(ceiling))
    } else {
        Ok(Some(c.mode.clone()))
    }
}

/// Enforce the caller's authority ceiling when spawning a new agent, peer, or schedule.
///
/// - Explicit escalation requests (`Explicit(m)` exceeding ceiling) are rejected with a clear error.
/// - Inherited/profile-derived modes exceeding ceiling (e.g., a `Plan` parent referencing a
///   `FullAccess` profile without specifying `mode`) are clamped to `ceiling`.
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

/// Verify that an agent caller owns `target_agent_id` (self, descendant worker, or Personal Router).
#[allow(clippy::too_many_arguments)]
async fn authorize_agent_ownership(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    caller: Option<&orbit_protocol::AgentSummary>,
    target_host: Option<&str>,
    target_mesh_id: Option<&str>,
    target_agent_id: &str,
    error_code: &str,
) -> anyhow::Result<()> {
    let Some(cid) = caller_agent_id else {
        return Ok(());
    };
    if caller.is_none() {
        anyhow::bail!("unknown_caller_agent: caller `{cid}` not found");
    }
    let caller_is_router = caller.is_some_and(orbit_protocol::AgentSummary::is_personal_router);
    if caller_is_router {
        return Ok(());
    }
    if let Some(remote_host_id) = target_host {
        let agents_req_id = Uuid::new_v4();
        let agents_resp = send_scoped_peer_rpc(
            rt,
            target_mesh_id,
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
        let owns_remote = match agents_resp {
            WireMessage::AgentsSnapshot { agents, .. } => is_remote_worker_spawned_by_caller(
                &agents,
                remote_host_id,
                target_agent_id,
                cid,
                &rt.host_info.host_id,
            ),
            WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
            _ => false,
        };
        if !owns_remote {
            anyhow::bail!(
                "{error_code}: caller `{cid}` can only modify workers it spawned; cannot modify unrelated remote agent `{target_agent_id}`"
            );
        }
    } else if target_agent_id != cid
        && !is_worker_spawned_by_caller(&rt.store, &rt.host_info.host_id, target_agent_id, cid)?
    {
        anyhow::bail!(
            "{error_code}: caller `{cid}` can only modify itself or workers it spawned; cannot modify unrelated agent `{target_agent_id}`"
        );
    }
    Ok(())
}

/// Authorize an MCP mode-changing operation (`set_agent_mode`, `update_agent(mode=...)`, or
/// `send_agent_prompt(session_mode=...)`) against both caller ownership and privilege ceiling.
#[allow(clippy::too_many_arguments)]
async fn authorize_mode_mutation(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    caller: Option<&orbit_protocol::AgentSummary>,
    target_host: Option<&str>,
    target_mesh_id: Option<&str>,
    target_agent_id: &str,
    requested_mode: &SessionMode,
    account_default_mode: Option<SessionMode>,
) -> anyhow::Result<()> {
    let Some(cid) = caller_agent_id else {
        return Ok(());
    };
    let ceiling = resolve_caller_authority_ceiling(Some(cid), caller, account_default_mode)?;
    if let Some(ref c_mode) = ceiling
        && !crate::workflows::session_mode_ceiling_allows(c_mode, requested_mode)
    {
        anyhow::bail!(
            "mode_escalation_denied: caller `{cid}` with ceiling `{c_mode:?}` cannot set agent `{target_agent_id}` to `{requested_mode:?}`"
        );
    }
    authorize_agent_ownership(
        rt,
        Some(cid),
        caller,
        target_host,
        target_mesh_id,
        target_agent_id,
        "mode_change_forbidden",
    )
    .await
}

fn parse_turn_behavior(raw: Option<&str>) -> ActiveTurnBehavior {
    match raw.map(str::trim).map(str::to_ascii_lowercase).as_deref() {
        Some("steer") => ActiveTurnBehavior::Steer,
        Some("interrupt") => ActiveTurnBehavior::Interrupt,
        Some("queue") | None => ActiveTurnBehavior::Queue,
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
    let bytes = serde_json::to_vec(val).unwrap_or_default();
    let mut h = Sha256::new();
    h.update(&bytes);
    h.finalize().iter().map(|b| format!("{b:02x}")).collect()
}

fn truncate_chars(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        s.to_string()
    } else {
        let head: String = s.chars().take(max).collect();
        format!("{head}… [truncated]")
    }
}

fn summarize_timeline_event(ev: &orbit_protocol::TimelineEvent) -> Value {
    match &ev.payload {
        TimelinePayload::UserPrompt { text, .. } => json!({
            "seq": ev.seq,
            "type": "user_prompt",
            "timestamp": ev.timestamp,
            "text": truncate_chars(text, 800),
        }),
        TimelinePayload::AssistantMessage {
            text, streaming, ..
        } => json!({
            "seq": ev.seq,
            "type": "assistant_message",
            "timestamp": ev.timestamp,
            "streaming": streaming,
            "text": truncate_chars(text, 1600),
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
            json!({
                "seq": ev.seq,
                "type": "tool_call",
                "timestamp": ev.timestamp,
                "status": status,
                "summary": label,
            })
        }
        TimelinePayload::AgentMessage {
            kind,
            source_agent_id,
            event,
            text,
            ..
        } => json!({
            "seq": ev.seq,
            "type": "agent_message",
            "kind": kind,
            "source_agent_id": source_agent_id,
            "event": event,
            "text": truncate_chars(text, 1000),
        }),
        TimelinePayload::PermissionRequest {
            request_id, title, ..
        } => json!({
            "seq": ev.seq,
            "type": "permission_request",
            "request_id": request_id,
            "title": title,
        }),
        TimelinePayload::StatusChanged { status } => json!({
            "seq": ev.seq,
            "type": "status_changed",
            "timestamp": ev.timestamp,
            "status": status,
        }),
        TimelinePayload::Notice { level, message } => json!({
            "seq": ev.seq,
            "type": "notice",
            "level": level,
            "message": message,
        }),
        _ => json!({
            "seq": ev.seq,
            "type": "other",
            "timestamp": ev.timestamp,
        }),
    }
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
    let mut visited = std::collections::HashSet::new();
    let mut current = target_agent_id.to_string();
    for _ in 0..32 {
        if !visited.insert(current.clone()) {
            return Ok(false);
        }
        let Some(agent) = store.get_agent(&current)? else {
            return Ok(false);
        };
        let eff_routed_host = agent.routed_by_host_id().unwrap_or(local_host_id);
        if agent.routed_by_agent_id() == Some(caller_agent_id) && eff_routed_host == local_host_id {
            return Ok(true);
        }
        let Some(parent_id) = agent.parent_agent_id else {
            return Ok(false);
        };
        let eff_parent_host = agent.parent_host_id.as_deref().unwrap_or(local_host_id);
        if eff_parent_host != local_host_id {
            return Ok(false);
        }
        if parent_id == caller_agent_id {
            return Ok(true);
        }
        current = parent_id;
    }
    Ok(false)
}

fn is_remote_worker_spawned_by_caller(
    remote_agents: &[orbit_protocol::AgentSummary],
    remote_host_id: &str,
    target_agent_id: &str,
    caller_agent_id: &str,
    caller_host_id: &str,
) -> bool {
    let by_id: std::collections::HashMap<&str, &orbit_protocol::AgentSummary> = remote_agents
        .iter()
        .map(|a| (a.agent_id.as_str(), a))
        .collect();
    let mut visited = std::collections::HashSet::new();
    let mut current = target_agent_id;
    for _ in 0..32 {
        if !visited.insert(current) {
            return false;
        }
        let Some(agent) = by_id.get(current) else {
            return false;
        };
        let eff_routed_host = agent.routed_by_host_id().unwrap_or(remote_host_id);
        if agent.routed_by_agent_id() == Some(caller_agent_id) && eff_routed_host == caller_host_id
        {
            return true;
        }
        let Some(parent_id) = agent.parent_agent_id.as_deref() else {
            return false;
        };
        let eff_parent_host = agent.parent_host_id.as_deref().unwrap_or(remote_host_id);
        if parent_id == caller_agent_id && eff_parent_host == caller_host_id {
            return true;
        }
        if eff_parent_host != remote_host_id {
            return false;
        }
        current = parent_id;
    }
    false
}
