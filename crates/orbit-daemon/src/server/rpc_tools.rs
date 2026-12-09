use std::future::Future;
use std::path::PathBuf;
use std::sync::Arc;

use orbit_protocol::{MeshScope, ScheduleStatus, WireMessage};
use uuid::Uuid;

use crate::browser::{BrowserHostSnapshot, CreateBrowserSessionSpec};
use crate::goals::{StartGoalSpec, StartMonitorSpec};
use crate::hooks::LifecycleHooksSnapshotData;
use crate::instructions::{
    InstructionError, discover_instruction_hierarchy, read_instruction_file, save_instruction_file,
};
use crate::rules::DiscoveredPathRules;
use crate::server::auth::SessionAuth;
use crate::server::policy::is_schedule_visible_to_session;
use crate::server::session::{
    RpcCtx, ensure_local_agent_visible, resolve_scoped_mesh_id, rpc_blocking_ack, rpc_blocking_map,
    rpc_dispatch_blocking, rpc_dispatch_blocking_inline, rpc_dispatch_map, rpc_dispatch_spawn,
    rpc_err, run_blocking_ok, run_blocking_rpc, run_blocking_store,
};
use crate::server::upgrade::{
    authorize_git_repo_root_mutation, authorize_optional_hooks_cwd, authorize_path_rules_cwd,
    expand_host_path, resolve_bound_artifact_mcp_owner,
};
use crate::triggers::{EventTriggersSnapshotData, UpsertTriggerRequest};
use crate::workflows::{StartBatchFanoutSpec, StartBestOfNSpec, StartDagWorkflowSpec};
use crate::{fim, voice};

fn browser_snap(request_id: Uuid, s: BrowserHostSnapshot) -> WireMessage {
    WireMessage::BrowserSessionsSnapshot {
        request_id,
        sessions: s.sessions,
        policy: s.policy,
        chrome_binary: s.chrome_binary,
    }
}

fn hooks_snap(request_id: Uuid, s: LifecycleHooksSnapshotData) -> WireMessage {
    WireMessage::LifecycleHooksSnapshot {
        request_id,
        hooks: s.hooks,
        recent_executions: s.recent_executions,
        project_hooks_trusted: s.project_hooks_trusted,
    }
}

fn triggers_snap(request_id: Uuid, s: EventTriggersSnapshotData) -> WireMessage {
    WireMessage::EventTriggersSnapshot {
        request_id,
        triggers: s.triggers,
        recent_deliveries: s.recent_deliveries,
        base_webhook_url: s.base_webhook_url,
    }
}

fn rules_snap(request_id: Uuid, cwd: String, s: DiscoveredPathRules) -> WireMessage {
    WireMessage::PathRulesSnapshot {
        request_id,
        cwd,
        rules: s.rules,
        total_always_tokens: s.total_always_tokens,
        token_budget_warning: s.token_budget_warning,
    }
}

fn spawn_instruction_rpc<T, Fut: Future<Output = Result<T, InstructionError>> + Send + 'static>(
    ctx: &RpcCtx<'_>,
    request_id: Uuid,
    cwd: String,
    run: impl FnOnce(PathBuf) -> Fut + Send + 'static,
    ok: impl FnOnce(String, T) -> WireMessage + Send + 'static,
) -> Option<WireMessage> {
    ctx.spawn_auth_cwd(
        request_id,
        cwd,
        "instruction_cwd_denied",
        move |dir, cwd| async move {
            match run(dir).await {
                Ok(v) => ok(cwd, v),
                Err(e) => rpc_err(request_id, e.rpc_code(), e.to_string()),
            }
        },
    )
}

fn spawn_hooks_rpc<T, E: std::fmt::Display, Fut: Future<Output = Result<T, E>> + Send + 'static>(
    ctx: &RpcCtx<'_>,
    request_id: Uuid,
    cwd: Option<String>,
    denied_code: &'static str,
    failed_code: &'static str,
    run: impl FnOnce(Arc<crate::hooks::HooksEngine>, Option<PathBuf>) -> Fut + Send + 'static,
    ok: impl FnOnce(T) -> WireMessage + Send + 'static,
) -> Option<WireMessage> {
    let (store, hooks) = (
        Arc::clone(&ctx.runtime.store),
        Arc::clone(&ctx.runtime.hooks),
    );
    ctx.spawn_wire(async move {
        match authorize_optional_hooks_cwd(&store, cwd).await {
            Ok(dir) => match run(hooks, dir).await {
                Ok(v) => ok(v),
                Err(e) => rpc_err(request_id, failed_code, e),
            },
            Err(e) => rpc_err(request_id, denied_code, e),
        }
    })
}

fn spawn_bound_artifact_mcp<
    T,
    E: std::fmt::Display,
    Fut: Future<Output = Result<T, E>> + Send + 'static,
>(
    ctx: &RpcCtx<'_>,
    request_id: Uuid,
    artifact_id: String,
    artifact_version: Option<u32>,
    failed_code: &'static str,
    run: impl FnOnce(PathBuf, String, Option<PathBuf>) -> Fut + Send + 'static,
    ok: impl FnOnce(String, T) -> WireMessage + Send + 'static,
) -> Option<WireMessage> {
    let (home, store) = (ctx.runtime.home_dir.clone(), Arc::clone(&ctx.runtime.store));
    ctx.spawn_wire(async move {
        let (owner, ws_cwd) =
            match resolve_bound_artifact_mcp_owner(&store, &artifact_id, artifact_version).await {
                Ok(pair) => pair,
                Err((code, msg)) => return rpc_err(request_id, code, msg),
            };
        match run(home, owner.clone(), ws_cwd).await {
            Ok(v) => ok(owner, v),
            Err(e) => rpc_err(request_id, failed_code, e),
        }
    })
}

macro_rules! dispatch_lsp_table {
    ($ctx:expr, $req:expr;
     $( $var:ident { request_id: $rid:ident, cwd $(, $f:ident)* } => $code:expr => |$lsp:ident, $dir:ident| $call:expr => |$ocwd:ident, $val:ident| $reply:expr );* $(;)?
    ) => {
        match $req {
            $( WireMessage::$var { request_id: $rid, cwd $(, $f)* } => {
                return Ok($ctx.spawn_lsp($rid, cwd, $code, move |$lsp, $dir| async move { $call.await }, move |$ocwd, $val| $reply));
            } )*
            other => other,
        }
    };
}

macro_rules! dispatch_hooks_table {
    ($ctx:expr, $req:expr;
     $( $var:ident { request_id: $rid:ident, cwd $(, $f:ident)* } => ($denied:expr, $failed:expr) => |$h:ident, $dir:ident| $call:expr => |$val:ident| $reply:expr );* $(;)?
    ) => {
        match $req {
            $( WireMessage::$var { request_id: $rid, cwd $(, $f)* } => {
                return Ok(spawn_hooks_rpc($ctx, $rid, cwd, $denied, $failed, move |$h, $dir| async move { $call.await }, move |$val| $reply));
            } )*
            other => other,
        }
    };
}

macro_rules! dispatch_instr_table {
    ($ctx:expr, $req:expr;
     $( $var:ident { request_id: $rid:ident, cwd $(, $f:ident)* } => |$dir:ident| $call:expr => |$ocwd:ident, $res:ident| $reply:expr );* $(;)?
    ) => {
        match $req {
            $( WireMessage::$var { request_id: $rid, cwd $(, $f)* } => {
                return Ok(spawn_instruction_rpc($ctx, $rid, cwd, move |$dir| async move { $call.await }, move |$ocwd, $res| $reply));
            } )*
            other => other,
        }
    };
}

#[allow(clippy::too_many_lines, clippy::too_many_arguments)]
pub(crate) async fn handle_wire_rpc_tools_and_automation(
    ctx: &RpcCtx<'_>,
    auth: &SessionAuth,
    session_scope: Option<&MeshScope>,
    req: WireMessage,
) -> Result<Option<WireMessage>, Box<WireMessage>> {
    let runtime = ctx.runtime;

    let req = dispatch_lsp_table!(ctx, req;
        ListLspServers { request_id: r, cwd } => "list_lsp_servers_failed" => |lsp, dir| lsp.list_servers(&dir) => |cwd, servers| WireMessage::LspServersSnapshot { request_id: r, cwd, servers };
        LspQuerySymbols { request_id: r, cwd, query, path, limit } => "lsp_query_symbols_failed" => |lsp, dir| lsp.query_symbols(&dir, &query, path.as_deref(), limit) => |cwd, symbols| WireMessage::LspSymbolsResponse { request_id: r, cwd, symbols };
        LspGetDiagnostics { request_id: r, cwd, path } => "lsp_diagnostics_failed" => |lsp, dir| lsp.get_diagnostics(&dir, path.as_deref()) => |cwd, diagnostics| WireMessage::LspDiagnosticsResponse { request_id: r, cwd, diagnostics };
        LspGotoDefinition { request_id: r, cwd, path, line, col } => "lsp_goto_definition_failed" => |lsp, dir| lsp.goto_definition(&dir, &path, line, col) => |cwd, locations| WireMessage::LspLocationsResponse { request_id: r, cwd, locations };
        LspHover { request_id: r, cwd, path, line, col, content } => "lsp_hover_failed" => |lsp, dir| lsp.hover(&dir, &path, line, col, content.as_deref()) => |cwd, hover| WireMessage::LspHoverResponse { request_id: r, cwd, hover };
        LspReferences { request_id: r, cwd, path, line, col, include_declaration, content } => "lsp_references_failed" => |lsp, dir| lsp.references(&dir, &path, line, col, include_declaration, content.as_deref()) => |cwd, references| WireMessage::LspReferencesResponse { request_id: r, cwd, references };
        LspCompletion { request_id: r, cwd, path, line, col, trigger_character, content } => "lsp_completion_failed" => |lsp, dir| lsp.completion(&dir, &path, line, col, trigger_character.as_deref(), content.as_deref()) => |cwd, items| WireMessage::LspCompletionResponse { request_id: r, cwd, items };
        LspCodeActionRequest { request_id: r, cwd, path, line, col, end_line, end_col, diagnostics, content } => "lsp_code_action_failed" => |lsp, dir| lsp.code_action(&dir, &path, orbit_protocol::LspRange { line, col, end_line, end_col }, &diagnostics, content.as_deref()) => |cwd, actions| WireMessage::LspCodeActionResponse { request_id: r, cwd, actions };
        LspRename { request_id: r, cwd, path, line, col, new_name, content } => "lsp_rename_failed" => |lsp, dir| lsp.rename(&dir, &path, line, col, &new_name, content.as_deref()) => |cwd, result| WireMessage::LspWorkspaceEditResponse { request_id: r, cwd, result };
        LspApplyWorkspaceEdit { request_id: r, cwd, edit } => "lsp_apply_workspace_edit_failed" => |lsp, dir| lsp.apply_workspace_edit(&dir, &edit) => |cwd, result| WireMessage::LspWorkspaceEditResponse { request_id: r, cwd, result };
        RestartLspServer { request_id: r, cwd, server_id } => "restart_lsp_server_failed" => |lsp, dir| lsp.restart_server(&dir, &server_id) => |cwd, servers| WireMessage::LspServersSnapshot { request_id: r, cwd, servers };
    );

    let req = dispatch_hooks_table!(ctx, req;
        ListLifecycleHooks { request_id: r, cwd } => ("list_lifecycle_hooks_denied", "list_lifecycle_hooks_failed") => |h, d| h.list_snapshot(d.as_deref()) => |s| hooks_snap(r, s);
        UpsertLifecycleHook { request_id: r, cwd, hook } => ("upsert_lifecycle_hook_denied", "upsert_lifecycle_hook_failed") => |h, d| h.upsert_hook(d.as_deref(), *hook) => |s| hooks_snap(r, s);
        DeleteLifecycleHook { request_id: r, cwd, hook_id, scope } => ("delete_lifecycle_hook_denied", "delete_lifecycle_hook_failed") => |h, d| h.delete_hook(d.as_deref(), &hook_id, scope) => |s| hooks_snap(r, s);
        TestLifecycleHook { request_id: r, cwd, hook_id, sample_payload } => ("test_lifecycle_hook_denied", "test_lifecycle_hook_failed") => |h, d| h.test_hook(d.as_deref(), &hook_id, sample_payload) => |rec| WireMessage::HookTestResultResponse { request_id: r, record: Box::new(rec) };
    );

    let req = dispatch_instr_table!(ctx, req;
        ListInstructionFiles { request_id: r, cwd } => |d| discover_instruction_hierarchy(&d) => |cwd, v| WireMessage::InstructionFilesSnapshot { request_id: r, cwd, files: v.files, total_tokens: v.total_tokens, merged_preview: v.merged_preview };
        ReadInstructionFile { request_id: r, cwd, path } => |d| read_instruction_file(&d, &path) => |cwd, v| WireMessage::InstructionFileContentResponse { request_id: r, cwd, path: v.path, content: v.content, etag: v.etag, exists: v.exists };
        SaveInstructionFile { request_id: r, cwd, path, content, expected_etag } => |d| save_instruction_file(&d, &path, &content, expected_etag.as_deref()) => |cwd, v| WireMessage::InstructionFileSavedResponse { request_id: r, cwd, path: v.path, etag: v.etag, size_bytes: v.size_bytes, approx_tokens: v.approx_tokens };
    );

    let req = rpc_dispatch_map!(req;
        GetFimConfig { request_id: r } => "fim_config" => fim::config(&runtime.home_dir).await => |config| WireMessage::FimConfigState { request_id: r, config };
        UpdateFimConfig { request_id: r, config } => "fim_config" => fim::update(&runtime.home_dir, config).await => |config| WireMessage::FimConfigState { request_id: r, config };
        UpdateGuardianConfig { request_id: r, config } => "update_guardian_config_failed" => runtime.orchestrator.guardian.update_config(config).await => |(config, recent_audits)| WireMessage::GuardianConfigSnapshot { request_id: r, config, recent_audits };
        ListPermissionRules { request_id: r, project_cwd } => "list_permission_rules_failed" => runtime.orchestrator.list_permission_rules(project_cwd.as_deref()) => |rules| WireMessage::PermissionRulesSnapshot { request_id: r, rules };
        UpsertPermissionRule { request_id: r, rule } => "upsert_permission_rule_failed" => runtime.orchestrator.upsert_permission_rule(rule) => |rule| WireMessage::PermissionRuleUpdated { request_id: r, rule };
        DeletePermissionRule { request_id: r, rule_id } => "delete_permission_rule_failed" => runtime.orchestrator.delete_permission_rule(&rule_id) => |deleted| WireMessage::PermissionRuleDeleted { request_id: r, rule_id, deleted };
        ResolvePermissionsBatch { request_id: r, items, decision } => "resolve_permissions_batch_failed" => runtime.orchestrator.resolve_permissions_batch(items, decision).await => |v| WireMessage::PermissionsBatchResolved { request_id: r, resolved_count: v.resolved_count, skipped_count: v.skipped_count, skipped_reasons: v.skipped_reasons };
    );

    let req = rpc_dispatch_blocking_inline!(req;
        PauseSchedule { request_id: r, schedule_id } [s = Arc::clone(&runtime.scheduler)] => "pause_schedule_failed" => s.set_schedule_status(&schedule_id, ScheduleStatus::Paused) => |_| WireMessage::Ack { request_id: r };
        ResumeSchedule { request_id: r, schedule_id } [s = Arc::clone(&runtime.scheduler)] => "resume_schedule_failed" => s.set_schedule_status(&schedule_id, ScheduleStatus::Active) => |_| WireMessage::Ack { request_id: r };
        DeleteSchedule { request_id: r, schedule_id } [s = Arc::clone(&runtime.scheduler)] => "delete_schedule_failed" => s.delete_schedule(&schedule_id) => |()| WireMessage::Ack { request_id: r };
        ListScheduleRuns { request_id: r, schedule_id, limit } [s = Arc::clone(&runtime.store), sid = schedule_id.clone()] => "store_error" => s.list_schedule_runs(&sid, limit.unwrap_or(50) as usize) => |runs| WireMessage::ScheduleRunsSnapshot { request_id: r, schedule_id, runs };
    );

    let req = rpc_dispatch_spawn!(ctx, req;
        CreateConditionalTimer { request_id: r, agent_id, duration_seconds, prompt, condition } [t = Arc::clone(&runtime.conditional_timers)] => "create_conditional_timer_failed" => t.create_timer(&agent_id, duration_seconds, prompt, condition).await => |timer| WireMessage::ConditionalTimerCreated { request_id: r, timer: Box::new(timer) };
        CancelConditionalTimer { request_id: r, timer_id } [t = Arc::clone(&runtime.conditional_timers)] => "cancel_conditional_timer_failed" => t.cancel_timer(&timer_id).await => |timer| WireMessage::ConditionalTimerUpdated { request_id: r, timer: Box::new(timer) };
        FireConditionalTimerNow { request_id: r, timer_id } [t = Arc::clone(&runtime.conditional_timers)] => "fire_conditional_timer_failed" => t.fire_timer_now(&timer_id).await => |timer| WireMessage::ConditionalTimerUpdated { request_id: r, timer: Box::new(timer) };
        StartGoalRun { request_id: r, agent_id, objective, criteria, verify_command, max_iterations, max_duration_secs, replace_existing, dispatch_initial_prompt } [g = Arc::clone(&runtime.goals)] => "start_goal_failed" => Box::pin(g.start_goal(StartGoalSpec { agent_id, objective, criteria, verify_command, max_iterations, max_duration_secs, dispatch_initial_prompt: dispatch_initial_prompt.unwrap_or(true), replace_existing, from_human: true })).await => |goal| WireMessage::GoalRunUpdated { request_id: r, goal: Box::new(goal) };
        ControlGoalRun { request_id: r, goal_id, action } [g = Arc::clone(&runtime.goals)] => "control_goal_failed" => g.control_goal(&goal_id, action).await => |goal| WireMessage::GoalRunUpdated { request_id: r, goal: Box::new(goal) };
        UpdateGoalRun { request_id: r, goal_id, objective, criteria, verify_command, max_iterations, max_duration_secs } [g = Arc::clone(&runtime.goals)] => "update_goal_failed" => g.update_goal_spec(&goal_id, crate::goals::UpdateGoalSpec { objective, criteria, verify_command, max_iterations, max_duration_secs }).await => |goal| WireMessage::GoalRunUpdated { request_id: r, goal: Box::new(goal) };
        StartMonitorWatch { request_id: r, agent_id, name, kind, expires_in_secs } [g = Arc::clone(&runtime.goals)] => "start_monitor_failed" => g.start_monitor(StartMonitorSpec { agent_id, name, kind, expires_in_secs }).await => |monitor| WireMessage::MonitorWatchUpdated { request_id: r, monitor: Box::new(monitor) };
        StopMonitorWatch { request_id: r, monitor_id } [g = Arc::clone(&runtime.goals)] => "stop_monitor_failed" => g.stop_monitor(&monitor_id).await => |monitor| WireMessage::MonitorWatchUpdated { request_id: r, monitor: Box::new(monitor) };
        CloseBrowserSession { request_id: r, session_id } [b = Arc::clone(&runtime.browser)] => "close_browser_session_failed" => b.close_session(&session_id).await => |s| browser_snap(r, s);
        UpdateBrowserPolicy { request_id: r, policy } [b = Arc::clone(&runtime.browser)] => "update_browser_policy_failed" => b.update_policy(policy).await => |s| browser_snap(r, s);
        StartDagWorkflow { request_id: r, name, cwd, steps, default_provider, default_mode, max_concurrency } [w = Arc::clone(&runtime.workflows)] => "start_dag_workflow_failed" => w.start_dag_workflow(StartDagWorkflowSpec { name, cwd, owner_agent_id: None, steps, default_provider, default_mode, max_concurrency }).await => |run| WireMessage::WorkflowRunUpdated { request_id: r, run: Box::new(run) };
        CancelWorkflowRun { request_id: r, run_id } [w = Arc::clone(&runtime.workflows)] => "cancel_workflow_run_failed" => w.cancel_run(&run_id).await => |run| WireMessage::WorkflowRunUpdated { request_id: r, run: Box::new(run) };
        SelectBestOfNWinner { request_id: r, run_id, winner_step_id, apply_to_workspace } [w = Arc::clone(&runtime.workflows)] => "select_best_of_n_winner_failed" => w.select_best_of_n_winner(&run_id, &winner_step_id, apply_to_workspace).await => |run| WireMessage::WorkflowRunUpdated { request_id: r, run: Box::new(run) };
        ListEventTriggers { request_id: r } [t = Arc::clone(&runtime.triggers)] => "list_event_triggers_failed" => t.list_snapshot().await => |s| triggers_snap(r, s);
        DeleteEventTrigger { request_id: r, trigger_id } [t = Arc::clone(&runtime.triggers)] => "delete_event_trigger_failed" => t.delete_trigger(&trigger_id).await => |s| triggers_snap(r, s);
        TestEventTrigger { request_id: r, trigger_id, sample_event_type, sample_payload } [t = Arc::clone(&runtime.triggers)] => "test_event_trigger_failed" => t.test_trigger(&trigger_id, &sample_event_type, sample_payload).await => |delivery| WireMessage::EventTriggerTestResponse { request_id: r, delivery: Box::new(delivery) };
        RunScheduleOnce { request_id: r, schedule_id } [s = Arc::clone(&runtime.scheduler)] => "run_schedule_failed" => s.run_once(&schedule_id).await => |_| WireMessage::Ack { request_id: r };
    );

    let req = rpc_dispatch_blocking!(ctx, req;
        ListConditionalTimers { request_id: r, agent_id, include_resolved } [t = Arc::clone(&runtime.conditional_timers)] => "list_conditional_timers_failed" => t.list_timers(agent_id.as_deref(), include_resolved) => |timers| WireMessage::ConditionalTimersSnapshot { request_id: r, timers };
        ListGoalRuns { request_id: r, agent_id } [g = Arc::clone(&runtime.goals)] => "list_goals_failed" => g.list_goals(agent_id.as_deref()) => |goals| WireMessage::GoalRunsSnapshot { request_id: r, goals };
        ListMonitorWatches { request_id: r, agent_id } [g = Arc::clone(&runtime.goals)] => "list_monitors_failed" => g.list_monitors(agent_id.as_deref()) => |monitors| WireMessage::MonitorWatchesSnapshot { request_id: r, monitors };
        ListWorkflowRuns { request_id: r, include_completed } [w = Arc::clone(&runtime.workflows)] => "list_workflow_runs_failed" => w.list_runs(include_completed) => |runs| WireMessage::WorkflowRunsSnapshot { request_id: r, runs };
        ListArtifacts { request_id: r, workspace_id, agent_id } [o = Arc::clone(&runtime.orchestrator)] => "list_artifacts_failed" => o.list_artifacts(workspace_id.as_deref(), agent_id.as_deref()) => |artifacts| WireMessage::ArtifactsSnapshot { request_id: r, artifacts };
    );

    let reply = match req {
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
            let rt = Arc::clone(runtime);
            ctx.spawn_wire(async move {
                let _permit = permit;
                voice::handle(&rt, request_id, req)
                    .await
                    .unwrap_or_else(|err| rpc_err(request_id, "voice_request_failed", err))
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
            ctx.spawn_res(
                request_id,
                "fim_prediction",
                async move {
                    let _slot = slot;
                    fim::predict(&fim::config(&home).await?, request_id, &prefix, &suffix).await
                },
                move |p| WireMessage::InlineEditPrediction {
                    request_id,
                    completion: p.completion,
                    latency_ms: p.latency_ms,
                    source: p.source,
                },
            )
        }
        WireMessage::RunPrPatrol {
            request_id,
            cwd,
            base_ref,
            head_ref,
            pr_number,
            post_github_comments,
        } => {
            let store = Arc::clone(&runtime.store);
            ctx.spawn_wire(async move {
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
                    Err((msg, code)) => rpc_err(request_id, code, msg),
                }
            })
        }
        WireMessage::GetGuardianConfig { request_id } => {
            let (config, recent_audits) = runtime.orchestrator.guardian.snapshot().await;
            Some(WireMessage::GuardianConfigSnapshot {
                request_id,
                config,
                recent_audits,
            })
        }
        WireMessage::ListBrowserSessions {
            request_id,
            include_screenshots,
        } => {
            let browser = Arc::clone(&runtime.browser);
            ctx.spawn_wire(async move {
                browser_snap(
                    request_id,
                    browser
                        .list_snapshot_with_options(include_screenshots)
                        .await,
                )
            })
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
            let (browser, store) = (Arc::clone(&runtime.browser), Arc::clone(&runtime.store));
            ctx.spawn_res(
                request_id,
                "create_browser_session_failed",
                async move {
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
                    browser
                        .create_session(CreateBrowserSessionSpec {
                            agent_id,
                            initial_url,
                            headless,
                            viewport_width,
                            viewport_height,
                            workspace_root: resolved_root,
                        })
                        .await
                },
                move |session| WireMessage::BrowserSessionUpdated {
                    request_id,
                    session: Box::new(session),
                },
            )
        }
        WireMessage::ExecuteBrowserAction {
            request_id,
            session_id,
            action,
        } => {
            let (browser, store) = (Arc::clone(&runtime.browser), Arc::clone(&runtime.store));
            ctx.spawn_res(
                request_id,
                "execute_browser_action_failed",
                async move {
                    let mut extra_roots = Vec::new();
                    if let Ok(Some(owner)) = browser.get_session_owner(&session_id).await
                        && let Ok(Some(agent)) = store.get_agent(&owner)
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
                    browser
                        .execute_action_with_allowed_roots(&session_id, action, &extra_roots)
                        .await
                },
                move |o| WireMessage::BrowserActionResponse {
                    request_id,
                    session: Box::new(o.session),
                    elements: o.elements,
                    screenshot_base64: o.screenshot_base64,
                    text_excerpt: o.text_excerpt,
                    captcha_detected: o.captcha_detected,
                    picked_element: o.picked_element.map(Box::new),
                },
            )
        }
        WireMessage::StartBatchFanout(boxed) => {
            let r = *boxed;
            let workflows = Arc::clone(&runtime.workflows);
            ctx.spawn_res(
                r.request_id,
                "start_batch_fanout_failed",
                async move {
                    workflows
                        .start_batch_fanout(StartBatchFanoutSpec {
                            name: r.name,
                            cwd: r.cwd,
                            owner_agent_id: None,
                            csv_content: r.csv_content,
                            prompt_template: r.prompt_template,
                            provider: r.provider,
                            model: r.model,
                            mode: r.mode,
                            max_concurrency: r.max_concurrency,
                            isolated_worktree: r.isolated_worktree,
                        })
                        .await
                },
                move |run| WireMessage::WorkflowRunUpdated {
                    request_id: r.request_id,
                    run: Box::new(run),
                },
            )
        }
        WireMessage::StartBestOfN(boxed) => {
            let r = *boxed;
            let workflows = Arc::clone(&runtime.workflows);
            ctx.spawn_res(
                r.request_id,
                "start_best_of_n_failed",
                async move {
                    workflows
                        .start_best_of_n(StartBestOfNSpec {
                            name: r.name,
                            cwd: r.cwd,
                            owner_agent_id: None,
                            prompt: r.prompt,
                            candidates: r.candidates,
                            mode: r.mode,
                            verify_command: r.verify_command,
                        })
                        .await
                },
                move |run| WireMessage::WorkflowRunUpdated {
                    request_id: r.request_id,
                    run: Box::new(run),
                },
            )
        }
        WireMessage::UpsertEventTrigger(boxed) => {
            let r = *boxed;
            let triggers = Arc::clone(&runtime.triggers);
            let spec = UpsertTriggerRequest {
                trigger_id: r.trigger_id,
                name: r.name,
                source: r.source,
                event_filters: r.event_filters,
                prompt_template: r.prompt_template,
                target: r.target,
                secret: r.secret,
                keep_existing_secret: r.keep_existing_secret,
                github_poll: r.github_poll,
                github_token: r.github_token,
                keep_existing_token: r.keep_existing_token,
                enabled: r.enabled,
            };
            ctx.spawn_res(
                r.request_id,
                "upsert_event_trigger_failed",
                async move { triggers.upsert_trigger(spec).await },
                move |s| triggers_snap(r.request_id, s),
            )
        }
        WireMessage::GetArtifact {
            request_id,
            artifact_id,
            version,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            ctx.spawn_wire(async move {
                let id_err = artifact_id.clone();
                match run_blocking_rpc(move || orch.get_artifact(&artifact_id, version)).await {
                    Ok(Some(artifact)) => WireMessage::ArtifactContent {
                        request_id,
                        artifact: Box::new(artifact),
                    },
                    Ok(None) => rpc_err(
                        request_id,
                        "artifact_not_found",
                        format!("artifact `{id_err}` not found"),
                    ),
                    Err(e) => rpc_err(request_id, "get_artifact_failed", e),
                }
            })
        }
        WireMessage::UpsertArtifact(boxed) => {
            let r = *boxed;
            let orch = Arc::clone(&runtime.orchestrator);
            ctx.spawn_blocking_res(
                r.request_id,
                "upsert_artifact_failed",
                move || {
                    orch.upsert_artifact(orbit_store::UpsertArtifactInput {
                        artifact_id: r.artifact_id,
                        workspace_id: r.workspace_id,
                        agent_id: r.agent_id,
                        title: r.title,
                        kind: r.kind,
                        language: r.language,
                        mime_type: r.mime_type,
                        resource_uri: r.resource_uri,
                        mcp_server_name: None,
                        content: r.content,
                        summary_note: r.summary_note,
                    })
                },
                move |artifact| WireMessage::ArtifactUpdated {
                    request_id: Some(r.request_id),
                    artifact: Box::new(artifact),
                },
            )
        }
        WireMessage::ReadMcpResource {
            request_id,
            artifact_id,
            artifact_version,
            uri,
        } => {
            let uri_reply = uri.clone();
            spawn_bound_artifact_mcp(
                ctx,
                request_id,
                artifact_id,
                artifact_version,
                "read_mcp_resource_failed",
                move |home, owner, ws| async move {
                    crate::mcp_servers::read_mcp_resource(&home, &owner, &uri, ws.as_deref()).await
                },
                move |server_name, content| WireMessage::McpResourceResponse {
                    request_id,
                    server_name,
                    uri: uri_reply,
                    content: Box::new(content),
                },
            )
        }
        WireMessage::CallArtifactMcpTool {
            request_id,
            artifact_id,
            artifact_version,
            tool_name,
            arguments,
        } => {
            let (aid_reply, tool_reply) = (artifact_id.clone(), tool_name.clone());
            spawn_bound_artifact_mcp(
                ctx,
                request_id,
                artifact_id,
                artifact_version,
                "call_artifact_mcp_tool_failed",
                move |home, owner, ws| async move {
                    crate::mcp_servers::call_mcp_tool(
                        &home,
                        &owner,
                        &tool_name,
                        arguments,
                        ws.as_deref(),
                    )
                    .await
                },
                move |_, outcome| WireMessage::ArtifactMcpToolResponse {
                    request_id,
                    artifact_id: aid_reply,
                    tool_name: tool_reply,
                    outcome,
                },
            )
        }
        WireMessage::DeleteArtifact {
            request_id,
            artifact_id,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            ctx.spawn_wire(async move {
                let id_reply = artifact_id.clone();
                match run_blocking_rpc(move || orch.delete_artifact(&artifact_id)).await {
                    Ok(true) => WireMessage::ArtifactDeleted {
                        request_id: Some(request_id),
                        artifact_id: id_reply,
                    },
                    Ok(false) => rpc_err(
                        request_id,
                        "artifact_not_found",
                        format!("artifact `{id_reply}` not found"),
                    ),
                    Err(e) => rpc_err(request_id, "delete_artifact_failed", e),
                }
            })
        }
        WireMessage::ListPathRules { request_id, cwd } => {
            let (home, store) = (runtime.home_dir.clone(), Arc::clone(&runtime.store));
            ctx.spawn_wire(async move {
                match authorize_path_rules_cwd(&store, &cwd).await {
                    Ok(dir) => match run_blocking_ok(move || {
                        crate::rules::discover_path_rules(&home, dir.as_deref())
                    })
                    .await
                    {
                        Ok(snap) => rules_snap(request_id, cwd, snap),
                        Err(e) => rpc_err(request_id, "list_path_rules_failed", e),
                    },
                    Err(e) => rpc_err(request_id, "list_path_rules_denied", e),
                }
            })
        }
        WireMessage::UpsertPathRule(boxed) => {
            let r = *boxed;
            let (home, store) = (runtime.home_dir.clone(), Arc::clone(&runtime.store));
            let spec = crate::rules::UpsertRuleSpec {
                scope: r.scope,
                name: r.name,
                description: r.description,
                trigger_mode: r.trigger_mode,
                globs: r.globs,
                enabled: r.enabled,
                body: r.body,
                expected_etag: r.expected_etag,
            };
            ctx.spawn_wire(async move {
                match authorize_path_rules_cwd(&store, &r.cwd).await {
                    Ok(dir) => match run_blocking_rpc(move || {
                        crate::rules::upsert_path_rule(&home, dir.as_deref(), &spec)
                    })
                    .await
                    {
                        Ok(snap) => rules_snap(r.request_id, r.cwd, snap),
                        Err(e) => rpc_err(r.request_id, "upsert_path_rule_failed", e),
                    },
                    Err(e) => rpc_err(r.request_id, "upsert_path_rule_denied", e),
                }
            })
        }
        WireMessage::DeletePathRule {
            request_id,
            cwd,
            path,
        } => {
            let (home, store) = (runtime.home_dir.clone(), Arc::clone(&runtime.store));
            ctx.spawn_wire(async move {
                match authorize_path_rules_cwd(&store, &cwd).await {
                    Ok(dir) => match run_blocking_rpc(move || {
                        crate::rules::delete_path_rule(&home, dir.as_deref(), &path)
                    })
                    .await
                    {
                        Ok(snap) => rules_snap(request_id, cwd, snap),
                        Err(e) => rpc_err(request_id, "delete_path_rule_failed", e),
                    },
                    Err(e) => rpc_err(request_id, "delete_path_rule_denied", e),
                }
            })
        }
        WireMessage::MatchPathRules {
            request_id,
            cwd,
            active_paths,
            manual_rule_names,
        } => {
            let (home, store) = (runtime.home_dir.clone(), Arc::clone(&runtime.store));
            ctx.spawn_wire(async move {
                match authorize_path_rules_cwd(&store, &cwd).await {
                    Ok(dir) => match run_blocking_ok(move || {
                        crate::rules::match_rules_for_workspace(
                            &home,
                            dir.as_deref(),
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
                }
            })
        }
        WireMessage::SetProjectHooksTrust {
            request_id,
            cwd,
            trusted,
        } => {
            let (store, hooks) = (Arc::clone(&runtime.store), Arc::clone(&runtime.hooks));
            ctx.spawn_wire(async move {
                let auth_res = match authorize_optional_hooks_cwd(&store, Some(cwd)).await {
                    Ok(Some(dir)) => Ok(dir),
                    Ok(None) => Err(
                        "A valid workspace directory is required to update project hook trust"
                            .to_string(),
                    ),
                    Err(e) => Err(e),
                };
                match auth_res {
                    Ok(dir) => match hooks.set_project_trust(&dir, trusted).await {
                        Ok(snap) => hooks_snap(request_id, snap),
                        Err(e) => rpc_err(request_id, "set_project_hooks_trust_failed", e),
                    },
                    Err(e) => rpc_err(request_id, "set_project_hooks_trust_denied", e),
                }
            })
        }
        WireMessage::ListSchedules {
            request_id,
            include_completed,
        } => {
            match run_blocking_store(&runtime.store, move |s| s.list_schedules(include_completed))
                .await
            {
                Ok(mut schedules) => {
                    if auth.is_mesh_token() || session_scope.is_some() {
                        schedules
                            .retain(|s| is_schedule_visible_to_session(auth, session_scope, s));
                    }
                    Some(WireMessage::SchedulesSnapshot {
                        request_id,
                        schedules,
                    })
                }
                Err(e) => Some(rpc_err(request_id, "store_error", e)),
            }
        }
        WireMessage::CreateSchedule(boxed) => {
            let r = *boxed;
            if let Some(ref cid) = r.created_by_agent
                && let Err(err) = ensure_local_agent_visible(
                    runtime,
                    auth,
                    session_scope,
                    r.request_id,
                    cid,
                    "creator agent",
                )
                .await
            {
                return Ok(Some(err));
            }
            let effective_mesh_scope =
                match crate::manager::attenuate_mesh_scope(session_scope, r.mesh_scope.as_ref()) {
                    Ok(s) => s,
                    Err(e) => return Ok(Some(rpc_err(r.request_id, "mesh_scope_forbidden", e))),
                };
            let sched_eng = Arc::clone(&runtime.scheduler);
            rpc_blocking_map(
                r.request_id,
                "create_schedule_failed",
                move || {
                    sched_eng.create_schedule_scoped(
                        r.name,
                        &r.cron_expr,
                        r.timezone,
                        r.prompt,
                        r.target,
                        r.max_runs,
                        r.expires_at,
                        r.created_by_agent,
                        effective_mesh_scope,
                    )
                },
                |schedule| WireMessage::ScheduleCreated {
                    request_id: r.request_id,
                    schedule: Box::new(schedule),
                },
            )
            .await
        }
        WireMessage::UpdateSchedule(boxed) => {
            let r = *boxed;
            let sched_eng = Arc::clone(&runtime.scheduler);
            rpc_blocking_ack(r.request_id, "update_schedule_failed", move || {
                sched_eng.update_schedule(
                    &r.schedule_id,
                    r.name,
                    r.cron_expr.as_deref(),
                    r.timezone.as_deref(),
                    r.prompt,
                    r.max_runs,
                    r.expires_at,
                    r.archive_on_finish,
                )
            })
            .await
        }
        WireMessage::ListConnectedHosts {
            request_id,
            mesh_id,
        } => {
            let effective_req = match resolve_scoped_mesh_id(
                session_scope,
                request_id,
                mesh_id.as_deref(),
                "list connected hosts for mesh",
            ) {
                Ok(v) => v,
                Err(err) => return Ok(Some(err)),
            };
            match runtime
                .connected_hosts
                .resolve_effective_mesh_id(effective_req.as_deref())
            {
                Ok(eff_mesh) => Some(WireMessage::ConnectedHostsSnapshot {
                    request_id,
                    hosts: runtime
                        .connected_hosts
                        .list_summaries_for_mesh(&eff_mesh)
                        .await,
                }),
                Err(e) => Some(rpc_err(request_id, "mesh_id_required", e)),
            }
        }
        other => return Err(Box::new(other)),
    };
    Ok(reply)
}
