use orbit_client_core::app_core::{PushDevicesSnapshotView, RegisterPushDeviceRequest};
use orbit_client_core::cloud_sync::{
    CloudAuthFlowStartView, CloudAuthProvider, CloudSyncDevicePollStatus, CloudSyncDevicePollView,
    CloudSyncResultView, CloudSyncState, CloudSyncStatusView,
};
use orbit_protocol::{PushDeviceRecord, PushPlatform, PushPreferences};

use crate::*;

ffi_from_struct!(orbit_protocol::UsageDailyPoint => FfiUsageDailyPoint {
    date, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, cost_usd, turns
});
ffi_from_struct!(orbit_protocol::UsageModelBreakdown => FfiUsageModelBreakdown {
    provider, model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
    cost_usd, turns
});
ffi_from_struct!(orbit_protocol::UsageProjectBreakdown => FfiUsageProjectBreakdown {
    workspace_cwd, cost_usd, total_tokens, turns
});
ffi_from_struct!(orbit_protocol::QuotaDepletionForecast => FfiQuotaDepletionForecast {
    provider, account_slot_id, window_label, remaining_percent, burn_rate_pct_per_hour,
    estimated_depletion_secs, resets_in_secs, likely_to_exhaust_before_reset
});
ffi_from_struct!(orbit_protocol::UsageInsightsSnapshot => FfiUsageInsightsSnapshot {
    days, total_cost_usd, total_cache_savings_usd, total_input_tokens, total_output_tokens,
    total_cache_read_tokens, total_cache_write_tokens, total_turns,
    vec daily, vec by_model, vec by_project, vec forecasts
});
ffi_from_struct!(orbit_protocol::ContextSegment => FfiContextSegment {
    category, label, tokens, percent
});
ffi_from_enum!(orbit_protocol::ContextOccupancyLevel => FfiContextOccupancyLevel {
    Normal, Warning, Critical
});
ffi_from_struct!(orbit_protocol::ContextOccupancyBreakdown => FfiContextOccupancyBreakdown |v| {
    agent_id, model, context_window_tokens, total_used_tokens, occupancy_percent,
    level: orbit_protocol::ContextOccupancyLevel::from_percent(v.occupancy_percent).into(),
    vec segments
});
ffi_bi_enum!(PushPlatform <=> FfiPushPlatform { Apns, Fcm, HarmonyPushKit });
ffi_from_struct!(FfiRegisterPushDeviceRequest => RegisterPushDeviceRequest {
    device_id, platform, device_name, device_token, live_activity_token, sandbox
});
ffi_from_struct!(PushDeviceRecord => FfiPushDeviceRecord {
    device_id, platform, device_name, masked_token, sandbox, enabled,
    last_delivered_at_ms, last_error, registered_at_ms, updated_at_ms
});
ffi_from_struct!(PushPreferences => FfiPushPreferences {
    enabled, notify_permission_required, notify_turn_completed, notify_agent_error,
    notify_goal_finished, notify_timer_fired, include_message_preview, quiet_hours_enabled,
    quiet_start_hour, quiet_end_hour, push_gateway_url, has_gateway_auth_token
});
ffi_from_struct!(PushDevicesSnapshotView => FfiPushDevicesSnapshot { vec devices, preferences });
ffi_bi_enum!(CloudAuthProvider <=> FfiCloudAuthProvider { Github, Google });
ffi_from_enum!(CloudSyncState => FfiCloudSyncState { SignedOut, Locked, Ready, Syncing, Error });
ffi_from_enum!(CloudSyncDevicePollStatus => FfiCloudSyncDevicePollStatus {
    Pending, SlowDown, Authorized, Expired, Denied
});
ffi_from_struct!(CloudSyncStatusView => FfiCloudSyncStatus {
    state, provider, server_configured, server_url_override, effective_server_url,
    auth_provider, account_id, account_login, account_name, account_avatar_url,
    remote_vault_exists, auto_sync_enabled, instant_unlock_enabled, last_synced_at_ms,
    last_vault_revision, synced_host_count, synced_project_count, last_error
});
ffi_from_struct!(CloudAuthFlowStartView => FfiCloudAuthFlowStart {
    flow_id, poll_secret, provider, authorize_url, expires_in_secs, interval_secs
});
ffi_from_struct!(CloudSyncDevicePollView => FfiCloudSyncDevicePoll {
    status, interval_secs, error, opt sync_status
});
ffi_from_struct!(CloudSyncResultView => FfiCloudSyncResult {
    hosts_added, hosts_updated, hosts_removed, projects_added, projects_updated,
    projects_removed, preferences_updated, pushed_remote, vault_revision, synced_at_ms
});
ffi_from_struct!(orbit_protocol::SessionUsage => FfiSessionUsage {
    agent_id, turns, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
    estimated_cost_usd, cache_savings_usd
});
ffi_from_struct!(orbit_protocol::TurnTelemetry => FfiTurnTelemetry {
    output_tps, ttft_ms, active_generation_ms, total_duration_ms, steps,
    model_duration_ms, tool_duration_ms, ttft_sum_ms, ttft_samples, input_tokens,
    output_tokens, timed_output_tokens, cache_read_tokens, cache_write_tokens,
    last_call_cache_hit_pct, cache_reset_count,
    estimated_cost_usd, cost_is_official, is_streaming, is_estimated, model, updated_at_ms
});
ffi_from_struct!(orbit_protocol::SessionTelemetryStats => FfiSessionTelemetryStats {
    turns, steps, model_duration_ms, tool_duration_ms, active_generation_ms,
    ttft_sum_ms, ttft_samples, output_tps, input_tokens, output_tokens,
    cache_read_tokens, cache_write_tokens, cache_hit_pct, latest_cache_hit_pct,
    cache_reset_count, cost_usd, cache_savings_usd, cost_is_official
});
ffi_from_struct!(orbit_protocol::SessionTelemetrySnapshot => FfiSessionTelemetrySnapshot {
    agent_id, opt last_turn, session_usage, session_stats
});
