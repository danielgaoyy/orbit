//! MCP tool catalog registry, LazyLock schema cache, pack resolution, and `orbit_tool_search`.

use std::sync::LazyLock;

use orbit_protocol::{McpToolPack, McpToolPolicy};
use serde_json::{Map, Value, json};

use super::{LABEL_MCP_PACKS, PackToolDefinition, ToolDefinition, opt_str, parse_json_object_arg};
use crate::DaemonRuntime;

/// Default startup MCP capability packs locked for a newly launched agent session.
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
    caller_agent_id
        .and_then(|cid| runtime.store.get_agent(cid).ok().flatten())
        .and_then(|a| a.profile_id)
        .and_then(|pid| runtime.store.get_profile(&pid).ok().flatten())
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
        runtime
            .store
            .get_agent(cid)
            .ok()
            .flatten()
            .and_then(|a| a.labels.get(LABEL_MCP_PACKS).cloned())
            .map(|raw| parse_mcp_packs_label(&raw))
            .unwrap_or_else(|| vec![McpToolPack::Core])
    } else {
        McpToolPack::ALL.to_vec()
    };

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
    let allowed: Vec<McpToolPack> = policy
        .enabled_packs
        .as_deref()
        .unwrap_or(&McpToolPack::ALL)
        .iter()
        .copied()
        .filter(|p| !policy.disabled_packs.contains(p))
        .collect();
    pack_tool_definitions()
        .iter()
        .filter(|e| {
            allowed.contains(&e.pack) && !policy.disabled_tools.iter().any(|d| d == e.def.name)
        })
        .map(|e| e.def.clone())
        .collect()
}

#[cfg(test)]
pub(super) fn plugin_tool_definition() -> &'static PackToolDefinition {
    &PLUGIN_TOOL_DEFINITION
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
    let is_router = caller_agent_id.is_none_or(|cid| {
        runtime
            .store
            .get_agent(cid)
            .ok()
            .flatten()
            .is_some_and(|a| a.is_personal_router())
    });
    let router_slice: &[PackToolDefinition] = if is_router {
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
        .filter(|e| {
            packs.contains(&e.pack) && !policy.disabled_tools.iter().any(|d| d == e.def.name)
        })
        .map(|e| e.def.clone())
        .collect()
}

const DEFERRED_PACK_TOOLS: &[(McpToolPack, &[&str])] = &[
    (
        McpToolPack::Browser,
        &[
            "browser_open",
            "browser_snapshot",
            "browser_screenshot",
            "browser_click",
            "browser_type",
            "browser_scroll",
            "browser_press_key",
            "browser_select_option",
            "browser_upload_file",
            "browser_pick_element",
            "browser_close",
            "orbit_browser",
        ],
    ),
    (
        McpToolPack::Schedules,
        &[
            "create_schedule",
            "list_schedules",
            "inspect_schedule",
            "pause_schedule",
            "resume_schedule",
            "update_schedule",
            "schedule_logs",
            "run_schedule_once",
            "delete_schedule",
            "create_heartbeat",
            "delete_heartbeat",
            "orbit_schedule",
        ],
    ),
    (
        McpToolPack::Workflows,
        &[
            "run_batch_fanout",
            "run_dag_workflow",
            "run_best_of_n",
            "get_workflow_status",
            "cancel_workflow",
            "orbit_workflow",
        ],
    ),
    (
        McpToolPack::Goals,
        &[
            "start_goal",
            "get_goal",
            "update_goal_progress",
            "pause_goal",
            "complete_goal",
            "start_monitor",
            "stop_monitor",
            "orbit_goal",
        ],
    ),
    (
        McpToolPack::Terminals,
        &[
            "list_terminals",
            "create_terminal",
            "capture_terminal",
            "send_terminal_keys",
            "kill_terminal",
            "orbit_terminal",
        ],
    ),
    (
        McpToolPack::Artifacts,
        &[
            "publish_artifact",
            "list_artifacts",
            "read_artifact",
            "delete_artifact",
            "orbit_artifact",
        ],
    ),
    (
        McpToolPack::Lsp,
        &[
            "lsp_diagnostics",
            "lsp_symbols",
            "lsp_goto_definition",
            "orbit_lsp",
        ],
    ),
];

const READ_ONLY_CANONICAL_TOOLS: &[&str] = &[
    "workspace_peers",
    "read_peer_context",
    "workspace_board_read",
    "list_agents",
    "get_agent_status",
    "get_agent_activity",
    "list_workspaces",
    "list_workspace_scripts",
    "list_timers",
    "list_profiles",
    "list_providers",
    "list_models",
    "list_hosts",
    "list_pending_permissions",
    "list_projects",
    "inspect_project_context",
    "list_schedules",
    "inspect_schedule",
    "schedule_logs",
    "get_workflow_status",
    "get_goal",
    "list_terminals",
    "list_artifacts",
    "read_artifact",
    "lsp_diagnostics",
    "lsp_symbols",
    "lsp_goto_definition",
];

pub(super) fn tool_pack_for_canonical_name(canonical_name: &str) -> McpToolPack {
    DEFERRED_PACK_TOOLS
        .iter()
        .find_map(|(pack, names)| names.contains(&canonical_name).then_some(*pack))
        .unwrap_or(McpToolPack::Core)
}

macro_rules! dispatch_actions {
    ($name:expr, $req:expr; $( $tool:literal => { $( $pat:pat => $target:literal ),* $(,)? } ),* $(,)?) => {
        match $name {
            $( $tool => match $req()? {
                $( $pat => Ok($target), )*
                other => anyhow::bail!("unsupported `{}` action `{other}`", $tool),
            }, )*
            _ => Ok(""),
        }
    };
}

pub(super) fn resolve_composite_dispatch(name: &str, args: &Value) -> anyhow::Result<&'static str> {
    let action = args
        .get("action")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_ascii_lowercase());
    let req_action = || {
        action
            .as_deref()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| anyhow::anyhow!("missing required parameter `action` for `{name}`"))
    };
    match name {
        "workspace_peers" => Ok(if opt_str(args, "handle").is_some() {
            "read_peer_context"
        } else {
            "workspace_peers"
        }),
        "workspace_board" => match action.as_deref().unwrap_or_else(|| {
            if args.get("content").and_then(Value::as_str).is_some() {
                "update"
            } else {
                "read"
            }
        }) {
            "read" => Ok("workspace_board_read"),
            "update" | "write" => Ok("workspace_board_update"),
            other => anyhow::bail!("unsupported `workspace_board` action `{other}`"),
        },
        _ => dispatch_actions!(name, req_action;
            "orbit_agent" => {
                "list" => "list_agents", "status" => "get_agent_status", "activity" => "get_agent_activity",
                "wait" | "await" => "wait_agents", "fork" => "fork_agent", "update" => "update_agent",
                "set_mode" | "mode" => "set_agent_mode", "cancel" | "interrupt" => "cancel_agent",
                "archive" => "archive_agent", "harvest" | "reclaim" => "reclaim_conversation",
                "kill" | "delete" => "kill_agent", "move_workspace" | "move" => "move_agent_to_workspace",
            },
            "orbit_workspace" => {
                "create" => "create_workspace", "list" => "list_workspaces", "rename" => "rename_workspace",
                "update_goal" | "set_goal" => "update_workspace_goal", "reset_board" | "refresh_board" => "reset_workspace_board",
                "resolve_conflict" | "clear_conflict" | "dismiss_conflict" => "resolve_workspace_conflict",
                "archive" => "archive_workspace", "list_scripts" => "list_workspace_scripts",
                "start_script" => "start_workspace_script", "stop_script" => "stop_workspace_script",
            },
            "orbit_timer" => { "create" => "create_timer", "list" => "list_timers", "cancel" => "cancel_timer" },
            "orbit_control" => {
                "list_profiles" | "profiles" => "list_profiles", "list_providers" | "providers" => "list_providers",
                "list_models" | "models" => "list_models", "list_hosts" | "hosts" => "list_hosts",
                "list_pending_permissions" | "list_permissions" | "permissions" => "list_pending_permissions",
                "respond_permission" | "respond_to_permission" => "respond_to_permission",
                "recommend_permission" | "recommend_to_permission" => "recommend_permission",
                "list_projects" | "projects" => "list_projects", "inspect_project_context" | "project_context" => "inspect_project_context",
                "resolve_task_route" => "resolve_task_route", "get_task_routing_policy" => "get_task_routing_policy",
                "run_qa_verification" => "run_qa_verification",
            },
            "orbit_browser" => {
                "open" => "browser_open", "snapshot" => "browser_snapshot", "screenshot" => "browser_screenshot",
                "click" => "browser_click", "type" => "browser_type", "scroll" => "browser_scroll",
                "press_key" => "browser_press_key", "select_option" => "browser_select_option",
                "upload_file" => "browser_upload_file", "pick_element" => "browser_pick_element", "close" => "browser_close",
            },
            "orbit_schedule" => {
                "create" => "create_schedule", "list" => "list_schedules", "inspect" => "inspect_schedule",
                "update" => "update_schedule", "pause" => "pause_schedule", "resume" => "resume_schedule",
                "run_once" => "run_schedule_once", "logs" => "schedule_logs", "delete" => "delete_schedule",
                "create_heartbeat" | "heartbeat_add" => "create_heartbeat", "delete_heartbeat" | "heartbeat_delete" => "delete_heartbeat",
            },
            "orbit_workflow" => {
                "batch_fanout" | "batch" => "run_batch_fanout", "dag" => "run_dag_workflow",
                "best_of_n" => "run_best_of_n", "status" => "get_workflow_status", "cancel" => "cancel_workflow",
            },
            "orbit_goal" => {
                "start_goal" | "start" => "start_goal", "get_goal" | "get" | "status" => "get_goal",
                "update_goal" | "update_goal_progress" | "update" => "update_goal_progress",
                "pause_goal" | "pause" => "pause_goal", "complete_goal" | "complete" => "complete_goal",
                "start_monitor" => "start_monitor", "stop_monitor" => "stop_monitor",
            },
            "orbit_terminal" => {
                "list" => "list_terminals", "create" => "create_terminal", "capture" => "capture_terminal",
                "send_keys" | "keys" => "send_terminal_keys", "kill" => "kill_terminal",
            },
            "orbit_artifact" => {
                "publish" => "publish_artifact", "list" => "list_artifacts", "read" => "read_artifact", "delete" => "delete_artifact",
            },
            "orbit_lsp" => {
                "diagnostics" => "lsp_diagnostics", "symbols" => "lsp_symbols", "goto_definition" => "lsp_goto_definition",
            },
        ),
    }
}

fn strip_mcp_prefix(raw: &str) -> String {
    let lower = raw.trim().to_ascii_lowercase();
    lower
        .strip_prefix("mcp__orbit__")
        .or_else(|| lower.strip_prefix("orbit/"))
        .unwrap_or(&lower)
        .to_string()
}

/// Single source of truth determining whether an Orbit MCP tool call is strictly read-only.
pub fn is_read_only_mcp_invocation(tool_name: &str, args: &Value) -> bool {
    let bare = strip_mcp_prefix(tool_name);
    if bare == "orbit_tool_search" {
        let action = opt_str(args, "action").unwrap_or_default();
        if action.eq_ignore_ascii_case("search") {
            return true;
        }
        if action.eq_ignore_ascii_case("call") {
            let Some(target) = opt_str(args, "tool") else {
                return false;
            };
            let target_bare = strip_mcp_prefix(&target);
            if target_bare == "orbit_tool_search" {
                return false;
            }
            let Ok(target_args) = parse_json_object_arg(args, "arguments") else {
                return false;
            };
            return is_read_only_mcp_invocation_non_search(&target_bare, &target_args);
        }
        return false;
    }
    is_read_only_mcp_invocation_non_search(&bare, args)
}

fn is_read_only_mcp_invocation_non_search(bare: &str, args: &Value) -> bool {
    if bare == "orbit_memory" {
        return opt_str(args, "action").is_some_and(|a| a.eq_ignore_ascii_case("recall"));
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
    READ_ONLY_CANONICAL_TOOLS.contains(&resolved)
}

/// Search deferred capability-pack tools on demand.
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
        .filter(|e| {
            e.pack != McpToolPack::Core
                && !policy.disabled_packs.contains(&e.pack)
                && policy
                    .enabled_packs
                    .as_ref()
                    .is_none_or(|allowed| allowed.contains(&e.pack))
                && !policy.disabled_tools.iter().any(|d| d == e.def.name)
                && !(is_subagent && e.pack == McpToolPack::Workflows)
        })
        .collect();

    if available.iter().any(|e| e.pack == McpToolPack::Browser)
        && !has_browser_binary_override
            .unwrap_or_else(|| crate::browser::discover_chrome_binary().is_some())
    {
        available.retain(|e| e.pack != McpToolPack::Browser);
    }

    let total_available = available.len();
    let to_entry = |e: &&PackToolDefinition| json!({ "name": e.def.name, "pack": e.pack.slug(), "description": e.def.description, "inputSchema": e.def.input_schema });

    if trimmed.is_empty() {
        let limit = max_results.max(total_available.min(10));
        let tools: Vec<Value> = available.iter().take(limit).map(to_entry).collect();
        return json!({ "tools": tools, "total_available": total_available });
    }

    if lower_query.starts_with("select:") {
        let (mut matched, mut seen) = (Vec::new(), std::collections::HashSet::new());
        for tok in trimmed["select:".len()..]
            .split([',', ' ', '\t', '\n'])
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let tok_l = tok.to_ascii_lowercase();
            let resolved_pack = tool_pack_for_canonical_name(&tok_l);
            if let Some(entry) = available.iter().find(|e| {
                e.def.name.eq_ignore_ascii_case(&tok_l)
                    || e.pack.slug().eq_ignore_ascii_case(&tok_l)
                    || (resolved_pack != McpToolPack::Core && e.pack == resolved_pack)
            }) && seen.insert(entry.def.name)
            {
                matched.push(to_entry(entry));
            }
        }
        matched.truncate(max_results);
        return json!({ "tools": matched, "total_available": total_available });
    }

    let (mut req_terms, mut opt_terms) = (Vec::new(), Vec::new());
    for tok in lower_query.split_whitespace() {
        if let Some(req) = tok.strip_prefix('+') {
            if !req.is_empty() {
                req_terms.push(req);
            }
        } else if !tok.is_empty() {
            opt_terms.push(tok);
        }
    }

    let mut scored: Vec<(usize, u32, &&PackToolDefinition)> = Vec::new();
    for (idx, entry) in available.iter().enumerate() {
        let (name_l, pack_l, desc_l) = (
            entry.def.name.to_ascii_lowercase(),
            entry.pack.slug().to_ascii_lowercase(),
            entry.def.description.to_ascii_lowercase(),
        );
        let actions_l: Vec<String> = entry
            .def
            .input_schema
            .pointer("/properties/action/enum")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(Value::as_str)
                    .map(str::to_ascii_lowercase)
                    .collect()
            })
            .unwrap_or_default();
        let matches = |t: &str| {
            name_l.contains(t)
                || pack_l.contains(t)
                || desc_l.contains(t)
                || actions_l.iter().any(|a| a.contains(t))
        };
        if !req_terms.iter().all(|t| matches(t)) {
            continue;
        }
        let mut score = 0u32;
        for term in req_terms.iter().chain(opt_terms.iter()) {
            if name_l == *term || pack_l == *term {
                score += 12;
            } else if name_l.contains(term) || pack_l.contains(term) {
                score += 6;
            }
            if actions_l.iter().any(|a| a == term) {
                score += 8;
            } else if actions_l.iter().any(|a| a.contains(term)) {
                score += 4;
            }
            if desc_l.contains(term) {
                score += 2;
            }
        }
        if score > 0 || !req_terms.is_empty() {
            scored.push((idx, score, entry));
        }
    }
    scored.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let tools: Vec<Value> = scored
        .into_iter()
        .take(max_results)
        .map(|(_, _, e)| to_entry(e))
        .collect();
    json!({ "tools": tools, "total_available": total_available })
}

pub(super) fn pack_tool_definitions() -> &'static [PackToolDefinition] {
    &PACK_TOOL_DEFINITIONS
}

// ==================== COMPACT JSON SCHEMA BUILDERS ====================

fn build_obj_schema(
    typed: &[(&[&str], Value)],
    extra: Vec<(&str, Value)>,
    req: &[&str],
    strict: bool,
) -> Value {
    let mut p = Map::new();
    for (keys, schema) in typed {
        for k in *keys {
            p.insert((*k).into(), schema.clone());
        }
    }
    for (k, v) in extra {
        p.insert(k.into(), v);
    }
    let mut map = Map::new();
    map.insert("type".into(), json!("object"));
    map.insert("properties".into(), Value::Object(p));
    if !req.is_empty() {
        map.insert("required".into(), json!(req));
    }
    if strict {
        map.insert("additionalProperties".into(), json!(false));
    }
    Value::Object(map)
}

fn sd(d: &str) -> Value {
    json!({ "type": "string", "description": d })
}
fn bd(v: bool) -> Value {
    json!({ "type": "boolean", "default": v })
}
fn en(vals: &[&str]) -> Value {
    json!({ "type": "string", "enum": vals })
}
fn end(vals: &[&str], d: &str) -> Value {
    json!({ "type": "string", "enum": vals, "description": d })
}
fn endef(vals: &[&str], def: &str) -> Value {
    json!({ "type": "string", "enum": vals, "default": def })
}
fn p_effort() -> Value {
    en(&["off", "low", "medium", "high", "xhigh", "max", "ultra"])
}
fn p_spawn_mode() -> Value {
    end(
        &[
            "inherit",
            "plan",
            "ask",
            "auto",
            "accept_edits",
            "full_access",
        ],
        "Omit=inherit.",
    )
}
fn p_spawn_mode_sched() -> Value {
    end(
        &[
            "inherit",
            "plan",
            "ask",
            "auto",
            "accept_edits",
            "full_access",
        ],
        "Omit/'inherit' for caller/global mode.",
    )
}
fn p_runtime_mode() -> Value {
    end(
        &["plan", "ask", "auto", "accept_edits", "full_access"],
        "Omit=keep.",
    )
}
fn p_turn_behavior() -> Value {
    endef(&["queue", "steer", "interrupt"], "queue")
}

macro_rules! tool_def {
    ($pack:ident, $name:literal, $desc:literal, req: [$($req:literal),*], strict: $strict:expr
     $(, s: [$($s:literal),*] )? $(, b: [$($b:literal),*] )? $(, i: [$($i:literal),*] )?
     $(, n: [$($n:literal),*] )? $(, arr: [$($a:literal),*] )?
     $(, x: { $($k:literal : $v:expr),* $(,)? } )?
    ) => {
        PackToolDefinition {
            pack: McpToolPack::$pack,
            def: ToolDefinition {
                name: $name,
                description: $desc,
                input_schema: build_obj_schema(
                    &[
                        $( (&[$($s),*], json!({ "type": "string" })), )?
                        $( (&[$($b),*], json!({ "type": "boolean" })), )?
                        $( (&[$($i),*], json!({ "type": "integer" })), )?
                        $( (&[$($n),*], json!({ "type": "number" })), )?
                        $( (&[$($a),*], json!({ "type": "array", "items": { "type": "string" } })), )?
                    ],
                    vec![ $( $( ($k, $v) ),* )? ], &[$($req),*], $strict,
                ),
            },
        }
    };
}

fn build_plugin_tool_definition() -> PackToolDefinition {
    tool_def!(
        Core, "orbit_plugin", "List enabled plugin operations or call one on this host.",
        req: ["action"], strict: true, s: ["plugin", "op"],
        x: { "action": en(&["list", "call"]), "input": sd("Optional JSON-encoded input payload.") }
    )
}

fn build_router_tool_definitions() -> Vec<PackToolDefinition> {
    vec![
        tool_def!(
            Core, "dispatch_conversation",
            "Launch a user-visible Sidebar Conversation on the local or remote host inside a Project or Mission Workspace (notifies you asynchronously on completion).",
            req: ["initial_prompt"], strict: true,
            s: ["mesh_id", "provider", "acp_agent_id", "model", "profile_id", "branch", "base_ref", "title", "handle", "initial_prompt", "idempotency_key"],
            b: ["fast_mode", "worktree"],
            x: {
                "host_id": sd("Target host ID (omit for local host)."),
                "workspace_id": sd("Existing Mission Workspace ID to reuse, if applicable."),
                "cwd": sd("Target project directory path."),
                "effort": p_effort(), "mode": p_spawn_mode(), "notify_on_finish": bd(true),
            }
        ),
        tool_def!(
            Core, "reclaim_conversation",
            "Harvest and archive a completed Sidebar Conversation ONLY when the user explicitly instructs you to reclaim/archive it (never call automatically on completion).",
            req: ["agent_id"], strict: true, s: ["agent_id", "host_id", "mesh_id"],
            x: {
                "summary_note": sd("Optional concise 1-2 line outcome note to record."),
                "append_to_workspace_board": bd(false),
            }
        ),
    ]
}

fn build_pack_tool_definitions() -> Vec<PackToolDefinition> {
    vec![
        tool_def!(
            Core, "orbit_tool_search",
            "Discover and call deferred capability packs (`orbit_browser`, `orbit_schedule`, `orbit_workflow`, `orbit_goal`, `orbit_terminal`, `orbit_artifact`, `orbit_lsp`) via `action=\"search\"` or `\"call\"`.",
            req: ["action"], strict: true,
            x: {
                "action": en(&["search", "call"]),
                "query": sd("Search query (`select:...`, `+term`, keywords, or empty)."),
                "max_results": json!({ "type": "integer", "minimum": 1, "maximum": 20 }),
                "tool": sd("Deferred tool name for action=call."),
                "arguments": sd("JSON arguments string for action=call."),
            }
        ),
        tool_def!(
            Core, "workspace_peers",
            "Inspect workspace peers, board revision, and recent conflicts; pass `handle` to peek a peer without waking it.",
            req: [], strict: false, s: ["workspace_id"],
            x: { "handle": sd("Optional @handle or agent_id to inspect a peer."), "limit": json!({ "type": "integer", "default": 20 }) }
        ),
        tool_def!(
            Core, "message_peer",
            "Send a message to a sibling peer (`@handle`, historical alias, or `all`) in the current Mission Workspace.",
            req: ["handle", "message"], strict: false, s: ["message", "workspace_id"],
            x: {
                "handle": sd("Peer @handle or `all`."), "active_turn_behavior": p_turn_behavior(),
                "notify_on_finish": json!({ "type": "boolean", "default": false, "description": "Async wakeup on peer finish (default false avoids echo loops)." }),
            }
        ),
        tool_def!(
            Core, "workspace_board",
            "Read/update Mission Workspace `BOARD.md` (supports `section` upsert & `expected_revision` CAS).",
            req: [], strict: false, s: ["workspace_id"],
            x: {
                "action": endef(&["read", "update"], "read"),
                "content": sd("Markdown body for update."),
                "section": sd("`## Section` heading to upsert."),
                "expected_revision": json!({ "type": "integer", "description": "CAS lock revision." }),
            }
        ),
        tool_def!(
            Core, "spawn_workspace_peer",
            "Spawn a sibling peer in the current Mission Workspace with `@handle` (`worktree=true` isolates edits, `wait=true` awaits completion inline).",
            req: ["initial_prompt"], strict: false,
            s: ["handle", "acp_agent_id", "model", "profile_id", "cwd", "branch", "base_ref", "title", "task_type", "initial_prompt", "workspace_id"],
            b: ["fast_mode", "worktree", "wait"], i: ["timeout_seconds"],
            x: { "provider": sd("Provider ID or `provider/model`."), "effort": p_effort(), "mode": p_spawn_mode(), "notify_on_finish": bd(true) }
        ),
        tool_def!(
            Core, "handoff_worktree",
            "Preview (`dry_run: true`) or apply/move Git Worktree <-> Local handoff (`--3way`, optional `agent_id`/`@handle`).",
            req: [], strict: false,
            s: ["workspace_id", "target_workspace_id", "branch", "host_id", "mesh_id"], b: ["include_committed"],
            x: {
                "agent_id": sd("Peer agent_id or @handle."),
                "direction": endef(&["worktree_to_local", "local_to_worktree"], "worktree_to_local"),
                "mode": endef(&["apply", "move"], "apply"),
                "allow_three_way_conflicts": bd(false), "dry_run": bd(false),
            }
        ),
        tool_def!(
            Core, "create_agent",
            "Launch child/remote agent (`wait=true`, `auto_archive`, `max_duration_secs`; default async notify).",
            req: ["initial_prompt"], strict: false,
            s: ["provider", "acp_agent_id", "model", "profile_id", "workspace_id", "cwd", "base_ref", "branch", "title", "task_type", "initial_prompt", "host_id", "mesh_id", "idempotency_key"],
            b: ["fast_mode", "worktree", "background", "auto_archive", "wait"], i: ["timeout_seconds", "max_duration_secs"],
            x: { "effort": p_effort(), "mode": p_spawn_mode(), "notify_on_finish": bd(true) }
        ),
        tool_def!(
            Core, "send_agent_prompt",
            "Send a follow-up prompt (`queue`, `steer`, or `interrupt`; `wait=true` awaits reply inline).",
            req: ["agent_id", "prompt"], strict: false,
            s: ["agent_id", "prompt", "host_id", "mesh_id", "message_id"], b: ["wait"], i: ["timeout_seconds"],
            x: { "active_turn_behavior": p_turn_behavior(), "session_mode": p_runtime_mode(), "notify_on_finish": bd(true) }
        ),
        tool_def!(
            Core, "orbit_agent",
            "Manage agents: list, status, activity, wait (<=1800s), fork, update, set_mode, move_workspace, cancel, harvest, archive, kill.",
            req: ["action"], strict: false,
            s: ["agent_id", "workspace_id", "target_workspace_id", "new_workspace_title", "branch", "base_ref", "title", "task_type", "initial_prompt", "summary_note", "model", "effort", "host_id", "mesh_id"],
            b: ["break_on_permission", "break_on_error", "suppress_finish_notifications", "worktree", "notify_on_finish", "append_to_workspace_board", "fast_mode", "include_archived", "include_background"],
            i: ["timeout_seconds", "max_response_chars", "since_seq", "limit", "up_to_seq"], arr: ["agent_ids"],
            x: {
                "action": en(&["list", "status", "activity", "wait", "fork", "update", "set_mode", "move_workspace", "cancel", "harvest", "archive", "kill"]),
                "wait_mode": en(&["all", "any"]), "mode": p_runtime_mode(),
            }
        ),
        tool_def!(
            Core, "orbit_workspace",
            "Manage workspaces, goals (`update_goal`, `reset_board`), conflict resolution (`resolve_conflict`), and dev scripts.",
            req: ["action"], strict: false,
            s: ["workspace_id", "source_cwd", "branch", "base_ref", "title", "goal", "keep_notes", "file_path", "resolution", "script_name", "host_id", "mesh_id"],
            b: ["include_archived"], i: ["pr_number"],
            x: {
                "action": en(&["create", "list", "rename", "update_goal", "reset_board", "resolve_conflict", "archive", "list_scripts", "start_script", "stop_script"]),
                "isolation": en(&["local", "worktree"]), "worktree_mode": en(&["branch_off", "checkout_branch", "checkout_pr"]),
            }
        ),
        tool_def!(
            Core, "orbit_timer",
            "Arm, list, or cancel durable one-shot conditional wakeup timers (`never`, `any`, `all_subagents`, `all_peers`, `sender:<id|@handle>`, `file:<path>`).",
            req: ["action"], strict: false, s: ["timer_id", "prompt", "condition", "agent_id", "host_id", "mesh_id"], b: ["include_resolved"],
            x: { "action": en(&["create", "list", "cancel"]), "duration_seconds": json!({ "type": "integer", "minimum": 1, "maximum": 86400 }) }
        ),
        tool_def!(
            Core, "orbit_control",
            "Inspect profiles/providers/models/hosts/projects, handle permissions, or resolve task routes & run QA.",
            req: ["action"], strict: false, s: ["provider", "agent_id", "task_type", "prompt", "request_id", "reason", "mesh_id"],
            x: {
                "action": en(&["list_profiles", "list_providers", "list_models", "list_hosts", "list_projects", "inspect_project_context", "list_pending_permissions", "respond_permission", "recommend_permission", "resolve_task_route", "get_task_routing_policy", "run_qa_verification"]),
                "cwd": sd("Project path for `inspect_project_context`."),
                "decision": en(&["allow", "deny"]),
                "host_id": sd("Target host ID (or `all` for `list_projects`)."),
            }
        ),
        tool_def!(
            Core, "orbit_memory",
            "Recall, remember, confirm or forget shared cross-provider project memory.",
            req: ["action"], strict: true, s: ["query", "id", "title", "content"], b: ["include_unconfirmed"], arr: ["file_paths", "tags"],
            x: {
                "action": en(&["recall", "remember", "confirm", "forget"]),
                "category": en(&["architecture", "convention", "debugging", "workflow", "decision", "preference"]),
                "limit": json!({ "type": "integer", "minimum": 0 }),
            }
        ),
        tool_def!(
            Browser, "orbit_browser",
            "Pure-Rust CDP browser automation (`open`, `snapshot`, `screenshot`, `click`, `type`, `scroll`, `press_key`, `select_option`, `upload_file`, `pick_element`, `close`) with SSRF, upload-confinement & CAPTCHA guards.",
            req: ["action"], strict: false,
            s: ["session_id", "url", "ref_id", "selector", "text", "key", "value", "label", "file", "host_id", "mesh_id"],
            b: ["submit", "interactive", "full_page", "headless"], i: ["index", "viewport_width", "viewport_height"],
            n: ["x", "y", "delta_x", "delta_y"], arr: ["modifiers", "files"],
            x: { "action": en(&["open", "snapshot", "screenshot", "click", "type", "scroll", "press_key", "select_option", "upload_file", "pick_element", "close"]) }
        ),
        tool_def!(
            Schedules, "orbit_schedule",
            "Manage recurring cron schedules and agent heartbeats (`create`, `list`, `inspect`, `update`, `pause`, `resume`, `run_once`, `logs`, `delete`, `create_heartbeat`, `delete_heartbeat`).",
            req: ["action"], strict: false,
            s: ["schedule_id", "heartbeat_id", "name", "cron", "prompt", "cwd", "workspace_id", "agent_id", "provider", "model", "expires_at", "host_id", "mesh_id"],
            b: ["worktree", "include_completed"], i: ["max_runs", "limit"],
            x: {
                "action": en(&["create", "list", "inspect", "update", "pause", "resume", "run_once", "logs", "delete", "create_heartbeat", "delete_heartbeat"]),
                "timezone": sd("Optional IANA timezone (e.g. 'Asia/Shanghai', 'America/New_York') or fixed offset ('+08:00'); empty string resets to host local."),
                "mode": p_spawn_mode_sched(),
            }
        ),
        tool_def!(
            Workflows, "orbit_workflow",
            "Launch and manage multi-agent workflows: `batch_fanout` (CSV), `dag` (up to 64 nodes), `best_of_n` (parallel worktree arena), `status`, `cancel`.",
            req: ["action"], strict: false,
            s: ["run_id", "name", "cwd", "csv_content", "prompt_template", "prompt", "provider", "default_provider", "model", "verify_command", "host_id", "mesh_id"],
            b: ["isolated_worktree", "include_completed"], i: ["max_concurrency"],
            x: {
                "action": en(&["batch_fanout", "dag", "best_of_n", "status", "cancel"]),
                "steps": json!({ "type": "array", "items": build_obj_schema(&[(&["step_id", "name", "prompt_template", "provider", "model"], json!({ "type": "string" })), (&["isolated_worktree"], json!({ "type": "boolean" })), (&["retry_count", "timeout_secs"], json!({ "type": "integer" })), (&["depends_on"], json!({ "type": "array", "items": { "type": "string" } }))], vec![], &["step_id", "name", "prompt_template"], false) }),
                "candidates": json!({ "type": "array", "items": build_obj_schema(&[(&["label", "provider", "model", "effort"], json!({ "type": "string" }))], vec![], &["label", "provider"], false) }),
                "mode": p_spawn_mode_sched(),
            }
        ),
        tool_def!(
            Goals, "orbit_goal",
            "Manage autonomous `/goal` verification loops and streaming background monitors (`start_goal`, `get_goal`, `update_goal`, `pause_goal`, `complete_goal`, `start_monitor`, `stop_monitor`).",
            req: ["action"], strict: false,
            s: ["goal_id", "monitor_id", "objective", "criterion_id", "verify_command", "reason", "note", "summary", "name", "command", "path", "pattern", "url", "agent_id", "host_id", "mesh_id"],
            b: ["passed", "replace_existing", "failed"], i: ["max_iterations", "max_duration_secs", "expect_status", "interval_secs", "expires_in_secs"], arr: ["criteria", "args"],
            x: {
                "action": en(&["start_goal", "get_goal", "update_goal", "pause_goal", "complete_goal", "start_monitor", "stop_monitor"]),
                "criteria_updates": json!({ "type": "array", "items": build_obj_schema(&[(&["id", "label"], json!({ "type": "string" })), (&["passed"], json!({ "type": "boolean" }))], vec![], &[], false) }),
                "kind": en(&["command_stream", "log_file_tail", "http_health"]),
            }
        ),
        tool_def!(
            Terminals, "orbit_terminal",
            "Manage detached PTY terminal sessions (`list`, `create`, `capture`, `send_keys`, `kill`).",
            req: ["action"], strict: false, s: ["terminal_id", "cwd", "title", "initial_command", "text", "mesh_id"],
            i: ["lines"], arr: ["keys"],
            x: { "action": en(&["list", "create", "capture", "send_keys", "kill"]) }
        ),
        tool_def!(
            Artifacts, "orbit_artifact",
            "Publish, list, read, or delete versioned workspace Artifacts (`markdown`, `html`, `code`, `svg`, `mermaid`, `mcp_app`).",
            req: ["action"], strict: false,
            s: ["artifact_id", "workspace_id", "agent_id", "title", "content", "language", "resource_uri", "summary_note", "host_id", "mesh_id"],
            i: ["version"],
            x: { "action": en(&["publish", "list", "read", "delete"]), "kind": en(&["markdown", "html", "code", "svg", "mermaid", "mcp_app"]) }
        ),
        tool_def!(
            Lsp, "orbit_lsp",
            "Language server intelligence via Orbit's host-local LSP manager (`diagnostics`, `symbols`, `goto_definition`).",
            req: ["action"], strict: false, s: ["cwd", "path", "query", "host_id", "mesh_id"], i: ["line", "col", "limit"],
            x: { "action": en(&["diagnostics", "symbols", "goto_definition"]) }
        ),
    ]
}
