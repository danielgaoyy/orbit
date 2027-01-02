//! Schedules, hooks, triggers, timers, voice, M3/M4/M5, FIM, guardian, IM, push, routing, QA, accounts, goals, monitors, browser, and workflows.

use super::*;

macro_rules! define_voice_rpcs {
    ($(
        $(#[$meta:meta])*
        pub async fn $name:ident(&$this:ident, host_id: &str $(, $arg:ident : $ty:ty)* $(,)?) -> $ret:ty
            => $msg:expr => $pat:pat => $out:expr;
    )*) => {
        $(
            $(#[$meta])*
            pub async fn $name(&$this, host_id: &str $(, $arg: $ty)*) -> Result<$ret, VoiceRpcError> {
                match $this.voice_rpc(host_id, $msg).await? {
                    $pat => Ok($out),
                    _ => Err(VoiceRpcError::unexpected()),
                }
            }
        )*
    };
}

impl OrbitAppCore {
    #[allow(clippy::too_many_arguments)]
    pub fn create_schedule(
        self: &Arc<Self>,
        host_id: &str,
        name: String,
        cron_expr: String,
        timezone: Option<String>,
        prompt: String,
        target: ScheduleTarget,
        max_runs: Option<u32>,
    ) {
        self.dispatch_wire_queued(
            host_id,
            self.create_schedule_message(
                Uuid::new_v4(),
                name,
                cron_expr,
                timezone,
                prompt,
                target,
                max_runs,
            ),
        );
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn create_schedule_confirmed(
        &self,
        host_id: &str,
        name: String,
        cron_expr: String,
        timezone: Option<String>,
        prompt: String,
        target: ScheduleTarget,
        max_runs: Option<u32>,
    ) -> Result<orbit_protocol::ScheduleSpec, String> {
        host_rpc_match!(
            self, host_id, 15, "create_schedule",
            |request_id| self.create_schedule_message(request_id, name, cron_expr, timezone, prompt, target, max_runs),
            ScheduleCreated { schedule } => *schedule
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn create_schedule_message(
        &self,
        request_id: Uuid,
        name: String,
        cron_expr: String,
        timezone: Option<String>,
        prompt: String,
        target: ScheduleTarget,
        max_runs: Option<u32>,
    ) -> WireMessage {
        WireMessage::CreateSchedule(Box::new(orbit_protocol::CreateScheduleRequest {
            request_id,
            name,
            cron_expr,
            timezone,
            prompt,
            target,
            max_runs,
            expires_at: None,
            created_by_agent: None,
            mesh_scope: MeshScope::new(self.active_mesh_id(), Vec::<String>::new()),
        }))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_schedule(
        self: &Arc<Self>,
        host_id: &str,
        schedule_id: &str,
        name: Option<String>,
        cron_expr: Option<String>,
        timezone: Option<String>,
        prompt: Option<String>,
        max_runs: Option<u32>,
        archive_on_finish: Option<bool>,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::UpdateSchedule(Box::new(orbit_protocol::UpdateScheduleRequest {
                request_id: Uuid::new_v4(),
                schedule_id: schedule_id.to_string(),
                name,
                cron_expr,
                timezone,
                prompt,
                max_runs,
                expires_at: None,
                archive_on_finish,
            })),
        );
    }

    pub fn pause_schedule(self: &Arc<Self>, host_id: &str, schedule_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::PauseSchedule {
                request_id: Uuid::new_v4(),
                schedule_id: schedule_id.to_string(),
            },
        );
    }

    pub fn resume_schedule(self: &Arc<Self>, host_id: &str, schedule_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ResumeSchedule {
                request_id: Uuid::new_v4(),
                schedule_id: schedule_id.to_string(),
            },
        );
    }

    pub fn run_schedule_once(self: &Arc<Self>, host_id: &str, schedule_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::RunScheduleOnce {
                request_id: Uuid::new_v4(),
                schedule_id: schedule_id.to_string(),
            },
        );
    }

    pub fn delete_schedule(self: &Arc<Self>, host_id: &str, schedule_id: &str) {
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.schedules.retain(|s| s.schedule_id != schedule_id);
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::DeleteSchedule {
                request_id: Uuid::new_v4(),
                schedule_id: schedule_id.to_string(),
            },
        );
        self.emit_confirmed_host_changed(host_id);
    }

    pub fn fetch_schedule_runs(
        self: &Arc<Self>,
        host_id: &str,
        schedule_id: &str,
        limit: Option<u32>,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ListScheduleRuns {
                request_id: Uuid::new_v4(),
                schedule_id: schedule_id.to_string(),
                limit,
            },
        );
    }

    pub async fn fetch_schedule_runs_confirmed(
        &self,
        host_id: &str,
        schedule_id: &str,
        limit: Option<u32>,
    ) -> Result<Vec<ScheduleRunRecord>, String> {
        let (schedule_id, runs) = host_rpc_match!(
            self, host_id, 15, "list_schedule_runs",
            |request_id| WireMessage::ListScheduleRuns { request_id, schedule_id: schedule_id.to_string(), limit },
            ScheduleRunsSnapshot { schedule_id, runs } => (schedule_id, runs)
        )?;
        self.update_confirmed_host(host_id, |state| {
            state.schedule_runs.insert(schedule_id, runs.clone());
        });
        Ok(runs)
    }

    pub fn schedule_runs(&self, host_id: &str, schedule_id: &str) -> Vec<ScheduleRunRecord> {
        self.hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id)?.schedule_runs.get(schedule_id).cloned())
            .unwrap_or_default()
    }

    pub(super) async fn dispatch_lifecycle_hooks_snapshot_on_host<F>(
        self: &Arc<Self>,
        host_id: String,
        build_wire: F,
        op_label: &'static str,
    ) -> Result<LifecycleHooksSnapshotView, String>
    where
        F: FnOnce(Uuid) -> WireMessage + Send + 'static,
    {
        self.send_rpc(&host_id, build_wire, op_label, Duration::from_secs(15))
            .await
    }

    // --- Lifecycle Hooks, Event Triggers, Timers, FIM, Guardian, IM, Push, Routing, QA, Accounts, Goals, Monitors, Browser & Workflows ---

    define_host_rpcs! {
        pub async fn list_lifecycle_hooks_on_host(self: &Arc<Self>, host_id: &str, cwd: Option<String>) -> LifecycleHooksSnapshotView
            [host_id, 15, "list lifecycle hooks"] => |request_id| WireMessage::ListLifecycleHooks { request_id, cwd };
        pub async fn upsert_lifecycle_hook_on_host(self: &Arc<Self>, host_id: &str, cwd: Option<String>, hook: LifecycleHookRule) -> LifecycleHooksSnapshotView
            [host_id, 15, "save lifecycle hook"] => |request_id| WireMessage::UpsertLifecycleHook { request_id, cwd, hook: Box::new(hook) };
        pub async fn delete_lifecycle_hook_on_host(self: &Arc<Self>, host_id: &str, cwd: Option<String>, hook_id: String, scope: HookScope) -> LifecycleHooksSnapshotView
            [host_id, 15, "delete lifecycle hook"] => |request_id| WireMessage::DeleteLifecycleHook { request_id, cwd, hook_id, scope };
        pub async fn test_lifecycle_hook_on_host(self: &Arc<Self>, host_id: &str, cwd: Option<String>, hook_id: String, sample_payload: serde_json::Value) -> HookExecutionRecord
            [host_id, 35, "test lifecycle hook"] => |request_id| WireMessage::TestLifecycleHook { request_id, cwd, hook_id, sample_payload };
        pub async fn list_event_triggers_on_host(self: &Arc<Self>, host_id: &str) -> EventTriggersSnapshotView
            [host_id, 15, "list event triggers"] => |request_id| WireMessage::ListEventTriggers { request_id };
        pub async fn upsert_event_trigger_on_host(self: &Arc<Self>, req: UpsertEventTriggerRequest) -> EventTriggersSnapshotView
            [&req.host_id, 15, "save event trigger"] => |request_id| WireMessage::UpsertEventTrigger(Box::new(orbit_protocol::UpsertEventTriggerRequest {
                request_id, trigger_id: req.trigger_id, name: req.name, source: req.source,
                event_filters: req.event_filters, prompt_template: req.prompt_template, target: req.target,
                secret: req.secret, keep_existing_secret: req.keep_existing_secret, github_poll: req.github_poll,
                github_token: req.github_token, keep_existing_token: req.keep_existing_token, enabled: req.enabled,
            }));
        pub async fn delete_event_trigger_on_host(self: &Arc<Self>, host_id: &str, trigger_id: String) -> EventTriggersSnapshotView
            [host_id, 15, "delete event trigger"] => |request_id| WireMessage::DeleteEventTrigger { request_id, trigger_id };
        pub async fn test_event_trigger_on_host(self: &Arc<Self>, host_id: &str, trigger_id: String, sample_event_type: String, sample_payload: serde_json::Value) -> EventTriggerDelivery
            [host_id, 20, "test event trigger"] => |request_id| WireMessage::TestEventTrigger { request_id, trigger_id, sample_event_type, sample_payload };
        pub async fn create_conditional_timer_on_host(self: &Arc<Self>, host_id: &str, agent_id: &str, duration_seconds: u64, prompt: String, condition: TimerCondition) -> ConditionalTimerRecord
            [host_id, 15, "create conditional timer"] own(agent_id) => |request_id| WireMessage::CreateConditionalTimer { request_id, agent_id, duration_seconds, prompt, condition };
        pub async fn cancel_conditional_timer_on_host(self: &Arc<Self>, host_id: &str, timer_id: &str) -> ConditionalTimerRecord
            [host_id, 15, "cancel conditional timer"] own(timer_id) => |request_id| WireMessage::CancelConditionalTimer { request_id, timer_id };
        pub async fn fire_conditional_timer_now_on_host(self: &Arc<Self>, host_id: &str, timer_id: &str) -> ConditionalTimerRecord
            [host_id, 15, "fire conditional timer"] own(timer_id) => |request_id| WireMessage::FireConditionalTimerNow { request_id, timer_id };
        pub async fn get_fim_config(self: &Arc<Self>, host_id: &str) -> FimConfig
            [host_id, 10, "load FIM configuration"] => |request_id| WireMessage::GetFimConfig { request_id };
        pub async fn update_fim_config(self: &Arc<Self>, host_id: &str, config: FimConfig) -> FimConfig
            [host_id, 10, "update FIM configuration"] => |request_id| WireMessage::UpdateFimConfig { request_id, config };
        pub async fn run_pr_patrol(self: &Arc<Self>, host_id: &str, cwd: String, base_ref: Option<String>, head_ref: Option<String>, pr_number: Option<u64>, post_github_comments: bool) -> PrPatrolReport
            [host_id, 130, "run PR Patrol"] => |request_id| WireMessage::RunPrPatrol { request_id, cwd, base_ref, head_ref, pr_number, post_github_comments };
        pub async fn get_guardian_config_on_host(self: &Arc<Self>, host_id: &str) -> GuardianConfigSnapshotView
            [host_id, 15, "load Guardian configuration"] => |request_id| WireMessage::GetGuardianConfig { request_id };
        pub async fn update_guardian_config_on_host(self: &Arc<Self>, host_id: &str, config: GuardianPolicyConfig) -> GuardianConfigSnapshotView
            [host_id, 15, "update Guardian configuration"] => |request_id| WireMessage::UpdateGuardianConfig { request_id, config };
        pub async fn list_permission_rules_on_host(self: &Arc<Self>, host_id: &str, project_cwd: Option<String>) -> Vec<PermissionRuleRecord>
            [host_id, 15, "list permission rules"] => |request_id| WireMessage::ListPermissionRules { request_id, project_cwd };
        pub async fn upsert_permission_rule_on_host(self: &Arc<Self>, host_id: &str, rule: UpsertPermissionRuleInput) -> PermissionRuleRecord
            [host_id, 15, "save permission rule"] => |request_id| WireMessage::UpsertPermissionRule { request_id, rule };
        pub async fn delete_permission_rule_on_host(self: &Arc<Self>, host_id: &str, rule_id: String) -> bool
            [host_id, 15, "revoke permission rule"] => |request_id| WireMessage::DeletePermissionRule { request_id, rule_id };
        pub async fn list_im_channels_on_host(self: &Arc<Self>, host_id: &str) -> ImChannelsSnapshotView
            [host_id, 15, "load IM channels"] => |request_id| WireMessage::ListImChannels { request_id };
        pub async fn upsert_im_channel_on_host(self: &Arc<Self>, host_id: &str, req: UpsertImChannelRequest) -> ImChannelsSnapshotView
            [host_id, 15, "save IM channel"] => |request_id| WireMessage::UpsertImChannel(Box::new(orbit_protocol::UpsertImChannelRequest {
                request_id, channel_id: req.channel_id, name: req.name, platform: req.platform,
                enabled: req.enabled, transport_mode: req.transport_mode, app_id: req.app_id,
                primary_secret: req.primary_secret, signing_secret: req.signing_secret, app_token: req.app_token,
                public_key: req.public_key, keep_existing_secrets: req.keep_existing_secrets,
                allowed_chat_ids: req.allowed_chat_ids, allowed_user_ids: req.allowed_user_ids,
                default_workspace_cwd: req.default_workspace_cwd, default_provider: req.default_provider,
                default_mode: req.default_mode, forward_approvals: req.forward_approvals,
                routing_mode: req.routing_mode, router_mirror_policy: req.router_mirror_policy,
            }));
        pub async fn delete_im_channel_on_host(self: &Arc<Self>, host_id: &str, channel_id: String) -> ImChannelsSnapshotView
            [host_id, 15, "delete IM channel"] => |request_id| WireMessage::DeleteImChannel { request_id, channel_id };
        pub async fn test_im_channel_on_host(self: &Arc<Self>, host_id: &str, channel_id: String, target_chat_id: String, message: String) -> ImChannelTestResultView
            [host_id, 20, "test IM channel"] => |request_id| WireMessage::TestImChannel { request_id, channel_id, target_chat_id, message };
        pub async fn list_push_devices_on_host(self: &Arc<Self>, host_id: &str) -> PushDevicesSnapshotView
            [host_id, 15, "load push notification settings"] => |request_id| WireMessage::ListPushDevices { request_id };
        pub async fn register_push_device_on_host(self: &Arc<Self>, host_id: &str, req: RegisterPushDeviceRequest) -> PushDevicesSnapshotView
            [host_id, 15, "register push device"] => |request_id| WireMessage::RegisterPushDevice {
                request_id, device_id: req.device_id, platform: req.platform, device_name: req.device_name,
                device_token: req.device_token, live_activity_token: req.live_activity_token, sandbox: req.sandbox,
            };
        pub async fn register_live_activity_token(self: &Arc<Self>, host_id: &str, device_id: String, live_activity_token: Option<String>) -> PushDevicesSnapshotView
            [host_id, 15, "register live activity"] => |request_id| WireMessage::RegisterLiveActivityToken { request_id, device_id, live_activity_token };
        pub async fn unregister_push_device_on_host(self: &Arc<Self>, host_id: &str, device_id: String) -> PushDevicesSnapshotView
            [host_id, 15, "unregister push device"] => |request_id| WireMessage::UnregisterPushDevice { request_id, device_id };
        pub async fn update_push_preferences_on_host(self: &Arc<Self>, host_id: &str, req: UpdatePushPreferencesRequest) -> PushDevicesSnapshotView
            [host_id, 15, "update push preferences"] => |request_id| WireMessage::UpdatePushPreferences {
                request_id, preferences: req.preferences, gateway_auth_token: req.gateway_auth_token,
                keep_existing_gateway_token: req.keep_existing_gateway_token,
            };
        pub async fn test_push_notification_on_host(self: &Arc<Self>, host_id: &str, device_id: Option<String>) -> PushTestResultView
            [host_id, 20, "send test push"] => |request_id| WireMessage::TestPushNotification { request_id, device_id };
        pub async fn get_task_routing_policy_on_host(self: &Arc<Self>, host_id: &str) -> TaskRoutingPolicySnapshotView
            [host_id, 15, "inspect task routing policy"] => |request_id| WireMessage::GetTaskRoutingPolicy { request_id };
        pub async fn update_task_routing_policy_on_host(self: &Arc<Self>, host_id: &str, policy: TaskRoutingPolicy) -> TaskRoutingPolicySnapshotView
            [host_id, 15, "update task routing policy"] => |request_id| WireMessage::UpdateTaskRoutingPolicy { request_id, policy: Box::new(policy) };
        pub async fn refresh_recommended_task_routing_on_host(self: &Arc<Self>, host_id: &str, source_url: Option<String>, reset_custom_overrides: bool) -> TaskRoutingPolicySnapshotView
            [host_id, 30, "pull latest recommended task routing"] => |request_id| WireMessage::RefreshRecommendedTaskRouting { request_id, source_url, reset_custom_overrides };
        pub async fn list_cli_harnesses_on_host(self: &Arc<Self>, host_id: &str, include_acp: bool) -> Vec<CliHarnessStatus>
            [host_id, 25, "list CLI harnesses"] => |request_id| WireMessage::ListCliHarnesses { request_id, include_acp };
        pub async fn update_cli_harnesses_on_host(self: &Arc<Self>, host_id: &str, harness_ids: Vec<String>, include_acp: bool, refresh_models: bool) -> CliHarnessUpdateReport
            [host_id, 600, "update CLI harnesses"] => |request_id| WireMessage::UpdateCliHarnesses { request_id, harness_ids, include_acp, refresh_models };
        pub async fn refresh_host_capabilities_on_host(self: &Arc<Self>, host_id: &str, force: bool) -> HostCapabilitiesSnapshotView
            [host_id, 25, "refresh host capabilities"] => |request_id| WireMessage::RefreshHostCapabilities { request_id, force };
        pub async fn install_cli_harness_on_host(self: &Arc<Self>, host_id: &str, harness_id: String, expose_in_local_bin: bool) -> CliHarnessInstallStartedView
            [host_id, 30, "install CLI harness"] => |request_id| WireMessage::InstallCliHarness { request_id, harness_id, expose_in_local_bin };
        pub async fn cancel_cli_harness_install_on_host(self: &Arc<Self>, host_id: &str, job_id: String) -> ()
            [host_id, 15, "cancel CLI harness install"] => |request_id| WireMessage::CancelCliHarnessInstall { request_id, job_id };
        pub async fn uninstall_cli_harness_on_host(self: &Arc<Self>, host_id: &str, harness_id: String) -> bool
            [host_id, 30, "uninstall CLI harness"] => |request_id| WireMessage::UninstallCliHarness { request_id, harness_id };
        pub async fn refresh_provider_models_now_on_host(self: &Arc<Self>, host_id: &str, force_refresh: bool) -> Vec<ProviderModelCatalog>
            [host_id, 45, "refresh provider models"] => |request_id| WireMessage::ListProviderModels { request_id, force_refresh };
        #[allow(clippy::too_many_arguments)]
        pub async fn resolve_task_route_on_host(self: &Arc<Self>, host_id: &str, prompt: String, explicit_role: Option<TaskRole>, workspace_cwd: Option<String>, parent_provider: Option<ProviderKind>, parent_model: Option<String>, parent_account_slot_id: Option<String>) -> TaskRouteDecision
            [host_id, 15, "resolve task route"] => |request_id| WireMessage::ResolveTaskRoute {
                request_id, prompt, explicit_role, workspace_cwd, parent_provider, parent_model, parent_account_slot_id,
            };
        pub async fn list_account_slots_on_host(self: &Arc<Self>, host_id: &str) -> AccountSlotsSnapshotView
            [host_id, 15, "list account slots"] => |request_id| WireMessage::ListAccountSlots { request_id };
        pub async fn create_account_slot_on_host(self: &Arc<Self>, host_id: &str, provider: ProviderKind, label: &str, isolation_kind: Option<AccountIsolationKind>) -> AccountSlotCreatedView
            [host_id, 15, "create account slot"] own(label) => |request_id| WireMessage::CreateAccountSlot { request_id, provider, label, isolation_kind };
        pub async fn delete_account_slot_on_host(self: &Arc<Self>, host_id: &str, provider: ProviderKind, slot_id: &str) -> AccountSlotsSnapshotView
            [host_id, 15, "delete account slot"] own(slot_id) => |request_id| WireMessage::DeleteAccountSlot { request_id, provider, slot_id };
        pub async fn set_default_account_slot_on_host(self: &Arc<Self>, host_id: &str, provider: ProviderKind, slot_id: &str) -> AccountSlotsSnapshotView
            [host_id, 15, "set default account slot"] own(slot_id) => |request_id| WireMessage::SetDefaultAccountSlot { request_id, provider, slot_id, migration_scope: None };
        pub async fn set_default_account_slot_with_scope_on_host(self: &Arc<Self>, host_id: &str, provider: ProviderKind, slot_id: &str, migration_scope: Option<AccountSwitchMigrationScope>) -> AccountSlotsSnapshotView
            [host_id, 15, "set default account slot"] own(slot_id) => |request_id| WireMessage::SetDefaultAccountSlot { request_id, provider, slot_id, migration_scope };
        pub async fn rename_account_slot_on_host(self: &Arc<Self>, host_id: &str, provider: ProviderKind, slot_id: &str, label: &str) -> AccountSlotsSnapshotView
            [host_id, 15, "rename account slot"] own(slot_id, label) => |request_id| WireMessage::RenameAccountSlot { request_id, provider, slot_id, label };
        pub async fn set_account_failover_policy_on_host(self: &Arc<Self>, host_id: &str, policy: AccountFailoverPolicy) -> AccountSlotsSnapshotView
            [host_id, 15, "update failover policy"] => |request_id| WireMessage::SetAccountFailoverPolicy { request_id, policy };
        pub async fn switch_conversation_account_on_host(self: &Arc<Self>, host_id: &str, agent_id: &str, target_slot_id: Option<String>, resume_partial_turn: bool) -> ConversationAccountSwitchedView
            [host_id, 45, "switch conversation account"] own(agent_id) => |request_id| WireMessage::SwitchConversationAccount { request_id, agent_id, target_slot_id, resume_partial_turn, timing: None };
        pub async fn switch_conversation_account_with_timing_on_host(self: &Arc<Self>, host_id: &str, agent_id: &str, target_slot_id: Option<String>, resume_partial_turn: bool, timing: Option<orbit_protocol::AccountSwitchTiming>) -> ConversationAccountSwitchedView
            [host_id, 45, "switch conversation account"] own(agent_id) => |request_id| WireMessage::SwitchConversationAccount { request_id, agent_id, target_slot_id, resume_partial_turn, timing };
        pub async fn reconcile_conversation_failover_on_host(self: &Arc<Self>, host_id: &str, agent_id: &str, action: FailoverReconcileAction) -> ConversationFailoverState
            [host_id, 15, "reconcile failover"] own(agent_id) => |request_id| WireMessage::ReconcileConversationFailover { request_id, agent_id, action };
        pub async fn submit_account_slot_login_code_on_host(
            self: &Arc<Self>,
            host_id: &str,
            session_id: &str,
            code: &str,
        ) -> AccountLoginSession
            [host_id, 15, "submit account login code"] own(session_id, code) => |request_id| WireMessage::SubmitAccountSlotLoginCode {
                request_id,
                session_id,
                code,
            };
        pub async fn start_goal_run_on_host(self: &Arc<Self>, req: StartGoalRunRequest) -> GoalRunRecord
            [&req.host_id, 20, "start goal run"] => |request_id| WireMessage::StartGoalRun {
                request_id, agent_id: req.agent_id, objective: req.objective, criteria: req.criteria,
                verify_command: req.verify_command, max_iterations: req.max_iterations,
                max_duration_secs: req.max_duration_secs, replace_existing: req.replace_existing,
                dispatch_initial_prompt: req.dispatch_initial_prompt,
            };
        pub async fn control_goal_run_on_host(self: &Arc<Self>, req: ControlGoalRunRequest) -> GoalRunRecord
            [&req.host_id, 130, "control goal run"] => |request_id| WireMessage::ControlGoalRun { request_id, goal_id: req.goal_id, action: req.action };
        pub async fn update_goal_run_on_host(self: &Arc<Self>, req: UpdateGoalRunRequest) -> GoalRunRecord
            [&req.host_id, 20, "update goal run"] => |request_id| WireMessage::UpdateGoalRun {
                request_id, goal_id: req.goal_id, objective: req.objective, criteria: req.criteria,
                verify_command: req.verify_command, max_iterations: req.max_iterations,
                max_duration_secs: req.max_duration_secs,
            };
        pub async fn start_monitor_watch_on_host(self: &Arc<Self>, req: StartMonitorWatchRequest) -> MonitorWatchRecord
            [&req.host_id, 20, "start monitor"] => |request_id| WireMessage::StartMonitorWatch {
                request_id, agent_id: req.agent_id, name: req.name, kind: req.kind, expires_in_secs: req.expires_in_secs,
            };
        pub async fn stop_monitor_watch_on_host(self: &Arc<Self>, req: StopMonitorWatchRequest) -> MonitorWatchRecord
            [&req.host_id, 15, "stop monitor"] => |request_id| WireMessage::StopMonitorWatch { request_id, monitor_id: req.monitor_id };
        pub async fn list_browser_sessions_on_host(self: &Arc<Self>, host_id: &str) -> BrowserSessionsSnapshotView
            [host_id, 15, "list browser sessions"] => |request_id| WireMessage::ListBrowserSessions { request_id, include_screenshots: true };
        pub async fn create_browser_session_on_host(self: &Arc<Self>, req: CreateBrowserSessionRequest) -> BrowserSessionSummary
            [&req.host_id, 30, "create browser session"] => |request_id| WireMessage::CreateBrowserSession {
                request_id, agent_id: req.agent_id, initial_url: req.initial_url, headless: req.headless,
                viewport_width: req.viewport_width, viewport_height: req.viewport_height, workspace_root: req.workspace_root,
            };
        pub async fn execute_browser_action_on_host(self: &Arc<Self>, req: ExecuteBrowserActionRequest) -> BrowserActionResponseView
            [&req.host_id, 30, "execute browser action"] => |request_id| WireMessage::ExecuteBrowserAction {
                request_id, session_id: req.session_id, action: req.action,
            };
        pub async fn close_browser_session_on_host(self: &Arc<Self>, host_id: &str, session_id: &str) -> BrowserSessionsSnapshotView
            [host_id, 15, "close browser session"] own(session_id) => |request_id| WireMessage::CloseBrowserSession { request_id, session_id };
        pub async fn update_browser_policy_on_host(self: &Arc<Self>, host_id: &str, policy: BrowserPolicyConfig) -> BrowserSessionsSnapshotView
            [host_id, 15, "update browser policy"] => |request_id| WireMessage::UpdateBrowserPolicy { request_id, policy };
        pub async fn start_batch_fanout_on_host(self: &Arc<Self>, req: StartBatchFanoutRequest) -> WorkflowRunRecord
            [&req.host_id, 30, "StartBatchFanout"] => |request_id| WireMessage::StartBatchFanout(Box::new(orbit_protocol::StartBatchFanoutRequest {
                request_id, name: req.name, cwd: req.cwd, csv_content: req.csv_content,
                prompt_template: req.prompt_template, provider: req.provider, model: req.model,
                mode: req.mode, max_concurrency: req.max_concurrency.unwrap_or(3).clamp(1, 8),
                isolated_worktree: req.isolated_worktree,
            }));
        pub async fn start_dag_workflow_on_host(self: &Arc<Self>, req: StartDagWorkflowRequest) -> WorkflowRunRecord
            [&req.host_id, 30, "StartDagWorkflow"] => |request_id| WireMessage::StartDagWorkflow {
                request_id, name: req.name, cwd: req.cwd, steps: req.steps, default_provider: req.default_provider,
                default_mode: req.default_mode, max_concurrency: req.max_concurrency.unwrap_or(3).clamp(1, 8),
            };
        pub async fn start_best_of_n_on_host(self: &Arc<Self>, req: StartBestOfNRequest) -> WorkflowRunRecord
            [&req.host_id, 30, "StartBestOfN"] => |request_id| WireMessage::StartBestOfN(Box::new(orbit_protocol::StartBestOfNRequest {
                request_id, name: req.name, cwd: req.cwd, prompt: req.prompt,
                candidates: req.candidates, mode: req.mode, verify_command: req.verify_command,
            }));
        pub async fn cancel_workflow_run_on_host(self: &Arc<Self>, req: CancelWorkflowRunRequest) -> WorkflowRunRecord
            [&req.host_id, 20, "CancelWorkflowRun"] => |request_id| WireMessage::CancelWorkflowRun { request_id, run_id: req.run_id };
        pub async fn select_best_of_n_winner_on_host(self: &Arc<Self>, req: SelectBestOfNWinnerRequest) -> WorkflowRunRecord
            [&req.host_id, 45, "SelectBestOfNWinner"] => |request_id| WireMessage::SelectBestOfNWinner {
                request_id, run_id: req.run_id, winner_step_id: req.winner_step_id, apply_to_workspace: req.apply_to_workspace,
            };
    }

    define_blocking_rpcs! {
        pub fn list_push_devices_blocking(self: &Arc<Self>, host_id: &str) -> PushDevicesSnapshotView =>
            self.run_mobile_rpc(self.list_push_devices_on_host(host_id));
        pub fn register_push_device_blocking(self: &Arc<Self>, host_id: &str, req: RegisterPushDeviceRequest) -> PushDevicesSnapshotView =>
            self.run_mobile_rpc(self.register_push_device_on_host(host_id, req));
        pub fn unregister_push_device_blocking(self: &Arc<Self>, host_id: &str, device_id: &str) -> PushDevicesSnapshotView =>
            self.run_mobile_rpc(self.unregister_push_device_on_host(host_id, device_id.to_string()));
    }

    pub async fn list_conditional_timers_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: Option<String>,
        include_resolved: bool,
    ) -> Result<Vec<ConditionalTimerRecord>, String> {
        let update_host_cache = agent_id.is_none() && include_resolved;
        self.send_rpc_with_hooks(
            host_id,
            move |h, req_id| {
                if update_host_cache {
                    h.background_timer_list_reqs.insert(req_id);
                }
            },
            |h, req_id| {
                h.background_timer_list_reqs.remove(&req_id);
            },
            move |request_id| WireMessage::ListConditionalTimers {
                request_id,
                agent_id,
                include_resolved,
            },
            "list conditional timers",
            Duration::from_secs(15),
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn start_account_slot_login_on_host(
        self: &Arc<Self>,
        host_id: &str,
        provider: ProviderKind,
        slot_id: Option<String>,
        label: Option<String>,
        isolation_kind: Option<AccountIsolationKind>,
        remote_mode: bool,
    ) -> Result<AccountLoginSession, String> {
        let effective_remote_mode = remote_mode || !self.is_local_host(host_id);
        self.send_rpc(
            host_id,
            move |request_id| WireMessage::StartAccountSlotLogin {
                request_id,
                provider,
                slot_id,
                label,
                isolation_kind,
                remote_mode: effective_remote_mode,
            },
            "start account login",
            Duration::from_secs(20),
        )
        .await
    }

    pub async fn cancel_account_slot_login_on_host(
        self: &Arc<Self>,
        host_id: &str,
        session_id: &str,
    ) -> Result<AccountLoginSession, String> {
        self.stop_login_loopback_relay(host_id, session_id);
        let session_id = session_id.to_string();
        self.send_rpc(
            host_id,
            move |request_id| WireMessage::CancelAccountSlotLogin {
                request_id,
                session_id,
            },
            "cancel account login",
            Duration::from_secs(15),
        )
        .await
    }

    // --- M6 Voice Control ---

    pub(super) async fn voice_rpc(
        &self,
        host_id: &str,
        msg: WireMessage,
    ) -> Result<WireMessage, VoiceRpcError> {
        let session = self
            .require_online_session(host_id)
            .map_err(VoiceRpcError::transport)?;
        self.runtime
            .spawn(async move { session.request_voice(msg).await })
            .await
            .map_err(|e| VoiceRpcError::transport(e.to_string()))?
    }

    define_voice_rpcs! {
        pub async fn get_voice_config(&self, host_id: &str) -> VoiceConfigState =>
            WireMessage::GetVoiceConfig { request_id: Uuid::new_v4() } => WireMessage::VoiceConfigState { state, .. } => *state;
        pub async fn update_voice_config(&self, host_id: &str, config: VoiceConfig) -> VoiceConfigState =>
            WireMessage::UpdateVoiceConfig { request_id: Uuid::new_v4(), config: Box::new(config) } => WireMessage::VoiceConfigState { state, .. } => *state;
        pub async fn download_voice_model(&self, host_id: &str, model_id: String) -> VoiceConfigState =>
            WireMessage::DownloadVoiceModel { request_id: Uuid::new_v4(), model_id } => WireMessage::VoiceConfigState { state, .. } => *state;
        pub async fn delete_voice_model(&self, host_id: &str, model_id: String) -> VoiceConfigState =>
            WireMessage::DeleteVoiceModel { request_id: Uuid::new_v4(), model_id } => WireMessage::VoiceConfigState { state, .. } => *state;
        pub async fn transcribe_voice_audio(&self, host_id: &str, pcm16_le_base64: String, sample_rate_hz: u32, language: Option<String>, agent_id: Option<String>) -> VoiceTranscriptionResult =>
            WireMessage::TranscribeVoiceAudio { request_id: Uuid::new_v4(), pcm16_le_base64, sample_rate_hz, language, agent_id } => WireMessage::VoiceTranscriptionResult { result, .. } => result;
        pub async fn parse_voice_transcript(&self, host_id: &str, text: String, language: Option<String>, agent_id: Option<String>) -> VoiceTranscriptionResult =>
            WireMessage::ParseVoiceTranscript { request_id: Uuid::new_v4(), text, language, agent_id } => WireMessage::VoiceTranscriptionResult { result, .. } => result;
        pub async fn approve_voice_permission(&self, host_id: &str, agent_id: String, permission_request_id: String, confirmed: bool) -> VoiceApprovalSafety =>
            WireMessage::ApproveVoicePermission { request_id: Uuid::new_v4(), agent_id, permission_request_id, confirmed } => WireMessage::VoicePermissionResult { safety, .. } => safety;
        pub async fn synthesize_voice_speech(&self, host_id: &str, text: String, language: Option<String>, voice_id: Option<String>) -> VoiceSpeechResult =>
            WireMessage::SynthesizeVoiceSpeech { request_id: Uuid::new_v4(), text, language, voice_id } => WireMessage::VoiceSpeechResult { result, .. } => result;
    }

    // --- M3 Security, Audit Chain, Diagnostics, Context Compaction, IDE Migration, M4 Memory & M5 Plugins ---

    define_host_match_rpcs! {
        pub async fn get_sandbox_config(&self, host_id: &str) -> Option<SandboxPolicy>
            [host_id, 15, "get_sandbox_config"] => |request_id| WireMessage::GetSandboxConfig { request_id }
            => SandboxConfig { sandbox_policy } => sandbox_policy;
        pub async fn update_sandbox_config(&self, host_id: &str, sandbox_policy: Option<SandboxPolicy>) -> Option<SandboxPolicy>
            [host_id, 15, "update_sandbox_config"] => |request_id| WireMessage::UpdateSandboxConfig { request_id, sandbox_policy }
            => SandboxConfig { sandbox_policy } => sandbox_policy;
        pub async fn get_audit_chain_status(&self, host_id: &str) -> AuditChainVerification
            [host_id, 30, "get_audit_chain_status"] => |request_id| WireMessage::GetAuditChainStatus { request_id }
            => AuditChainStatus { verification } => verification;
        pub async fn export_audit_chain(&self, host_id: &str, after_seq: u64) -> AuditChainExportView
            [host_id, 30, "export_audit_chain"] => |request_id| WireMessage::ExportAuditChain { request_id, after_seq }
            => AuditChainExport { jsonl, next_after_seq } => AuditChainExportView { jsonl, next_after_seq };
        pub async fn export_diagnostic_bundle(&self, host_id: &str) -> serde_json::Value
            [host_id, 30, "export_diagnostic_bundle"] => |request_id| WireMessage::ExportDiagnosticBundle { request_id }
            => DiagnosticBundleReady { bundle } => bundle;
        pub async fn compact_agent_context(&self, host_id: &str, agent_id: &str) -> ()
            [host_id, 60, "compact_agent_context"] => |request_id| WireMessage::CompactAgentContext {
                request_id,
                agent_id: agent_id.to_string(),
                focus: None,
                follow_up_prompt: None,
            }
            => Ack {} => ();
        pub async fn compact_agent_context_with_options(&self, host_id: &str, agent_id: &str, focus: Option<String>, follow_up_prompt: Option<String>) -> ()
            [host_id, 60, "compact_agent_context_with_options"] => |request_id| WireMessage::CompactAgentContext {
                request_id,
                agent_id: agent_id.to_string(),
                focus,
                follow_up_prompt,
            }
            => Ack {} => ();
        pub async fn restart_agent_runtime(&self, host_id: &str, agent_id: &str) -> ()
            [host_id, 30, "restart_agent_runtime"] => |request_id| WireMessage::RestartAgentRuntime {
                request_id,
                agent_id: agent_id.to_string(),
            }
            => Ack {} => ();
        pub async fn inspect_external_ide_migration(&self, host_id: &str, source: Option<String>, cwd: Option<String>, conflict: MigrationConflict) -> serde_json::Value
            [host_id, 30, "inspect_external_ide_migration"] => |request_id| WireMessage::InspectExternalIdeMigration { request_id, from: source, cwd, conflict }
            => ExternalIdeMigrationResult { items } => items;
        pub async fn execute_external_ide_migration(&self, host_id: &str, source: Option<String>, cwd: Option<String>, conflict: MigrationConflict) -> serde_json::Value
            [host_id, 45, "execute_external_ide_migration"] => |request_id| WireMessage::ExecuteExternalIdeMigration { request_id, from: source, cwd, conflict }
            => ExternalIdeMigrationResult { items } => items;
        pub async fn list_project_memories(&self, host_id: &str, cwd: &str, status: Option<MemoryStatus>, category: Option<MemoryCategory>, query: Option<String>, limit: Option<u32>) -> Vec<ProjectMemoryItem>
            [host_id, 20, "list_project_memories"] => |request_id| WireMessage::ListProjectMemories { request_id, cwd: cwd.to_string(), status, category, query, limit }
            => ProjectMemoriesList { items } => items;
        pub async fn upsert_project_memory(&self, req: UpsertProjectMemoryRequest) -> ProjectMemoryItem
            [&req.host_id, 20, "upsert_project_memory"] => |request_id| WireMessage::UpsertProjectMemory(Box::new(orbit_protocol::UpsertProjectMemoryRequest {
                request_id, cwd: req.cwd, id: req.id, title: req.title, content: req.content,
                category: req.category, status: req.status, file_paths: req.file_paths, tags: req.tags,
            }))
            => ProjectMemorySaved { item } => *item;
        pub async fn confirm_project_memory(&self, host_id: &str, cwd: &str, memory_id: &str) -> ProjectMemoryItem
            [host_id, 20, "confirm_project_memory"] => |request_id| WireMessage::ConfirmProjectMemory { request_id, cwd: cwd.to_string(), id: memory_id.to_string() }
            => ProjectMemorySaved { item } => *item;
        pub async fn delete_project_memory(&self, host_id: &str, cwd: &str, memory_id: &str) -> bool
            [host_id, 20, "delete_project_memory"] => |request_id| WireMessage::DeleteProjectMemory { request_id, cwd: cwd.to_string(), id: memory_id.to_string() }
            => ProjectMemoryDeleted { deleted } => deleted;
        pub async fn recall_project_memory(&self, host_id: &str, cwd: &str, query: &str, limit: Option<u32>, include_unconfirmed: Option<bool>) -> Vec<ProjectMemorySearchHit>
            [host_id, 20, "recall_project_memory"] => |request_id| WireMessage::RecallProjectMemories { request_id, cwd: cwd.to_string(), query: query.to_string(), limit, include_unconfirmed }
            => ProjectMemoryRecallResult { hits } => hits;
        pub async fn list_plugins(&self, host_id: &str) -> Vec<InstalledPluginView>
            [host_id, 15, "list_plugins"] => |request_id| WireMessage::ListPlugins { request_id }
            => PluginsList { plugins } => plugins;
        pub async fn install_plugin(&self, host_id: &str, source_path: &str, enable: bool) -> InstalledPluginView
            [host_id, 120, "install_plugin"] => |request_id| WireMessage::InstallPlugin { request_id, source: source_path.to_string(), enable }
            => PluginInstalled { plugin } => *plugin;
        pub async fn set_plugin_enabled(&self, host_id: &str, plugin_id: &str, enabled: bool) -> ()
            [host_id, 15, "set_plugin_enabled"] => |request_id| WireMessage::SetPluginEnabled { request_id, plugin_id: plugin_id.to_string(), enabled }
            => Ack {} => ();
        pub async fn uninstall_plugin(&self, host_id: &str, plugin_id: &str) -> ()
            [host_id, 15, "uninstall_plugin"] => |request_id| WireMessage::UninstallPlugin { request_id, plugin_id: plugin_id.to_string() }
            => Ack {} => ();
        pub async fn invoke_plugin_op(&self, host_id: &str, plugin_id: &str, op: &str, args_json: serde_json::Value, cwd: Option<String>) -> serde_json::Value
            [host_id, 30, "invoke_plugin_op"] => |request_id| WireMessage::InvokePluginOp { request_id, plugin_id: plugin_id.to_string(), op: op.to_string(), cwd, input: args_json }
            => PluginOpResult { result } => result;
        pub async fn render_plugin_ui(&self, host_id: &str, plugin_id: &str, slot: OrbitPluginUiSlot, cwd: Option<String>, action_id: Option<String>, payload: Option<serde_json::Value>) -> OrbitPluginUiSpec
            [host_id, 30, "render_plugin_ui"] => |request_id| WireMessage::RenderPluginUi { request_id, plugin_id: plugin_id.to_string(), slot, cwd, action_id, payload }
            => PluginUiRendered { spec } => spec;
    }

    pub async fn predict_inline_edit(
        self: &Arc<Self>,
        host_id: &str,
        input: InlineEditInput,
    ) -> Result<InlineEditResult, String> {
        let InlineEditInput {
            cwd,
            file_path,
            language,
            prefix,
            suffix,
            cursor_line,
            cursor_col,
        } = input;
        host_rpc!(self, host_id, 7, "predict inline edit", |request_id| {
            WireMessage::PredictInlineEdit {
                request_id,
                cwd,
                file_path,
                language,
                prefix,
                suffix,
                cursor_line,
                cursor_col,
            }
        })
    }

    pub async fn get_usage_insights_on_host(
        self: &Arc<Self>,
        host_id: &str,
        days: u32,
    ) -> Result<UsageInsightsSnapshot, String> {
        let days = days.clamp(1, 90);
        let cache_key = (host_id.to_string(), days);
        if let Ok(cache) = self.usage_insights_cache.lock()
            && let Some((fetched_at, snap)) = cache.get(&cache_key)
            && fetched_at.elapsed() < USAGE_INSIGHTS_CACHE_TTL
        {
            return Ok(snap.clone());
        }
        let snapshot: UsageInsightsSnapshot = host_rpc!(
            self,
            host_id,
            15,
            "send usage insights request",
            |request_id| { WireMessage::GetUsageInsights { request_id, days } }
        )?;
        if let Ok(mut cache) = self.usage_insights_cache.lock() {
            if cache.len() >= 32 {
                cache.clear();
            }
            cache.insert(cache_key, (std::time::Instant::now(), snapshot.clone()));
        }
        Ok(snapshot)
    }

    pub async fn get_context_occupancy_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
    ) -> Result<ContextOccupancyBreakdown, String> {
        let agent_id = agent_id.to_string();
        if agent_id.starts_with("opt_") {
            return Ok(ContextOccupancyBreakdown {
                agent_id,
                model: String::new(),
                context_window_tokens: 0,
                total_used_tokens: 0,
                occupancy_percent: 0.0,
                level: orbit_protocol::ContextOccupancyLevel::Normal,
                segments: Vec::new(),
                top_consumers: Vec::new(),
            });
        }
        let mut breakdown: ContextOccupancyBreakdown = host_rpc!(
            self,
            host_id,
            15,
            "inspect context occupancy",
            |request_id| {
                WireMessage::GetContextOccupancy {
                    request_id,
                    agent_id,
                }
            }
        )?;
        breakdown.level =
            orbit_protocol::ContextOccupancyLevel::from_percent(breakdown.occupancy_percent);
        Ok(breakdown)
    }

    pub async fn get_session_telemetry_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
    ) -> Result<SessionTelemetrySnapshot, String> {
        let agent_id_owned = agent_id.to_string();
        if agent_id_owned.starts_with("opt_") || agent_id_owned.is_empty() {
            return Ok(SessionTelemetrySnapshot {
                agent_id: agent_id_owned.clone(),
                last_turn: None,
                session_usage: orbit_protocol::SessionUsage {
                    agent_id: agent_id_owned,
                    ..Default::default()
                },
                session_stats: Default::default(),
            });
        }
        let snapshot: SessionTelemetrySnapshot = host_rpc!(
            self,
            host_id,
            15,
            "inspect session telemetry",
            |request_id| {
                WireMessage::GetSessionTelemetry {
                    request_id,
                    agent_id: agent_id_owned.clone(),
                }
            }
        )?;
        if let Ok(mut hosts) = self.hosts.write()
            && let Some(host) = hosts.get_mut(host_id)
        {
            host.session_telemetry
                .insert(snapshot.agent_id.clone(), snapshot.clone());
        }
        Ok(snapshot)
    }

    pub fn cached_session_telemetry(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Option<SessionTelemetrySnapshot> {
        self.hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id)?.session_telemetry.get(agent_id).cloned())
    }

    pub async fn get_control_operation_status_on_host(
        self: &Arc<Self>,
        host_id: &str,
        op_id: &str,
    ) -> Result<orbit_protocol::ControlOperationStatusView, String> {
        let op_id = op_id.trim().to_string();
        if op_id.is_empty() {
            return Ok(orbit_protocol::ControlOperationStatusView {
                found: false,
                op_id,
                agent_id: None,
                aggregate_status: "not_found".into(),
                error: None,
                items: Vec::new(),
            });
        }
        host_rpc!(
            self,
            host_id,
            15,
            "inspect control operation status",
            |request_id| { WireMessage::GetControlOperationStatus { request_id, op_id } }
        )
    }

    pub async fn list_goal_runs_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: Option<String>,
    ) -> Result<Vec<GoalRunRecord>, String> {
        let is_unfiltered = agent_id.is_none();
        let goals: Vec<GoalRunRecord> =
            host_rpc!(self, host_id, 15, "list goal runs", |request_id| {
                WireMessage::ListGoalRuns {
                    request_id,
                    agent_id,
                }
            })?;
        if is_unfiltered {
            self.update_confirmed_host(host_id, |h| h.goal_runs = goals.clone());
        }
        Ok(goals)
    }

    pub async fn list_monitor_watches_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: Option<String>,
    ) -> Result<Vec<MonitorWatchRecord>, String> {
        let is_unfiltered = agent_id.is_none();
        let monitors: Vec<MonitorWatchRecord> =
            host_rpc!(self, host_id, 15, "list monitors", |request_id| {
                WireMessage::ListMonitorWatches {
                    request_id,
                    agent_id,
                }
            })?;
        if is_unfiltered {
            self.update_confirmed_host(host_id, |h| h.monitor_watches = monitors.clone());
        }
        Ok(monitors)
    }

    pub async fn list_workflow_runs_on_host(
        self: &Arc<Self>,
        host_id: &str,
        include_completed: bool,
    ) -> Result<Vec<WorkflowRunRecord>, String> {
        let runs: Vec<WorkflowRunRecord> =
            host_rpc!(self, host_id, 15, "list workflow runs", |request_id| {
                WireMessage::ListWorkflowRuns {
                    request_id,
                    include_completed,
                }
            })?;
        self.update_confirmed_host(host_id, |h| {
            if include_completed {
                h.workflow_runs = runs.clone();
            } else {
                for run in &runs {
                    upsert_cached_workflow_run(&mut h.workflow_runs, run.clone());
                }
            }
        });
        Ok(runs)
    }

    /// Trigger a non-blocking background Cloud Sync (used after local mutations or foreground resume).
    /// Coalesces concurrent bursts into a single-flight debounced task and respects API rate-limit backoff.
    pub fn schedule_cloud_auto_sync(self: &Arc<Self>, throttled: bool) {
        let cfg = load_sync_config_from_store(&self.store);
        if !cfg.auto_sync_enabled || !cfg.is_signed_in() || cfg.derived_key().is_none() {
            return;
        }
        if !throttled {
            self.cloud_sync_urgent_pending.store(true, Ordering::SeqCst);
        }
        if self
            .cloud_sync_auto_scheduled
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return;
        }
        let core = Arc::clone(self);
        self.runtime.spawn(async move {
            let mut urgent_debounce_until: Option<u64> = if !throttled {
                Some(unix_ms_now().saturating_add(CLOUD_AUTO_SYNC_URGENT_DEBOUNCE_MS))
            } else {
                None
            };
            loop {
                let latest_cfg = load_sync_config_from_store(&core.store);
                if !latest_cfg.auto_sync_enabled
                    || !latest_cfg.is_signed_in()
                    || latest_cfg.derived_key().is_none()
                {
                    core.cloud_sync_auto_scheduled
                        .store(false, Ordering::SeqCst);
                    core.cloud_sync_urgent_pending
                        .store(false, Ordering::SeqCst);
                    return;
                }
                let now = unix_ms_now();
                let is_urgent = core.cloud_sync_urgent_pending.load(Ordering::SeqCst);
                if is_urgent && urgent_debounce_until.is_none() {
                    urgent_debounce_until =
                        Some(now.saturating_add(CLOUD_AUTO_SYNC_URGENT_DEBOUNCE_MS));
                }
                let last = core.cloud_sync_last_auto_ms.load(Ordering::SeqCst);
                let backoff_until = core.cloud_sync_backoff_until_ms.load(Ordering::SeqCst);
                let min_interval = if is_urgent {
                    CLOUD_AUTO_SYNC_URGENT_MIN_INTERVAL_MS
                } else {
                    CLOUD_AUTO_SYNC_THROTTLED_MIN_INTERVAL_MS
                };
                let cooldown_target = if last == 0 {
                    now
                } else {
                    last.saturating_add(min_interval)
                };
                let debounce_target = urgent_debounce_until.unwrap_or(now);
                let target = cooldown_target.max(debounce_target).max(backoff_until);
                if now >= target {
                    break;
                }
                let remaining = target.saturating_sub(now);
                let slice_ms = if !is_urgent && backoff_until <= cooldown_target {
                    remaining.min(1_000)
                } else {
                    remaining.min(5_000)
                };
                tokio::time::sleep(Duration::from_millis(slice_ms)).await;
            }
            core.cloud_sync_last_auto_ms
                .store(unix_ms_now(), Ordering::SeqCst);
            core.cloud_sync_auto_scheduled
                .store(false, Ordering::SeqCst);
            core.cloud_sync_urgent_pending
                .store(false, Ordering::SeqCst);
            if let Err(err) = core.cloud_sync_now_async().await {
                tracing::debug!(error = %err, "Background cloud auto-sync skipped/failed");
            }
        });
    }
}
