//! MCP tool catalog registry, LazyLock schema cache, pack resolution, and `orbit_tool_search`.

use std::sync::LazyLock;

use orbit_protocol::{McpToolPack, McpToolPolicy};
use serde_json::{Value, json};

use super::{LABEL_MCP_PACKS, PackToolDefinition, ToolDefinition, opt_str};
use crate::DaemonRuntime;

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

static PACK_TOOL_DEFINITIONS: LazyLock<Vec<PackToolDefinition>> =
    LazyLock::new(build_pack_tool_definitions);

static PLUGIN_TOOL_DEFINITION: LazyLock<PackToolDefinition> =
    LazyLock::new(build_plugin_tool_definition);

static ROUTER_TOOL_DEFINITIONS: LazyLock<Vec<PackToolDefinition>> =
    LazyLock::new(build_router_tool_definitions);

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
        .iter()
        .filter(|entry| {
            allowed_packs.contains(&entry.pack)
                && !policy.disabled_tools.iter().any(|d| d == entry.def.name)
        })
        .map(|entry| entry.def.clone())
        .collect()
}

#[cfg(test)]
pub(super) fn plugin_tool_definition() -> &'static PackToolDefinition {
    &PLUGIN_TOOL_DEFINITION
}

fn build_plugin_tool_definition() -> PackToolDefinition {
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

fn build_router_tool_definitions() -> Vec<PackToolDefinition> {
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
    let router_slice: &[PackToolDefinition] = if is_router_or_external {
        &ROUTER_TOOL_DEFINITIONS
    } else {
        &[]
    };
    let plugin_slice: &[PackToolDefinition] = if runtime.plugins.has_ops() {
        std::slice::from_ref(&*PLUGIN_TOOL_DEFINITION)
    } else {
        &[]
    };
    pack_tool_definitions()
        .iter()
        .chain(router_slice.iter())
        .chain(plugin_slice.iter())
        .filter(|entry| {
            packs.contains(&entry.pack)
                && !policy.disabled_tools.iter().any(|d| d == entry.def.name)
        })
        .map(|entry| entry.def.clone())
        .collect()
}

pub(super) fn tool_pack_for_canonical_name(canonical_name: &str) -> McpToolPack {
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

pub(super) fn resolve_composite_dispatch(name: &str, args: &Value) -> anyhow::Result<&'static str> {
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

/// Search deferred capability-pack tools on demand (aligned with Claude Code `ToolSearch` and
/// Codex `tool_search`).
///
/// Query grammar:
/// - `select:orbit_goal,orbit_browser` — exact selection by tool name or pack slug
/// - `+browser screenshot` — `+term` required terms, ranked by remaining keywords
/// - `dag workflow` — keyword search across tool name, pack, description, and action enums
/// - empty / omitted — lists all available deferred tools for this caller (up to `max_results`)
pub(super) fn search_deferred_tools(
    policy: &McpToolPolicy,
    is_subagent: bool,
    raw_query: &str,
    max_results: usize,
    has_browser_binary_override: Option<bool>,
) -> Value {
    let trimmed = raw_query.trim();
    let lower_query = trimmed.to_ascii_lowercase();

    let mut available: Vec<&'static PackToolDefinition> = pack_tool_definitions()
        .iter()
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
    let to_entry_json = |entry: &&PackToolDefinition| {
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

    let mut scored: Vec<(usize, u32, &&PackToolDefinition)> = Vec::new();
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

pub(super) fn pack_tool_definitions() -> &'static [PackToolDefinition] {
    &PACK_TOOL_DEFINITIONS
}

fn build_pack_tool_definitions() -> Vec<PackToolDefinition> {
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
