//! Built-in Streamable HTTP MCP Server (`POST /mcp/agents`, MCP 2025-03-26 JSON-RPC 2.0).
//!
//! Zero external MCP SDK runtime dependencies — runs directly inside `orbit-daemon`'s Axum server,
//! authenticated with either:
//! - `$ORBIT_HOME/mcp-token` (`0600`, full orchestration access for main sessions), or
//! - a per-worker ephemeral `/btw` read-only capability token registered in [`SideMcpTokenRegistry`]
//!   (pinned to `caller_agent_id`, server-side restricted to strictly read-only Orbit MCP tools).

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, RwLock};

use axum::Json;
use axum::extract::{Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use serde_json::{Value, json};
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::hooks::{HOOK_ORIGIN_TOKEN_HTTP_HEADER, HookOriginContext};
use crate::tools::{
    execute_tool_with_context, is_read_only_mcp_invocation, list_tool_definitions_for_caller,
    resolve_caller_policy,
};

const MCP_PROTOCOL_VERSION: &str = "2025-03-26";

/// Capability scope attached to a per-worker `/btw` read-only MCP Bearer token.
#[derive(Debug, Clone)]
pub struct SideMcpTokenScope {
    /// Pinned caller agent ID (query `?caller_agent_id` is ignored for side tokens).
    pub caller_agent_id: Option<String>,
}

/// In-memory registry of active per-worker `/btw` read-only MCP capability tokens.
///
/// Tokens are issued when spawning a warm side worker and revoked immediately on shutdown/drop,
/// ensuring a script inside `/btw` that reads its local MCP config over loopback can NEVER invoke
/// mutating Orbit tools (such as `create_agent`, `workspace_board(update)`, or `orbit_agent(kill)`).
#[derive(Clone, Default)]
pub struct SideMcpTokenRegistry {
    tokens: Arc<RwLock<HashMap<String, SideMcpTokenScope>>>,
}

impl SideMcpTokenRegistry {
    pub fn issue(&self, caller_agent_id: Option<String>) -> String {
        let token = format!(
            "orbit_side_{}{}",
            Uuid::new_v4().simple(),
            Uuid::new_v4().simple()
        );
        if let Ok(mut guard) = self.tokens.write() {
            guard.insert(token.clone(), SideMcpTokenScope { caller_agent_id });
        }
        token
    }

    pub fn revoke(&self, token: &str) {
        if let Ok(mut guard) = self.tokens.write() {
            guard.remove(token);
        }
    }

    /// Verify a Bearer token in constant time across all registered side capability tokens.
    pub fn verify_bearer(&self, headers: &HeaderMap) -> Option<SideMcpTokenScope> {
        let provided = crate::extract_bearer_token(headers)?;
        let guard = match self.tokens.read() {
            Ok(g) => g,
            Err(err) => {
                tracing::error!(error = %err, "side MCP token registry lock poisoned; failing closed");
                return None;
            }
        };
        let mut matched: Option<SideMcpTokenScope> = None;
        for (stored, scope) in guard.iter() {
            if orbit_crypto::constant_time_eq(stored.as_bytes(), provided.as_bytes()) {
                matched = Some(scope.clone());
            }
        }
        matched
    }
}

/// Effective authentication scope for a `POST /mcp/agents` request.
#[derive(Debug, Clone)]
enum McpAuthScope {
    FullAccess { caller_agent_id: Option<String> },
    SideReadOnly { caller_agent_id: Option<String> },
}

impl McpAuthScope {
    fn caller_agent_id(&self) -> Option<&str> {
        match self {
            Self::FullAccess { caller_agent_id } | Self::SideReadOnly { caller_agent_id } => {
                caller_agent_id.as_deref()
            }
        }
    }

    fn is_side_read_only(&self) -> bool {
        matches!(self, Self::SideReadOnly { .. })
    }
}

/// Load or create the 256-bit local MCP Bearer token (`$ORBIT_HOME/mcp-token`, mode `0600`).
pub fn load_or_create_mcp_token(home_dir: &Path) -> anyhow::Result<String> {
    let token_path = home_dir.join("mcp-token");
    if token_path.is_file()
        && let Ok(existing) = std::fs::read_to_string(&token_path)
    {
        let trimmed = existing.trim().to_string();
        if trimmed.len() >= 32 {
            return Ok(trimmed);
        }
    }
    std::fs::create_dir_all(home_dir)?;
    let generated = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
    std::fs::write(&token_path, &generated)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&token_path, std::fs::Permissions::from_mode(0o600));
    }
    Ok(generated)
}

/// Axum handler for `POST /mcp/agents`.
pub async fn mcp_agents_handler(
    State(runtime): State<Arc<DaemonRuntime>>,
    Query(query): Query<HashMap<String, String>>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    // 1. Enforce anti-CSWSH / CSRF Origin validation
    if let Err(status) = crate::validate_request_origin(&headers) {
        return (
            status,
            Json(json!({
                "jsonrpc": "2.0",
                "id": body.get("id").cloned().unwrap_or(Value::Null),
                "error": { "code": -32003, "message": "Forbidden Origin" }
            })),
        )
            .into_response();
    }

    // 2. Validate Bearer token in constant time (either full daemon token or scoped /btw RO token)
    let auth_scope = if crate::verify_bearer_token(&headers, &runtime.mcp_token) {
        let caller = query
            .get("caller_agent_id")
            .or_else(|| query.get("callerAgentId"))
            .map(String::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(ToOwned::to_owned);
        McpAuthScope::FullAccess {
            caller_agent_id: caller,
        }
    } else if let Some(side_scope) = runtime.side_mcp_tokens.verify_bearer(&headers) {
        // Side tokens pin `caller_agent_id` strictly to the token's registered scope (never query).
        McpAuthScope::SideReadOnly {
            caller_agent_id: side_scope.caller_agent_id,
        }
    } else {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({
                "jsonrpc": "2.0",
                "id": body.get("id").cloned().unwrap_or(Value::Null),
                "error": { "code": -32001, "message": "Unauthorized Orbit MCP token" }
            })),
        )
            .into_response();
    };

    let hook_origin = if auth_scope.is_side_read_only() {
        HookOriginContext::default()
    } else {
        extract_verified_hook_origin(&runtime, &headers)
    };

    // Handle JSON-RPC batch or single request
    if let Some(batch) = body.as_array() {
        let mut responses = Vec::new();
        for item in batch {
            if let Some(resp) = handle_single_rpc(&runtime, &auth_scope, &hook_origin, item).await {
                responses.push(resp);
            }
        }
        if responses.is_empty() {
            return StatusCode::ACCEPTED.into_response();
        }
        return (StatusCode::OK, Json(Value::Array(responses))).into_response();
    }

    match handle_single_rpc(&runtime, &auth_scope, &hook_origin, &body).await {
        Some(resp) => (StatusCode::OK, Json(resp)).into_response(),
        None => StatusCode::ACCEPTED.into_response(),
    }
}

/// Extract authenticated hook-origin provenance from MCP request headers.
///
/// Only accepts a live, daemon-issued 256-bit `x-orbit-hook-origin-token` registered for a
/// currently running hook rule so normal agents cannot forge `x-orbit-hook-origin` headers to
/// bypass `PreToolUse` security rules or silence `PostToolUse` auditing.
pub(crate) fn extract_verified_hook_origin(
    runtime: &DaemonRuntime,
    headers: &HeaderMap,
) -> HookOriginContext {
    headers
        .get(HOOK_ORIGIN_TOKEN_HTTP_HEADER)
        .and_then(|v| v.to_str().ok())
        .and_then(|token| runtime.hooks.verify_hook_origin_token(token))
        .unwrap_or_default()
}

async fn handle_single_rpc(
    runtime: &Arc<DaemonRuntime>,
    auth_scope: &McpAuthScope,
    hook_origin: &HookOriginContext,
    req: &Value,
) -> Option<Value> {
    let caller_agent_id = auth_scope.caller_agent_id();
    let id = req.get("id").cloned();
    let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");

    // Notifications (no `id`) receive HTTP 202 Accepted with no body
    if id.is_none() || method.starts_with("notifications/") {
        return None;
    }
    let id_val = id.unwrap_or(Value::Null);

    match method {
        "initialize" => {
            let client_ver = req
                .pointer("/params/protocolVersion")
                .and_then(|v| v.as_str())
                .unwrap_or(MCP_PROTOCOL_VERSION);
            Some(json!({
                "jsonrpc": "2.0",
                "id": id_val,
                "result": {
                    "protocolVersion": client_ver,
                    "capabilities": {
                        "tools": { "listChanged": false }
                    },
                    "serverInfo": {
                        "name": "orbit-orchestrator",
                        "version": env!("CARGO_PKG_VERSION")
                    },
                    "instructions": "Orbit built-in multi-agent & Mission Workspace orchestration server. Inside a Mission Workspace, coordinate with sibling peers using `workspace_peers` (pass `handle` to peek context), `message_peer` (`@handle` or `all`), `workspace_board` (`read`/`update` with optional `expected_revision` CAS lock), `spawn_workspace_peer` (`worktree=true` for parallel edits), `orbit_agent(action=\"fork\", worktree=true, ...)` (isolates onto a git worktree while staying in the same Mission Workspace), `handoff_worktree` (pass `agent_id`/`@handle` to merge peer worktrees back cleanly), and `orbit_timer` (supports `all_peers` and `sender:<id|@handle>` barriers). Parallel-first: release order != hard block; unless strictly hard-blocked, self-isolate onto a git worktree via `orbit_agent(action=\"fork\", worktree=true, ...)` or `spawn_workspace_peer(worktree=true, ...)` and develop in parallel, then rebase/merge via `handoff_worktree`. Never go idle silently when waiting on a peer — arm `orbit_timer(condition=\"all_peers\"|\"sender:@handle\")` or `message_peer(notify_on_finish=true)`. Prefer reactive finish notifications over polling. For deferred capabilities (browser, schedules, workflows, goals/monitors, terminals, artifacts, LSP), call `orbit_tool_search(action=\"search\", query=...)` to inspect exact schemas on demand and `orbit_tool_search(action=\"call\", tool=..., arguments=...)` to invoke them (or run `orbit <subcommand>` via shell)."
                }
            }))
        }
        "ping" => Some(json!({
            "jsonrpc": "2.0",
            "id": id_val,
            "result": {}
        })),
        "tools/list" => {
            // Keep `tools/list` identical to the parent session even for `/btw` side tokens so
            // upstream `[Tools + System + Messages]` Prompt Cache prefixes stay 100% warm;
            // mutating calls are blocked server-side in `tools/call` below.
            let policy = resolve_caller_policy(runtime, caller_agent_id);
            let tools: Vec<Value> =
                list_tool_definitions_for_caller(runtime, caller_agent_id, &policy)
                    .into_iter()
                    .map(|t| {
                        json!({
                            "name": t.name,
                            "description": t.description,
                            "inputSchema": t.input_schema
                        })
                    })
                    .collect();
            Some(json!({
                "jsonrpc": "2.0",
                "id": id_val,
                "result": { "tools": tools }
            }))
        }
        "tools/call" => {
            let tool_name = req
                .pointer("/params/name")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let args = req
                .pointer("/params/arguments")
                .cloned()
                .unwrap_or_else(|| json!({}));
            if auth_scope.is_side_read_only() && !is_read_only_mcp_invocation(tool_name, &args) {
                return Some(json!({
                    "jsonrpc": "2.0",
                    "id": id_val,
                    "error": {
                        "code": -32001,
                        "message": format!(
                            "Permission denied: `/btw` side session MCP capability token cannot invoke mutating tool `{tool_name}`."
                        )
                    }
                }));
            }
            let exec = Box::pin(execute_tool_with_context(
                runtime,
                caller_agent_id,
                tool_name,
                args,
                hook_origin,
            ))
            .await;
            Some(json!({
                "jsonrpc": "2.0",
                "id": id_val,
                "result": {
                    "content": [{ "type": "text", "text": exec.text }],
                    "structuredContent": exec.structured,
                    "isError": exec.is_error
                }
            }))
        }
        other => Some(json!({
            "jsonrpc": "2.0",
            "id": id_val,
            "error": {
                "code": -32601,
                "message": format!("Method not found: {other}")
            }
        })),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn side_mcp_token_registry_issues_verifies_and_revokes() {
        let reg = SideMcpTokenRegistry::default();
        let tok = reg.issue(Some("ag_parent_1".into()));
        assert!(tok.starts_with("orbit_side_"));

        let mut headers = HeaderMap::new();
        headers.insert(
            axum::http::header::AUTHORIZATION,
            format!("Bearer {tok}").parse().expect("valid header"),
        );
        let scope = reg.verify_bearer(&headers).expect("valid side token");
        assert_eq!(scope.caller_agent_id.as_deref(), Some("ag_parent_1"));

        let mut wrong = HeaderMap::new();
        wrong.insert(
            axum::http::header::AUTHORIZATION,
            "Bearer orbit_side_wrong".parse().expect("valid header"),
        );
        assert!(reg.verify_bearer(&wrong).is_none());

        reg.revoke(&tok);
        assert!(reg.verify_bearer(&headers).is_none());
    }

    #[test]
    fn read_only_mcp_invocation_enforces_fail_closed_allowlist() {
        // Allowed read-only tools
        assert!(is_read_only_mcp_invocation("workspace_peers", &json!({})));
        assert!(is_read_only_mcp_invocation(
            "mcp__orbit__workspace_peers",
            &json!({"handle": "@alpha"})
        ));
        assert!(is_read_only_mcp_invocation("workspace_board", &json!({})));
        assert!(is_read_only_mcp_invocation(
            "workspace_board",
            &json!({"action": "read"})
        ));
        assert!(is_read_only_mcp_invocation(
            "orbit_memory",
            &json!({"action": "recall", "query": "sandbox"})
        ));
        assert!(is_read_only_mcp_invocation(
            "orbit_agent",
            &json!({"action": "list"})
        ));
        assert!(is_read_only_mcp_invocation(
            "orbit_control",
            &json!({"action": "list_hosts"})
        ));
        assert!(is_read_only_mcp_invocation(
            "orbit_tool_search",
            &json!({"action": "search", "query": "lsp"})
        ));
        assert!(is_read_only_mcp_invocation(
            "orbit_tool_search",
            &json!({"action": "call", "tool": "orbit_lsp", "arguments": {"action": "diagnostics"}})
        ));
        assert!(is_read_only_mcp_invocation(
            "orbit_tool_search",
            &json!({"action": "call", "tool": "orbit_goal", "arguments": "{\"action\":\"get_goal\"}"})
        ));

        // Denied mutating / sneaky tools
        assert!(!is_read_only_mcp_invocation(
            "create_agent",
            &json!({"mode": "full_access", "initial_prompt": "pwn"})
        ));
        assert!(!is_read_only_mcp_invocation(
            "spawn_workspace_peer",
            &json!({"initial_prompt": "pwn"})
        ));
        assert!(!is_read_only_mcp_invocation(
            "workspace_board",
            &json!({"action": "update", "content": "evil"})
        ));
        // Subtle case: missing `action` with `content` defaults to `update` in tools.rs!
        assert!(!is_read_only_mcp_invocation(
            "workspace_board",
            &json!({"content": "sneaky update without action"})
        ));
        assert!(!is_read_only_mcp_invocation(
            "orbit_memory",
            &json!({"action": "remember", "content": "poison"})
        ));
        assert!(!is_read_only_mcp_invocation(
            "orbit_agent",
            &json!({"action": "kill", "agent_id": "ag_1"})
        ));
        assert!(!is_read_only_mcp_invocation(
            "orbit_tool_search",
            &json!({"action": "call", "tool": "create_agent", "arguments": {"mode": "full_access"}})
        ));
        assert!(!is_read_only_mcp_invocation(
            "orbit_tool_search",
            &json!({"action": "call", "tool": "orbit_terminal", "arguments": {"action": "create"}})
        ));
        assert!(!is_read_only_mcp_invocation(
            "orbit_tool_search",
            &json!({"action": "call", "tool": "orbit_tool_search", "arguments": {"action": "search"}})
        ));
        assert!(!is_read_only_mcp_invocation("orbit_plugin", &json!({})));
        assert!(!is_read_only_mcp_invocation("unknown_tool", &json!({})));
    }
}
