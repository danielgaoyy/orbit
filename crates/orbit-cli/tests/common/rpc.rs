//! Shared Wire RPC, HTTP MCP, daemon tool execution, CLI JSON, and seed-fixture helpers.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::path::Path;
use std::process::Command;
use std::sync::Arc;
use std::time::Duration;

use chrono::Utc;
use orbit_client_core::HostSessionHandle;
use orbit_daemon::DaemonRuntime;
use orbit_protocol::{
    AgentStatus, AgentSummary, AttentionState, CreateAgentRequest, CreateWorkspaceRequest,
    ProviderKind, SessionMode, WireMessage, WorkspaceIsolation, WorkspaceSetupStatus,
    WorkspaceSummary, WorktreeCreateMode,
};
use serde_json::{Value, json};
use uuid::Uuid;

/// Construct a `CreateAgentRequest` with sensible defaults (caller mutates only fields it cares about).
pub fn default_create_agent_request(
    cwd: impl Into<String>,
    provider: ProviderKind,
    initial_prompt: impl Into<String>,
) -> CreateAgentRequest {
    CreateAgentRequest {
        request_id: Uuid::new_v4(),
        cwd: cwd.into(),
        extra_dirs: Vec::new(),
        title: None,
        provider,
        model: None,
        effort: None,
        fast_mode: None,
        mode: SessionMode::AcceptEdits,
        initial_prompt: initial_prompt.into(),
        initial_display_prompt: None,
        initial_badges: Vec::new(),
        worktree: false,
        workspace_id: None,
        parent_agent_id: None,
        parent_host_id: None,
        parent_title: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        notify_on_finish: None,
        idempotency_key: None,
        base_ref: None,
        worktree_mode: WorktreeCreateMode::BranchOff,
        branch: None,
        handle: None,
        auto_cluster: Some(false),
        acp_agent_id: None,
        labels: HashMap::new(),
        mesh_scope: None,
        max_duration_secs: None,
        command_invocation: None,
    }
}

/// Construct a `CreateWorkspaceRequest` with sensible defaults.
pub fn default_create_workspace_request(
    source_cwd: impl Into<String>,
    title: Option<String>,
) -> CreateWorkspaceRequest {
    CreateWorkspaceRequest {
        request_id: Uuid::new_v4(),
        source_cwd: source_cwd.into(),
        title,
        worktree_branch: None,
        base_ref: None,
        isolation: WorkspaceIsolation::Local,
        worktree_mode: WorktreeCreateMode::BranchOff,
        pr_number: None,
        parent_workspace_id: None,
        background: false,
        idempotency_key: None,
        is_curated: None,
        mission_goal: None,
        project_root: None,
    }
}

/// Send `WireMessage::CreateAgent` and return `Ok(agent)` or `Err((code, message))`.
pub async fn create_agent_rpc_result(
    client: &HostSessionHandle,
    req: CreateAgentRequest,
    timeout: Duration,
) -> Result<AgentSummary, (String, String)> {
    let req_id = req.request_id;
    let reply = client
        .request(WireMessage::CreateAgent(Box::new(req)), timeout, |w| {
            matches!(
                w,
                WireMessage::AgentCreated { request_id, .. }
                    | WireMessage::RpcError { request_id: Some(request_id), .. }
                    if *request_id == req_id
            )
        })
        .await
        .expect("CreateAgent wire rpc");
    match reply {
        WireMessage::AgentCreated { agent, .. } => Ok(*agent),
        WireMessage::RpcError { code, message, .. } => Err((code, message)),
        other => panic!("unexpected CreateAgent reply: {other:?}"),
    }
}

/// Send `WireMessage::CreateWorkspace` and return `Ok(workspace)` or `Err((code, message))`.
pub async fn create_workspace_rpc_result(
    client: &HostSessionHandle,
    req: CreateWorkspaceRequest,
    timeout: Duration,
) -> Result<WorkspaceSummary, (String, String)> {
    let req_id = req.request_id;
    let reply = client
        .request(WireMessage::CreateWorkspace(Box::new(req)), timeout, |w| {
            matches!(
                w,
                WireMessage::WorkspaceCreated { request_id, .. }
                    | WireMessage::RpcError { request_id: Some(request_id), .. }
                    if *request_id == req_id
            )
        })
        .await
        .expect("CreateWorkspace wire rpc");
    match reply {
        WireMessage::WorkspaceCreated { workspace, .. } => Ok(*workspace),
        WireMessage::RpcError { code, message, .. } => Err((code, message)),
        other => panic!("unexpected CreateWorkspace reply: {other:?}"),
    }
}

/// Send `WireMessage::ListAgents` and return the snapshot agents.
pub async fn list_agents_rpc(
    client: &HostSessionHandle,
    include_archived: bool,
    include_background: bool,
) -> Vec<AgentSummary> {
    let req_id = Uuid::new_v4();
    let reply = client
        .request(
            WireMessage::ListAgents {
                request_id: req_id,
                workspace_id: None,
                include_archived,
                include_background,
                parent_agent_id: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::AgentsSnapshot { request_id, .. } if *request_id == req_id),
        )
        .await
        .expect("ListAgents wire rpc");
    match reply {
        WireMessage::AgentsSnapshot { agents, .. } => agents,
        other => panic!("unexpected ListAgents reply: {other:?}"),
    }
}

/// Send `WireMessage::IssueMeshToken` and return `(token_summary, secret)`.
pub async fn issue_mesh_token_rpc(
    client: &HostSessionHandle,
    mesh_id: &str,
    peer_host_id: &str,
    label: Option<String>,
    ttl_secs: Option<u64>,
) -> (orbit_protocol::MeshTokenSummary, String) {
    let req_id = Uuid::new_v4();
    let reply = client
        .request(
            WireMessage::IssueMeshToken {
                request_id: req_id,
                mesh_id: mesh_id.into(),
                peer_host_id: peer_host_id.into(),
                label,
                allowed_host_ids: Vec::new(),
                ttl_secs,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::MeshTokenIssued { request_id, .. } if *request_id == req_id),
        )
        .await
        .expect("IssueMeshToken wire rpc");
    match reply {
        WireMessage::MeshTokenIssued { token, secret, .. } => (*token, secret),
        other => panic!("expected MeshTokenIssued, got {other:?}"),
    }
}

/// Send `WireMessage::RevokeMeshToken` and assert `Ack`.
pub async fn revoke_mesh_token_rpc(
    client: &HostSessionHandle,
    token_id: Option<String>,
    mesh_id: Option<String>,
) {
    let req_id = Uuid::new_v4();
    let reply = client
        .request(
            WireMessage::RevokeMeshToken {
                request_id: req_id,
                token_id,
                mesh_id,
                peer_host_id: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::Ack { request_id } if *request_id == req_id),
        )
        .await
        .expect("RevokeMeshToken wire rpc");
    assert!(matches!(reply, WireMessage::Ack { .. }));
}

/// Send `WireMessage::SendPrompt` with default queue behavior and assert `Ack`.
pub async fn send_prompt_rpc(client: &HostSessionHandle, agent_id: &str, prompt: &str) {
    let req_id = Uuid::new_v4();
    let reply = client
        .request(
            WireMessage::SendPrompt(Box::new(orbit_protocol::SendPromptRequest {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                prompt: prompt.to_string(),
                display_prompt: None,
                badges: Vec::new(),
                active_turn_behavior: orbit_protocol::ActiveTurnBehavior::Queue,
                message_id: None,
                caller_agent_id: None,
                caller_host_id: None,
                caller_title: None,
                notify_on_finish: None,
                command_invocation: None,
            })),
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::Ack { request_id } if *request_id == req_id),
        )
        .await
        .expect("SendPrompt wire rpc");
    assert!(matches!(reply, WireMessage::Ack { .. }));
}

/// Execute an in-process MCP daemon tool, asserting `!result.is_error`.
pub async fn exec_tool_ok(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    tool_name: &str,
    arguments: Value,
) -> orbit_daemon::tools::ToolExecResult {
    let res = orbit_daemon::tools::execute_tool(rt, caller_agent_id, tool_name, arguments).await;
    assert!(!res.is_error, "MCP tool `{tool_name}` failed: {}", res.text);
    res
}

/// Execute `create_agent` via in-process MCP daemon tool and return the created `agent_id`.
pub async fn exec_create_agent_tool(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    arguments: Value,
) -> String {
    let res = exec_tool_ok(rt, caller_agent_id, "create_agent", arguments).await;
    res.structured["agent_id"]
        .as_str()
        .expect("tool create_agent agent_id")
        .to_string()
}

/// Invoke Orbit Daemon's HTTP `/mcp/agents` JSON-RPC 2.0 `tools/call` endpoint and return its
/// `structuredContent` (or parsed text fallback), asserting HTTP 200 and `!isError`.
pub async fn mcp_http_call(
    http: &reqwest::Client,
    addr: SocketAddr,
    mcp_token: &str,
    caller_agent_id: Option<&str>,
    tool_name: &str,
    arguments: Value,
) -> Value {
    let url = match caller_agent_id {
        Some(cid) => format!("http://{addr}/mcp/agents?caller_agent_id={cid}"),
        None => format!("http://{addr}/mcp/agents"),
    };
    let resp = http
        .post(&url)
        .header("Authorization", format!("Bearer {mcp_token}"))
        .json(&json!({
            "jsonrpc": "2.0",
            "id": Uuid::new_v4().to_string(),
            "method": "tools/call",
            "params": {
                "name": tool_name,
                "arguments": arguments,
            }
        }))
        .send()
        .await
        .expect("POST /mcp/agents");
    assert!(
        resp.status().is_success(),
        "MCP HTTP status {} for {tool_name}",
        resp.status()
    );
    let body: Value = resp.json().await.expect("parse MCP JSON");
    assert!(
        body.get("error").is_none(),
        "JSON-RPC protocol error for {tool_name}: {body}"
    );
    let result = body.get("result").cloned().expect("MCP result");
    let is_error = result
        .get("isError")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    assert!(!is_error, "MCP tool `{tool_name}` returned error: {result}");
    result.get("structuredContent").cloned().unwrap_or_else(|| {
        result
            .pointer("/content/0/text")
            .and_then(Value::as_str)
            .and_then(|s| serde_json::from_str::<Value>(s).ok())
            .unwrap_or(result)
    })
}

/// Run the compiled `orbit` CLI with `--home <orbit_home> --json <args...>` and parse JSON stdout.
pub fn run_orbit_cli_json(
    orbit_bin: &Path,
    sys_home: Option<&Path>,
    orbit_home: &Path,
    path_env: Option<&str>,
    extra_env: &[(&str, &str)],
    args: &[&str],
) -> Value {
    let mut cmd = Command::new(orbit_bin);
    cmd.env_remove("ORBIT_AGENT_ID")
        .env_remove("ORBIT_HOST_ID")
        .env_remove("ORBIT_MCP_TOKEN");
    cmd.arg("--home").arg(orbit_home).arg("--json").args(args);
    cmd.env("ORBIT_HOME", orbit_home);
    if let Some(h) = sys_home {
        cmd.env("HOME", h);
    }
    if let Some(p) = path_env {
        cmd.env("PATH", p);
    }
    for (k, v) in extra_env {
        cmd.env(k, v);
    }
    let out = cmd.output().expect("run orbit CLI");
    assert!(
        out.status.success(),
        "orbit {:?} failed:\nstdout: {}\nstderr: {}",
        args,
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    serde_json::from_slice(&out.stdout).unwrap_or_else(
        |_| json!({ "raw": String::from_utf8_lossy(&out.stdout).trim().to_string() }),
    )
}

/// Construct a seed `WorkspaceSummary` for SQLite-level store/pagination tests.
pub fn make_seed_workspace(ws_id: &str, cwd: &str, title: &str) -> WorkspaceSummary {
    let now = Utc::now();
    WorkspaceSummary {
        workspace_id: ws_id.into(),
        title: title.into(),
        cwd: cwd.into(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: WorkspaceSetupStatus::Idle,
        mission_goal: None,
        project_root: None,
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    }
}

/// Construct a seed `AgentSummary` for SQLite-level store/pagination tests.
pub fn make_seed_agent(agent_id: &str, ws_id: &str, cwd: &str, title: &str) -> AgentSummary {
    let now = Utc::now();
    AgentSummary {
        agent_id: agent_id.into(),
        workspace_id: ws_id.into(),
        cwd: cwd.into(),
        title: title.into(),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::AcceptEdits,
        status: AgentStatus::Idle,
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
        attention: AttentionState::None,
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
        foreground_phase: None,
    }
}
