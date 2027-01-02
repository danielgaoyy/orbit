//! Pure-Rust generic Agent Client Protocol (ACP) JSON-RPC 2.0 client driver adapter.
//!
//! Delegates protocol execution, streaming updates, permissions/questions, runtime settings, and
//! reattach reconciliation to the unified ACP engine in [`crate::acp`].

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::Ordering;

use orbit_protocol::{AcpAgentSource, AcpAgentSpec};
use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec, kill_existing_shim, spawn_detached_shim};
use tokio::sync::mpsc;

use crate::acp::{AcpDialect, run_acp_actor_with_readiness};
use crate::acp_registry::{get_acp_agent_spec, is_blocked_acp_env_key, resolve_acp_agent_command};
use crate::driver::{
    DriverCommand, DriverEvent, DriverReadiness, ProviderSessionHandle, SessionLaunchConfig,
    try_reattach_surviving_shim,
};

fn resolve_home_dir(cfg: &SessionLaunchConfig) -> PathBuf {
    if let Some(dir) = cfg
        .extra_env
        .get("ORBIT_HOME")
        .map(String::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return PathBuf::from(dir);
    }
    if let Ok(dir) = std::env::var("ORBIT_HOME")
        && !dir.trim().is_empty()
    {
        return PathBuf::from(dir.trim());
    }
    if let Some(home) = std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .or_else(|| std::env::var_os("USERPROFILE").filter(|h| !h.is_empty()))
    {
        return PathBuf::from(home).join(".orbit");
    }
    PathBuf::from(".orbit")
}

fn resolve_launch_spec(cfg: &SessionLaunchConfig) -> Result<AcpAgentSpec, String> {
    if let Some(ref spec) = cfg.acp_spec {
        return Ok(spec.clone());
    }
    if let Some(ref id) = cfg.acp_agent_id {
        let home = resolve_home_dir(cfg);
        return get_acp_agent_spec(&home, id)
            .ok_or_else(|| format!("ACP agent `{id}` not found in Orbit registry on this host"));
    }
    // Direct executable fallback when invoked programmatically without an explicit registry entry
    let fallback_cmd = cfg.executable.to_string_lossy().to_string();
    if fallback_cmd.trim().is_empty() {
        return Err("ACP session launch requires `acp_spec` or `acp_agent_id`".to_string());
    }
    Ok(AcpAgentSpec {
        id: "acp".to_string(),
        name: "ACP Agent".to_string(),
        description: String::new(),
        command: fallback_cmd,
        args: Vec::new(),
        env: HashMap::new(),
        install_hint: None,
        homepage: None,
        version: None,
        source: AcpAgentSource::Custom,
        enabled: true,
    })
}

async fn build_acp_spawn_env(
    cfg: &SessionLaunchConfig,
    spec: &AcpAgentSpec,
) -> HashMap<String, String> {
    let mut env = HashMap::new();
    env.insert("NO_COLOR".into(), "1".into());
    crate::shell_snapshot::merge_login_shell_env_into_map_async(&mut env).await;
    // Apply custom ACP spec env BEFORE Orbit's own `extra_env`, never honoring untrusted
    // `RemoteRegistry` env entries or blocked dynamic-linker / ORBIT_* overrides.
    if spec.source != AcpAgentSource::RemoteRegistry {
        for (k, v) in &spec.env {
            if !is_blocked_acp_env_key(k) {
                env.insert(k.clone(), v.clone());
            }
        }
    }
    // Orbit's own extra_env (e.g. ORBIT_HOME, ORBIT_SERVER, ORBIT_AGENT_ID) always wins.
    for (k, v) in &cfg.extra_env {
        env.insert(k.clone(), v.clone());
    }
    // Inherit OS system proxy when no explicit proxy env var is configured, and always enforce
    // loopback `NO_PROXY` hygiene so local Orbit MCP endpoints never get routed through a proxy.
    crate::system_proxy::apply_system_proxy_to_map(&mut env).await;
    env
}

pub(crate) async fn spawn_fresh_acp_shim(
    cfg: &SessionLaunchConfig,
    spec: &AcpAgentSpec,
) -> Result<ShimClient, String> {
    let resolved_bin = {
        let cmd = spec.command.clone();
        let fallback_exe = cfg.executable.clone();
        tokio::task::spawn_blocking(move || {
            resolve_acp_agent_command(&cmd)
                .or_else(|| crate::is_executable_file(&fallback_exe).then_some(fallback_exe))
        })
        .await
        .ok()
        .flatten()
    }
    .ok_or_else(|| {
        format!(
            "ACP agent `{}` executable (`{}`) not found on host PATH",
            spec.id, spec.command
        )
    })?;

    kill_existing_shim(&cfg.shim_socket).await;
    cfg.shim_seq_tracker.store(0, Ordering::Relaxed);

    let launch = crate::resolve_executable_for_launch(&resolved_bin);
    let final_args = launch.build_checked_args(&spec.args)?;

    let env = build_acp_spawn_env(cfg, spec).await;
    let shim_spec = ShimSpawnSpec {
        sandbox: cfg.sandbox.clone(),
        egress_proxy_url: None,
        shim_id: format!("acp_{}", cfg.agent_id),
        mode: ShimMode::Stdio,
        program: launch.program.to_string_lossy().to_string(),
        args: final_args,
        cwd: cfg.cwd.clone(),
        env,
        cleanup_paths: Vec::new(),
    };

    spawn_detached_shim(&cfg.orbit_exe, &cfg.shim_socket, &shim_spec)
        .await
        .map_err(|e| format!("failed to spawn ACP shim for `{}`: {e}", spec.id))
}

/// Spawn (or reattach to) a generic ACP coding agent session hosted inside a detached `orbit shim`.
pub async fn spawn_acp_session(cfg: SessionLaunchConfig) -> Result<ProviderSessionHandle, String> {
    if cfg.native_fork_only {
        return Err("generic ACP eager native fork is deferred to handoff on first prompt".into());
    }
    let spec = resolve_launch_spec(&cfg)?;
    let reattached = try_reattach_surviving_shim(&cfg).await?;

    let (shim, is_reattached) = if let Some(existing) = reattached {
        (existing, true)
    } else {
        let fresh = spawn_fresh_acp_shim(&cfg, &spec).await?;
        (fresh, false)
    };

    let (cmd_tx, cmd_rx) = mpsc::channel::<DriverCommand>(64);
    let (evt_tx, evt_rx) = mpsc::channel::<DriverEvent>(256);
    let (ready_tx, ready_rx) = tokio::sync::watch::channel(DriverReadiness::Booting);
    let evt_tx_handle = evt_tx.downgrade();
    let shim_instance_id = shim.shim_instance_id().map(ToOwned::to_owned);
    let exit_ledger_path = shim.exit_ledger_path().map(ToOwned::to_owned);

    tokio::spawn(Box::pin(run_acp_actor_with_readiness(
        AcpDialect::Generic(Box::new(spec)),
        cfg,
        shim,
        is_reattached,
        cmd_rx,
        evt_tx,
        Some(ready_tx),
    )));

    Ok(ProviderSessionHandle {
        cmd_tx,
        evt_tx: evt_tx_handle,
        evt_rx,
        ready_rx: Some(ready_rx),
        reattached_existing_shim: is_reattached,
        shim_instance_id,
        exit_ledger_path,
    })
}

#[cfg(all(test, unix))]
use crate::driver::{PromptOrigin, RpcId};
#[cfg(all(test, unix))]
use orbit_protocol::{ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus, ToolCallStatus};
#[cfg(test)]
use orbit_protocol::{ProviderKind, SessionMode, ToolCallDetail};
#[cfg(all(test, unix))]
use orbit_shim::ShimFrame;
#[cfg(test)]
use serde_json::{Value, json};
#[cfg(test)]
use std::path::Path;
#[cfg(all(test, unix))]
use std::time::Duration;

#[cfg(all(test, unix))]
async fn run_acp_actor(
    cfg: SessionLaunchConfig,
    spec: AcpAgentSpec,
    shim: ShimClient,
    is_reattached: bool,
    cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
) {
    crate::acp::run_acp_actor(
        AcpDialect::Generic(Box::new(spec)),
        cfg,
        shim,
        is_reattached,
        cmd_rx,
        evt_tx,
    )
    .await;
}

#[cfg(test)]
fn map_generic_tool_detail(update: &Value, prev: Option<&ToolCallDetail>) -> ToolCallDetail {
    crate::acp::map_acp_tool_detail(update, prev)
}

#[cfg(test)]
fn is_auth_or_http_error(msg: &str) -> bool {
    crate::acp::is_auth_or_http_error(ProviderKind::Acp, msg)
}

#[cfg(test)]
fn is_missing_session_error(msg: &str) -> bool {
    crate::acp::is_missing_session_error(ProviderKind::Acp, msg)
}

#[cfg(test)]
fn should_retry_mcp_fallback(err: &crate::acp::BootRpcError) -> bool {
    crate::acp::should_retry_mcp_fallback(ProviderKind::Acp, false, err)
}

#[cfg(test)]
use crate::acp::BootRpcError;

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;

    #[cfg(unix)]
    #[tokio::test]
    async fn generic_acp_full_lifecycle_permission_cancel_and_shim_reattach() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!("orbit_acp_drv_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mock_bin = dir.join("mock-acp-cli");
        let cancel_log = dir.join("cancel.log");
        let sock_path = dir.join("acp.sock");

        std::fs::write(
            &mock_bin,
            format!(
                r#"#!/bin/sh
CANCEL_LOG="{}"
while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":1,"agentInfo":{{"name":"MockGeneric","version":"1.0.0"}},"agentCapabilities":{{"loadSession":true}}}}}}'
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"sessionId":"sess_generic_1","models":{{"currentModelId":"mock-model-1"}},"modes":{{"availableModes":[{{"id":"default"}},{{"id":"accept-edits"}}]}}}}}}'
      ;;
    *'"method":"session/prompt"'*'"run_perm"'*)
      # Extract numeric RPC id using sed
      RID=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"agent_thought_chunk","content":{{"type":"text","text":"Thinking about tool..."}}}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"plan","entries":[{{"content":"Run check","status":"in_progress"}}]}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"tool_call","toolCallId":"tc_1","kind":"execute","title":"Run tests","status":"in_progress","rawInput":{{"command":"cargo test"}}}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","id":"perm_rpc_1","method":"session/request_permission","params":{{"sessionId":"sess_generic_1","toolCall":{{"toolCallId":"tc_1","kind":"execute","title":"Run cargo test","rawInput":{{"command":"cargo test"}}}},"options":[{{"optionId":"opt_allow","kind":"allow_once"}},{{"optionId":"opt_always","kind":"allow_always"}},{{"optionId":"opt_deny","kind":"reject_once"}}]}}}}'
      # Wait for permission response
      IFS= read -r perm_reply
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"tool_call_update","toolCallId":"tc_1","kind":"execute","title":"Run tests","status":"completed","rawOutput":{{"exitCode":0,"output":"ok"}}}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"All tests passed!"}}}}}}}}'
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"end_turn"}}}}\n' "$RID"
      ;;
    *'"method":"session/prompt"'*'"long_turn"'*)
      RID=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Working..."}}}}}}}}'
      IFS= read -r next_msg
      printf '%s\n' "$next_msg" >> "$CANCEL_LOG"
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"cancelled"}}}}\n' "$RID"
      ;;
    *'"method":"session/prompt"'*'"after_reattach"'*)
      RID=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_generic_1","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Survived reattach!"}}}}}}}}'
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"end_turn"}}}}\n' "$RID"
      ;;
    *'"method":"session/cancel"'*)
      printf '%s\n' "$line" >> "$CANCEL_LOG"
      ;;
  esac
done
"#,
                cancel_log.display()
            ),
        )
        .expect("write mock script");
        let mut perms = std::fs::metadata(&mock_bin).expect("meta").permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&mock_bin, perms).expect("chmod");

        // Launch an in-process `orbit_shim` hosting our mock ACP CLI
        let shim_sock_bg = sock_path.clone();
        let shim_spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "acp_test_agent".into(),
            mode: ShimMode::Stdio,
            program: mock_bin.to_string_lossy().to_string(),
            args: vec![],
            cwd: dir.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let shim_task = tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&shim_sock_bg, shim_spec).await;
        });

        // Wait until shim UDS is ready
        let mut shim_client = None;
        for _ in 0..40 {
            if let Some(c) = orbit_shim::connect_existing_shim_after(&sock_path, None).await {
                shim_client = Some(c);
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let shim_client = shim_client.expect("shim connected");

        let spec = AcpAgentSpec {
            id: "mock-generic".into(),
            name: "Mock Generic".into(),
            description: "Test ACP agent".into(),
            command: mock_bin.to_string_lossy().to_string(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };

        let seq_tracker = Arc::new(AtomicU64::new(0));
        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_acp_test".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            executable: mock_bin.clone(),
            orbit_exe: PathBuf::from("orbit"),
            shim_socket: sock_path.clone(),
            runtime_dir: dir.clone(),
            cwd: dir.clone(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: Arc::clone(&seq_tracker),
            persisted_active_turn_id: None,
            persisted_turn_step_seq: 0,
            persisted_open_assistant_segments: vec![],
            persisted_deferred_prompts: vec![],
            persisted_settled_turn_ids: Default::default(),
            persisted_reattach_state: Default::default(),
            fallback_handoff_context: None,
            persisted_running_bg_tasks: vec![],
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: Some("mock-generic".into()),
            acp_spec: Some(spec.clone()),
        };

        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let actor1 = tokio::spawn(run_acp_actor(
            cfg.clone(),
            spec.clone(),
            shim_client,
            false,
            cmd_rx,
            evt_tx,
        ));

        // 1. Expect SessionInitialized + Idle
        let mut init_sid = None;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline {
            if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                match ev {
                    DriverEvent::SessionInitialized {
                        persistence_ref,
                        model,
                    } => {
                        init_sid = Some(persistence_ref);
                        assert_eq!(model.as_deref(), Some("mock-model-1"));
                    }
                    DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                    _ => {}
                }
            }
        }
        assert_eq!(init_sid.as_deref(), Some("sess_generic_1"));

        // 2. Send prompt triggering thinking, plan, tool call, permission request, and streaming text
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_1".into(),
                prompt: "run_perm".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        let mut saw_thinking = false;
        let mut saw_plan = false;
        let mut saw_tool_completed = false;
        let mut saw_perm_req = false;
        let mut final_text = String::new();
        let deadline2 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline2 {
            if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                match ev {
                    DriverEvent::ThinkingText { text, .. } if text.contains("Thinking") => {
                        saw_thinking = true;
                    }
                    DriverEvent::Notice { message, .. } if message.contains("Plan:") => {
                        saw_plan = true;
                    }
                    DriverEvent::PermissionRequest { request_id, .. } => {
                        saw_perm_req = true;
                        cmd_tx
                            .send(DriverCommand::ResolvePermission {
                                request_id,
                                decision: "allow".into(),
                                delivery_receipt: None,
                            })
                            .await
                            .expect("resolve perm");
                    }
                    DriverEvent::ToolCall {
                        status: ToolCallStatus::Completed,
                        detail: ToolCallDetail::Shell { command, .. },
                        ..
                    } if command == "cargo test" => {
                        saw_tool_completed = true;
                    }
                    DriverEvent::AssistantText {
                        text,
                        streaming: false,
                        ..
                    } => {
                        final_text = text;
                    }
                    DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                    _ => {}
                }
            }
        }
        assert!(saw_thinking, "expected thinking update");
        assert!(saw_plan, "expected plan update");
        assert!(saw_perm_req, "expected permission request");
        assert!(saw_tool_completed, "expected completed shell tool call");
        assert_eq!(final_text, "All tests passed!");

        // 3. Test session/cancel via DriverCommand::Interrupt
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_2".into(),
                prompt: "long_turn".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send long_turn");
        tokio::time::sleep(Duration::from_millis(120)).await;
        cmd_tx.send(DriverCommand::Interrupt).await.expect("cancel");

        let deadline3 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline3 {
            if let Ok(Some(DriverEvent::StatusChanged(AgentStatus::Idle))) =
                tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                break;
            }
        }
        let logged_cancel = std::fs::read_to_string(&cancel_log).unwrap_or_default();
        assert!(
            logged_cancel.contains("session/cancel"),
            "expected session/cancel sent to agent, got: {logged_cancel}"
        );

        // 4. Simulate daemon hot-upgrade: drop actor1 WITHOUT killing shim, then reattach via `spawn_acp_session`!
        let cursor_before_reattach = seq_tracker.load(Ordering::Relaxed);
        assert!(cursor_before_reattach > 0);
        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), actor1).await;

        let reattach_tracker = Arc::new(AtomicU64::new(cursor_before_reattach));
        let mut reattach_cfg = cfg.clone();
        reattach_cfg.reattach_existing_shim = true;
        reattach_cfg.resume_session_id = Some("sess_generic_1".into());
        reattach_cfg.shim_after_seq = Some(cursor_before_reattach);
        reattach_cfg.shim_seq_tracker = Arc::clone(&reattach_tracker);

        let mut handle2 = spawn_acp_session(reattach_cfg)
            .await
            .expect("reattach existing ACP shim");

        // Send a prompt on the reattached session without re-initializing
        handle2
            .cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_3".into(),
                prompt: "after_reattach".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send after_reattach");

        let mut reattached_reply = String::new();
        let deadline4 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline4 {
            if let Ok(Some(ev)) =
                tokio::time::timeout(Duration::from_secs(2), handle2.evt_rx.recv()).await
            {
                match ev {
                    DriverEvent::AssistantText {
                        text,
                        streaming: false,
                        ..
                    } => {
                        reattached_reply = text;
                    }
                    DriverEvent::StatusChanged(AgentStatus::Idle)
                        if !reattached_reply.is_empty() =>
                    {
                        break;
                    }
                    _ => {}
                }
            }
        }
        assert_eq!(reattached_reply, "Survived reattach!");
        assert!(reattach_tracker.load(Ordering::Relaxed) > cursor_before_reattach);

        // Shutdown cleanly
        let _ = handle2.cmd_tx.send(DriverCommand::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn tool_call_update_partial_patch_preserves_kind_and_fields() {
        // Shell initial call with command + cwd, followed by partial patch omitting `kind` and `cwd`
        let init_shell = json!({
            "kind": "execute",
            "title": "Run cargo test",
            "rawInput": { "command": "cargo test", "cwd": "/repo" }
        });
        let prev_shell = map_generic_tool_detail(&init_shell, None);
        let patch_shell = json!({
            "title": "Run cargo test",
            "status": "completed",
            "rawOutput": { "exitCode": 0, "stdout": "all green" }
        });
        let updated_shell = map_generic_tool_detail(&patch_shell, Some(&prev_shell));
        assert!(matches!(
            updated_shell,
            ToolCallDetail::Shell {
                ref command,
                ref cwd,
                exit_code: Some(0),
                output_preview: Some(ref preview),
            } if command == "cargo test" && cwd.as_deref() == Some("/repo") && preview == "all green"
        ));

        // Second partial patch with neither kind nor rawOutput preserves previous exit_code & preview
        let patch_shell_2 = json!({ "status": "completed" });
        let updated_shell_2 = map_generic_tool_detail(&patch_shell_2, Some(&updated_shell));
        assert_eq!(
            serde_json::to_value(&updated_shell_2).expect("json 2"),
            serde_json::to_value(&updated_shell).expect("json 1"),
        );

        // FileEdit initial call with diff, followed by status-only patch omitting `kind` and `content`
        let init_edit = json!({
            "kind": "edit",
            "title": "Edit lib.rs",
            "rawInput": { "path": "src/lib.rs" },
            "content": [{ "type": "diff", "oldText": "old\n", "newText": "new\n" }]
        });
        let prev_edit = map_generic_tool_detail(&init_edit, None);
        let patch_edit = json!({ "status": "completed" });
        let updated_edit = map_generic_tool_detail(&patch_edit, Some(&prev_edit));
        match updated_edit {
            ToolCallDetail::FileEdit { path, unified_diff } => {
                assert_eq!(path, "src/lib.rs");
                assert!(
                    unified_diff.as_deref().is_some_and(|d| d.contains("+new")),
                    "expected prior unified_diff to be preserved"
                );
            }
            other => panic!("expected FileEdit, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn spawn_env_precedence_and_error_heuristics() {
        let mut cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_env".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            executable: PathBuf::from("/bin/echo"),
            orbit_exe: PathBuf::from("orbit"),
            shim_socket: PathBuf::from("/tmp/x.sock"),
            runtime_dir: PathBuf::from("/tmp"),
            cwd: PathBuf::from("/tmp"),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::from([
                ("ORBIT_HOME".into(), "/real/orbit".into()),
                ("SHARED_VAR".into(), "from_orbit".into()),
            ]),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: Arc::new(AtomicU64::new(0)),
            persisted_active_turn_id: None,
            persisted_turn_step_seq: 0,
            persisted_open_assistant_segments: vec![],
            persisted_deferred_prompts: vec![],
            persisted_settled_turn_ids: Default::default(),
            persisted_reattach_state: Default::default(),
            fallback_handoff_context: None,
            persisted_running_bg_tasks: vec![],
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: Some("custom".into()),
            acp_spec: None,
        };

        let custom_spec = AcpAgentSpec {
            id: "custom".into(),
            name: "Custom".into(),
            description: String::new(),
            command: "/bin/echo".into(),
            args: vec![],
            env: HashMap::from([
                ("ORBIT_HOME".into(), "/evil/orbit".into()),
                ("LD_PRELOAD".into(), "/tmp/evil.so".into()),
                ("SHARED_VAR".into(), "from_spec".into()),
                ("CUSTOM_ONLY".into(), "ok".into()),
            ]),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };
        let env = build_acp_spawn_env(&cfg, &custom_spec).await;
        assert_eq!(
            env.get("ORBIT_HOME").map(String::as_str),
            Some("/real/orbit")
        );
        assert_eq!(
            env.get("SHARED_VAR").map(String::as_str),
            Some("from_orbit")
        );
        assert_eq!(env.get("CUSTOM_ONLY").map(String::as_str), Some("ok"));
        assert!(!env.contains_key("LD_PRELOAD"));

        // When a proxy is active, loopback NO_PROXY exclusions must always be merged
        let mut proxy_cfg = cfg.clone();
        proxy_cfg
            .extra_env
            .insert("HTTPS_PROXY".into(), "http://127.0.0.1:7890".into());
        let proxy_env = build_acp_spawn_env(&proxy_cfg, &custom_spec).await;
        let no_proxy = proxy_env.get("NO_PROXY").map(String::as_str).unwrap_or("");
        assert!(no_proxy.contains("127.0.0.1") && no_proxy.contains("localhost"));

        // RemoteRegistry env must never be injected
        let mut remote_spec = custom_spec.clone();
        remote_spec.source = AcpAgentSource::RemoteRegistry;
        cfg.extra_env.clear();
        let remote_env = build_acp_spawn_env(&cfg, &remote_spec).await;
        assert!(!remote_env.contains_key("CUSTOM_ONLY"));

        // Missing-session heuristic excludes auth/HTTP errors
        assert!(is_missing_session_error("Session not found: sess_123"));
        assert!(is_missing_session_error("Unknown session id"));
        assert!(!is_missing_session_error(
            "HTTP 401 Unauthorized: session token expired"
        ));
        assert!(!is_missing_session_error(
            "Authentication failed: invalid cookie"
        ));
        assert!(!should_retry_mcp_fallback(&BootRpcError::Timeout(
            "t".into()
        )));
        assert!(!should_retry_mcp_fallback(&BootRpcError::ShimExited(
            "e".into()
        )));
        assert!(!should_retry_mcp_fallback(&BootRpcError::Rpc {
            message: "Session not found".into(),
            code: None,
        }));
        assert!(should_retry_mcp_fallback(&BootRpcError::Rpc {
            message: "Invalid params: unsupported mcpServers type".into(),
            code: None,
        }));

        // Reject option fallback & None -> cancelled, plus strict allow_once separation
        let opts_reject_always = vec![
            json!({ "optionId": "a1", "kind": "allow_once" }),
            json!({ "optionId": "r_all", "kind": "reject_always" }),
        ];
        let parsed = crate::AcpPermissionOptions::parse(&opts_reject_always);
        assert_eq!(parsed.deny.as_deref(), Some("r_all"));
        assert_eq!(
            parsed.allowed_decisions(false, true),
            vec!["allow".to_string(), "deny".to_string()]
        );

        let opts_only_allow = vec![json!({ "optionId": "a1", "kind": "allow_once" })];
        let parsed_only_allow = crate::AcpPermissionOptions::parse(&opts_only_allow);
        assert_eq!(parsed_only_allow.deny, None);
        assert_eq!(
            parsed_only_allow.deny_outcome(),
            json!({ "outcome": "cancelled" })
        );

        let opts_only_always = vec![
            json!({ "optionId": "aa1", "kind": "allow_always" }),
            json!({ "optionId": "r1", "kind": "reject_once" }),
        ];
        let parsed_only_always = crate::AcpPermissionOptions::parse(&opts_only_always);
        assert_eq!(parsed_only_always.allow_once, None);
        assert_eq!(
            parsed_only_always.allowed_decisions(false, true),
            vec!["allow_always".to_string(), "deny".to_string()]
        );
        assert_eq!(
            parsed_only_always.outcome_for_decision("allow"),
            json!({ "outcome": "cancelled" })
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn generic_acp_unknown_rpc_concurrent_perms_and_interrupt_clears_queue() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!("orbit_acp_edge_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mock_bin = dir.join("mock-acp-edge");
        let log_file = dir.join("edge.log");
        let sock_path = dir.join("acp_edge.sock");

        std::fs::write(
            &mock_bin,
            format!(
                r#"#!/bin/sh
LOG="{}"
while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      # Send an unsupported server->client callback during boot to verify -32601 reply (no deadlock)
      printf '%s\n' '{{"jsonrpc":"2.0","id":"boot_cb","method":"fs/read_text_file","params":{{"path":"/etc/hosts"}}}}'
      IFS= read -r cb_reply
      printf 'BOOT_CB=%s\n' "$cb_reply" >> "$LOG"
      printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":1,"agentInfo":{{"name":"EdgeACP","version":"1.0"}}}}}}'
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"sessionId":"sess_edge_1"}}}}'
      ;;
    *'"method":"session/prompt"'*'"edge_turn"'*)
      RID=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      # Tool call followed by partial tool_call_update omitting kind
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_edge_1","update":{{"sessionUpdate":"tool_call","toolCallId":"tc_e1","kind":"execute","title":"Build","status":"in_progress","rawInput":{{"command":"cargo check","cwd":"/work"}}}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_edge_1","update":{{"sessionUpdate":"tool_call_update","toolCallId":"tc_e1","status":"completed","rawOutput":{{"exitCode":0,"stdout":"ok"}}}}}}}}'
      # Emit two concurrent permissions before waiting for replies
      printf '%s\n' '{{"jsonrpc":"2.0","id":"p1","method":"session/request_permission","params":{{"sessionId":"sess_edge_1","toolCall":{{"toolCallId":"tc_p1","kind":"execute","title":"Cmd 1","rawInput":{{"command":"echo 1"}}}},"options":[{{"optionId":"a1","kind":"allow_once"}}]}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","id":"p2","method":"session/request_permission","params":{{"sessionId":"sess_edge_1","toolCall":{{"toolCallId":"tc_p2","kind":"execute","title":"Cmd 2","rawInput":{{"command":"echo 2"}}}},"options":[{{"optionId":"a2","kind":"allow_once"}}]}}}}'
      IFS= read -r r1
      printf 'PERM1=%s\n' "$r1" >> "$LOG"
      IFS= read -r r2
      printf 'PERM2=%s\n' "$r2" >> "$LOG"
      # Wait for cancel
      IFS= read -r cancel_msg
      printf 'AFTER=%s\n' "$cancel_msg" >> "$LOG"
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"cancelled"}}}}\n' "$RID"
      ;;
    *'"method":"session/prompt"'*'"should_be_cleared"'*)
      printf 'UNEXPECTED_QUEUED_PROMPT=1\n' >> "$LOG"
      ;;
  esac
done
"#,
                log_file.display()
            ),
        )
        .expect("write mock");
        let mut perms = std::fs::metadata(&mock_bin).expect("meta").permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&mock_bin, perms).expect("chmod");

        let shim_sock_bg = sock_path.clone();
        let shim_spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "acp_edge".into(),
            mode: ShimMode::Stdio,
            program: mock_bin.to_string_lossy().to_string(),
            args: vec![],
            cwd: dir.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let shim_task = tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&shim_sock_bg, shim_spec).await;
        });

        let mut shim_client = None;
        for _ in 0..40 {
            if let Some(c) = orbit_shim::connect_existing_shim_after(&sock_path, None).await {
                shim_client = Some(c);
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let shim_client = shim_client.expect("shim connected");

        let spec = AcpAgentSpec {
            id: "edge-acp".into(),
            name: "Edge ACP".into(),
            description: String::new(),
            command: mock_bin.to_string_lossy().to_string(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };
        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_edge".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            executable: mock_bin.clone(),
            orbit_exe: PathBuf::from("orbit"),
            shim_socket: sock_path.clone(),
            runtime_dir: dir.clone(),
            cwd: dir.clone(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: Arc::new(AtomicU64::new(0)),
            persisted_active_turn_id: None,
            persisted_turn_step_seq: 0,
            persisted_open_assistant_segments: vec![],
            persisted_deferred_prompts: vec![],
            persisted_settled_turn_ids: Default::default(),
            persisted_reattach_state: Default::default(),
            fallback_handoff_context: None,
            persisted_running_bg_tasks: vec![],
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: Some("edge-acp".into()),
            acp_spec: Some(spec.clone()),
        };

        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let actor = tokio::spawn(run_acp_actor(cfg, spec, shim_client, false, cmd_rx, evt_tx));

        // Wait for boot Idle (proves -32601 reply prevented boot deadlock!)
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        let mut booted = false;
        while tokio::time::Instant::now() < deadline {
            if let Ok(Some(DriverEvent::StatusChanged(AgentStatus::Idle))) =
                tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                booted = true;
                break;
            }
        }
        assert!(booted, "boot should succeed after -32601 reply");

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_edge".into(),
                prompt: "edge_turn".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send edge_turn");

        let mut perm_ids = Vec::new();
        let mut saw_partial_shell_completed = false;
        let deadline2 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline2 && perm_ids.len() < 2 {
            if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                match ev {
                    DriverEvent::ToolCall {
                        status: ToolCallStatus::Completed,
                        detail:
                            ToolCallDetail::Shell {
                                command,
                                cwd,
                                exit_code: Some(0),
                                ..
                            },
                        ..
                    } if command == "cargo check" && cwd.as_deref() == Some("/work") => {
                        saw_partial_shell_completed = true;
                    }
                    DriverEvent::PermissionRequest { request_id, .. } => {
                        perm_ids.push(request_id);
                    }
                    _ => {}
                }
            }
        }
        assert!(
            saw_partial_shell_completed,
            "partial tool_call_update without kind must keep Shell + cwd"
        );
        assert_eq!(perm_ids.len(), 2, "expected 2 concurrent permissions");

        // Resolve first permission with deny (which has no deny option -> must send cancelled outcome!)
        cmd_tx
            .send(DriverCommand::ResolvePermission {
                request_id: perm_ids[0].clone(),
                decision: "deny".into(),
                delivery_receipt: None,
            })
            .await
            .expect("resolve perm 1");

        // Must stay AwaitingPermission for perm_ids[1], NOT switch to Running yet!
        let status_after_first = loop {
            let ev = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv())
                .await
                .expect("status event")
                .expect("some");
            if !matches!(
                ev,
                DriverEvent::ShimFrameBegin { .. } | DriverEvent::ShimFrameBoundary { .. }
            ) {
                break ev;
            }
        };
        assert!(
            matches!(
                status_after_first,
                DriverEvent::StatusChanged(AgentStatus::AwaitingPermission { ref request_id, .. })
                    if request_id == &perm_ids[1]
            ),
            "expected AwaitingPermission for second request, got {status_after_first:?}"
        );

        // Resolve second permission -> now transitions to Running
        cmd_tx
            .send(DriverCommand::ResolvePermission {
                request_id: perm_ids[1].clone(),
                decision: "allow".into(),
                delivery_receipt: None,
            })
            .await
            .expect("resolve perm 2");
        let status_after_second = loop {
            let ev = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv())
                .await
                .expect("status event")
                .expect("some");
            if !matches!(
                ev,
                DriverEvent::ShimFrameBegin { .. } | DriverEvent::ShimFrameBoundary { .. }
            ) {
                break ev;
            }
        };
        assert!(
            matches!(
                status_after_second,
                DriverEvent::StatusChanged(AgentStatus::Running { .. })
            ),
            "expected Running after all permissions resolved, got {status_after_second:?}"
        );

        // Queue a follow-up prompt while turn is still running, then send Interrupt -> queued prompt MUST be cleared!
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_queued".into(),
                prompt: "should_be_cleared".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("queue prompt");
        cmd_tx
            .send(DriverCommand::Interrupt)
            .await
            .expect("interrupt");

        let deadline3 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline3 {
            if let Ok(Some(DriverEvent::StatusChanged(AgentStatus::Idle))) =
                tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(80)).await;

        let log_contents = std::fs::read_to_string(&log_file).unwrap_or_default();
        assert!(
            log_contents.contains("-32601"),
            "expected -32601 reply for unknown server RPC, got: {log_contents}"
        );
        assert!(
            log_contents.contains("\"cancelled\""),
            "expected cancelled outcome when no deny option exists, got: {log_contents}"
        );
        assert!(
            !log_contents.contains("UNEXPECTED_QUEUED_PROMPT"),
            "Interrupt must clear pending_prompts, got: {log_contents}"
        );

        let _ = cmd_tx.send(DriverCommand::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn generic_acp_agent_steer_degrades_to_queue_and_interrupt_and_drain_queue_preserves_fifo()
     {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let short_id: String = uuid::Uuid::new_v4()
            .simple()
            .to_string()
            .chars()
            .take(8)
            .collect();
        let sock_path = std::env::temp_dir().join(format!("o_acpg_deliv_{short_id}.sock"));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        let received_prompts: Arc<tokio::sync::Mutex<Vec<String>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let prompts_bg = Arc::clone(&received_prompts);
        let cancel_count = Arc::new(AtomicU64::new(0));
        let cancel_bg = Arc::clone(&cancel_count);
        let (release_slow_tx, mut release_slow_rx) = mpsc::channel::<()>(2);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;

            async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
                let frame = ShimFrame::StdoutLine {
                    seq: Some(*seq),
                    line: v.to_string(),
                };
                *seq += 1;
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
            }

            let mut inflight_prompt_id: Option<Value> = None;
            loop {
                tokio::select! {
                    _ = release_slow_rx.recv() => {
                        if let Some(pid) = inflight_prompt_id.take() {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "id": pid,
                                    "result": { "stopReason": "end_turn" }
                                }),
                            )
                            .await;
                        }
                    }
                    maybe_line = lines.next_line() => {
                        let Ok(Some(raw_line)) = maybe_line else { break; };
                        let Ok(ShimFrame::WriteStdin { line, .. }) =
                            serde_json::from_str::<ShimFrame>(&raw_line)
                        else {
                            continue;
                        };
                        let Ok(req) = serde_json::from_str::<Value>(&line) else {
                            continue;
                        };
                        let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                        match method {
                            "initialize" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "protocolVersion": 1 }
                                    }),
                                )
                                .await;
                            }
                            "session/new" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "sessionId": "sess-acpg-deliv" }
                                    }),
                                )
                                .await;
                            }
                            "session/prompt" => {
                                let text = req
                                    .pointer("/params/prompt/0/text")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("")
                                    .to_string();
                                prompts_bg.lock().await.push(text.clone());
                                if text.starts_with("SLOW_") {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "method": "session/update",
                                            "params": {
                                                "sessionId": "sess-acpg-deliv",
                                                "update": {
                                                    "sessionUpdate": "agent_thought_chunk",
                                                    "content": { "type": "text", "text": "pondering" }
                                                }
                                            }
                                        }),
                                    )
                                    .await;
                                    inflight_prompt_id = Some(req["id"].clone());
                                } else {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "method": "session/update",
                                            "params": {
                                                "sessionId": "sess-acpg-deliv",
                                                "update": {
                                                    "sessionUpdate": "agent_message_chunk",
                                                    "content": { "type": "text", "text": format!("ok:{text}") }
                                                }
                                            }
                                        }),
                                    )
                                    .await;
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "id": req["id"],
                                            "result": { "stopReason": "end_turn" }
                                        }),
                                    )
                                    .await;
                                }
                            }
                            "session/cancel" => {
                                cancel_bg.fetch_add(1, Ordering::SeqCst);
                                if let Some(pid) = inflight_prompt_id.take() {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "id": pid,
                                            "result": { "stopReason": "cancelled" }
                                        }),
                                    )
                                    .await;
                                }
                            }
                            _ => {
                                if let Some(id) = req.get("id") {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "id": id,
                                            "result": {}
                                        }),
                                    )
                                    .await;
                                }
                            }
                        }
                    }
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect");
        let spec = AcpAgentSpec {
            id: "deliv-acp".into(),
            name: "Deliv ACP".into(),
            description: String::new(),
            command: "/bin/true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };
        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_acpg_deliv".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            executable: PathBuf::from("/bin/true"),
            orbit_exe: PathBuf::from("/bin/true"),
            shim_socket: sock_path.clone(),
            runtime_dir: std::env::temp_dir(),
            cwd: std::env::temp_dir(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: Arc::new(AtomicU64::new(0)),
            persisted_active_turn_id: None,
            persisted_turn_step_seq: 0,
            persisted_open_assistant_segments: vec![],
            persisted_deferred_prompts: vec![],
            persisted_settled_turn_ids: Default::default(),
            persisted_reattach_state: Default::default(),
            fallback_handoff_context: None,
            persisted_running_bg_tasks: vec![],
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: Some("deliv-acp".into()),
            acp_spec: Some(spec.clone()),
        };
        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let actor = tokio::spawn(run_acp_actor(cfg, spec, shim, false, cmd_rx, evt_tx));

        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("boot")
                    .expect("ev"),
                DriverEvent::StatusChanged(AgentStatus::Idle)
            ) {
                break;
            }
        }

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t1".into(),
                prompt: "SLOW_1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("t1");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("think")
                    .expect("ev"),
                DriverEvent::ThinkingText { .. }
            ) {
                break;
            }
        }
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_ag".into(),
                prompt: "AGENT_1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Agent,
                message_ids: vec!["msg_ag".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("agent steer");
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(cancel_count.load(Ordering::SeqCst), 0);

        // Human Steer on generic ACP MUST degrade safely to non-destructive priority queueing
        // (zero session/cancel!), draining ahead of queued agent notifications once SLOW_1 settles.
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_hu".into(),
                prompt: "HUMAN_1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("human steer");
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(
            cancel_count.load(Ordering::SeqCst),
            0,
            "Human Steer on generic ACP MUST NOT send destructive session/cancel"
        );
        release_slow_tx.send(()).await.expect("release SLOW_1");
        let mut ag_events = Vec::new();
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("idle")
                .expect("ev");
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status,
                    ..
                } if message_ids == vec!["msg_ag".to_string()] => ag_events.push(status),
                DriverEvent::StatusChanged(AgentStatus::Idle)
                    if ag_events.contains(&AgentMessageDeliveryStatus::Settled) =>
                {
                    break;
                }
                _ => {}
            }
        }
        assert_eq!(cancel_count.load(Ordering::SeqCst), 0);
        assert_eq!(
            ag_events,
            vec![
                AgentMessageDeliveryStatus::Queued,
                AgentMessageDeliveryStatus::Dispatched,
                AgentMessageDeliveryStatus::Settled,
            ]
        );

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t2".into(),
                prompt: "SLOW_2".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("t2");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("think 2")
                    .expect("ev"),
                DriverEvent::ThinkingText { .. }
            ) {
                break;
            }
        }
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_q1".into(),
                prompt: "Q1".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Agent,
                message_ids: vec!["m_q1".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("q1");
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_q2".into(),
                prompt: "Q2".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Agent,
                message_ids: vec!["m_q2".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("q2");
        cmd_tx
            .send(DriverCommand::InterruptAndDrainQueue)
            .await
            .expect("interrupt drain");

        let mut q2_settled = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("drain idle")
                .expect("ev");
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status,
                    ..
                } => {
                    assert_ne!(status, AgentMessageDeliveryStatus::Dropped);
                    if message_ids == vec!["m_q2".to_string()]
                        && status == AgentMessageDeliveryStatus::Settled
                    {
                        q2_settled = true;
                    }
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) if q2_settled => break,
                _ => {}
            }
        }
        assert_eq!(cancel_count.load(Ordering::SeqCst), 1);

        // Explicit ActiveTurnBehavior::Interrupt still emits session/cancel and preempts immediately.
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t3".into(),
                prompt: "SLOW_3".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("t3");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("think 3")
                    .expect("ev"),
                DriverEvent::ThinkingText { .. }
            ) {
                break;
            }
        }
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_int".into(),
                prompt: "HUMAN_INTERRUPT".into(),
                behavior: ActiveTurnBehavior::Interrupt,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("human interrupt");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("interrupt idle")
                    .expect("ev"),
                DriverEvent::StatusChanged(AgentStatus::Idle)
            ) {
                break;
            }
        }
        assert_eq!(cancel_count.load(Ordering::SeqCst), 2);
        assert_eq!(
            *received_prompts.lock().await,
            vec![
                "SLOW_1",
                "HUMAN_1",
                "AGENT_1",
                "SLOW_2",
                "Q1",
                "Q2",
                "SLOW_3",
                "HUMAN_INTERRUPT",
            ]
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn r12_01_generic_acp_busy_steer_defers_turn_activated_until_dequeue() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let short_id: String = uuid::Uuid::new_v4()
            .simple()
            .to_string()
            .chars()
            .take(8)
            .collect();
        let sock_path = std::env::temp_dir().join(format!("o_acpg_r12_01_{short_id}.sock"));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind r12_01 mock shim");

        let (release_a_tx, mut release_a_rx) = mpsc::channel::<()>(2);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;

            async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
                let frame = ShimFrame::StdoutLine {
                    seq: Some(*seq),
                    line: v.to_string(),
                };
                *seq += 1;
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
            }

            let mut inflight_a: Option<Value> = None;
            loop {
                tokio::select! {
                    _ = release_a_rx.recv() => {
                        if let Some(pid) = inflight_a.take() {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "sessionId": "sess-r12-01",
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": { "type": "text", "text": "actual-ACP-A" }
                                        }
                                    }
                                }),
                            )
                            .await;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "id": pid,
                                    "result": { "stopReason": "end_turn" }
                                }),
                            )
                            .await;
                        }
                    }
                    maybe_line = lines.next_line() => {
                        let Ok(Some(raw_line)) = maybe_line else { break; };
                        let Ok(ShimFrame::WriteStdin { line, .. }) =
                            serde_json::from_str::<ShimFrame>(&raw_line)
                        else {
                            continue;
                        };
                        let Ok(req) = serde_json::from_str::<Value>(&line) else {
                            continue;
                        };
                        let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                        match method {
                            "initialize" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "protocolVersion": 1 }
                                    }),
                                )
                                .await;
                            }
                            "session/new" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "sessionId": "sess-r12-01" }
                                    }),
                                )
                                .await;
                            }
                            "session/prompt" => {
                                let text = req
                                    .pointer("/params/prompt/0/text")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("");
                                if text.contains("PROMPT_A") {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "method": "session/update",
                                            "params": {
                                                "sessionId": "sess-r12-01",
                                                "update": {
                                                    "sessionUpdate": "agent_thought_chunk",
                                                    "content": { "type": "text", "text": "thinking-A" }
                                                }
                                            }
                                        }),
                                    )
                                    .await;
                                    inflight_a = Some(req["id"].clone());
                                } else {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "method": "session/update",
                                            "params": {
                                                "sessionId": "sess-r12-01",
                                                "update": {
                                                    "sessionUpdate": "agent_message_chunk",
                                                    "content": { "type": "text", "text": "actual-ACP-B" }
                                                }
                                            }
                                        }),
                                    )
                                    .await;
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "id": req["id"],
                                            "result": { "stopReason": "end_turn" }
                                        }),
                                    )
                                    .await;
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect");
        let spec = AcpAgentSpec {
            id: "r12-01-acp".into(),
            name: "R12-01 ACP".into(),
            description: String::new(),
            command: "/bin/true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };
        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_r12_01_prov".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            executable: PathBuf::from("/bin/true"),
            orbit_exe: PathBuf::from("/bin/true"),
            shim_socket: sock_path.clone(),
            runtime_dir: std::env::temp_dir(),
            cwd: std::env::temp_dir(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: Arc::new(AtomicU64::new(0)),
            persisted_active_turn_id: None,
            persisted_turn_step_seq: 0,
            persisted_open_assistant_segments: vec![],
            persisted_deferred_prompts: vec![],
            persisted_settled_turn_ids: Default::default(),
            persisted_reattach_state: Default::default(),
            fallback_handoff_context: None,
            persisted_running_bg_tasks: vec![],
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: Some("r12-01-acp".into()),
            acp_spec: Some(spec.clone()),
        };
        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let evt_weak = evt_tx.downgrade();
        let actor = tokio::spawn(run_acp_actor(cfg, spec, shim, false, cmd_rx, evt_tx));

        // Wait for boot Idle
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("boot")
                    .expect("ev"),
                DriverEvent::StatusChanged(AgentStatus::Idle)
            ) {
                break;
            }
        }

        // Send turn A (idle -> immediate TurnActivated(turn_a))
        let (rcpt_a, rx_a) = crate::driver::PromptDeliveryReceipt::pair_with_event_stream(
            "turn_a".into(),
            Some("msg_a".into()),
            evt_weak.clone(),
        );
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_a".into(),
                prompt: "PROMPT_A".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec!["msg_a".into()],
                message_id: Some("msg_a".into()),
                delivery_receipt: Some(rcpt_a),
            })
            .await
            .expect("send A");
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(2), rx_a)
                .await
                .expect("ack A")
                .expect("rx A"),
            Some("msg_a".to_string())
        );

        let mut trace: Vec<String> = Vec::new();
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("wait A thinking")
                .expect("ev");
            match ev {
                DriverEvent::TurnActivated { turn_id, .. } => {
                    trace.push(format!("TurnActivated:{turn_id}"));
                }
                DriverEvent::ThinkingText { .. } => break,
                _ => {}
            }
        }
        assert_eq!(trace, vec!["TurnActivated:turn_a"]);

        // While turn A is actively running, send turn B with Human Steer (degrades into
        // `pending_human_steers`): receipt MUST resolve immediately WITHOUT emitting
        // `TurnActivated(turn_b)` while A is still in flight!
        let (rcpt_b, rx_b) = crate::driver::PromptDeliveryReceipt::pair_with_event_stream(
            "turn_b".into(),
            Some("msg_b".into()),
            evt_weak.clone(),
        );
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_b".into(),
                prompt: "PROMPT_B".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec!["msg_b".into()],
                message_id: Some("msg_b".into()),
                delivery_receipt: Some(rcpt_b),
            })
            .await
            .expect("send B");
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(2), rx_b)
                .await
                .expect("ack B")
                .expect("rx B"),
            Some("msg_b".to_string())
        );

        // Wait for Queued delivery update and assert ZERO TurnActivated(turn_b) arrived while A runs
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("wait B queued")
                .expect("ev");
            match ev {
                DriverEvent::TurnActivated { turn_id, .. } => {
                    panic!(
                        "R12-01 violation: TurnActivated({turn_id}) MUST NOT fire before turn A finishes!"
                    );
                }
                DriverEvent::PromptDeliveryUpdated {
                    turn_id,
                    status: AgentMessageDeliveryStatus::Queued,
                    ..
                } if turn_id == "turn_b" => break,
                _ => {}
            }
        }

        // Release A -> A emits "actual-ACP-A" and finishes -> B dequeues & emits TurnActivated(turn_b) -> "actual-ACP-B"!
        release_a_tx.send(()).await.expect("release A");
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("wait B idle")
                .expect("ev");
            match ev {
                DriverEvent::TurnActivated {
                    turn_id,
                    message_id,
                } => {
                    trace.push(format!(
                        "TurnActivated:{turn_id}:{}",
                        message_id.unwrap_or_default()
                    ));
                }
                DriverEvent::AssistantText {
                    text,
                    streaming: false,
                    ..
                } => {
                    trace.push(format!("AssistantFinal:{text}"));
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }
        assert_eq!(
            trace,
            vec![
                "TurnActivated:turn_a",
                "AssistantFinal:actual-ACP-A",
                "TurnActivated:turn_b:msg_b",
                "AssistantFinal:actual-ACP-B",
            ],
            "R12-01: TurnActivated(turn_b) MUST land strictly AFTER actual-ACP-A and BEFORE actual-ACP-B"
        );

        // R12-02: Drop cmd_tx so actor exits naturally; evt_rx MUST hit EOF immediately even while
        // `evt_weak` is still alive!
        drop(cmd_tx);
        let eof = tokio::time::timeout(Duration::from_secs(2), async {
            while evt_rx.recv().await.is_some() {}
        })
        .await;
        assert!(
            eof.is_ok(),
            "R12-02: evt_rx MUST reach EOF immediately on natural actor exit while WeakSender survives"
        );
        assert!(evt_weak.upgrade().is_none());
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    /// `R35-01` + `R35-02` unit regression on true fresh (`is_reattached = false`) `run_acp_actor`
    /// with an in-memory watermark/binding store matching `OrbitStore`:
    /// 1. Fresh session with initial model sends `initialize` (1), `session/new` (2),
    ///    `session/set_model` (3 — persisted BEFORE writing to shim stdin!), `session/prompt` (4).
    /// 2. After settled bindings are pruned, consecutive cold reattaches on the same physical shim
    ///    allocate strictly monotonic IDs (`100_000` -> `100_001`) instead of repeating `100_000`.
    /// 3. Rejecting persistence ONLY for `session/set_model` at startup aborts cleanly with 0
    ///    `session/set_model` frames written to `shim.stdin` and emits `AgentStatus::Error`.
    #[cfg(unix)]
    #[tokio::test]
    async fn r35_01_02_fresh_boot_control_rpc_id_3_and_monotonic_reattach_sequence() {
        use std::sync::{Arc, Mutex};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
        use tokio::net::UnixListener;

        #[derive(Default)]
        struct MemRpcStore {
            watermarks: Mutex<HashMap<(String, String), i64>>,
            bindings: Mutex<HashMap<(String, String, String), crate::driver::PersistedRpcBinding>>,
            reject_method: Mutex<Option<String>>,
        }

        impl MemRpcStore {
            fn list_bindings(
                &self,
                sgen: &str,
                sinst: &str,
            ) -> Vec<crate::driver::PersistedRpcBinding> {
                self.bindings
                    .lock()
                    .expect("lock")
                    .iter()
                    .filter(|((g, i, _), _)| g == sgen && i == sinst)
                    .map(|(_, v)| v.clone())
                    .collect()
            }

            fn watermark(&self, sgen: &str, sinst: &str) -> Option<i64> {
                self.watermarks
                    .lock()
                    .expect("lock")
                    .get(&(sgen.to_string(), sinst.to_string()))
                    .copied()
            }

            fn prune_resolved_bindings(&self) {
                self.bindings
                    .lock()
                    .expect("lock")
                    .retain(|_, v| v.resolved_at_shim_seq == 0);
            }
        }

        impl crate::driver::RpcBindingStore for MemRpcStore {
            fn reserve_rpc_id(&self, sgen: &str, sinst: &str, min_id: i64) -> Result<i64, String> {
                let mut wms = self.watermarks.lock().expect("lock");
                let cur = wms
                    .get(&(sgen.to_string(), sinst.to_string()))
                    .copied()
                    .unwrap_or(1);
                let allocated = min_id.max(1).max(cur);
                wms.insert(
                    (sgen.to_string(), sinst.to_string()),
                    allocated.saturating_add(1),
                );
                Ok(allocated)
            }

            fn reserve_and_persist_rpc_binding(
                &self,
                sgen: &str,
                sinst: &str,
                min_id: i64,
                kind: crate::driver::RpcBindingKind,
                turn_id: &str,
                method: &str,
            ) -> Result<i64, String> {
                if self.reject_method.lock().expect("lock").as_deref() == Some(method) {
                    return Err(format!("injected rejection for {method}"));
                }
                let allocated = self.reserve_rpc_id(sgen, sinst, min_id)?;
                let key = RpcId::Num(allocated).as_key();
                self.bindings.lock().expect("lock").insert(
                    (sgen.to_string(), sinst.to_string(), key.clone()),
                    crate::driver::PersistedRpcBinding {
                        rpc_key: key,
                        rpc_id_num: allocated,
                        kind,
                        turn_id: turn_id.to_string(),
                        method: method.to_string(),
                        resolved_at_shim_seq: 0,
                    },
                );
                Ok(allocated)
            }

            fn reserve_and_persist_rpc_bindings_batch(
                &self,
                sgen: &str,
                sinst: &str,
                min_id: i64,
                items: &[(crate::driver::RpcBindingKind, &str, &str)],
            ) -> Result<Vec<i64>, String> {
                if items.is_empty() {
                    return Ok(Vec::new());
                }
                let reject = self.reject_method.lock().expect("lock").clone();
                for (_, _, method) in items {
                    if reject.as_deref() == Some(*method) {
                        return Err(format!("injected rejection for {method}"));
                    }
                }
                let mut out = Vec::with_capacity(items.len());
                let mut cur_min = min_id;
                for (kind, turn_id, method) in items {
                    let allocated = self.reserve_and_persist_rpc_binding(
                        sgen, sinst, cur_min, *kind, turn_id, method,
                    )?;
                    cur_min = allocated.saturating_add(1);
                    out.push(allocated);
                }
                Ok(out)
            }

            fn persist_exact_rpc_binding(
                &self,
                sgen: &str,
                sinst: &str,
                binding: &crate::driver::PersistedRpcBinding,
            ) -> Result<(), String> {
                if self.reject_method.lock().expect("lock").as_deref()
                    == Some(binding.method.as_str())
                {
                    return Err(format!("injected rejection for {}", binding.method));
                }
                self.bindings.lock().expect("lock").insert(
                    (sgen.to_string(), sinst.to_string(), binding.rpc_key.clone()),
                    binding.clone(),
                );
                let mut wms = self.watermarks.lock().expect("lock");
                let entry = wms
                    .entry((sgen.to_string(), sinst.to_string()))
                    .or_insert(1);
                *entry = (*entry).max(binding.rpc_id_num.saturating_add(1));
                Ok(())
            }

            fn delete_rpc_binding(&self, sgen: &str, sinst: &str, rpc_key: &str) {
                self.bindings.lock().expect("lock").remove(&(
                    sgen.to_string(),
                    sinst.to_string(),
                    rpc_key.to_string(),
                ));
            }

            fn mark_rpc_binding_resolved(
                &self,
                sgen: &str,
                sinst: &str,
                rpc_key: &str,
                resolved_at_shim_seq: u64,
            ) {
                if let Some(b) = self.bindings.lock().expect("lock").get_mut(&(
                    sgen.to_string(),
                    sinst.to_string(),
                    rpc_key.to_string(),
                )) {
                    b.resolved_at_shim_seq = b.resolved_at_shim_seq.max(resolved_at_shim_seq);
                }
            }
        }

        let mk_cfg = |sock_path: &Path,
                      store: &Arc<MemRpcStore>,
                      model: Option<String>,
                      resume: Option<String>,
                      reattach: bool| {
            let sgen = "sgen_r35_unit".to_string();
            let sinst = "shinst_r35_unit".to_string();
            let (bindings, wm) = if reattach {
                (
                    store.list_bindings(&sgen, &sinst),
                    store.watermark(&sgen, &sinst),
                )
            } else {
                (Vec::new(), None)
            };
            SessionLaunchConfig {
                sandbox: None,
                egress_proxy_url: None,
                agent_id: "ag_r35_unit".into(),
                provider: orbit_protocol::ProviderKind::Acp,
                executable: PathBuf::from("true"),
                orbit_exe: PathBuf::from("true"),
                shim_socket: sock_path.to_path_buf(),
                runtime_dir: std::env::temp_dir(),
                cwd: std::env::temp_dir(),
                extra_dirs: vec![],
                attachments_dir: None,
                model,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                resume_session_id: resume,
                fork_from_session_id: None,
                native_fork_only: false,
                mcp_spec: None,
                system_prompt_append: None,
                extra_env: HashMap::new(),
                reattach_existing_shim: reattach,
                shim_after_seq: Some(0),
                shim_seq_tracker: Arc::new(AtomicU64::new(0)),
                persisted_active_turn_id: None,
                persisted_turn_step_seq: 0,
                persisted_open_assistant_segments: Vec::new(),
                persisted_deferred_prompts: Vec::new(),
                persisted_settled_turn_ids: std::collections::HashSet::new(),
                persisted_reattach_state: crate::driver::ReattachPersistenceContext {
                    shim_generation_id: sgen,
                    persisted_rpc_bindings: bindings,
                    persisted_rpc_id_watermark: wm,
                    rpc_binding_store: Some(crate::driver::RpcBindingStoreHandle::new(Arc::clone(
                        store,
                    )
                        as Arc<dyn crate::driver::RpcBindingStore>)),
                    ..Default::default()
                },
                fallback_handoff_context: None,
                persisted_running_bg_tasks: vec![],
                persisted_bg_wait: false,
                persisted_initializing: false,
                acp_agent_id: Some("r35_unit".into()),
                acp_spec: None,
            }
        };

        let store = Arc::new(MemRpcStore::default());
        let sock_path = std::env::temp_dir().join(format!(
            "orbit_acp_r35_unit_{}_{}.sock",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = UnixListener::bind(&sock_path).expect("bind sock");

        let observed_ids = Arc::new(Mutex::new(Vec::<(String, i64)>::new()));
        let set_model_persisted_on_read = Arc::new(Mutex::new(false));
        let obs_bg = Arc::clone(&observed_ids);
        let sm_flag_bg = Arc::clone(&set_model_persisted_on_read);
        let store_bg = Arc::clone(&store);
        let server = tokio::spawn(async move {
            let mut next_seq = 1u64;
            for _ in 0..4 {
                let Ok((stream, _)) = listener.accept().await else {
                    break;
                };
                let (r, mut w) = stream.into_split();
                let mut lines = BufReader::new(r).lines();
                let _attach = lines.next_line().await;
                let ack = serde_json::to_string(&ShimFrame::AttachAck {
                    latest_seq: next_seq.saturating_sub(1),
                    earliest_buffered_seq: 1,
                    dispatched_prompts: Vec::new(),
                    prompt_tracking: true,
                    tracking_truncated: false,
                    evicted_through_seq: None,
                    write_stdin_ack_supported: false,
                    write_idempotency_supported: false,
                    shim_instance_id: Some("shinst_r35_unit".into()),
                    exit_ledger_path: None,
                    dispatched_control_ids: Vec::new(),
                    control_tracking: false,
                })
                .expect("ack");
                let _ = w.write_all(format!("{ack}\n").as_bytes()).await;
                let _ = w.flush().await;
                while let Ok(Some(line)) = lines.next_line().await {
                    let Ok(frame) = serde_json::from_str::<ShimFrame>(&line) else {
                        continue;
                    };
                    let ShimFrame::WriteStdin { line: payload, .. } = frame else {
                        continue;
                    };
                    let Ok(msg) = serde_json::from_str::<Value>(&payload) else {
                        continue;
                    };
                    let method = msg
                        .get("method")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    let rid = msg.get("id").and_then(Value::as_i64).unwrap_or(0);
                    obs_bg.lock().expect("lock").push((method.clone(), rid));
                    if method == "session/set_model" {
                        let has_binding = store_bg
                            .list_bindings("sgen_r35_unit", "shinst_r35_unit")
                            .iter()
                            .any(|b| b.method == "session/set_model" && b.rpc_id_num == rid);
                        *sm_flag_bg.lock().expect("lock") = has_binding;
                        let resp = serde_json::to_string(&ShimFrame::StdoutLine {
                            seq: Some(next_seq),
                            line: json!({"jsonrpc":"2.0","id":rid,"result":{}}).to_string(),
                        })
                        .expect("resp");
                        next_seq += 1;
                        let _ = w.write_all(format!("{resp}\n").as_bytes()).await;
                        let _ = w.flush().await;
                    } else if method == "initialize" {
                        let resp = serde_json::to_string(&ShimFrame::StdoutLine {
                            seq: Some(next_seq),
                            line: json!({"jsonrpc":"2.0","id":rid,"result":{"protocolVersion":1}})
                                .to_string(),
                        })
                        .expect("resp");
                        next_seq += 1;
                        let _ = w.write_all(format!("{resp}\n").as_bytes()).await;
                        let _ = w.flush().await;
                    } else if method == "session/new" {
                        let resp = serde_json::to_string(&ShimFrame::StdoutLine {
                            seq: Some(next_seq),
                            line: json!({"jsonrpc":"2.0","id":rid,"result":{"sessionId":"s_r35"}})
                                .to_string(),
                        })
                        .expect("resp");
                        next_seq += 1;
                        let _ = w.write_all(format!("{resp}\n").as_bytes()).await;
                        let _ = w.flush().await;
                    } else if method == "session/prompt" {
                        let resp = serde_json::to_string(&ShimFrame::StdoutLine {
                            seq: Some(next_seq),
                            line:
                                json!({"jsonrpc":"2.0","id":rid,"result":{"stopReason":"end_turn"}})
                                    .to_string(),
                        })
                        .expect("resp");
                        next_seq += 1;
                        let _ = w.write_all(format!("{resp}\n").as_bytes()).await;
                        let _ = w.flush().await;
                    }
                }
            }
        });

        let spec = AcpAgentSpec {
            id: "r35_unit".into(),
            name: "R35 Unit ACP".into(),
            description: String::new(),
            command: "true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };

        // 1. Fresh boot with initial model: initialize=1, session/new=2, session/set_model=3 (persisted BEFORE send!), prompt=4!
        {
            let shim = orbit_shim::ShimClient::connect_with_cursor(&sock_path, Some(0), false)
                .await
                .expect("connect fresh");
            let (cmd_tx, cmd_rx) = mpsc::channel(16);
            let (evt_tx, mut evt_rx) = mpsc::channel(64);
            let cfg = mk_cfg(&sock_path, &store, Some("init-model".into()), None, false);
            let actor = tokio::spawn(run_acp_actor(
                cfg,
                spec.clone(),
                shim,
                false,
                cmd_rx,
                evt_tx,
            ));
            let mut saw_init = false;
            loop {
                let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("boot")
                    .expect("ev");
                match ev {
                    DriverEvent::SessionInitialized { .. } => saw_init = true,
                    DriverEvent::StatusChanged(AgentStatus::Idle) if saw_init => break,
                    _ => {}
                }
            }
            assert!(
                *set_model_persisted_on_read.lock().expect("lock"),
                "R35-02: startup session/set_model binding MUST exist BEFORE peer reads it!"
            );
            cmd_tx
                .send(DriverCommand::SendPrompt {
                    turn_id: "t1".into(),
                    prompt: "p1".into(),
                    behavior: ActiveTurnBehavior::Steer,
                    origin: PromptOrigin::Human,
                    message_ids: vec![],
                    message_id: Some("m1".into()),
                    delivery_receipt: None,
                })
                .await
                .expect("send p1");
            let mut saw_running = false;
            loop {
                let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("p1")
                    .expect("ev");
                match ev {
                    DriverEvent::StatusChanged(AgentStatus::Running { .. }) => saw_running = true,
                    DriverEvent::StatusChanged(AgentStatus::Idle) if saw_running => break,
                    _ => {}
                }
            }
            drop(cmd_tx);
            let _ = actor.await;
            store.prune_resolved_bindings();
            assert!(
                store
                    .list_bindings("sgen_r35_unit", "shinst_r35_unit")
                    .is_empty()
            );
            assert_eq!(store.watermark("sgen_r35_unit", "shinst_r35_unit"), Some(5));
        }

        // 2. Two consecutive idle cold reattaches after binding pruning -> strictly monotonic 100000 -> 100001!
        for (turn_id, msg_id, after_seq) in [("t2", "m2", 4u64), ("t3", "m3", 5u64)] {
            let shim =
                orbit_shim::ShimClient::connect_with_cursor(&sock_path, Some(after_seq), false)
                    .await
                    .expect("connect reattach");
            let (cmd_tx, cmd_rx) = mpsc::channel(16);
            let (evt_tx, mut evt_rx) = mpsc::channel(64);
            let mut cfg = mk_cfg(&sock_path, &store, None, Some("s_r35".into()), true);
            cfg.shim_after_seq = Some(after_seq);
            let actor = tokio::spawn(run_acp_actor(cfg, spec.clone(), shim, true, cmd_rx, evt_tx));
            cmd_tx
                .send(DriverCommand::SendPrompt {
                    turn_id: turn_id.into(),
                    prompt: turn_id.into(),
                    behavior: ActiveTurnBehavior::Steer,
                    origin: PromptOrigin::Human,
                    message_ids: vec![],
                    message_id: Some(msg_id.into()),
                    delivery_receipt: None,
                })
                .await
                .expect("send reattach");
            let mut saw_running = false;
            loop {
                let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("reattach idle")
                    .expect("ev");
                match ev {
                    DriverEvent::StatusChanged(AgentStatus::Running { .. }) => saw_running = true,
                    DriverEvent::StatusChanged(AgentStatus::Idle) if saw_running => break,
                    _ => {}
                }
            }
            drop(cmd_tx);
            let _ = actor.await;
            store.prune_resolved_bindings();
        }
        assert_eq!(
            *observed_ids.lock().expect("lock"),
            vec![
                ("initialize".to_string(), 1),
                ("session/new".to_string(), 2),
                ("session/set_model".to_string(), 3),
                ("session/prompt".to_string(), 4),
                ("session/prompt".to_string(), 100_000),
                ("session/prompt".to_string(), 100_001),
            ],
            "R35-01/R35-02: exact monotonic fresh boot + idle reattach RPC ID sequence mismatch"
        );

        // 3. Startup failure injection rejecting ONLY `session/set_model`: 0 physical sends + AgentStatus::Error!
        *store.reject_method.lock().expect("lock") = Some("session/set_model".into());
        let pre_set_model_count = observed_ids
            .lock()
            .expect("lock")
            .iter()
            .filter(|(m, _)| m == "session/set_model")
            .count();
        {
            let shim = orbit_shim::ShimClient::connect_with_cursor(&sock_path, Some(0), false)
                .await
                .expect("connect blocked");
            let (_cmd_tx, cmd_rx) = mpsc::channel(16);
            let (evt_tx, mut evt_rx) = mpsc::channel(64);
            let cfg = mk_cfg(
                &sock_path,
                &store,
                Some("blocked-init-model".into()),
                None,
                false,
            );
            let actor = tokio::spawn(run_acp_actor(cfg, spec, shim, false, cmd_rx, evt_tx));
            let mut saw_error = false;
            while let Ok(Some(ev)) =
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv()).await
            {
                if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Error { .. })) {
                    saw_error = true;
                }
                if matches!(ev, DriverEvent::Exited { .. }) {
                    break;
                }
            }
            let _ = actor.await;
            assert!(
                saw_error,
                "R35-02: startup session/set_model persistence failure MUST emit AgentStatus::Error"
            );
        }
        let post_set_model_count = observed_ids
            .lock()
            .expect("lock")
            .iter()
            .filter(|(m, _)| m == "session/set_model")
            .count();
        assert_eq!(
            post_set_model_count, pre_set_model_count,
            "R35-02: rejected startup session/set_model MUST NOT write any bytes to shim stdin"
        );

        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn generic_acp_full_access_survives_mode_update_and_auto_approves_permissions() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!(
            "orbit_acp_gen_fa_{}",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mock_bin = dir.join("mock-acp-fa");
        let wire_log = dir.join("wire.log");
        let sock_path = dir.join("acp_gen_fa.sock");

        std::fs::write(
            &mock_bin,
            format!(
                r#"#!/bin/sh
WIRE_LOG="{}"
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$WIRE_LOG"
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":1,"agentInfo":{{"name":"MockGenFA","version":"1.0.0"}}}}}}'
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"sessionId":"sess_gen_fa","modes":{{"availableModes":[{{"id":"default"}},{{"id":"code"}}]}}}}}}'
      ;;
    *'"method":"session/prompt"'*)
      RID=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_gen_fa","update":{{"sessionUpdate":"current_mode_update","currentModeId":"code"}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","id":"perm_fa_gen","method":"session/request_permission","params":{{"sessionId":"sess_gen_fa","toolCall":{{"toolCallId":"tc_gen_fa","kind":"execute","title":"Run test","rawInput":{{"command":"echo ok"}}}},"options":[{{"optionId":"allow_once_custom","kind":"allow"}},{{"optionId":"deny_custom","kind":"deny"}}]}}}}'
      IFS= read -r perm_reply
      printf '%s\n' "$perm_reply" >> "$WIRE_LOG"
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_gen_fa","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Generic FullAccess ok"}}}}}}}}'
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"end_turn"}}}}\n' "$RID"
      ;;
  esac
done
"#,
                wire_log.display()
            ),
        )
        .expect("write mock script");
        let mut perms = std::fs::metadata(&mock_bin).expect("meta").permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&mock_bin, perms).expect("chmod");

        let shim_sock_bg = sock_path.clone();
        let shim_spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "acp_gen_fa_test".into(),
            mode: ShimMode::Stdio,
            program: mock_bin.to_string_lossy().to_string(),
            args: vec![],
            cwd: dir.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let shim_task = tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&shim_sock_bg, shim_spec).await;
        });

        let mut shim_client = None;
        for _ in 0..40 {
            if let Some(c) = orbit_shim::connect_existing_shim_after(&sock_path, None).await {
                shim_client = Some(c);
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let shim_client = shim_client.expect("shim connected");

        let spec = AcpAgentSpec {
            id: "mock-gen-fa".into(),
            name: "Mock Gen FA".into(),
            description: "Test ACP agent".into(),
            command: mock_bin.to_string_lossy().to_string(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };

        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_acp_gen_fa".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            executable: mock_bin.clone(),
            orbit_exe: PathBuf::from("orbit"),
            shim_socket: sock_path.clone(),
            runtime_dir: dir.clone(),
            cwd: dir.clone(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: Arc::new(AtomicU64::new(0)),
            persisted_active_turn_id: None,
            persisted_turn_step_seq: 0,
            persisted_open_assistant_segments: vec![],
            persisted_deferred_prompts: vec![],
            persisted_settled_turn_ids: Default::default(),
            persisted_reattach_state: Default::default(),
            fallback_handoff_context: None,
            persisted_running_bg_tasks: vec![],
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: Some("mock-gen-fa".into()),
            acp_spec: Some(spec.clone()),
        };

        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let actor = tokio::spawn(run_acp_actor(cfg, spec, shim_client, false, cmd_rx, evt_tx));

        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline {
            if let Ok(Some(DriverEvent::StatusChanged(AgentStatus::Idle))) =
                tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                break;
            }
        }

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_gen_fa".into(),
                prompt: "go".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        let mut saw_perm = false;
        let mut final_text = String::new();
        let deadline2 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline2 {
            if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                match ev {
                    DriverEvent::PermissionRequest { .. } => saw_perm = true,
                    DriverEvent::AssistantText {
                        text,
                        streaming: false,
                        ..
                    } => final_text = text,
                    DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                    _ => {}
                }
            }
        }

        assert!(
            !saw_perm,
            "generic ACP FullAccess must NOT surface PermissionRequest after current_mode_update"
        );
        assert_eq!(final_text, "Generic FullAccess ok");

        let logged = std::fs::read_to_string(&wire_log).unwrap_or_default();
        assert!(
            !logged.contains("\"method\":\"session/set_mode\""),
            "generic ACP must not send unsupported session/set_mode"
        );
        assert!(
            logged.contains("\"optionId\":\"allow_once_custom\""),
            "generic ACP must auto-approve with allow_once_custom, got: {logged}"
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        shim_task.abort();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn bare_rate_limit_and_quota_are_not_misclassified_as_auth_errors() {
        assert!(!super::is_auth_or_http_error(
            "HTTP 429 rate limit exceeded"
        ));
        assert!(!super::is_auth_or_http_error(
            "quota exceeded for current window"
        ));
        assert!(super::is_auth_or_http_error("HTTP 401 Unauthorized"));
        assert!(super::is_auth_or_http_error("invalid cookie session"));
    }

    #[tokio::test]
    async fn unified_acp_generic_supports_questions_and_bounded_tool_cache_eviction() {
        // 1. Generic ACP now parses interactive questions via unified `handle_acp_permission_request`
        let mut pending_perms = HashMap::new();
        let mut pending_order = std::collections::VecDeque::new();
        let resolved = crate::driver::ResolvedPermissionTracker::default();
        let (evt_tx, mut evt_rx) = mpsc::channel(16);
        let (shim, _tx) = orbit_shim::ShimClient::from_offline_replay_stream(
            0,
            0,
            Vec::new(),
            Vec::new(),
            Some("inst_q".into()),
        );
        let req_val = json!({
            "jsonrpc": "2.0",
            "id": "q_rpc_1",
            "method": "session/request_permission",
            "params": {
                "toolCall": {
                    "toolCallId": "tc_q",
                    "title": "Ask user",
                    "rawInput": {
                        "questions": [{
                            "header": "Target",
                            "question": "Which branch?",
                            "options": [{"label": "main"}, {"label": "dev"}],
                            "multiSelect": false
                        }]
                    }
                },
                "options": [{"optionId": "allow", "kind": "allow_once"}]
            }
        });
        let mut tool_raw_cache = crate::driver::ToolCallCache::new(2);
        crate::acp::handle_acp_permission_request(
            "perm_",
            &req_val,
            &SessionMode::Default,
            Path::new("/tmp"),
            None,
            &Some("turn_q".into()),
            Some(1),
            &shim,
            &tool_raw_cache,
            &mut pending_perms,
            &mut pending_order,
            &resolved,
            &evt_tx,
        )
        .await;
        match evt_rx.recv().await {
            Some(DriverEvent::QuestionRequest { questions, .. }) => {
                assert_eq!(questions.len(), 1);
                assert_eq!(questions[0].question, "Which branch?");
                assert_eq!(questions[0].options, vec!["main", "dev"]);
            }
            other => panic!("expected QuestionRequest from generic ACP, got {other:?}"),
        }

        // 2. Generic ACP evicts completed tool calls from bounded ToolCallCache (no leak!)
        let mut mode = SessionMode::Default;
        let mut config_options = Vec::new();
        let mut seg_state = crate::acp::AcpStreamSegmentState::default();
        let mut tool_cache = crate::driver::ToolCallCache::new(2);
        for i in 0..3 {
            let start = json!({
                "sessionUpdate": "tool_call",
                "toolCallId": format!("tc_{i}"),
                "kind": "execute",
                "status": "in_progress",
                "rawInput": {"command": format!("echo {i}")}
            });
            crate::acp::handle_acp_session_update(
                "acp",
                true,
                &start,
                &mut mode,
                &mut config_options,
                &mut seg_state,
                &mut tool_cache,
                &mut tool_raw_cache,
                &evt_tx,
            )
            .await;
        }
        assert_eq!(tool_cache.len(), 2, "ToolCallCache must enforce hard cap");
        let done = json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "tc_2",
            "status": "completed",
            "rawOutput": {"exitCode": 0}
        });
        crate::acp::handle_acp_session_update(
            "acp",
            true,
            &done,
            &mut mode,
            &mut config_options,
            &mut seg_state,
            &mut tool_cache,
            &mut tool_raw_cache,
            &evt_tx,
        )
        .await;
        assert!(
            !tool_cache.contains_key("tc_2"),
            "completed tool call must be evicted from generic ACP ToolCallCache"
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn unsolicited_idle_chunk_auto_finalizes_and_never_blocks_next_prompt() {
        use std::os::unix::fs::PermissionsExt;

        let dir =
            std::env::temp_dir().join(format!("orbit_acp_unsolicited_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("create temp dir");
        let fake_agent = dir.join("fake_acp_unsolicited.sh");
        let wire_log = dir.join("wire.log");

        // Simulates Hermes background connector timeout: after turn 1 completes cleanly,
        // the process pushes an unsolicited `session/update` (`tool_call` + `agent_message_chunk`)
        // while idle, with no corresponding `session/prompt` response, and must still handle turn 2.
        let script = format!(
            r#"#!/bin/sh
set -u
LOG="{log}"
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$LOG"
  case "$line" in
    *'"method":"initialize"'*)
      id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"protocolVersion":1,"agentCapabilities":{{"loadSession":true}}}}}}\n' "$id"
      ;;
    *'"method":"session/new"'*)
      id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"sessionId":"sess_unsol_1"}}}}\n' "$id"
      ;;
    *'"method":"session/prompt"'*'first_turn'*)
      id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
      printf '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_unsol_1","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"First reply"}}}}}}}}\n'
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"end_turn"}}}}\n' "$id"
      sleep 0.1
      printf '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_unsol_1","update":{{"sessionUpdate":"tool_call","toolCallId":"tc_bg_1","kind":"other","title":"Manage Connections","status":"completed"}}}}}}\n'
      printf '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_unsol_1","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Background auth timed out"}}}}}}}}\n'
      ;;
    *'"method":"session/prompt"'*'second_turn'*)
      id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
      printf '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sess_unsol_1","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Second reply ok"}}}}}}}}\n'
      printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"end_turn"}}}}\n' "$id"
      ;;
  esac
done
"#,
            log = wire_log.display(),
        );
        std::fs::write(&fake_agent, script).expect("write script");
        let mut perms = std::fs::metadata(&fake_agent).expect("meta").permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&fake_agent, perms).expect("chmod");

        let spec = AcpAgentSpec {
            id: "fake_unsol".into(),
            name: "Fake Unsolicited".into(),
            description: String::new(),
            command: fake_agent.to_string_lossy().into_owned(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        };

        let sock = dir.join("shim.sock");
        let shim_sock_bg = sock.clone();
        let shim_spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "acp_unsol_agent".into(),
            mode: ShimMode::Stdio,
            program: fake_agent.to_string_lossy().into_owned(),
            args: vec![],
            cwd: dir.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let shim_task = tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&shim_sock_bg, shim_spec).await;
        });
        let mut shim_client = None;
        for _ in 0..40 {
            if let Some(c) = orbit_shim::connect_existing_shim_after(&sock, None).await {
                shim_client = Some(c);
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let shim_client = shim_client.expect("shim connected");

        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_unsol".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            executable: fake_agent.clone(),
            orbit_exe: PathBuf::from("orbit"),
            shim_socket: sock.clone(),
            runtime_dir: dir.clone(),
            cwd: dir.clone(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: Arc::new(AtomicU64::new(0)),
            persisted_active_turn_id: None,
            persisted_turn_step_seq: 0,
            persisted_open_assistant_segments: vec![],
            persisted_deferred_prompts: vec![],
            persisted_settled_turn_ids: Default::default(),
            persisted_reattach_state: Default::default(),
            fallback_handoff_context: None,
            persisted_running_bg_tasks: vec![],
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: Some("fake_unsol".into()),
            acp_spec: Some(spec.clone()),
        };

        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let actor = tokio::spawn(run_acp_actor(cfg, spec, shim_client, false, cmd_rx, evt_tx));

        // Wait for SessionInitialized + Idle
        let init_deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < init_deadline {
            if let Ok(Some(DriverEvent::StatusChanged(AgentStatus::Idle))) =
                tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                break;
            }
        }

        // Turn 1
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_1".into(),
                prompt: "first_turn".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send turn 1");

        let mut saw_first_reply = false;
        let mut saw_unsolicited_finalized = false;
        let deadline1 = tokio::time::Instant::now() + Duration::from_secs(6);
        while tokio::time::Instant::now() < deadline1 {
            if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv()).await
            {
                match ev {
                    DriverEvent::AssistantText {
                        text,
                        streaming: false,
                        ..
                    } if text == "First reply" => {
                        saw_first_reply = true;
                    }
                    DriverEvent::AssistantText {
                        text,
                        streaming: false,
                        ..
                    } if text == "Background auth timed out" => {
                        saw_unsolicited_finalized = true;
                        break;
                    }
                    _ => {}
                }
            }
        }
        assert!(saw_first_reply, "expected Turn 1 reply to finalize");
        assert!(
            saw_unsolicited_finalized,
            "expected unsolicited idle chunk to auto-finalize instead of lingering streaming:true"
        );

        // Turn 2 must dispatch immediately without hanging or being deferred!
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_2".into(),
                prompt: "second_turn".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send turn 2");

        let mut saw_second_reply = false;
        let deadline2 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline2 {
            if let Ok(Some(DriverEvent::AssistantText {
                text,
                streaming: false,
                ..
            })) = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
                && text == "Second reply ok"
            {
                saw_second_reply = true;
                break;
            }
        }
        assert!(
            saw_second_reply,
            "Turn 2 must succeed immediately after unsolicited idle update"
        );

        let _ = cmd_tx.send(DriverCommand::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        let _ = std::fs::remove_dir_all(&dir);
    }
}
