//! Wire contracts for Same-Harness Multi-Account Slots (<= 3 per `(HostId, ProviderKind)`),
//! honest per-provider multi-account capability boundaries, and seamless failover coordination.
//!
//! Security & Privacy Invariants:
//! - [`ProviderAccountSlot`] NEVER carries local filesystem paths, OAuth access/refresh tokens,
//!   API key strings, or credential bytes.
//! - Slot IDs (`slot_1`, `slot_2`, `slot_3`, ...) are opaque and strictly monotonic per provider;
//!   deleted IDs are NEVER reused.

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::ProviderKind;

/// Hard upper bound per `(HostId, ProviderKind)` slot pool.
pub const MAX_ACCOUNT_SLOTS_PER_PROVIDER: usize = 3;

/// Label key persisted inside `AgentSummary.labels` binding a running session to an account slot.
pub const LABEL_ACCOUNT_SLOT_ID: &str = "orbit.account_slot_id";
/// Label key persisted inside `AgentSummary.labels` counting seamless in-place switches.
pub const LABEL_ACCOUNT_GENERATION: &str = "orbit.account_generation";
/// Label key persisted inside `AgentSummary.labels` recording auto-routed task role slug.
pub const LABEL_TASK_ROLE: &str = "orbit.task_role";

/// How credentials for an account slot are isolated on disk & at process launch.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AccountIsolationKind {
    #[default]
    EnvDir,
    GcpAdc,
    ApiKey,
    SingleHostUnsupported,
    WrapperPinnedUnsupported,
}

/// Honest per-provider multi-account capability descriptor shown in Settings -> Usage.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderMultiAccountCapability {
    pub provider: ProviderKind,
    pub supported: bool,
    pub max_slots: u8,
    pub isolation_kind: AccountIsolationKind,
    #[serde(default)]
    pub supported_isolation_kinds: Vec<AccountIsolationKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default)]
    pub alternatives: Vec<String>,
}

/// Observed readiness/quota state for an individual account slot.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AccountSlotAuthState {
    Ready,
    Unauthenticated,
    AuthRequired,
    Cooldown,
    Exhausted,
    #[default]
    Unknown,
}

/// Safe public projection of one configured account slot (zero secrets or local paths).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderAccountSlot {
    pub slot_id: String,
    pub provider: ProviderKind,
    pub label: String,
    #[serde(default)]
    pub isolation_kind: AccountIsolationKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub principal_hash: Option<String>,
    #[serde(default)]
    pub is_default: bool,
    #[serde(default)]
    pub auth_state: AccountSlotAuthState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cooldown_until: Option<DateTime<Utc>>,
    pub created_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_used_at: Option<DateTime<Utc>>,
}

/// User preference for when Orbit switches a conversation to a spare account slot.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AccountFailoverMode {
    #[default]
    Manual,
    AutoAfterOptIn,
}

fn accounts_default_burst_retries() -> u8 {
    3
}

fn accounts_default_spare_probe_secs() -> u64 {
    900
}

/// Host-level failover policy persisted inside `$ORBIT_HOME/accounts.json` (`0o600`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AccountFailoverPolicy {
    #[serde(default)]
    pub mode: AccountFailoverMode,
    #[serde(default)]
    pub opt_in_confirmed: bool,
    #[serde(default = "accounts_default_burst_retries")]
    pub max_burst_retries: u8,
    #[serde(default = "accounts_default_spare_probe_secs")]
    pub spare_probe_interval_secs: u64,
}

impl Default for AccountFailoverPolicy {
    fn default() -> Self {
        Self {
            mode: AccountFailoverMode::Manual,
            opt_in_confirmed: false,
            max_burst_retries: accounts_default_burst_retries(),
            spare_probe_interval_secs: accounts_default_spare_probe_secs(),
        }
    }
}

/// State-machine status governing per-conversation quota exhaustion recovery.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConversationFailoverStatus {
    #[default]
    Idle,
    BurstBackoff,
    OfferAvailable,
    Switching,
    PausedPartialTurn,
    DeliveryUncertain,
    AllExhausted,
}

/// Summary of a ready spare account shown in the one-click failover strip.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FailoverCandidateSummary {
    pub slot_id: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remaining_percent: Option<f32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resets_at: Option<DateTime<Utc>>,
}

/// Live per-conversation failover state projected to clients & Stage banner.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ConversationFailoverState {
    pub agent_id: String,
    pub provider: ProviderKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_slot_id: Option<String>,
    #[serde(default)]
    pub status: ConversationFailoverStatus,
    #[serde(default)]
    pub epoch: u64,
    #[serde(default)]
    pub generation: u64,
    #[serde(default)]
    pub burst_retries: u8,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_msg_id: Option<String>,
    #[serde(default)]
    pub candidates: Vec<FailoverCandidateSummary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub earliest_reset_at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub partial_turn_summary: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    pub updated_at: DateTime<Utc>,
}

/// Explicit user reconciliation action when prompt delivery state is uncertain (`S2`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FailoverReconcileAction {
    CheckIfDelivered,
    ManualResend,
    CancelPending,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn provider_account_slot_serde_contains_no_paths_or_tokens() {
        let slot = ProviderAccountSlot {
            slot_id: "slot_1".into(),
            provider: ProviderKind::Codex,
            label: "Work".into(),
            isolation_kind: AccountIsolationKind::EnvDir,
            principal_hash: Some("sha256:abcd".into()),
            is_default: true,
            auth_state: AccountSlotAuthState::Ready,
            cooldown_until: None,
            created_at: Utc::now(),
            last_used_at: None,
        };
        let raw = serde_json::to_string(&slot).expect("serialize slot");
        assert!(!raw.contains("token"));
        assert!(!raw.contains("path"));
        assert!(!raw.contains("auth.json"));
        let decoded: ProviderAccountSlot = serde_json::from_str(&raw).expect("roundtrip");
        assert_eq!(decoded, slot);
    }
}
