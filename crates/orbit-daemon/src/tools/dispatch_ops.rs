//! Operational MCP tool dispatch (goals, monitors, workflows, browser).

use std::path::PathBuf;
use std::time::Duration;

use orbit_protocol::{
    BestOfNCandidateSpec, BrowserActionRequest, DagStepSpec, MonitorKind, ProviderKind,
    SessionMode, WireMessage,
};
use serde_json::{Value, json};
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::browser::CreateBrowserSessionSpec;
use crate::goals::{GoalCriterionPatch, StartGoalSpec, StartMonitorSpec, authorize_agent_control};
use crate::workflows::{
    StartBatchFanoutSpec, StartBestOfNSpec, StartDagWorkflowSpec, authorize_workflow_cancel,
    authorize_workflow_launch_from_caller, clamp_workflow_session_mode,
    validate_mcp_verify_command,
};

use super::*;

fn resolve_target_agent_id(ctx: ToolCtx<'_>, args: &Value) -> anyhow::Result<String> {
    opt_str(args, "agent_id")
        .or_else(|| {
            ctx.host
                .is_none()
                .then(|| ctx.caller_id.map(ToOwned::to_owned))
                .flatten()
        })
        .ok_or_else(|| anyhow::anyhow!("missing required parameter `agent_id`"))
}

fn local_goal_ids(
    ctx: ToolCtx<'_>,
    tool_name: &str,
    args: &Value,
) -> anyhow::Result<(Option<String>, Option<String>)> {
    anyhow::ensure!(
        ctx.host.is_none(),
        "`{tool_name}` operates on the local host goal run"
    );
    Ok((
        opt_str(args, "goal_id"),
        opt_str(args, "agent_id").or_else(|| ctx.caller_id.map(ToOwned::to_owned)),
    ))
}

async fn resolve_workflow_mode(ctx: ToolCtx<'_>, args: &Value, mode_keys: &[&str]) -> SessionMode {
    let account_default = ctx.rt.orch_config.read().await.default_session_mode.clone();
    let requested = resolve_spawned_session_mode(
        parse_spawn_mode_arg(opt_str_any(args, mode_keys).as_deref()),
        None,
        ctx.caller,
        account_default.clone(),
    );
    match ctx.caller {
        Some(c) if c.is_personal_router() => {
            let ceiling = resolve_spawned_session_mode(
                SpawnModeRequest::Inherit,
                None,
                Some(c),
                account_default,
            );
            clamp_workflow_session_mode(&ceiling, requested)
        }
        Some(c) => clamp_workflow_session_mode(&c.mode, requested),
        None => requested,
    }
}

fn resolve_workflow_cwd(ctx: ToolCtx<'_>, args: &Value) -> anyhow::Result<String> {
    if ctx.host.is_some() {
        str_arg(args, "cwd")
    } else {
        opt_str(args, "cwd")
            .or_else(|| ctx.caller.map(|c| c.cwd.clone()))
            .ok_or_else(|| anyhow::anyhow!("missing required parameter `cwd`"))
    }
}

async fn run_browser_action_json(
    ctx: ToolCtx<'_>,
    session_id: &str,
    action: BrowserActionRequest,
    include_screenshot: bool,
    include_picked: bool,
) -> anyhow::Result<Value> {
    authorize_browser_session_access(ctx.rt, ctx.mesh, ctx.host, ctx.caller_id, session_id).await?;
    let mut out = execute_browser_action_tool(ctx, session_id, action).await?;
    out.session.last_screenshot_base64 = None;
    let mut res = json!({
        "host_id": ctx.host_id(),
        "session": out.session,
        "elements": out.elements,
        "text_excerpt": out.text_excerpt,
        "captcha_detected": out.captcha_detected,
    });
    if let Some(obj) = res.as_object_mut() {
        if include_screenshot {
            obj.insert("screenshot_base64".into(), json!(out.screenshot_base64));
        }
        if include_picked {
            obj.insert("picked_element".into(), json!(out.picked_element));
        }
    }
    Ok(res)
}

pub(super) async fn execute_tool_inner_ops(
    ctx: ToolCtx<'_>,
    name: &str,
    args: &Value,
) -> anyhow::Result<Value> {
    let rt = ctx.rt;

    match name {
        // ==================== AUTONOMOUS GOAL MODE & MONITORS ====================
        "start_goal" => {
            let objective = str_arg(args, "objective")?;
            let agent_id = resolve_target_agent_id(ctx, args)?;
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
            let (verify_command, max_iterations, max_duration_secs, replace_existing) = (
                opt_str(args, "verify_command"),
                opt_u32(args, "max_iterations"),
                opt_u64(args, "max_duration_secs"),
                bool_or(args, "replace_existing", false),
            );
            let goal = if let Some(remote) = ctx.host {
                ctx.authorize_remote_control(remote, &agent_id).await?;
                peer_rpc!(
                    ctx, remote, 20,
                    |request_id| WireMessage::StartGoalRun {
                        request_id, agent_id, objective, criteria, verify_command,
                        max_iterations, max_duration_secs, replace_existing, dispatch_initial_prompt: None,
                    } => WireMessage::GoalRunUpdated { goal, .. } => goal,
                    "start_goal"
                )
            } else {
                authorize_agent_control(&rt.store, ctx.caller_id, &agent_id)
                    .map_err(anyhow::Error::msg)?;
                let dispatch_initial_prompt = ctx.caller_id != Some(agent_id.as_str());
                Box::new(
                    Box::pin(rt.goals.start_goal(StartGoalSpec {
                        agent_id,
                        objective,
                        criteria,
                        verify_command,
                        max_iterations,
                        max_duration_secs,
                        dispatch_initial_prompt,
                        replace_existing,
                        from_human: false,
                    }))
                    .await
                    .map_err(anyhow::Error::msg)?,
                )
            };
            Ok(json!({ "host_id": ctx.host_id(), "goal": goal }))
        }

        "get_goal" => {
            let (goal_id, agent_id) = local_goal_ids(ctx, "get_goal", args)?;
            let goal = rt
                .goals
                .get_goal_for_tool(ctx.caller_id, goal_id.as_deref(), agent_id.as_deref())
                .map_err(anyhow::Error::msg)?;
            let now_ms = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis() as u64)
                .unwrap_or(0);
            let elapsed_secs = goal
                .as_ref()
                .map(|g| crate::goals::effective_active_duration_secs(g, now_ms));
            Ok(json!({
                "active": goal.is_some(), "goal": goal, "elapsed_secs": elapsed_secs,
                "elapsed_human": elapsed_secs.map(crate::goals::format_duration_human),
            }))
        }

        "pause_goal" => {
            let (goal_id, agent_id) = local_goal_ids(ctx, "pause_goal", args)?;
            let reason = opt_str_any(args, &["reason", "summary", "note"]).unwrap_or_default();
            let goal = rt
                .goals
                .pause_goal_by_agent(
                    ctx.caller_id,
                    goal_id.as_deref(),
                    agent_id.as_deref(),
                    &reason,
                )
                .await
                .map_err(anyhow::Error::msg)?;
            Ok(
                json!({ "goal": goal, "message": "Goal paused until the user sends a follow-up message or clicks Resume." }),
            )
        }

        "update_goal_progress" => {
            let (goal_id, agent_id) = local_goal_ids(ctx, "update_goal_progress", args)?;
            let (mut patches, default_passed) = (Vec::new(), bool_or(args, "passed", true));
            if let Some(arr) = args
                .get("criteria_updates")
                .and_then(Value::as_array)
                .or_else(|| args.get("criteria").and_then(Value::as_array))
            {
                for item in arr {
                    if let Some(lbl) = item.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                        patches.push(GoalCriterionPatch {
                            id_or_label: lbl.into(),
                            passed: default_passed,
                        });
                    } else if let Some(key) = opt_str_any(item, &["id", "label"]) {
                        patches.push(GoalCriterionPatch {
                            id_or_label: key,
                            passed: bool_or(item, "passed", true),
                        });
                    }
                }
            }
            if let Some(single_id) = opt_str_any(args, &["criterion_id", "criterion"]) {
                patches.push(GoalCriterionPatch {
                    id_or_label: single_id,
                    passed: default_passed,
                });
            }
            let goal = rt
                .goals
                .update_goal_progress(
                    ctx.caller_id,
                    goal_id.as_deref(),
                    agent_id.as_deref(),
                    patches,
                    opt_str(args, "note"),
                )
                .await
                .map_err(anyhow::Error::msg)?;
            Ok(json!({ "goal": goal }))
        }

        "complete_goal" => {
            let (goal_id, agent_id) = local_goal_ids(ctx, "complete_goal", args)?;
            let goal = rt
                .goals
                .complete_goal(
                    ctx.caller_id,
                    goal_id.as_deref(),
                    agent_id.as_deref(),
                    opt_str(args, "summary"),
                    bool_or(args, "failed", false),
                )
                .await
                .map_err(anyhow::Error::msg)?;
            Ok(json!({ "goal": goal }))
        }

        "start_monitor" => {
            let agent_id = resolve_target_agent_id(ctx, args)?;
            let (name, expires_in_secs) = (
                opt_str(args, "name").unwrap_or_default(),
                opt_u64(args, "expires_in_secs"),
            );
            let kind = match str_arg(args, "kind")?.to_ascii_lowercase().as_str() {
                "command_stream" | "command" => MonitorKind::CommandStream {
                    command: str_arg(args, "command")?,
                    args: str_list(args, "args"),
                    pattern: opt_str(args, "pattern"),
                },
                "log_file_tail" | "log_tail" | "file" => MonitorKind::LogFileTail {
                    path: str_arg(args, "path")?,
                    pattern: str_arg(args, "pattern")?,
                },
                "http_health" | "http" => MonitorKind::HttpHealth {
                    url: str_arg(args, "url")?,
                    expect_status: opt_u64(args, "expect_status")
                        .and_then(|v| u16::try_from(v).ok())
                        .unwrap_or(200),
                    interval_secs: opt_u64(args, "interval_secs").unwrap_or(30),
                },
                other => anyhow::bail!(
                    "unsupported monitor kind `{other}`; expected `command_stream`, `log_file_tail`, or `http_health`"
                ),
            };
            let monitor = if let Some(remote) = ctx.host {
                ctx.authorize_remote_control(remote, &agent_id).await?;
                peer_rpc!(
                    ctx, remote, 20,
                    |request_id| WireMessage::StartMonitorWatch { request_id, agent_id, name, kind, expires_in_secs }
                        => WireMessage::MonitorWatchUpdated { monitor, .. } => monitor,
                    "start_monitor"
                )
            } else {
                authorize_agent_control(&rt.store, ctx.caller_id, &agent_id)
                    .map_err(anyhow::Error::msg)?;
                Box::new(
                    rt.goals
                        .start_monitor(StartMonitorSpec {
                            agent_id,
                            name,
                            kind,
                            expires_in_secs,
                        })
                        .await
                        .map_err(anyhow::Error::msg)?,
                )
            };
            Ok(json!({ "host_id": ctx.host_id(), "monitor": monitor }))
        }

        "stop_monitor" => {
            let monitor_id = str_arg(args, "monitor_id")?;
            let monitor = if let Some(remote) = ctx.host {
                if ctx.caller_id.is_some() {
                    let monitors = peer_rpc!(
                        ctx, remote, 15,
                        |request_id| WireMessage::ListMonitorWatches { request_id, agent_id: None }
                            => WireMessage::MonitorWatchesSnapshot { monitors, .. } => monitors,
                        "list_monitor_watches"
                    );
                    let owner = monitors
                        .into_iter()
                        .find(|m| m.monitor_id == monitor_id)
                        .map(|m| m.agent_id)
                        .ok_or_else(|| {
                            anyhow::anyhow!("monitor `{monitor_id}` not found on host `{remote}`")
                        })?;
                    ctx.authorize_remote_control(remote, &owner).await?;
                }
                peer_rpc!(
                    ctx, remote, 20,
                    |request_id| WireMessage::StopMonitorWatch { request_id, monitor_id }
                        => WireMessage::MonitorWatchUpdated { monitor, .. } => monitor,
                    "stop_monitor"
                )
            } else {
                let existing = rt
                    .store
                    .get_monitor_watch(&monitor_id)?
                    .ok_or_else(|| anyhow::anyhow!("monitor `{monitor_id}` not found"))?;
                authorize_agent_control(&rt.store, ctx.caller_id, &existing.agent_id)
                    .map_err(anyhow::Error::msg)?;
                Box::new(
                    rt.goals
                        .stop_monitor(&monitor_id)
                        .await
                        .map_err(anyhow::Error::msg)?,
                )
            };
            Ok(json!({ "host_id": ctx.host_id(), "monitor": monitor }))
        }

        // ==================== PURE-RUST CDP BROWSER AUTOMATION ====================
        "browser_open" => {
            let url = opt_str(args, "url");
            if let Some(session_id) = opt_str(args, "session_id") {
                let target_url = url.ok_or_else(|| {
                    anyhow::anyhow!("`url` is required when navigating an existing `session_id`")
                })?;
                return run_browser_action_json(
                    ctx,
                    &session_id,
                    BrowserActionRequest::Navigate { url: target_url },
                    false,
                    false,
                )
                .await;
            }
            let (headless, viewport_width, viewport_height) = (
                opt_bool(args, "headless"),
                opt_u32(args, "viewport_width"),
                opt_u32(args, "viewport_height"),
            );
            let owner_agent_id = ctx
                .caller_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            let workspace_root = owner_agent_id
                .as_deref()
                .and_then(|aid| rt.store.get_agent(aid).ok().flatten())
                .map(|a| a.cwd);
            let mut session = if let Some(remote) = ctx.host {
                peer_rpc!(
                    ctx, remote, 30,
                    |request_id| WireMessage::CreateBrowserSession {
                        request_id, agent_id: owner_agent_id, initial_url: url, headless,
                        viewport_width, viewport_height, workspace_root,
                    } => WireMessage::BrowserSessionUpdated { session, .. } => session,
                    "browser_open"
                )
            } else {
                Box::new(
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
                        .map_err(anyhow::Error::msg)?,
                )
            };
            session.last_screenshot_base64 = None;
            Ok(json!({ "host_id": ctx.host_id(), "session": session }))
        }

        "browser_snapshot"
        | "browser_screenshot"
        | "browser_click"
        | "browser_type"
        | "browser_scroll"
        | "browser_press_key"
        | "browser_select_option"
        | "browser_upload_file"
        | "browser_pick_element" => {
            let session_id = str_arg(args, "session_id")?;
            let action = match name {
                "browser_snapshot" => BrowserActionRequest::Snapshot,
                "browser_screenshot" => BrowserActionRequest::Screenshot {
                    full_page: bool_or(args, "full_page", false),
                },
                "browser_click" => BrowserActionRequest::Click {
                    ref_id: opt_str(args, "ref_id"),
                    x: opt_f64(args, "x"),
                    y: opt_f64(args, "y"),
                },
                "browser_type" => BrowserActionRequest::Type {
                    ref_id: opt_str(args, "ref_id"),
                    text: str_arg(args, "text")?,
                    submit: bool_or(args, "submit", false),
                },
                "browser_scroll" => BrowserActionRequest::Scroll {
                    delta_x: opt_f64(args, "delta_x").unwrap_or(0.0),
                    delta_y: opt_f64(args, "delta_y").unwrap_or(400.0),
                },
                "browser_press_key" => BrowserActionRequest::PressKey {
                    key: str_arg(args, "key")?,
                    modifiers: str_list(args, "modifiers"),
                    ref_id: opt_str(args, "ref_id"),
                },
                "browser_select_option" => BrowserActionRequest::SelectOption {
                    ref_id: opt_str(args, "ref_id"),
                    selector: opt_str(args, "selector"),
                    value: opt_str(args, "value"),
                    label: opt_str(args, "label"),
                    index: opt_u32(args, "index"),
                },
                "browser_upload_file" => {
                    let mut files = str_list(args, "files");
                    if files.is_empty()
                        && let Some(single) = opt_str(args, "file")
                    {
                        files.push(single);
                    }
                    anyhow::ensure!(
                        !files.is_empty(),
                        "`files` (array of workspace file paths) is required for upload_file"
                    );
                    BrowserActionRequest::UploadFile {
                        ref_id: opt_str(args, "ref_id"),
                        selector: opt_str(args, "selector"),
                        files,
                    }
                }
                _ => BrowserActionRequest::PickElement {
                    x: opt_f64(args, "x"),
                    y: opt_f64(args, "y"),
                    selector: opt_str(args, "selector"),
                    ref_id: opt_str(args, "ref_id"),
                    interactive: bool_or(args, "interactive", false),
                },
            };
            run_browser_action_json(
                ctx,
                &session_id,
                action,
                name == "browser_screenshot",
                name == "browser_pick_element",
            )
            .await
        }

        "browser_close" => {
            let session_id = str_arg(args, "session_id")?;
            authorize_browser_session_access(rt, ctx.mesh, ctx.host, ctx.caller_id, &session_id)
                .await?;
            let remaining = if let Some(remote) = ctx.host {
                peer_rpc!(
                    ctx, remote, 20,
                    |request_id| WireMessage::CloseBrowserSession { request_id, session_id: session_id.clone() }
                        => WireMessage::BrowserSessionsSnapshot { sessions, .. } => sessions.len(),
                    "browser_close"
                )
            } else {
                rt.browser
                    .close_session(&session_id)
                    .await
                    .map_err(anyhow::Error::msg)?
                    .sessions
                    .len()
            };
            Ok(
                json!({ "host_id": ctx.host_id(), "closed_session_id": session_id, "active_sessions": remaining }),
            )
        }

        // ==================== BATCH CSV, DAG WORKFLOWS & BEST-OF-N ARENA ====================
        "run_batch_fanout" => {
            authorize_workflow_launch_from_caller(&rt.store, ctx.caller_id)
                .map_err(anyhow::Error::msg)?;
            let (name, csv_content, prompt_template) = (
                opt_str(args, "name").unwrap_or_default(),
                str_arg(args, "csv_content")?,
                str_arg(args, "prompt_template")?,
            );
            let (provider, inline_model) = if let Some(p_raw) = opt_str(args, "provider") {
                parse_provider_and_model(&p_raw)?
            } else {
                (
                    ctx.caller
                        .map(|c| c.provider)
                        .unwrap_or(ProviderKind::ClaudeCode),
                    None,
                )
            };
            let model = opt_str(args, "model").or(inline_model);
            let mode = resolve_workflow_mode(ctx, args, &["mode"]).await;
            let max_concurrency = opt_u32(args, "max_concurrency").unwrap_or(3).clamp(1, 8);
            let isolated_worktree = bool_or(args, "isolated_worktree", false);
            let cwd = resolve_workflow_cwd(ctx, args)?;
            let run = if let Some(remote) = ctx.host {
                peer_rpc!(
                    ctx, remote, 30,
                    |request_id| WireMessage::StartBatchFanout(Box::new(orbit_protocol::StartBatchFanoutRequest {
                        request_id, name, cwd, csv_content, prompt_template, provider, model, mode, max_concurrency, isolated_worktree,
                    })) => WireMessage::WorkflowRunUpdated { run, .. } => run,
                    "run_batch_fanout"
                )
            } else {
                Box::new(
                    rt.workflows
                        .start_batch_fanout(StartBatchFanoutSpec {
                            name,
                            cwd,
                            owner_agent_id: ctx.caller_id.map(ToOwned::to_owned),
                            csv_content,
                            prompt_template,
                            provider,
                            model,
                            mode,
                            max_concurrency,
                            isolated_worktree,
                        })
                        .await
                        .map_err(anyhow::Error::msg)?,
                )
            };
            Ok(json!({ "host_id": ctx.host_id(), "run": run }))
        }

        "run_dag_workflow" => {
            authorize_workflow_launch_from_caller(&rt.store, ctx.caller_id)
                .map_err(anyhow::Error::msg)?;
            let name = opt_str(args, "name").unwrap_or_default();
            let raw_steps = args
                .get("steps")
                .cloned()
                .ok_or_else(|| anyhow::anyhow!("missing required parameter `steps`"))?;
            let steps: Vec<DagStepSpec> = serde_json::from_value(raw_steps)
                .map_err(|e| anyhow::anyhow!("invalid `steps` array: {e}"))?;
            let default_provider = if let Some(p_raw) = opt_str(args, "default_provider") {
                parse_provider_and_model(&p_raw)?.0
            } else {
                ctx.caller
                    .map(|c| c.provider)
                    .unwrap_or(ProviderKind::ClaudeCode)
            };
            let default_mode = resolve_workflow_mode(ctx, args, &["default_mode", "mode"]).await;
            let max_concurrency = opt_u32(args, "max_concurrency").unwrap_or(3).clamp(1, 8);
            let cwd = resolve_workflow_cwd(ctx, args)?;
            let run = if let Some(remote) = ctx.host {
                peer_rpc!(
                    ctx, remote, 30,
                    |request_id| WireMessage::StartDagWorkflow {
                        request_id, name, cwd, steps, default_provider, default_mode, max_concurrency,
                    } => WireMessage::WorkflowRunUpdated { run, .. } => run,
                    "run_dag_workflow"
                )
            } else {
                Box::new(
                    rt.workflows
                        .start_dag_workflow(StartDagWorkflowSpec {
                            name,
                            cwd,
                            owner_agent_id: ctx.caller_id.map(ToOwned::to_owned),
                            steps,
                            default_provider,
                            default_mode,
                            max_concurrency,
                        })
                        .await
                        .map_err(anyhow::Error::msg)?,
                )
            };
            Ok(json!({ "host_id": ctx.host_id(), "run": run }))
        }

        "run_best_of_n" => {
            authorize_workflow_launch_from_caller(&rt.store, ctx.caller_id)
                .map_err(anyhow::Error::msg)?;
            let (name, prompt) = (
                opt_str(args, "name").unwrap_or_default(),
                str_arg(args, "prompt")?,
            );
            let raw_cand = args
                .get("candidates")
                .cloned()
                .ok_or_else(|| anyhow::anyhow!("missing required parameter `candidates`"))?;
            let candidates: Vec<BestOfNCandidateSpec> = serde_json::from_value(raw_cand)
                .map_err(|e| anyhow::anyhow!("invalid `candidates` array: {e}"))?;
            let mode = resolve_workflow_mode(ctx, args, &["mode"]).await;
            let verify_command = opt_str(args, "verify_command");
            validate_mcp_verify_command(ctx.caller.map(|c| &c.mode), verify_command.as_deref())
                .map_err(anyhow::Error::msg)?;
            let cwd = resolve_workflow_cwd(ctx, args)?;
            let run = if let Some(remote) = ctx.host {
                peer_rpc!(
                    ctx, remote, 30,
                    |request_id| WireMessage::StartBestOfN(Box::new(orbit_protocol::StartBestOfNRequest {
                        request_id, name, cwd, prompt, candidates, mode, verify_command,
                    })) => WireMessage::WorkflowRunUpdated { run, .. } => run,
                    "run_best_of_n"
                )
            } else {
                Box::new(
                    rt.workflows
                        .start_best_of_n(StartBestOfNSpec {
                            name,
                            cwd,
                            owner_agent_id: ctx.caller_id.map(ToOwned::to_owned),
                            prompt,
                            candidates,
                            mode,
                            verify_command,
                        })
                        .await
                        .map_err(anyhow::Error::msg)?,
                )
            };
            Ok(json!({ "host_id": ctx.host_id(), "run": run }))
        }

        "get_workflow_status" => {
            let (run_id, include_completed) = (
                opt_str(args, "run_id"),
                bool_or(args, "include_completed", true),
            );
            if let Some(remote) = ctx.host {
                let runs = peer_rpc!(
                    ctx, remote, 20,
                    |request_id| WireMessage::ListWorkflowRuns { request_id, include_completed: true }
                        => WireMessage::WorkflowRunsSnapshot { runs, .. } => runs,
                    "get_workflow_status"
                );
                if let Some(rid) = run_id {
                    let run = runs.into_iter().find(|r| r.run_id == rid).ok_or_else(|| {
                        anyhow::anyhow!("workflow run `{rid}` not found on host `{remote}`")
                    })?;
                    return Ok(json!({ "host_id": remote, "run": run }));
                }
                let filtered: Vec<_> = if include_completed {
                    runs
                } else {
                    runs.into_iter().filter(|r| r.status.is_active()).collect()
                };
                return Ok(json!({ "host_id": remote, "runs": filtered }));
            }
            if let Some(rid) = run_id {
                let run = rt
                    .workflows
                    .get_run(&rid)
                    .map_err(anyhow::Error::msg)?
                    .ok_or_else(|| anyhow::anyhow!("workflow run `{rid}` not found"))?;
                Ok(json!({ "host_id": rt.host_info.host_id, "run": run }))
            } else {
                Ok(
                    json!({ "host_id": rt.host_info.host_id, "runs": rt.workflows.list_runs(include_completed).map_err(anyhow::Error::msg)? }),
                )
            }
        }

        "cancel_workflow" => {
            let run_id = str_arg(args, "run_id")?;
            let run = if let Some(remote) = ctx.host {
                if ctx.caller_id.is_some() {
                    let remote_runs = peer_rpc!(
                        ctx, remote, 20,
                        |request_id| WireMessage::ListWorkflowRuns { request_id, include_completed: true }
                            => WireMessage::WorkflowRunsSnapshot { runs, .. } => runs,
                        "list_workflow_runs"
                    );
                    let target = remote_runs
                        .into_iter()
                        .find(|r| r.run_id == run_id)
                        .ok_or_else(|| {
                            anyhow::anyhow!("workflow run `{run_id}` not found on host `{remote}`")
                        })?;
                    authorize_workflow_cancel(ctx.caller_id, &target)
                        .map_err(anyhow::Error::msg)?;
                }
                peer_rpc!(
                    ctx, remote, 20,
                    |request_id| WireMessage::CancelWorkflowRun { request_id, run_id }
                        => WireMessage::WorkflowRunUpdated { run, .. } => run,
                    "cancel_workflow"
                )
            } else {
                let existing = rt
                    .workflows
                    .get_run(&run_id)
                    .map_err(anyhow::Error::msg)?
                    .ok_or_else(|| anyhow::anyhow!("workflow run `{run_id}` not found"))?;
                authorize_workflow_cancel(ctx.caller_id, &existing).map_err(anyhow::Error::msg)?;
                Box::new(
                    rt.workflows
                        .cancel_run(&run_id)
                        .await
                        .map_err(anyhow::Error::msg)?,
                )
            };
            Ok(json!({ "host_id": ctx.host_id(), "run": run }))
        }

        other => anyhow::bail!("unknown Orbit tool `{other}`"),
    }
}

pub(super) async fn authorize_browser_session_access(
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
        .map_err(anyhow::Error::msg)?;
    let Some(owner_id) = owner else {
        anyhow::bail!(
            "caller agent `{caller_id}` is not authorized to access unowned browser session `{session_id}`"
        );
    };
    authorize_agent_control(&rt.store, Some(caller_id), &owner_id).map_err(anyhow::Error::msg)?;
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
    ctx: ToolCtx<'_>,
    session_id: &str,
    action: BrowserActionRequest,
) -> anyhow::Result<BrowserToolActionOutput> {
    if let Some(remote_id) = ctx.host {
        let req_id = Uuid::new_v4();
        match send_agent_scoped_rpc(
            ctx.rt,
            ctx.mesh,
            ctx.caller_id,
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
                session: *session,
                elements,
                screenshot_base64,
                text_excerpt,
                captcha_detected,
                picked_element: picked_element.map(|p| *p),
            }),
            WireMessage::RpcError { message, .. } => {
                anyhow::bail!("remote host `{remote_id}` error: {message}")
            }
            _ => anyhow::bail!("unexpected remote reply to browser action"),
        }
    } else {
        let mut extra_roots = Vec::new();
        let owner_agent_id = ctx
            .rt
            .browser
            .get_session_owner(session_id)
            .await
            .ok()
            .flatten()
            .or_else(|| {
                ctx.caller_id
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
            });
        if let Some(aid) = owner_agent_id
            && let Ok(Some(agent)) = ctx.rt.store.get_agent(&aid)
        {
            extra_roots.push(PathBuf::from(&agent.cwd));
            if !agent.workspace_id.is_empty()
                && let Ok(Some(ws)) = ctx.rt.store.get_workspace(&agent.workspace_id)
            {
                extra_roots.push(PathBuf::from(&ws.cwd));
                if let Some(ref src) = ws.source_cwd {
                    extra_roots.push(PathBuf::from(src));
                }
            }
        }
        let o = ctx
            .rt
            .browser
            .execute_action_with_allowed_roots(session_id, action, &extra_roots)
            .await
            .map_err(anyhow::Error::msg)?;
        Ok(BrowserToolActionOutput {
            session: o.session,
            elements: o.elements,
            screenshot_base64: o.screenshot_base64,
            text_excerpt: o.text_excerpt,
            captcha_detected: o.captcha_detected,
            picked_element: o.picked_element,
        })
    }
}
