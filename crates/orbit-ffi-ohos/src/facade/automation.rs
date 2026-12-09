use super::{
    OhosCoreFacade, from_json, from_json_ctx, opt_trimmed, parse_effort_opt, parse_mode_str,
    parse_provider_str,
};
use crate::dto::{OhosCreateSchedulePayload, OhosUpdateSchedulePayload};
use orbit_client_core::contract::{
    CancelWorkflowRunRequest, ControlGoalRunRequest, StartDagWorkflowRequest, StartGoalRunRequest,
    StartMonitorWatchRequest, StopMonitorWatchRequest, UpdateGoalRunRequest,
};
use orbit_protocol::{ScheduleNewAgentConfig, ScheduleTarget};

impl OhosCoreFacade {
    // --- Automations: Schedules, Conditional Timers, Goals, Monitors & Workflows ---

    pub fn create_schedule_json(&self, req_json: &str) -> Result<(), String> {
        let payload: OhosCreateSchedulePayload =
            from_json_ctx(req_json, "create schedule payload")?;
        let target = match opt_trimmed(payload.existing_agent_id) {
            Some(agent_id) => ScheduleTarget::ExistingAgent { agent_id },
            None => ScheduleTarget::NewAgent(ScheduleNewAgentConfig {
                cwd: if payload.cwd.trim().is_empty() {
                    "~".to_string()
                } else {
                    payload.cwd
                },
                workspace_id: payload.workspace_id,
                provider: parse_provider_str(&payload.provider),
                acp_agent_id: payload.acp_agent_id,
                model: payload.model,
                effort: parse_effort_opt(payload.effort.as_deref()),
                fast_mode: payload.fast_mode,
                mode: parse_mode_str(&payload.mode),
                mode_exact: true,
                profile_id: None,
                worktree: payload.worktree,
                base_ref: payload.base_ref,
                archive_on_finish: payload.archive_on_finish,
                background: payload.background,
            }),
        };
        self.inner.create_schedule(
            &payload.host_id,
            payload.name,
            payload.cron_expr,
            payload.timezone,
            payload.prompt,
            target,
            payload.max_runs,
        );
        Ok(())
    }

    pub fn update_schedule_json(&self, req_json: &str) -> Result<(), String> {
        let payload: OhosUpdateSchedulePayload =
            from_json_ctx(req_json, "update schedule payload")?;
        self.inner.update_schedule(
            &payload.host_id,
            &payload.schedule_id,
            payload.name,
            payload.cron_expr,
            payload.timezone,
            payload.prompt,
            payload.max_runs,
            payload.archive_on_finish,
        );
        Ok(())
    }

    ohos_forward! {
        pub fn pause_schedule(&self, host_id: &str, schedule_id: &str) => self.inner.pause_schedule(host_id, schedule_id);
        pub fn resume_schedule(&self, host_id: &str, schedule_id: &str) => self.inner.resume_schedule(host_id, schedule_id);
        pub fn run_schedule_once(&self, host_id: &str, schedule_id: &str) => self.inner.run_schedule_once(host_id, schedule_id);
        pub fn delete_schedule(&self, host_id: &str, schedule_id: &str) => self.inner.delete_schedule(host_id, schedule_id);
        pub fn fetch_schedule_runs(&self, host_id: &str, schedule_id: &str, limit: Option<u32>) =>
            self.inner.fetch_schedule_runs(host_id, schedule_id, limit);
    }

    ohos_sync_json! {
        pub fn schedule_runs_json(&self, host_id: &str, schedule_id: &str) =>
            self.inner.schedule_runs(host_id, schedule_id);
    }

    ohos_rpc_json! {
        pub fn list_conditional_timers_json(&self, host_id: &str, agent_id: Option<String>, include_resolved: bool) =>
            self.inner.list_conditional_timers_on_host(host_id, agent_id, include_resolved);
        pub fn cancel_conditional_timer_json(&self, host_id: &str, timer_id: &str) =>
            self.inner.cancel_conditional_timer_on_host(host_id, timer_id);
        pub fn fire_conditional_timer_now_json(&self, host_id: &str, timer_id: &str) =>
            self.inner.fire_conditional_timer_now_on_host(host_id, timer_id);
        pub fn list_goal_runs_json(&self, host_id: &str, agent_id: Option<String>) =>
            self.inner.list_goal_runs_on_host(host_id, agent_id);
        pub fn list_monitor_watches_json(&self, host_id: &str, agent_id: Option<String>) =>
            self.inner.list_monitor_watches_on_host(host_id, agent_id);
        pub fn list_workflow_runs_json(&self, host_id: &str, include_completed: bool) =>
            self.inner.list_workflow_runs_on_host(host_id, include_completed);
        pub fn cancel_timer_json(&self, host_id: String, timer_id: String) =>
            self.inner.cancel_conditional_timer_on_host(&host_id, &timer_id);
    }

    ohos_req_rpc_json! {
        pub fn control_goal_run_json(&self, req_json: &str): ControlGoalRunRequest, "ControlGoalRunRequest" =>
            |req| self.inner.control_goal_run_on_host(req);
        pub fn update_goal_run_json(&self, req_json: &str): UpdateGoalRunRequest, "UpdateGoalRunRequest" =>
            |req| self.inner.update_goal_run_on_host(req);
        pub fn stop_monitor_watch_json(&self, req_json: &str): StopMonitorWatchRequest, "StopMonitorWatchRequest" =>
            |req| self.inner.stop_monitor_watch_on_host(req);
        pub fn cancel_workflow_run_json(&self, req_json: &str): CancelWorkflowRunRequest, "CancelWorkflowRunRequest" =>
            |req| self.inner.cancel_workflow_run_on_host(req);
        pub fn start_goal_json(&self, req_json: String): StartGoalRunRequest =>
            |req| self.inner.start_goal_run_on_host(req);
        pub fn create_monitor_json(&self, req_json: String): StartMonitorWatchRequest =>
            |req| self.inner.start_monitor_watch_on_host(req);
        pub fn start_workflow_json(&self, req_json: String): StartDagWorkflowRequest =>
            |req| self.inner.start_dag_workflow_on_host(req);
    }

    pub fn create_timer_json(
        &self,
        host_id: String,
        agent_id: String,
        duration_seconds: u64,
        prompt: String,
        condition_json: String,
    ) -> Result<String, String> {
        self.rpc_json(self.inner.create_conditional_timer_on_host(
            &host_id,
            &agent_id,
            duration_seconds,
            prompt,
            from_json(&condition_json)?,
        ))
    }
}
