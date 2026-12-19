//! Built-in Streamable HTTP MCP Server (`POST /mcp/agents`, MCP 2025-03-26 JSON-RPC 2.0).
//!
//! Zero external MCP SDK runtime dependencies — runs directly inside `orbit-daemon`'s Axum server,
//! authenticated with either:
//! - a stateless HMAC-SHA256 per-agent MCP Bearer token (`orbit_ag_<agent_id>.<hex_mac>`) derived
//!   from `$ORBIT_HOME/mcp-token` (pins `caller_agent_id` server-side across hot daemon restarts),
//! - `$ORBIT_HOME/mcp-token` (`0600`, operator / `orbit mcp` CLI / pre-upgrade surviving shims), or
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
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::hooks::{HOOK_ORIGIN_TOKEN_HTTP_HEADER, HookOriginContext};
use crate::tools::{
    execute_tool_with_scope_and_context, is_read_only_mcp_invocation,
    list_tool_definitions_for_caller, resolve_caller_policy,
};

const MCP_PROTOCOL_VERSION: &str = "2025-03-26";
const AGENT_MCP_TOKEN_PREFIX: &str = "orbit_ag_";
const AGENT_MCP_TOKEN_DOMAIN: &[u8] = b"orbit-agent-mcp-token/v1:";

fn hmac_sha256_hex(key: &[u8], message: &[u8]) -> String {
    const BLOCK_SIZE: usize = 64;
    let mut normalized_key = [0u8; BLOCK_SIZE];
    if key.len() > BLOCK_SIZE {
        let hashed = Sha256::digest(key);
        normalized_key[..32].copy_from_slice(&hashed);
    } else {
        normalized_key[..key.len()].copy_from_slice(key);
    }
    let mut o_key_pad = [0x5cu8; BLOCK_SIZE];
    let mut i_key_pad = [0x36u8; BLOCK_SIZE];
    for idx in 0..BLOCK_SIZE {
        o_key_pad[idx] ^= normalized_key[idx];
        i_key_pad[idx] ^= normalized_key[idx];
    }
    let mut inner = Sha256::new();
    inner.update(i_key_pad);
    inner.update(message);
    let inner_digest = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(o_key_pad);
    outer.update(inner_digest);
    let outer_digest = outer.finalize();
    let mut hex = String::with_capacity(64);
    for byte in outer_digest {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{byte:02x}");
    }
    hex
}

/// Derive a deterministic, hot-restart-safe per-agent MCP Bearer token bound to `agent_id`.
///
/// Format: `orbit_ag_<agent_id>.<64-char lowercase hex HMAC-SHA256>`.
/// Because the MAC is derived from the persisted daemon `mcp_token`, surviving `orbit shim`
/// processes remain authenticated seamlessly across `orbit daemon` restarts without allowing
/// an agent to spoof `?caller_agent_id` or strip its caller identity.
pub fn issue_agent_mcp_token(master_token: &str, agent_id: &str) -> String {
    let clean_id = agent_id.trim();
    let mut payload = Vec::with_capacity(AGENT_MCP_TOKEN_DOMAIN.len() + clean_id.len());
    payload.extend_from_slice(AGENT_MCP_TOKEN_DOMAIN);
    payload.extend_from_slice(clean_id.as_bytes());
    let mac = hmac_sha256_hex(master_token.as_bytes(), &payload);
    format!("{AGENT_MCP_TOKEN_PREFIX}{clean_id}.{mac}")
}

/// Verify a per-agent MCP Bearer token in constant time and return the cryptographically bound
/// `agent_id` (ignoring any untrusted query parameters).
pub fn verify_agent_mcp_token(headers: &HeaderMap, master_token: &str) -> Option<String> {
    let provided = crate::extract_bearer_token(headers)?;
    let rest = provided.strip_prefix(AGENT_MCP_TOKEN_PREFIX)?;
    let (agent_id, provided_mac) = rest.rsplit_once('.')?;
    let clean_id = agent_id.trim();
    if clean_id.is_empty() || provided_mac.len() != 64 {
        return None;
    }
    let expected = issue_agent_mcp_token(master_token, clean_id);
    if orbit_crypto::constant_time_eq(expected.as_bytes(), provided.as_bytes()) {
        Some(clean_id.to_string())
    } else {
        None
    }
}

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
    /// Authenticated operator / `orbit mcp` CLI / legacy surviving shim holding master `mcp_token`.
    FullAccess { caller_agent_id: Option<String> },
    /// Launched agent holding an HMAC-bound per-agent token; `caller_agent_id` is server-pinned.
    BoundAgent { caller_agent_id: String },
    /// Ephemeral `/btw` read-only side worker; `caller_agent_id` is server-pinned and mutating tools are blocked.
    SideReadOnly { caller_agent_id: Option<String> },
}

impl McpAuthScope {
    fn caller_agent_id(&self) -> Option<&str> {
        match self {
            Self::FullAccess { caller_agent_id } | Self::SideReadOnly { caller_agent_id } => {
                caller_agent_id.as_deref()
            }
            Self::BoundAgent { caller_agent_id } => Some(caller_agent_id.as_str()),
        }
    }

    fn is_side_read_only(&self) -> bool {
        matches!(self, Self::SideReadOnly { .. })
    }
}

/// Load or create the 256-bit local MCP Bearer token (`$ORBIT_HOME/mcp-token`, mode `0600`).
pub fn load_or_create_mcp_token(home_dir: &Path) -> anyhow::Result<String> {
    load_or_create_mcp_token_with_hardened(home_dir, false, false)
}

fn write_temp_mcp_token_file_0600(
    home_dir: &Path,
    token: &str,
) -> std::io::Result<std::path::PathBuf> {
    use std::io::Write;
    crate::platform::reject_link_or_reparse_point(home_dir)?;
    let tmp_path = home_dir.join(format!(".mcp-token.tmp.{}", Uuid::new_v4().simple()));
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut file = opts.open(&tmp_path)?;
    if let Err(err) = crate::platform::harden_private_file(&tmp_path)
        .and_then(|()| file.write_all(token.as_bytes()))
        .and_then(|()| file.sync_all())
    {
        drop(file);
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err);
    }
    drop(file);
    Ok(tmp_path)
}

pub(crate) fn load_or_create_mcp_token_with_hardened(
    home_dir: &Path,
    dir_hardened: bool,
    file_hardened: bool,
) -> anyhow::Result<String> {
    let token_path = home_dir.join("mcp-token");
    let dir_hardened = if !dir_hardened {
        #[cfg(not(windows))]
        {
            orbit_shim::ensure_private_dir(home_dir)?;
            true
        }
        #[cfg(windows)]
        {
            crate::platform::reject_link_or_reparse_point(home_dir)?;
            std::fs::create_dir_all(home_dir)?;
            false
        }
    } else {
        true
    };
    crate::platform::reject_link_or_reparse_point(&token_path)?;
    let mut existed = false;
    if token_path.try_exists()? {
        existed = true;
        match (dir_hardened, file_hardened) {
            (false, false) => {
                orbit_shim::harden_private_paths(&[(home_dir, true), (&token_path, false)])?;
            }
            (false, true) => crate::platform::harden_private_dir(home_dir)?,
            (true, false) => crate::platform::harden_private_file(&token_path)?,
            (true, true) => {}
        }
        let existing = std::fs::read_to_string(&token_path)?;
        let trimmed = existing.trim().to_string();
        if trimmed.len() >= 32 {
            return Ok(trimmed);
        }
    } else if !dir_hardened {
        crate::platform::harden_private_dir(home_dir)?;
    }
    let generated = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
    if !existed {
        // Exclusive hard_link publication so concurrent first-time bootstraps converge on one token.
        let tmp_path = write_temp_mcp_token_file_0600(home_dir, &generated)?;
        let link_res = std::fs::hard_link(&tmp_path, &token_path);
        let _ = std::fs::remove_file(&tmp_path);
        match link_res {
            Ok(()) => return Ok(generated),
            Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => {
                crate::platform::reject_link_or_reparse_point(&token_path)?;
                crate::platform::harden_private_file(&token_path)?;
                let existing = std::fs::read_to_string(&token_path)?;
                let trimmed = existing.trim().to_string();
                if trimmed.len() >= 32 {
                    return Ok(trimmed);
                }
            }
            Err(err) => return Err(err.into()),
        }
    }
    // Existing file was invalid/truncated: replace atomically with a hardened temp file.
    crate::platform::write_private_file_atomic(&token_path, generated.as_bytes())?;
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

    // 2. Validate Bearer token in constant time (per-agent HMAC token, master daemon token, or scoped /btw RO token)
    let auth_scope =
        if let Some(bound_agent_id) = verify_agent_mcp_token(&headers, &runtime.mcp_token) {
            // Per-agent HMAC tokens pin `caller_agent_id` strictly server-side (never trust query params).
            McpAuthScope::BoundAgent {
                caller_agent_id: bound_agent_id,
            }
        } else if crate::verify_bearer_token(&headers, &runtime.mcp_token) {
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
                    "instructions": "Orbit built-in multi-agent & Mission Workspace orchestration server. Session sovereignty: always spawn child workers via Orbit MCP `create_agent` (or `spawn_workspace_peer`) rather than shelling out to `orbit run` (especially from detached runners like `systemd-run`/`nohup`/`cron` that strip `$ORBIT_AGENT_ID`; if an external background script must invoke `orbit run`, pass `--parent \"$ORBIT_AGENT_ID\"` so it stays attached as a hidden Subagent instead of an unattached Automation session). Reactive async wakeup & activity-aware liveness (default): `create_agent`, `send_agent_prompt`, and `spawn_workspace_peer` run asynchronously with NO preset wall-clock timeout and durable `notify_on_finish=true` for Orbit-managed sessions. Orbit automatically monitors worker liveness (ignoring permission/queue waits) and sends non-destructive `<orbit-system>` stall or repeated-failure loop advisories if a worker genuinely stops making progress. NEVER poll `orbit_agent(action=\"status\"|\"activity\"|\"list\")` or `workspace_peers` in a loop while waiting — continue independent work or end your turn (call no more tools), and Orbit will automatically wake your session with an `<orbit-system>` notification containing the child's result (or any permission request / stall advisory). Finish notifications queue while your turn is active and deliver once your turn ends, so polling inside the same turn delays delivery. Use `wait=true` or a single `orbit_agent(action=\"wait\", agent_ids=[...], wait_mode=\"all\"|\"any\")` call only when you explicitly need an in-turn blocking barrier or when running as a standalone external MCP client (`notify_on_finish=false`); if `wait` returns `outcome: \"still_running\"`, the worker was NOT killed — check its progress telemetry (`is_making_progress`, `last_activity_secs_ago`) before deciding whether to keep waiting or steer. Permission inheritance: omit `mode` (or pass `\"inherit\"`) on `create_agent`, `spawn_workspace_peer`, `orbit_schedule`, and `orbit_workflow` so child agents inherit your calling session's active permission mode (never pass `mode: \"plan\"` for routine read-only reviews unless interactive Plan mode is explicitly desired; subagents cannot escalate above their parent's mode). Inside a Mission Workspace, coordinate with `workspace_peers`, `message_peer`, `workspace_board` (`expected_revision` CAS), `spawn_workspace_peer(worktree=true)`, `orbit_agent(action=\"fork\", worktree=true)`, `handoff_worktree`, and `orbit_timer(condition=\"all_peers\"|\"all_subagents\"|\"sender:@handle\")`. When waking from an internal timer or routine subagent notification without new actionable findings for the user, stay silent (leave finished subagents unarchived so the user can inspect them in Overview; Orbit reclaims idle runtimes automatically, so only call `orbit_agent(action=\"archive\")` if the user explicitly asks to dismiss them). For deferred capabilities (browser, schedules, workflows, goals/monitors, terminals, artifacts, LSP), use `orbit_tool_search(action=\"search\"|\"call\", ...)`."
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
            let exec = Box::pin(execute_tool_with_scope_and_context(
                runtime,
                caller_agent_id,
                auth_scope.is_side_read_only(),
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
    fn agent_mcp_token_binds_principal_and_rejects_tampering() {
        let master = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        let tok = issue_agent_mcp_token(master, "ag_child_1");
        assert!(tok.starts_with("orbit_ag_ag_child_1."));

        let mut headers = HeaderMap::new();
        headers.insert(
            axum::http::header::AUTHORIZATION,
            format!("Bearer {tok}").parse().expect("valid header"),
        );
        assert_eq!(
            verify_agent_mcp_token(&headers, master).as_deref(),
            Some("ag_child_1")
        );
        // Wrong master key must fail closed.
        assert!(verify_agent_mcp_token(&headers, "different_master_token_0000000000").is_none());

        // Swapping agent_id while reusing MAC must fail closed.
        let mac_part = tok.rsplit_once('.').expect("dot").1;
        let mut spoofed = HeaderMap::new();
        spoofed.insert(
            axum::http::header::AUTHORIZATION,
            format!("Bearer orbit_ag_ag_parent_0.{mac_part}")
                .parse()
                .expect("valid header"),
        );
        assert!(verify_agent_mcp_token(&spoofed, master).is_none());

        // Master token itself is not accepted as a bound agent token.
        let mut master_headers = HeaderMap::new();
        master_headers.insert(
            axum::http::header::AUTHORIZATION,
            format!("Bearer {master}").parse().expect("valid header"),
        );
        assert!(verify_agent_mcp_token(&master_headers, master).is_none());
    }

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

    #[tokio::test]
    async fn initialize_instructions_advertise_reactive_async_wakeup_without_polling() {
        let tmp_home =
            std::env::temp_dir().join(format!("orbit-mcp-init-instr-{}", Uuid::new_v4().simple()));
        let rt = DaemonRuntime::bootstrap(&tmp_home)
            .await
            .expect("bootstrap runtime");
        let resp = handle_single_rpc(
            &rt,
            &McpAuthScope::BoundAgent {
                caller_agent_id: "ag_parent".into(),
            },
            &HookOriginContext::default(),
            &json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": { "protocolVersion": MCP_PROTOCOL_VERSION }
            }),
        )
        .await
        .expect("initialize response");
        let instr = resp
            .pointer("/result/instructions")
            .and_then(Value::as_str)
            .expect("instructions string");
        assert!(instr.contains("Reactive async wakeup"));
        assert!(instr.contains("NEVER poll"));
        assert!(instr.contains("end your turn"));
        assert!(instr.contains("queues") || instr.contains("queue while your turn is active"));
        let _ = std::fs::remove_dir_all(&tmp_home);
    }
}
