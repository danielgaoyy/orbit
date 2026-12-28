use super::{OhosCoreFacade, from_json_ctx, to_json};
use orbit_client_core::accounts_projection::{
    parse_hermes_slot_id, parse_quota_window_label, resolve_quota_error_key,
};
use orbit_client_core::composer::{extract_goal_criteria_from_plan_markdown, format_loop_cadence};
use orbit_client_core::safety::{
    PermissionSafetyInput, assess_permission_safety, assess_shell_command_risk,
    extract_plan_approval_from_text_or_json, is_hour_in_quiet_window,
    is_potentially_destructive_shell_snippet, parse_notification_action_token,
    resolve_notification_actions_mode, sanitize_notification_text,
};

impl OhosCoreFacade {
    pub fn assess_shell_command_risk(&self, command: &str) -> String {
        assess_shell_command_risk(command).as_str().to_string()
    }

    pub fn assess_permission_safety_json(&self, req_json: &str) -> Result<String, String> {
        let req: PermissionSafetyInput = from_json_ctx(req_json, "permission safety input")?;
        to_json(&assess_permission_safety(&req))
    }

    pub fn is_potentially_destructive_shell_snippet(&self, command: &str) -> bool {
        is_potentially_destructive_shell_snippet(command)
    }

    pub fn resolve_notification_actions_mode(
        &self,
        permission_request_id: Option<&str>,
        is_plan_approval: bool,
        human_only: bool,
        risk_level: Option<&str>,
    ) -> String {
        resolve_notification_actions_mode(
            permission_request_id,
            is_plan_approval,
            human_only,
            risk_level,
        )
        .as_str()
        .to_string()
    }

    pub fn parse_notification_action_token(&self, raw: &str) -> String {
        let parsed = parse_notification_action_token(raw);
        match parsed {
            orbit_client_core::safety::ParsedNotificationAction::Approve => "approve",
            orbit_client_core::safety::ParsedNotificationAction::Deny => "deny",
            orbit_client_core::safety::ParsedNotificationAction::Open => "open",
            orbit_client_core::safety::ParsedNotificationAction::Dismissed => "dismissed",
        }
        .to_string()
    }

    pub fn sanitize_notification_text(&self, raw: &str, max_chars: u32) -> String {
        sanitize_notification_text(raw, max_chars as usize)
    }

    pub fn is_hour_in_quiet_window(&self, hour: i64, start_hour: i64, end_hour: i64) -> bool {
        is_hour_in_quiet_window(
            hour.rem_euclid(24) as i32,
            start_hour.rem_euclid(24) as i32,
            end_hour.rem_euclid(24) as i32,
        )
    }

    pub fn extract_plan_approval_json(
        &self,
        tool_name: &str,
        arguments_json: Option<&str>,
        fallback_text: Option<&str>,
    ) -> Result<Option<String>, String> {
        extract_plan_approval_from_text_or_json(tool_name, arguments_json, fallback_text)
            .map(|p| to_json(&p))
            .transpose()
    }

    pub fn extract_goal_criteria_from_plan_markdown_json(
        &self,
        markdown: &str,
        max_items: u32,
    ) -> Result<String, String> {
        to_json(&extract_goal_criteria_from_plan_markdown(
            markdown,
            max_items as usize,
        ))
    }

    pub fn format_loop_cadence(&self, cron_expr: &str) -> String {
        format_loop_cadence(cron_expr)
    }

    pub fn parse_quota_window_label_json(
        &self,
        provider: &str,
        raw_label: &str,
    ) -> Result<String, String> {
        to_json(&parse_quota_window_label(provider, raw_label))
    }

    pub fn resolve_quota_error_key(&self, raw_error: Option<&str>) -> String {
        resolve_quota_error_key(raw_error).to_string()
    }

    pub fn parse_hermes_slot_id_json(&self, slot_id: &str) -> Result<Option<String>, String> {
        parse_hermes_slot_id(slot_id)
            .map(|p| to_json(&p))
            .transpose()
    }
}
