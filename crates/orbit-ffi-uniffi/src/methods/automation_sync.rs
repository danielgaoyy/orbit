#[uniffi::export]
impl OrbitMobileCore {
    pub fn create_schedule(&self, req: FfiCreateScheduleRequest) {
        let target = ScheduleTarget::NewAgent(ScheduleNewAgentConfig {
            cwd: req.cwd,
            workspace_id: req.workspace_id,
            provider: req.provider.into(),
            acp_agent_id: req.acp_agent_id,
            model: req.model,
            effort: req.effort.map(Into::into),
            fast_mode: req.fast_mode,
            mode: req.mode.into(),
            mode_exact: true,
            profile_id: None,
            worktree: req.worktree,
            base_ref: None,
            archive_on_finish: req.archive_on_finish,
            background: false,
        });
        self.inner.create_schedule(
            &req.host_id,
            req.name,
            req.cron_expr,
            req.timezone,
            req.prompt,
            target,
            req.max_runs,
        );
    }

    pub fn create_agent_heartbeat_schedule(
        &self,
        host_id: String,
        agent_id: String,
        name: String,
        cron_expr: String,
        prompt: String,
        max_runs: Option<u32>,
    ) {
        self.inner.create_schedule(
            &host_id,
            name,
            cron_expr,
            None,
            prompt,
            ScheduleTarget::ExistingAgent { agent_id },
            max_runs,
        );
    }

    pub fn pause_schedule(&self, host_id: String, schedule_id: String) {
        self.inner.pause_schedule(&host_id, &schedule_id);
    }

    pub fn resume_schedule(&self, host_id: String, schedule_id: String) {
        self.inner.resume_schedule(&host_id, &schedule_id);
    }

    pub fn run_schedule_once(&self, host_id: String, schedule_id: String) {
        self.inner.run_schedule_once(&host_id, &schedule_id);
    }

    pub fn delete_schedule(&self, host_id: String, schedule_id: String) {
        self.inner.delete_schedule(&host_id, &schedule_id);
    }

    pub fn fetch_schedule_runs(&self, host_id: String, schedule_id: String, limit: Option<u32>) {
        self.inner
            .fetch_schedule_runs(&host_id, &schedule_id, limit);
    }

    pub fn fetch_schedule_runs_confirmed(
        &self,
        host_id: String,
        schedule_id: String,
        limit: Option<u32>,
    ) -> Result<Vec<FfiScheduleRunRecord>, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let schedule_id = harmony_parity::normalize_required_id(&schedule_id, "schedule_id")?;
        self.rpc_vec(
            self.inner
                .fetch_schedule_runs_confirmed(&host_id, &schedule_id, limit),
        )
    }

    pub fn schedule_runs(&self, host_id: String, schedule_id: String) -> Vec<FfiScheduleRunRecord> {
        ffi_vec(self.inner.schedule_runs(&host_id, &schedule_id))
    }

    // --- Zero-Server E2EE Cloud Sync (GitHub Device Flow + Secret Gist) ---

    pub fn cloud_sync_status(&self) -> FfiCloudSyncStatus {
        self.inner.cloud_sync_status().into()
    }

    pub fn cloud_sync_generate_passphrase(&self) -> String {
        self.inner.cloud_sync_generate_passphrase()
    }

    pub fn cloud_sync_set_server_url(
        &self,
        server_url: Option<String>,
    ) -> Result<FfiCloudSyncStatus, FfiOrbitError> {
        ffi_res(self.inner.cloud_sync_set_server_url(server_url))
    }

    pub fn cloud_sync_set_auto_sync(
        &self,
        enabled: bool,
    ) -> Result<FfiCloudSyncStatus, FfiOrbitError> {
        ffi_res(self.inner.cloud_sync_set_auto_sync(enabled))
    }

    pub fn cloud_sync_start_auth_flow(
        &self,
        provider: FfiCloudAuthProvider,
        server_url_override: Option<String>,
    ) -> Result<FfiCloudAuthFlowStart, FfiOrbitError> {
        ffi_res(
            self.inner
                .cloud_sync_start_auth_flow(provider.into(), server_url_override),
        )
    }

    pub fn cloud_sync_poll_auth_flow(
        &self,
        flow_id: String,
        poll_secret: String,
        server_url_override: Option<String>,
    ) -> Result<FfiCloudSyncDevicePoll, FfiOrbitError> {
        ffi_res(
            self.inner
                .cloud_sync_poll_auth_flow(&flow_id, &poll_secret, server_url_override),
        )
    }

    pub fn cloud_sync_unlock_with_passphrase(
        &self,
        passphrase: String,
    ) -> Result<FfiCloudSyncResult, FfiOrbitError> {
        ffi_res(self.inner.cloud_sync_unlock_with_passphrase(&passphrase))
    }

    pub fn cloud_sync_now(&self) -> Result<FfiCloudSyncResult, FfiOrbitError> {
        ffi_res(self.inner.cloud_sync_now())
    }

    pub fn cloud_sync_export_device_link_uri(&self) -> Result<String, FfiOrbitError> {
        self.inner.cloud_sync_export_device_link_uri().map_err(ffi_err)
    }

    pub fn cloud_sync_import_device_link_uri(
        &self,
        uri: String,
    ) -> Result<FfiCloudSyncResult, FfiOrbitError> {
        ffi_res(self.inner.cloud_sync_import_device_link_uri(&uri))
    }

    pub fn cloud_sync_enable_manual_passphrase(
        &self,
        passphrase: String,
    ) -> Result<FfiCloudSyncStatus, FfiOrbitError> {
        ffi_res(self.inner.cloud_sync_enable_manual_passphrase(&passphrase))
    }

    pub fn cloud_sync_set_manual_passphrase_mode(
        &self,
        require_manual: bool,
    ) -> Result<FfiCloudSyncStatus, FfiOrbitError> {
        ffi_res(
            self.inner
                .cloud_sync_set_manual_passphrase_mode(require_manual),
        )
    }

    pub fn cloud_sync_logout(
        &self,
        clear_local_hosts: bool,
    ) -> Result<FfiCloudSyncStatus, FfiOrbitError> {
        ffi_res(self.inner.cloud_sync_logout(clear_local_hosts))
    }

    pub fn cloud_sync_get_preferences_json(&self) -> String {
        serde_json::to_string(&self.inner.cloud_sync_get_preferences())
            .unwrap_or_else(|_| "{}".to_string())
    }

    pub fn cloud_sync_update_preferences_json(
        &self,
        patch_json: String,
    ) -> Result<(), FfiOrbitError> {
        let patch = ffi_from_json!(
            &patch_json,
            HashMap<String, serde_json::Value>,
            "preferences patch JSON"
        )?;
        self.inner.cloud_sync_update_preferences(patch).map_err(ffi_err)
    }

    // --- Native Mobile Background Push (APNs / FCM / HarmonyOS Push Kit) ---

    pub fn register_push_device(
        &self,
        host_id: String,
        req: FfiRegisterPushDeviceRequest,
    ) -> Result<FfiPushDevicesSnapshot, FfiOrbitError> {
        ffi_res(self.inner.register_push_device_blocking(&host_id, req.into()))
    }

    pub fn unregister_push_device(
        &self,
        host_id: String,
        device_id: String,
    ) -> Result<FfiPushDevicesSnapshot, FfiOrbitError> {
        ffi_res(
            self.inner
                .unregister_push_device_blocking(&host_id, &device_id),
        )
    }

    pub fn list_push_devices(
        &self,
        host_id: String,
    ) -> Result<FfiPushDevicesSnapshot, FfiOrbitError> {
        ffi_res(self.inner.list_push_devices_blocking(&host_id))
    }

    // --- Conditional Timers ---

    pub fn list_conditional_timers(
        &self,
        host_id: String,
        agent_id: Option<String>,
        include_resolved: bool,
    ) -> Result<Vec<FfiConditionalTimerRecord>, FfiOrbitError> {
        self.rpc_vec(self.inner.list_conditional_timers_on_host(
            &host_id,
            agent_id,
            include_resolved,
        ))
    }

    pub fn cancel_conditional_timer(
        &self,
        host_id: String,
        timer_id: String,
    ) -> Result<FfiConditionalTimerRecord, FfiOrbitError> {
        self.rpc(
            self.inner
                .cancel_conditional_timer_on_host(&host_id, &timer_id),
        )
    }

    pub fn fire_conditional_timer_now(
        &self,
        host_id: String,
        timer_id: String,
    ) -> Result<FfiConditionalTimerRecord, FfiOrbitError> {
        self.rpc(
            self.inner
                .fire_conditional_timer_now_on_host(&host_id, &timer_id),
        )
    }

    // --- Goals & Monitors ---

    pub fn list_goal_runs(
        &self,
        host_id: String,
        agent_id: Option<String>,
    ) -> Result<Vec<FfiGoalRunRecord>, FfiOrbitError> {
        self.rpc_vec(self.inner.list_goal_runs_on_host(&host_id, agent_id))
    }

    pub fn control_goal_run(
        &self,
        host_id: String,
        goal_id: String,
        action: FfiGoalControlAction,
    ) -> Result<FfiGoalRunRecord, FfiOrbitError> {
        self.rpc(self.inner.control_goal_run_on_host(ControlGoalRunRequest {
            host_id,
            goal_id,
            action: action.into(),
        }))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_goal_run(
        &self,
        host_id: String,
        goal_id: String,
        objective: Option<String>,
        criteria: Option<Vec<String>>,
        verify_command: Option<String>,
        clear_verify_command: bool,
        max_iterations: Option<u32>,
        max_duration_secs: Option<u64>,
    ) -> Result<FfiGoalRunRecord, FfiOrbitError> {
        let verify_command = if clear_verify_command {
            Some(None)
        } else {
            verify_command.map(Some)
        };
        self.rpc(self.inner.update_goal_run_on_host(UpdateGoalRunRequest {
            host_id,
            goal_id,
            objective,
            criteria,
            verify_command,
            max_iterations,
            max_duration_secs,
        }))
    }

    pub fn list_monitor_watches(
        &self,
        host_id: String,
        agent_id: Option<String>,
    ) -> Result<Vec<FfiMonitorWatchRecord>, FfiOrbitError> {
        self.rpc_vec(self.inner.list_monitor_watches_on_host(&host_id, agent_id))
    }

    pub fn stop_monitor_watch(
        &self,
        host_id: String,
        monitor_id: String,
    ) -> Result<FfiMonitorWatchRecord, FfiOrbitError> {
        self.rpc(
            self.inner
                .stop_monitor_watch_on_host(StopMonitorWatchRequest {
                    host_id,
                    monitor_id,
                }),
        )
    }

    // --- Workflows (Batch CSV, DAG, Best-of-N) ---

    pub fn list_workflow_runs(
        &self,
        host_id: String,
        include_completed: bool,
    ) -> Result<Vec<FfiWorkflowRunRecord>, FfiOrbitError> {
        self.rpc_vec(
            self.inner
                .list_workflow_runs_on_host(&host_id, include_completed),
        )
    }

    pub fn cancel_workflow_run(
        &self,
        host_id: String,
        run_id: String,
    ) -> Result<FfiWorkflowRunRecord, FfiOrbitError> {
        self.rpc(
            self.inner
                .cancel_workflow_run_on_host(CancelWorkflowRunRequest { host_id, run_id }),
        )
    }

    // --- Usage Insights & Live Context Occupancy ---

    pub fn get_usage_insights(
        &self,
        host_id: String,
        days: u32,
    ) -> Result<FfiUsageInsightsSnapshot, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        self.rpc(
            self.inner
                .get_usage_insights_on_host(&host_id, days.clamp(1, 90)),
        )
    }

    pub fn get_context_occupancy(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<FfiContextOccupancyBreakdown, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let agent_id = harmony_parity::normalize_required_id(&agent_id, "agent_id")?;
        self.rpc(
            self.inner
                .get_context_occupancy_on_host(&host_id, &agent_id),
        )
    }

    // --- Mobile Push Token Registration Bridge ---

    pub fn register_push_token(
        &self,
        platform: String,
        token: String,
    ) -> Result<FfiPushRegistrationStatus, FfiOrbitError> {
        ffi_res(self.inner.register_push_token(platform, token))
    }

    pub fn unregister_push_token(&self, platform: String) -> Result<(), FfiOrbitError> {
        self.inner.unregister_push_token(platform).map_err(ffi_err)
    }

    pub fn push_registration_status(&self) -> FfiPushRegistrationStatus {
        self.inner.push_registration_status().into()
    }
}
