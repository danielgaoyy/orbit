//! Codex app-server arguments and request bodies. The actor owns RPC IDs and I/O.

use orbit_protocol::{ReasoningEffort, SessionMode};
use serde_json::{Value, json};

use crate::driver::SessionLaunchConfig;

pub(super) fn build_codex_launch_args(fast_mode: bool, mode: &SessionMode) -> Vec<String> {
    let mut args = vec!["app-server".to_string()];
    if fast_mode {
        args.push("-c".to_string());
        args.push("service_tier=\"fast\"".to_string());
    }
    if matches!(mode, SessionMode::FullAccess) {
        args.push("-c".to_string());
        args.push("approval_policy=\"never\"".to_string());
        args.push("-c".to_string());
        args.push("sandbox_mode=\"danger-full-access\"".to_string());
    }
    args
}

pub(super) enum CodexThreadOpenMode<'a> {
    Start,
    Resume(&'a str),
    Fork(&'a str),
}

pub(super) fn build_codex_thread_open(
    cfg: &SessionLaunchConfig,
    req_id: u64,
    open: CodexThreadOpenMode<'_>,
) -> Value {
    let sandbox = match cfg.mode {
        SessionMode::FullAccess => "danger-full-access",
        SessionMode::Plan => "read-only",
        _ => "workspace-write",
    };
    let mut params = json!({
        "approvalPolicy": approval_policy(cfg, &cfg.mode),
        "sandbox": sandbox,
        "approvalsReviewer": "user"
    });
    let mut model = cfg.model.as_deref();
    let method = match open {
        CodexThreadOpenMode::Resume(tid) => {
            params["threadId"] = json!(tid);
            params["excludeTurns"] = json!(true);
            // Only resume discards blank model overrides.
            model = model.map(str::trim).filter(|s| !s.is_empty());
            "thread/resume"
        }
        CodexThreadOpenMode::Start | CodexThreadOpenMode::Fork(_) => {
            params["cwd"] = json!(cfg.cwd.to_string_lossy());
            params["ephemeral"] = json!(false);
            if let CodexThreadOpenMode::Fork(tid) = open {
                params["threadId"] = json!(tid);
                "thread/fork"
            } else {
                "thread/start"
            }
        }
    };
    if let Some(m) = model {
        params["model"] = json!(m);
    }
    if cfg.fast_mode {
        params["serviceTier"] = json!("fast");
    }
    let mut inner_config = serde_json::Map::new();
    if let Some(ref mcp) = cfg.mcp_spec {
        inner_config.insert(
            "mcp_servers".into(),
            json!({
                mcp.server_name.clone(): {
                    "url": mcp.http_url,
                    "http_headers": {
                        "Authorization": format!("Bearer {}", mcp.bearer_token)
                    },
                    "tool_timeout_sec": 120
                }
            }),
        );
    }
    if let Some(ref sys_append) = cfg.system_prompt_append
        && !sys_append.trim().is_empty()
    {
        inner_config.insert(
            "developer_instructions".into(),
            Value::String(sys_append.clone()),
        );
    }
    if !inner_config.is_empty() {
        params["config"] = Value::Object(inner_config);
    }
    json!({ "id": req_id, "method": method, "params": params })
}

fn approval_policy(cfg: &SessionLaunchConfig, mode: &SessionMode) -> &'static str {
    match mode {
        SessionMode::FullAccess => "never",
        SessionMode::Plan => "on-request",
        // Orbit Deny rules and PreToolUse hooks may need to intercept built-in safe commands.
        _ if cfg
            .extra_env
            .get("ORBIT_STRICT_TOOL_GATING")
            .is_some_and(|v| v == "1") =>
        {
            "untrusted"
        }
        _ => "on-request",
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) fn build_codex_turn_start_params(
    cfg: &SessionLaunchConfig,
    thread_id: &str,
    mode: &SessionMode,
    explicit_default_collaboration_mode: bool,
    resolved_model: &Option<String>,
    current_effort: Option<ReasoningEffort>,
    fast_mode: bool,
    service_tier_explicitly_controlled: bool,
    input_items: Value,
) -> Value {
    let sandbox_policy = match mode {
        SessionMode::FullAccess => json!({ "type": "dangerFullAccess" }),
        SessionMode::Plan => json!({ "type": "readOnly" }),
        SessionMode::Auto
        | SessionMode::Default
        | SessionMode::AcceptEdits
        | SessionMode::Custom(_) => {
            let writable_roots: Vec<_> =
                cfg.extra_dirs.iter().map(|p| p.to_string_lossy()).collect();
            json!({
                "type": "workspaceWrite",
                "networkAccess": false,
                "writableRoots": writable_roots,
                "excludeSlashTmp": false,
                "excludeTmpdirEnvVar": false
            })
        }
    };
    let mut params = json!({
        "threadId": thread_id,
        "input": input_items,
        "cwd": cfg.cwd.to_string_lossy(),
        "approvalPolicy": approval_policy(cfg, mode),
        "approvalsReviewer": "user",
        "sandboxPolicy": sandbox_policy
    });
    let clean_model = resolved_model
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let eff_str = current_effort.map(|eff| match eff {
        ReasoningEffort::Off => "none",
        ReasoningEffort::Low => "low",
        ReasoningEffort::Medium => "medium",
        ReasoningEffort::High => "high",
        ReasoningEffort::Xhigh => "xhigh",
        ReasoningEffort::Max => "max",
        ReasoningEffort::Ultra => "ultra",
    });
    if let Some(m) = clean_model {
        params["model"] = Value::String(m.to_string());
    }
    if let Some(s) = eff_str {
        params["effort"] = Value::String(s.to_string());
    }
    if fast_mode {
        params["serviceTier"] = Value::String("fast".to_string());
    } else if service_tier_explicitly_controlled {
        // Codex app-server uses three-state `Option<Option<ServiceTier>>`:
        // explicit `null` clears `-c service_tier="fast"` / thread / user config.
        params["serviceTier"] = Value::Null;
    }
    // Codex app-server schema requires `CollaborationMode.settings.model` to be a non-empty string.
    // In Plan mode, emit `collaborationMode: "plan"`. When exiting Plan mode into Default/build,
    // explicitly emit `collaborationMode: "default"` so Codex does not inherit Plan mode from the
    // previous turn on the thread.
    if let Some(m) = clean_model
        && (matches!(mode, SessionMode::Plan) || explicit_default_collaboration_mode)
    {
        let mut settings = serde_json::Map::new();
        settings.insert("model".to_string(), Value::String(m.to_string()));
        if let Some(s) = eff_str {
            settings.insert("reasoning_effort".to_string(), Value::String(s.to_string()));
        }
        let collab_mode = if matches!(mode, SessionMode::Plan) {
            "plan"
        } else {
            "default"
        };
        params["collaborationMode"] = json!({
            "mode": collab_mode,
            "settings": Value::Object(settings)
        });
    }
    params
}
