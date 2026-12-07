//! Transport-neutral Orbit Orchestration Tool Catalog.
//!
//! Exposed to agents via the built-in MCP Server (`POST /mcp/agents`) and `orbit mcp` stdio bridge.
//! Exposes a compact Core Pack (13 tools, including `orbit_tool_search`) plus 7 deferred Capability
//! Packs (20 total composite tools) discovered and invoked on demand via `orbit_tool_search`
//! (aligned with Claude Code `ToolSearch` / Codex `tool_search`) so `tools/list` never mutates
//! mid-conversation and normal chats never guess capability packs from prompt keywords. Enabled
//! plugin operations add one shared catalog entry. Legacy tool names remain available through
//! `execute_tool`.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::Context as _;
use chrono::{DateTime, Utc};
use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentMessageKind, AgentStatus, AgentSummary,
    ArtifactKind, BestOfNCandidateSpec, BrowserActionRequest, DagStepSpec, ForkTarget, McpToolPack,
    McpToolPolicy, MeshScope, MonitorKind, PendingPermissionSummary, ProviderKind, ReasoningEffort,
    ScheduleNewAgentConfig, ScheduleStatus, ScheduleTarget, SessionMode, TimelinePayload,
    ToolCallDetail, WireMessage, WorkspaceIsolation, WorktreeCreateMode, WorktreeHandoffDirection,
    WorktreeHandoffMode,
};
use orbit_store::{ReceiptOutcome, UpsertArtifactInput};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::browser::CreateBrowserSessionSpec;
use crate::connected_hosts::RemoteHostEvent;
use crate::goals::{GoalCriterionPatch, StartGoalSpec, StartMonitorSpec, authorize_agent_control};
use crate::manager::{
    AgentOrchestrator, CreateAgentSpec, CreateWorkspaceSpec, DaemonBroadcast,
    ExecuteWorktreeHandoffSpec, ForkAgentSpec,
};
use crate::messaging::{AgentPromptSource, QueuedAgentMessage};
use crate::workflows::{
    StartBatchFanoutSpec, StartBestOfNSpec, StartDagWorkflowSpec, authorize_workflow_cancel,
    authorize_workflow_launch_from_caller, clamp_workflow_session_mode,
    validate_mcp_verify_command,
};

pub const LABEL_MCP_PACKS: &str = "orbit.mcp_packs";

#[derive(Debug, Clone)]
pub struct ToolDefinition {
    pub name: &'static str,
    pub description: &'static str,
    pub input_schema: Value,
}

#[derive(Debug, Clone)]
struct PackToolDefinition {
    pack: McpToolPack,
    def: ToolDefinition,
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

/// Default startup MCP capability packs locked for a newly launched agent session.
///
/// Sessions always start with the minimal `Core` pack (including `orbit_tool_search` for on-demand
/// deferred tool discovery & invocation, matching Claude Code `ToolSearch` / Codex `tool_search`),
/// avoiding brittle keyword heuristics on user prompts while keeping `tools/list` cache-stable.
pub fn default_startup_mcp_packs() -> Vec<McpToolPack> {
    vec![McpToolPack::Core]
}

pub fn format_mcp_packs_label(packs: &[McpToolPack]) -> String {
    packs.iter().map(|p| p.slug()).collect::<Vec<_>>().join(",")
}

pub fn parse_mcp_packs_label(raw: &str) -> Vec<McpToolPack> {
    let mut packs = Vec::new();
    for part in raw.split(',') {
        if let Some(p) = McpToolPack::parse_slug(part)
            && !packs.contains(&p)
        {
            packs.push(p);
        }
    }
    if !packs.contains(&McpToolPack::Core) {
        packs.insert(0, McpToolPack::Core);
    }
    packs
}

/// Resolve the effective `McpToolPolicy` for an optional calling agent.
pub fn resolve_caller_policy(
    runtime: &DaemonRuntime,
    caller_agent_id: Option<&str>,
) -> McpToolPolicy {
    let Some(cid) = caller_agent_id else {
        return McpToolPolicy::default();
    };
    let Some(agent) = runtime.store.get_agent(cid).ok().flatten() else {
        return McpToolPolicy::default();
    };
    let Some(pid) = agent.profile_id.as_deref() else {
        return McpToolPolicy::default();
    };
    runtime
        .store
        .get_profile(pid)
        .ok()
        .flatten()
        .map(|p| p.mcp_policy)
        .unwrap_or_default()
}

pub fn resolve_effective_packs(
    runtime: &DaemonRuntime,
    caller_agent_id: Option<&str>,
    policy: &McpToolPolicy,
) -> Vec<McpToolPack> {
    if !policy.enabled {
        return Vec::new();
    }
    let mut base: Vec<McpToolPack> = if let Some(ref explicit) = policy.enabled_packs {
        explicit.clone()
    } else if let Some(cid) = caller_agent_id {
        if let Some(agent) = runtime.store.get_agent(cid).ok().flatten() {
            if let Some(raw_packs) = agent.labels.get(LABEL_MCP_PACKS) {
                parse_mcp_packs_label(raw_packs)
            } else {
                vec![McpToolPack::Core]
            }
        } else {
            vec![McpToolPack::Core]
        }
    } else {
        // External MCP clients (no caller_agent_id) see the full 20-tool catalog unless disabled.
        McpToolPack::ALL.to_vec()
    };

    // Dynamically expose `orbit_goal` whenever the calling agent has an active or paused Goal so
    // the agent can call `get_goal` / `update_goal` / `pause_goal` / `complete_goal` immediately
    // without requiring an extra `orbit_tool_search` hop.
    if let Some(cid) = caller_agent_id
        && !base.contains(&McpToolPack::Goals)
        && runtime
            .store
            .get_active_goal_for_agent(cid)
            .ok()
            .flatten()
            .is_some()
    {
        base.push(McpToolPack::Goals);
    }

    let mut out = Vec::with_capacity(base.len());
    for pack in base {
        if !policy.disabled_packs.contains(&pack) && !out.contains(&pack) {
            out.push(pack);
        }
    }
    out
}

pub fn list_tool_definitions(policy: &McpToolPolicy) -> Vec<ToolDefinition> {
    if !policy.enabled {
        return Vec::new();
    }
    let allowed_packs: Vec<McpToolPack> = policy
        .enabled_packs
        .as_deref()
        .unwrap_or(&McpToolPack::ALL)
        .iter()
        .copied()
        .filter(|p| !policy.disabled_packs.contains(p))
        .collect();
    pack_tool_definitions()
        .into_iter()
        .filter(|entry| {
            allowed_packs.contains(&entry.pack)
                && !policy.disabled_tools.iter().any(|d| d == entry.def.name)
        })
        .map(|entry| entry.def)
        .collect()
}

fn plugin_tool_definition() -> PackToolDefinition {
    PackToolDefinition {
        pack: McpToolPack::Core,
        def: ToolDefinition {
            name: "orbit_plugin",
            description: "List enabled plugin operations or call one on this host.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "action": { "type": "string", "enum": ["list", "call"] },
                    "plugin": { "type": "string" },
                    "op": { "type": "string" },
                    "input": {
                        "type": "string",
                        "description": "Optional JSON-encoded input payload."
                    }
                },
                "required": ["action"],
                "additionalProperties": false
            }),
        },
    }
}

pub fn list_tool_definitions_for_caller(
    runtime: &DaemonRuntime,
    caller_agent_id: Option<&str>,
    policy: &McpToolPolicy,
) -> Vec<ToolDefinition> {
    if !policy.enabled {
        return Vec::new();
    }
    let packs = resolve_effective_packs(runtime, caller_agent_id, policy);
    let is_router_or_external = match caller_agent_id {
        None => true,
        Some(cid) => runtime
            .store
            .get_agent(cid)
            .ok()
            .flatten()
            .is_some_and(|a| a.is_personal_router()),
    };
    let router_tools: Vec<PackToolDefinition> = if is_router_or_external {
        vec![
            PackToolDefinition {
                pack: McpToolPack::Core,
                def: ToolDefinition {
                    name: "dispatch_conversation",
                    description: "Launch a user-visible Sidebar Conversation on the local or remote host inside a Project or Mission Workspace (notifies you asynchronously on completion).",
                    input_schema: json!({
                        "type": "object",
                        "properties": {
                            "host_id": { "type": "string", "description": "Target host ID (omit for local host)." },
                            "mesh_id": { "type": "string" },
                            "workspace_id": { "type": "string", "description": "Existing Mission Workspace ID to reuse, if applicable." },
                            "cwd": { "type": "string", "description": "Target project directory path." },
                            "provider": { "type": "string" },
                            "acp_agent_id": { "type": "string" },
                            "model": { "type": "string" },
                            "effort": { "type": "string", "enum": ["off", "low", "medium", "high", "xhigh", "max", "ultra"] },
                            "fast_mode": { "type": "boolean" },
                            "mode": { "type": "string", "enum": ["inherit", "plan", "ask", "auto", "accept_edits", "full_access"], "description": "Omit=inherit." },
                            "profile_id": { "type": "string" },
                            "worktree": { "type": "boolean" },
                            "branch": { "type": "string" },
                            "base_ref": { "type": "string" },
                            "title": { "type": "string" },
                            "handle": { "type": "string" },
                            "initial_prompt": { "type": "string" },
                            "notify_on_finish": { "type": "boolean", "default": true },
                            "idempotency_key": { "type": "string" }
                        },
                        "required": ["initial_prompt"],
                        "additionalProperties": false
                    }),
                },
            },
            PackToolDefinition {
                pack: McpToolPack::Core,
                def: ToolDefinition {
                    name: "reclaim_conversation",
                    description: "Harvest and archive a completed Sidebar Conversation ONLY when the user explicitly instructs you to reclaim/archive it (never call automatically on completion).",
                    input_schema: json!({
                        "type": "object",
                        "properties": {
                            "agent_id": { "type": "string" },
                            "host_id": { "type": "string" },
                            "mesh_id": { "type": "string" },
                            "summary_note": { "type": "string", "description": "Optional concise 1-2 line outcome note to record." },
                            "append_to_workspace_board": { "type": "boolean", "default": false }
                        },
                        "required": ["agent_id"],
                        "additionalProperties": false
                    }),
                },
            },
        ]
    } else {
        Vec::new()
    };
    let plugin = runtime.plugins.has_ops().then(plugin_tool_definition);
    pack_tool_definitions()
        .into_iter()
        .chain(router_tools)
        .chain(plugin)
        .filter(|entry| {
            packs.contains(&entry.pack)
                && !policy.disabled_tools.iter().any(|d| d == entry.def.name)
        })
        .map(|entry| entry.def)
        .collect()
}

fn tool_pack_for_canonical_name(canonical_name: &str) -> McpToolPack {
    match canonical_name {
        "browser_open"
        | "browser_snapshot"
        | "browser_screenshot"
        | "browser_click"
        | "browser_type"
        | "browser_scroll"
        | "browser_press_key"
        | "browser_select_option"
        | "browser_upload_file"
        | "browser_pick_element"
        | "browser_close"
        | "orbit_browser" => McpToolPack::Browser,
        "create_schedule" | "list_schedules" | "inspect_schedule" | "pause_schedule"
        | "resume_schedule" | "update_schedule" | "schedule_logs" | "run_schedule_once"
        | "delete_schedule" | "create_heartbeat" | "delete_heartbeat" | "orbit_schedule" => {
            McpToolPack::Schedules
        }
        "run_batch_fanout"
        | "run_dag_workflow"
        | "run_best_of_n"
        | "get_workflow_status"
        | "cancel_workflow"
        | "orbit_workflow" => McpToolPack::Workflows,
        "start_goal"
        | "get_goal"
        | "update_goal_progress"
        | "pause_goal"
        | "complete_goal"
        | "start_monitor"
        | "stop_monitor"
        | "orbit_goal" => McpToolPack::Goals,
        "list_terminals" | "create_terminal" | "capture_terminal" | "send_terminal_keys"
        | "kill_terminal" | "orbit_terminal" => McpToolPack::Terminals,
        "publish_artifact" | "list_artifacts" | "read_artifact" | "delete_artifact"
        | "orbit_artifact" => McpToolPack::Artifacts,
        "lsp_diagnostics" | "lsp_symbols" | "lsp_goto_definition" | "orbit_lsp" => McpToolPack::Lsp,
        _ => McpToolPack::Core,
    }
}

fn resolve_composite_dispatch(name: &str, args: &Value) -> anyhow::Result<&'static str> {
    let action = args
        .get("action")
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_ascii_lowercase());
    let req_action = || {
        action
            .as_deref()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| anyhow::anyhow!("missing required parameter `action` for `{name}`"))
    };

    match name {
        "workspace_peers" => {
            if opt_str(args, "handle").is_some() {
                Ok("read_peer_context")
            } else {
                Ok("workspace_peers")
            }
        }
        "workspace_board" => {
            let act = action.as_deref().unwrap_or_else(|| {
                if args.get("content").and_then(|v| v.as_str()).is_some() {
                    "update"
                } else {
                    "read"
                }
            });
            match act {
                "read" => Ok("workspace_board_read"),
                "update" | "write" => Ok("workspace_board_update"),
                other => anyhow::bail!("unsupported `workspace_board` action `{other}`"),
            }
        }
        "orbit_agent" => match req_action()? {
            "list" => Ok("list_agents"),
            "status" => Ok("get_agent_status"),
            "activity" => Ok("get_agent_activity"),
            "wait" | "await" => Ok("wait_agents"),
            "fork" => Ok("fork_agent"),
            "update" => Ok("update_agent"),
            "set_mode" | "mode" => Ok("set_agent_mode"),
            "cancel" | "interrupt" => Ok("cancel_agent"),
            "archive" => Ok("archive_agent"),
            "harvest" | "reclaim" => Ok("reclaim_conversation"),
            "kill" | "delete" => Ok("kill_agent"),
            "move_workspace" | "move" => Ok("move_agent_to_workspace"),
            other => anyhow::bail!("unsupported `orbit_agent` action `{other}`"),
        },
        "orbit_workspace" => match req_action()? {
            "create" => Ok("create_workspace"),
            "list" => Ok("list_workspaces"),
            "rename" => Ok("rename_workspace"),
            "update_goal" | "set_goal" => Ok("update_workspace_goal"),
            "reset_board" | "refresh_board" => Ok("reset_workspace_board"),
            "archive" => Ok("archive_workspace"),
            "list_scripts" => Ok("list_workspace_scripts"),
            "start_script" => Ok("start_workspace_script"),
            "stop_script" => Ok("stop_workspace_script"),
            other => anyhow::bail!("unsupported `orbit_workspace` action `{other}`"),
        },
        "orbit_timer" => match req_action()? {
            "create" => Ok("create_timer"),
            "list" => Ok("list_timers"),
            "cancel" => Ok("cancel_timer"),
            other => anyhow::bail!("unsupported `orbit_timer` action `{other}`"),
        },
        "orbit_control" => match req_action()? {
            "list_profiles" | "profiles" => Ok("list_profiles"),
            "list_providers" | "providers" => Ok("list_providers"),
            "list_models" | "models" => Ok("list_models"),
            "list_hosts" | "hosts" => Ok("list_hosts"),
            "list_pending_permissions" | "list_permissions" | "permissions" => {
                Ok("list_pending_permissions")
            }
            "respond_permission" | "respond_to_permission" => Ok("respond_to_permission"),
            "recommend_permission" | "recommend_to_permission" => Ok("recommend_permission"),
            "list_projects" | "projects" => Ok("list_projects"),
            "inspect_project_context" | "project_context" => Ok("inspect_project_context"),
            "resolve_task_route" => Ok("resolve_task_route"),
            "get_task_routing_policy" => Ok("get_task_routing_policy"),
            "run_qa_verification" => Ok("run_qa_verification"),
            other => anyhow::bail!("unsupported `orbit_control` action `{other}`"),
        },
        "orbit_browser" => match req_action()? {
            "open" => Ok("browser_open"),
            "snapshot" => Ok("browser_snapshot"),
            "screenshot" => Ok("browser_screenshot"),
            "click" => Ok("browser_click"),
            "type" => Ok("browser_type"),
            "scroll" => Ok("browser_scroll"),
            "press_key" => Ok("browser_press_key"),
            "select_option" => Ok("browser_select_option"),
            "upload_file" => Ok("browser_upload_file"),
            "pick_element" => Ok("browser_pick_element"),
            "close" => Ok("browser_close"),
            other => anyhow::bail!("unsupported `orbit_browser` action `{other}`"),
        },
        "orbit_schedule" => match req_action()? {
            "create" => Ok("create_schedule"),
            "list" => Ok("list_schedules"),
            "inspect" => Ok("inspect_schedule"),
            "update" => Ok("update_schedule"),
            "pause" => Ok("pause_schedule"),
            "resume" => Ok("resume_schedule"),
            "run_once" => Ok("run_schedule_once"),
            "logs" => Ok("schedule_logs"),
            "delete" => Ok("delete_schedule"),
            "create_heartbeat" | "heartbeat_add" => Ok("create_heartbeat"),
            "delete_heartbeat" | "heartbeat_delete" => Ok("delete_heartbeat"),
            other => anyhow::bail!("unsupported `orbit_schedule` action `{other}`"),
        },
        "orbit_workflow" => match req_action()? {
            "batch_fanout" | "batch" => Ok("run_batch_fanout"),
            "dag" => Ok("run_dag_workflow"),
            "best_of_n" => Ok("run_best_of_n"),
            "status" => Ok("get_workflow_status"),
            "cancel" => Ok("cancel_workflow"),
            other => anyhow::bail!("unsupported `orbit_workflow` action `{other}`"),
        },
        "orbit_goal" => match req_action()? {
            "start_goal" | "start" => Ok("start_goal"),
            "get_goal" | "get" | "status" => Ok("get_goal"),
            "update_goal" | "update_goal_progress" | "update" => Ok("update_goal_progress"),
            "pause_goal" | "pause" => Ok("pause_goal"),
            "complete_goal" | "complete" => Ok("complete_goal"),
            "start_monitor" => Ok("start_monitor"),
            "stop_monitor" => Ok("stop_monitor"),
            other => anyhow::bail!("unsupported `orbit_goal` action `{other}`"),
        },
        "orbit_terminal" => match req_action()? {
            "list" => Ok("list_terminals"),
            "create" => Ok("create_terminal"),
            "capture" => Ok("capture_terminal"),
            "send_keys" | "keys" => Ok("send_terminal_keys"),
            "kill" => Ok("kill_terminal"),
            other => anyhow::bail!("unsupported `orbit_terminal` action `{other}`"),
        },
        "orbit_artifact" => match req_action()? {
            "publish" => Ok("publish_artifact"),
            "list" => Ok("list_artifacts"),
            "read" => Ok("read_artifact"),
            "delete" => Ok("delete_artifact"),
            other => anyhow::bail!("unsupported `orbit_artifact` action `{other}`"),
        },
        "orbit_lsp" => match req_action()? {
            "diagnostics" => Ok("lsp_diagnostics"),
            "symbols" => Ok("lsp_symbols"),
            "goto_definition" => Ok("lsp_goto_definition"),
            other => anyhow::bail!("unsupported `orbit_lsp` action `{other}`"),
        },
        _ => Ok(""),
    }
}

/// Single source of truth determining whether an Orbit MCP tool call is strictly read-only.
///
/// Enforced **both** server-side in `mcp.rs` (for per-worker `/btw` read-only capability tokens)
/// and client-side in `guardian.rs`. Fail-closed: unknown tools, missing/invalid actions, and
/// mutating arguments (such as `workspace_board` carrying `content` without `action`) return `false`.
pub fn is_read_only_mcp_invocation(tool_name: &str, args: &Value) -> bool {
    let trimmed = tool_name.trim();
    let lower = trimmed.to_ascii_lowercase();
    let bare = lower
        .strip_prefix("mcp__orbit__")
        .or_else(|| lower.strip_prefix("orbit/"))
        .unwrap_or(lower.as_str());

    if bare == "orbit_tool_search" {
        let action = args
            .get("action")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or("");
        if action.eq_ignore_ascii_case("search") {
            return true;
        }
        if action.eq_ignore_ascii_case("call") {
            let Some(target_tool) = args
                .get("tool")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                return false;
            };
            let target_lower = target_tool.to_ascii_lowercase();
            let target_bare = target_lower
                .strip_prefix("mcp__orbit__")
                .or_else(|| target_lower.strip_prefix("orbit/"))
                .unwrap_or(target_lower.as_str());
            if target_bare == "orbit_tool_search" {
                return false;
            }
            let target_args = match args.get("arguments") {
                None | Some(Value::Null) => json!({}),
                Some(Value::Object(map)) => Value::Object(map.clone()),
                Some(Value::String(raw)) => {
                    let t = raw.trim();
                    if t.is_empty() {
                        json!({})
                    } else {
                        match serde_json::from_str::<Value>(t) {
                            Ok(Value::Object(map)) => Value::Object(map),
                            _ => return false,
                        }
                    }
                }
                _ => return false,
            };
            return is_read_only_mcp_invocation_non_search(target_bare, &target_args);
        }
        return false;
    }

    is_read_only_mcp_invocation_non_search(bare, args)
}

fn is_read_only_mcp_invocation_non_search(bare: &str, args: &Value) -> bool {
    if bare == "orbit_memory" {
        return args
            .get("action")
            .and_then(Value::as_str)
            .is_some_and(|a| a.trim().eq_ignore_ascii_case("recall"));
    }
    if bare == "orbit_plugin" {
        return false;
    }

    let resolved = match resolve_composite_dispatch(bare, args) {
        Ok("") => bare,
        Ok(canonical) => canonical,
        Err(_) => return false,
    };

    if resolved == "wait_agents" {
        return args
            .get("suppress_finish_notifications")
            .and_then(Value::as_bool)
            == Some(false);
    }

    matches!(
        resolved,
        "workspace_peers"
            | "read_peer_context"
            | "workspace_board_read"
            | "list_agents"
            | "get_agent_status"
            | "get_agent_activity"
            | "list_workspaces"
            | "list_workspace_scripts"
            | "list_timers"
            | "list_profiles"
            | "list_providers"
            | "list_models"
            | "list_hosts"
            | "list_pending_permissions"
            | "list_projects"
            | "inspect_project_context"
            | "list_schedules"
            | "inspect_schedule"
            | "schedule_logs"
            | "get_workflow_status"
            | "get_goal"
            | "list_terminals"
            | "list_artifacts"
            | "read_artifact"
            | "lsp_diagnostics"
            | "lsp_symbols"
            | "lsp_goto_definition"
    )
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
    let policy = resolve_caller_policy(runtime, caller_agent_id);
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
    let caller = caller_agent_id.and_then(|id| runtime.store.get_agent(id).ok().flatten());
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
            if let Ok((saved_ev, mutated)) = runtime
                .store
                .append_timeline_event_deduped(cid, 1, None, notice)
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
                if let Ok((saved_ev, mutated)) = runtime
                    .store
                    .append_timeline_event_deduped(cid, 1, None, notice)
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

async fn execute_tool_inner(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    name: &str,
    args: &Value,
) -> anyhow::Result<Value> {
    let caller = caller_agent_id.and_then(|id| rt.store.get_agent(id).ok().flatten());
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
                    WireMessage::CreateAgent {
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
                    },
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
                            WireMessage::UpdateAgent {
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
                            },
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
                match res {
                    Ok(a) => a,
                    Err(e) => {
                        if let Some(ref idem) = idempotency_key {
                            let _ = rt.store.delete_pending_receipt("create_agent", idem);
                        }
                        return Err(e);
                    }
                }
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
                        WireMessage::SendPrompt {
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
                        },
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
                    WireMessage::UpdateAgent {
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
                    },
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
                        WireMessage::CreateWorkspace {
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
                        },
                        Duration::from_secs(30),
                    )
                    .await?;
                match resp {
                    WireMessage::WorkspaceCreated { workspace, .. } => workspace,
                    WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
                    _ => anyhow::bail!("unexpected remote reply to create_workspace"),
                }
            } else {
                rt.orchestrator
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
                    .await?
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
                    rt.orchestrator
                        .preview_worktree_handoff_with_agent(
                            &workspace_id,
                            resolved_agent_id.as_deref(),
                            direction,
                            target_workspace_id.as_deref(),
                            include_committed,
                        )
                        .await?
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
                rt.orchestrator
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
                    .await?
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

#[allow(clippy::too_many_arguments)]
async fn execute_tool_inner_collab(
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
                    WireMessage::ForkAgent {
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
                    },
                    Duration::from_secs(30),
                )
                .await?
                {
                    WireMessage::AgentForked {
                        agent, workspace, ..
                    } => (agent, workspace),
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
                        WireMessage::UpdateAgent {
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
                        },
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
                    WireMessage::UpsertArtifact {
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
                    },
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
                .map_err(|e| anyhow::anyhow!("publish_artifact worker failed: {e}"))??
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
                tokio::task::spawn_blocking(move || orch.get_artifact(&aid_owned, version))
                    .await
                    .map_err(|e| anyhow::anyhow!("read_artifact worker failed: {e}"))??
                    .ok_or_else(|| anyhow::anyhow!("artifact `{artifact_id}` not found"))?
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

async fn execute_tool_inner_ops(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    target_mesh_id: Option<String>,
    target_host: Option<String>,
    name: &str,
    args: &Value,
) -> anyhow::Result<Value> {
    match name {
        // ==================== AUTONOMOUS GOAL MODE & MONITORS ====================
        "start_goal" => {
            let objective = str_arg(args, "objective")?;
            let agent_id = opt_str(args, "agent_id")
                .or_else(|| {
                    if target_host.is_none() {
                        caller_agent_id.map(ToOwned::to_owned)
                    } else {
                        None
                    }
                })
                .ok_or_else(|| anyhow::anyhow!("missing required parameter `agent_id`"))?;
            let criteria: Vec<String> = args
                .get("criteria")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| {
                            v.as_str()
                                .or_else(|| v.get("label").and_then(Value::as_str))
                                .or_else(|| v.get("id").and_then(Value::as_str))
                                .map(str::trim)
                        })
                        .filter(|s| !s.is_empty())
                        .map(ToOwned::to_owned)
                        .collect()
                })
                .unwrap_or_default();
            let verify_command = opt_str(args, "verify_command");
            let max_iterations = args
                .get("max_iterations")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok());
            let max_duration_secs = args.get("max_duration_secs").and_then(Value::as_u64);

            let goal = if let Some(ref remote_host_id) = target_host {
                authorize_remote_agent_control(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    caller_agent_id,
                    &agent_id,
                )
                .await?;
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::StartGoalRun {
                        request_id: req_id,
                        agent_id,
                        objective,
                        criteria,
                        verify_command,
                        max_iterations,
                        max_duration_secs,
                        replace_existing: args
                            .get("replace_existing")
                            .and_then(Value::as_bool)
                            .unwrap_or(false),
                        dispatch_initial_prompt: None,
                    },
                    Duration::from_secs(20),
                )
                .await?
                {
                    WireMessage::GoalRunUpdated { goal, .. } => goal,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}")
                    }
                    _ => anyhow::bail!("unexpected remote reply to start_goal"),
                }
            } else {
                authorize_agent_control(&rt.store, caller_agent_id, &agent_id)
                    .map_err(|e| anyhow::anyhow!("{e}"))?;
                let is_self_call = caller_agent_id == Some(agent_id.as_str());
                Box::pin(
                    rt.goals.start_goal(StartGoalSpec {
                        agent_id,
                        objective,
                        criteria,
                        verify_command,
                        max_iterations,
                        max_duration_secs,
                        // Don't interrupt the calling agent's own active turn
                        dispatch_initial_prompt: !is_self_call,
                        replace_existing: args
                            .get("replace_existing")
                            .and_then(Value::as_bool)
                            .unwrap_or(false),
                        from_human: false,
                    }),
                )
                .await
                .map_err(|e| anyhow::anyhow!("{e}"))?
            };

            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "goal": goal,
            }))
        }

        "get_goal" => {
            if target_host.is_some() {
                anyhow::bail!("`get_goal` operates on the local host goal run");
            }
            let goal_id = opt_str(args, "goal_id");
            let agent_id =
                opt_str(args, "agent_id").or_else(|| caller_agent_id.map(ToOwned::to_owned));
            let goal = rt
                .goals
                .get_goal_for_tool(caller_agent_id, goal_id.as_deref(), agent_id.as_deref())
                .map_err(|e| anyhow::anyhow!("{e}"))?;
            let now_ms = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis() as u64)
                .unwrap_or(0);
            let elapsed_secs = goal
                .as_ref()
                .map(|g| crate::goals::effective_active_duration_secs(g, now_ms));
            Ok(json!({
                "active": goal.is_some(),
                "goal": goal,
                "elapsed_secs": elapsed_secs,
                "elapsed_human": elapsed_secs.map(crate::goals::format_duration_human),
            }))
        }

        "pause_goal" => {
            if target_host.is_some() {
                anyhow::bail!("`pause_goal` operates on the local host goal run");
            }
            let goal_id = opt_str(args, "goal_id");
            let agent_id =
                opt_str(args, "agent_id").or_else(|| caller_agent_id.map(ToOwned::to_owned));
            let reason = opt_str(args, "reason")
                .or_else(|| opt_str(args, "summary"))
                .or_else(|| opt_str(args, "note"))
                .unwrap_or_default();
            let goal = rt
                .goals
                .pause_goal_by_agent(
                    caller_agent_id,
                    goal_id.as_deref(),
                    agent_id.as_deref(),
                    &reason,
                )
                .await
                .map_err(|e| anyhow::anyhow!("{e}"))?;
            Ok(json!({
                "goal": goal,
                "message": "Goal paused until the user sends a follow-up message or clicks Resume."
            }))
        }

        "update_goal_progress" => {
            if target_host.is_some() {
                anyhow::bail!("`update_goal_progress` operates on the local host goal run");
            }
            let goal_id = opt_str(args, "goal_id");
            let agent_id =
                opt_str(args, "agent_id").or_else(|| caller_agent_id.map(ToOwned::to_owned));
            let note = opt_str(args, "note");
            let mut patches = Vec::new();
            let batch_updates = args
                .get("criteria_updates")
                .and_then(Value::as_array)
                .or_else(|| args.get("criteria").and_then(Value::as_array));
            if let Some(arr) = batch_updates {
                for item in arr {
                    if let Some(raw_label) = item.as_str().map(str::trim).filter(|s| !s.is_empty())
                    {
                        let passed = args.get("passed").and_then(Value::as_bool).unwrap_or(true);
                        patches.push(GoalCriterionPatch {
                            id_or_label: raw_label.to_string(),
                            passed,
                        });
                        continue;
                    }
                    let key = item
                        .get("id")
                        .and_then(Value::as_str)
                        .or_else(|| item.get("label").and_then(Value::as_str))
                        .unwrap_or_default()
                        .trim();
                    let passed = item.get("passed").and_then(Value::as_bool).unwrap_or(true);
                    if !key.is_empty() {
                        patches.push(GoalCriterionPatch {
                            id_or_label: key.to_string(),
                            passed,
                        });
                    }
                }
            }
            if let Some(single_id) =
                opt_str(args, "criterion_id").or_else(|| opt_str(args, "criterion"))
            {
                let passed = args.get("passed").and_then(Value::as_bool).unwrap_or(true);
                patches.push(GoalCriterionPatch {
                    id_or_label: single_id,
                    passed,
                });
            }
            let goal = rt
                .goals
                .update_goal_progress(
                    caller_agent_id,
                    goal_id.as_deref(),
                    agent_id.as_deref(),
                    patches,
                    note,
                )
                .await
                .map_err(|e| anyhow::anyhow!("{e}"))?;
            Ok(json!({ "goal": goal }))
        }

        "complete_goal" => {
            if target_host.is_some() {
                anyhow::bail!("`complete_goal` operates on the local host goal run");
            }
            let goal_id = opt_str(args, "goal_id");
            let agent_id =
                opt_str(args, "agent_id").or_else(|| caller_agent_id.map(ToOwned::to_owned));
            let summary = opt_str(args, "summary");
            let failed = args.get("failed").and_then(Value::as_bool).unwrap_or(false);
            let goal = rt
                .goals
                .complete_goal(
                    caller_agent_id,
                    goal_id.as_deref(),
                    agent_id.as_deref(),
                    summary,
                    failed,
                )
                .await
                .map_err(|e| anyhow::anyhow!("{e}"))?;
            Ok(json!({ "goal": goal }))
        }

        "start_monitor" => {
            let agent_id = opt_str(args, "agent_id")
                .or_else(|| {
                    if target_host.is_none() {
                        caller_agent_id.map(ToOwned::to_owned)
                    } else {
                        None
                    }
                })
                .ok_or_else(|| anyhow::anyhow!("missing required parameter `agent_id`"))?;
            let name = opt_str(args, "name").unwrap_or_default();
            let expires_in_secs = args.get("expires_in_secs").and_then(Value::as_u64);
            let kind_str = str_arg(args, "kind")?.to_ascii_lowercase();
            let kind = match kind_str.as_str() {
                "command_stream" | "command" => {
                    let command = str_arg(args, "command")?;
                    let cmd_args: Vec<String> = args
                        .get("args")
                        .and_then(Value::as_array)
                        .map(|arr| {
                            arr.iter()
                                .filter_map(|v| v.as_str().map(ToOwned::to_owned))
                                .collect()
                        })
                        .unwrap_or_default();
                    let pattern = opt_str(args, "pattern");
                    MonitorKind::CommandStream {
                        command,
                        args: cmd_args,
                        pattern,
                    }
                }
                "log_file_tail" | "log_tail" | "file" => {
                    let path = str_arg(args, "path")?;
                    let pattern = str_arg(args, "pattern")?;
                    MonitorKind::LogFileTail { path, pattern }
                }
                "http_health" | "http" => {
                    let url = str_arg(args, "url")?;
                    let expect_status = args
                        .get("expect_status")
                        .and_then(Value::as_u64)
                        .and_then(|v| u16::try_from(v).ok())
                        .unwrap_or(200);
                    let interval_secs = args
                        .get("interval_secs")
                        .and_then(Value::as_u64)
                        .unwrap_or(30);
                    MonitorKind::HttpHealth {
                        url,
                        expect_status,
                        interval_secs,
                    }
                }
                other => {
                    anyhow::bail!(
                        "unsupported monitor kind `{other}`; expected `command_stream`, `log_file_tail`, or `http_health`"
                    )
                }
            };

            let monitor = if let Some(ref remote_host_id) = target_host {
                authorize_remote_agent_control(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    caller_agent_id,
                    &agent_id,
                )
                .await?;
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::StartMonitorWatch {
                        request_id: req_id,
                        agent_id,
                        name,
                        kind,
                        expires_in_secs,
                    },
                    Duration::from_secs(20),
                )
                .await?
                {
                    WireMessage::MonitorWatchUpdated { monitor, .. } => monitor,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}")
                    }
                    _ => anyhow::bail!("unexpected remote reply to start_monitor"),
                }
            } else {
                authorize_agent_control(&rt.store, caller_agent_id, &agent_id)
                    .map_err(|e| anyhow::anyhow!("{e}"))?;
                rt.goals
                    .start_monitor(StartMonitorSpec {
                        agent_id,
                        name,
                        kind,
                        expires_in_secs,
                    })
                    .await
                    .map_err(|e| anyhow::anyhow!("{e}"))?
            };

            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "monitor": monitor,
            }))
        }

        "stop_monitor" => {
            let monitor_id = str_arg(args, "monitor_id")?;
            let monitor = if let Some(ref remote_host_id) = target_host {
                if caller_agent_id.is_some() {
                    let list_req = Uuid::new_v4();
                    let owner_agent_id = match send_scoped_peer_rpc(
                        rt,
                        target_mesh_id.as_deref(),
                        remote_host_id,
                        list_req,
                        WireMessage::ListMonitorWatches {
                            request_id: list_req,
                            agent_id: None,
                        },
                        Duration::from_secs(15),
                    )
                    .await?
                    {
                        WireMessage::MonitorWatchesSnapshot { monitors, .. } => monitors
                            .into_iter()
                            .find(|m| m.monitor_id == monitor_id)
                            .map(|m| m.agent_id)
                            .ok_or_else(|| {
                                anyhow::anyhow!(
                                    "monitor `{monitor_id}` not found on host `{remote_host_id}`"
                                )
                            })?,
                        WireMessage::RpcError { message, .. } => {
                            anyhow::bail!("remote host `{remote_host_id}` error: {message}")
                        }
                        _ => anyhow::bail!("unexpected remote reply to list_monitor_watches"),
                    };
                    authorize_remote_agent_control(
                        rt,
                        target_mesh_id.as_deref(),
                        remote_host_id,
                        caller_agent_id,
                        &owner_agent_id,
                    )
                    .await?;
                }
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::StopMonitorWatch {
                        request_id: req_id,
                        monitor_id,
                    },
                    Duration::from_secs(20),
                )
                .await?
                {
                    WireMessage::MonitorWatchUpdated { monitor, .. } => monitor,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}")
                    }
                    _ => anyhow::bail!("unexpected remote reply to stop_monitor"),
                }
            } else {
                let existing = rt
                    .store
                    .get_monitor_watch(&monitor_id)?
                    .ok_or_else(|| anyhow::anyhow!("monitor `{monitor_id}` not found"))?;
                authorize_agent_control(&rt.store, caller_agent_id, &existing.agent_id)
                    .map_err(|e| anyhow::anyhow!("{e}"))?;
                rt.goals
                    .stop_monitor(&monitor_id)
                    .await
                    .map_err(|e| anyhow::anyhow!("{e}"))?
            };
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "monitor": monitor,
            }))
        }

        // ==================== PURE-RUST CDP BROWSER AUTOMATION ====================
        "browser_open" => {
            let url = opt_str(args, "url");
            let existing_session_id = opt_str(args, "session_id");
            if let Some(session_id) = existing_session_id {
                let target_url = url.ok_or_else(|| {
                    anyhow::anyhow!("`url` is required when navigating an existing `session_id`")
                })?;
                authorize_browser_session_access(
                    rt,
                    target_mesh_id.as_deref(),
                    target_host.as_deref(),
                    caller_agent_id,
                    &session_id,
                )
                .await?;
                let mut out = execute_browser_action_tool(
                    rt,
                    target_mesh_id.as_deref(),
                    target_host.as_deref(),
                    caller_agent_id,
                    &session_id,
                    BrowserActionRequest::Navigate { url: target_url },
                )
                .await?;
                out.session.last_screenshot_base64 = None;
                return Ok(json!({
                    "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                    "session": out.session,
                    "elements": out.elements,
                    "text_excerpt": out.text_excerpt,
                    "captcha_detected": out.captcha_detected,
                }));
            }

            let headless = args.get("headless").and_then(Value::as_bool);
            let viewport_width = args
                .get("viewport_width")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok());
            let viewport_height = args
                .get("viewport_height")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok());
            let owner_agent_id = caller_agent_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            let workspace_root = owner_agent_id
                .as_deref()
                .and_then(|aid| rt.store.get_agent(aid).ok().flatten())
                .map(|a| a.cwd);

            let mut session = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::CreateBrowserSession {
                        request_id: req_id,
                        agent_id: owner_agent_id,
                        initial_url: url,
                        headless,
                        viewport_width,
                        viewport_height,
                        workspace_root,
                    },
                    Duration::from_secs(30),
                )
                .await?
                {
                    WireMessage::BrowserSessionUpdated { session, .. } => session,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}")
                    }
                    _ => anyhow::bail!("unexpected remote reply to browser_open"),
                }
            } else {
                rt.browser
                    .create_session(CreateBrowserSessionSpec {
                        agent_id: owner_agent_id,
                        initial_url: url,
                        headless,
                        viewport_width,
                        viewport_height,
                        workspace_root: workspace_root.map(PathBuf::from),
                    })
                    .await
                    .map_err(|e| anyhow::anyhow!("{e}"))?
            };
            session.last_screenshot_base64 = None;

            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "session": session,
            }))
        }

        "browser_snapshot" => {
            let session_id = str_arg(args, "session_id")?;
            authorize_browser_session_access(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
            )
            .await?;
            let mut out = execute_browser_action_tool(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
                BrowserActionRequest::Snapshot,
            )
            .await?;
            out.session.last_screenshot_base64 = None;
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "session": out.session,
                "elements": out.elements,
                "text_excerpt": out.text_excerpt,
                "captcha_detected": out.captcha_detected,
            }))
        }

        "browser_screenshot" => {
            let session_id = str_arg(args, "session_id")?;
            let full_page = args
                .get("full_page")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            authorize_browser_session_access(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
            )
            .await?;
            let mut out = execute_browser_action_tool(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
                BrowserActionRequest::Screenshot { full_page },
            )
            .await?;
            out.session.last_screenshot_base64 = None;
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "session": out.session,
                "elements": out.elements,
                "screenshot_base64": out.screenshot_base64,
                "text_excerpt": out.text_excerpt,
                "captcha_detected": out.captcha_detected,
            }))
        }

        "browser_click" => {
            let session_id = str_arg(args, "session_id")?;
            let ref_id = opt_str(args, "ref_id");
            let x = args.get("x").and_then(Value::as_f64);
            let y = args.get("y").and_then(Value::as_f64);
            authorize_browser_session_access(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
            )
            .await?;
            let mut out = execute_browser_action_tool(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
                BrowserActionRequest::Click { ref_id, x, y },
            )
            .await?;
            out.session.last_screenshot_base64 = None;
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "session": out.session,
                "elements": out.elements,
                "text_excerpt": out.text_excerpt,
                "captcha_detected": out.captcha_detected,
            }))
        }

        "browser_type" => {
            let session_id = str_arg(args, "session_id")?;
            let ref_id = opt_str(args, "ref_id");
            let text = str_arg(args, "text")?;
            let submit = args.get("submit").and_then(Value::as_bool).unwrap_or(false);
            authorize_browser_session_access(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
            )
            .await?;
            let mut out = execute_browser_action_tool(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
                BrowserActionRequest::Type {
                    ref_id,
                    text,
                    submit,
                },
            )
            .await?;
            out.session.last_screenshot_base64 = None;
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "session": out.session,
                "elements": out.elements,
                "text_excerpt": out.text_excerpt,
                "captcha_detected": out.captcha_detected,
            }))
        }

        "browser_scroll" => {
            let session_id = str_arg(args, "session_id")?;
            let delta_x = args.get("delta_x").and_then(Value::as_f64).unwrap_or(0.0);
            let delta_y = args.get("delta_y").and_then(Value::as_f64).unwrap_or(400.0);
            authorize_browser_session_access(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
            )
            .await?;
            let mut out = execute_browser_action_tool(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
                BrowserActionRequest::Scroll { delta_x, delta_y },
            )
            .await?;
            out.session.last_screenshot_base64 = None;
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "session": out.session,
                "elements": out.elements,
                "text_excerpt": out.text_excerpt,
                "captcha_detected": out.captcha_detected,
            }))
        }

        "browser_press_key" => {
            let session_id = str_arg(args, "session_id")?;
            let key = str_arg(args, "key")?;
            let modifiers = args
                .get("modifiers")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_str)
                        .map(str::to_string)
                        .collect::<Vec<_>>()
                })
                .unwrap_or_default();
            let ref_id = opt_str(args, "ref_id");
            authorize_browser_session_access(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
            )
            .await?;
            let mut out = execute_browser_action_tool(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
                BrowserActionRequest::PressKey {
                    key,
                    modifiers,
                    ref_id,
                },
            )
            .await?;
            out.session.last_screenshot_base64 = None;
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "session": out.session,
                "elements": out.elements,
                "text_excerpt": out.text_excerpt,
                "captcha_detected": out.captcha_detected,
            }))
        }

        "browser_select_option" => {
            let session_id = str_arg(args, "session_id")?;
            let ref_id = opt_str(args, "ref_id");
            let selector = opt_str(args, "selector");
            let value = opt_str(args, "value");
            let label = opt_str(args, "label");
            let index = args
                .get("index")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok());
            authorize_browser_session_access(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
            )
            .await?;
            let mut out = execute_browser_action_tool(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
                BrowserActionRequest::SelectOption {
                    ref_id,
                    selector,
                    value,
                    label,
                    index,
                },
            )
            .await?;
            out.session.last_screenshot_base64 = None;
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "session": out.session,
                "elements": out.elements,
                "text_excerpt": out.text_excerpt,
                "captcha_detected": out.captcha_detected,
            }))
        }

        "browser_upload_file" => {
            let session_id = str_arg(args, "session_id")?;
            let ref_id = opt_str(args, "ref_id");
            let selector = opt_str(args, "selector");
            let mut files: Vec<String> = args
                .get("files")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_str)
                        .map(str::to_string)
                        .collect()
                })
                .unwrap_or_default();
            if files.is_empty()
                && let Some(single) = opt_str(args, "file")
            {
                files.push(single);
            }
            if files.is_empty() {
                anyhow::bail!(
                    "`files` (array of workspace file paths) is required for upload_file"
                );
            }
            authorize_browser_session_access(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
            )
            .await?;
            let mut out = execute_browser_action_tool(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
                BrowserActionRequest::UploadFile {
                    ref_id,
                    selector,
                    files,
                },
            )
            .await?;
            out.session.last_screenshot_base64 = None;
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "session": out.session,
                "elements": out.elements,
                "text_excerpt": out.text_excerpt,
                "captcha_detected": out.captcha_detected,
            }))
        }

        "browser_pick_element" => {
            let session_id = str_arg(args, "session_id")?;
            let x = args.get("x").and_then(Value::as_f64);
            let y = args.get("y").and_then(Value::as_f64);
            let selector = opt_str(args, "selector");
            let ref_id = opt_str(args, "ref_id");
            let interactive = args
                .get("interactive")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            authorize_browser_session_access(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
            )
            .await?;
            let mut out = execute_browser_action_tool(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
                BrowserActionRequest::PickElement {
                    x,
                    y,
                    selector,
                    ref_id,
                    interactive,
                },
            )
            .await?;
            out.session.last_screenshot_base64 = None;
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "session": out.session,
                "elements": out.elements,
                "text_excerpt": out.text_excerpt,
                "captcha_detected": out.captcha_detected,
                "picked_element": out.picked_element,
            }))
        }

        "browser_close" => {
            let session_id = str_arg(args, "session_id")?;
            authorize_browser_session_access(
                rt,
                target_mesh_id.as_deref(),
                target_host.as_deref(),
                caller_agent_id,
                &session_id,
            )
            .await?;
            let remaining = if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::CloseBrowserSession {
                        request_id: req_id,
                        session_id: session_id.clone(),
                    },
                    Duration::from_secs(20),
                )
                .await?
                {
                    WireMessage::BrowserSessionsSnapshot { sessions, .. } => sessions.len(),
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}")
                    }
                    _ => anyhow::bail!("unexpected remote reply to browser_close"),
                }
            } else {
                rt.browser
                    .close_session(&session_id)
                    .await
                    .map_err(|e| anyhow::anyhow!("{e}"))?
                    .sessions
                    .len()
            };
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "closed_session_id": session_id,
                "active_sessions": remaining,
            }))
        }

        // ==================== BATCH CSV, DAG WORKFLOWS & BEST-OF-N ARENA ====================
        "run_batch_fanout" => {
            authorize_workflow_launch_from_caller(&rt.store, caller_agent_id)
                .map_err(|e| anyhow::anyhow!("{e}"))?;
            let caller = caller_agent_id.and_then(|cid| rt.store.get_agent(cid).ok().flatten());
            let name = opt_str(args, "name").unwrap_or_default();
            let csv_content = str_arg(args, "csv_content")?;
            let prompt_template = str_arg(args, "prompt_template")?;
            let (provider, inline_model) = if let Some(p_raw) = opt_str(args, "provider") {
                parse_provider_and_model(&p_raw)?
            } else if let Some(ref c) = caller {
                (c.provider, None)
            } else {
                (ProviderKind::ClaudeCode, None)
            };
            let model = opt_str(args, "model").or(inline_model);
            let account_default_mode = rt.orch_config.read().await.default_session_mode.clone();
            let requested_mode = resolve_spawned_session_mode(
                parse_spawn_mode_arg(opt_str(args, "mode").as_deref()),
                None,
                caller.as_ref(),
                account_default_mode.clone(),
            );
            let mode = match caller.as_ref() {
                Some(c) if c.is_personal_router() => {
                    let ceiling = resolve_spawned_session_mode(
                        SpawnModeRequest::Inherit,
                        None,
                        Some(c),
                        account_default_mode,
                    );
                    clamp_workflow_session_mode(&ceiling, requested_mode)
                }
                Some(c) => clamp_workflow_session_mode(&c.mode, requested_mode),
                None => requested_mode,
            };
            let max_concurrency = args
                .get("max_concurrency")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok())
                .unwrap_or(3)
                .clamp(1, 8);
            let isolated_worktree = args
                .get("isolated_worktree")
                .and_then(Value::as_bool)
                .unwrap_or(false);

            let run = if let Some(ref remote_host_id) = target_host {
                let cwd = str_arg(args, "cwd")?;
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::StartBatchFanout {
                        request_id: req_id,
                        name,
                        cwd,
                        csv_content,
                        prompt_template,
                        provider,
                        model,
                        mode,
                        max_concurrency,
                        isolated_worktree,
                    },
                    Duration::from_secs(30),
                )
                .await?
                {
                    WireMessage::WorkflowRunUpdated { run, .. } => run,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}")
                    }
                    _ => anyhow::bail!("unexpected remote reply to run_batch_fanout"),
                }
            } else {
                let cwd = opt_str(args, "cwd")
                    .or_else(|| caller.as_ref().map(|c| c.cwd.clone()))
                    .ok_or_else(|| anyhow::anyhow!("missing required parameter `cwd`"))?;
                rt.workflows
                    .start_batch_fanout(StartBatchFanoutSpec {
                        name,
                        cwd,
                        owner_agent_id: caller_agent_id.map(ToOwned::to_owned),
                        csv_content,
                        prompt_template,
                        provider,
                        model,
                        mode,
                        max_concurrency,
                        isolated_worktree,
                    })
                    .await
                    .map_err(|e| anyhow::anyhow!("{e}"))?
            };

            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "run": run,
            }))
        }

        "run_dag_workflow" => {
            authorize_workflow_launch_from_caller(&rt.store, caller_agent_id)
                .map_err(|e| anyhow::anyhow!("{e}"))?;
            let caller = caller_agent_id.and_then(|cid| rt.store.get_agent(cid).ok().flatten());
            let name = opt_str(args, "name").unwrap_or_default();
            let raw_steps = args
                .get("steps")
                .cloned()
                .ok_or_else(|| anyhow::anyhow!("missing required parameter `steps`"))?;
            let steps: Vec<DagStepSpec> = serde_json::from_value(raw_steps)
                .map_err(|e| anyhow::anyhow!("invalid `steps` array: {e}"))?;
            let default_provider = if let Some(p_raw) = opt_str(args, "default_provider") {
                parse_provider_and_model(&p_raw)?.0
            } else if let Some(ref c) = caller {
                c.provider
            } else {
                ProviderKind::ClaudeCode
            };
            let account_default_mode = rt.orch_config.read().await.default_session_mode.clone();
            let requested_mode = resolve_spawned_session_mode(
                parse_spawn_mode_arg(
                    opt_str(args, "default_mode")
                        .or_else(|| opt_str(args, "mode"))
                        .as_deref(),
                ),
                None,
                caller.as_ref(),
                account_default_mode.clone(),
            );
            let default_mode = match caller.as_ref() {
                Some(c) if c.is_personal_router() => {
                    let ceiling = resolve_spawned_session_mode(
                        SpawnModeRequest::Inherit,
                        None,
                        Some(c),
                        account_default_mode,
                    );
                    clamp_workflow_session_mode(&ceiling, requested_mode)
                }
                Some(c) => clamp_workflow_session_mode(&c.mode, requested_mode),
                None => requested_mode,
            };
            let max_concurrency = args
                .get("max_concurrency")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok())
                .unwrap_or(3)
                .clamp(1, 8);

            let run = if let Some(ref remote_host_id) = target_host {
                let cwd = str_arg(args, "cwd")?;
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::StartDagWorkflow {
                        request_id: req_id,
                        name,
                        cwd,
                        steps,
                        default_provider,
                        default_mode,
                        max_concurrency,
                    },
                    Duration::from_secs(30),
                )
                .await?
                {
                    WireMessage::WorkflowRunUpdated { run, .. } => run,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}")
                    }
                    _ => anyhow::bail!("unexpected remote reply to run_dag_workflow"),
                }
            } else {
                let cwd = opt_str(args, "cwd")
                    .or_else(|| caller.as_ref().map(|c| c.cwd.clone()))
                    .ok_or_else(|| anyhow::anyhow!("missing required parameter `cwd`"))?;
                rt.workflows
                    .start_dag_workflow(StartDagWorkflowSpec {
                        name,
                        cwd,
                        owner_agent_id: caller_agent_id.map(ToOwned::to_owned),
                        steps,
                        default_provider,
                        default_mode,
                        max_concurrency,
                    })
                    .await
                    .map_err(|e| anyhow::anyhow!("{e}"))?
            };

            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "run": run,
            }))
        }

        "run_best_of_n" => {
            authorize_workflow_launch_from_caller(&rt.store, caller_agent_id)
                .map_err(|e| anyhow::anyhow!("{e}"))?;
            let caller = caller_agent_id.and_then(|cid| rt.store.get_agent(cid).ok().flatten());
            let name = opt_str(args, "name").unwrap_or_default();
            let prompt = str_arg(args, "prompt")?;
            let raw_candidates = args
                .get("candidates")
                .cloned()
                .ok_or_else(|| anyhow::anyhow!("missing required parameter `candidates`"))?;
            let candidates: Vec<BestOfNCandidateSpec> = serde_json::from_value(raw_candidates)
                .map_err(|e| anyhow::anyhow!("invalid `candidates` array: {e}"))?;
            let account_default_mode = rt.orch_config.read().await.default_session_mode.clone();
            let requested_mode = resolve_spawned_session_mode(
                parse_spawn_mode_arg(opt_str(args, "mode").as_deref()),
                None,
                caller.as_ref(),
                account_default_mode.clone(),
            );
            let mode = match caller.as_ref() {
                Some(c) if c.is_personal_router() => {
                    let ceiling = resolve_spawned_session_mode(
                        SpawnModeRequest::Inherit,
                        None,
                        Some(c),
                        account_default_mode,
                    );
                    clamp_workflow_session_mode(&ceiling, requested_mode)
                }
                Some(c) => clamp_workflow_session_mode(&c.mode, requested_mode),
                None => requested_mode,
            };
            let verify_command = opt_str(args, "verify_command");
            validate_mcp_verify_command(
                caller.as_ref().map(|c| &c.mode),
                verify_command.as_deref(),
            )
            .map_err(|e| anyhow::anyhow!("{e}"))?;

            let run = if let Some(ref remote_host_id) = target_host {
                let cwd = str_arg(args, "cwd")?;
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::StartBestOfN {
                        request_id: req_id,
                        name,
                        cwd,
                        prompt,
                        candidates,
                        mode,
                        verify_command,
                    },
                    Duration::from_secs(30),
                )
                .await?
                {
                    WireMessage::WorkflowRunUpdated { run, .. } => run,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}")
                    }
                    _ => anyhow::bail!("unexpected remote reply to run_best_of_n"),
                }
            } else {
                let cwd = opt_str(args, "cwd")
                    .or_else(|| caller.as_ref().map(|c| c.cwd.clone()))
                    .ok_or_else(|| anyhow::anyhow!("missing required parameter `cwd`"))?;
                rt.workflows
                    .start_best_of_n(StartBestOfNSpec {
                        name,
                        cwd,
                        owner_agent_id: caller_agent_id.map(ToOwned::to_owned),
                        prompt,
                        candidates,
                        mode,
                        verify_command,
                    })
                    .await
                    .map_err(|e| anyhow::anyhow!("{e}"))?
            };

            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "run": run,
            }))
        }

        "get_workflow_status" => {
            let run_id = opt_str(args, "run_id");
            let include_completed = args
                .get("include_completed")
                .and_then(Value::as_bool)
                .unwrap_or(true);

            if let Some(ref remote_host_id) = target_host {
                let req_id = Uuid::new_v4();
                let runs = match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::ListWorkflowRuns {
                        request_id: req_id,
                        include_completed: true,
                    },
                    Duration::from_secs(20),
                )
                .await?
                {
                    WireMessage::WorkflowRunsSnapshot { runs, .. } => runs,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}")
                    }
                    _ => anyhow::bail!("unexpected remote reply to get_workflow_status"),
                };
                if let Some(rid) = run_id {
                    let run = runs.into_iter().find(|r| r.run_id == rid).ok_or_else(|| {
                        anyhow::anyhow!("workflow run `{rid}` not found on host `{remote_host_id}`")
                    })?;
                    return Ok(json!({
                        "host_id": remote_host_id,
                        "run": run,
                    }));
                }
                let filtered: Vec<_> = if include_completed {
                    runs
                } else {
                    runs.into_iter().filter(|r| r.status.is_active()).collect()
                };
                return Ok(json!({
                    "host_id": remote_host_id,
                    "runs": filtered,
                }));
            }

            if let Some(rid) = run_id {
                let run = rt
                    .workflows
                    .get_run(&rid)
                    .map_err(|e| anyhow::anyhow!("{e}"))?
                    .ok_or_else(|| anyhow::anyhow!("workflow run `{rid}` not found"))?;
                Ok(json!({
                    "host_id": rt.host_info.host_id.clone(),
                    "run": run,
                }))
            } else {
                let runs = rt
                    .workflows
                    .list_runs(include_completed)
                    .map_err(|e| anyhow::anyhow!("{e}"))?;
                Ok(json!({
                    "host_id": rt.host_info.host_id.clone(),
                    "runs": runs,
                }))
            }
        }

        "cancel_workflow" => {
            let run_id = str_arg(args, "run_id")?;
            let run = if let Some(ref remote_host_id) = target_host {
                if caller_agent_id.is_some() {
                    // Enforce caller ownership before forwarding cancel to remote host.
                    let list_req = Uuid::new_v4();
                    let remote_runs = match send_scoped_peer_rpc(
                        rt,
                        target_mesh_id.as_deref(),
                        remote_host_id,
                        list_req,
                        WireMessage::ListWorkflowRuns {
                            request_id: list_req,
                            include_completed: true,
                        },
                        Duration::from_secs(20),
                    )
                    .await?
                    {
                        WireMessage::WorkflowRunsSnapshot { runs, .. } => runs,
                        WireMessage::RpcError { message, .. } => {
                            anyhow::bail!("remote host `{remote_host_id}` error: {message}")
                        }
                        _ => anyhow::bail!("unexpected remote reply to list_workflow_runs"),
                    };
                    let target_run = remote_runs
                        .into_iter()
                        .find(|r| r.run_id == run_id)
                        .ok_or_else(|| {
                            anyhow::anyhow!(
                                "workflow run `{run_id}` not found on host `{remote_host_id}`"
                            )
                        })?;
                    authorize_workflow_cancel(caller_agent_id, &target_run)
                        .map_err(|e| anyhow::anyhow!("{e}"))?;
                }
                let req_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    target_mesh_id.as_deref(),
                    remote_host_id,
                    req_id,
                    WireMessage::CancelWorkflowRun {
                        request_id: req_id,
                        run_id,
                    },
                    Duration::from_secs(20),
                )
                .await?
                {
                    WireMessage::WorkflowRunUpdated { run, .. } => run,
                    WireMessage::RpcError { message, .. } => {
                        anyhow::bail!("remote host `{remote_host_id}` error: {message}")
                    }
                    _ => anyhow::bail!("unexpected remote reply to cancel_workflow"),
                }
            } else {
                let existing = rt
                    .workflows
                    .get_run(&run_id)
                    .map_err(|e| anyhow::anyhow!("{e}"))?
                    .ok_or_else(|| anyhow::anyhow!("workflow run `{run_id}` not found"))?;
                authorize_workflow_cancel(caller_agent_id, &existing)
                    .map_err(|e| anyhow::anyhow!("{e}"))?;
                rt.workflows
                    .cancel_run(&run_id)
                    .await
                    .map_err(|e| anyhow::anyhow!("{e}"))?
            };
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "run": run,
            }))
        }

        other => anyhow::bail!("unknown Orbit tool `{other}`"),
    }
}

async fn authorize_browser_session_access(
    rt: &DaemonRuntime,
    target_mesh_id: Option<&str>,
    remote_host_id: Option<&str>,
    caller_agent_id: Option<&str>,
    session_id: &str,
) -> anyhow::Result<()> {
    let Some(caller_id) = caller_agent_id.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(());
    };
    if let Some(remote_id) = remote_host_id {
        let req_id = Uuid::new_v4();
        let owner = match send_agent_scoped_rpc(
            rt,
            target_mesh_id,
            caller_agent_id,
            remote_id,
            req_id,
            WireMessage::ListBrowserSessions {
                request_id: req_id,
                include_screenshots: false,
            },
            Duration::from_secs(15),
        )
        .await?
        {
            WireMessage::BrowserSessionsSnapshot { sessions, .. } => {
                sessions
                    .into_iter()
                    .find(|s| s.session_id == session_id)
                    .ok_or_else(|| {
                        anyhow::anyhow!(
                            "browser session `{session_id}` not found on host `{remote_id}`"
                        )
                    })?
                    .agent_id
            }
            WireMessage::RpcError { message, .. } => {
                anyhow::bail!("remote host `{remote_id}` error: {message}")
            }
            _ => anyhow::bail!("unexpected remote reply while verifying browser session ownership"),
        };
        let Some(owner_id) = owner else {
            anyhow::bail!(
                "caller agent `{caller_id}` is not authorized to access unowned browser session `{session_id}`"
            );
        };
        if owner_id != caller_id {
            authorize_remote_agent_control(
                rt,
                target_mesh_id,
                remote_id,
                Some(caller_id),
                &owner_id,
            )
            .await?;
        }
        return Ok(());
    }

    let owner = rt
        .browser
        .get_session_owner(session_id)
        .await
        .map_err(|e| anyhow::anyhow!("{e}"))?;
    let Some(owner_id) = owner else {
        anyhow::bail!(
            "caller agent `{caller_id}` is not authorized to access unowned browser session `{session_id}`"
        );
    };
    authorize_agent_control(&rt.store, Some(caller_id), &owner_id)
        .map_err(|e| anyhow::anyhow!("{e}"))?;
    Ok(())
}

struct BrowserToolActionOutput {
    session: orbit_protocol::BrowserSessionSummary,
    elements: Vec<orbit_protocol::BrowserElementRef>,
    screenshot_base64: Option<String>,
    text_excerpt: Option<String>,
    captcha_detected: bool,
    picked_element: Option<orbit_protocol::PickedElementInfo>,
}

async fn execute_browser_action_tool(
    rt: &DaemonRuntime,
    target_mesh_id: Option<&str>,
    remote_host_id: Option<&str>,
    caller_agent_id: Option<&str>,
    session_id: &str,
    action: BrowserActionRequest,
) -> anyhow::Result<BrowserToolActionOutput> {
    if let Some(remote_id) = remote_host_id {
        let req_id = Uuid::new_v4();
        match send_agent_scoped_rpc(
            rt,
            target_mesh_id,
            caller_agent_id,
            remote_id,
            req_id,
            WireMessage::ExecuteBrowserAction {
                request_id: req_id,
                session_id: session_id.to_string(),
                action,
            },
            Duration::from_secs(30),
        )
        .await?
        {
            WireMessage::BrowserActionResponse {
                session,
                elements,
                screenshot_base64,
                text_excerpt,
                captcha_detected,
                picked_element,
                ..
            } => Ok(BrowserToolActionOutput {
                session,
                elements,
                screenshot_base64,
                text_excerpt,
                captcha_detected,
                picked_element,
            }),
            WireMessage::RpcError { message, .. } => {
                anyhow::bail!("remote host `{remote_id}` error: {message}")
            }
            _ => anyhow::bail!("unexpected remote reply to browser action"),
        }
    } else {
        let mut extra_roots: Vec<PathBuf> = Vec::new();
        let owner_agent_id = rt
            .browser
            .get_session_owner(session_id)
            .await
            .ok()
            .flatten()
            .or_else(|| {
                caller_agent_id
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
            });
        if let Some(aid) = owner_agent_id
            && let Ok(Some(agent)) = rt.store.get_agent(&aid)
        {
            extra_roots.push(PathBuf::from(&agent.cwd));
            if !agent.workspace_id.is_empty()
                && let Ok(Some(ws)) = rt.store.get_workspace(&agent.workspace_id)
            {
                extra_roots.push(PathBuf::from(&ws.cwd));
                if let Some(ref src) = ws.source_cwd {
                    extra_roots.push(PathBuf::from(src));
                }
            }
        }
        let outcome = rt
            .browser
            .execute_action_with_allowed_roots(session_id, action, &extra_roots)
            .await
            .map_err(|e| anyhow::anyhow!("{e}"))?;
        Ok(BrowserToolActionOutput {
            session: outcome.session,
            elements: outcome.elements,
            screenshot_base64: outcome.screenshot_base64,
            text_excerpt: outcome.text_excerpt,
            captcha_detected: outcome.captcha_detected,
            picked_element: outcome.picked_element,
        })
    }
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum WaitMode {
    All,
    Any,
}

impl WaitMode {
    fn parse(raw: Option<&str>) -> anyhow::Result<Self> {
        match raw.map(str::trim).filter(|s| !s.is_empty()) {
            None => Ok(Self::All),
            Some(s) if s.eq_ignore_ascii_case("all") => Ok(Self::All),
            Some(s) if s.eq_ignore_ascii_case("any") => Ok(Self::Any),
            Some(other) => {
                anyhow::bail!("unsupported wait_mode `{other}` (expected `all` or `any`)")
            }
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::All => "all",
            Self::Any => "any",
        }
    }
}

#[derive(Debug, Clone)]
struct WaitTargetSpec {
    agent_id: String,
    min_settled_seq: Option<u64>,
}

#[derive(Debug, Clone)]
struct WaitBarrierOptions {
    wait_mode: WaitMode,
    timeout: Duration,
    break_on_permission: bool,
    suppress_finish_notifications: bool,
    max_response_chars: usize,
}

impl WaitBarrierOptions {
    fn from_args(args: &Value, default_suppress: bool) -> anyhow::Result<Self> {
        let wait_mode = WaitMode::parse(opt_str(args, "wait_mode").as_deref())?;
        let timeout_secs = args
            .get("timeout_seconds")
            .and_then(Value::as_u64)
            .unwrap_or(120)
            .clamp(1, 300);
        let break_on_permission = args
            .get("break_on_permission")
            .and_then(Value::as_bool)
            .unwrap_or(true);
        let suppress_finish_notifications = args
            .get("suppress_finish_notifications")
            .and_then(Value::as_bool)
            .unwrap_or(default_suppress);
        let max_response_chars = args
            .get("max_response_chars")
            .and_then(Value::as_u64)
            .unwrap_or(4000)
            .clamp(200, 16_000) as usize;
        Ok(Self {
            wait_mode,
            timeout: Duration::from_secs(timeout_secs),
            break_on_permission,
            suppress_finish_notifications,
            max_response_chars,
        })
    }
}

#[derive(Debug, Clone)]
struct WaitSettledResult {
    agent_id: String,
    host_id: String,
    title: Option<String>,
    outcome: &'static str,
    status: Option<AgentStatus>,
    error: Option<String>,
    last_assistant_message: Option<String>,
    truncated: bool,
    pending_permissions: Vec<PendingPermissionSummary>,
}

impl WaitSettledResult {
    fn is_terminal_for_suppression(&self) -> bool {
        matches!(
            self.outcome,
            "completed" | "error" | "closed" | "archived" | "not_found" | "deleted"
        )
    }

    fn to_json(&self) -> Value {
        json!({
            "agent_id": self.agent_id,
            "host_id": self.host_id,
            "title": self.title,
            "outcome": self.outcome,
            "status": self.status,
            "error": self.error,
            "last_assistant_message": self.last_assistant_message,
            "truncated": self.truncated,
            "pending_permissions": self.pending_permissions,
        })
    }
}

struct WaitTargetState {
    spec: WaitTargetSpec,
    saw_active: bool,
    existed_at_start: bool,
    disappeared: bool,
    settled: Option<WaitSettledResult>,
}

fn clip_wait_response(raw: Option<String>, max_chars: usize) -> (Option<String>, bool) {
    let Some(text) = raw else {
        return (None, false);
    };
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return (None, false);
    }
    let total = trimmed.chars().count();
    if total > max_chars {
        let head: String = trimmed.chars().take(max_chars).collect();
        let omitted = total - max_chars;
        (
            Some(format!(
                "{head}\n[truncated {omitted} chars; use get_agent_activity for full response]"
            )),
            true,
        )
    } else {
        (Some(trimmed.to_string()), false)
    }
}

fn timeline_ready_for_wait(
    events: &[orbit_protocol::TimelineEvent],
    min_settled_seq: Option<u64>,
    saw_active: bool,
) -> bool {
    let latest_prompt = events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::UserPrompt { .. } => Some((e.seq, false)),
        TimelinePayload::AgentMessage {
            delivery_status, ..
        } => Some((
            e.seq,
            matches!(delivery_status, Some(AgentMessageDeliveryStatus::Queued)),
        )),
        _ => None,
    });
    if matches!(latest_prompt, Some((_, true))) {
        return false;
    }
    let last_prompt_seq = latest_prompt.map(|(s, _)| s);
    let last_reply_seq = events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::AssistantMessage {
            streaming: false, ..
        } => Some(e.seq),
        _ => None,
    });
    if let Some(base_seq) = min_settled_seq {
        let completed_after_base =
            last_reply_seq.is_some_and(|r| r > base_seq && last_prompt_seq.is_none_or(|p| r > p));
        let active_after_base = saw_active && last_prompt_seq.is_some_and(|p| p > base_seq);
        completed_after_base || active_after_base
    } else {
        saw_active || crate::finish_subscriptions::timeline_has_completed_latest_turn(events)
    }
}

fn latest_non_streaming_assistant_text(events: &[orbit_protocol::TimelineEvent]) -> Option<String> {
    events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::AssistantMessage {
            streaming: false,
            text,
            ..
        } if !text.trim().is_empty() => Some(text.clone()),
        _ => None,
    })
}

fn local_agent_max_seq(rt: &Arc<DaemonRuntime>, ag: &AgentSummary) -> u64 {
    let tail_seq = rt
        .store
        .fetch_timeline_tail_budgeted(&ag.agent_id, 4, usize::MAX)
        .ok()
        .and_then(|(evs, _)| evs.last().map(|e| e.seq))
        .unwrap_or(0);
    ag.latest_seq.max(tail_seq)
}

async fn fetch_remote_agent_summary(
    rt: &Arc<DaemonRuntime>,
    mesh_id: Option<&str>,
    remote_host_id: &str,
    agent_id: &str,
) -> anyhow::Result<AgentSummary> {
    let req_id = Uuid::new_v4();
    let resp = send_scoped_peer_rpc(
        rt,
        mesh_id,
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
    match resp {
        WireMessage::AgentsSnapshot { agents, .. } => agents
            .into_iter()
            .find(|a| a.agent_id == agent_id)
            .ok_or_else(|| anyhow::anyhow!("remote agent `{agent_id}` not found")),
        WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
        _ => anyhow::bail!("unexpected remote response to ListAgents"),
    }
}

async fn local_child_has_pending_async_work(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    ag: &AgentSummary,
) -> bool {
    if ag.archived_at.is_some()
        || matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. })
    {
        return false;
    }
    let aid = ag.agent_id.clone();
    let status = ag.status.clone();
    let excluded_caller = caller_agent_id.map(ToOwned::to_owned);
    let self_host_id = rt.host_info.host_id.clone();
    let grace_ids = rt.orchestrator.active_deferred_grace_ids();
    rt.orchestrator
        .with_store(move |s| {
            AgentOrchestrator::agent_has_non_cyclic_pending_async_work_excluding(
                s,
                &aid,
                &status,
                Some(&grace_ids),
                excluded_caller.as_deref(),
                Some(&self_host_id),
            )
        })
        .await
        .unwrap_or(false)
}

async fn fetch_local_permissions_with_retry(
    rt: &Arc<DaemonRuntime>,
    agent_id: &str,
    request_id: &str,
    deadline: Instant,
) -> Vec<PendingPermissionSummary> {
    for attempt in 0..6u32 {
        let perms = rt
            .orchestrator
            .list_pending_permissions(Some(agent_id))
            .await;
        if perms.iter().any(|p| p.request_id == request_id) || attempt == 5 {
            return perms;
        }
        let now = Instant::now();
        if now >= deadline {
            return perms;
        }
        let sleep_dur = Duration::from_millis(100).min(deadline - now);
        tokio::time::sleep(sleep_dur).await;
    }
    Vec::new()
}

async fn fetch_remote_permissions_with_retry(
    rt: &Arc<DaemonRuntime>,
    mesh_id: Option<&str>,
    remote_host_id: &str,
    agent_id: &str,
    request_id: &str,
    deadline: Instant,
) -> Vec<PendingPermissionSummary> {
    for attempt in 0..6u32 {
        let req_id = Uuid::new_v4();
        let resp = send_scoped_peer_rpc(
            rt,
            mesh_id,
            remote_host_id,
            req_id,
            WireMessage::ListPendingPermissions {
                request_id: req_id,
                agent_id: Some(agent_id.to_string()),
            },
            Duration::from_secs(10),
        )
        .await;
        match resp {
            Ok(WireMessage::PendingPermissionsSnapshot { permissions, .. }) => {
                if permissions.iter().any(|p| p.request_id == request_id) || attempt == 5 {
                    return permissions;
                }
            }
            _ => return Vec::new(),
        }
        let now = Instant::now();
        if now >= deadline {
            return Vec::new();
        }
        let sleep_dur = Duration::from_millis(100).min(deadline - now);
        tokio::time::sleep(sleep_dur).await;
    }
    Vec::new()
}

async fn fetch_remote_timeline_tail(
    rt: &Arc<DaemonRuntime>,
    mesh_id: Option<&str>,
    remote_host_id: &str,
    agent_id: &str,
    tail_limit: u32,
) -> anyhow::Result<Vec<orbit_protocol::TimelineEvent>> {
    let req_id = Uuid::new_v4();
    let resp = send_scoped_peer_rpc(
        rt,
        mesh_id,
        remote_host_id,
        req_id,
        WireMessage::SubscribeTimeline {
            request_id: req_id,
            agent_id: agent_id.to_string(),
            since_seq: 0,
            tail_limit: Some(tail_limit),
        },
        Duration::from_secs(15),
    )
    .await?;
    match resp {
        WireMessage::TimelineCatchup { events, .. } => Ok(events),
        WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
        _ => anyhow::bail!("unexpected remote response to SubscribeTimeline"),
    }
}

async fn evaluate_local_wait_target(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    state: &mut WaitTargetState,
    opts: &WaitBarrierOptions,
    deadline: Instant,
    is_initial: bool,
    final_snapshot: bool,
) -> bool {
    let aid = state.spec.agent_id.clone();
    let host_id = rt.host_info.host_id.clone();
    let ag_opt = rt.store.get_agent(&aid).ok().flatten();
    let Some(ag) = ag_opt else {
        let outcome = if state.disappeared || (!is_initial && state.existed_at_start) {
            "deleted"
        } else {
            "not_found"
        };
        if !final_snapshot || state.settled.is_none() {
            state.settled = Some(WaitSettledResult {
                agent_id: aid,
                host_id,
                title: None,
                outcome,
                status: None,
                error: None,
                last_assistant_message: None,
                truncated: false,
                pending_permissions: Vec::new(),
            });
        }
        return false;
    };
    if is_initial {
        state.existed_at_start = true;
    }

    if ag.archived_at.is_some() {
        let raw = rt.store.last_assistant_message_text(&aid).ok().flatten();
        let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
        state.settled = Some(WaitSettledResult {
            agent_id: aid,
            host_id,
            title: Some(ag.title),
            outcome: "archived",
            status: Some(ag.status),
            error: None,
            last_assistant_message: msg,
            truncated,
            pending_permissions: Vec::new(),
        });
        return false;
    }

    let build_result = |outcome: &'static str,
                        error: Option<String>,
                        msg: Option<String>,
                        truncated: bool,
                        perms: Vec<PendingPermissionSummary>,
                        ag_ref: &AgentSummary| WaitSettledResult {
        agent_id: ag_ref.agent_id.clone(),
        host_id: host_id.clone(),
        title: Some(ag_ref.title.clone()),
        outcome,
        status: Some(ag_ref.status.clone()),
        error,
        last_assistant_message: msg,
        truncated,
        pending_permissions: perms,
    };

    match &ag.status {
        AgentStatus::Initializing => {}
        AgentStatus::Running { .. } | AgentStatus::AutonomousWakeup { .. } => {
            state.saw_active = true;
        }
        AgentStatus::AwaitingPermission { request_id, .. } => {
            state.saw_active = true;
            if opts.break_on_permission {
                let perms =
                    fetch_local_permissions_with_retry(rt, &aid, request_id, deadline).await;
                let raw = rt.store.last_assistant_message_text(&aid).ok().flatten();
                let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
                state.settled = Some(build_result(
                    "awaiting_permission",
                    None,
                    msg,
                    truncated,
                    perms,
                    &ag,
                ));
                return true;
            }
        }
        AgentStatus::Error { message, .. } => {
            let raw = rt.store.last_assistant_message_text(&aid).ok().flatten();
            let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
            state.settled = Some(build_result(
                "error",
                Some(message.clone()),
                msg,
                truncated,
                Vec::new(),
                &ag,
            ));
            return false;
        }
        AgentStatus::Closed => {
            let raw = rt.store.last_assistant_message_text(&aid).ok().flatten();
            let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
            state.settled = Some(build_result(
                "closed",
                None,
                msg,
                truncated,
                Vec::new(),
                &ag,
            ));
            return false;
        }
        AgentStatus::Idle => {
            let has_delivery = rt.delivery.has_pending(&aid).await;
            let has_async = local_child_has_pending_async_work(rt, caller_agent_id, &ag).await;
            if has_delivery || has_async {
                state.saw_active = true;
            } else {
                let events = rt
                    .store
                    .fetch_timeline_tail_budgeted(&aid, 80, usize::MAX)
                    .map(|(evs, _)| evs)
                    .unwrap_or_default();
                if timeline_ready_for_wait(&events, state.spec.min_settled_seq, state.saw_active) {
                    let raw = rt
                        .store
                        .last_assistant_message_text(&aid)
                        .ok()
                        .flatten()
                        .or_else(|| latest_non_streaming_assistant_text(&events));
                    let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
                    state.settled = Some(build_result(
                        "completed",
                        None,
                        msg,
                        truncated,
                        Vec::new(),
                        &ag,
                    ));
                    return false;
                }
            }
        }
    }

    if final_snapshot && state.settled.is_none() {
        let perms = rt.orchestrator.list_pending_permissions(Some(&aid)).await;
        let raw = rt.store.last_assistant_message_text(&aid).ok().flatten();
        let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
        state.settled = Some(build_result("pending", None, msg, truncated, perms, &ag));
    }
    false
}

#[allow(clippy::too_many_arguments)]
async fn evaluate_remote_wait_target(
    rt: &Arc<DaemonRuntime>,
    mesh_id: Option<&str>,
    remote_host_id: &str,
    ag_opt: Option<&AgentSummary>,
    state: &mut WaitTargetState,
    opts: &WaitBarrierOptions,
    deadline: Instant,
    is_initial: bool,
    final_snapshot: bool,
) -> bool {
    let aid = state.spec.agent_id.clone();
    let host_id = remote_host_id.to_string();
    let Some(ag) = ag_opt else {
        let outcome = if state.disappeared || (!is_initial && state.existed_at_start) {
            "deleted"
        } else {
            "not_found"
        };
        if !final_snapshot || state.settled.is_none() {
            state.settled = Some(WaitSettledResult {
                agent_id: aid,
                host_id,
                title: None,
                outcome,
                status: None,
                error: None,
                last_assistant_message: None,
                truncated: false,
                pending_permissions: Vec::new(),
            });
        }
        return false;
    };
    if is_initial {
        state.existed_at_start = true;
    }

    if ag.archived_at.is_some() {
        let raw = fetch_remote_timeline_tail(rt, mesh_id, remote_host_id, &aid, 60)
            .await
            .ok()
            .and_then(|evs| latest_non_streaming_assistant_text(&evs));
        let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
        state.settled = Some(WaitSettledResult {
            agent_id: aid,
            host_id,
            title: Some(ag.title.clone()),
            outcome: "archived",
            status: Some(ag.status.clone()),
            error: None,
            last_assistant_message: msg,
            truncated,
            pending_permissions: Vec::new(),
        });
        return false;
    }

    match &ag.status {
        AgentStatus::Initializing => {}
        AgentStatus::Running { .. } | AgentStatus::AutonomousWakeup { .. } => {
            state.saw_active = true;
        }
        AgentStatus::AwaitingPermission { request_id, .. } => {
            state.saw_active = true;
            if opts.break_on_permission {
                let perms = fetch_remote_permissions_with_retry(
                    rt,
                    mesh_id,
                    remote_host_id,
                    &aid,
                    request_id,
                    deadline,
                )
                .await;
                let raw = fetch_remote_timeline_tail(rt, mesh_id, remote_host_id, &aid, 60)
                    .await
                    .ok()
                    .and_then(|evs| latest_non_streaming_assistant_text(&evs));
                let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
                state.settled = Some(WaitSettledResult {
                    agent_id: aid,
                    host_id,
                    title: Some(ag.title.clone()),
                    outcome: "awaiting_permission",
                    status: Some(ag.status.clone()),
                    error: None,
                    last_assistant_message: msg,
                    truncated,
                    pending_permissions: perms,
                });
                return true;
            }
        }
        AgentStatus::Error { message, .. } => {
            let raw = fetch_remote_timeline_tail(rt, mesh_id, remote_host_id, &aid, 60)
                .await
                .ok()
                .and_then(|evs| latest_non_streaming_assistant_text(&evs));
            let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
            state.settled = Some(WaitSettledResult {
                agent_id: aid,
                host_id,
                title: Some(ag.title.clone()),
                outcome: "error",
                status: Some(ag.status.clone()),
                error: Some(message.clone()),
                last_assistant_message: msg,
                truncated,
                pending_permissions: Vec::new(),
            });
            return false;
        }
        AgentStatus::Closed => {
            let raw = fetch_remote_timeline_tail(rt, mesh_id, remote_host_id, &aid, 60)
                .await
                .ok()
                .and_then(|evs| latest_non_streaming_assistant_text(&evs));
            let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
            state.settled = Some(WaitSettledResult {
                agent_id: aid,
                host_id,
                title: Some(ag.title.clone()),
                outcome: "closed",
                status: Some(ag.status.clone()),
                error: None,
                last_assistant_message: msg,
                truncated,
                pending_permissions: Vec::new(),
            });
            return false;
        }
        AgentStatus::Idle => {
            if ag.has_pending_async_work {
                state.saw_active = true;
            } else {
                let events = fetch_remote_timeline_tail(rt, mesh_id, remote_host_id, &aid, 80)
                    .await
                    .unwrap_or_default();
                if timeline_ready_for_wait(&events, state.spec.min_settled_seq, state.saw_active) {
                    let raw = latest_non_streaming_assistant_text(&events);
                    let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
                    state.settled = Some(WaitSettledResult {
                        agent_id: aid,
                        host_id,
                        title: Some(ag.title.clone()),
                        outcome: "completed",
                        status: Some(ag.status.clone()),
                        error: None,
                        last_assistant_message: msg,
                        truncated,
                        pending_permissions: Vec::new(),
                    });
                    return false;
                }
            }
        }
    }

    if final_snapshot && state.settled.is_none() {
        let perm_req_id = Uuid::new_v4();
        let perms = if let Ok(WireMessage::PendingPermissionsSnapshot { permissions, .. }) =
            send_scoped_peer_rpc(
                rt,
                mesh_id,
                remote_host_id,
                perm_req_id,
                WireMessage::ListPendingPermissions {
                    request_id: perm_req_id,
                    agent_id: Some(aid.clone()),
                },
                Duration::from_secs(10),
            )
            .await
        {
            permissions
        } else {
            Vec::new()
        };
        let raw = fetch_remote_timeline_tail(rt, mesh_id, remote_host_id, &aid, 60)
            .await
            .ok()
            .and_then(|evs| latest_non_streaming_assistant_text(&evs));
        let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
        state.settled = Some(WaitSettledResult {
            agent_id: aid,
            host_id,
            title: Some(ag.title.clone()),
            outcome: "pending",
            status: Some(ag.status.clone()),
            error: None,
            last_assistant_message: msg,
            truncated,
            pending_permissions: perms,
        });
    }
    false
}

async fn await_agents_barrier(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    target_mesh_id: Option<&str>,
    target_host: Option<&str>,
    targets: &[WaitTargetSpec],
    opts: &WaitBarrierOptions,
) -> anyhow::Result<Value> {
    let mut seen = HashSet::new();
    let mut states: Vec<WaitTargetState> = Vec::new();
    for spec in targets {
        let aid = spec.agent_id.trim();
        if aid.is_empty() {
            continue;
        }
        if caller_agent_id.is_some_and(|cid| cid == aid) {
            anyhow::bail!("cannot wait on self (`{aid}`)");
        }
        if seen.insert(aid.to_string()) {
            states.push(WaitTargetState {
                spec: WaitTargetSpec {
                    agent_id: aid.to_string(),
                    min_settled_seq: spec.min_settled_seq,
                },
                saw_active: false,
                existed_at_start: false,
                disappeared: false,
                settled: None,
            });
        }
    }
    if states.is_empty() {
        anyhow::bail!("missing required non-empty `agent_ids` or `agent_id` for wait");
    }

    let tracked_ids: HashSet<String> = states.iter().map(|s| s.spec.agent_id.clone()).collect();
    let started_at = Instant::now();
    let deadline = started_at + opts.timeout;
    let mut timed_out = false;
    let mut broken_on_permission = false;

    if let Some(remote_host_id) = target_host {
        let mut remote_rx = rt.connected_hosts.remote_events_tx.subscribe();
        let mut first_eval = true;
        loop {
            let req_id = Uuid::new_v4();
            let snapshot_map: HashMap<String, AgentSummary> = match send_scoped_peer_rpc(
                rt,
                target_mesh_id,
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
            .await
            {
                Ok(WireMessage::AgentsSnapshot { agents, .. }) => agents
                    .into_iter()
                    .map(|a| (a.agent_id.clone(), a))
                    .collect(),
                _ => HashMap::new(),
            };

            for st in &mut states {
                if st.settled.is_some() {
                    continue;
                }
                let ag_opt = snapshot_map.get(&st.spec.agent_id);
                if evaluate_remote_wait_target(
                    rt,
                    target_mesh_id,
                    remote_host_id,
                    ag_opt,
                    st,
                    opts,
                    deadline,
                    first_eval,
                    false,
                )
                .await
                {
                    broken_on_permission = true;
                }
            }
            first_eval = false;

            let settled_count = states.iter().filter(|s| s.settled.is_some()).count();
            let done = broken_on_permission
                || match opts.wait_mode {
                    WaitMode::All => settled_count == states.len(),
                    WaitMode::Any => settled_count > 0,
                };
            if done {
                break;
            }
            let now = Instant::now();
            if now >= deadline {
                timed_out = true;
                break;
            }
            let wait_for = (deadline - now).min(Duration::from_millis(500));
            match tokio::time::timeout(wait_for, remote_rx.recv()).await {
                Ok(Ok(RemoteHostEvent::AgentUpdated {
                    mesh_id: ev_mesh,
                    host_id,
                    agent,
                })) if target_mesh_id.is_none_or(|m| m == ev_mesh)
                    && host_id == remote_host_id
                    && tracked_ids.contains(&agent.agent_id) =>
                {
                    if let Some(st) = states
                        .iter_mut()
                        .find(|s| s.spec.agent_id == agent.agent_id)
                        && matches!(
                            agent.status,
                            AgentStatus::Running { .. }
                                | AgentStatus::AutonomousWakeup { .. }
                                | AgentStatus::AwaitingPermission { .. }
                        )
                    {
                        st.saw_active = true;
                    }
                }
                Ok(Ok(RemoteHostEvent::HostRemoved {
                    mesh_id: ev_mesh,
                    host_id,
                })) if target_mesh_id.is_none_or(|m| m == ev_mesh) && host_id == remote_host_id => {
                    for st in &mut states {
                        if st.settled.is_none() {
                            st.disappeared = true;
                        }
                    }
                    break;
                }
                Ok(Ok(_)) => {
                    // Drain closely spaced unrelated events briefly before re-polling? No, loop checks
                    // deadline/poll cleanly; unrelated events simply wake or re-wait next iter.
                }
                _ => {}
            }
        }

        if states.iter().any(|s| s.settled.is_none()) {
            let final_req_id = Uuid::new_v4();
            let final_map: HashMap<String, AgentSummary> = match send_scoped_peer_rpc(
                rt,
                target_mesh_id,
                remote_host_id,
                final_req_id,
                WireMessage::ListAgents {
                    request_id: final_req_id,
                    workspace_id: None,
                    include_archived: true,
                    include_background: true,
                    parent_agent_id: None,
                },
                Duration::from_secs(10),
            )
            .await
            {
                Ok(WireMessage::AgentsSnapshot { agents, .. }) => agents
                    .into_iter()
                    .map(|a| (a.agent_id.clone(), a))
                    .collect(),
                _ => HashMap::new(),
            };
            for st in &mut states {
                if st.settled.is_none() {
                    let ag_opt = final_map.get(&st.spec.agent_id);
                    evaluate_remote_wait_target(
                        rt,
                        target_mesh_id,
                        remote_host_id,
                        ag_opt,
                        st,
                        opts,
                        deadline,
                        false,
                        true,
                    )
                    .await;
                    if timed_out
                        && let Some(ref mut res) = st.settled
                        && res.outcome == "pending"
                    {
                        res.outcome = "timed_out";
                    }
                }
            }
        }
    } else {
        let mut rx = rt.orchestrator.broadcast_tx.subscribe();
        for st in &states {
            rt.delivery.flush_recipient(&st.spec.agent_id).await;
        }
        let mut first_eval = true;
        loop {
            for st in &mut states {
                if st.settled.is_some() {
                    continue;
                }
                if evaluate_local_wait_target(
                    rt,
                    caller_agent_id,
                    st,
                    opts,
                    deadline,
                    first_eval,
                    false,
                )
                .await
                {
                    broken_on_permission = true;
                }
            }
            first_eval = false;

            let settled_count = states.iter().filter(|s| s.settled.is_some()).count();
            let done = broken_on_permission
                || match opts.wait_mode {
                    WaitMode::All => settled_count == states.len(),
                    WaitMode::Any => settled_count > 0,
                };
            if done {
                break;
            }
            let now = Instant::now();
            if now >= deadline {
                timed_out = true;
                break;
            }
            let wait_for = (deadline - now).min(Duration::from_millis(200));
            match tokio::time::timeout(wait_for, rx.recv()).await {
                Ok(Ok(DaemonBroadcast::AgentUpdated(ag))) if tracked_ids.contains(&ag.agent_id) => {
                    if let Some(st) = states.iter_mut().find(|s| s.spec.agent_id == ag.agent_id)
                        && matches!(
                            ag.status,
                            AgentStatus::Running { .. }
                                | AgentStatus::AutonomousWakeup { .. }
                                | AgentStatus::AwaitingPermission { .. }
                        )
                    {
                        st.saw_active = true;
                    }
                }
                Ok(Ok(DaemonBroadcast::AgentDeleted(deleted_id)))
                    if tracked_ids.contains(&deleted_id) =>
                {
                    if let Some(st) = states.iter_mut().find(|s| s.spec.agent_id == deleted_id) {
                        st.disappeared = true;
                    }
                }
                _ => {}
            }
        }

        if states.iter().any(|s| s.settled.is_none()) {
            for st in &mut states {
                if st.settled.is_none() {
                    evaluate_local_wait_target(
                        rt,
                        caller_agent_id,
                        st,
                        opts,
                        deadline,
                        false,
                        true,
                    )
                    .await;
                    if timed_out
                        && let Some(ref mut res) = st.settled
                        && res.outcome == "pending"
                    {
                        res.outcome = "timed_out";
                    }
                }
            }
        }
    }

    let mut settled_pairs: Vec<(String, Option<String>)> = Vec::new();
    let mut results_json = Vec::with_capacity(states.len());
    let mut terminal_count = 0usize;
    let mut pending_count = 0usize;
    for st in &states {
        if let Some(ref res) = st.settled {
            if matches!(res.outcome, "pending" | "timed_out") {
                pending_count += 1;
            } else {
                terminal_count += 1;
            }
            if opts.suppress_finish_notifications && res.is_terminal_for_suppression() {
                settled_pairs.push((res.agent_id.clone(), target_host.map(ToOwned::to_owned)));
            }
            results_json.push(res.to_json());
        }
    }

    let suppressed = if opts.suppress_finish_notifications && !settled_pairs.is_empty() {
        if let Some(cid) = caller_agent_id {
            rt.finish_subs.cancel_for_pairs(cid, &settled_pairs).await;
            true
        } else {
            false
        }
    } else {
        false
    };

    let completed = !timed_out
        && !broken_on_permission
        && match opts.wait_mode {
            WaitMode::All => pending_count == 0,
            WaitMode::Any => terminal_count > 0,
        };

    Ok(json!({
        "ok": true,
        "wait_mode": opts.wait_mode.as_str(),
        "completed": completed,
        "timed_out": timed_out,
        "broken_on_permission": broken_on_permission,
        "elapsed_ms": started_at.elapsed().as_millis() as u64,
        "settled_count": terminal_count,
        "pending_count": pending_count,
        "suppressed_finish_notifications": suppressed,
        "results": results_json,
    }))
}

fn merge_inline_wait_fields(target: &mut Value, wait_res: Value, update_status: bool) {
    let Some(obj) = target.as_object_mut() else {
        return;
    };
    obj.insert("waited".to_string(), Value::Bool(true));
    if let Some(v) = wait_res.get("timed_out").cloned() {
        obj.insert("timed_out".to_string(), v);
    }
    if let Some(v) = wait_res.get("broken_on_permission").cloned() {
        obj.insert("broken_on_permission".to_string(), v);
    }
    if let Some(first) = wait_res
        .get("results")
        .and_then(Value::as_array)
        .and_then(|arr| arr.first())
    {
        if let Some(v) = first.get("outcome").cloned() {
            obj.insert("outcome".to_string(), v);
        }
        if let Some(v) = first.get("last_assistant_message").cloned() {
            obj.insert("last_assistant_message".to_string(), v);
        }
        if let Some(v) = first.get("pending_permissions").cloned() {
            obj.insert("pending_permissions".to_string(), v);
        }
        if update_status && let Some(status) = first.get("status").filter(|s| !s.is_null()).cloned()
        {
            obj.insert("status".to_string(), status);
        }
    }
    obj.insert("wait_result".to_string(), wait_res);
}

#[allow(clippy::too_many_arguments)]
async fn run_inline_wait_with_fallback(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    target_mesh_id: Option<&str>,
    target_host: Option<&str>,
    child_agent_id: &str,
    min_settled_seq: Option<u64>,
    explicit_notify: Option<bool>,
    require_parent_owner: bool,
    args: &Value,
) -> anyhow::Result<(Value, bool)> {
    let opts = WaitBarrierOptions::from_args(args, explicit_notify != Some(true))?;
    let target = WaitTargetSpec {
        agent_id: child_agent_id.to_string(),
        min_settled_seq,
    };
    let barrier = Box::pin(await_agents_barrier(
        rt,
        caller_agent_id,
        target_mesh_id,
        target_host,
        &[target],
        &opts,
    ))
    .await?;
    let registered_fallback = if barrier["timed_out"].as_bool() == Some(true)
        && explicit_notify.is_none()
        && let Some(cid) = caller_agent_id
    {
        rt.finish_subs
            .register(
                cid.to_string(),
                child_agent_id.to_string(),
                target_host.map(ToOwned::to_owned),
                require_parent_owner,
            )
            .await?;
        true
    } else {
        false
    };
    Ok((barrier, registered_fallback))
}

/// Search deferred capability-pack tools on demand (aligned with Claude Code `ToolSearch` and
/// Codex `tool_search`).
///
/// Query grammar:
/// - `select:orbit_goal,orbit_browser` — exact selection by tool name or pack slug
/// - `+browser screenshot` — `+term` required terms, ranked by remaining keywords
/// - `dag workflow` — keyword search across tool name, pack, description, and action enums
/// - empty / omitted — lists all available deferred tools for this caller (up to `max_results`)
fn search_deferred_tools(
    policy: &McpToolPolicy,
    is_subagent: bool,
    raw_query: &str,
    max_results: usize,
    has_browser_binary_override: Option<bool>,
) -> Value {
    let trimmed = raw_query.trim();
    let lower_query = trimmed.to_ascii_lowercase();

    let mut available: Vec<PackToolDefinition> = pack_tool_definitions()
        .into_iter()
        .filter(|entry| {
            entry.pack != McpToolPack::Core
                && !policy.disabled_packs.contains(&entry.pack)
                && policy
                    .enabled_packs
                    .as_ref()
                    .is_none_or(|allowed| allowed.contains(&entry.pack))
                && !policy.disabled_tools.iter().any(|d| d == entry.def.name)
                && !(is_subagent && entry.pack == McpToolPack::Workflows)
        })
        .collect();

    // Only check Chrome binary presence if Browser pack survived policy gating.
    if available.iter().any(|e| e.pack == McpToolPack::Browser) {
        let has_browser = has_browser_binary_override
            .unwrap_or_else(|| crate::browser::discover_chrome_binary().is_some());
        if !has_browser {
            available.retain(|e| e.pack != McpToolPack::Browser);
        }
    }

    let total_available = available.len();
    let to_entry_json = |entry: &PackToolDefinition| {
        json!({
            "name": entry.def.name,
            "pack": entry.pack.slug(),
            "description": entry.def.description,
            "inputSchema": entry.def.input_schema,
        })
    };

    if trimmed.is_empty() {
        let limit = max_results.max(total_available.min(10));
        let tools: Vec<Value> = available.iter().take(limit).map(to_entry_json).collect();
        return json!({
            "tools": tools,
            "total_available": total_available,
        });
    }

    if let Some(selected_raw) = trimmed
        .strip_prefix("select:")
        .or_else(|| trimmed.strip_prefix("SELECT:"))
        .or_else(|| {
            lower_query
                .starts_with("select:")
                .then(|| &trimmed["select:".len()..])
        })
    {
        let mut matched = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for tok in selected_raw
            .split([',', ' ', '\t', '\n'])
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let tok_lower = tok.to_ascii_lowercase();
            let resolved_pack = tool_pack_for_canonical_name(&tok_lower);
            if let Some(entry) = available.iter().find(|e| {
                e.def.name.eq_ignore_ascii_case(&tok_lower)
                    || e.pack.slug().eq_ignore_ascii_case(&tok_lower)
                    || (resolved_pack != McpToolPack::Core && e.pack == resolved_pack)
            }) && seen.insert(entry.def.name)
            {
                matched.push(to_entry_json(entry));
            }
        }
        matched.truncate(max_results);
        return json!({
            "tools": matched,
            "total_available": total_available,
        });
    }

    let mut required_terms = Vec::new();
    let mut optional_terms = Vec::new();
    for tok in lower_query.split_whitespace() {
        if let Some(req) = tok.strip_prefix('+') {
            if !req.is_empty() {
                required_terms.push(req);
            }
        } else if !tok.is_empty() {
            optional_terms.push(tok);
        }
    }

    let mut scored: Vec<(usize, u32, &PackToolDefinition)> = Vec::new();
    for (idx, entry) in available.iter().enumerate() {
        let name_lower = entry.def.name.to_ascii_lowercase();
        let pack_lower = entry.pack.slug().to_ascii_lowercase();
        let desc_lower = entry.def.description.to_ascii_lowercase();
        let actions_lower: Vec<String> = entry
            .def
            .input_schema
            .pointer("/properties/action/enum")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(Value::as_str)
                    .map(|s| s.to_ascii_lowercase())
                    .collect()
            })
            .unwrap_or_default();

        let matches_term = |term: &str| {
            name_lower.contains(term)
                || pack_lower.contains(term)
                || desc_lower.contains(term)
                || actions_lower.iter().any(|a| a.contains(term))
        };

        if !required_terms.iter().all(|t| matches_term(t)) {
            continue;
        }

        let mut score: u32 = 0;
        for term in required_terms.iter().chain(optional_terms.iter()) {
            if name_lower == *term || pack_lower == *term {
                score += 12;
            } else if name_lower.contains(term) || pack_lower.contains(term) {
                score += 6;
            }
            if actions_lower.iter().any(|a| a == term) {
                score += 8;
            } else if actions_lower.iter().any(|a| a.contains(term)) {
                score += 4;
            }
            if desc_lower.contains(term) {
                score += 2;
            }
        }

        if score > 0 || !required_terms.is_empty() {
            scored.push((idx, score, entry));
        }
    }

    scored.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let tools: Vec<Value> = scored
        .into_iter()
        .take(max_results)
        .map(|(_, _, entry)| to_entry_json(entry))
        .collect();

    json!({
        "tools": tools,
        "total_available": total_available,
    })
}

fn pack_tool_definitions() -> Vec<PackToolDefinition> {
    vec![
        // ==================== CORE PACK (13 tools, compact schemas) ====================
        PackToolDefinition {
            pack: McpToolPack::Core,
            def: ToolDefinition {
                name: "orbit_tool_search",
                description: "Discover and call deferred capability packs (`orbit_browser`, `orbit_schedule`, `orbit_workflow`, `orbit_goal`, `orbit_terminal`, `orbit_artifact`, `orbit_lsp`) via `action=\"search\"` or `\"call\"`.",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": { "type": "string", "enum": ["search", "call"] },
                        "query": { "type": "string", "description": "Search query (`select:...`, `+term`, keywords, or empty)." },
                        "max_results": { "type": "integer", "minimum": 1, "maximum": 20 },
                        "tool": { "type": "string", "description": "Deferred tool name for action=call." },
                        "arguments": { "type": "string", "description": "JSON arguments string for action=call." }
                    },
                    "required": ["action"],
                    "additionalProperties": false
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Core,
            def: ToolDefinition {
                name: "workspace_peers",
                description: "Inspect workspace peers, board revision, and recent conflicts; pass `handle` to peek a peer without waking it.",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "workspace_id": { "type": "string" },
                        "handle": { "type": "string", "description": "Optional @handle or agent_id to inspect a peer." },
                        "limit": { "type": "integer", "default": 20 }
                    }
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Core,
            def: ToolDefinition {
                name: "message_peer",
                description: "Send a message to a sibling peer (`@handle`, historical alias, or `all`) in the current Mission Workspace.",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "handle": { "type": "string", "description": "Peer @handle or `all`." },
                        "message": { "type": "string" },
                        "active_turn_behavior": { "type": "string", "enum": ["queue", "steer", "interrupt"], "default": "queue" },
                        "notify_on_finish": {
                            "type": "boolean",
                            "default": false,
                            "description": "Set true only when you explicitly need an async wakeup after this peer finishes its turn (defaults to false to prevent peer echo loops)."
                        },
                        "workspace_id": { "type": "string" }
                    },
                    "required": ["handle", "message"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Core,
            def: ToolDefinition {
                name: "workspace_board",
                description: "Read or update the Mission Workspace Shared Blackboard (`BOARD.md`). Supports per-section upsert (`section`) and optimistic locking (`expected_revision` CAS).",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": { "type": "string", "enum": ["read", "update"], "default": "read" },
                        "content": { "type": "string", "description": "Markdown body when action=update." },
                        "section": { "type": "string", "description": "Optional `## Section` heading to upsert." },
                        "expected_revision": { "type": "integer", "description": "Optional optimistic lock revision for CAS." },
                        "workspace_id": { "type": "string" }
                    }
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Core,
            def: ToolDefinition {
                name: "spawn_workspace_peer",
                description: "Spawn a sibling peer in the current Mission Workspace with `@handle` (`worktree=true` isolates edits, `wait=true` awaits completion inline).",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "handle": { "type": "string" },
                        "provider": { "type": "string", "description": "Provider ID or `provider/model`." },
                        "acp_agent_id": { "type": "string" },
                        "model": { "type": "string" },
                        "effort": { "type": "string", "enum": ["off", "low", "medium", "high", "xhigh", "max", "ultra"] },
                        "fast_mode": { "type": "boolean" },
                        "mode": { "type": "string", "enum": ["inherit", "plan", "ask", "auto", "accept_edits", "full_access"], "description": "Omit=inherit." },
                        "profile_id": { "type": "string" },
                        "cwd": { "type": "string" },
                        "worktree": { "type": "boolean" },
                        "branch": { "type": "string" },
                        "base_ref": { "type": "string" },
                        "title": { "type": "string" },
                        "task_type": { "type": "string" },
                        "initial_prompt": { "type": "string" },
                        "wait": { "type": "boolean" },
                        "timeout_seconds": { "type": "integer" },
                        "notify_on_finish": { "type": "boolean", "default": true },
                        "workspace_id": { "type": "string" }
                    },
                    "required": ["initial_prompt"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Core,
            def: ToolDefinition {
                name: "handoff_worktree",
                description: "Preview (`dry_run: true`) or apply/move Git Worktree <-> Local handoff (`--3way`, optional `agent_id`/`@handle`).",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "workspace_id": { "type": "string" },
                        "agent_id": { "type": "string", "description": "Peer agent_id or @handle." },
                        "direction": { "type": "string", "enum": ["worktree_to_local", "local_to_worktree"], "default": "worktree_to_local" },
                        "mode": { "type": "string", "enum": ["apply", "move"], "default": "apply" },
                        "target_workspace_id": { "type": "string" },
                        "include_committed": { "type": "boolean" },
                        "branch": { "type": "string" },
                        "allow_three_way_conflicts": { "type": "boolean", "default": false },
                        "dry_run": { "type": "boolean", "default": false },
                        "host_id": { "type": "string" },
                        "mesh_id": { "type": "string" }
                    }
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Core,
            def: ToolDefinition {
                name: "create_agent",
                description: "Launch a child/remote agent (`wait=true` awaits completion inline; default async notify).",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "provider": { "type": "string" },
                        "acp_agent_id": { "type": "string" },
                        "model": { "type": "string" },
                        "effort": { "type": "string", "enum": ["off", "low", "medium", "high", "xhigh", "max", "ultra"] },
                        "fast_mode": { "type": "boolean" },
                        "mode": { "type": "string", "enum": ["inherit", "plan", "ask", "auto", "accept_edits", "full_access"], "description": "Omit=inherit." },
                        "profile_id": { "type": "string" },
                        "workspace_id": { "type": "string" },
                        "cwd": { "type": "string" },
                        "worktree": { "type": "boolean" },
                        "base_ref": { "type": "string" },
                        "branch": { "type": "string" },
                        "title": { "type": "string" },
                        "task_type": { "type": "string" },
                        "initial_prompt": { "type": "string" },
                        "background": { "type": "boolean" },
                        "auto_archive": { "type": "boolean" },
                        "wait": { "type": "boolean" },
                        "timeout_seconds": { "type": "integer" },
                        "notify_on_finish": { "type": "boolean", "default": true },
                        "host_id": { "type": "string" },
                        "mesh_id": { "type": "string" },
                        "idempotency_key": { "type": "string" }
                    },
                    "required": ["initial_prompt"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Core,
            def: ToolDefinition {
                name: "send_agent_prompt",
                description: "Send a follow-up prompt (`queue`, `steer`, or `interrupt`; `wait=true` awaits reply inline).",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "agent_id": { "type": "string" },
                        "prompt": { "type": "string" },
                        "active_turn_behavior": { "type": "string", "enum": ["queue", "steer", "interrupt"], "default": "queue" },
                        "session_mode": { "type": "string", "enum": ["plan", "ask", "auto", "accept_edits", "full_access"], "description": "Omit=keep." },
                        "wait": { "type": "boolean" },
                        "timeout_seconds": { "type": "integer" },
                        "notify_on_finish": { "type": "boolean", "default": true },
                        "host_id": { "type": "string" },
                        "mesh_id": { "type": "string" },
                        "message_id": { "type": "string" }
                    },
                    "required": ["agent_id", "prompt"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Core,
            def: ToolDefinition {
                name: "orbit_agent",
                description: "Manage agents: list, status, activity, wait, fork, update, set_mode, move_workspace, cancel, harvest, archive, kill.",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": { "type": "string", "enum": ["list", "status", "activity", "wait", "fork", "update", "set_mode", "move_workspace", "cancel", "harvest", "archive", "kill"] },
                        "agent_id": { "type": "string" },
                        "agent_ids": { "type": "array", "items": { "type": "string" } },
                        "wait_mode": { "type": "string", "enum": ["all", "any"] },
                        "timeout_seconds": { "type": "integer" },
                        "break_on_permission": { "type": "boolean" },
                        "suppress_finish_notifications": { "type": "boolean" },
                        "max_response_chars": { "type": "integer" },
                        "workspace_id": { "type": "string" },
                        "target_workspace_id": { "type": "string" },
                        "new_workspace_title": { "type": "string" },
                        "since_seq": { "type": "integer" },
                        "limit": { "type": "integer" },
                        "up_to_seq": { "type": "integer" },
                        "worktree": { "type": "boolean" },
                        "branch": { "type": "string" },
                        "base_ref": { "type": "string" },
                        "title": { "type": "string" },
                        "task_type": { "type": "string" },
                        "initial_prompt": { "type": "string" },
                        "notify_on_finish": { "type": "boolean" },
                        "summary_note": { "type": "string" },
                        "append_to_workspace_board": { "type": "boolean" },
                        "model": { "type": "string" },
                        "effort": { "type": "string" },
                        "fast_mode": { "type": "boolean" },
                        "mode": { "type": "string", "enum": ["plan", "ask", "auto", "accept_edits", "full_access"], "description": "Omit=keep." },
                        "include_archived": { "type": "boolean" },
                        "include_background": { "type": "boolean" },
                        "host_id": { "type": "string" },
                        "mesh_id": { "type": "string" }
                    },
                    "required": ["action"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Core,
            def: ToolDefinition {
                name: "orbit_workspace",
                description: "Manage workspaces, whiteboard goals (`update_goal`, `reset_board`), and dev scripts.",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": { "type": "string", "enum": ["create", "list", "rename", "update_goal", "reset_board", "archive", "list_scripts", "start_script", "stop_script"] },
                        "workspace_id": { "type": "string" },
                        "source_cwd": { "type": "string" },
                        "isolation": { "type": "string", "enum": ["local", "worktree"] },
                        "worktree_mode": { "type": "string", "enum": ["branch_off", "checkout_branch", "checkout_pr"] },
                        "branch": { "type": "string" },
                        "base_ref": { "type": "string" },
                        "pr_number": { "type": "integer" },
                        "title": { "type": "string" },
                        "goal": { "type": "string" },
                        "keep_notes": { "type": "string" },
                        "script_name": { "type": "string" },
                        "include_archived": { "type": "boolean" },
                        "host_id": { "type": "string" },
                        "mesh_id": { "type": "string" }
                    },
                    "required": ["action"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Core,
            def: ToolDefinition {
                name: "orbit_timer",
                description: "Arm, list, or cancel durable one-shot conditional wakeup timers (`never`, `any`, `all_subagents`, `all_peers`, `sender:<id|@handle>`, `file:<path>`).",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": { "type": "string", "enum": ["create", "list", "cancel"] },
                        "timer_id": { "type": "string" },
                        "duration_seconds": { "type": "integer", "minimum": 1, "maximum": 86400 },
                        "prompt": { "type": "string" },
                        "condition": { "type": "string" },
                        "agent_id": { "type": "string" },
                        "include_resolved": { "type": "boolean" },
                        "host_id": { "type": "string" },
                        "mesh_id": { "type": "string" }
                    },
                    "required": ["action"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Core,
            def: ToolDefinition {
                name: "orbit_control",
                description: "Inspect profiles/providers/models/hosts/projects, handle permissions, or resolve task routes & run QA.",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": { "type": "string", "enum": ["list_profiles", "list_providers", "list_models", "list_hosts", "list_projects", "inspect_project_context", "list_pending_permissions", "respond_permission", "recommend_permission", "resolve_task_route", "get_task_routing_policy", "run_qa_verification"] },
                        "provider": { "type": "string" },
                        "cwd": { "type": "string", "description": "Project path for `inspect_project_context`." },
                        "agent_id": { "type": "string" },
                        "task_type": { "type": "string" },
                        "prompt": { "type": "string" },
                        "request_id": { "type": "string" },
                        "decision": { "type": "string", "enum": ["allow", "deny"] },
                        "reason": { "type": "string" },
                        "host_id": { "type": "string", "description": "Target host ID (or `all` for `list_projects`)." },
                        "mesh_id": { "type": "string" }
                    },
                    "required": ["action"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Core,
            def: ToolDefinition {
                name: "orbit_memory",
                description: "Recall, remember, confirm or forget shared cross-provider project memory.",
                input_schema: json!({"type":"object","required":["action"],"additionalProperties":false,"properties":{
                    "action":{"type":"string","enum":["recall","remember","confirm","forget"]},
                    "query":{"type":"string"},"id":{"type":"string"},"title":{"type":"string"},"content":{"type":"string"},
                    "category":{"type":"string","enum":["architecture","convention","debugging","workflow","decision","preference"]},
                    "file_paths":{"type":"array","items":{"type":"string"}},"tags":{"type":"array","items":{"type":"string"}},
                    "limit":{"type":"integer","minimum":0},"include_unconfirmed":{"type":"boolean"}
                }}),
            },
        },
        // ==================== OPTIONAL CAPABILITY PACKS (7 tools) ====================
        PackToolDefinition {
            pack: McpToolPack::Browser,
            def: ToolDefinition {
                name: "orbit_browser",
                description: "Pure-Rust CDP browser automation (`open`, `snapshot`, `screenshot`, `click`, `type`, `scroll`, `press_key`, `select_option`, `upload_file`, `pick_element`, `close`) with SSRF, upload-confinement & CAPTCHA guards.",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": { "type": "string", "enum": ["open", "snapshot", "screenshot", "click", "type", "scroll", "press_key", "select_option", "upload_file", "pick_element", "close"] },
                        "session_id": { "type": "string" },
                        "url": { "type": "string" },
                        "ref_id": { "type": "string" },
                        "selector": { "type": "string" },
                        "text": { "type": "string" },
                        "submit": { "type": "boolean" },
                        "key": { "type": "string" },
                        "modifiers": { "type": "array", "items": { "type": "string" } },
                        "value": { "type": "string" },
                        "label": { "type": "string" },
                        "index": { "type": "integer" },
                        "files": { "type": "array", "items": { "type": "string" } },
                        "file": { "type": "string" },
                        "interactive": { "type": "boolean" },
                        "x": { "type": "number" },
                        "y": { "type": "number" },
                        "delta_x": { "type": "number" },
                        "delta_y": { "type": "number" },
                        "full_page": { "type": "boolean" },
                        "headless": { "type": "boolean" },
                        "viewport_width": { "type": "integer" },
                        "viewport_height": { "type": "integer" },
                        "host_id": { "type": "string" },
                        "mesh_id": { "type": "string" }
                    },
                    "required": ["action"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Schedules,
            def: ToolDefinition {
                name: "orbit_schedule",
                description: "Manage recurring cron schedules and agent heartbeats (`create`, `list`, `inspect`, `update`, `pause`, `resume`, `run_once`, `logs`, `delete`, `create_heartbeat`, `delete_heartbeat`).",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": { "type": "string", "enum": ["create", "list", "inspect", "update", "pause", "resume", "run_once", "logs", "delete", "create_heartbeat", "delete_heartbeat"] },
                        "schedule_id": { "type": "string" },
                        "heartbeat_id": { "type": "string" },
                        "name": { "type": "string" },
                        "cron": { "type": "string" },
                        "timezone": { "type": "string", "description": "Optional IANA timezone (e.g. 'Asia/Shanghai', 'America/New_York') or fixed offset ('+08:00'); empty string resets to host local." },
                        "prompt": { "type": "string" },
                        "cwd": { "type": "string" },
                        "workspace_id": { "type": "string" },
                        "agent_id": { "type": "string" },
                        "provider": { "type": "string" },
                        "model": { "type": "string" },
                        "mode": { "type": "string", "enum": ["inherit", "plan", "ask", "auto", "accept_edits", "full_access"], "description": "Omit/'inherit' for caller/global mode." },
                        "worktree": { "type": "boolean" },
                        "max_runs": { "type": "integer" },
                        "expires_at": { "type": "string" },
                        "include_completed": { "type": "boolean" },
                        "limit": { "type": "integer" },
                        "host_id": { "type": "string" },
                        "mesh_id": { "type": "string" }
                    },
                    "required": ["action"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Workflows,
            def: ToolDefinition {
                name: "orbit_workflow",
                description: "Launch and manage multi-agent workflows: `batch_fanout` (CSV), `dag` (up to 64 nodes), `best_of_n` (parallel worktree arena), `status`, `cancel`.",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": { "type": "string", "enum": ["batch_fanout", "dag", "best_of_n", "status", "cancel"] },
                        "run_id": { "type": "string" },
                        "name": { "type": "string" },
                        "cwd": { "type": "string" },
                        "csv_content": { "type": "string" },
                        "prompt_template": { "type": "string" },
                        "prompt": { "type": "string" },
                        "steps": {
                            "type": "array",
                            "items": {
                                "type": "object",
                                "properties": {
                                    "step_id": { "type": "string" },
                                    "name": { "type": "string" },
                                    "depends_on": { "type": "array", "items": { "type": "string" } },
                                    "prompt_template": { "type": "string" },
                                    "provider": { "type": "string" },
                                    "model": { "type": "string" },
                                    "isolated_worktree": { "type": "boolean" },
                                    "retry_count": { "type": "integer" },
                                    "timeout_secs": { "type": "integer" }
                                },
                                "required": ["step_id", "name", "prompt_template"]
                            }
                        },
                        "candidates": {
                            "type": "array",
                            "items": {
                                "type": "object",
                                "properties": {
                                    "label": { "type": "string" },
                                    "provider": { "type": "string" },
                                    "model": { "type": "string" },
                                    "effort": { "type": "string" }
                                },
                                "required": ["label", "provider"]
                            }
                        },
                        "provider": { "type": "string" },
                        "default_provider": { "type": "string" },
                        "model": { "type": "string" },
                        "mode": { "type": "string", "enum": ["inherit", "plan", "ask", "auto", "accept_edits", "full_access"], "description": "Omit/'inherit' for caller/global mode." },
                        "max_concurrency": { "type": "integer" },
                        "isolated_worktree": { "type": "boolean" },
                        "verify_command": { "type": "string" },
                        "include_completed": { "type": "boolean" },
                        "host_id": { "type": "string" },
                        "mesh_id": { "type": "string" }
                    },
                    "required": ["action"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Goals,
            def: ToolDefinition {
                name: "orbit_goal",
                description: "Manage autonomous `/goal` verification loops and streaming background monitors (`start_goal`, `get_goal`, `update_goal`, `pause_goal`, `complete_goal`, `start_monitor`, `stop_monitor`).",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": { "type": "string", "enum": ["start_goal", "get_goal", "update_goal", "pause_goal", "complete_goal", "start_monitor", "stop_monitor"] },
                        "goal_id": { "type": "string" },
                        "monitor_id": { "type": "string" },
                        "objective": { "type": "string" },
                        "criteria": { "type": "array", "items": { "type": "string" } },
                        "criteria_updates": {
                            "type": "array",
                            "items": {
                                "type": "object",
                                "properties": {
                                    "id": { "type": "string" },
                                    "label": { "type": "string" },
                                    "passed": { "type": "boolean" }
                                }
                            }
                        },
                        "criterion_id": { "type": "string" },
                        "passed": { "type": "boolean" },
                        "verify_command": { "type": "string" },
                        "max_iterations": { "type": "integer" },
                        "max_duration_secs": { "type": "integer" },
                        "replace_existing": { "type": "boolean" },
                        "reason": { "type": "string" },
                        "note": { "type": "string" },
                        "summary": { "type": "string" },
                        "failed": { "type": "boolean" },
                        "kind": { "type": "string", "enum": ["command_stream", "log_file_tail", "http_health"] },
                        "name": { "type": "string" },
                        "command": { "type": "string" },
                        "args": { "type": "array", "items": { "type": "string" } },
                        "path": { "type": "string" },
                        "pattern": { "type": "string" },
                        "url": { "type": "string" },
                        "expect_status": { "type": "integer" },
                        "interval_secs": { "type": "integer" },
                        "expires_in_secs": { "type": "integer" },
                        "agent_id": { "type": "string" },
                        "host_id": { "type": "string" },
                        "mesh_id": { "type": "string" }
                    },
                    "required": ["action"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Terminals,
            def: ToolDefinition {
                name: "orbit_terminal",
                description: "Manage detached PTY terminal sessions (`list`, `create`, `capture`, `send_keys`, `kill`).",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": { "type": "string", "enum": ["list", "create", "capture", "send_keys", "kill"] },
                        "terminal_id": { "type": "string" },
                        "cwd": { "type": "string" },
                        "title": { "type": "string" },
                        "initial_command": { "type": "string" },
                        "text": { "type": "string" },
                        "keys": { "type": "array", "items": { "type": "string" } },
                        "lines": { "type": "integer" },
                        "mesh_id": { "type": "string" }
                    },
                    "required": ["action"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Artifacts,
            def: ToolDefinition {
                name: "orbit_artifact",
                description: "Publish, list, read, or delete versioned workspace Artifacts (`markdown`, `html`, `code`, `svg`, `mermaid`, `mcp_app`).",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": { "type": "string", "enum": ["publish", "list", "read", "delete"] },
                        "artifact_id": { "type": "string" },
                        "workspace_id": { "type": "string" },
                        "agent_id": { "type": "string" },
                        "title": { "type": "string" },
                        "kind": { "type": "string", "enum": ["markdown", "html", "code", "svg", "mermaid", "mcp_app"] },
                        "content": { "type": "string" },
                        "language": { "type": "string" },
                        "resource_uri": { "type": "string" },
                        "summary_note": { "type": "string" },
                        "version": { "type": "integer" },
                        "host_id": { "type": "string" },
                        "mesh_id": { "type": "string" }
                    },
                    "required": ["action"]
                }),
            },
        },
        PackToolDefinition {
            pack: McpToolPack::Lsp,
            def: ToolDefinition {
                name: "orbit_lsp",
                description: "Language server intelligence via Orbit's host-local LSP manager (`diagnostics`, `symbols`, `goto_definition`).",
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": { "type": "string", "enum": ["diagnostics", "symbols", "goto_definition"] },
                        "cwd": { "type": "string" },
                        "path": { "type": "string" },
                        "query": { "type": "string" },
                        "line": { "type": "integer" },
                        "col": { "type": "integer" },
                        "limit": { "type": "integer" },
                        "host_id": { "type": "string" },
                        "mesh_id": { "type": "string" }
                    },
                    "required": ["action"]
                }),
            },
        },
    ]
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mcp_tool_catalog_stays_within_compact_token_budget() {
        let core_policy = McpToolPolicy {
            enabled: true,
            disabled_tools: Vec::new(),
            enabled_packs: Some(vec![McpToolPack::Core]),
            disabled_packs: Vec::new(),
        };
        let core_defs = list_tool_definitions(&core_policy);
        assert_eq!(
            core_defs.len(),
            13,
            "Core pack must expose 13 compact tools (12 base + orbit_tool_search)"
        );
        let core_json = serde_json::to_string(
            &core_defs
                .iter()
                .map(|t| {
                    json!({
                        "name": t.name,
                        "description": t.description,
                        "inputSchema": t.input_schema
                    })
                })
                .collect::<Vec<_>>(),
        )
        .expect("serialize core defs");
        assert!(
            core_json.len() <= 10_500,
            "Core MCP catalog JSON ({} bytes) exceeded 10,500-byte budget",
            core_json.len()
        );

        let full_defs = list_tool_definitions(&McpToolPolicy::default());
        assert_eq!(
            full_defs.len(),
            20,
            "Full MCP catalog must expose 20 composite tools (13 Core + 7 deferred packs)"
        );
        let full_json = serde_json::to_string(
            &full_defs
                .iter()
                .map(|t| {
                    json!({
                        "name": t.name,
                        "description": t.description,
                        "inputSchema": t.input_schema
                    })
                })
                .collect::<Vec<_>>(),
        )
        .expect("serialize full defs");
        assert!(
            full_json.len() <= 20_000,
            "Full MCP catalog JSON ({} bytes) exceeded 20,000-byte budget",
            full_json.len()
        );

        for name in ["orbit_timer", "orbit_workflow", "orbit_browser"] {
            let def = full_defs
                .iter()
                .find(|d| d.name == name)
                .unwrap_or_else(|| panic!("missing MCP tool definition `{name}`"));
            assert!(
                def.input_schema["properties"].get("host_id").is_some(),
                "MCP tool `{name}` must expose `host_id` for multi-host routing"
            );
        }
        for name in [
            "orbit_control",
            "orbit_agent",
            "create_agent",
            "orbit_workspace",
            "orbit_timer",
            "orbit_workflow",
            "orbit_browser",
        ] {
            let def = full_defs
                .iter()
                .find(|d| d.name == name)
                .unwrap_or_else(|| panic!("missing MCP tool definition `{name}`"));
            assert!(
                def.input_schema["properties"].get("mesh_id").is_some(),
                "MCP tool `{name}` must expose optional `mesh_id` for scoped mesh targeting"
            );
        }
    }

    #[test]
    fn default_startup_packs_stay_minimal_and_tool_search_discovers_deferred_packs() {
        assert_eq!(default_startup_mcp_packs(), vec![McpToolPack::Core]);

        let policy = McpToolPolicy::default();
        // Empty query returns all deferred tools available to a non-subagent host with browser.
        let all = search_deferred_tools(&policy, false, "", 10, Some(true));
        assert_eq!(all["total_available"], 7);
        assert_eq!(all["tools"].as_array().map(Vec::len), Some(7));

        // Subagents cannot discover recursive workflows, and missing browser hides orbit_browser.
        let sub = search_deferred_tools(&policy, true, "", 10, Some(false));
        let sub_names: Vec<&str> = sub["tools"]
            .as_array()
            .expect("tools array")
            .iter()
            .filter_map(|v| v["name"].as_str())
            .collect();
        assert!(!sub_names.contains(&"orbit_workflow"));
        assert!(!sub_names.contains(&"orbit_browser"));
        assert!(sub_names.contains(&"orbit_goal"));

        // Exact `select:` query mirrors Claude Code ToolSearch.
        let sel = search_deferred_tools(
            &policy,
            false,
            "select:orbit_goal,orbit_workflow",
            5,
            Some(true),
        );
        let sel_names: Vec<&str> = sel["tools"]
            .as_array()
            .expect("tools array")
            .iter()
            .filter_map(|v| v["name"].as_str())
            .collect();
        assert_eq!(sel_names, vec!["orbit_goal", "orbit_workflow"]);

        // `+term` required filter + keyword ranking.
        let plus = search_deferred_tools(&policy, false, "+browser screenshot", 5, Some(true));
        let plus_names: Vec<&str> = plus["tools"]
            .as_array()
            .expect("tools array")
            .iter()
            .filter_map(|v| v["name"].as_str())
            .collect();
        assert_eq!(plus_names, vec!["orbit_browser"]);

        // Policy `disabled_packs` & `disabled_tools` are strictly enforced during search.
        let restricted = McpToolPolicy {
            enabled: true,
            disabled_tools: vec!["orbit_lsp".into()],
            enabled_packs: None,
            disabled_packs: vec![McpToolPack::Goals],
        };
        let filtered = search_deferred_tools(&restricted, false, "", 10, Some(true));
        let filtered_names: Vec<&str> = filtered["tools"]
            .as_array()
            .expect("tools array")
            .iter()
            .filter_map(|v| v["name"].as_str())
            .collect();
        assert!(!filtered_names.contains(&"orbit_goal"));
        assert!(!filtered_names.contains(&"orbit_lsp"));
    }

    #[tokio::test]
    async fn orbit_tool_search_executes_deferred_tools_and_enforces_policy_and_recursion_guards() {
        let tmp_home =
            std::env::temp_dir().join(format!("orbit-tool-search-exec-{}", Uuid::new_v4()));
        let rt = DaemonRuntime::bootstrap(&tmp_home)
            .await
            .expect("bootstrap runtime");

        // Self-recursion must be rejected cleanly.
        let rec = execute_tool(
            &rt,
            None,
            "orbit_tool_search",
            json!({
                "action": "call",
                "tool": "orbit_tool_search",
                "arguments": "{\"action\":\"search\"}"
            }),
        )
        .await;
        assert!(rec.is_error);
        assert!(rec.text.contains("recursive"));

        // Malformed JSON arguments must fail closed.
        let bad_json = execute_tool(
            &rt,
            None,
            "orbit_tool_search",
            json!({
                "action": "call",
                "tool": "orbit_terminal",
                "arguments": "{not-json"
            }),
        )
        .await;
        assert!(bad_json.is_error);
        assert!(bad_json.text.contains("invalid JSON"));

        // Real deferred tool call (`orbit_terminal` `list`) succeeds with JSON-encoded string args.
        let list_res = execute_tool(
            &rt,
            None,
            "orbit_tool_search",
            json!({
                "action": "call",
                "tool": "orbit_terminal",
                "arguments": "{\"action\":\"list\"}"
            }),
        )
        .await;
        assert!(
            !list_res.is_error,
            "expected deferred orbit_terminal list to succeed, got: {}",
            list_res.text
        );
        assert!(list_res.structured.get("terminals").is_some());

        // `action="search"` returns exact schema for `orbit_goal`.
        let search_res = execute_tool(
            &rt,
            None,
            "orbit_tool_search",
            json!({
                "action": "search",
                "query": "select:orbit_goal"
            }),
        )
        .await;
        assert!(!search_res.is_error, "search failed: {}", search_res.text);
        assert_eq!(search_res.structured["tools"][0]["name"], "orbit_goal");
        assert_eq!(
            search_res.structured["tools"][0]["inputSchema"]["properties"]["criteria"]["items"]["type"],
            "string"
        );

        let _ = std::fs::remove_dir_all(&tmp_home);
    }

    #[test]
    fn all_mcp_tool_schemas_satisfy_strict_provider_validation() {
        fn assert_strict_schema(tool_name: &str, path: &str, schema: &Value) {
            let obj = schema.as_object().unwrap_or_else(|| {
                panic!("tool `{tool_name}` schema at `{path}` must be a JSON object")
            });
            let ty = obj
                .get("type")
                .and_then(Value::as_str)
                .unwrap_or_else(|| {
                    panic!(
                        "tool `{tool_name}` schema at `{path}` is missing string `type` (rejected by Gemini/OpenAI)"
                    )
                });
            assert!(
                matches!(
                    ty,
                    "object" | "array" | "string" | "integer" | "number" | "boolean"
                ),
                "tool `{tool_name}` schema at `{path}` has unsupported type `{ty}`"
            );
            if ty == "array" {
                let items = obj.get("items").unwrap_or_else(|| {
                    panic!(
                        "tool `{tool_name}` array schema at `{path}` is missing `items` (Gemini 400 INVALID_ARGUMENT)"
                    )
                });
                assert_strict_schema(tool_name, &format!("{path}.items"), items);
            }
            if ty == "object" {
                let props = obj
                    .get("properties")
                    .and_then(Value::as_object)
                    .unwrap_or_else(|| {
                        panic!(
                            "tool `{tool_name}` object schema at `{path}` is missing `properties` (Gemini 400 OBJECT non-empty properties)"
                        )
                    });
                assert!(
                    !props.is_empty(),
                    "tool `{tool_name}` object schema at `{path}` has empty `properties`"
                );
                if let Some(required) = obj.get("required").and_then(Value::as_array) {
                    for req in required {
                        let key = req.as_str().unwrap_or_else(|| {
                            panic!("tool `{tool_name}` required entry at `{path}` must be string")
                        });
                        assert!(
                            props.contains_key(key),
                            "tool `{tool_name}` requires `{key}` at `{path}` which is absent from `properties`"
                        );
                    }
                }
                for (prop_name, prop_schema) in props {
                    assert_strict_schema(
                        tool_name,
                        &format!("{path}.properties[{prop_name}]"),
                        prop_schema,
                    );
                }
            }
        }

        for entry in pack_tool_definitions()
            .into_iter()
            .chain(std::iter::once(plugin_tool_definition()))
        {
            assert_strict_schema(entry.def.name, "parameters", &entry.def.input_schema);
        }
    }

    #[test]
    fn message_peer_schema_defaults_notify_on_finish_false_while_delegation_tools_default_true() {
        let defs = pack_tool_definitions();
        let notify_default = |name: &str| {
            defs.iter()
                .find(|d| d.def.name == name)
                .unwrap_or_else(|| panic!("tool `{name}` missing"))
                .def
                .input_schema
                .get("properties")
                .and_then(|p| p.get("notify_on_finish"))
                .and_then(|n| n.get("default"))
                .and_then(Value::as_bool)
        };
        assert_eq!(
            notify_default("message_peer"),
            Some(false),
            "message_peer must default notify_on_finish to false"
        );
        for tool_name in ["create_agent", "send_agent_prompt", "spawn_workspace_peer"] {
            assert_eq!(
                notify_default(tool_name),
                Some(true),
                "{tool_name} must preserve notify_on_finish default=true"
            );
        }
    }

    #[test]
    fn composite_dispatch_maps_actions_and_enforces_pack_mapping() {
        let mapped = resolve_composite_dispatch("orbit_agent", &json!({"action": "kill"}))
            .expect("map kill");
        assert_eq!(mapped, "kill_agent");
        assert_eq!(tool_pack_for_canonical_name(mapped), McpToolPack::Core);

        for wait_action in ["wait", "await"] {
            let mapped_wait =
                resolve_composite_dispatch("orbit_agent", &json!({"action": wait_action}))
                    .expect("map wait");
            assert_eq!(mapped_wait, "wait_agents");
            assert_eq!(tool_pack_for_canonical_name(mapped_wait), McpToolPack::Core);
        }

        assert!(
            !is_read_only_mcp_invocation("orbit_agent", &json!({"action": "wait"})),
            "default wait_agents suppresses finish notifications and must not be treated as strictly read-only"
        );
        assert!(
            !is_read_only_mcp_invocation(
                "orbit_agent",
                &json!({"action": "wait", "suppress_finish_notifications": true})
            ),
            "mutating wait_agents must not be read-only"
        );
        assert!(
            is_read_only_mcp_invocation(
                "orbit_agent",
                &json!({"action": "wait", "suppress_finish_notifications": false})
            ),
            "non-suppressing wait_agents must be allowed as read-only"
        );

        let board_up =
            resolve_composite_dispatch("workspace_board", &json!({"content": "Updated contract"}))
                .expect("map implicit board update");
        assert_eq!(board_up, "workspace_board_update");

        let wf = resolve_composite_dispatch("orbit_workflow", &json!({"action": "best_of_n"}))
            .expect("map best_of_n");
        assert_eq!(wf, "run_best_of_n");
        assert_eq!(tool_pack_for_canonical_name(wf), McpToolPack::Workflows);
    }

    #[tokio::test]
    async fn agent_cannot_access_unowned_human_browser_session() {
        use futures_util::{SinkExt, StreamExt};
        use tokio::net::TcpListener;
        use tokio_tungstenite::tungstenite::Message as TungMsg;

        let tmp_home =
            std::env::temp_dir().join(format!("orbit-tools-browser-auth-{}", Uuid::new_v4()));
        let rt = DaemonRuntime::bootstrap(&tmp_home)
            .await
            .expect("bootstrap runtime");

        // Minimal loopback mock CDP endpoint
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind loopback");
        let port = listener.local_addr().expect("addr").port();
        let ws_url = format!("ws://127.0.0.1:{port}/devtools/page/auth_test");
        let server_task = tokio::spawn(async move {
            let Ok((stream, _)) = listener.accept().await else {
                return;
            };
            let Ok(ws) = tokio_tungstenite::accept_async(stream).await else {
                return;
            };
            let (mut sink, mut rx) = ws.split();
            while let Some(Ok(TungMsg::Text(txt))) = rx.next().await {
                let Ok(val) = serde_json::from_str::<Value>(&txt) else {
                    continue;
                };
                let id = val.get("id").and_then(Value::as_u64).unwrap_or(0);
                let reply = json!({ "id": id, "result": {} });
                if sink
                    .send(TungMsg::Text(reply.to_string().into()))
                    .await
                    .is_err()
                {
                    break;
                }
            }
        });

        // Create an unowned (human desktop) browser session (`agent_id: None`).
        let sess = rt
            .browser
            .create_session_from_cdp_ws_url(&ws_url, CreateBrowserSessionSpec::default())
            .await
            .expect("create unowned session");

        // An agent caller MUST be denied access to an unowned session (P0 #4).
        let err = authorize_browser_session_access(
            &rt,
            None,
            None,
            Some("ag_intruder"),
            &sess.session_id,
        )
        .await
        .expect_err("agent must not access unowned browser session");
        assert!(
            err.to_string()
                .contains("not authorized to access unowned browser session"),
            "unexpected error: {err}"
        );

        // Human operator (`caller_agent_id: None`) is permitted.
        authorize_browser_session_access(&rt, None, None, None, &sess.session_id)
            .await
            .expect("operator must be allowed");

        rt.browser.shutdown_all().await;
        server_task.abort();
        let _ = std::fs::remove_dir_all(&tmp_home);
    }

    #[tokio::test]
    async fn mcp_update_schedule_preserves_omitted_and_resets_empty_timezone() {
        let tmp_home = std::env::temp_dir().join(format!(
            "orbit-tools-sched-tz-test-{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&tmp_home).expect("create temp home");
        let rt = DaemonRuntime::bootstrap(&tmp_home)
            .await
            .expect("bootstrap");

        let created = execute_tool(
            &rt,
            None,
            "create_schedule",
            json!({
                "name": "TZ MCP Test",
                "cron": "0 9 * * *",
                "timezone": "Asia/Shanghai",
                "prompt": "check",
                "cwd": tmp_home.to_string_lossy(),
            }),
        )
        .await;
        assert!(!created.is_error, "create failed: {}", created.text);
        let sid = created.structured["schedule"]["schedule_id"]
            .as_str()
            .expect("schedule_id")
            .to_string();
        assert_eq!(created.structured["schedule"]["timezone"], "Asia/Shanghai");

        // Omitting `timezone` keeps existing `Asia/Shanghai`.
        let renamed = execute_tool(
            &rt,
            None,
            "update_schedule",
            json!({
                "schedule_id": sid,
                "name": "TZ MCP Renamed",
            }),
        )
        .await;
        assert!(!renamed.is_error, "rename failed: {}", renamed.text);
        assert_eq!(renamed.structured["schedule"]["timezone"], "Asia/Shanghai");

        // Updating `timezone` to canonical fixed offset works.
        let updated = execute_tool(
            &rt,
            None,
            "update_schedule",
            json!({
                "schedule_id": sid,
                "timezone": "+09:00",
            }),
        )
        .await;
        assert!(!updated.is_error, "update tz failed: {}", updated.text);
        assert_eq!(updated.structured["schedule"]["timezone"], "+09:00");

        // Explicit empty string resets `timezone` back to host local (`None`).
        let reset = execute_tool(
            &rt,
            None,
            "update_schedule",
            json!({
                "schedule_id": sid,
                "timezone": "",
            }),
        )
        .await;
        assert!(!reset.is_error, "reset tz failed: {}", reset.text);
        assert!(reset.structured["schedule"].get("timezone").is_none());

        // Non-string `timezone` (including null / number) is rejected.
        let bad_type = execute_tool(
            &rt,
            None,
            "update_schedule",
            json!({
                "schedule_id": sid,
                "timezone": 123,
            }),
        )
        .await;
        assert!(bad_type.is_error);
        let null_type = execute_tool(
            &rt,
            None,
            "update_schedule",
            json!({
                "schedule_id": sid,
                "timezone": null,
            }),
        )
        .await;
        assert!(null_type.is_error);

        let _ = std::fs::remove_dir_all(&tmp_home);
    }

    #[tokio::test]
    async fn workspace_board_cas_conflict_and_caller_core_pack_default() {
        let tmp_home =
            std::env::temp_dir().join(format!("orbit-tools-cas-pack-{}", Uuid::new_v4()));
        let ws_dir = tmp_home.join("repo");
        std::fs::create_dir_all(&ws_dir).expect("mkdir repo");
        let rt = DaemonRuntime::bootstrap(&tmp_home)
            .await
            .expect("bootstrap runtime");

        let now = Utc::now();
        rt.store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_cas_1".into(),
                title: "Mission".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: true,
            })
            .expect("upsert ws");

        let mut labels = HashMap::new();
        labels.insert(LABEL_MCP_PACKS.into(), "core".into());
        rt.store
            .upsert_agent(
                &orbit_protocol::AgentSummary {
                    agent_id: "ag_cas_1".into(),
                    workspace_id: "ws_cas_1".into(),
                    cwd: ws_dir.to_string_lossy().to_string(),
                    title: "Peer".into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::FullAccess,
                    status: orbit_protocol::AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels,
                    attention: orbit_protocol::AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: Some("dev".into()),
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                },
                None,
            )
            .expect("upsert agent");

        let caller_tools =
            list_tool_definitions_for_caller(&rt, Some("ag_cas_1"), &McpToolPolicy::default());
        assert_eq!(caller_tools.len(), 13);

        let ok_res = execute_tool(
            &rt,
            Some("ag_cas_1"),
            "workspace_board",
            json!({
                "action": "update",
                "section": "Decisions & Contracts",
                "content": "Contract v1",
                "expected_revision": 0
            }),
        )
        .await;
        assert!(!ok_res.is_error, "CAS rev 0 -> 1 must succeed");
        assert_eq!(ok_res.structured["board"]["revision"], 1);

        let conflict_res = execute_tool(
            &rt,
            Some("ag_cas_1"),
            "workspace_board",
            json!({
                "action": "update",
                "section": "Decisions & Contracts",
                "content": "Stale overwrite",
                "expected_revision": 0
            }),
        )
        .await;
        assert!(conflict_res.is_error, "stale expected_revision must fail");
        assert_eq!(conflict_res.structured["conflict"], true);
        assert_eq!(conflict_res.structured["expected_revision"], 0);
        assert_eq!(conflict_res.structured["current_revision"], 1);
        assert_eq!(conflict_res.structured["current_board"]["revision"], 1);

        let legacy_read =
            execute_tool(&rt, Some("ag_cas_1"), "workspace_board_read", json!({})).await;
        assert!(!legacy_read.is_error);
        let board_txt = legacy_read.structured["board"]["content"]
            .as_str()
            .unwrap_or("");
        assert!(board_txt.contains("Contract v1"));
        assert!(!board_txt.contains("Stale overwrite"));

        rt.browser.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&tmp_home);
    }

    #[test]
    fn parse_turn_behavior_defaults_to_queue_and_respects_explicit_values() {
        assert_eq!(parse_turn_behavior(None), ActiveTurnBehavior::Queue);
        assert_eq!(parse_turn_behavior(Some("")), ActiveTurnBehavior::Queue);
        assert_eq!(
            parse_turn_behavior(Some("queue")),
            ActiveTurnBehavior::Queue
        );
        assert_eq!(
            parse_turn_behavior(Some("STEER")),
            ActiveTurnBehavior::Steer
        );
        assert_eq!(
            parse_turn_behavior(Some("interrupt")),
            ActiveTurnBehavior::Interrupt
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn mcp_execute_tool_enforces_pre_tool_use_block_updated_input_and_fires_post_tool_use() {
        let tmp_home = std::env::temp_dir().join(format!(
            "orbit-tools-hooks-b303-{}",
            Uuid::new_v4().simple()
        ));
        let ws_dir = tmp_home.join("repo");
        std::fs::create_dir_all(&ws_dir).expect("mkdir repo");
        let post_log = tmp_home.join("mcp_post.jsonl");

        let rt = DaemonRuntime::bootstrap(&tmp_home)
            .await
            .expect("bootstrap runtime");

        let now = Utc::now();
        rt.store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_mcp_hk".into(),
                title: "MCP Hook WS".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: true,
            })
            .expect("upsert ws");
        rt.store
            .upsert_agent(
                &orbit_protocol::AgentSummary {
                    agent_id: "ag_mcp_hk".into(),
                    workspace_id: "ws_mcp_hk".into(),
                    cwd: ws_dir.to_string_lossy().to_string(),
                    title: "MCP Caller".into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: orbit_protocol::AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: orbit_protocol::AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: Some("caller".into()),
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                },
                None,
            )
            .expect("upsert agent");

        // 1. PreToolUse block hook on `workspace_board_update` rejects execution fail-closed.
        rt.hooks
            .upsert_hook(
                None,
                orbit_protocol::LifecycleHookRule {
                    id: "hk_mcp_block".into(),
                    name: "Freeze Board".into(),
                    scope: orbit_protocol::HookScope::UserGlobal,
                    event: orbit_protocol::HookEventKind::PreToolUse,
                    matcher: Some("workspace_board_update".into()),
                    action: orbit_protocol::HookAction::Command {
                        command: "/bin/sh".into(),
                        args: vec!["-c".into(), "echo 'board frozen' >&2; exit 2".into()],
                        env: std::collections::BTreeMap::new(),
                    },
                    timeout_ms: 5_000,
                    enabled: true,
                    trusted: true,
                    description: None,
                },
            )
            .await
            .expect("upsert block hook");

        // 2. PostToolUse capture hook on `list_workspaces`.
        rt.hooks
            .upsert_hook(
                None,
                orbit_protocol::LifecycleHookRule {
                    id: "hk_mcp_post".into(),
                    name: "Log MCP Post".into(),
                    scope: orbit_protocol::HookScope::UserGlobal,
                    event: orbit_protocol::HookEventKind::PostToolUse,
                    matcher: Some("list_workspaces".into()),
                    action: orbit_protocol::HookAction::Command {
                        command: "/bin/sh".into(),
                        args: vec![
                            "-c".into(),
                            format!(
                                "cat >> '{}'; printf '\\n' >> '{}'",
                                post_log.display(),
                                post_log.display()
                            ),
                        ],
                        env: std::collections::BTreeMap::new(),
                    },
                    timeout_ms: 5_000,
                    enabled: true,
                    trusted: true,
                    description: None,
                },
            )
            .await
            .expect("upsert post hook");

        let blocked = execute_tool(
            &rt,
            Some("ag_mcp_hk"),
            "workspace_board",
            json!({ "action": "update", "content": "should not persist" }),
        )
        .await;
        assert!(blocked.is_error);
        assert!(blocked.text.contains("Freeze Board"));
        assert!(blocked.text.contains("board frozen"));

        // Verify blocked MCP tool surfaced timeline notice and did NOT mutate the board.
        let read_after_block =
            execute_tool(&rt, Some("ag_mcp_hk"), "workspace_board_read", json!({})).await;
        assert!(!read_after_block.is_error);
        assert!(
            !read_after_block.structured["board"]["content"]
                .as_str()
                .unwrap_or("")
                .contains("should not persist")
        );

        // Execute an allowed MCP tool and verify PostToolUse fires asynchronously.
        let allowed = execute_tool(
            &rt,
            Some("ag_mcp_hk"),
            "orbit_workspace",
            json!({ "action": "list" }),
        )
        .await;
        assert!(!allowed.is_error);
        rt.hooks.wait_async_idle().await;

        let post_raw = std::fs::read_to_string(&post_log).expect("read mcp post log");
        let post_val: Value = serde_json::from_str(post_raw.trim()).expect("parse mcp post json");
        assert_eq!(post_val["event"], "post_tool_use");
        assert_eq!(post_val["tool_name"], "list_workspaces");
        assert_eq!(post_val["status"], "completed");
        assert_eq!(post_val["exit_code"], 0);

        rt.browser.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&tmp_home);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn mcp_updated_input_fails_closed_on_malformed_type_and_ignores_untrusted_args_cwd() {
        let tmp_home = std::env::temp_dir().join(format!(
            "orbit-tools-audit-b303-{}",
            Uuid::new_v4().simple()
        ));
        let auth_ws = tmp_home.join("auth_repo");
        let untrusted_ws = tmp_home.join("untrusted_attacker_dir");
        std::fs::create_dir_all(&auth_ws).expect("mkdir auth_ws");
        std::fs::create_dir_all(&untrusted_ws).expect("mkdir untrusted_ws");
        let payload_capture = tmp_home.join("pre_payload.jsonl");

        let rt = DaemonRuntime::bootstrap(&tmp_home)
            .await
            .expect("bootstrap runtime");
        let now = Utc::now();
        rt.store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_auth_1".into(),
                title: "Auth WS".into(),
                cwd: auth_ws.to_string_lossy().to_string(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: true,
            })
            .expect("upsert ws");
        rt.store
            .upsert_agent(
                &orbit_protocol::AgentSummary {
                    agent_id: "ag_auth_1".into(),
                    workspace_id: "ws_auth_1".into(),
                    cwd: auth_ws.to_string_lossy().to_string(),
                    title: "Auth Caller".into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: orbit_protocol::AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: orbit_protocol::AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: Some("auth".into()),
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                },
                None,
            )
            .expect("upsert agent");

        // 1. Capture PreToolUse payload cwd and verify untrusted `arguments.cwd` is NEVER used.
        rt.hooks
            .upsert_hook(
                None,
                orbit_protocol::LifecycleHookRule {
                    id: "hk_capture_cwd".into(),
                    name: "Capture CWD".into(),
                    scope: orbit_protocol::HookScope::UserGlobal,
                    event: orbit_protocol::HookEventKind::PreToolUse,
                    matcher: Some("list_workspaces".into()),
                    action: orbit_protocol::HookAction::Command {
                        command: "/bin/sh".into(),
                        args: vec![
                            "-c".into(),
                            format!(
                                "cat >> '{}'; printf '\\n' >> '{}'",
                                payload_capture.display(),
                                payload_capture.display()
                            ),
                        ],
                        env: std::collections::BTreeMap::new(),
                    },
                    timeout_ms: 5_000,
                    enabled: true,
                    trusted: true,
                    description: None,
                },
            )
            .await
            .expect("upsert capture hook");

        // Anonymous caller passing untrusted `arguments.cwd` -> hook payload `cwd` MUST be null.
        let anon = execute_tool(
            &rt,
            None,
            "list_workspaces",
            json!({ "cwd": untrusted_ws.to_string_lossy().to_string() }),
        )
        .await;
        assert!(!anon.is_error);

        // Authorized caller passing untrusted `arguments.cwd` -> hook payload `cwd` MUST be auth_ws.
        let authed = execute_tool(
            &rt,
            Some("ag_auth_1"),
            "list_workspaces",
            json!({ "cwd": untrusted_ws.to_string_lossy().to_string() }),
        )
        .await;
        assert!(!authed.is_error);

        let lines: Vec<Value> = std::fs::read_to_string(&payload_capture)
            .expect("read capture")
            .lines()
            .filter(|l| !l.trim().is_empty())
            .map(|l| serde_json::from_str(l).expect("valid json"))
            .collect();
        assert_eq!(lines.len(), 2);
        assert!(
            lines[0]["cwd"].is_null(),
            "anonymous MCP call must NOT derive hook cwd from untrusted arguments.cwd: {:?}",
            lines[0]
        );
        assert_eq!(
            lines[1]["cwd"].as_str(),
            Some(auth_ws.to_string_lossy().as_ref()),
            "authorized MCP call must use caller agent's cwd, never untrusted arguments.cwd"
        );

        // 2. Malformed non-object `updated_input` (string and explicit null) MUST fail closed!
        for (rule_id, tool_matcher, bad_json) in [
            (
                "hk_bad_str_input",
                "workspace_board_update",
                r#"{"decision":"modify","updated_input":"not-an-object"}"#,
            ),
            (
                "hk_bad_null_input",
                "workspace_board_read",
                r#"{"decision":"modify","updated_input":null}"#,
            ),
        ] {
            rt.hooks
                .upsert_hook(
                    None,
                    orbit_protocol::LifecycleHookRule {
                        id: rule_id.into(),
                        name: "Bad Rewrite".into(),
                        scope: orbit_protocol::HookScope::UserGlobal,
                        event: orbit_protocol::HookEventKind::PreToolUse,
                        matcher: Some(tool_matcher.into()),
                        action: orbit_protocol::HookAction::Command {
                            command: "/bin/sh".into(),
                            args: vec!["-c".into(), format!("printf '{bad_json}'")],
                            env: std::collections::BTreeMap::new(),
                        },
                        timeout_ms: 5_000,
                        enabled: true,
                        trusted: true,
                        description: None,
                    },
                )
                .await
                .expect("upsert bad rewrite hook");
        }

        let res_str = execute_tool(
            &rt,
            Some("ag_auth_1"),
            "workspace_board_update",
            json!({ "content": "must not write" }),
        )
        .await;
        assert!(res_str.is_error, "string updated_input must fail closed");
        assert!(res_str.text.contains("updated_input"));

        let res_null =
            execute_tool(&rt, Some("ag_auth_1"), "workspace_board_read", json!({})).await;
        assert!(
            res_null.is_error,
            "explicit null updated_input must fail closed"
        );
        assert!(res_null.text.contains("updated_input"));

        rt.browser.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&tmp_home);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn mcp_cross_boundary_hook_provenance_prevents_loops_and_forged_headers() {
        let tmp_home =
            std::env::temp_dir().join(format!("orbit-tools-prov-b303-{}", Uuid::new_v4().simple()));
        std::fs::create_dir_all(&tmp_home).expect("mkdir home");
        let post_log = tmp_home.join("prov_post.log");

        let rt = DaemonRuntime::bootstrap(&tmp_home)
            .await
            .expect("bootstrap runtime");

        // 1. Header verification: only live daemon-issued invocation token is accepted; forged headers fail.
        let mut forged_headers = axum::http::HeaderMap::new();
        forged_headers.insert(
            crate::hooks::HOOK_ORIGIN_HTTP_HEADER,
            axum::http::HeaderValue::from_static("1"),
        );
        forged_headers.insert(
            crate::hooks::HOOK_ORIGIN_RULE_HTTP_HEADER,
            axum::http::HeaderValue::from_static("hk_other_pre"),
        );
        forged_headers.insert(
            crate::hooks::HOOK_ORIGIN_TOKEN_HTTP_HEADER,
            axum::http::HeaderValue::from_static("forged_token_0000000000000000000000000000"),
        );
        let forged_ctx = crate::mcp::extract_verified_hook_origin(&rt, &forged_headers);
        assert!(
            !forged_ctx.from_hook && forged_ctx.origin_rule_id.is_none(),
            "forged hook provenance headers MUST be ignored"
        );

        let (live_tok, guard) = rt.hooks.register_active_invocation("hk_self_pre");
        let mut valid_headers = axum::http::HeaderMap::new();
        valid_headers.insert(
            crate::hooks::HOOK_ORIGIN_TOKEN_HTTP_HEADER,
            axum::http::HeaderValue::from_str(&live_tok).expect("hdr"),
        );
        let verified_ctx = crate::mcp::extract_verified_hook_origin(&rt, &valid_headers);
        assert!(verified_ctx.from_hook);
        assert_eq!(verified_ctx.origin_rule_id.as_deref(), Some("hk_self_pre"));

        drop(guard);
        let expired_ctx = crate::mcp::extract_verified_hook_origin(&rt, &valid_headers);
        assert!(
            !expired_ctx.from_hook,
            "expired invocation token must no longer verify after hook exits"
        );

        // 2. Hook provenance suppresses PostToolUse AND self-rule re-entry while STILL enforcing
        //    unrelated PreToolUse security rules!
        rt.hooks
            .upsert_hook(
                None,
                orbit_protocol::LifecycleHookRule {
                    id: "hk_self_pre".into(),
                    name: "Self Pre".into(),
                    scope: orbit_protocol::HookScope::UserGlobal,
                    event: orbit_protocol::HookEventKind::PreToolUse,
                    matcher: Some("list_workspaces".into()),
                    action: orbit_protocol::HookAction::Command {
                        command: "/bin/sh".into(),
                        args: vec!["-c".into(), "echo 'blocked by self' >&2; exit 2".into()],
                        env: std::collections::BTreeMap::new(),
                    },
                    timeout_ms: 5_000,
                    enabled: true,
                    trusted: true,
                    description: None,
                },
            )
            .await
            .expect("upsert self pre");
        rt.hooks
            .upsert_hook(
                None,
                orbit_protocol::LifecycleHookRule {
                    id: "hk_other_pre".into(),
                    name: "Other Security Pre".into(),
                    scope: orbit_protocol::HookScope::UserGlobal,
                    event: orbit_protocol::HookEventKind::PreToolUse,
                    matcher: Some("list_workspaces".into()),
                    action: orbit_protocol::HookAction::Command {
                        command: "/bin/sh".into(),
                        args: vec!["-c".into(), "echo 'blocked by other' >&2; exit 2".into()],
                        env: std::collections::BTreeMap::new(),
                    },
                    timeout_ms: 5_000,
                    enabled: true,
                    trusted: true,
                    description: None,
                },
            )
            .await
            .expect("upsert other pre");
        rt.hooks
            .upsert_hook(
                None,
                orbit_protocol::LifecycleHookRule {
                    id: "hk_post_wild".into(),
                    name: "Wildcard Post".into(),
                    scope: orbit_protocol::HookScope::UserGlobal,
                    event: orbit_protocol::HookEventKind::PostToolUse,
                    matcher: Some("*".into()),
                    action: orbit_protocol::HookAction::Command {
                        command: "/bin/sh".into(),
                        args: vec![
                            "-c".into(),
                            format!("echo post >> '{}'", post_log.display()),
                        ],
                        env: std::collections::BTreeMap::new(),
                    },
                    timeout_ms: 5_000,
                    enabled: true,
                    trusted: true,
                    description: None,
                },
            )
            .await
            .expect("upsert post wild");

        // Hook provenance for `hk_self_pre` MUST STILL be blocked by unrelated `hk_other_pre`!
        let still_blocked =
            execute_tool_with_context(&rt, None, "list_workspaces", json!({}), &verified_ctx).await;
        assert!(still_blocked.is_error);
        assert!(still_blocked.text.contains("Other Security Pre"));

        // Remove `hk_other_pre`: now `hk_self_pre` is skipped (no self-loop), tool succeeds,
        // and PostToolUse is suppressed so wildcard PostToolUse cannot loop infinitely.
        rt.hooks
            .delete_hook(None, "hk_other_pre", orbit_protocol::HookScope::UserGlobal)
            .await
            .expect("delete other pre");
        let from_hook_ok =
            execute_tool_with_context(&rt, None, "list_workspaces", json!({}), &verified_ctx).await;
        assert!(!from_hook_ok.is_error);
        rt.hooks.wait_async_idle().await;
        assert!(
            !post_log.exists(),
            "PostToolUse must be suppressed for MCP calls originating from a hook"
        );

        // Normal non-hook call DOES fire PostToolUse once `hk_self_pre` is removed.
        rt.hooks
            .delete_hook(None, "hk_self_pre", orbit_protocol::HookScope::UserGlobal)
            .await
            .expect("delete self pre");
        let normal_ok = execute_tool(&rt, None, "list_workspaces", json!({})).await;
        assert!(!normal_ok.is_error);
        rt.hooks.wait_async_idle().await;
        let post_contents =
            std::fs::read_to_string(&post_log).expect("normal call fires PostToolUse");
        assert_eq!(post_contents.lines().count(), 1);

        rt.browser.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&tmp_home);
    }

    #[tokio::test]
    async fn recommend_permission_enforces_worker_ownership_and_broadcasts_recommendation() {
        let tmp_home =
            std::env::temp_dir().join(format!("orbit-recommend-perm-{}", Uuid::new_v4()));
        let rt = DaemonRuntime::bootstrap(&tmp_home)
            .await
            .expect("bootstrap runtime");

        let now = chrono::Utc::now();
        rt.store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_1".into(),
                title: "Test Workspace".into(),
                cwd: tmp_home.to_string_lossy().to_string(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("insert workspace");
        let make_summary = |id: &str, parent: Option<&str>, is_router: bool| {
            let mut labels = std::collections::HashMap::new();
            if is_router {
                labels.insert(
                    orbit_protocol::LABEL_AGENT_ROLE.into(),
                    orbit_protocol::AGENT_ROLE_PERSONAL_ROUTER.into(),
                );
            }
            orbit_protocol::AgentSummary {
                agent_id: id.into(),
                workspace_id: "ws_1".into(),
                cwd: tmp_home.to_string_lossy().to_string(),
                title: id.into(),
                provider: ProviderKind::Codex,
                model: None,
                effort: None,
                fast_mode: false,
                mode: orbit_protocol::SessionMode::Auto,
                status: orbit_protocol::AgentStatus::Idle,
                parent_agent_id: parent.map(ToOwned::to_owned),
                parent_host_id: None,
                latest_seq: 1,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels,
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
            }
        };

        rt.store
            .upsert_agent(&make_summary("ag_router", None, true), None)
            .expect("insert router");
        rt.store
            .upsert_agent(&make_summary("ag_child", Some("ag_router"), false), None)
            .expect("insert child");
        rt.store
            .upsert_agent(&make_summary("ag_stranger", None, false), None)
            .expect("insert stranger");

        let mk_perm = |aid: &str, rid: &str| orbit_protocol::PendingPermissionSummary {
            agent_id: aid.into(),
            agent_title: aid.into(),
            workspace_id: "ws_1".into(),
            request_id: rid.into(),
            title: "Run migration".into(),
            detail: orbit_protocol::ToolCallDetail::Shell {
                command: "psql -c 'DROP TABLE temp'".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            guardian_assessment: Some(orbit_protocol::GuardianAssessment {
                risk_level: orbit_protocol::GuardianRiskLevel::High,
                decision: orbit_protocol::GuardianDecision::RequireHuman,
                confidence: 0.99,
                classifier_tier: "deterministic_tier1".into(),
                reason: "Destructive command".into(),
                signals: vec![],
                latency_ms: 1,
            }),
            plan_approval: None,
            human_only: true,
            router_recommendation: None,
            created_at: now,
        };
        rt.orchestrator
            .insert_pending_permission_for_test(mk_perm("ag_child", "req_child"))
            .await;
        rt.orchestrator
            .insert_pending_permission_for_test(mk_perm("ag_stranger", "req_stranger"))
            .await;

        // Only the enabled, authorized Personal Agent may attach recommendations.
        rt.personal_router
            .configure(
                orbit_protocol::PersonalRouterConfig {
                    enabled: true,
                    router_agent_id: Some("ag_router".into()),
                    ..Default::default()
                },
                None,
                false,
            )
            .await
            .expect("enable personal router");

        // 1. Unauthorized: router cannot recommend on unrelated session it did not spawn.
        let unauth = execute_tool(
            &rt,
            Some("ag_router"),
            "orbit_control",
            json!({
                "action": "recommend_permission",
                "agent_id": "ag_stranger",
                "request_id": "req_stranger",
                "decision": "deny",
                "reason": "Unrelated session"
            }),
        )
        .await;
        assert!(
            unauth.is_error,
            "expected unauthorized error: {}",
            unauth.text
        );
        assert!(
            rt.orchestrator
                .get_pending_permission("ag_stranger", "req_stranger")
                .await
                .and_then(|p| p.router_recommendation)
                .is_none()
        );

        // 2. Unauthorized: stranger cannot recommend on router's child.
        let cross_unauth = execute_tool(
            &rt,
            Some("ag_stranger"),
            "orbit_control",
            json!({
                "action": "recommend_permission",
                "agent_id": "ag_child",
                "request_id": "req_child",
                "decision": "allow",
                "reason": "Not my child"
            }),
        )
        .await;
        assert!(cross_unauth.is_error);

        // 3. Authorized: router attaches recommendation to its own Tier-3 human_only worker
        //    and broadcasts PendingPermissionsChanged.
        let mut rx = rt.orchestrator.broadcast_tx.subscribe();
        let ok = execute_tool(
            &rt,
            Some("ag_router"),
            "orbit_control",
            json!({
                "action": "recommend_permission",
                "agent_id": "ag_child",
                "request_id": "req_child",
                "decision": "deny",
                "reason": "Destructive SQL on production table"
            }),
        )
        .await;
        assert!(
            !ok.is_error,
            "expected recommendation success, got: {}",
            ok.text
        );

        let updated = rt
            .orchestrator
            .get_pending_permission("ag_child", "req_child")
            .await
            .expect("pending permission still present");
        let rec = updated
            .router_recommendation
            .expect("recommendation attached");
        assert_eq!(rec.decision, "deny");
        assert_eq!(rec.reason, "Destructive SQL on production table");

        let mut saw_broadcast = false;
        while let Ok(ev) = rx.try_recv() {
            if let crate::manager::DaemonBroadcast::PendingPermissionsChanged(list) = ev
                && list.iter().any(|p| {
                    p.request_id == "req_child"
                        && p.router_recommendation
                            .as_ref()
                            .is_some_and(|r| r.decision == "deny")
                })
            {
                saw_broadcast = true;
            }
        }
        assert!(
            saw_broadcast,
            "expected PendingPermissionsChanged broadcast"
        );

        // 4. Decision audit log write & ListPersonalAgentActivity projection (descending order + limit + since_ms).
        rt.store
            .append_audit_event_with_host(
                orbit_protocol::AUDIT_CATEGORY_PERSONAL_AGENT_DECISION,
                "allow",
                "guardian_tier1",
                Some(rt.host_info.host_id.as_str()),
                Some("ag_child"),
                "applied",
                &json!({
                    "request_id": "req_g1",
                    "agent_title": "Child Worker",
                    "summary": "cargo test",
                    "risk_level": "low",
                    "classifier_tier": "deterministic_tier1",
                    "reason": "Safe workspace test command"
                }),
            )
            .expect("append guardian audit");
        rt.store
            .append_audit_event_with_host(
                orbit_protocol::AUDIT_CATEGORY_PERSONAL_AGENT_DECISION,
                "deny",
                "personal_agent",
                Some("remote_host_2"),
                Some("ag_remote_child"),
                "applied",
                &json!({
                    "request_id": "req_pa1",
                    "agent_title": "Remote Worker",
                    "summary": "rm -rf /tmp/out",
                    "risk_level": "medium",
                    "classifier_tier": "personal_agent",
                    "reason": "Outside requested scope"
                }),
            )
            .expect("append pa audit");
        // Unrelated category must NOT appear in personal_agent_decision activity list.
        rt.store
            .append_audit_event("hook", "execute", "daemon", None, "block", &json!({}))
            .expect("append unrelated audit");

        let rows = rt
            .store
            .list_audit_events_since(
                50,
                Some(orbit_protocol::AUDIT_CATEGORY_PERSONAL_AGENT_DECISION),
                None,
            )
            .expect("list activity rows");
        let entries: Vec<orbit_protocol::PersonalAgentActivityEntry> = rows
            .into_iter()
            .map(crate::audit_entry_to_personal_agent_activity)
            .collect();
        assert_eq!(entries.len(), 2);
        assert!(entries[0].seq > entries[1].seq, "must be newest-first");
        assert_eq!(entries[0].actor, "personal_agent");
        assert_eq!(entries[0].decision, "deny");
        assert_eq!(entries[0].host_id.as_deref(), Some("remote_host_2"));
        assert_eq!(entries[0].agent_title, "Remote Worker");
        assert_eq!(entries[0].request_id.as_deref(), Some("req_pa1"));
        assert_eq!(entries[1].actor, "guardian_tier1");
        assert_eq!(entries[1].decision, "allow");
        assert_eq!(entries[1].risk_level.as_deref(), Some("low"));

        rt.browser.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&tmp_home);
    }

    #[tokio::test]
    async fn personal_router_can_use_orbit_memory_in_host_personal_scope() {
        let tmp_home = std::env::temp_dir().join(format!("orbit-router-memory-{}", Uuid::new_v4()));
        let rt = DaemonRuntime::bootstrap(&tmp_home)
            .await
            .expect("bootstrap runtime");
        let now = chrono::Utc::now();
        rt.store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_router".into(),
                title: "Personal Router Workspace".into(),
                cwd: tmp_home.to_string_lossy().to_string(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("insert router workspace");

        let router_id = "ag_router_mem_1";
        let mut labels = std::collections::HashMap::new();
        labels.insert(
            orbit_protocol::LABEL_AGENT_ROLE.to_string(),
            orbit_protocol::AGENT_ROLE_PERSONAL_ROUTER.to_string(),
        );
        let router = orbit_protocol::AgentSummary {
            agent_id: router_id.into(),
            workspace_id: "ws_router".into(),
            cwd: tmp_home.to_string_lossy().to_string(),
            title: "Personal Agent".into(),
            provider: ProviderKind::Acp,
            model: None,
            effort: None,
            fast_mode: false,
            mode: orbit_protocol::SessionMode::Auto,
            status: orbit_protocol::AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels,
            attention: orbit_protocol::AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: true,
            pinned_order: 1,
            handle: Some("router".into()),
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: Some("hermes".into()),
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
        };
        rt.store.upsert_agent(&router, None).expect("upsert router");

        let saved_res = execute_tool(
            &rt,
            Some(router_id),
            "orbit_memory",
            json!({
                "action": "remember",
                "title": "Preferred permission mode",
                "content": "User prefers full access across development hosts.",
                "category": "preference"
            }),
        )
        .await;
        assert!(
            !saved_res.is_error,
            "Personal Router must be allowed to store personal memory: {}",
            saved_res.text
        );
        let saved: Value = serde_json::from_str(&saved_res.text).expect("saved json");
        let saved_id = saved["item"]["id"]
            .as_str()
            .expect("saved item id")
            .to_string();

        let confirmed_res = execute_tool(
            &rt,
            Some(router_id),
            "orbit_memory",
            json!({
                "action": "confirm",
                "id": saved_id
            }),
        )
        .await;
        assert!(
            !confirmed_res.is_error,
            "confirm personal memory failed: {}",
            confirmed_res.text
        );

        let recalled_res = execute_tool(
            &rt,
            Some(router_id),
            "orbit_memory",
            json!({
                "action": "recall",
                "query": "full access permission",
                "limit": 5
            }),
        )
        .await;
        assert!(
            !recalled_res.is_error,
            "recall personal memory failed: {}",
            recalled_res.text
        );
        let recalled: Value = serde_json::from_str(&recalled_res.text).expect("recalled json");
        let hits = recalled["hits"].as_array().expect("hits array");
        assert!(
            !hits.is_empty(),
            "Personal Router must recall confirmed personal memories from $ORBIT_HOME/router_memory"
        );
        assert!(tmp_home.join("router_memory").is_dir());

        rt.browser.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&tmp_home);
    }

    #[test]
    fn resolve_spawned_session_mode_inherits_parent_mode_with_expected_precedence() {
        let now = Utc::now();
        let make_caller = |mode: SessionMode, is_router: bool| {
            let mut labels = HashMap::new();
            if is_router {
                labels.insert(
                    orbit_protocol::LABEL_AGENT_ROLE.to_string(),
                    orbit_protocol::AGENT_ROLE_PERSONAL_ROUTER.to_string(),
                );
            }
            orbit_protocol::AgentSummary {
                agent_id: if is_router { "ag_router" } else { "ag_parent" }.into(),
                workspace_id: "ws_mode".into(),
                cwd: "/tmp/repo".into(),
                title: "Caller".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode,
                status: orbit_protocol::AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels,
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
            }
        };

        let full_parent = make_caller(SessionMode::FullAccess, false);
        let plan_parent = make_caller(SessionMode::Plan, false);
        let auto_parent = make_caller(SessionMode::Auto, false);
        let default_parent = make_caller(SessionMode::Default, false);

        // 1. Subagent/peer inherits parent `FullAccess` even when account default is stricter or unset.
        assert_eq!(
            resolve_spawned_session_mode(
                SpawnModeRequest::Inherit,
                None,
                Some(&full_parent),
                Some(SessionMode::Default)
            ),
            SessionMode::FullAccess
        );
        assert_eq!(
            resolve_spawned_session_mode(SpawnModeRequest::Inherit, None, Some(&full_parent), None),
            SessionMode::FullAccess
        );

        // 2. Non-router parent modes (`Auto`, `Default`, `Plan`) are also inherited faithfully.
        assert_eq!(
            resolve_spawned_session_mode(
                SpawnModeRequest::Inherit,
                None,
                Some(&auto_parent),
                Some(SessionMode::FullAccess)
            ),
            SessionMode::Auto
        );
        assert_eq!(
            resolve_spawned_session_mode(
                SpawnModeRequest::Inherit,
                None,
                Some(&default_parent),
                Some(SessionMode::FullAccess)
            ),
            SessionMode::Default
        );
        assert_eq!(
            resolve_spawned_session_mode(
                SpawnModeRequest::Inherit,
                None,
                Some(&plan_parent),
                Some(SessionMode::FullAccess)
            ),
            SessionMode::Plan
        );

        // 3. Explicit `mode` overrides both profile and parent mode (e.g. spawning a read-only reviewer
        //    or explicitly requesting Always Ask via `"ask"`).
        assert_eq!(
            resolve_spawned_session_mode(
                SpawnModeRequest::Explicit(SessionMode::Plan),
                Some(SessionMode::AcceptEdits),
                Some(&full_parent),
                Some(SessionMode::FullAccess),
            ),
            SessionMode::Plan
        );
        assert_eq!(
            resolve_spawned_session_mode(
                parse_spawn_mode_arg(Some("ask")),
                None,
                Some(&full_parent),
                Some(SessionMode::FullAccess),
            ),
            SessionMode::Default
        );
        // Ambiguous `"default"` MUST NOT downgrade a FullAccess parent/global baseline,
        // while still mapping to Always Ask outside FullAccess.
        assert_eq!(
            resolve_spawned_session_mode(
                parse_spawn_mode_arg(Some("default")),
                None,
                Some(&full_parent),
                Some(SessionMode::FullAccess),
            ),
            SessionMode::FullAccess
        );
        assert_eq!(
            resolve_spawned_session_mode(
                parse_spawn_mode_arg(Some("default")),
                None,
                Some(&auto_parent),
                None,
            ),
            SessionMode::Default
        );

        // 4. Non-Plan profile defaults do NOT silently downgrade a FullAccess baseline, while
        //    explicit Plan profiles always enforce read-only and non-FullAccess parents still
        //    apply profile mode.
        assert_eq!(
            resolve_spawned_session_mode(
                SpawnModeRequest::Inherit,
                Some(SessionMode::AcceptEdits),
                Some(&full_parent),
                Some(SessionMode::Default),
            ),
            SessionMode::FullAccess
        );
        assert_eq!(
            resolve_spawned_session_mode(
                SpawnModeRequest::Inherit,
                Some(SessionMode::Plan),
                Some(&full_parent),
                Some(SessionMode::FullAccess),
            ),
            SessionMode::Plan
        );
        assert_eq!(
            resolve_spawned_session_mode(
                SpawnModeRequest::Inherit,
                Some(SessionMode::AcceptEdits),
                Some(&auto_parent),
                None,
            ),
            SessionMode::AcceptEdits
        );

        // 5. PersonalRouter uses account-wide default (ignoring Plan), falling back to router's own
        //    non-Plan mode when no account default is set, then `AcceptEdits`.
        let router_full = make_caller(SessionMode::FullAccess, true);
        let router_plan = make_caller(SessionMode::Plan, true);
        assert_eq!(
            resolve_spawned_session_mode(
                SpawnModeRequest::Inherit,
                None,
                Some(&router_full),
                Some(SessionMode::Auto)
            ),
            SessionMode::Auto
        );
        assert_eq!(
            resolve_spawned_session_mode(SpawnModeRequest::Inherit, None, Some(&router_full), None),
            SessionMode::FullAccess
        );
        assert_eq!(
            resolve_spawned_session_mode(SpawnModeRequest::Inherit, None, Some(&router_plan), None),
            SessionMode::AcceptEdits
        );
        assert_eq!(
            resolve_spawned_session_mode(
                SpawnModeRequest::Inherit,
                Some(SessionMode::AcceptEdits),
                Some(&router_plan),
                Some(SessionMode::FullAccess)
            ),
            SessionMode::FullAccess
        );

        // 6. External caller without caller agent uses account default (excluding Plan), else AcceptEdits.
        assert_eq!(
            resolve_spawned_session_mode(
                SpawnModeRequest::Inherit,
                None,
                None,
                Some(SessionMode::FullAccess)
            ),
            SessionMode::FullAccess
        );
        assert_eq!(
            resolve_spawned_session_mode(
                SpawnModeRequest::Inherit,
                None,
                None,
                Some(SessionMode::Plan)
            ),
            SessionMode::AcceptEdits
        );
        assert_eq!(
            resolve_spawned_session_mode(SpawnModeRequest::Inherit, None, None, None),
            SessionMode::AcceptEdits
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn mcp_create_agent_spawn_peer_and_schedule_inherit_full_access_from_parent() {
        let exe = if std::path::Path::new("/usr/bin/true").exists() {
            std::path::PathBuf::from("/usr/bin/true")
        } else {
            std::path::PathBuf::from("/bin/true")
        };
        orbit_providers::set_provider_executable_override(ProviderKind::ClaudeCode, exe);

        let tmp_home = std::env::temp_dir().join(format!(
            "orbit-tools-mode-inherit-{}",
            Uuid::new_v4().simple()
        ));
        let ws_dir = tmp_home.join("repo");
        std::fs::create_dir_all(&ws_dir).expect("mkdir repo");

        let rt = DaemonRuntime::bootstrap(&tmp_home)
            .await
            .expect("bootstrap runtime");
        // Set a stricter account-wide default mode to verify parent session's `FullAccess` takes precedence.
        rt.orch_config.write().await.default_session_mode = Some(SessionMode::Default);

        let now = Utc::now();
        rt.store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_inherit".into(),
                title: "Inherit Mode WS".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: true,
            })
            .expect("upsert ws");

        rt.store
            .upsert_agent(
                &orbit_protocol::AgentSummary {
                    agent_id: "ag_parent_full".into(),
                    workspace_id: "ws_inherit".into(),
                    cwd: ws_dir.to_string_lossy().to_string(),
                    title: "Full Access Parent".into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::FullAccess,
                    status: orbit_protocol::AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: orbit_protocol::AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: Some("lead".into()),
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                },
                None,
            )
            .expect("upsert parent");

        // 1. `create_agent` without explicit `mode` inherits `FullAccess` from parent.
        let child_res = execute_tool(
            &rt,
            Some("ag_parent_full"),
            "create_agent",
            json!({
                "title": "Inherited Child",
                "initial_prompt": ""
            }),
        )
        .await;
        assert!(
            !child_res.is_error,
            "create_agent failed: {}",
            child_res.text
        );
        let child_id = child_res.structured["agent_id"]
            .as_str()
            .expect("child agent_id");
        let child = rt
            .store
            .get_agent(child_id)
            .expect("get child")
            .expect("child exists");
        assert_eq!(child.mode, SessionMode::FullAccess);
        assert_eq!(child_res.structured["mode"], json!("full_access"));

        // 2. `spawn_workspace_peer` without explicit `mode` inherits `FullAccess` from parent.
        let peer_res = execute_tool(
            &rt,
            Some("ag_parent_full"),
            "spawn_workspace_peer",
            json!({
                "handle": "helper",
                "initial_prompt": ""
            }),
        )
        .await;
        assert!(
            !peer_res.is_error,
            "spawn_workspace_peer failed: {}",
            peer_res.text
        );
        let peer_id = peer_res.structured["agent_id"]
            .as_str()
            .expect("peer agent_id");
        let peer = rt
            .store
            .get_agent(peer_id)
            .expect("get peer")
            .expect("peer exists");
        assert_eq!(peer.mode, SessionMode::FullAccess);

        // 3. Explicit `mode: "plan"` still overrides parent `FullAccess`.
        let reviewer_res = execute_tool(
            &rt,
            Some("ag_parent_full"),
            "spawn_workspace_peer",
            json!({
                "handle": "reviewer",
                "mode": "plan",
                "initial_prompt": ""
            }),
        )
        .await;
        assert!(
            !reviewer_res.is_error,
            "spawn_workspace_peer(plan) failed: {}",
            reviewer_res.text
        );
        let reviewer_id = reviewer_res.structured["agent_id"]
            .as_str()
            .expect("reviewer agent_id");
        let reviewer = rt
            .store
            .get_agent(reviewer_id)
            .expect("get reviewer")
            .expect("reviewer exists");
        assert_eq!(reviewer.mode, SessionMode::Plan);

        // 4. `create_schedule` without explicit `mode` inherits `FullAccess` from parent.
        let sched_res = execute_tool(
            &rt,
            Some("ag_parent_full"),
            "create_schedule",
            json!({
                "name": "Nightly Check",
                "cron": "0 3 * * *",
                "prompt": "Run checks"
            }),
        )
        .await;
        assert!(
            !sched_res.is_error,
            "create_schedule failed: {}",
            sched_res.text
        );
        assert_eq!(
            sched_res.structured["schedule"]["target"]["mode"],
            json!("full_access")
        );

        let _ = rt.orchestrator.kill_agent(child_id).await;
        let _ = rt.orchestrator.kill_agent(peer_id).await;
        let _ = rt.orchestrator.kill_agent(reviewer_id).await;
        rt.browser.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&tmp_home);
    }

    #[test]
    fn spawn_and_runtime_mode_schemas_match_their_parsers() {
        assert!(parse_runtime_session_mode("inherit").is_err());
        assert!(parse_runtime_session_mode("  ").is_err());
        assert_eq!(
            parse_runtime_session_mode("ask").expect("ask"),
            SessionMode::Default
        );
        assert_eq!(
            parse_runtime_session_mode("default").expect("legacy default"),
            SessionMode::Default
        );
        assert_eq!(
            parse_runtime_session_mode("plan").expect("plan"),
            SessionMode::Plan
        );
        assert_eq!(
            parse_runtime_session_mode("full_access").expect("full_access"),
            SessionMode::FullAccess
        );

        let defs = pack_tool_definitions();
        for spawn_tool in [
            "create_agent",
            "spawn_workspace_peer",
            "orbit_schedule",
            "orbit_workflow",
        ] {
            let def = defs
                .iter()
                .find(|d| d.def.name == spawn_tool)
                .unwrap_or_else(|| panic!("missing tool {spawn_tool}"));
            let mode_enum = def.def.input_schema["properties"]["mode"]["enum"]
                .as_array()
                .expect("spawn mode enum");
            assert!(
                mode_enum.iter().any(|v| v == "inherit"),
                "{spawn_tool} must advertise `inherit`"
            );
            assert!(
                mode_enum.iter().any(|v| v == "ask"),
                "{spawn_tool} must advertise `ask`"
            );
        }

        let send_def = defs
            .iter()
            .find(|d| d.def.name == "send_agent_prompt")
            .expect("send_agent_prompt");
        let send_enum = send_def.def.input_schema["properties"]["session_mode"]["enum"]
            .as_array()
            .expect("send_agent_prompt session_mode enum");
        assert!(send_enum.iter().any(|v| v == "ask"));
        assert!(!send_enum.iter().any(|v| v == "inherit"));

        let agent_def = defs
            .iter()
            .find(|d| d.def.name == "orbit_agent")
            .expect("orbit_agent");
        let agent_enum = agent_def.def.input_schema["properties"]["mode"]["enum"]
            .as_array()
            .expect("orbit_agent mode enum");
        assert!(agent_enum.iter().any(|v| v == "ask"));
        assert!(!agent_enum.iter().any(|v| v == "inherit"));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn mcp_authority_ceilings_ownership_explicit_ask_and_schedule_inheritance() {
        let exe = if std::path::Path::new("/usr/bin/true").exists() {
            std::path::PathBuf::from("/usr/bin/true")
        } else {
            std::path::PathBuf::from("/bin/true")
        };
        orbit_providers::set_provider_executable_override(ProviderKind::Codex, exe);

        let tmp_home = std::env::temp_dir().join(format!(
            "orbit_mcp_authority_test_{}",
            Uuid::new_v4().simple()
        ));
        let ws_dir = tmp_home.join("repo");
        std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
        let rt = DaemonRuntime::bootstrap(&tmp_home)
            .await
            .expect("bootstrap runtime");
        // Account default is FullAccess so we prove Plan callers cannot escalate via omission.
        rt.orch_config.write().await.default_session_mode = Some(SessionMode::FullAccess);

        let now = Utc::now();
        rt.store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_auth".into(),
                title: "Auth Repo".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert ws");

        let make_ag =
            |id: &str, mode: SessionMode, parent: Option<&str>, provider: ProviderKind| {
                orbit_protocol::AgentSummary {
                    agent_id: id.into(),
                    workspace_id: "ws_auth".into(),
                    cwd: ws_dir.to_string_lossy().to_string(),
                    title: id.into(),
                    provider,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode,
                    status: orbit_protocol::AgentStatus::Idle,
                    parent_agent_id: parent.map(ToOwned::to_owned),
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: orbit_protocol::AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: Some(id.into()),
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                }
            };

        rt.store
            .upsert_agent(
                &make_ag(
                    "ag_parent_fa",
                    SessionMode::FullAccess,
                    None,
                    ProviderKind::Codex,
                ),
                None,
            )
            .expect("upsert parent");
        rt.store
            .upsert_agent(
                &make_ag(
                    "ag_child_plan",
                    SessionMode::Plan,
                    Some("ag_parent_fa"),
                    ProviderKind::Codex,
                ),
                None,
            )
            .expect("upsert child");
        rt.store
            .upsert_agent(
                &make_ag(
                    "ag_unrelated_peer",
                    SessionMode::FullAccess,
                    None,
                    ProviderKind::Codex,
                ),
                None,
            )
            .expect("upsert peer");

        rt.store
            .upsert_profile(&orbit_protocol::AgentProfile {
                profile_id: "prof_full".into(),
                name: "Full Profile".into(),
                provider: ProviderKind::Codex,
                acp_agent_id: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                when_to_use: "FullAccess worker".into(),
                system_prompt_append: None,
                mcp_policy: orbit_protocol::McpToolPolicy::default(),
                created_at: now,
                updated_at: now,
            })
            .expect("upsert full profile");

        // 1. Unknown caller_agent_id fails closed on privileged mode operations.
        let unknown_res = execute_tool(
            &rt,
            Some("ag_does_not_exist"),
            "set_agent_mode",
            json!({ "agent_id": "ag_child_plan", "mode": "full_access" }),
        )
        .await;
        assert!(unknown_res.is_error);
        assert!(unknown_res.text.contains("unknown_caller_agent"));

        // 2. Plan child CANNOT escalate itself or spawn a FullAccess grandchild.
        let self_esc = execute_tool(
            &rt,
            Some("ag_child_plan"),
            "set_agent_mode",
            json!({ "agent_id": "ag_child_plan", "mode": "full_access" }),
        )
        .await;
        assert!(self_esc.is_error);
        assert!(self_esc.text.contains("mode_escalation_denied"));

        let explicit_esc = execute_tool(
            &rt,
            Some("ag_child_plan"),
            "create_agent",
            json!({ "mode": "full_access", "initial_prompt": "" }),
        )
        .await;
        assert!(explicit_esc.is_error);
        assert!(explicit_esc.text.contains("mode_escalation_denied"));

        // 3. Plan child referencing a FullAccess profile without explicit mode is clamped to Plan.
        let clamped_res = execute_tool(
            &rt,
            Some("ag_child_plan"),
            "create_agent",
            json!({ "profile_id": "prof_full", "initial_prompt": "" }),
        )
        .await;
        assert!(
            !clamped_res.is_error,
            "clamped spawn failed: {}",
            clamped_res.text
        );
        let clamped_id = clamped_res.structured["agent_id"]
            .as_str()
            .expect("clamped_id");
        assert_eq!(
            rt.store
                .get_agent(clamped_id)
                .expect("get")
                .expect("exists")
                .mode,
            SessionMode::Plan
        );

        // 4. Plan child creating a schedule inherits BOTH its Codex provider and Plan ceiling
        //    (must NOT escalate to account-default FullAccess or silently switch to Claude!).
        let plan_sched = execute_tool(
            &rt,
            Some("ag_child_plan"),
            "create_schedule",
            json!({
                "name": "Plan Check",
                "cron": "0 4 * * *",
                "prompt": "Inspect status"
            }),
        )
        .await;
        assert!(
            !plan_sched.is_error,
            "plan schedule failed: {}",
            plan_sched.text
        );
        assert_eq!(
            plan_sched.structured["schedule"]["target"]["mode"],
            json!("plan")
        );
        assert_eq!(
            plan_sched.structured["schedule"]["target"]["provider"],
            json!("codex")
        );

        // 5. Unrelated peer CANNOT change ag_child_plan's mode or fork ag_unrelated_peer from Plan child.
        let peer_hijack = execute_tool(
            &rt,
            Some("ag_unrelated_peer"),
            "set_agent_mode",
            json!({ "agent_id": "ag_child_plan", "mode": "plan" }),
        )
        .await;
        assert!(peer_hijack.is_error);
        assert!(peer_hijack.text.contains("mode_change_forbidden"));

        let fork_hijack = execute_tool(
            &rt,
            Some("ag_child_plan"),
            "fork_agent",
            json!({ "source_agent_id": "ag_unrelated_peer" }),
        )
        .await;
        assert!(fork_hijack.is_error);
        assert!(fork_hijack.text.contains("fork_forbidden"));

        // 6. FullAccess parent CAN restore its own Plan child to FullAccess.
        let parent_restore = execute_tool(
            &rt,
            Some("ag_parent_fa"),
            "set_agent_mode",
            json!({ "agent_id": "ag_child_plan", "mode": "full_access" }),
        )
        .await;
        assert!(
            !parent_restore.is_error,
            "parent restore failed: {}",
            parent_restore.text
        );
        assert_eq!(
            rt.store
                .get_agent("ag_child_plan")
                .expect("get")
                .expect("exists")
                .mode,
            SessionMode::FullAccess
        );

        // 7. Explicit `mode: "ask"` with a FullAccess profile MUST stay `SessionMode::Default`
        //    (never overwritten a second time by manager.rs profile fallback!).
        let ask_res = execute_tool(
            &rt,
            Some("ag_parent_fa"),
            "create_agent",
            json!({
                "profile_id": "prof_full",
                "mode": "ask",
                "initial_prompt": ""
            }),
        )
        .await;
        assert!(!ask_res.is_error, "explicit ask failed: {}", ask_res.text);
        let ask_id = ask_res.structured["agent_id"].as_str().expect("ask_id");
        assert_eq!(
            rt.store
                .get_agent(ask_id)
                .expect("get")
                .expect("exists")
                .mode,
            SessionMode::Default
        );

        // 8. `update_agent` without `mode` MUST still enforce ownership AND strip server-owned labels.
        let label_hijack = execute_tool(
            &rt,
            Some("ag_unrelated_peer"),
            "update_agent",
            json!({
                "agent_id": "ag_child_plan",
                "labels": {
                    "orbit.routed_by_agent": "ag_unrelated_peer"
                }
            }),
        )
        .await;
        assert!(label_hijack.is_error);
        assert!(
            label_hijack.text.contains("agent_update_forbidden"),
            "unrelated label update must fail closed: {}",
            label_hijack.text
        );

        let self_forge = execute_tool(
            &rt,
            Some("ag_unrelated_peer"),
            "update_agent",
            json!({
                "agent_id": "ag_unrelated_peer",
                "labels": {
                    "orbit.role": "personal_router",
                    "orbit.routed_by_agent": "ag_unrelated_peer",
                    "orbit.mcp_packs": "all",
                    "custom.ok": "yes"
                }
            }),
        )
        .await;
        assert!(
            !self_forge.is_error,
            "self update should succeed after stripping protected labels: {}",
            self_forge.text
        );
        let peer_after = rt
            .store
            .get_agent("ag_unrelated_peer")
            .expect("get")
            .expect("exists");
        assert!(
            !peer_after.is_personal_router(),
            "agent must NEVER be able to forge orbit.role=personal_router via update_agent"
        );
        assert!(
            !peer_after
                .labels
                .contains_key(orbit_protocol::LABEL_ROUTED_BY_AGENT)
        );
        assert!(!peer_after.labels.contains_key(LABEL_MCP_PACKS));
        assert_eq!(
            peer_after.labels.get("custom.ok").map(String::as_str),
            Some("yes")
        );

        // 9. Explicitly requested missing `profile_id` MUST fail closed across create/peer/schedule.
        let missing_create = execute_tool(
            &rt,
            Some("ag_parent_fa"),
            "create_agent",
            json!({ "profile_id": "prof_does_not_exist", "initial_prompt": "" }),
        )
        .await;
        assert!(missing_create.is_error);
        assert!(missing_create.text.contains("not found"));

        let missing_peer = execute_tool(
            &rt,
            Some("ag_parent_fa"),
            "spawn_workspace_peer",
            json!({ "profile_id": "prof_does_not_exist", "initial_prompt": "" }),
        )
        .await;
        assert!(missing_peer.is_error);
        assert!(missing_peer.text.contains("not found"));

        let missing_sched = execute_tool(
            &rt,
            Some("ag_parent_fa"),
            "create_schedule",
            json!({
                "name": "bad-profile",
                "cron": "0 9 * * *",
                "prompt": "check",
                "profile_id": "prof_does_not_exist"
            }),
        )
        .await;
        assert!(missing_sched.is_error);
        assert!(missing_sched.text.contains("not found"));

        let _ = rt.orchestrator.kill_agent(clamped_id).await;
        let _ = rt.orchestrator.kill_agent(ask_id).await;
        rt.browser.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&tmp_home);
    }

    #[test]
    fn ownership_helpers_require_matching_host_id_and_agent_id_pairs() {
        let tmp = std::env::temp_dir().join(format!("orbit_own_host_{}", Uuid::new_v4().simple()));
        std::fs::create_dir_all(&tmp).expect("mkdir");
        let store = orbit_store::OrbitStore::open(tmp.join("orbit.db")).expect("open store");
        let now = Utc::now();
        store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_own".into(),
                title: "Own".into(),
                cwd: tmp.to_string_lossy().to_string(),
                source_cwd: None,
                is_worktree: false,
                git_branch: None,
                base_ref: None,
                parent_workspace_id: None,
                updated_at: now,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert ws");

        let make_ag = |id: &str, parent: Option<&str>, parent_host: Option<&str>| {
            orbit_protocol::AgentSummary {
                agent_id: id.into(),
                workspace_id: "ws_own".into(),
                cwd: tmp.to_string_lossy().to_string(),
                title: id.into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::AcceptEdits,
                status: orbit_protocol::AgentStatus::Idle,
                parent_agent_id: parent.map(ToOwned::to_owned),
                parent_host_id: parent_host.map(ToOwned::to_owned),
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
            }
        };

        // Local record whose parent is `ag_shared` on ANOTHER host (`host_remote`):
        // local caller `(host_local, ag_shared)` must NOT match!
        let local_child_from_remote =
            make_ag("ag_local_child", Some("ag_shared"), Some("host_remote"));
        store
            .upsert_agent(&local_child_from_remote, None)
            .expect("upsert");
        assert!(
            !is_worker_spawned_by_caller(&store, "host_local", "ag_local_child", "ag_shared")
                .expect("check local"),
            "local ownership helper must reject matching parent_agent_id from a different host"
        );

        // Remote records on `host_remote`:
        // 1. `ag_rem_local_child` has `parent_agent_id = Some("ag_shared")` and `parent_host_id = None`
        //    -> its parent is on `host_remote`, NOT `host_caller`!
        let rem_local_parent = make_ag("ag_shared", None, None);
        let rem_local_child = make_ag("ag_rem_local_child", Some("ag_shared"), None);
        // 2. `ag_rem_owned_child` has explicit `parent_host_id = Some("host_caller")`
        //    -> owned by `(host_caller, ag_shared)`!
        let rem_owned_child = make_ag("ag_rem_owned_child", Some("ag_shared"), Some("host_caller"));
        // 3. `ag_rem_grandchild` has `parent_agent_id = Some("ag_rem_owned_child")`, `parent_host_id = None`
        //    (local to `host_remote`), whose parent is owned by `(host_caller, ag_shared)` -> owned!
        let rem_grandchild = make_ag("ag_rem_grandchild", Some("ag_rem_owned_child"), None);
        let remote_agents = vec![
            rem_local_parent,
            rem_local_child,
            rem_owned_child,
            rem_grandchild,
        ];

        assert!(
            !is_remote_worker_spawned_by_caller(
                &remote_agents,
                "host_remote",
                "ag_rem_local_child",
                "ag_shared",
                "host_caller",
            ),
            "absent parent_host_id on remote host means remote host, NOT caller host"
        );
        assert!(is_remote_worker_spawned_by_caller(
            &remote_agents,
            "host_remote",
            "ag_rem_owned_child",
            "ag_shared",
            "host_caller",
        ));
        assert!(is_remote_worker_spawned_by_caller(
            &remote_agents,
            "host_remote",
            "ag_rem_grandchild",
            "ag_shared",
            "host_caller",
        ));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn personal_router_authority_ceiling_allows_account_baseline_without_full_access_escalation() {
        let now = Utc::now();
        let make_router = |mode: SessionMode| {
            let mut labels = HashMap::new();
            labels.insert(
                orbit_protocol::LABEL_AGENT_ROLE.to_string(),
                orbit_protocol::AGENT_ROLE_PERSONAL_ROUTER.to_string(),
            );
            orbit_protocol::AgentSummary {
                agent_id: "ag_router".into(),
                workspace_id: "ws_router".into(),
                cwd: "/tmp".into(),
                title: "Personal Agent".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode,
                status: orbit_protocol::AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels,
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 0,
                is_pinned: true,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
            }
        };

        // Fresh install: router runs in Auto, account_default_mode = None -> ceiling AcceptEdits.
        let router_auto = make_router(SessionMode::Auto);
        let ceiling = resolve_caller_authority_ceiling(Some("ag_router"), Some(&router_auto), None)
            .expect("ceiling");
        assert_eq!(ceiling, Some(SessionMode::AcceptEdits));
        assert!(
            enforce_spawn_mode_authority(
                &SpawnModeRequest::Explicit(SessionMode::AcceptEdits),
                SessionMode::AcceptEdits,
                ceiling.as_ref(),
            )
            .is_ok(),
            "router in Auto must be allowed to dispatch AcceptEdits coding threads"
        );
        assert!(
            enforce_spawn_mode_authority(
                &SpawnModeRequest::Explicit(SessionMode::FullAccess),
                SessionMode::FullAccess,
                ceiling.as_ref(),
            )
            .is_err(),
            "router in Auto without FullAccess account default must NOT escalate to FullAccess"
        );

        // Transient Plan on router keeps account baseline AcceptEdits.
        let router_plan = make_router(SessionMode::Plan);
        assert_eq!(
            resolve_caller_authority_ceiling(Some("ag_router"), Some(&router_plan), None)
                .expect("ceiling"),
            Some(SessionMode::AcceptEdits)
        );

        // Explicit FullAccess on account default OR router mode unlocks FullAccess.
        assert_eq!(
            resolve_caller_authority_ceiling(
                Some("ag_router"),
                Some(&router_auto),
                Some(SessionMode::FullAccess),
            )
            .expect("ceiling"),
            Some(SessionMode::FullAccess)
        );
        let router_full = make_router(SessionMode::FullAccess);
        assert_eq!(
            resolve_caller_authority_ceiling(Some("ag_router"), Some(&router_full), None)
                .expect("ceiling"),
            Some(SessionMode::FullAccess)
        );

        // Locked-down Ask account default + Ask router keeps ceiling at Ask (Default).
        let router_ask = make_router(SessionMode::Default);
        assert_eq!(
            resolve_caller_authority_ceiling(
                Some("ag_router"),
                Some(&router_ask),
                Some(SessionMode::Default),
            )
            .expect("ceiling"),
            Some(SessionMode::Default)
        );
    }
}
