use orbit_client_core::app_core::{PushDevicesSnapshotView, RegisterPushDeviceRequest};
use orbit_client_core::cloud_sync::{
    CloudSyncDevicePollStatus, CloudSyncDevicePollView, CloudSyncResultView, CloudSyncState,
    CloudSyncStatusView, GitHubDeviceFlowStartView,
};
use orbit_protocol::{PushDeviceRecord, PushPlatform, PushPreferences};

use crate::*;

impl From<orbit_protocol::UsageDailyPoint> for FfiUsageDailyPoint {
    fn from(v: orbit_protocol::UsageDailyPoint) -> Self {
        Self {
            date: v.date,
            input_tokens: v.input_tokens,
            output_tokens: v.output_tokens,
            cache_read_tokens: v.cache_read_tokens,
            cache_write_tokens: v.cache_write_tokens,
            cost_usd: v.cost_usd,
            turns: v.turns,
        }
    }
}

impl From<orbit_protocol::UsageModelBreakdown> for FfiUsageModelBreakdown {
    fn from(v: orbit_protocol::UsageModelBreakdown) -> Self {
        Self {
            provider: v.provider,
            model: v.model,
            input_tokens: v.input_tokens,
            output_tokens: v.output_tokens,
            cache_read_tokens: v.cache_read_tokens,
            cache_write_tokens: v.cache_write_tokens,
            cost_usd: v.cost_usd,
            turns: v.turns,
        }
    }
}

impl From<orbit_protocol::UsageProjectBreakdown> for FfiUsageProjectBreakdown {
    fn from(v: orbit_protocol::UsageProjectBreakdown) -> Self {
        Self {
            workspace_cwd: v.workspace_cwd,
            cost_usd: v.cost_usd,
            total_tokens: v.total_tokens,
            turns: v.turns,
        }
    }
}

impl From<orbit_protocol::QuotaDepletionForecast> for FfiQuotaDepletionForecast {
    fn from(v: orbit_protocol::QuotaDepletionForecast) -> Self {
        Self {
            provider: v.provider,
            account_slot_id: v.account_slot_id,
            window_label: v.window_label,
            remaining_percent: v.remaining_percent,
            burn_rate_pct_per_hour: v.burn_rate_pct_per_hour,
            estimated_depletion_secs: v.estimated_depletion_secs,
            resets_in_secs: v.resets_in_secs,
            likely_to_exhaust_before_reset: v.likely_to_exhaust_before_reset,
        }
    }
}

impl From<orbit_protocol::UsageInsightsSnapshot> for FfiUsageInsightsSnapshot {
    fn from(v: orbit_protocol::UsageInsightsSnapshot) -> Self {
        Self {
            days: v.days,
            total_cost_usd: v.total_cost_usd,
            total_cache_savings_usd: v.total_cache_savings_usd,
            total_input_tokens: v.total_input_tokens,
            total_output_tokens: v.total_output_tokens,
            total_cache_read_tokens: v.total_cache_read_tokens,
            total_cache_write_tokens: v.total_cache_write_tokens,
            total_turns: v.total_turns,
            daily: v.daily.into_iter().map(Into::into).collect(),
            by_model: v.by_model.into_iter().map(Into::into).collect(),
            by_project: v.by_project.into_iter().map(Into::into).collect(),
            forecasts: v.forecasts.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<orbit_protocol::ContextSegment> for FfiContextSegment {
    fn from(v: orbit_protocol::ContextSegment) -> Self {
        Self {
            category: v.category,
            label: v.label,
            tokens: v.tokens,
            percent: v.percent,
        }
    }
}

impl From<orbit_protocol::ContextOccupancyLevel> for FfiContextOccupancyLevel {
    fn from(v: orbit_protocol::ContextOccupancyLevel) -> Self {
        match v {
            orbit_protocol::ContextOccupancyLevel::Normal => Self::Normal,
            orbit_protocol::ContextOccupancyLevel::Warning => Self::Warning,
            orbit_protocol::ContextOccupancyLevel::Critical => Self::Critical,
        }
    }
}

impl From<orbit_protocol::ContextOccupancyBreakdown> for FfiContextOccupancyBreakdown {
    fn from(v: orbit_protocol::ContextOccupancyBreakdown) -> Self {
        let level = orbit_protocol::ContextOccupancyLevel::from_percent(v.occupancy_percent);
        Self {
            agent_id: v.agent_id,
            model: v.model,
            context_window_tokens: v.context_window_tokens,
            total_used_tokens: v.total_used_tokens,
            occupancy_percent: v.occupancy_percent,
            level: level.into(),
            segments: v.segments.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<PushPlatform> for FfiPushPlatform {
    fn from(v: PushPlatform) -> Self {
        match v {
            PushPlatform::Apns => Self::Apns,
            PushPlatform::Fcm => Self::Fcm,
            PushPlatform::HarmonyPushKit => Self::HarmonyPushKit,
        }
    }
}

impl From<FfiPushPlatform> for PushPlatform {
    fn from(v: FfiPushPlatform) -> Self {
        match v {
            FfiPushPlatform::Apns => Self::Apns,
            FfiPushPlatform::Fcm => Self::Fcm,
            FfiPushPlatform::HarmonyPushKit => Self::HarmonyPushKit,
        }
    }
}

impl From<FfiRegisterPushDeviceRequest> for RegisterPushDeviceRequest {
    fn from(v: FfiRegisterPushDeviceRequest) -> Self {
        Self {
            device_id: v.device_id,
            platform: v.platform.into(),
            device_name: v.device_name,
            device_token: v.device_token,
            live_activity_token: v.live_activity_token,
            sandbox: v.sandbox,
        }
    }
}

impl From<PushDeviceRecord> for FfiPushDeviceRecord {
    fn from(v: PushDeviceRecord) -> Self {
        Self {
            device_id: v.device_id,
            platform: v.platform.into(),
            device_name: v.device_name,
            masked_token: v.masked_token,
            sandbox: v.sandbox,
            enabled: v.enabled,
            last_delivered_at_ms: v.last_delivered_at_ms,
            last_error: v.last_error,
            registered_at_ms: v.registered_at_ms,
            updated_at_ms: v.updated_at_ms,
        }
    }
}

impl From<PushPreferences> for FfiPushPreferences {
    fn from(v: PushPreferences) -> Self {
        Self {
            enabled: v.enabled,
            notify_permission_required: v.notify_permission_required,
            notify_turn_completed: v.notify_turn_completed,
            notify_agent_error: v.notify_agent_error,
            notify_goal_finished: v.notify_goal_finished,
            notify_timer_fired: v.notify_timer_fired,
            include_message_preview: v.include_message_preview,
            quiet_hours_enabled: v.quiet_hours_enabled,
            quiet_start_hour: v.quiet_start_hour,
            quiet_end_hour: v.quiet_end_hour,
            push_gateway_url: v.push_gateway_url,
            has_gateway_auth_token: v.has_gateway_auth_token,
        }
    }
}

impl From<PushDevicesSnapshotView> for FfiPushDevicesSnapshot {
    fn from(v: PushDevicesSnapshotView) -> Self {
        Self {
            devices: v.devices.into_iter().map(Into::into).collect(),
            preferences: v.preferences.into(),
        }
    }
}

impl From<CloudSyncState> for FfiCloudSyncState {
    fn from(v: CloudSyncState) -> Self {
        match v {
            CloudSyncState::SignedOut => Self::SignedOut,
            CloudSyncState::Locked => Self::Locked,
            CloudSyncState::Ready => Self::Ready,
            CloudSyncState::Syncing => Self::Syncing,
            CloudSyncState::Error => Self::Error,
        }
    }
}

impl From<CloudSyncDevicePollStatus> for FfiCloudSyncDevicePollStatus {
    fn from(v: CloudSyncDevicePollStatus) -> Self {
        match v {
            CloudSyncDevicePollStatus::Pending => Self::Pending,
            CloudSyncDevicePollStatus::SlowDown => Self::SlowDown,
            CloudSyncDevicePollStatus::Authorized => Self::Authorized,
            CloudSyncDevicePollStatus::Expired => Self::Expired,
            CloudSyncDevicePollStatus::Denied => Self::Denied,
        }
    }
}

impl From<CloudSyncStatusView> for FfiCloudSyncStatus {
    fn from(v: CloudSyncStatusView) -> Self {
        Self {
            state: v.state.into(),
            provider: v.provider,
            github_oauth_configured: v.github_oauth_configured,
            github_client_id_override: v.github_client_id_override,
            account_login: v.account_login,
            account_name: v.account_name,
            account_avatar_url: v.account_avatar_url,
            gist_id: v.gist_id,
            gist_html_url: v.gist_html_url,
            remote_vault_exists: v.remote_vault_exists,
            auto_sync_enabled: v.auto_sync_enabled,
            instant_unlock_enabled: v.instant_unlock_enabled,
            last_synced_at_ms: v.last_synced_at_ms,
            last_vault_revision: v.last_vault_revision,
            synced_host_count: v.synced_host_count,
            synced_project_count: v.synced_project_count,
            last_error: v.last_error,
        }
    }
}

impl From<GitHubDeviceFlowStartView> for FfiGitHubDeviceFlowStart {
    fn from(v: GitHubDeviceFlowStartView) -> Self {
        Self {
            device_code: v.device_code,
            user_code: v.user_code,
            verification_uri: v.verification_uri,
            expires_in_secs: v.expires_in_secs,
            interval_secs: v.interval_secs,
        }
    }
}

impl From<CloudSyncDevicePollView> for FfiCloudSyncDevicePoll {
    fn from(v: CloudSyncDevicePollView) -> Self {
        Self {
            status: v.status.into(),
            interval_secs: v.interval_secs,
            error: v.error,
            sync_status: v.sync_status.map(Into::into),
        }
    }
}

impl From<CloudSyncResultView> for FfiCloudSyncResult {
    fn from(v: CloudSyncResultView) -> Self {
        Self {
            hosts_added: v.hosts_added,
            hosts_updated: v.hosts_updated,
            hosts_removed: v.hosts_removed,
            projects_added: v.projects_added,
            projects_updated: v.projects_updated,
            projects_removed: v.projects_removed,
            preferences_updated: v.preferences_updated,
            pushed_remote: v.pushed_remote,
            vault_revision: v.vault_revision,
            synced_at_ms: v.synced_at_ms,
            gist_html_url: v.gist_html_url,
        }
    }
}
