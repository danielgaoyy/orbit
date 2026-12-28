#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiShellRiskLevel {
    Low,
    Medium,
    High,
    Critical,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiNotificationActionsMode {
    ApproveDenyOpen,
    OpenToReviewOnly,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiParsedNotificationAction {
    Approve,
    Deny,
    Open,
    Dismissed,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPermissionSafetyVerdict {
    pub risk_level: FfiShellRiskLevel,
    pub is_plan_approval: bool,
    pub human_only: bool,
    pub batch_eligible: bool,
    pub allow_always_safe: bool,
    pub notification_actions_mode: FfiNotificationActionsMode,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiParsedQuotaWindowLabel {
    pub raw_label: String,
    pub group: Option<String>,
    pub group_rank: u32,
    pub kind: String,
    pub fallback_label: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiParsedHermesSlot {
    pub pool: String,
    pub credential_id: String,
}
