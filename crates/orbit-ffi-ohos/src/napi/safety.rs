use super::core::OrbitHarmonyCore;
use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::*;

#[napi]
impl OrbitHarmonyCore {
    #[napi]
    pub fn assess_shell_command_risk(&self, command: String) -> String {
        self.facade.assess_shell_command_risk(&command)
    }

    #[napi]
    pub fn assess_permission_safety_json(&self, req_json: String) -> Result<String> {
        self.facade
            .assess_permission_safety_json(&req_json)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn is_potentially_destructive_shell_snippet(&self, command: String) -> bool {
        self.facade
            .is_potentially_destructive_shell_snippet(&command)
    }

    #[napi]
    pub fn resolve_notification_actions_mode(
        &self,
        permission_request_id: Option<String>,
        is_plan_approval: bool,
        human_only: bool,
        risk_level: Option<String>,
    ) -> String {
        self.facade.resolve_notification_actions_mode(
            permission_request_id.as_deref(),
            is_plan_approval,
            human_only,
            risk_level.as_deref(),
        )
    }

    #[napi]
    pub fn parse_notification_action_token(&self, raw: String) -> String {
        self.facade.parse_notification_action_token(&raw)
    }

    #[napi]
    pub fn sanitize_notification_text(&self, raw: String, max_chars: u32) -> String {
        self.facade.sanitize_notification_text(&raw, max_chars)
    }

    #[napi]
    pub fn is_hour_in_quiet_window(&self, hour: i64, start_hour: i64, end_hour: i64) -> bool {
        self.facade
            .is_hour_in_quiet_window(hour, start_hour, end_hour)
    }

    #[napi]
    pub fn extract_plan_approval_json(
        &self,
        tool_name: String,
        arguments_json: Option<String>,
        fallback_text: Option<String>,
    ) -> Result<Option<String>> {
        self.facade
            .extract_plan_approval_json(
                &tool_name,
                arguments_json.as_deref(),
                fallback_text.as_deref(),
            )
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn extract_goal_criteria_from_plan_markdown_json(
        &self,
        markdown: String,
        max_items: u32,
    ) -> Result<String> {
        self.facade
            .extract_goal_criteria_from_plan_markdown_json(&markdown, max_items)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn format_loop_cadence(&self, cron_expr: String) -> String {
        self.facade.format_loop_cadence(&cron_expr)
    }

    #[napi]
    pub fn parse_quota_window_label_json(
        &self,
        provider: String,
        raw_label: String,
    ) -> Result<String> {
        self.facade
            .parse_quota_window_label_json(&provider, &raw_label)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn resolve_quota_error_key(&self, raw_error: Option<String>) -> String {
        self.facade.resolve_quota_error_key(raw_error.as_deref())
    }

    #[napi]
    pub fn parse_hermes_slot_id_json(&self, slot_id: String) -> Result<Option<String>> {
        self.facade
            .parse_hermes_slot_id_json(&slot_id)
            .map_err(Error::from_reason)
    }
}
