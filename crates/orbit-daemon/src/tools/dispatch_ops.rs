//! Operational MCP tool dispatch (schedules, timers, goals, monitors, workflows, browser).

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use orbit_protocol::{
    BestOfNCandidateSpec, BrowserActionRequest, DagStepSpec, MonitorKind, ProviderKind, WireMessage,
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

pub(super) async fn execute_tool_inner_ops(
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
                Box::new(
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
                    .map_err(|e| anyhow::anyhow!("{e}"))?,
                )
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
                Box::new(
                    rt.goals
                        .start_monitor(StartMonitorSpec {
                            agent_id,
                            name,
                            kind,
                            expires_in_secs,
                        })
                        .await
                        .map_err(|e| anyhow::anyhow!("{e}"))?,
                )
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
                Box::new(
                    rt.goals
                        .stop_monitor(&monitor_id)
                        .await
                        .map_err(|e| anyhow::anyhow!("{e}"))?,
                )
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
                        .map_err(|e| anyhow::anyhow!("{e}"))?,
                )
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
                    WireMessage::StartBatchFanout(Box::new(
                        orbit_protocol::StartBatchFanoutRequest {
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
                    )),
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
                Box::new(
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
                        .map_err(|e| anyhow::anyhow!("{e}"))?,
                )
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
                Box::new(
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
                        .map_err(|e| anyhow::anyhow!("{e}"))?,
                )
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
                    WireMessage::StartBestOfN(Box::new(orbit_protocol::StartBestOfNRequest {
                        request_id: req_id,
                        name,
                        cwd,
                        prompt,
                        candidates,
                        mode,
                        verify_command,
                    })),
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
                Box::new(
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
                        .map_err(|e| anyhow::anyhow!("{e}"))?,
                )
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
                Box::new(
                    rt.workflows
                        .cancel_run(&run_id)
                        .await
                        .map_err(|e| anyhow::anyhow!("{e}"))?,
                )
            };
            Ok(json!({
                "host_id": target_host.unwrap_or_else(|| rt.host_info.host_id.clone()),
                "run": run,
            }))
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
