//! Schedules, workflows, timers, monitors, triggers, goals, artifacts, MCP, ACP, skills,
//! hooks, guardian, permission rules, IM channels, push, personal router, browser sessions,
//! WASM plugins, usage insights, task routing, account slots, QA, and voice control commands.

use std::sync::Arc;

use orbit_client_core::app_core::{
    CliHarnessInstallStartedView, GuardianConfigSnapshotView, HostCapabilitiesSnapshotView,
    ImChannelTestResultView, ImChannelsSnapshotView, ImportManagedSkillRequest,
    LifecycleHooksSnapshotView, ManagedSkillContentView, PushDevicesSnapshotView,
    PushTestResultView, UpdatePushPreferencesRequest, UpsertImChannelRequest,
    UpsertManagedSkillRequest,
};
use orbit_client_core::contract::{
    AccountSlotCreatedView, AccountSlotsSnapshotView, AcpRegistryRefreshView,
    BrowserActionResponseView, BrowserSessionsSnapshotView, CancelWorkflowRunRequest,
    ControlGoalRunRequest, ConversationAccountSwitchedView, CreateBrowserSessionRequest,
    EventTriggersSnapshotView, ExecuteBrowserActionRequest, RemotePreviewTunnelView,
    SelectBestOfNWinnerRequest, StartBatchFanoutRequest, StartBestOfNRequest,
    StartDagWorkflowRequest, StartGoalRunRequest, StartMonitorWatchRequest,
    StopMonitorWatchRequest, TaskRoutingPolicySnapshotView, UpdateGoalRunRequest,
    UpsertEventTriggerRequest, UpsertExternalMcpServerRequest,
};
use orbit_client_core::personal_agent::PersonalAgentBriefingView;
use orbit_protocol::{
    AccountFailoverPolicy, AccountIsolationKind, AccountLoginSession, AccountSwitchMigrationScope,
    AccountSwitchTiming, AcpAgentAvailability, AcpAgentSpec, AcpProbeResult, ArtifactDetail,
    ArtifactSummary, BestOfNCandidateSpec, BrowserActionRequest, BrowserPolicyConfig,
    BrowserSessionSummary, CliHarnessStatus, CliHarnessUpdateReport, ConditionalTimerRecord,
    ConversationFailoverState, DagStepSpec, EventTriggerDelivery, ExternalMcpServerRecord,
    FailoverReconcileAction, GoalControlAction, GoalRunRecord, GuardianPolicyConfig,
    HermesBridgeBundle, HookExecutionRecord, HookScope, InstalledPluginView, LifecycleHookRule,
    ManagedSkillRecord, McpProbeResult, McpResourceContent, McpToolCallOutcome, MonitorKind,
    MonitorWatchRecord, OrbitPluginUiSlot, OrbitPluginUiSpec, OrchestrationConfig,
    PermissionRuleRecord, PersonalAgentActivityEntry, PersonalRouterConfig, PrimaryRouterSelection,
    ProviderKind, ProviderModelCatalog, RouterHostCapabilities, RouterStatusSnapshot,
    ScheduleRunRecord, ScheduleTarget, SessionMode, SkillWriteScope, TaskRoutingPolicy,
    TimerCondition, UpsertPermissionRuleInput, UsageInsightsSnapshot, VoiceApprovalSafety,
    VoiceConfig, VoiceConfigState, VoiceSpeechResult, VoiceTranscriptionResult, WorkflowRunRecord,
};
use tauri::{AppHandle, State};

use crate::commands::{core_async, core_blocking, core_blocking_try, core_passthrough};
use crate::{DesktopAppState, notifications};

fn format_voice_rpc_error(err: orbit_client_core::VoiceRpcError) -> String {
    serde_json::to_string(&err).unwrap_or_else(|_| err.to_string())
}

macro_rules! voice_async {
    (
        $(
            $name:ident ( $($arg:ident : $ty:ty),* $(,)? ) -> $ret:ty => |$core:ident| $body:expr;
        )*
    ) => {
        $(
            #[allow(clippy::too_many_arguments)]
            #[tauri::command]
            pub async fn $name(
                state: ::tauri::State<'_, crate::DesktopAppState>,
                $($arg: $ty),*
            ) -> Result<$ret, String> {
                let $core = &state.core;
                $body.await.map_err(format_voice_rpc_error)
            }
        )*
    };
}

core_passthrough! {
    refresh_acp_agents(host_id: String) => |c| c.refresh_acp_agents(&host_id);
    create_schedule(
        host_id: String,
        name: String,
        cron_expr: String,
        timezone: Option<String>,
        prompt: String,
        target: ScheduleTarget,
        max_runs: Option<u32>
    ) => |c| c.create_schedule(&host_id, name, cron_expr, timezone, prompt, target, max_runs);
    update_schedule(
        host_id: String,
        schedule_id: String,
        name: Option<String>,
        cron_expr: Option<String>,
        timezone: Option<String>,
        prompt: Option<String>,
        max_runs: Option<u32>,
        archive_on_finish: Option<bool>
    ) => |c| c.update_schedule(&host_id, &schedule_id, name, cron_expr, timezone, prompt, max_runs, archive_on_finish);
    pause_schedule(host_id: String, schedule_id: String) => |c| c.pause_schedule(&host_id, &schedule_id);
    resume_schedule(host_id: String, schedule_id: String) => |c| c.resume_schedule(&host_id, &schedule_id);
    run_schedule_once(host_id: String, schedule_id: String) => |c| c.run_schedule_once(&host_id, &schedule_id);
    delete_schedule(host_id: String, schedule_id: String) => |c| c.delete_schedule(&host_id, &schedule_id);
    fetch_schedule_runs(host_id: String, schedule_id: String, limit: Option<u32>)
        => |c| c.fetch_schedule_runs(&host_id, &schedule_id, limit);
    update_orchestration_config(host_id: String, config: OrchestrationConfig)
        => |c| c.update_orchestration_config(&host_id, config);
    sync_orchestration_skills(host_id: String, skill_ids: Vec<String>)
        => |c| c.sync_orchestration_skills(&host_id, skill_ids);
}

core_blocking! {
    get_schedule_runs(host_id: String, schedule_id: String) -> Vec<ScheduleRunRecord>
        => |c| c.schedule_runs(&host_id, &schedule_id);
    set_account_default_mode(mode: SessionMode, updated_at_ms: Option<i64>) -> ()
        => |c| c.set_account_default_mode(mode, updated_at_ms.unwrap_or(0));
    get_primary_router_selection() -> Option<PrimaryRouterSelection>
        => |c| c.get_primary_router_selection();
    get_personal_agent_briefing(primary_router_host_id: Option<String>) -> PersonalAgentBriefingView
        => |c| c.personal_agent_briefing(primary_router_host_id);
}

core_blocking_try! {
    set_primary_router_selection(selection: Option<PrimaryRouterSelection>) -> Option<PrimaryRouterSelection>
        => |c| c.set_primary_router_selection(selection);
    close_remote_preview_tunnel(host_id: String, target_port: u16, proxy_host: Option<String>) -> bool
        => |c| c.close_remote_preview_tunnel(&host_id, target_port, proxy_host);
}

core_async! {
    // --- Artifacts & SEP-1865 MCP Apps ---
    list_artifacts(host_id: String, workspace_id: Option<String>, agent_id: Option<String>) -> Vec<ArtifactSummary>
        => |c| c.list_artifacts_async(&host_id, workspace_id, agent_id);
    get_artifact(host_id: String, artifact_id: String, version: Option<u32>) -> ArtifactDetail
        => |c| c.get_artifact_async(&host_id, &artifact_id, version);
    delete_artifact(host_id: String, artifact_id: String) -> String
        => |c| c.delete_artifact_async(&host_id, &artifact_id);
    read_mcp_resource(host_id: String, artifact_id: String, artifact_version: Option<u32>, uri: String) -> McpResourceContent
        => |c| c.read_mcp_resource_async(&host_id, &artifact_id, artifact_version, &uri);
    call_artifact_mcp_tool(
        host_id: String,
        artifact_id: String,
        artifact_version: Option<u32>,
        tool_name: String,
        arguments: serde_json::Value
    ) -> McpToolCallOutcome => |c| c.call_artifact_mcp_tool_async(&host_id, &artifact_id, artifact_version, &tool_name, arguments);

    // --- ACP Agents ---
    upsert_custom_acp_agent(host_id: String, spec: AcpAgentSpec) -> Vec<AcpAgentAvailability>
        => |c| c.upsert_custom_acp_agent_async(&host_id, spec);
    delete_custom_acp_agent(host_id: String, agent_id: String) -> Vec<AcpAgentAvailability>
        => |c| c.delete_custom_acp_agent_async(&host_id, &agent_id);
    test_acp_agent(host_id: String, agent_id: String, cwd: Option<String>) -> AcpProbeResult
        => |c| c.test_acp_agent_async(&host_id, &agent_id, cwd);
    refresh_acp_registry(host_id: String, registry_url: Option<String>) -> AcpRegistryRefreshView
        => |c| c.refresh_acp_registry_async(&host_id, registry_url);

    // --- External MCP Servers ---
    list_external_mcp_servers(host_id: String, cwd: Option<String>) -> Vec<ExternalMcpServerRecord>
        => |c| c.list_external_mcp_servers_async(&host_id, cwd);
    upsert_external_mcp_server(request: UpsertExternalMcpServerRequest) -> Vec<ExternalMcpServerRecord>
        => |c| c.upsert_external_mcp_server_async(request);
    toggle_external_mcp_server(host_id: String, server_id: String, enabled: bool, cwd: Option<String>) -> Vec<ExternalMcpServerRecord>
        => |c| c.toggle_external_mcp_server_async(&host_id, &server_id, enabled, cwd);
    delete_external_mcp_server(host_id: String, server_id: String, cwd: Option<String>) -> Vec<ExternalMcpServerRecord>
        => |c| c.delete_external_mcp_server_async(&host_id, &server_id, cwd);
    probe_external_mcp_server(host_id: String, server_id: String, cwd: Option<String>) -> McpProbeResult
        => |c| c.probe_external_mcp_server_async(&host_id, &server_id, cwd);

    // --- Managed Skills ---
    list_managed_skills(host_id: String, cwd: Option<String>) -> Vec<ManagedSkillRecord>
        => |c| c.list_managed_skills_async(&host_id, cwd);
    read_managed_skill(host_id: String, skill_id: String, cwd: Option<String>) -> ManagedSkillContentView
        => |c| c.read_managed_skill_async(&host_id, &skill_id, cwd);
    upsert_managed_skill(
        host_id: String,
        scope: SkillWriteScope,
        cwd: Option<String>,
        slug: String,
        name: String,
        description: String,
        content: String,
        enabled: bool,
        expected_etag: Option<String>,
        create_only: Option<bool>
    ) -> Vec<ManagedSkillRecord> => |c| c.upsert_managed_skill_async(UpsertManagedSkillRequest {
        host_id,
        scope,
        cwd,
        slug,
        name,
        description,
        content,
        enabled,
        expected_etag,
        create_only: create_only.unwrap_or(false),
    });
    toggle_managed_skill(host_id: String, skill_id: String, enabled: bool, cwd: Option<String>) -> Vec<ManagedSkillRecord>
        => |c| c.toggle_managed_skill_async(&host_id, &skill_id, enabled, cwd);
    delete_managed_skill(host_id: String, skill_id: String, cwd: Option<String>) -> Vec<ManagedSkillRecord>
        => |c| c.delete_managed_skill_async(&host_id, &skill_id, cwd);
    import_managed_skill(
        host_id: String,
        scope: SkillWriteScope,
        cwd: Option<String>,
        source_markdown_or_path: String,
        slug_override: Option<String>,
        expected_etag: Option<String>,
        create_only: Option<bool>
    ) -> Vec<ManagedSkillRecord> => |c| c.import_managed_skill_async(ImportManagedSkillRequest {
        host_id,
        scope,
        cwd,
        source_markdown_or_path,
        slug_override,
        expected_etag,
        create_only: create_only.unwrap_or(false),
    });

    // --- Conditional Timers ---
    create_conditional_timer(
        host_id: String,
        agent_id: String,
        duration_seconds: u64,
        prompt: String,
        condition: TimerCondition
    ) -> ConditionalTimerRecord => |c| c.create_conditional_timer_on_host(&host_id, &agent_id, duration_seconds, prompt, condition);
    list_conditional_timers(host_id: String, agent_id: Option<String>, include_resolved: Option<bool>) -> Vec<ConditionalTimerRecord>
        => |c| c.list_conditional_timers_on_host(&host_id, agent_id, include_resolved.unwrap_or(true));
    cancel_conditional_timer(host_id: String, timer_id: String) -> ConditionalTimerRecord
        => |c| c.cancel_conditional_timer_on_host(&host_id, &timer_id);
    fire_conditional_timer_now(host_id: String, timer_id: String) -> ConditionalTimerRecord
        => |c| c.fire_conditional_timer_now_on_host(&host_id, &timer_id);

    // --- Usage Insights, Task Routing & Account Slots ---
    get_usage_insights(host_id: String, days: Option<u32>) -> UsageInsightsSnapshot
        => |c| c.get_usage_insights_on_host(&host_id, days.unwrap_or(7));
    get_task_routing_policy(host_id: String) -> TaskRoutingPolicySnapshotView
        => |c| c.get_task_routing_policy_on_host(&host_id);
    update_task_routing_policy(host_id: String, policy: TaskRoutingPolicy) -> TaskRoutingPolicySnapshotView
        => |c| c.update_task_routing_policy_on_host(&host_id, policy);
    refresh_recommended_task_routing(
        host_id: String,
        source_url: Option<String>,
        reset_custom_overrides: Option<bool>
    ) -> TaskRoutingPolicySnapshotView
        => |c| c.refresh_recommended_task_routing_on_host(
            &host_id,
            source_url,
            reset_custom_overrides.unwrap_or(false),
        );
    list_cli_harnesses(host_id: String, include_acp: Option<bool>) -> Vec<CliHarnessStatus>
        => |c| c.list_cli_harnesses_on_host(&host_id, include_acp.unwrap_or(false));
    update_cli_harnesses(
        host_id: String,
        harness_ids: Option<Vec<String>>,
        include_acp: Option<bool>,
        refresh_models: Option<bool>
    ) -> CliHarnessUpdateReport
        => |c| c.update_cli_harnesses_on_host(
            &host_id,
            harness_ids.unwrap_or_default(),
            include_acp.unwrap_or(false),
            refresh_models.unwrap_or(true),
        );
    refresh_host_capabilities(host_id: String, force: Option<bool>) -> HostCapabilitiesSnapshotView
        => |c| c.refresh_host_capabilities_on_host(&host_id, force.unwrap_or(false));
    install_cli_harness(
        host_id: String,
        harness_id: String,
        expose_in_local_bin: Option<bool>
    ) -> CliHarnessInstallStartedView
        => |c| c.install_cli_harness_on_host(
            &host_id,
            harness_id,
            expose_in_local_bin.unwrap_or(true),
        );
    cancel_cli_harness_install(host_id: String, job_id: String) -> ()
        => |c| c.cancel_cli_harness_install_on_host(&host_id, job_id);
    uninstall_cli_harness(host_id: String, harness_id: String) -> bool
        => |c| c.uninstall_cli_harness_on_host(&host_id, harness_id);
    refresh_provider_models_now(host_id: String, force_refresh: Option<bool>) -> Vec<ProviderModelCatalog>
        => |c| c.refresh_provider_models_now_on_host(&host_id, force_refresh.unwrap_or(true));
    list_account_slots(host_id: String) -> AccountSlotsSnapshotView
        => |c| c.list_account_slots_on_host(&host_id);
    create_account_slot(
        host_id: String,
        provider: ProviderKind,
        label: String,
        isolation_kind: Option<AccountIsolationKind>
    ) -> AccountSlotCreatedView => |c| c.create_account_slot_on_host(&host_id, provider, &label, isolation_kind);
    delete_account_slot(host_id: String, provider: ProviderKind, slot_id: String) -> AccountSlotsSnapshotView
        => |c| c.delete_account_slot_on_host(&host_id, provider, &slot_id);
    set_default_account_slot(
        host_id: String,
        provider: ProviderKind,
        slot_id: String,
        migration_scope: Option<AccountSwitchMigrationScope>
    ) -> AccountSlotsSnapshotView
        => |c| c.set_default_account_slot_with_scope_on_host(&host_id, provider, &slot_id, migration_scope);
    rename_account_slot(
        host_id: String,
        provider: ProviderKind,
        slot_id: String,
        label: String
    ) -> AccountSlotsSnapshotView
        => |c| c.rename_account_slot_on_host(&host_id, provider, &slot_id, &label);
    set_account_failover_policy(host_id: String, policy: AccountFailoverPolicy) -> AccountSlotsSnapshotView
        => |c| c.set_account_failover_policy_on_host(&host_id, policy);
    switch_conversation_account(
        host_id: String,
        agent_id: String,
        target_slot_id: Option<String>,
        resume_partial_turn: Option<bool>,
        timing: Option<AccountSwitchTiming>
    ) -> ConversationAccountSwitchedView => |c| c.switch_conversation_account_with_timing_on_host(
        &host_id,
        &agent_id,
        target_slot_id,
        resume_partial_turn.unwrap_or(false),
        timing,
    );
    reconcile_conversation_failover(
        host_id: String,
        agent_id: String,
        action: FailoverReconcileAction
    ) -> ConversationFailoverState => |c| c.reconcile_conversation_failover_on_host(&host_id, &agent_id, action);
    start_account_slot_login(
        host_id: String,
        provider: ProviderKind,
        slot_id: Option<String>,
        label: Option<String>,
        isolation_kind: Option<AccountIsolationKind>,
        remote_mode: Option<bool>
    ) -> AccountLoginSession => |c| c.start_account_slot_login_on_host(
        &host_id,
        provider,
        slot_id,
        label,
        isolation_kind,
        remote_mode.unwrap_or(false),
    );
    submit_account_slot_login_code(
        host_id: String,
        session_id: String,
        code: String
    ) -> AccountLoginSession => |c| c.submit_account_slot_login_code_on_host(&host_id, &session_id, &code);
    cancel_account_slot_login(
        host_id: String,
        session_id: String
    ) -> AccountLoginSession => |c| c.cancel_account_slot_login_on_host(&host_id, &session_id);

    // --- Lifecycle Hooks ---
    list_lifecycle_hooks(host_id: String, cwd: Option<String>) -> LifecycleHooksSnapshotView
        => |c| c.list_lifecycle_hooks_on_host(&host_id, cwd);
    upsert_lifecycle_hook(host_id: String, cwd: Option<String>, hook: LifecycleHookRule) -> LifecycleHooksSnapshotView
        => |c| c.upsert_lifecycle_hook_on_host(&host_id, cwd, hook);
    delete_lifecycle_hook(host_id: String, cwd: Option<String>, hook_id: String, scope: HookScope) -> LifecycleHooksSnapshotView
        => |c| c.delete_lifecycle_hook_on_host(&host_id, cwd, hook_id, scope);
    set_project_hooks_trust(host_id: String, cwd: String, trusted: bool) -> LifecycleHooksSnapshotView
        => |c| c.set_project_hooks_trust_on_host(&host_id, cwd, trusted);
    test_lifecycle_hook(host_id: String, cwd: Option<String>, hook_id: String, sample_payload: serde_json::Value) -> HookExecutionRecord
        => |c| c.test_lifecycle_hook_on_host(&host_id, cwd, hook_id, sample_payload);

    // --- Event Triggers ---
    list_event_triggers(host_id: String) -> EventTriggersSnapshotView
        => |c| c.list_event_triggers_on_host(&host_id);
    upsert_event_trigger(req: UpsertEventTriggerRequest) -> EventTriggersSnapshotView
        => |c| c.upsert_event_trigger_on_host(req);
    delete_event_trigger(host_id: String, trigger_id: String) -> EventTriggersSnapshotView
        => |c| c.delete_event_trigger_on_host(&host_id, trigger_id);
    test_event_trigger(
        host_id: String,
        trigger_id: String,
        sample_event_type: String,
        sample_payload: serde_json::Value
    ) -> EventTriggerDelivery => |c| c.test_event_trigger_on_host(&host_id, trigger_id, sample_event_type, sample_payload);

    // --- Guardian & Permission Rules ---
    get_guardian_config(host_id: String) -> GuardianConfigSnapshotView
        => |c| c.get_guardian_config_on_host(&host_id);
    update_guardian_config(host_id: String, config: GuardianPolicyConfig) -> GuardianConfigSnapshotView
        => |c| c.update_guardian_config_on_host(&host_id, config);
    list_permission_rules(host_id: String, project_cwd: Option<String>) -> Vec<PermissionRuleRecord>
        => |c| c.list_permission_rules_on_host(&host_id, project_cwd);
    upsert_permission_rule(host_id: String, rule: UpsertPermissionRuleInput) -> PermissionRuleRecord
        => |c| c.upsert_permission_rule_on_host(&host_id, rule);
    delete_permission_rule(host_id: String, rule_id: String) -> bool
        => |c| c.delete_permission_rule_on_host(&host_id, rule_id);

    // --- IM Channels ---
    list_im_channels(host_id: String) -> ImChannelsSnapshotView
        => |c| c.list_im_channels_on_host(&host_id);
    upsert_im_channel(host_id: String, request: UpsertImChannelRequest) -> ImChannelsSnapshotView
        => |c| c.upsert_im_channel_on_host(&host_id, request);
    delete_im_channel(host_id: String, channel_id: String) -> ImChannelsSnapshotView
        => |c| c.delete_im_channel_on_host(&host_id, channel_id);
    test_im_channel(host_id: String, channel_id: String, target_chat_id: String, message: String) -> ImChannelTestResultView
        => |c| c.test_im_channel_on_host(&host_id, channel_id, target_chat_id, message);

    // --- Personal Agent Router & Activity ---
    get_personal_router_status(host_id: String) -> RouterStatusSnapshot
        => |c| c.get_personal_router_status_on_host(&host_id);
    configure_personal_router(
        host_id: String,
        config: PersonalRouterConfig,
        external_webhook_secret: Option<String>,
        activate: bool
    ) -> RouterStatusSnapshot => |c| c.configure_personal_router_on_host(&host_id, config, external_webhook_secret, activate);
    discover_fleet_router_hosts() -> Vec<RouterHostCapabilities>
        => |c| c.discover_fleet_router_hosts();
    export_hermes_bridge_config(host_id: String) -> HermesBridgeBundle
        => |c| c.export_hermes_bridge_config_on_host(&host_id);
    list_personal_agent_activity(host_id: String, limit: Option<u32>, since_ms: Option<i64>) -> Vec<PersonalAgentActivityEntry>
        => |c| c.list_personal_agent_activity(&host_id, limit.unwrap_or(50), since_ms);

    // --- Push Devices ---
    list_push_devices(host_id: String) -> PushDevicesSnapshotView
        => |c| c.list_push_devices_on_host(&host_id);
    unregister_push_device(host_id: String, device_id: String) -> PushDevicesSnapshotView
        => |c| c.unregister_push_device_on_host(&host_id, device_id);
    update_push_preferences(host_id: String, request: UpdatePushPreferencesRequest) -> PushDevicesSnapshotView
        => |c| c.update_push_preferences_on_host(&host_id, request);
    test_push_notification(host_id: String, device_id: Option<String>) -> PushTestResultView
        => |c| c.test_push_notification_on_host(&host_id, device_id);

    // --- Goals & Monitor Watches ---
    start_goal_run(
        host_id: String,
        agent_id: String,
        objective: String,
        criteria: Option<Vec<String>>,
        verify_command: Option<String>,
        max_iterations: Option<u32>,
        max_duration_secs: Option<u64>,
        replace_existing: Option<bool>,
        dispatch_initial_prompt: Option<bool>
    ) -> GoalRunRecord => |c| c.start_goal_run_on_host(StartGoalRunRequest {
        host_id,
        agent_id,
        objective,
        criteria: criteria.unwrap_or_default(),
        verify_command,
        max_iterations,
        max_duration_secs,
        replace_existing: replace_existing.unwrap_or(false),
        dispatch_initial_prompt,
    });
    list_goal_runs(host_id: String, agent_id: Option<String>) -> Vec<GoalRunRecord>
        => |c| c.list_goal_runs_on_host(&host_id, agent_id);
    control_goal_run(host_id: String, goal_id: String, action: GoalControlAction) -> GoalRunRecord
        => |c| c.control_goal_run_on_host(ControlGoalRunRequest { host_id, goal_id, action });
    update_goal_run(
        host_id: String,
        goal_id: String,
        objective: Option<String>,
        criteria: Option<Vec<String>>,
        verify_command: Option<Option<String>>,
        max_iterations: Option<u32>,
        max_duration_secs: Option<u64>
    ) -> GoalRunRecord => |c| c.update_goal_run_on_host(UpdateGoalRunRequest {
        host_id,
        goal_id,
        objective,
        criteria,
        verify_command,
        max_iterations,
        max_duration_secs,
    });
    start_monitor_watch(
        host_id: String,
        agent_id: String,
        name: String,
        kind: MonitorKind,
        expires_in_secs: Option<u64>
    ) -> MonitorWatchRecord => |c| c.start_monitor_watch_on_host(StartMonitorWatchRequest {
        host_id,
        agent_id,
        name,
        kind,
        expires_in_secs,
    });
    list_monitor_watches(host_id: String, agent_id: Option<String>) -> Vec<MonitorWatchRecord>
        => |c| c.list_monitor_watches_on_host(&host_id, agent_id);
    stop_monitor_watch(host_id: String, monitor_id: String) -> MonitorWatchRecord
        => |c| c.stop_monitor_watch_on_host(StopMonitorWatchRequest { host_id, monitor_id });

    // --- Browser Sessions & Remote Preview Tunnels ---
    list_browser_sessions(host_id: String) -> BrowserSessionsSnapshotView
        => |c| c.list_browser_sessions_on_host(&host_id);
    create_browser_session(
        host_id: String,
        agent_id: Option<String>,
        initial_url: Option<String>,
        headless: Option<bool>,
        viewport_width: Option<u32>,
        viewport_height: Option<u32>,
        workspace_root: Option<String>
    ) -> BrowserSessionSummary => |c| c.create_browser_session_on_host(CreateBrowserSessionRequest {
        host_id,
        agent_id,
        initial_url,
        headless,
        viewport_width,
        viewport_height,
        workspace_root,
    });
    execute_browser_action(
        host_id: String,
        session_id: String,
        action: BrowserActionRequest
    ) -> BrowserActionResponseView => |c| c.execute_browser_action_on_host(ExecuteBrowserActionRequest {
        host_id,
        session_id,
        action,
    });
    close_browser_session(host_id: String, session_id: String) -> BrowserSessionsSnapshotView
        => |c| c.close_browser_session_on_host(&host_id, &session_id);
    update_browser_policy(host_id: String, policy: BrowserPolicyConfig) -> BrowserSessionsSnapshotView
        => |c| c.update_browser_policy_on_host(&host_id, policy);
    open_remote_preview_tunnel(host_id: String, target_port: u16, proxy_host: Option<String>) -> RemotePreviewTunnelView
        => |c| c.open_remote_preview_tunnel(&host_id, target_port, proxy_host);

    // --- Batch Fanout, DAG & Best-of-N Workflows ---
    start_batch_fanout(
        host_id: String,
        name: String,
        cwd: String,
        csv_content: String,
        prompt_template: String,
        provider: ProviderKind,
        model: Option<String>,
        mode: SessionMode,
        max_concurrency: Option<u32>,
        isolated_worktree: Option<bool>
    ) -> WorkflowRunRecord => |c| c.start_batch_fanout_on_host(StartBatchFanoutRequest {
        host_id,
        name,
        cwd,
        csv_content,
        prompt_template,
        provider,
        model,
        mode,
        max_concurrency,
        isolated_worktree: isolated_worktree.unwrap_or(false),
    });
    start_dag_workflow(
        host_id: String,
        name: String,
        cwd: String,
        steps: Vec<DagStepSpec>,
        default_provider: ProviderKind,
        default_mode: SessionMode,
        max_concurrency: Option<u32>
    ) -> WorkflowRunRecord => |c| c.start_dag_workflow_on_host(StartDagWorkflowRequest {
        host_id,
        name,
        cwd,
        steps,
        default_provider,
        default_mode,
        max_concurrency,
    });
    start_best_of_n(
        host_id: String,
        name: String,
        cwd: String,
        prompt: String,
        candidates: Vec<BestOfNCandidateSpec>,
        mode: SessionMode,
        verify_command: Option<String>
    ) -> WorkflowRunRecord => |c| c.start_best_of_n_on_host(StartBestOfNRequest {
        host_id,
        name,
        cwd,
        prompt,
        candidates,
        mode,
        verify_command,
    });
    list_workflow_runs(host_id: String, include_completed: Option<bool>) -> Vec<WorkflowRunRecord>
        => |c| c.list_workflow_runs_on_host(&host_id, include_completed.unwrap_or(true));
    cancel_workflow_run(host_id: String, run_id: String) -> WorkflowRunRecord
        => |c| c.cancel_workflow_run_on_host(CancelWorkflowRunRequest { host_id, run_id });
    select_best_of_n_winner(
        host_id: String,
        run_id: String,
        winner_step_id: String,
        apply_to_workspace: Option<bool>
    ) -> WorkflowRunRecord => |c| c.select_best_of_n_winner_on_host(SelectBestOfNWinnerRequest {
        host_id,
        run_id,
        winner_step_id,
        apply_to_workspace: apply_to_workspace.unwrap_or(true),
    });

    // --- M5 WASM Plugins ---
    list_plugins(host_id: String) -> Vec<InstalledPluginView> => |c| c.list_plugins(&host_id);
    install_plugin(host_id: String, source_path: String, enable: Option<bool>) -> InstalledPluginView
        => |c| c.install_plugin(&host_id, &source_path, enable.unwrap_or(false));
    set_plugin_enabled(host_id: String, plugin_id: String, enabled: bool) -> ()
        => |c| c.set_plugin_enabled(&host_id, &plugin_id, enabled);
    uninstall_plugin(host_id: String, plugin_id: String) -> ()
        => |c| c.uninstall_plugin(&host_id, &plugin_id);
    invoke_plugin_op(
        host_id: String,
        plugin_id: String,
        op: String,
        args_json: Option<serde_json::Value>,
        cwd: Option<String>
    ) -> serde_json::Value => |c| c.invoke_plugin_op(
        &host_id,
        &plugin_id,
        &op,
        args_json.unwrap_or_else(|| serde_json::json!({})),
        cwd,
    );
    render_plugin_ui(
        host_id: String,
        plugin_id: String,
        slot: OrbitPluginUiSlot,
        cwd: Option<String>,
        action_id: Option<String>,
        payload: Option<serde_json::Value>
    ) -> OrbitPluginUiSpec => |c| c.render_plugin_ui(&host_id, &plugin_id, slot, cwd, action_id, payload);
}

// --- M6 Voice Control Plane ---
voice_async! {
    get_voice_config(host_id: String) -> VoiceConfigState => |c| c.get_voice_config(&host_id);
    update_voice_config(host_id: String, config: VoiceConfig) -> VoiceConfigState
        => |c| c.update_voice_config(&host_id, config);
    transcribe_voice_audio(
        host_id: String,
        pcm16_le_base64: String,
        sample_rate_hz: u32,
        language: Option<String>,
        agent_id: Option<String>
    ) -> VoiceTranscriptionResult => |c| c.transcribe_voice_audio(&host_id, pcm16_le_base64, sample_rate_hz, language, agent_id);
    parse_voice_transcript(
        host_id: String,
        text: String,
        language: Option<String>,
        agent_id: Option<String>
    ) -> VoiceTranscriptionResult => |c| c.parse_voice_transcript(&host_id, text, language, agent_id);
    approve_voice_permission(
        host_id: String,
        agent_id: String,
        permission_request_id: String,
        confirmed: bool
    ) -> VoiceApprovalSafety => |c| c.approve_voice_permission(&host_id, agent_id, permission_request_id, confirmed);
    synthesize_voice_speech(
        host_id: String,
        text: String,
        language: Option<String>,
        voice_id: Option<String>
    ) -> VoiceSpeechResult => |c| c.synthesize_voice_speech(&host_id, text, language, voice_id);
}

#[tauri::command]
pub async fn send_native_approval_notification(
    app: AppHandle,
    state: State<'_, DesktopAppState>,
    req: notifications::NativeApprovalNotificationRequest,
) -> Result<notifications::NativeNotificationDispatchResult, String> {
    Ok(
        notifications::dispatch_native_approval_notification(app, Arc::clone(&state.core), req)
            .await,
    )
}
