#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiUsageDailyPoint {
    pub date: String,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub cost_usd: f64,
    pub turns: u32,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiUsageModelBreakdown {
    pub provider: String,
    pub model: String,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub cost_usd: f64,
    pub turns: u32,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiUsageProjectBreakdown {
    pub workspace_cwd: String,
    pub cost_usd: f64,
    pub total_tokens: u64,
    pub turns: u32,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiQuotaDepletionForecast {
    pub provider: String,
    pub account_slot_id: Option<String>,
    pub window_label: String,
    pub remaining_percent: f64,
    pub burn_rate_pct_per_hour: f64,
    pub estimated_depletion_secs: Option<u64>,
    pub resets_in_secs: Option<u64>,
    pub likely_to_exhaust_before_reset: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiUsageInsightsSnapshot {
    pub days: u32,
    pub total_cost_usd: f64,
    pub total_cache_savings_usd: f64,
    pub total_input_tokens: u64,
    pub total_output_tokens: u64,
    pub total_cache_read_tokens: u64,
    pub total_cache_write_tokens: u64,
    pub total_turns: u32,
    pub daily: Vec<FfiUsageDailyPoint>,
    pub by_model: Vec<FfiUsageModelBreakdown>,
    pub by_project: Vec<FfiUsageProjectBreakdown>,
    pub forecasts: Vec<FfiQuotaDepletionForecast>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiContextSegment {
    pub category: String,
    pub label: String,
    pub tokens: u64,
    pub percent: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiContextOccupancyLevel {
    Normal,
    Warning,
    Critical,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiContextOccupancyBreakdown {
    pub agent_id: String,
    pub model: String,
    pub context_window_tokens: u64,
    pub total_used_tokens: u64,
    pub occupancy_percent: f64,
    pub level: FfiContextOccupancyLevel,
    pub segments: Vec<FfiContextSegment>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiPushPlatform {
    Apns,
    Fcm,
    HarmonyPushKit,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiRegisterPushDeviceRequest {
    pub device_id: String,
    pub platform: FfiPushPlatform,
    pub device_name: String,
    pub device_token: String,
    pub sandbox: bool,
    #[uniffi(default = None)]
    pub live_activity_token: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPushDeviceRecord {
    pub device_id: String,
    pub platform: FfiPushPlatform,
    pub device_name: String,
    pub masked_token: String,
    pub sandbox: bool,
    pub enabled: bool,
    pub last_delivered_at_ms: Option<u64>,
    pub last_error: Option<String>,
    pub registered_at_ms: u64,
    pub updated_at_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPushPreferences {
    pub enabled: bool,
    pub notify_permission_required: bool,
    pub notify_turn_completed: bool,
    pub notify_agent_error: bool,
    pub notify_goal_finished: bool,
    pub notify_timer_fired: bool,
    pub include_message_preview: bool,
    pub quiet_hours_enabled: bool,
    pub quiet_start_hour: u8,
    pub quiet_end_hour: u8,
    pub push_gateway_url: Option<String>,
    pub has_gateway_auth_token: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPushDevicesSnapshot {
    pub devices: Vec<FfiPushDeviceRecord>,
    pub preferences: FfiPushPreferences,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiCloudAuthProvider {
    Github,
    Google,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiCloudSyncState {
    SignedOut,
    Locked,
    Ready,
    Syncing,
    Error,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiCloudSyncDevicePollStatus {
    Pending,
    SlowDown,
    Authorized,
    Expired,
    Denied,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiCloudSyncStatus {
    pub state: FfiCloudSyncState,
    pub provider: String,
    pub server_configured: bool,
    pub server_url_override: Option<String>,
    pub effective_server_url: Option<String>,
    pub auth_provider: Option<String>,
    pub account_id: Option<String>,
    pub account_login: Option<String>,
    pub account_name: Option<String>,
    pub account_avatar_url: Option<String>,
    pub remote_vault_exists: bool,
    pub auto_sync_enabled: bool,
    pub instant_unlock_enabled: bool,
    pub last_synced_at_ms: Option<i64>,
    pub last_vault_revision: u64,
    pub synced_host_count: u32,
    pub synced_project_count: u32,
    pub last_error: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiCloudAuthFlowStart {
    pub flow_id: String,
    pub poll_secret: String,
    pub provider: FfiCloudAuthProvider,
    pub authorize_url: String,
    pub expires_in_secs: u64,
    pub interval_secs: u64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiCloudSyncDevicePoll {
    pub status: FfiCloudSyncDevicePollStatus,
    pub interval_secs: Option<u64>,
    pub error: Option<String>,
    pub sync_status: Option<FfiCloudSyncStatus>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiCloudSyncResult {
    pub hosts_added: u32,
    pub hosts_updated: u32,
    pub hosts_removed: u32,
    pub projects_added: u32,
    pub projects_updated: u32,
    pub projects_removed: u32,
    pub preferences_updated: u32,
    pub pushed_remote: bool,
    pub vault_revision: u64,
    pub synced_at_ms: i64,
}
