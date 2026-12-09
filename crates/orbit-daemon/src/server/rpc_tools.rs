use std::path::PathBuf;
use std::sync::Arc;

use orbit_protocol::{MeshScope, ScheduleStatus, WireMessage};
use tokio::sync::mpsc;

use crate::browser::CreateBrowserSessionSpec;
use crate::goals::{StartGoalSpec, StartMonitorSpec};
use crate::instructions::{
    discover_instruction_hierarchy, read_instruction_file, save_instruction_file,
};
use crate::server::auth::SessionAuth;
use crate::server::policy::{is_agent_visible_to_session, is_schedule_visible_to_session};
use crate::server::session::{
    SessionContext, SessionFrame, rpc_err, run_blocking_rpc, run_blocking_store,
};
use crate::server::upgrade::{
    authorize_git_repo_root_mutation, authorize_optional_hooks_cwd, authorize_path_rules_cwd,
    authorize_workspace_mutation_cwd, expand_host_path, resolve_bound_artifact_mcp_owner,
};
use crate::triggers::UpsertTriggerRequest;
use crate::workflows::{StartBatchFanoutSpec, StartBestOfNSpec, StartDagWorkflowSpec};
use crate::{DaemonRuntime, fim, voice};

#[allow(clippy::too_many_lines, clippy::too_many_arguments)]
pub(crate) async fn handle_wire_rpc_tools_and_automation(
    runtime: &Arc<DaemonRuntime>,
    session: &SessionContext,
    auth: &SessionAuth,
    session_scope: &Option<MeshScope>,
    req: WireMessage,
    use_zstd: &bool,
    out_tx: &mpsc::Sender<SessionFrame>,
) -> Result<Option<WireMessage>, Box<WireMessage>> {
    let reply = match req {
        WireMessage::LspGetDiagnostics {
            request_id,
            cwd,
            path,
        } => {
            let lsp = Arc::clone(&runtime.lsp);
            let store = runtime.store.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => {
                        match lsp.get_diagnostics(&authorized_cwd, path.as_deref()).await {
                            Ok(diagnostics) => WireMessage::LspDiagnosticsResponse {
                                request_id,
                                cwd,
                                diagnostics,
                            },
                            Err(e) => rpc_err(request_id, "lsp_diagnostics_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "lsp_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::LspGotoDefinition {
            request_id,
            cwd,
            path,
            line,
            col,
        } => {
            let lsp = Arc::clone(&runtime.lsp);
            let store = runtime.store.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => {
                        match lsp.goto_definition(&authorized_cwd, &path, line, col).await {
                            Ok(locations) => WireMessage::LspLocationsResponse {
                                request_id,
                                cwd,
                                locations,
                            },
                            Err(e) => rpc_err(request_id, "lsp_goto_definition_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "lsp_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::LspHover {
            request_id,
            cwd,
            path,
            line,
            col,
            content,
        } => {
            let lsp = Arc::clone(&runtime.lsp);
            let store = runtime.store.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => {
                        match lsp
                            .hover(&authorized_cwd, &path, line, col, content.as_deref())
                            .await
                        {
                            Ok(hover) => WireMessage::LspHoverResponse {
                                request_id,
                                cwd,
                                hover,
                            },
                            Err(e) => rpc_err(request_id, "lsp_hover_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "lsp_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::LspReferences {
            request_id,
            cwd,
            path,
            line,
            col,
            include_declaration,
            content,
        } => {
            let lsp = Arc::clone(&runtime.lsp);
            let store = runtime.store.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => {
                        match lsp
                            .references(
                                &authorized_cwd,
                                &path,
                                line,
                                col,
                                include_declaration,
                                content.as_deref(),
                            )
                            .await
                        {
                            Ok(references) => WireMessage::LspReferencesResponse {
                                request_id,
                                cwd,
                                references,
                            },
                            Err(e) => rpc_err(request_id, "lsp_references_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "lsp_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::LspCompletion {
            request_id,
            cwd,
            path,
            line,
            col,
            trigger_character,
            content,
        } => {
            let lsp = Arc::clone(&runtime.lsp);
            let store = runtime.store.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => {
                        match lsp
                            .completion(
                                &authorized_cwd,
                                &path,
                                line,
                                col,
                                trigger_character.as_deref(),
                                content.as_deref(),
                            )
                            .await
                        {
                            Ok(items) => WireMessage::LspCompletionResponse {
                                request_id,
                                cwd,
                                items,
                            },
                            Err(e) => rpc_err(request_id, "lsp_completion_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "lsp_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::LspCodeActionRequest {
            request_id,
            cwd,
            path,
            line,
            col,
            end_line,
            end_col,
            diagnostics,
            content,
        } => {
            let lsp = Arc::clone(&runtime.lsp);
            let store = runtime.store.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => {
                        match lsp
                            .code_action(
                                &authorized_cwd,
                                &path,
                                orbit_protocol::LspRange {
                                    line,
                                    col,
                                    end_line,
                                    end_col,
                                },
                                &diagnostics,
                                content.as_deref(),
                            )
                            .await
                        {
                            Ok(actions) => WireMessage::LspCodeActionResponse {
                                request_id,
                                cwd,
                                actions,
                            },
                            Err(e) => rpc_err(request_id, "lsp_code_action_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "lsp_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::LspRename {
            request_id,
            cwd,
            path,
            line,
            col,
            new_name,
            content,
        } => {
            let lsp = Arc::clone(&runtime.lsp);
            let store = runtime.store.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => {
                        match lsp
                            .rename(
                                &authorized_cwd,
                                &path,
                                line,
                                col,
                                &new_name,
                                content.as_deref(),
                            )
                            .await
                        {
                            Ok(result) => WireMessage::LspWorkspaceEditResponse {
                                request_id,
                                cwd,
                                result,
                            },
                            Err(e) => rpc_err(request_id, "lsp_rename_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "lsp_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::LspApplyWorkspaceEdit {
            request_id,
            cwd,
            edit,
        } => {
            let lsp = Arc::clone(&runtime.lsp);
            let store = runtime.store.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => {
                        match lsp.apply_workspace_edit(&authorized_cwd, &edit).await {
                            Ok(result) => WireMessage::LspWorkspaceEditResponse {
                                request_id,
                                cwd,
                                result,
                            },
                            Err(e) => rpc_err(request_id, "lsp_apply_workspace_edit_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "lsp_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::RestartLspServer {
            request_id,
            cwd,
            server_id,
        } => {
            let lsp = Arc::clone(&runtime.lsp);
            let store = runtime.store.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => {
                        match lsp.restart_server(&authorized_cwd, &server_id).await {
                            Ok(servers) => WireMessage::LspServersSnapshot {
                                request_id,
                                cwd,
                                servers,
                            },
                            Err(e) => rpc_err(request_id, "restart_lsp_server_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "lsp_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        // Early-Wakeup One-Shot Conditional Timers
        WireMessage::CreateConditionalTimer {
            request_id,
            agent_id,
            duration_seconds,
            prompt,
            condition,
        } => {
            let timers = Arc::clone(&runtime.conditional_timers);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match timers
                    .create_timer(&agent_id, duration_seconds, prompt, condition)
                    .await
                {
                    Ok(timer) => WireMessage::ConditionalTimerCreated {
                        request_id,
                        timer: Box::new(timer),
                    },
                    Err(e) => rpc_err(request_id, "create_conditional_timer_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ListConditionalTimers {
            request_id,
            agent_id,
            include_resolved,
        } => {
            let timers = Arc::clone(&runtime.conditional_timers);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match tokio::task::spawn_blocking(move || {
                    timers.list_timers(agent_id.as_deref(), include_resolved)
                })
                .await
                {
                    Ok(Ok(timers)) => WireMessage::ConditionalTimersSnapshot { request_id, timers },
                    Ok(Err(e)) => rpc_err(request_id, "list_conditional_timers_failed", e),
                    Err(e) => rpc_err(request_id, "list_conditional_timers_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::CancelConditionalTimer {
            request_id,
            timer_id,
        } => {
            let timers = Arc::clone(&runtime.conditional_timers);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match timers.cancel_timer(&timer_id).await {
                    Ok(timer) => WireMessage::ConditionalTimerUpdated {
                        request_id,
                        timer: Box::new(timer),
                    },
                    Err(e) => rpc_err(request_id, "cancel_conditional_timer_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::FireConditionalTimerNow {
            request_id,
            timer_id,
        } => {
            let timers = Arc::clone(&runtime.conditional_timers);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match timers.fire_timer_now(&timer_id).await {
                    Ok(timer) => WireMessage::ConditionalTimerUpdated {
                        request_id,
                        timer: Box::new(timer),
                    },
                    Err(e) => rpc_err(request_id, "fire_conditional_timer_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::GetVoiceConfig { request_id }
        | WireMessage::UpdateVoiceConfig { request_id, .. }
        | WireMessage::DownloadVoiceModel { request_id, .. }
        | WireMessage::DeleteVoiceModel { request_id, .. }
        | WireMessage::TranscribeVoiceAudio { request_id, .. }
        | WireMessage::ParseVoiceTranscript { request_id, .. }
        | WireMessage::ApproveVoicePermission { request_id, .. }
        | WireMessage::SynthesizeVoiceSpeech { request_id, .. } => {
            let Ok(permit) = runtime.voice.slots.clone().try_acquire_owned() else {
                return Ok(Some(rpc_err(
                    request_id,
                    "voice_busy",
                    "voice workers are busy",
                )));
            };
            let runtime = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let _permit = permit;
                let reply = voice::handle(&runtime, request_id, req)
                    .await
                    .unwrap_or_else(|err| rpc_err(request_id, "voice_request_failed", err));
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::GetFimConfig { request_id } => {
            Some(match fim::config(&runtime.home_dir).await {
                Ok(config) => WireMessage::FimConfigState { request_id, config },
                Err(e) => rpc_err(request_id, "fim_config", e),
            })
        }
        WireMessage::UpdateFimConfig { request_id, config } => {
            Some(match fim::update(&runtime.home_dir, config).await {
                Ok(config) => WireMessage::FimConfigState { request_id, config },
                Err(e) => rpc_err(request_id, "fim_config", e),
            })
        }
        WireMessage::PredictInlineEdit {
            request_id,
            prefix,
            suffix,
            ..
        } => {
            static SLOTS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(8);
            let Ok(slot) = SLOTS.try_acquire() else {
                return Ok(Some(rpc_err(
                    request_id,
                    "fim_busy",
                    "Too many pending predictions",
                )));
            };
            let home = runtime.home_dir.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let _ = session.spawn_tracked(async move {
                let _slot = slot;
                let prediction = async {
                    let config = crate::fim::config(&home).await?;
                    crate::fim::predict(&config, request_id, &prefix, &suffix).await
                }
                .await;
                let msg = match prediction {
                    Ok(p) => WireMessage::InlineEditPrediction {
                        request_id,
                        completion: p.completion,
                        latency_ms: p.latency_ms,
                        source: p.source,
                    },
                    Err(e) => rpc_err(request_id, "fim_prediction", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg, zstd }).await;
            });
            None
        }
        WireMessage::RunPrPatrol {
            request_id,
            cwd,
            base_ref,
            head_ref,
            pr_number,
            post_github_comments,
        } => {
            let store = runtime.store.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let _ = session.spawn_tracked(async move {
                let msg =
                    match authorize_git_repo_root_mutation(&store, &expand_host_path(&cwd)).await {
                        Ok(root) => match crate::pr_patrol::run(
                            &root,
                            base_ref.as_deref(),
                            head_ref.as_deref(),
                            pr_number,
                            post_github_comments,
                        )
                        .await
                        {
                            Ok(report) => WireMessage::PrPatrolCompleted {
                                request_id,
                                report: Box::new(report),
                            },
                            Err(e) => rpc_err(request_id, "pr_patrol", e),
                        },
                        Err((message, code)) => rpc_err(request_id, code, message),
                    };
                let _ = tx.send(SessionFrame::Wire { msg, zstd }).await;
            });
            None
        }
        // Guardian AI Risk-Assessment Auto-Approval Policy & Audit Log
        WireMessage::GetGuardianConfig { request_id } => {
            let (config, recent_audits) = runtime.orchestrator.guardian.snapshot().await;
            Some(WireMessage::GuardianConfigSnapshot {
                request_id,
                config,
                recent_audits,
            })
        }
        WireMessage::UpdateGuardianConfig { request_id, config } => {
            match runtime.orchestrator.guardian.update_config(config).await {
                Ok((saved, recent_audits)) => Some(WireMessage::GuardianConfigSnapshot {
                    request_id,
                    config: saved,
                    recent_audits,
                }),
                Err(e) => Some(rpc_err(request_id, "update_guardian_config_failed", e)),
            }
        }

        // Fine-Grained Persistent Permission Rules Engine & Safe Batch Approval
        WireMessage::ListPermissionRules {
            request_id,
            project_cwd,
        } => match runtime
            .orchestrator
            .list_permission_rules(project_cwd.as_deref())
        {
            Ok(rules) => Some(WireMessage::PermissionRulesSnapshot { request_id, rules }),
            Err(e) => Some(rpc_err(request_id, "list_permission_rules_failed", e)),
        },
        WireMessage::UpsertPermissionRule { request_id, rule } => {
            match runtime.orchestrator.upsert_permission_rule(rule) {
                Ok(saved) => Some(WireMessage::PermissionRuleUpdated {
                    request_id,
                    rule: saved,
                }),
                Err(e) => Some(rpc_err(request_id, "upsert_permission_rule_failed", e)),
            }
        }
        WireMessage::DeletePermissionRule {
            request_id,
            rule_id,
        } => match runtime.orchestrator.delete_permission_rule(&rule_id) {
            Ok(deleted) => Some(WireMessage::PermissionRuleDeleted {
                request_id,
                rule_id,
                deleted,
            }),
            Err(e) => Some(rpc_err(request_id, "delete_permission_rule_failed", e)),
        },
        WireMessage::ResolvePermissionsBatch {
            request_id,
            items,
            decision,
        } => match runtime
            .orchestrator
            .resolve_permissions_batch(items, decision)
            .await
        {
            Ok(result) => Some(WireMessage::PermissionsBatchResolved {
                request_id,
                resolved_count: result.resolved_count,
                skipped_count: result.skipped_count,
                skipped_reasons: result.skipped_reasons,
            }),
            Err(e) => Some(rpc_err(request_id, "resolve_permissions_batch_failed", e)),
        },

        // Unattended Autonomous Goal Mode & Streaming Monitor Engine
        WireMessage::StartGoalRun {
            request_id,
            agent_id,
            objective,
            criteria,
            verify_command,
            max_iterations,
            max_duration_secs,
            replace_existing,
            dispatch_initial_prompt,
        } => {
            let goals = Arc::clone(&runtime.goals);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match Box::pin(goals.start_goal(StartGoalSpec {
                    agent_id,
                    objective,
                    criteria,
                    verify_command,
                    max_iterations,
                    max_duration_secs,
                    dispatch_initial_prompt: dispatch_initial_prompt.unwrap_or(true),
                    replace_existing,
                    from_human: true,
                }))
                .await
                {
                    Ok(goal) => WireMessage::GoalRunUpdated {
                        request_id,
                        goal: Box::new(goal),
                    },
                    Err(e) => rpc_err(request_id, "start_goal_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::ListGoalRuns {
            request_id,
            agent_id,
        } => {
            let goals = Arc::clone(&runtime.goals);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match tokio::task::spawn_blocking(move || {
                    goals.list_goals(agent_id.as_deref())
                })
                .await
                {
                    Ok(Ok(goals)) => WireMessage::GoalRunsSnapshot { request_id, goals },
                    Ok(Err(e)) => rpc_err(request_id, "list_goals_failed", e),
                    Err(e) => rpc_err(request_id, "list_goals_failed", e.to_string()),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::ControlGoalRun {
            request_id,
            goal_id,
            action,
        } => {
            let goals = Arc::clone(&runtime.goals);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match goals.control_goal(&goal_id, action).await {
                    Ok(goal) => WireMessage::GoalRunUpdated {
                        request_id,
                        goal: Box::new(goal),
                    },
                    Err(e) => rpc_err(request_id, "control_goal_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::UpdateGoalRun {
            request_id,
            goal_id,
            objective,
            criteria,
            verify_command,
            max_iterations,
            max_duration_secs,
        } => {
            let goals = Arc::clone(&runtime.goals);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match goals
                    .update_goal_spec(
                        &goal_id,
                        crate::goals::UpdateGoalSpec {
                            objective,
                            criteria,
                            verify_command,
                            max_iterations,
                            max_duration_secs,
                        },
                    )
                    .await
                {
                    Ok(goal) => WireMessage::GoalRunUpdated {
                        request_id,
                        goal: Box::new(goal),
                    },
                    Err(e) => rpc_err(request_id, "update_goal_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::StartMonitorWatch {
            request_id,
            agent_id,
            name,
            kind,
            expires_in_secs,
        } => {
            let goals = Arc::clone(&runtime.goals);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match goals
                    .start_monitor(StartMonitorSpec {
                        agent_id,
                        name,
                        kind,
                        expires_in_secs,
                    })
                    .await
                {
                    Ok(monitor) => WireMessage::MonitorWatchUpdated {
                        request_id,
                        monitor: Box::new(monitor),
                    },
                    Err(e) => rpc_err(request_id, "start_monitor_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::ListMonitorWatches {
            request_id,
            agent_id,
        } => {
            let goals = Arc::clone(&runtime.goals);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match tokio::task::spawn_blocking(move || {
                    goals.list_monitors(agent_id.as_deref())
                })
                .await
                {
                    Ok(Ok(monitors)) => WireMessage::MonitorWatchesSnapshot {
                        request_id,
                        monitors,
                    },
                    Ok(Err(e)) => rpc_err(request_id, "list_monitors_failed", e),
                    Err(e) => rpc_err(request_id, "list_monitors_failed", e.to_string()),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::StopMonitorWatch {
            request_id,
            monitor_id,
        } => {
            let goals = Arc::clone(&runtime.goals);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match goals.stop_monitor(&monitor_id).await {
                    Ok(monitor) => WireMessage::MonitorWatchUpdated {
                        request_id,
                        monitor: Box::new(monitor),
                    },
                    Err(e) => rpc_err(request_id, "stop_monitor_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        // Pure-Rust CDP Browser Automation & Guarded Computer Use
        WireMessage::ListBrowserSessions {
            request_id,
            include_screenshots,
        } => {
            let browser = Arc::clone(&runtime.browser);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let snap = browser
                    .list_snapshot_with_options(include_screenshots)
                    .await;
                let reply = WireMessage::BrowserSessionsSnapshot {
                    request_id,
                    sessions: snap.sessions,
                    policy: snap.policy,
                    chrome_binary: snap.chrome_binary,
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::CreateBrowserSession {
            request_id,
            agent_id,
            initial_url,
            headless,
            viewport_width,
            viewport_height,
            workspace_root,
        } => {
            let browser = Arc::clone(&runtime.browser);
            let store = Arc::clone(&runtime.store);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                // Security: when owned by an agent, ALWAYS bind workspace_root authoritatively
                // from the agent's recorded `cwd` so callers cannot widen upload confinement.
                let resolved_root = if let Some(ref aid) = agent_id {
                    store
                        .get_agent(aid)
                        .ok()
                        .flatten()
                        .map(|a| PathBuf::from(a.cwd))
                } else {
                    workspace_root
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(PathBuf::from)
                };
                let reply = match browser
                    .create_session(CreateBrowserSessionSpec {
                        agent_id,
                        initial_url,
                        headless,
                        viewport_width,
                        viewport_height,
                        workspace_root: resolved_root,
                    })
                    .await
                {
                    Ok(session) => WireMessage::BrowserSessionUpdated {
                        request_id,
                        session: Box::new(session),
                    },
                    Err(e) => rpc_err(request_id, "create_browser_session_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::ExecuteBrowserAction {
            request_id,
            session_id,
            action,
        } => {
            let browser = Arc::clone(&runtime.browser);
            let store = Arc::clone(&runtime.store);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let mut extra_roots: Vec<PathBuf> = Vec::new();
                if let Ok(Some(owner_agent_id)) = browser.get_session_owner(&session_id).await
                    && let Ok(Some(agent)) = store.get_agent(&owner_agent_id)
                {
                    extra_roots.push(PathBuf::from(&agent.cwd));
                    if !agent.workspace_id.is_empty()
                        && let Ok(Some(ws)) = store.get_workspace(&agent.workspace_id)
                    {
                        extra_roots.push(PathBuf::from(&ws.cwd));
                        if let Some(ref src) = ws.source_cwd {
                            extra_roots.push(PathBuf::from(src));
                        }
                    }
                }
                let reply = match browser
                    .execute_action_with_allowed_roots(&session_id, action, &extra_roots)
                    .await
                {
                    Ok(outcome) => WireMessage::BrowserActionResponse {
                        request_id,
                        session: Box::new(outcome.session),
                        elements: outcome.elements,
                        screenshot_base64: outcome.screenshot_base64,
                        text_excerpt: outcome.text_excerpt,
                        captcha_detected: outcome.captcha_detected,
                        picked_element: outcome.picked_element.map(Box::new),
                    },
                    Err(e) => rpc_err(request_id, "execute_browser_action_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::CloseBrowserSession {
            request_id,
            session_id,
        } => {
            let browser = Arc::clone(&runtime.browser);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match browser.close_session(&session_id).await {
                    Ok(snap) => WireMessage::BrowserSessionsSnapshot {
                        request_id,
                        sessions: snap.sessions,
                        policy: snap.policy,
                        chrome_binary: snap.chrome_binary,
                    },
                    Err(e) => rpc_err(request_id, "close_browser_session_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::UpdateBrowserPolicy { request_id, policy } => {
            let browser = Arc::clone(&runtime.browser);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match browser.update_policy(policy).await {
                    Ok(snap) => WireMessage::BrowserSessionsSnapshot {
                        request_id,
                        sessions: snap.sessions,
                        policy: snap.policy,
                        chrome_binary: snap.chrome_binary,
                    },
                    Err(e) => rpc_err(request_id, "update_browser_policy_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        // Batch CSV Fan-Out, Programmable DAG Workflows & Best-of-N Parallel Arena
        WireMessage::StartBatchFanout(__boxed_req) => {
            let orbit_protocol::StartBatchFanoutRequest {
                request_id,
                name,
                cwd,
                csv_content,
                prompt_template,
                provider,
                model,
                mode,
                max_concurrency,
                isolated_worktree,
            } = *__boxed_req;

            let workflows = Arc::clone(&runtime.workflows);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match workflows
                    .start_batch_fanout(StartBatchFanoutSpec {
                        name,
                        cwd,
                        owner_agent_id: None,
                        csv_content,
                        prompt_template,
                        provider,
                        model,
                        mode,
                        max_concurrency,
                        isolated_worktree,
                    })
                    .await
                {
                    Ok(run) => WireMessage::WorkflowRunUpdated {
                        request_id,
                        run: Box::new(run),
                    },
                    Err(e) => rpc_err(request_id, "start_batch_fanout_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::StartDagWorkflow {
            request_id,
            name,
            cwd,
            steps,
            default_provider,
            default_mode,
            max_concurrency,
        } => {
            let workflows = Arc::clone(&runtime.workflows);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match workflows
                    .start_dag_workflow(StartDagWorkflowSpec {
                        name,
                        cwd,
                        owner_agent_id: None,
                        steps,
                        default_provider,
                        default_mode,
                        max_concurrency,
                    })
                    .await
                {
                    Ok(run) => WireMessage::WorkflowRunUpdated {
                        request_id,
                        run: Box::new(run),
                    },
                    Err(e) => rpc_err(request_id, "start_dag_workflow_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::StartBestOfN(__boxed_req) => {
            let orbit_protocol::StartBestOfNRequest {
                request_id,
                name,
                cwd,
                prompt,
                candidates,
                mode,
                verify_command,
            } = *__boxed_req;

            let workflows = Arc::clone(&runtime.workflows);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match workflows
                    .start_best_of_n(StartBestOfNSpec {
                        name,
                        cwd,
                        owner_agent_id: None,
                        prompt,
                        candidates,
                        mode,
                        verify_command,
                    })
                    .await
                {
                    Ok(run) => WireMessage::WorkflowRunUpdated {
                        request_id,
                        run: Box::new(run),
                    },
                    Err(e) => rpc_err(request_id, "start_best_of_n_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::ListWorkflowRuns {
            request_id,
            include_completed,
        } => {
            let workflows = Arc::clone(&runtime.workflows);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match tokio::task::spawn_blocking(move || {
                    workflows.list_runs(include_completed)
                })
                .await
                {
                    Ok(Ok(runs)) => WireMessage::WorkflowRunsSnapshot { request_id, runs },
                    Ok(Err(e)) => rpc_err(request_id, "list_workflow_runs_failed", e),
                    Err(e) => rpc_err(request_id, "list_workflow_runs_failed", e.to_string()),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::CancelWorkflowRun { request_id, run_id } => {
            let workflows = Arc::clone(&runtime.workflows);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match workflows.cancel_run(&run_id).await {
                    Ok(run) => WireMessage::WorkflowRunUpdated {
                        request_id,
                        run: Box::new(run),
                    },
                    Err(e) => rpc_err(request_id, "cancel_workflow_run_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        WireMessage::SelectBestOfNWinner {
            request_id,
            run_id,
            winner_step_id,
            apply_to_workspace,
        } => {
            let workflows = Arc::clone(&runtime.workflows);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match workflows
                    .select_best_of_n_winner(&run_id, &winner_step_id, apply_to_workspace)
                    .await
                {
                    Ok(run) => WireMessage::WorkflowRunUpdated {
                        request_id,
                        run: Box::new(run),
                    },
                    Err(e) => rpc_err(request_id, "select_best_of_n_winner_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        // First-Class Artifacts & SEP-1865 MCP Apps (offloaded via spawn_blocking)
        WireMessage::ListArtifacts {
            request_id,
            workspace_id,
            agent_id,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match tokio::task::spawn_blocking(move || {
                    orch.list_artifacts(workspace_id.as_deref(), agent_id.as_deref())
                })
                .await
                {
                    Ok(Ok(artifacts)) => WireMessage::ArtifactsSnapshot {
                        request_id,
                        artifacts,
                    },
                    Ok(Err(e)) => rpc_err(request_id, "list_artifacts_failed", e),
                    Err(e) => rpc_err(request_id, "list_artifacts_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GetArtifact {
            request_id,
            artifact_id,
            version,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let id_for_err = artifact_id.clone();
                let reply = match tokio::task::spawn_blocking(move || {
                    orch.get_artifact(&artifact_id, version)
                })
                .await
                {
                    Ok(Ok(Some(artifact))) => WireMessage::ArtifactContent {
                        request_id,
                        artifact: Box::new(artifact),
                    },
                    Ok(Ok(None)) => rpc_err(
                        request_id,
                        "artifact_not_found",
                        format!("artifact `{id_for_err}` not found"),
                    ),
                    Ok(Err(e)) => rpc_err(request_id, "get_artifact_failed", e),
                    Err(e) => rpc_err(request_id, "get_artifact_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::UpsertArtifact(__boxed_req) => {
            let orbit_protocol::UpsertArtifactRequest {
                request_id,
                artifact_id,
                workspace_id,
                agent_id,
                title,
                kind,
                language,
                mime_type,
                resource_uri,
                mcp_server_name: _,
                content,
                summary_note,
            } = *__boxed_req;

            let orch = Arc::clone(&runtime.orchestrator);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match tokio::task::spawn_blocking(move || {
                    orch.upsert_artifact(orbit_store::UpsertArtifactInput {
                        artifact_id,
                        workspace_id,
                        agent_id,
                        title,
                        kind,
                        language,
                        mime_type,
                        resource_uri,
                        // SECURITY: client/user UpsertArtifact RPCs cannot spoof trusted MCP
                        // server ownership; only daemon-trusted MCP tool extraction binds a server.
                        mcp_server_name: None,
                        content,
                        summary_note,
                    })
                })
                .await
                {
                    Ok(Ok(artifact)) => WireMessage::ArtifactUpdated {
                        request_id: Some(request_id),
                        artifact: Box::new(artifact),
                    },
                    Ok(Err(e)) => rpc_err(request_id, "upsert_artifact_failed", e),
                    Err(e) => rpc_err(request_id, "upsert_artifact_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ReadMcpResource {
            request_id,
            artifact_id,
            artifact_version,
            uri,
        } => {
            let home = runtime.home_dir.clone();
            let store = Arc::clone(&runtime.store);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                // Strictly resolve the bound MCP server AND workspace cwd from the persisted
                // artifact revision (never from caller-supplied server_name or active agent cwd).
                let resolved =
                    resolve_bound_artifact_mcp_owner(&store, &artifact_id, artifact_version).await;
                let (owner_server, artifact_ws_cwd) = match resolved {
                    Ok(pair) => pair,
                    Err((code, msg)) => {
                        let _ = tx
                            .send(SessionFrame::Wire {
                                msg: rpc_err(request_id, code, msg),
                                zstd,
                            })
                            .await;
                        return;
                    }
                };
                let reply = match crate::mcp_servers::read_mcp_resource(
                    &home,
                    &owner_server,
                    &uri,
                    artifact_ws_cwd.as_deref(),
                )
                .await
                {
                    Ok(content) => WireMessage::McpResourceResponse {
                        request_id,
                        server_name: owner_server,
                        uri,
                        content: Box::new(content),
                    },
                    Err(e) => rpc_err(request_id, "read_mcp_resource_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::CallArtifactMcpTool {
            request_id,
            artifact_id,
            artifact_version,
            tool_name,
            arguments,
        } => {
            let home = runtime.home_dir.clone();
            let store = Arc::clone(&runtime.store);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                // Strictly resolve the bound MCP server AND workspace cwd from the persisted
                // artifact revision (never from caller-supplied cwd or active agent cwd).
                let resolved =
                    resolve_bound_artifact_mcp_owner(&store, &artifact_id, artifact_version).await;
                let (owner_server, artifact_ws_cwd) = match resolved {
                    Ok(pair) => pair,
                    Err((code, msg)) => {
                        let _ = tx
                            .send(SessionFrame::Wire {
                                msg: rpc_err(request_id, code, msg),
                                zstd,
                            })
                            .await;
                        return;
                    }
                };
                let reply = match crate::mcp_servers::call_mcp_tool(
                    &home,
                    &owner_server,
                    &tool_name,
                    arguments,
                    artifact_ws_cwd.as_deref(),
                )
                .await
                {
                    Ok(outcome) => WireMessage::ArtifactMcpToolResponse {
                        request_id,
                        artifact_id,
                        tool_name,
                        outcome,
                    },
                    Err(e) => rpc_err(request_id, "call_artifact_mcp_tool_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::DeleteArtifact {
            request_id,
            artifact_id,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let id_for_reply = artifact_id.clone();
                let reply =
                    match tokio::task::spawn_blocking(move || orch.delete_artifact(&artifact_id))
                        .await
                    {
                        Ok(Ok(true)) => WireMessage::ArtifactDeleted {
                            request_id: Some(request_id),
                            artifact_id: id_for_reply,
                        },
                        Ok(Ok(false)) => rpc_err(
                            request_id,
                            "artifact_not_found",
                            format!("artifact `{id_for_reply}` not found"),
                        ),
                        Ok(Err(e)) => rpc_err(request_id, "delete_artifact_failed", e),
                        Err(e) => rpc_err(request_id, "delete_artifact_failed", e),
                    };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        // Project Instruction Hierarchy Discovery & Atomic Editing
        WireMessage::ListInstructionFiles { request_id, cwd } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => {
                        match discover_instruction_hierarchy(&authorized_cwd).await {
                            Ok(res) => WireMessage::InstructionFilesSnapshot {
                                request_id,
                                cwd,
                                files: res.files,
                                total_tokens: res.total_tokens,
                                merged_preview: res.merged_preview,
                            },
                            Err(e) => rpc_err(request_id, e.rpc_code(), e.to_string()),
                        }
                    }
                    Err(e) => rpc_err(request_id, "instruction_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ReadInstructionFile {
            request_id,
            cwd,
            path,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => match read_instruction_file(&authorized_cwd, &path).await
                    {
                        Ok(res) => WireMessage::InstructionFileContentResponse {
                            request_id,
                            cwd,
                            path: res.path,
                            content: res.content,
                            etag: res.etag,
                            exists: res.exists,
                        },
                        Err(e) => rpc_err(request_id, e.rpc_code(), e.to_string()),
                    },
                    Err(e) => rpc_err(request_id, "instruction_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::SaveInstructionFile {
            request_id,
            cwd,
            path,
            content,
            expected_etag,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let resolved_cwd = expand_host_path(&cwd);
                let reply = match authorize_workspace_mutation_cwd(&store, &resolved_cwd).await {
                    Ok(authorized_cwd) => match save_instruction_file(
                        &authorized_cwd,
                        &path,
                        &content,
                        expected_etag.as_deref(),
                    )
                    .await
                    {
                        Ok(res) => WireMessage::InstructionFileSavedResponse {
                            request_id,
                            cwd,
                            path: res.path,
                            etag: res.etag,
                            size_bytes: res.size_bytes,
                            approx_tokens: res.approx_tokens,
                        },
                        Err(e) => rpc_err(request_id, e.rpc_code(), e.to_string()),
                    },
                    Err(e) => rpc_err(request_id, "instruction_cwd_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        // Path-Scoped Glob Rules (.orbit/rules/*.md, .claude/rules/*.md, .cursor/rules/*.mdc)
        WireMessage::ListPathRules { request_id, cwd } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let home_dir = runtime.home_dir.clone();
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let auth_res = authorize_path_rules_cwd(&store, &cwd).await;
                let reply = match auth_res {
                    Ok(authorized_cwd) => match tokio::task::spawn_blocking(move || {
                        crate::rules::discover_path_rules(&home_dir, authorized_cwd.as_deref())
                    })
                    .await
                    {
                        Ok(snap) => WireMessage::PathRulesSnapshot {
                            request_id,
                            cwd,
                            rules: snap.rules,
                            total_always_tokens: snap.total_always_tokens,
                            token_budget_warning: snap.token_budget_warning,
                        },
                        Err(e) => rpc_err(request_id, "list_path_rules_failed", e),
                    },
                    Err(e) => rpc_err(request_id, "list_path_rules_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::UpsertPathRule(__boxed_req) => {
            let orbit_protocol::UpsertPathRuleRequest {
                request_id,
                cwd,
                scope,
                name,
                description,
                trigger_mode,
                globs,
                enabled,
                body,
                expected_etag,
            } = *__boxed_req;

            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let home_dir = runtime.home_dir.clone();
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let auth_res = authorize_path_rules_cwd(&store, &cwd).await;
                let reply = match auth_res {
                    Ok(authorized_cwd) => {
                        let spec = crate::rules::UpsertRuleSpec {
                            scope,
                            name,
                            description,
                            trigger_mode,
                            globs,
                            enabled,
                            body,
                            expected_etag,
                        };
                        match tokio::task::spawn_blocking(move || {
                            crate::rules::upsert_path_rule(
                                &home_dir,
                                authorized_cwd.as_deref(),
                                &spec,
                            )
                        })
                        .await
                        {
                            Ok(Ok(snap)) => WireMessage::PathRulesSnapshot {
                                request_id,
                                cwd,
                                rules: snap.rules,
                                total_always_tokens: snap.total_always_tokens,
                                token_budget_warning: snap.token_budget_warning,
                            },
                            Ok(Err(e)) => rpc_err(request_id, "upsert_path_rule_failed", e),
                            Err(e) => rpc_err(request_id, "upsert_path_rule_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "upsert_path_rule_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::DeletePathRule {
            request_id,
            cwd,
            path,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let home_dir = runtime.home_dir.clone();
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let auth_res = authorize_path_rules_cwd(&store, &cwd).await;
                let reply = match auth_res {
                    Ok(authorized_cwd) => match tokio::task::spawn_blocking(move || {
                        crate::rules::delete_path_rule(&home_dir, authorized_cwd.as_deref(), &path)
                    })
                    .await
                    {
                        Ok(Ok(snap)) => WireMessage::PathRulesSnapshot {
                            request_id,
                            cwd,
                            rules: snap.rules,
                            total_always_tokens: snap.total_always_tokens,
                            token_budget_warning: snap.token_budget_warning,
                        },
                        Ok(Err(e)) => rpc_err(request_id, "delete_path_rule_failed", e),
                        Err(e) => rpc_err(request_id, "delete_path_rule_failed", e),
                    },
                    Err(e) => rpc_err(request_id, "delete_path_rule_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::MatchPathRules {
            request_id,
            cwd,
            active_paths,
            manual_rule_names,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let home_dir = runtime.home_dir.clone();
            let store = runtime.store.clone();
            session.spawn_tracked(async move {
                let auth_res = authorize_path_rules_cwd(&store, &cwd).await;
                let reply = match auth_res {
                    Ok(authorized_cwd) => match tokio::task::spawn_blocking(move || {
                        crate::rules::match_rules_for_workspace(
                            &home_dir,
                            authorized_cwd.as_deref(),
                            &active_paths,
                            &manual_rule_names,
                        )
                    })
                    .await
                    {
                        Ok(res) => WireMessage::MatchedPathRulesResponse {
                            request_id,
                            cwd,
                            matched: res.matched,
                            injected_markdown: res.injected_markdown,
                            total_tokens: res.total_tokens,
                        },
                        Err(e) => rpc_err(request_id, "match_path_rules_failed", e),
                    },
                    Err(e) => rpc_err(request_id, "match_path_rules_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        // Deterministic Lifecycle Hooks (`$ORBIT_HOME/hooks.json` & `<cwd>/.orbit/hooks.json`)
        WireMessage::ListLifecycleHooks { request_id, cwd } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let hooks = Arc::clone(&runtime.hooks);
            session.spawn_tracked(async move {
                let auth_res = authorize_optional_hooks_cwd(&store, cwd).await;
                let reply = match auth_res {
                    Ok(authorized_cwd) => {
                        match hooks.list_snapshot(authorized_cwd.as_deref()).await {
                            Ok(snap) => WireMessage::LifecycleHooksSnapshot {
                                request_id,
                                hooks: snap.hooks,
                                recent_executions: snap.recent_executions,
                                project_hooks_trusted: snap.project_hooks_trusted,
                            },
                            Err(e) => rpc_err(request_id, "list_lifecycle_hooks_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "list_lifecycle_hooks_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::UpsertLifecycleHook {
            request_id,
            cwd,
            hook,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let hooks = Arc::clone(&runtime.hooks);
            session.spawn_tracked(async move {
                let auth_res = authorize_optional_hooks_cwd(&store, cwd).await;
                let reply = match auth_res {
                    Ok(authorized_cwd) => {
                        match hooks.upsert_hook(authorized_cwd.as_deref(), *hook).await {
                            Ok(snap) => WireMessage::LifecycleHooksSnapshot {
                                request_id,
                                hooks: snap.hooks,
                                recent_executions: snap.recent_executions,
                                project_hooks_trusted: snap.project_hooks_trusted,
                            },
                            Err(e) => rpc_err(request_id, "upsert_lifecycle_hook_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "upsert_lifecycle_hook_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::DeleteLifecycleHook {
            request_id,
            cwd,
            hook_id,
            scope,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let hooks = Arc::clone(&runtime.hooks);
            session.spawn_tracked(async move {
                let auth_res = authorize_optional_hooks_cwd(&store, cwd).await;
                let reply = match auth_res {
                    Ok(authorized_cwd) => match hooks
                        .delete_hook(authorized_cwd.as_deref(), &hook_id, scope)
                        .await
                    {
                        Ok(snap) => WireMessage::LifecycleHooksSnapshot {
                            request_id,
                            hooks: snap.hooks,
                            recent_executions: snap.recent_executions,
                            project_hooks_trusted: snap.project_hooks_trusted,
                        },
                        Err(e) => rpc_err(request_id, "delete_lifecycle_hook_failed", e),
                    },
                    Err(e) => rpc_err(request_id, "delete_lifecycle_hook_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::SetProjectHooksTrust {
            request_id,
            cwd,
            trusted,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let hooks = Arc::clone(&runtime.hooks);
            session.spawn_tracked(async move {
                let auth_res = match authorize_optional_hooks_cwd(&store, Some(cwd)).await {
                    Ok(Some(dir)) => Ok(dir),
                    Ok(None) => Err(
                        "A valid workspace directory is required to update project hook trust"
                            .to_string(),
                    ),
                    Err(e) => Err(e),
                };
                let reply = match auth_res {
                    Ok(authorized_cwd) => {
                        match hooks.set_project_trust(&authorized_cwd, trusted).await {
                            Ok(snap) => WireMessage::LifecycleHooksSnapshot {
                                request_id,
                                hooks: snap.hooks,
                                recent_executions: snap.recent_executions,
                                project_hooks_trusted: snap.project_hooks_trusted,
                            },
                            Err(e) => rpc_err(request_id, "set_project_hooks_trust_failed", e),
                        }
                    }
                    Err(e) => rpc_err(request_id, "set_project_hooks_trust_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::TestLifecycleHook {
            request_id,
            cwd,
            hook_id,
            sample_payload,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let store = runtime.store.clone();
            let hooks = Arc::clone(&runtime.hooks);
            session.spawn_tracked(async move {
                let auth_res = authorize_optional_hooks_cwd(&store, cwd).await;
                let reply = match auth_res {
                    Ok(authorized_cwd) => match hooks
                        .test_hook(authorized_cwd.as_deref(), &hook_id, sample_payload)
                        .await
                    {
                        Ok(record) => WireMessage::HookTestResultResponse {
                            request_id,
                            record: Box::new(record),
                        },
                        Err(e) => rpc_err(request_id, "test_lifecycle_hook_failed", e),
                    },
                    Err(e) => rpc_err(request_id, "test_lifecycle_hook_denied", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        // External Event Triggers (GitHub, Slack, Linear, Generic Webhook + GitHub PR Polling)
        WireMessage::ListEventTriggers { request_id } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let triggers = Arc::clone(&runtime.triggers);
            session.spawn_tracked(async move {
                let reply = match triggers.list_snapshot().await {
                    Ok(snap) => WireMessage::EventTriggersSnapshot {
                        request_id,
                        triggers: snap.triggers,
                        recent_deliveries: snap.recent_deliveries,
                        base_webhook_url: snap.base_webhook_url,
                    },
                    Err(e) => rpc_err(request_id, "list_event_triggers_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::UpsertEventTrigger(__boxed_req) => {
            let orbit_protocol::UpsertEventTriggerRequest {
                request_id,
                trigger_id,
                name,
                source,
                event_filters,
                prompt_template,
                target,
                secret,
                keep_existing_secret,
                github_poll,
                github_token,
                keep_existing_token,
                enabled,
            } = *__boxed_req;

            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let triggers = Arc::clone(&runtime.triggers);
            session.spawn_tracked(async move {
                let req = UpsertTriggerRequest {
                    trigger_id,
                    name,
                    source,
                    event_filters,
                    prompt_template,
                    target,
                    secret,
                    keep_existing_secret,
                    github_poll,
                    github_token,
                    keep_existing_token,
                    enabled,
                };
                let reply = match triggers.upsert_trigger(req).await {
                    Ok(snap) => WireMessage::EventTriggersSnapshot {
                        request_id,
                        triggers: snap.triggers,
                        recent_deliveries: snap.recent_deliveries,
                        base_webhook_url: snap.base_webhook_url,
                    },
                    Err(e) => rpc_err(request_id, "upsert_event_trigger_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::DeleteEventTrigger {
            request_id,
            trigger_id,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let triggers = Arc::clone(&runtime.triggers);
            session.spawn_tracked(async move {
                let reply = match triggers.delete_trigger(&trigger_id).await {
                    Ok(snap) => WireMessage::EventTriggersSnapshot {
                        request_id,
                        triggers: snap.triggers,
                        recent_deliveries: snap.recent_deliveries,
                        base_webhook_url: snap.base_webhook_url,
                    },
                    Err(e) => rpc_err(request_id, "delete_event_trigger_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::TestEventTrigger {
            request_id,
            trigger_id,
            sample_event_type,
            sample_payload,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let triggers = Arc::clone(&runtime.triggers);
            session.spawn_tracked(async move {
                let reply = match triggers
                    .test_trigger(&trigger_id, &sample_event_type, sample_payload)
                    .await
                {
                    Ok(delivery) => WireMessage::EventTriggerTestResponse {
                        request_id,
                        delivery: Box::new(delivery),
                    },
                    Err(e) => rpc_err(request_id, "test_event_trigger_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }

        // Schedules & Heartbeats
        WireMessage::ListSchedules {
            request_id,
            include_completed,
        } => match run_blocking_store(&runtime.store, move |s| s.list_schedules(include_completed))
            .await
        {
            Ok(mut schedules) => {
                if auth.is_mesh_token() || session_scope.is_some() {
                    schedules.retain(|s| {
                        is_schedule_visible_to_session(auth, session_scope.as_ref(), s)
                    });
                }
                Some(WireMessage::SchedulesSnapshot {
                    request_id,
                    schedules,
                })
            }
            Err(e) => Some(rpc_err(request_id, "store_error", e)),
        },
        WireMessage::CreateSchedule(__boxed_req) => {
            let orbit_protocol::CreateScheduleRequest {
                request_id,
                name,
                cron_expr,
                timezone,
                prompt,
                target,
                max_runs,
                expires_at,
                created_by_agent,
                mesh_scope,
            } = *__boxed_req;

            if let Some(ref cid) = created_by_agent {
                let cid_lookup = cid.clone();
                if let Ok(Some(creator)) =
                    run_blocking_store(&runtime.store, move |s| s.get_agent(&cid_lookup)).await
                    && !is_agent_visible_to_session(auth, session_scope.as_ref(), &creator)
                {
                    return Ok(Some(rpc_err(
                        request_id,
                        "mesh_scope_forbidden",
                        format!("creator agent `{cid}` is outside this session's mesh scope"),
                    )));
                }
            }
            let effective_mesh_scope = match crate::manager::attenuate_mesh_scope(
                session_scope.as_ref(),
                mesh_scope.as_ref(),
            ) {
                Ok(s) => s,
                Err(e) => return Ok(Some(rpc_err(request_id, "mesh_scope_forbidden", e))),
            };
            let sched_eng = Arc::clone(&runtime.scheduler);
            match run_blocking_rpc(move || {
                sched_eng.create_schedule_scoped(
                    name,
                    &cron_expr,
                    timezone,
                    prompt,
                    target,
                    max_runs,
                    expires_at,
                    created_by_agent,
                    effective_mesh_scope,
                )
            })
            .await
            {
                Ok(schedule) => Some(WireMessage::ScheduleCreated {
                    request_id,
                    schedule: Box::new(schedule),
                }),
                Err(e) => Some(rpc_err(request_id, "create_schedule_failed", e)),
            }
        }
        WireMessage::UpdateSchedule(__boxed_req) => {
            let orbit_protocol::UpdateScheduleRequest {
                request_id,
                schedule_id,
                name,
                cron_expr,
                timezone,
                prompt,
                max_runs,
                expires_at,
                archive_on_finish,
            } = *__boxed_req;

            let sched_eng = Arc::clone(&runtime.scheduler);
            match run_blocking_rpc(move || {
                sched_eng.update_schedule(
                    &schedule_id,
                    name,
                    cron_expr.as_deref(),
                    timezone.as_deref(),
                    prompt,
                    max_runs,
                    expires_at,
                    archive_on_finish,
                )
            })
            .await
            {
                Ok(_) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "update_schedule_failed", e)),
            }
        }
        WireMessage::PauseSchedule {
            request_id,
            schedule_id,
        } => {
            let sched_eng = Arc::clone(&runtime.scheduler);
            match run_blocking_rpc(move || {
                sched_eng.set_schedule_status(&schedule_id, ScheduleStatus::Paused)
            })
            .await
            {
                Ok(_) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "pause_schedule_failed", e)),
            }
        }
        WireMessage::ResumeSchedule {
            request_id,
            schedule_id,
        } => {
            let sched_eng = Arc::clone(&runtime.scheduler);
            match run_blocking_rpc(move || {
                sched_eng.set_schedule_status(&schedule_id, ScheduleStatus::Active)
            })
            .await
            {
                Ok(_) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "resume_schedule_failed", e)),
            }
        }
        WireMessage::RunScheduleOnce {
            request_id,
            schedule_id,
        } => {
            let scheduler = runtime.scheduler.clone();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match scheduler.run_once(&schedule_id).await {
                    Ok(_) => WireMessage::Ack { request_id },
                    Err(e) => rpc_err(request_id, "run_schedule_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::DeleteSchedule {
            request_id,
            schedule_id,
        } => {
            let sched_eng = Arc::clone(&runtime.scheduler);
            match run_blocking_rpc(move || sched_eng.delete_schedule(&schedule_id)).await {
                Ok(()) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "delete_schedule_failed", e)),
            }
        }
        WireMessage::ListScheduleRuns {
            request_id,
            schedule_id,
            limit,
        } => {
            let sid_bg = schedule_id.clone();
            match run_blocking_store(&runtime.store, move |s| {
                s.list_schedule_runs(&sid_bg, limit.unwrap_or(50) as usize)
            })
            .await
            {
                Ok(runs) => Some(WireMessage::ScheduleRunsSnapshot {
                    request_id,
                    schedule_id,
                    runs,
                }),
                Err(e) => Some(rpc_err(request_id, "store_error", e)),
            }
        }

        // Daemon-to-Daemon Connected Hosts & Scoped Mesh Tokens
        WireMessage::ListConnectedHosts {
            request_id,
            mesh_id,
        } => {
            if let (Some(sc), Some(req_mid)) = (session_scope.as_ref(), mesh_id.as_deref())
                && !req_mid.trim().is_empty()
                && req_mid.trim() != sc.mesh_id
            {
                return Ok(Some(rpc_err(
                    request_id,
                    "mesh_scope_forbidden",
                    format!(
                        "cannot list connected hosts for mesh `{req_mid}` from session in `{}`",
                        sc.mesh_id
                    ),
                )));
            }
            let effective_req = mesh_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| session_scope.as_ref().map(|s| s.mesh_id.as_str()));
            match runtime
                .connected_hosts
                .resolve_effective_mesh_id(effective_req)
            {
                Ok(eff_mesh) => {
                    let hosts = runtime
                        .connected_hosts
                        .list_summaries_for_mesh(&eff_mesh)
                        .await;
                    Some(WireMessage::ConnectedHostsSnapshot { request_id, hosts })
                }
                Err(e) => Some(rpc_err(request_id, "mesh_id_required", e)),
            }
        }
        other => return Err(Box::new(other)),
    };
    Ok(reply)
}
