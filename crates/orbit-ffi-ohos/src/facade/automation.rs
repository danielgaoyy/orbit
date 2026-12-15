use super::{
    OhosCoreFacade, from_json, from_json_ctx, opt_trimmed, parse_effort_opt, parse_mode_str,
    parse_provider_str,
};
use crate::dto::{OhosCreateSchedulePayload, OhosUpdateSchedulePayload};
use orbit_client_core::contract::{
    CancelWorkflowRunRequest, ControlGoalRunRequest, StartDagWorkflowRequest, StartGoalRunRequest,
    StartMonitorWatchRequest, StopMonitorWatchRequest, UpdateGoalRunRequest,
};
use orbit_protocol::{MonitorKind, ScheduleNewAgentConfig, ScheduleTarget};

impl OhosCoreFacade {
    // --- Automations: Schedules, Conditional Timers, Goals, Monitors & Workflows ---

    pub fn create_schedule_json(&self, req_json: &str) -> Result<(), String> {
        let mut payload: OhosCreateSchedulePayload =
            from_json_ctx(req_json, "create schedule payload")?;
        let target = schedule_target(&mut payload);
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

    pub fn create_schedule_confirmed_json(&self, req_json: &str) -> Result<String, String> {
        let mut payload: OhosCreateSchedulePayload =
            from_json_ctx(req_json, "create schedule payload")?;
        let target = schedule_target(&mut payload);
        self.rpc_json(self.inner.create_schedule_confirmed(
            &payload.host_id,
            payload.name,
            payload.cron_expr,
            payload.timezone,
            payload.prompt,
            target,
            payload.max_runs,
        ))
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
        pub fn start_workflow_json(&self, req_json: String): StartDagWorkflowRequest =>
            |req| self.inner.start_dag_workflow_on_host(req);
    }

    pub fn create_monitor_json(&self, req_json: String) -> Result<String, String> {
        let req = parse_monitor_request(&req_json)?;
        self.rpc_json(self.inner.start_monitor_watch_on_host(req))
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

fn schedule_target(payload: &mut OhosCreateSchedulePayload) -> ScheduleTarget {
    match opt_trimmed(payload.existing_agent_id.take()) {
        Some(agent_id) => ScheduleTarget::ExistingAgent { agent_id },
        None => ScheduleTarget::NewAgent(ScheduleNewAgentConfig {
            cwd: if payload.cwd.trim().is_empty() {
                "~".to_string()
            } else {
                std::mem::take(&mut payload.cwd)
            },
            workspace_id: payload.workspace_id.take(),
            provider: parse_provider_str(&payload.provider),
            acp_agent_id: payload.acp_agent_id.take(),
            model: payload.model.take(),
            effort: parse_effort_opt(payload.effort.as_deref()),
            fast_mode: payload.fast_mode,
            mode: parse_mode_str(&payload.mode),
            mode_exact: true,
            profile_id: None,
            worktree: payload.worktree,
            base_ref: payload.base_ref.take(),
            archive_on_finish: payload.archive_on_finish,
            background: payload.background,
        }),
    }
}

#[derive(serde::Deserialize)]
struct MonitorRequest {
    #[serde(flatten)]
    request: StartMonitorWatchRequest,
    #[serde(default)]
    parse_command_line: bool,
}

fn parse_monitor_request(json: &str) -> Result<StartMonitorWatchRequest, String> {
    let MonitorRequest {
        mut request,
        parse_command_line,
    } = from_json(json)?;
    if parse_command_line
        && let MonitorKind::CommandStream { command, args, .. } = &mut request.kind
    {
        let mut words = shell_words::split(command)
            .map_err(|err| format!("Invalid monitor command: {err}"))?
            .into_iter();
        let executable = words
            .next()
            .filter(|word| !word.is_empty())
            .ok_or_else(|| "Monitor command is required".to_string())?;
        *command = executable;
        *args = words.collect();
    }
    Ok(request)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn monitor_command_line_preserves_quoted_arguments() -> Result<(), String> {
        let json = serde_json::json!({
            "host_id": "host",
            "agent_id": "agent",
            "name": "Build log",
            "kind": {"kind": "command_stream", "command": "tail -f 'my build.log'"},
            "parse_command_line": true
        });
        let request = parse_monitor_request(&json.to_string())?;
        assert_eq!(
            request.kind,
            MonitorKind::CommandStream {
                command: "tail".to_string(),
                args: vec!["-f".to_string(), "my build.log".to_string()],
                pattern: None
            }
        );
        Ok(())
    }

    #[test]
    fn monitor_rpc_keeps_explicit_executable_and_arguments() -> Result<(), String> {
        let json = serde_json::json!({
            "host_id": "host",
            "agent_id": "agent",
            "name": "Build log",
            "kind": {"kind": "command_stream", "command": "/my tools/tail", "args": ["my file.log"]}
        });
        let request = parse_monitor_request(&json.to_string())?;
        assert_eq!(
            request.kind,
            MonitorKind::CommandStream {
                command: "/my tools/tail".to_string(),
                args: vec!["my file.log".to_string()],
                pattern: None
            }
        );
        Ok(())
    }
}
