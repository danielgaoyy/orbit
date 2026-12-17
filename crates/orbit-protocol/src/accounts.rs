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

use crate::{ProviderKind, ProviderQuotaSnapshot};

/// Hard upper bound per `(HostId, ProviderKind)` slot pool.
pub const MAX_ACCOUNT_SLOTS_PER_PROVIDER: usize = 3;

/// Reserved virtual slot ID representing the host's default CLI login (e.g., OS keyring / `~/.codex` / `~/.claude`).
pub const DEFAULT_ACCOUNT_SLOT_ID: &str = "default";

/// Canonical UI/protocol display rank for providers with multi-account/quota support.
///
/// Ensures Antigravity, Codex, Claude Code, and Pi stay in a predictable, stable order
/// across daemon refreshes, single-slot probes, and client projections.
pub fn canonical_provider_account_rank(provider: ProviderKind) -> u8 {
    match provider {
        ProviderKind::Antigravity => 0,
        ProviderKind::Codex => 1,
        ProviderKind::ClaudeCode => 2,
        ProviderKind::Pi => 3,
        _ => 4,
    }
}

/// Normalize an optional account slot ID so `None`, empty strings, and `"default"` all map to `None`.
pub fn normalize_account_slot_id(slot_id: Option<&str>) -> Option<&str> {
    slot_id
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != DEFAULT_ACCOUNT_SLOT_ID)
}

/// Deterministic sort key for an account slot ID within a provider:
/// - Default host login (`None` / `""` / `"default"`) always sorts first `(0, 0, "")`.
/// - Monotonic managed slots (`slot_1`, `slot_2`, ..., `slot_10`) sort numerically `(1, n, raw)`.
/// - Any custom slot identifier sorts lexicographically after managed slots `(2, 0, raw)`.
pub fn canonical_slot_id_sort_key(slot_id: Option<&str>) -> (u8, u64, &str) {
    match normalize_account_slot_id(slot_id) {
        None => (0, 0, ""),
        Some(trimmed) => {
            if let Some(num) = trimmed
                .strip_prefix("slot_")
                .and_then(|rest| rest.parse::<u64>().ok())
            {
                (1, num, trimmed)
            } else {
                (2, 0, trimmed)
            }
        }
    }
}

/// Sort `ProviderAccountSlot` entries into canonical deterministic order:
/// provider rank -> default host login first -> numeric slot ID -> creation time.
pub fn sort_provider_account_slots(slots: &mut [ProviderAccountSlot]) {
    slots.sort_by(|a, b| {
        let a_default_rank =
            if a.is_system_default || normalize_account_slot_id(Some(&a.slot_id)).is_none() {
                0u8
            } else {
                1u8
            };
        let b_default_rank =
            if b.is_system_default || normalize_account_slot_id(Some(&b.slot_id)).is_none() {
                0u8
            } else {
                1u8
            };
        canonical_provider_account_rank(a.provider)
            .cmp(&canonical_provider_account_rank(b.provider))
            .then_with(|| a.provider.slug().cmp(b.provider.slug()))
            .then_with(|| a_default_rank.cmp(&b_default_rank))
            .then_with(|| {
                canonical_slot_id_sort_key(Some(&a.slot_id))
                    .cmp(&canonical_slot_id_sort_key(Some(&b.slot_id)))
            })
            .then_with(|| a.created_at.cmp(&b.created_at))
    });
}

/// Deduplicate by `(provider, normalized_slot_id)` (keeping the latest `updated_at`) and sort
/// `ProviderQuotaSnapshot` entries into canonical deterministic order independent of probe
/// arrival order or fluctuating `used_percent`.
pub fn canonicalize_provider_quotas(snapshots: &mut Vec<ProviderQuotaSnapshot>) {
    let mut deduped: Vec<ProviderQuotaSnapshot> = Vec::with_capacity(snapshots.len());
    for snap in snapshots.drain(..) {
        let norm_slot = normalize_account_slot_id(snap.account_slot_id.as_deref());
        if let Some(existing) = deduped.iter_mut().find(|q| {
            q.provider == snap.provider
                && normalize_account_slot_id(q.account_slot_id.as_deref()) == norm_slot
        }) {
            if snap.updated_at >= existing.updated_at {
                *existing = snap;
            }
        } else {
            deduped.push(snap);
        }
    }
    deduped.sort_by(|a, b| {
        canonical_provider_account_rank(a.provider)
            .cmp(&canonical_provider_account_rank(b.provider))
            .then_with(|| a.provider.slug().cmp(b.provider.slug()))
            .then_with(|| {
                canonical_slot_id_sort_key(a.account_slot_id.as_deref())
                    .cmp(&canonical_slot_id_sort_key(b.account_slot_id.as_deref()))
            })
            .then_with(|| {
                a.account_label
                    .as_deref()
                    .unwrap_or("")
                    .to_ascii_lowercase()
                    .cmp(
                        &b.account_label
                            .as_deref()
                            .unwrap_or("")
                            .to_ascii_lowercase(),
                    )
            })
    });
    *snapshots = deduped;
}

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

/// One dynamically discovered sub-provider login option advertised by a host runtime
/// (for example, Hermes's live provider catalog, official model plugins, and custom endpoints).
/// Contains zero secrets or local filesystem paths.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderLoginMethodOption {
    /// Canonical sub-provider pool identifier (e.g. `"openai-codex"`, `"google-ai-ultra"`, `"gemini"`, `"custom:lumina"`).
    pub id: String,
    /// Human-readable display label reported by the runtime.
    pub label: String,
    /// Login isolation mechanism (`EnvDir` = guided OAuth/browser/device sign-in, `ApiKey` = masked API key).
    pub isolation_kind: AccountIsolationKind,
    /// True when the login flow can accept a pasted authorization code or remote callback URL.
    #[serde(default)]
    pub accepts_code_input: bool,
    /// Optional official catalog plugin identifier that Orbit must install/enable before signing in (e.g. `"google"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub requires_plugin: Option<String>,
    /// True when this login targets a user-configured custom endpoint (`custom:<slug>`).
    #[serde(default)]
    pub is_custom: bool,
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
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub login_methods: Vec<ProviderLoginMethodOption>,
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
    pub account_email: Option<String>,
    #[serde(default)]
    pub is_system_default: bool,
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

impl ConversationFailoverStatus {
    /// Returns `true` when the conversation is paused/blocked awaiting an account switch or
    /// credential reload after quota exhaustion.
    pub const fn is_quota_blocked(self) -> bool {
        matches!(
            self,
            Self::OfferAvailable | Self::PausedPartialTurn | Self::AllExhausted
        )
    }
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
    /// True when the host's default CLI login changed externally since this conversation's shim started.
    #[serde(default)]
    pub default_credential_changed: bool,
    /// Non-secret display email/label of the newly detected default CLI login when external re-login occurred.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detected_default_account: Option<String>,
    pub updated_at: DateTime<Utc>,
}

/// Lifecycle status of an interactive one-click account login flow managed by the daemon.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AccountLoginSessionStatus {
    #[default]
    Starting,
    WaitingForBrowser,
    Completed,
    DuplicateAccount,
    Failed,
    Cancelled,
}

/// Safe public projection of an interactive guided account login session (zero tokens/paths).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AccountLoginSession {
    pub session_id: String,
    pub provider: ProviderKind,
    pub slot_id: String,
    #[serde(default)]
    pub status: AccountLoginSessionStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auth_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_code: Option<String>,
    #[serde(default)]
    pub needs_code_input: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_email: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duplicate_of_slot_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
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
            account_email: Some("work@example.com".into()),
            is_system_default: false,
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

        let login = AccountLoginSession {
            session_id: "login_1".into(),
            provider: ProviderKind::Antigravity,
            slot_id: "slot_2".into(),
            status: AccountLoginSessionStatus::WaitingForBrowser,
            auth_url: Some("https://accounts.google.com/o/oauth2/auth".into()),
            device_code: None,
            needs_code_input: false,
            account_email: None,
            duplicate_of_slot_id: None,
            detail: Some("Waiting for browser authorization".into()),
            error: None,
            updated_at: Utc::now(),
        };
        let login_raw = serde_json::to_string(&login).expect("serialize login");
        assert!(!login_raw.contains("refresh_token"));
        assert!(!login_raw.contains("access_token"));
        let login_dec: AccountLoginSession =
            serde_json::from_str(&login_raw).expect("roundtrip login");
        assert_eq!(login_dec, login);

        // Backward-compatible capability deserialization (omitted login_methods) and roundtrip.
        let legacy_cap_json = r#"{"provider":"codex","supported":true,"max_slots":3,"isolation_kind":"env_dir","alternatives":[]}"#;
        let legacy_cap: ProviderMultiAccountCapability =
            serde_json::from_str(legacy_cap_json).expect("legacy capability");
        assert!(legacy_cap.login_methods.is_empty());

        let acp_cap = ProviderMultiAccountCapability {
            provider: ProviderKind::Acp,
            supported: true,
            max_slots: 0,
            isolation_kind: AccountIsolationKind::EnvDir,
            supported_isolation_kinds: vec![
                AccountIsolationKind::EnvDir,
                AccountIsolationKind::ApiKey,
            ],
            reason: None,
            alternatives: Vec::new(),
            login_methods: vec![ProviderLoginMethodOption {
                id: "google-ai-ultra".into(),
                label: "Google AI Ultra plan".into(),
                isolation_kind: AccountIsolationKind::EnvDir,
                accepts_code_input: true,
                requires_plugin: Some("google".into()),
                is_custom: false,
            }],
        };
        let acp_raw = serde_json::to_string(&acp_cap).expect("serialize acp capability");
        assert!(!acp_raw.contains("token"));
        assert!(!acp_raw.contains("path"));
        let acp_dec: ProviderMultiAccountCapability =
            serde_json::from_str(&acp_raw).expect("roundtrip acp capability");
        assert_eq!(acp_dec, acp_cap);
    }

    #[test]
    fn canonicalize_provider_quotas_sorts_deterministically_and_deduplicates() {
        use crate::{QuotaProbeStatus, QuotaWindow};

        let t1 = DateTime::parse_from_rfc3339("2026-12-13T10:00:00Z")
            .expect("valid rfc3339 t1")
            .with_timezone(&Utc);
        let t2 = DateTime::parse_from_rfc3339("2026-12-13T10:05:00Z")
            .expect("valid rfc3339 t2")
            .with_timezone(&Utc);

        let snap = |provider, slot_id: Option<&str>, label: Option<&str>, used: f32, at| {
            ProviderQuotaSnapshot {
                provider,
                status: Some(QuotaProbeStatus::Ready),
                account_slot_id: slot_id.map(str::to_string),
                account_label: label.map(str::to_string),
                windows: vec![QuotaWindow {
                    label: "5-hour".into(),
                    used_percent: used,
                    resets_at: None,
                    unknown: false,
                }],
                credits_remaining: None,
                error: None,
                updated_at: at,
            }
        };

        let mut list = vec![
            snap(
                ProviderKind::ClaudeCode,
                Some("slot_2"),
                Some("b@c.com"),
                99.0,
                t1,
            ),
            snap(
                ProviderKind::Codex,
                Some("slot_10"),
                Some("ten@c.com"),
                10.0,
                t1,
            ),
            snap(
                ProviderKind::Antigravity,
                Some("slot_2"),
                Some("two@g.com"),
                5.0,
                t1,
            ),
            snap(ProviderKind::Codex, None, Some("def@c.com"), 20.0, t1),
            snap(
                ProviderKind::Antigravity,
                Some("slot_1"),
                Some("one@g.com"),
                80.0,
                t1,
            ),
            snap(
                ProviderKind::Codex,
                Some("slot_2"),
                Some("two@c.com"),
                95.0,
                t1,
            ),
            // Duplicate default Antigravity with newer timestamp must replace older one.
            snap(ProviderKind::Antigravity, None, Some("old@g.com"), 1.0, t1),
            snap(
                ProviderKind::Antigravity,
                Some("default"),
                Some("new@g.com"),
                50.0,
                t2,
            ),
            snap(ProviderKind::ClaudeCode, None, Some("main@c.com"), 0.0, t1),
        ];

        canonicalize_provider_quotas(&mut list);

        let keys: Vec<(ProviderKind, Option<String>, Option<String>)> = list
            .iter()
            .map(|q| {
                (
                    q.provider,
                    normalize_account_slot_id(q.account_slot_id.as_deref()).map(str::to_string),
                    q.account_label.clone(),
                )
            })
            .collect();

        assert_eq!(
            keys,
            vec![
                (ProviderKind::Antigravity, None, Some("new@g.com".into())),
                (
                    ProviderKind::Antigravity,
                    Some("slot_1".into()),
                    Some("one@g.com".into())
                ),
                (
                    ProviderKind::Antigravity,
                    Some("slot_2".into()),
                    Some("two@g.com".into())
                ),
                (ProviderKind::Codex, None, Some("def@c.com".into())),
                (
                    ProviderKind::Codex,
                    Some("slot_2".into()),
                    Some("two@c.com".into())
                ),
                (
                    ProviderKind::Codex,
                    Some("slot_10".into()),
                    Some("ten@c.com".into())
                ),
                (ProviderKind::ClaudeCode, None, Some("main@c.com".into())),
                (
                    ProviderKind::ClaudeCode,
                    Some("slot_2".into()),
                    Some("b@c.com".into())
                ),
            ]
        );
    }

    #[test]
    fn sort_provider_account_slots_orders_default_before_numeric_slots() {
        let now = Utc::now();
        let make = |provider, slot_id: &str, sys: bool| ProviderAccountSlot {
            slot_id: slot_id.into(),
            provider,
            label: slot_id.into(),
            isolation_kind: AccountIsolationKind::EnvDir,
            account_email: None,
            is_system_default: sys,
            principal_hash: None,
            is_default: false,
            auth_state: AccountSlotAuthState::Ready,
            cooldown_until: None,
            created_at: now,
            last_used_at: None,
        };
        let mut slots = vec![
            make(ProviderKind::Codex, "slot_10", false),
            make(ProviderKind::Antigravity, "slot_2", false),
            make(ProviderKind::Codex, "slot_2", false),
            make(ProviderKind::Codex, "default", true),
            make(ProviderKind::Antigravity, "default", true),
            make(ProviderKind::Antigravity, "slot_1", false),
        ];
        sort_provider_account_slots(&mut slots);
        let ordered: Vec<(ProviderKind, &str)> = slots
            .iter()
            .map(|s| (s.provider, s.slot_id.as_str()))
            .collect();
        assert_eq!(
            ordered,
            vec![
                (ProviderKind::Antigravity, "default"),
                (ProviderKind::Antigravity, "slot_1"),
                (ProviderKind::Antigravity, "slot_2"),
                (ProviderKind::Codex, "default"),
                (ProviderKind::Codex, "slot_2"),
                (ProviderKind::Codex, "slot_10"),
            ]
        );
    }
}
