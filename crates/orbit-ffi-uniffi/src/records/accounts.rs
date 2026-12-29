#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiAccountIsolationKind {
    EnvDir,
    GcpAdc,
    ApiKey,
    SingleHostUnsupported,
    WrapperPinnedUnsupported,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiAccountSlotAuthState {
    Ready,
    Unauthenticated,
    AuthRequired,
    Cooldown,
    Exhausted,
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiAccountFailoverMode {
    Manual,
    AutoAfterOptIn,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiAccountSelectionStrategy {
    DefaultSlot,
    LeastUsedWeekly,
    SoonestReset,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiAccountSlotSchedulingRole {
    Auto,
    Standby,
    Paused,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiConversationFailoverStatus {
    Idle,
    BurstBackoff,
    OfferAvailable,
    Switching,
    PausedPartialTurn,
    DeliveryUncertain,
    AllExhausted,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiProviderLoginMethodOption {
    pub id: String,
    pub label: String,
    pub isolation_kind: FfiAccountIsolationKind,
    pub accepts_code_input: bool,
    pub requires_plugin: Option<String>,
    pub is_custom: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiProviderMultiAccountCapability {
    pub provider: FfiProviderKind,
    pub supported: bool,
    pub max_slots: u8,
    pub isolation_kind: FfiAccountIsolationKind,
    pub supported_isolation_kinds: Vec<FfiAccountIsolationKind>,
    pub reason: Option<String>,
    pub alternatives: Vec<String>,
    pub login_methods: Vec<FfiProviderLoginMethodOption>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiProviderAccountSlot {
    pub slot_id: String,
    pub provider: FfiProviderKind,
    pub label: String,
    pub isolation_kind: FfiAccountIsolationKind,
    pub account_email: Option<String>,
    pub is_system_default: bool,
    pub principal_hash: Option<String>,
    pub is_default: bool,
    pub auth_state: FfiAccountSlotAuthState,
    pub cooldown_until_ms: Option<i64>,
    pub created_at_ms: i64,
    pub last_used_at_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiFailoverCandidateSummary {
    pub slot_id: String,
    pub label: String,
    pub remaining_percent: Option<f32>,
    pub resets_at_rfc3339: Option<String>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiConversationFailoverState {
    pub agent_id: String,
    pub provider: FfiProviderKind,
    pub current_slot_id: Option<String>,
    pub status: FfiConversationFailoverStatus,
    pub epoch: u64,
    pub generation: u64,
    pub burst_retries: u8,
    pub pending_msg_id: Option<String>,
    pub pending_switch_slot_id: Option<String>,
    pub candidates: Vec<FfiFailoverCandidateSummary>,
    pub earliest_reset_at_rfc3339: Option<String>,
    pub partial_turn_summary: Option<String>,
    pub detail: Option<String>,
    pub default_credential_changed: bool,
    pub detected_default_account: Option<String>,
    pub updated_at_rfc3339: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiAccountFailoverPolicy {
    pub mode: FfiAccountFailoverMode,
    pub opt_in_confirmed: bool,
    pub max_burst_retries: u8,
    pub spare_probe_interval_secs: u64,
    pub new_session_strategy: FfiAccountSelectionStrategy,
    pub slot_roles: HashMap<String, FfiAccountSlotSchedulingRole>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiAccountSlotsSnapshot {
    pub slots: Vec<FfiProviderAccountSlot>,
    pub capabilities: Vec<FfiProviderMultiAccountCapability>,
    pub policy: FfiAccountFailoverPolicy,
    pub active_failovers: Vec<FfiConversationFailoverState>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiSessionUsage {
    pub agent_id: String,
    pub turns: u64,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub estimated_cost_usd: f64,
    pub cache_savings_usd: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiTurnTelemetry {
    pub output_tps: Option<f64>,
    pub ttft_ms: Option<u64>,
    pub active_generation_ms: u64,
    pub total_duration_ms: u64,
    pub steps: u32,
    pub model_duration_ms: u64,
    pub tool_duration_ms: u64,
    pub ttft_sum_ms: u64,
    pub ttft_samples: u32,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub timed_output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub last_call_cache_hit_pct: Option<u8>,
    pub cache_reset_count: u32,
    pub estimated_cost_usd: f64,
    pub cost_is_official: bool,
    pub is_streaming: bool,
    pub is_estimated: bool,
    pub model: Option<String>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiSessionTelemetryStats {
    pub turns: u64,
    pub steps: u64,
    pub model_duration_ms: u64,
    pub tool_duration_ms: u64,
    pub active_generation_ms: u64,
    pub ttft_sum_ms: u64,
    pub ttft_samples: u64,
    pub output_tps: Option<f64>,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub cache_hit_pct: Option<u8>,
    pub latest_cache_hit_pct: Option<u8>,
    pub cache_reset_count: u64,
    pub cost_usd: f64,
    pub cache_savings_usd: f64,
    pub cost_is_official: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiSessionTelemetrySnapshot {
    pub agent_id: String,
    pub last_turn: Option<FfiTurnTelemetry>,
    pub session_usage: FfiSessionUsage,
    pub session_stats: FfiSessionTelemetryStats,
}
