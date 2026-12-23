//! Wire contracts for Same-Harness Multi-Account Slots (<= 3 per `(HostId, ProviderKind)`),
//! honest per-provider multi-account capability boundaries, and seamless failover coordination.
//!
//! Security & Privacy Invariants:
//! - [`ProviderAccountSlot`] NEVER carries local filesystem paths, OAuth access/refresh tokens,
//!   API key strings, or credential bytes.
//! - Slot IDs (`slot_1`, `slot_2`, `slot_3`, ...) are opaque and strictly monotonic per provider;
//!   deleted IDs are NEVER reused.

use std::collections::BTreeMap;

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
/// Label key persisted inside `AgentSummary.labels` when a conversation's account slot was
/// explicitly chosen by the user (new-session override or manual per-conversation switch), so
/// `AccountSwitchMigrationScope::BlockedAndIdle` never steals intentionally pinned sessions.
pub const LABEL_ACCOUNT_SLOT_PINNED: &str = "orbit.account_slot_pinned";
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

/// Scope controlling which existing conversations migrate when a provider's default account slot changes.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AccountSwitchMigrationScope {
    /// Only affect newly created conversations; leave all existing conversations on their current slot.
    NewOnly,
    /// Migrate quota-blocked / errored / auto-paused goals and unpinned idle/cold sessions; keep healthy pinned or running sessions on their current slot.
    BlockedAndIdle,
    /// Migrate all eligible conversations for this provider (legacy default when omitted on wire).
    #[default]
    All,
}

/// Strategy for choosing an account slot when starting a new conversation/subagent without an explicit slot pin.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AccountSelectionStrategy {
    /// Prefer the provider's configured default account slot, automatically skipping it for a
    /// healthy spare when its active model pool is exhausted, cooling down, or unauthenticated.
    #[default]
    DefaultSlot,
    /// Start on the ready account slot with the highest remaining weekly quota for the active model pool.
    LeastUsedWeekly,
    /// Burn-before-reset ("Save Quota"): prefer ready slots meeting a safe headroom floor whose
    /// quota window is ticking and resets soonest, preserving untouched cold accounts.
    SoonestReset,
}

impl<'de> Deserialize<'de> for AccountSelectionStrategy {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        let raw = String::deserialize(deserializer)?;
        Ok(match raw.trim().to_ascii_lowercase().as_str() {
            "least_used_weekly" => Self::LeastUsedWeekly,
            "soonest_reset" => Self::SoonestReset,
            _ => Self::DefaultSlot,
        })
    }
}

/// Per-slot automatic scheduling role configured on [`AccountFailoverPolicy::slot_roles`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AccountSlotSchedulingRole {
    /// Participates normally in automatic new-session selection and failover.
    #[default]
    Auto,
    /// Overflow-only backup: selected automatically only when all `Auto` slots are unavailable/exhausted.
    Standby,
    /// Manual-only: excluded from automatic new-session selection and automatic failover; still
    /// selectable explicitly per conversation or project.
    Paused,
}

/// Canonical map key for [`AccountFailoverPolicy::slot_roles`]: `"<provider_slug>::<slot_id>"`.
pub fn account_slot_role_key(provider: ProviderKind, slot_id: &str) -> String {
    let trimmed = slot_id.trim();
    let normalized_slot = if trimmed.is_empty() {
        DEFAULT_ACCOUNT_SLOT_ID
    } else {
        trimmed
    };
    format!("{}::{normalized_slot}", provider.slug())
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
    #[serde(default)]
    pub new_session_strategy: AccountSelectionStrategy,
    /// Optional per-slot scheduling roles keyed by [`account_slot_role_key`].
    /// Slots omitted from this map default to [`AccountSlotSchedulingRole::Auto`].
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub slot_roles: BTreeMap<String, AccountSlotSchedulingRole>,
}

impl Default for AccountFailoverPolicy {
    fn default() -> Self {
        Self {
            mode: AccountFailoverMode::Manual,
            opt_in_confirmed: false,
            max_burst_retries: accounts_default_burst_retries(),
            spare_probe_interval_secs: accounts_default_spare_probe_secs(),
            new_session_strategy: AccountSelectionStrategy::DefaultSlot,
            slot_roles: BTreeMap::new(),
        }
    }
}

impl AccountFailoverPolicy {
    /// Resolve the scheduling role for `(provider, slot_id)`, defaulting to `Auto`.
    pub fn role_for(&self, provider: ProviderKind, slot_id: &str) -> AccountSlotSchedulingRole {
        let key = account_slot_role_key(provider, slot_id);
        self.slot_roles
            .get(&key)
            .copied()
            .unwrap_or(AccountSlotSchedulingRole::Auto)
    }

    /// Prune default (`Auto`) or malformed entries from `slot_roles` so persisted JSON stays compact.
    pub fn normalize_slot_roles(&mut self) {
        self.slot_roles.retain(|key, role| {
            *role != AccountSlotSchedulingRole::Auto
                && key
                    .split_once("::")
                    .is_some_and(|(prov, sid)| !prov.trim().is_empty() && !sid.trim().is_empty())
        });
    }
}

/// Returns `true` when a `QuotaWindow.label` represents a weekly / 7-day cadence bucket
/// (e.g. `"Gemini Models · Weekly Quota"`, `"Codex · Weekly Window"`, `"Claude · Weekly Opus"`).
pub fn is_weekly_quota_window_label(label: &str) -> bool {
    let raw = label.trim();
    if raw.is_empty() {
        return false;
    }
    let rest = raw
        .split_once('·')
        .map(|(_, rhs)| rhs.trim())
        .unwrap_or(raw);
    let mut normalized = rest.to_ascii_lowercase();
    for suffix in [" limit remaining", " remaining", " window", " quota"] {
        if let Some(stripped) = normalized.strip_suffix(suffix) {
            let trimmed = stripped.trim();
            if !trimmed.is_empty() {
                normalized = trimmed.to_string();
            }
        }
    }
    if matches!(
        normalized.as_str(),
        "weekly"
            | "7-day"
            | "7 day"
            | "7d"
            | "seven day"
            | "seven-day"
            | "weekly limit"
            | "weekly opus"
            | "7-day opus"
            | "seven day opus"
            | "opus weekly"
            | "opus weekly limit"
    ) {
        return true;
    }
    let tokens: Vec<&str> = normalized
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|t| !t.is_empty())
        .collect();
    if tokens.iter().any(|t| matches!(*t, "weekly" | "7d")) {
        return true;
    }
    tokens
        .windows(2)
        .any(|pair| matches!(pair[0], "7" | "seven") && matches!(pair[1], "day" | "days"))
}

/// Canonical model-pool identifier for a quota window label within a provider.
///
/// Multi-pool providers (Antigravity `Gemini Models` vs `Claude & GPT Models`; Claude Code
/// `general` vs `opus`) keep distinct pools so exhausting one pool does not falsely invalidate
/// healthy quota in another pool.
pub fn quota_window_pool_key(provider: ProviderKind, label: &str) -> &'static str {
    let lower = label.trim().to_ascii_lowercase();
    match provider {
        ProviderKind::Antigravity => {
            if lower.contains("gemini") {
                "gemini"
            } else if lower.contains("claude")
                || lower.contains("gpt")
                || lower.contains("opus")
                || lower.contains("sonnet")
            {
                "claude_gpt"
            } else {
                "default"
            }
        }
        ProviderKind::ClaudeCode => {
            if lower.contains("opus") {
                "opus"
            } else {
                "general"
            }
        }
        _ => "default",
    }
}

/// Filter a provider's quota windows down to those relevant to `model` (if provided).
pub fn filter_relevant_quota_windows<'a>(
    provider: ProviderKind,
    windows: &'a [crate::QuotaWindow],
    model: Option<&str>,
) -> Vec<&'a crate::QuotaWindow> {
    let Some(raw_model) = model.map(str::trim).filter(|m| !m.is_empty()) else {
        return windows.iter().collect();
    };
    let lower = raw_model.to_ascii_lowercase();
    match provider {
        ProviderKind::Antigravity => {
            let is_gemini = lower.contains("gemini");
            let is_claude_or_gpt = lower.contains("claude")
                || lower.contains("opus")
                || lower.contains("sonnet")
                || lower.contains("haiku")
                || lower.contains("gpt");
            if is_gemini {
                let matched: Vec<&crate::QuotaWindow> = windows
                    .iter()
                    .filter(|w| quota_window_pool_key(provider, &w.label) != "claude_gpt")
                    .collect();
                if !matched.is_empty() {
                    return matched;
                }
            } else if is_claude_or_gpt {
                let matched: Vec<&crate::QuotaWindow> = windows
                    .iter()
                    .filter(|w| quota_window_pool_key(provider, &w.label) != "gemini")
                    .collect();
                if !matched.is_empty() {
                    return matched;
                }
            }
        }
        ProviderKind::ClaudeCode
            if !lower.contains("opus") && (lower.contains("sonnet") || lower.contains("haiku")) =>
        {
            let matched: Vec<&crate::QuotaWindow> = windows
                .iter()
                .filter(|w| quota_window_pool_key(provider, &w.label) != "opus")
                .collect();
            if !matched.is_empty() {
                return matched;
            }
        }
        _ => {}
    }
    windows.iter().collect()
}

fn min_remaining_over_windows(windows: &[&crate::QuotaWindow], prefer_weekly: bool) -> Option<f32> {
    let known: Vec<&crate::QuotaWindow> = windows
        .iter()
        .copied()
        .filter(|w| !w.unknown && w.used_percent.is_finite())
        .collect();
    if known.is_empty() {
        return None;
    }
    let weekly: Vec<&crate::QuotaWindow> = if prefer_weekly {
        known
            .iter()
            .copied()
            .filter(|w| is_weekly_quota_window_label(&w.label))
            .collect()
    } else {
        Vec::new()
    };
    let target = if weekly.is_empty() { &known } else { &weekly };
    let mut min_rem: Option<f32> = None;
    for w in target {
        let rem = (100.0 - w.used_percent).clamp(0.0, 100.0);
        min_rem = Some(match min_rem {
            Some(prev) => prev.min(rem),
            None => rem,
        });
    }
    min_rem
}

/// Map an explicit model identifier to its canonical quota pool key on multi-pool providers.
///
/// Returns `None` for single-pool providers (e.g. Codex, Pi) or unrecognized/generic model IDs.
pub fn model_quota_pool_key(provider: ProviderKind, model: &str) -> Option<&'static str> {
    let lower = model.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return None;
    }
    match provider {
        ProviderKind::Antigravity => {
            if lower.contains("gemini") {
                Some("gemini")
            } else if lower.contains("claude")
                || lower.contains("opus")
                || lower.contains("sonnet")
                || lower.contains("haiku")
                || lower.contains("gpt")
            {
                Some("claude_gpt")
            } else {
                None
            }
        }
        ProviderKind::ClaudeCode => {
            if lower.contains("opus") {
                Some("opus")
            } else if lower.contains("sonnet") || lower.contains("haiku") {
                Some("general")
            } else {
                None
            }
        }
        _ => None,
    }
}

/// Returns `true` ONLY when `snapshot` belongs to a multi-pool provider (`Antigravity` or
/// `ClaudeCode`), `model` resolves to a known pool key, AND a **strictly distinct** usable
/// pool in `snapshot` still has known remaining quota `> 0.01%`.
///
/// Always returns `false` for single-pool providers (Codex, Pi, etc.), unrecognized models, or
/// Claude Code's `general` pool (whose exhaustion blocks all Claude models including Opus).
pub fn quota_snapshot_other_pool_healthy(
    snapshot: &ProviderQuotaSnapshot,
    model: Option<&str>,
) -> bool {
    let Some(my_pool) = model.and_then(|m| model_quota_pool_key(snapshot.provider, m)) else {
        return false;
    };
    match (snapshot.provider, my_pool) {
        (ProviderKind::Antigravity, "gemini") => {
            let other: Vec<&crate::QuotaWindow> = snapshot
                .windows
                .iter()
                .filter(|w| quota_window_pool_key(snapshot.provider, &w.label) == "claude_gpt")
                .collect();
            min_remaining_over_windows(&other, false).is_some_and(|rem| rem > 0.01)
        }
        (ProviderKind::Antigravity, "claude_gpt") => {
            let other: Vec<&crate::QuotaWindow> = snapshot
                .windows
                .iter()
                .filter(|w| quota_window_pool_key(snapshot.provider, &w.label) == "gemini")
                .collect();
            min_remaining_over_windows(&other, false).is_some_and(|rem| rem > 0.01)
        }
        (ProviderKind::ClaudeCode, "opus") => {
            let general: Vec<&crate::QuotaWindow> = snapshot
                .windows
                .iter()
                .filter(|w| quota_window_pool_key(snapshot.provider, &w.label) != "opus")
                .collect();
            min_remaining_over_windows(&general, false).is_some_and(|rem| rem > 0.01)
        }
        _ => false,
    }
}

/// Compute remaining quota percentage for `snapshot` scoped to `model` (if given), preferring
/// weekly windows when `prefer_weekly` is `true` and falling back to non-weekly windows only
/// when no known weekly window exists.
///
/// When `model` is `None` (or does not map to a specific pool) on multi-pool providers (e.g.
/// Antigravity `Gemini` + `Claude & GPT`, Claude Code `general` + `opus`), returns the healthiest
/// usable pool's remaining percentage so one exhausted pool never masks available quota in
/// another pool.
pub fn quota_snapshot_pool_remaining_for_model(
    snapshot: &ProviderQuotaSnapshot,
    model: Option<&str>,
    prefer_weekly: bool,
) -> Option<f32> {
    let matched_pool = model.and_then(|m| model_quota_pool_key(snapshot.provider, m));
    if matched_pool.is_some() {
        let relevant = filter_relevant_quota_windows(snapshot.provider, &snapshot.windows, model);
        return min_remaining_over_windows(&relevant, prefer_weekly);
    }
    match snapshot.provider {
        ProviderKind::Antigravity => {
            let mut gemini: Vec<&crate::QuotaWindow> = Vec::new();
            let mut claude_gpt: Vec<&crate::QuotaWindow> = Vec::new();
            let mut shared: Vec<&crate::QuotaWindow> = Vec::new();
            for w in &snapshot.windows {
                match quota_window_pool_key(snapshot.provider, &w.label) {
                    "gemini" => gemini.push(w),
                    "claude_gpt" => claude_gpt.push(w),
                    _ => shared.push(w),
                }
            }
            if !gemini.is_empty() || !claude_gpt.is_empty() {
                let mut best: Option<f32> = None;
                for mut pool in [gemini, claude_gpt] {
                    if pool.is_empty() {
                        continue;
                    }
                    pool.extend(shared.iter().copied());
                    if let Some(rem) = min_remaining_over_windows(&pool, prefer_weekly) {
                        best = Some(match best {
                            Some(prev) => prev.max(rem),
                            None => rem,
                        });
                    }
                }
                return best;
            }
            min_remaining_over_windows(&shared, prefer_weekly)
        }
        ProviderKind::ClaudeCode => {
            // Claude Code `general` windows (`5-Hour`, `Weekly`) govern all models; `opus` only
            // governs Opus. Thus the slot's broadest usable pool is `general` when present.
            let general: Vec<&crate::QuotaWindow> = snapshot
                .windows
                .iter()
                .filter(|w| quota_window_pool_key(snapshot.provider, &w.label) != "opus")
                .collect();
            if let Some(rem) = min_remaining_over_windows(&general, prefer_weekly) {
                return Some(rem);
            }
            let all: Vec<&crate::QuotaWindow> = snapshot.windows.iter().collect();
            min_remaining_over_windows(&all, prefer_weekly)
        }
        _ => {
            let all: Vec<&crate::QuotaWindow> = snapshot.windows.iter().collect();
            min_remaining_over_windows(&all, prefer_weekly)
        }
    }
}

/// Returns `true` only when every usable model pool in `snapshot` is exhausted (`remaining <= 0.01%`).
pub fn quota_snapshot_all_pools_exhausted(snapshot: &ProviderQuotaSnapshot) -> bool {
    quota_snapshot_pool_remaining_for_model(snapshot, None, false).is_some_and(|rem| rem <= 0.01)
}

/// Returns `true` when the quota pool governing `model` (or all pools when `model` is `None`)
/// is exhausted (`remaining <= 0.01%`).
pub fn quota_snapshot_pool_exhausted(
    snapshot: &ProviderQuotaSnapshot,
    model: Option<&str>,
) -> bool {
    quota_snapshot_pool_remaining_for_model(snapshot, model, false).is_some_and(|rem| rem <= 0.01)
}

/// Return the earliest reset timestamp among exhausted windows in the pool governing `model`
/// (or across relevant windows if none hit the exhaustion threshold yet).
pub fn quota_snapshot_pool_reset_at(
    snapshot: &ProviderQuotaSnapshot,
    model: Option<&str>,
) -> Option<DateTime<Utc>> {
    let relevant = filter_relevant_quota_windows(snapshot.provider, &snapshot.windows, model);
    let exhausted_reset = relevant
        .iter()
        .filter(|w| !w.unknown && w.used_percent.is_finite() && (100.0 - w.used_percent) <= 0.01)
        .filter_map(|w| w.resets_at)
        .min();
    exhausted_reset.or_else(|| relevant.iter().filter_map(|w| w.resets_at).min())
}

/// Minimum short-window / effective remaining percentage required for `SoonestReset` to prefer
/// burning an expiring window over a fresher account (prevents mid-turn cache-breaking failovers).
pub const SOONEST_RESET_SHORT_HEADROOM_FLOOR: f32 = 15.0;

/// Minimum weekly remaining percentage required for `SoonestReset` healthy-headroom tier.
pub const SOONEST_RESET_WEEKLY_HEADROOM_FLOOR: f32 = 10.0;

/// Per-concurrency-slot bias (in percentage points) applied under `LeastUsedWeekly` so parallel
/// subagents spread naturally across similarly healthy accounts without overriding large quota gaps.
pub const CONCURRENCY_LOAD_BIAS_PERCENT: f32 = 8.0;

/// Pool-scoped quota breakdown for a single account slot used by multi-account scheduling.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct SlotPoolQuotaMetrics {
    pub short_remaining: Option<f32>,
    pub short_resets_at: Option<DateTime<Utc>>,
    pub weekly_remaining: Option<f32>,
    pub weekly_resets_at: Option<DateTime<Utc>>,
    pub effective_remaining: Option<f32>,
    pub earliest_reset_at: Option<DateTime<Utc>>,
    pub is_exhausted: bool,
}

impl SlotPoolQuotaMetrics {
    /// Returns `true` when known remaining quota clears the safe headroom floor for starting
    /// a multi-turn session without immediate mid-turn failover risk (`>= 15%` short, `>= 10%` weekly).
    pub fn meets_safe_headroom(self) -> bool {
        if self.is_exhausted {
            return false;
        }
        let short_ok = self
            .short_remaining
            .is_none_or(|rem| rem >= SOONEST_RESET_SHORT_HEADROOM_FLOOR);
        let weekly_ok = self
            .weekly_remaining
            .is_none_or(|rem| rem >= SOONEST_RESET_WEEKLY_HEADROOM_FLOOR);
        short_ok && weekly_ok
    }

    /// Best future reset timestamp representing when this slot's currently-burning quota expires.
    /// Prefers an actively burning short-term (5h) window if present, otherwise weekly/earliest future reset.
    pub fn primary_future_reset_at(self, now: DateTime<Utc>) -> Option<DateTime<Utc>> {
        let short_future = self.short_resets_at.filter(|&t| t > now);
        let weekly_future = self.weekly_resets_at.filter(|&t| t > now);
        let short_used = self.short_remaining.is_some_and(|r| r < 99.5);
        if let Some(st) = short_future
            && (short_used || weekly_future.is_none())
        {
            return Some(st);
        }
        weekly_future
            .or(short_future)
            .or_else(|| self.earliest_reset_at.filter(|&t| t > now))
    }
}

/// Extract pool-scoped short-window, weekly-window, and reset metrics for `(snapshot, model)`.
pub fn quota_snapshot_pool_metrics(
    snapshot: &ProviderQuotaSnapshot,
    model: Option<&str>,
) -> SlotPoolQuotaMetrics {
    let matched_pool = model.and_then(|m| model_quota_pool_key(snapshot.provider, m));
    let windows: Vec<&crate::QuotaWindow> = if matched_pool.is_some() {
        filter_relevant_quota_windows(snapshot.provider, &snapshot.windows, model)
    } else if snapshot.provider == ProviderKind::Antigravity {
        // When model is unspecified on Antigravity, inspect the healthiest pool's windows so
        // an exhausted sibling pool never masks healthy reset/remaining data.
        let mut gemini = Vec::new();
        let mut claude_gpt = Vec::new();
        let mut shared = Vec::new();
        for w in &snapshot.windows {
            match quota_window_pool_key(snapshot.provider, &w.label) {
                "gemini" => gemini.push(w),
                "claude_gpt" => claude_gpt.push(w),
                _ => shared.push(w),
            }
        }
        if !gemini.is_empty() || !claude_gpt.is_empty() {
            let mut best_windows: Option<(f32, Vec<&crate::QuotaWindow>)> = None;
            for mut pool in [gemini, claude_gpt] {
                if pool.is_empty() {
                    continue;
                }
                pool.extend(shared.iter().copied());
                let rem = min_remaining_over_windows(&pool, false).unwrap_or(-1.0);
                if best_windows.as_ref().is_none_or(|(b, _)| rem > *b) {
                    best_windows = Some((rem, pool));
                }
            }
            best_windows
                .map(|(_, w)| w)
                .unwrap_or_else(|| snapshot.windows.iter().collect())
        } else {
            snapshot.windows.iter().collect()
        }
    } else if snapshot.provider == ProviderKind::ClaudeCode {
        let general: Vec<&crate::QuotaWindow> = snapshot
            .windows
            .iter()
            .filter(|w| quota_window_pool_key(snapshot.provider, &w.label) != "opus")
            .collect();
        if !general.is_empty() {
            general
        } else {
            snapshot.windows.iter().collect()
        }
    } else {
        snapshot.windows.iter().collect()
    };

    let mut short_remaining: Option<f32> = None;
    let mut short_resets_at: Option<DateTime<Utc>> = None;
    let mut weekly_remaining: Option<f32> = None;
    let mut weekly_resets_at: Option<DateTime<Utc>> = None;
    let mut effective_remaining: Option<f32> = None;
    let mut earliest_reset_at: Option<DateTime<Utc>> = None;

    for w in &windows {
        if let Some(reset) = w.resets_at {
            earliest_reset_at = Some(match earliest_reset_at {
                Some(prev) => prev.min(reset),
                None => reset,
            });
        }
        let is_weekly = is_weekly_quota_window_label(&w.label);
        if is_weekly {
            if let Some(reset) = w.resets_at {
                weekly_resets_at = Some(match weekly_resets_at {
                    Some(prev) => prev.min(reset),
                    None => reset,
                });
            }
        } else if let Some(reset) = w.resets_at {
            short_resets_at = Some(match short_resets_at {
                Some(prev) => prev.min(reset),
                None => reset,
            });
        }
        if !w.unknown && w.used_percent.is_finite() {
            let rem = (100.0 - w.used_percent).clamp(0.0, 100.0);
            effective_remaining = Some(match effective_remaining {
                Some(prev) => prev.min(rem),
                None => rem,
            });
            if is_weekly {
                weekly_remaining = Some(match weekly_remaining {
                    Some(prev) => prev.min(rem),
                    None => rem,
                });
            } else {
                short_remaining = Some(match short_remaining {
                    Some(prev) => prev.min(rem),
                    None => rem,
                });
            }
        }
    }

    SlotPoolQuotaMetrics {
        short_remaining,
        short_resets_at,
        weekly_remaining,
        weekly_resets_at,
        effective_remaining,
        earliest_reset_at,
        is_exhausted: effective_remaining.is_some_and(|rem| rem <= 0.01),
    }
}

/// Candidate descriptor consumed by [`rank_account_slot_candidates`].
#[derive(Debug, Clone)]
pub struct AccountSlotSelectionCandidate {
    pub slot_id: String,
    pub is_default: bool,
    pub role: AccountSlotSchedulingRole,
    pub is_available: bool,
    pub metrics: SlotPoolQuotaMetrics,
    pub active_running_count: usize,
}

/// Pure SSOT ranking engine for new-session account selection and failover candidate ordering.
///
/// Guarantees:
/// 1. Excludes unavailable (`!is_available`, exhausted/cooldown/auth-required) and `Paused` slots.
/// 2. Always ranks healthy `Auto` slots ahead of `Standby` slots (overflow-only backups).
/// 3. Applies the chosen [`AccountSelectionStrategy`]:
///    - `DefaultSlot`: prefers `is_default` when healthy, automatically falling back to the
///      healthiest ready spare when the default is unavailable or exhausted.
///    - `LeastUsedWeekly`: prefers highest concurrency-adjusted weekly remaining %.
///    - `SoonestReset`: prefers slots meeting safe headroom (`>= 15%` short, `>= 10%` weekly)
///      whose active quota window resets soonest, spilling concurrent load (`>= 2` running) to
///      prevent RPM/short-window collisions, then cold untouched slots, then highest-remaining
///      low-headroom fallback.
pub fn rank_account_slot_candidates(
    candidates: &[AccountSlotSelectionCandidate],
    strategy: AccountSelectionStrategy,
    now: DateTime<Utc>,
) -> Vec<String> {
    let mut eligible: Vec<&AccountSlotSelectionCandidate> = candidates
        .iter()
        .filter(|c| {
            c.is_available && !c.metrics.is_exhausted && c.role != AccountSlotSchedulingRole::Paused
        })
        .collect();

    eligible.sort_by(|a, b| {
        // Role tier: Auto (0) strictly ahead of Standby (1).
        let role_rank = |r: AccountSlotSchedulingRole| match r {
            AccountSlotSchedulingRole::Auto => 0u8,
            AccountSlotSchedulingRole::Standby => 1u8,
            AccountSlotSchedulingRole::Paused => 2u8,
        };
        let by_role = role_rank(a.role).cmp(&role_rank(b.role));
        if by_role != std::cmp::Ordering::Equal {
            return by_role;
        }

        match strategy {
            AccountSelectionStrategy::DefaultSlot => {
                // Default slot first when healthy; when falling back to spares, prefer spares that
                // clear safe headroom (>= 15% short, >= 10% weekly), then spread load & pick highest remaining.
                b.is_default
                    .cmp(&a.is_default)
                    .then_with(|| {
                        b.metrics
                            .meets_safe_headroom()
                            .cmp(&a.metrics.meets_safe_headroom())
                    })
                    .then_with(|| a.active_running_count.cmp(&b.active_running_count))
                    .then_with(|| {
                        let a_rem = a
                            .metrics
                            .weekly_remaining
                            .or(a.metrics.effective_remaining)
                            .unwrap_or(-1.0);
                        let b_rem = b
                            .metrics
                            .weekly_remaining
                            .or(b.metrics.effective_remaining)
                            .unwrap_or(-1.0);
                        b_rem.total_cmp(&a_rem)
                    })
                    .then_with(|| {
                        b.metrics
                            .effective_remaining
                            .unwrap_or(-1.0)
                            .total_cmp(&a.metrics.effective_remaining.unwrap_or(-1.0))
                    })
                    .then_with(|| a.slot_id.cmp(&b.slot_id))
            }
            AccountSelectionStrategy::LeastUsedWeekly => {
                let a_weekly = a.metrics.weekly_remaining.or(a.metrics.effective_remaining);
                let b_weekly = b.metrics.weekly_remaining.or(b.metrics.effective_remaining);
                let a_known = a_weekly.is_some();
                let b_known = b_weekly.is_some();
                let a_adj = a_weekly.unwrap_or(-1.0)
                    - (a.active_running_count as f32 * CONCURRENCY_LOAD_BIAS_PERCENT);
                let b_adj = b_weekly.unwrap_or(-1.0)
                    - (b.active_running_count as f32 * CONCURRENCY_LOAD_BIAS_PERCENT);
                b_known
                    .cmp(&a_known)
                    .then_with(|| b_adj.total_cmp(&a_adj))
                    .then_with(|| {
                        b.metrics
                            .effective_remaining
                            .unwrap_or(-1.0)
                            .total_cmp(&a.metrics.effective_remaining.unwrap_or(-1.0))
                    })
                    .then_with(|| b.is_default.cmp(&a.is_default))
                    .then_with(|| a.slot_id.cmp(&b.slot_id))
            }
            AccountSelectionStrategy::SoonestReset => {
                let bucket = |c: &AccountSlotSelectionCandidate| -> u8 {
                    if c.metrics.meets_safe_headroom() {
                        if c.metrics.primary_future_reset_at(now).is_some() {
                            0 // Healthy + known future reset: burn before reset
                        } else {
                            1 // Healthy cold/untouched slot (unknown/unstarted reset)
                        }
                    } else {
                        2 // Low-headroom fallback (< 15% short or < 10% weekly)
                    }
                };
                let ba = bucket(a);
                let bb = bucket(b);
                if ba != bb {
                    return ba.cmp(&bb);
                }
                match ba {
                    0 => {
                        // Avoid overloading one slot when spawning parallel subagents (>= 2 running),
                        // while keeping single/sequential turns glued to the soonest-resetting slot.
                        let a_busy = a.active_running_count >= 2;
                        let b_busy = b.active_running_count >= 2;
                        a_busy
                            .cmp(&b_busy)
                            .then_with(|| {
                                a.metrics
                                    .primary_future_reset_at(now)
                                    .cmp(&b.metrics.primary_future_reset_at(now))
                            })
                            .then_with(|| a.active_running_count.cmp(&b.active_running_count))
                            .then_with(|| {
                                b.metrics
                                    .effective_remaining
                                    .unwrap_or(-1.0)
                                    .total_cmp(&a.metrics.effective_remaining.unwrap_or(-1.0))
                            })
                            .then_with(|| b.is_default.cmp(&a.is_default))
                            .then_with(|| a.slot_id.cmp(&b.slot_id))
                    }
                    1 => a
                        .active_running_count
                        .cmp(&b.active_running_count)
                        .then_with(|| {
                            b.metrics
                                .weekly_remaining
                                .or(b.metrics.effective_remaining)
                                .unwrap_or(-1.0)
                                .total_cmp(
                                    &a.metrics
                                        .weekly_remaining
                                        .or(a.metrics.effective_remaining)
                                        .unwrap_or(-1.0),
                                )
                        })
                        .then_with(|| b.is_default.cmp(&a.is_default))
                        .then_with(|| a.slot_id.cmp(&b.slot_id)),
                    _ => b
                        .metrics
                        .effective_remaining
                        .unwrap_or(-1.0)
                        .total_cmp(&a.metrics.effective_remaining.unwrap_or(-1.0))
                        .then_with(|| {
                            b.metrics
                                .weekly_remaining
                                .unwrap_or(-1.0)
                                .total_cmp(&a.metrics.weekly_remaining.unwrap_or(-1.0))
                        })
                        .then_with(|| {
                            a.metrics
                                .primary_future_reset_at(now)
                                .cmp(&b.metrics.primary_future_reset_at(now))
                        })
                        .then_with(|| b.is_default.cmp(&a.is_default))
                        .then_with(|| a.slot_id.cmp(&b.slot_id)),
                }
            }
        }
    });

    eligible.into_iter().map(|c| c.slot_id.clone()).collect()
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
    /// Target account slot queued to take effect once the active healthy turn settles.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_switch_slot_id: Option<String>,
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

/// Requested timing when manually switching a conversation between account slots.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AccountSwitchTiming {
    /// Switch immediately when idle/error/quota-blocked; otherwise queue for turn settle.
    #[default]
    DeferIfBusy,
    /// Atomically interrupt any active turn, settle open gates/messages, and switch immediately.
    InterruptNow,
    /// Cancel any queued deferred switch without disturbing the active turn.
    CancelPending,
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

    #[test]
    fn antigravity_dual_pool_exhaustion_and_weekly_remaining_stay_isolated() {
        use crate::{QuotaProbeStatus, QuotaWindow};

        let now = Utc::now();
        let agy_partial = ProviderQuotaSnapshot {
            provider: ProviderKind::Antigravity,
            status: Some(QuotaProbeStatus::Ready),
            account_slot_id: Some("slot_2".into()),
            account_label: Some("two@example.com".into()),
            windows: vec![
                QuotaWindow {
                    label: "Gemini Models · Weekly Quota".into(),
                    used_percent: 1.0,
                    resets_at: Some(now + chrono::Duration::days(6)),
                    unknown: false,
                },
                QuotaWindow {
                    label: "Gemini Models · 5-Hour Quota".into(),
                    used_percent: 15.0,
                    resets_at: Some(now + chrono::Duration::hours(4)),
                    unknown: false,
                },
                QuotaWindow {
                    label: "Claude & GPT Models · Weekly Quota".into(),
                    used_percent: 100.0,
                    resets_at: Some(now + chrono::Duration::days(3)),
                    unknown: false,
                },
                QuotaWindow {
                    label: "Claude & GPT Models · 5-Hour Quota".into(),
                    used_percent: 100.0,
                    resets_at: Some(now + chrono::Duration::hours(2)),
                    unknown: false,
                },
            ],
            credits_remaining: None,
            error: None,
            updated_at: now,
        };

        assert!(!quota_snapshot_all_pools_exhausted(&agy_partial));
        assert!(!quota_snapshot_pool_exhausted(
            &agy_partial,
            Some("gemini-4-neon")
        ));
        assert!(quota_snapshot_pool_exhausted(
            &agy_partial,
            Some("claude-sonnet-4-6")
        ));
        // Weekly readout ignores tighter 5-hour window for Gemini.
        assert_eq!(
            quota_snapshot_pool_remaining_for_model(&agy_partial, Some("gemini-4-neon"), true),
            Some(99.0)
        );
        assert_eq!(
            quota_snapshot_pool_remaining_for_model(&agy_partial, Some("gemini-4-neon"), false),
            Some(85.0)
        );
        assert_eq!(
            quota_snapshot_pool_remaining_for_model(&agy_partial, Some("claude-sonnet-4-6"), true),
            Some(0.0)
        );
        assert_eq!(
            quota_snapshot_pool_remaining_for_model(&agy_partial, None, true),
            Some(99.0)
        );

        let mut agy_both_exhausted = agy_partial.clone();
        agy_both_exhausted.windows[1].used_percent = 100.0;
        assert!(quota_snapshot_all_pools_exhausted(&agy_both_exhausted));
        assert!(quota_snapshot_pool_exhausted(
            &agy_both_exhausted,
            Some("gemini-4-neon")
        ));

        // Strictly distinct pool check:
        // - Claude 429 with Gemini healthy -> other pool healthy (true)
        assert!(quota_snapshot_other_pool_healthy(
            &agy_partial,
            Some("claude-sonnet-4-6")
        ));
        // - Gemini 429 when Claude is already 0% -> other pool NOT healthy (false)
        assert!(!quota_snapshot_other_pool_healthy(
            &agy_partial,
            Some("gemini-4-neon")
        ));
        // - Unrecognized model string falls back to healthiest pool (99.0), never min(99, 0)
        assert_eq!(
            quota_snapshot_pool_remaining_for_model(&agy_partial, Some("default"), true),
            Some(99.0)
        );
        // - Single-pool provider (Codex) with stale 15% snapshot NEVER claims another pool is healthy
        let codex_stale = ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            status: Some(QuotaProbeStatus::Ready),
            account_slot_id: None,
            account_label: Some("codex@example.com".into()),
            windows: vec![QuotaWindow {
                label: "Codex · 5-Hour Window".into(),
                used_percent: 85.0,
                resets_at: None,
                unknown: false,
            }],
            credits_remaining: None,
            error: None,
            updated_at: now,
        };
        assert!(!quota_snapshot_other_pool_healthy(
            &codex_stale,
            Some("gpt-5.4")
        ));
    }

    #[test]
    fn claude_opus_exhaustion_does_not_exhaust_sonnet_or_whole_slot() {
        use crate::{QuotaProbeStatus, QuotaWindow};

        let now = Utc::now();
        let claude = ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            status: Some(QuotaProbeStatus::Ready),
            account_slot_id: None,
            account_label: Some("user@example.com".into()),
            windows: vec![
                QuotaWindow {
                    label: "Claude · 5-Hour Window".into(),
                    used_percent: 20.0,
                    resets_at: None,
                    unknown: false,
                },
                QuotaWindow {
                    label: "Claude · Weekly Window".into(),
                    used_percent: 30.0,
                    resets_at: None,
                    unknown: false,
                },
                QuotaWindow {
                    label: "Claude · Weekly Opus".into(),
                    used_percent: 100.0,
                    resets_at: None,
                    unknown: false,
                },
            ],
            credits_remaining: None,
            error: None,
            updated_at: now,
        };

        assert!(!quota_snapshot_all_pools_exhausted(&claude));
        assert!(!quota_snapshot_pool_exhausted(
            &claude,
            Some("claude-sonnet-4-6")
        ));
        assert!(quota_snapshot_pool_exhausted(
            &claude,
            Some("claude-opus-4-6")
        ));
        assert_eq!(
            quota_snapshot_pool_remaining_for_model(&claude, Some("claude-sonnet-4-6"), true),
            Some(70.0)
        );
        assert_eq!(
            quota_snapshot_pool_remaining_for_model(&claude, Some("claude-opus-4-6"), true),
            Some(0.0)
        );
    }

    #[test]
    fn failover_policy_deserializes_legacy_json_without_new_session_strategy() {
        let raw = r#"{"mode":"manual","opt_in_confirmed":false,"max_burst_retries":3,"spare_probe_interval_secs":900}"#;
        let decoded: AccountFailoverPolicy = serde_json::from_str(raw).expect("legacy policy");
        assert_eq!(
            decoded.new_session_strategy,
            AccountSelectionStrategy::DefaultSlot
        );
        assert!(decoded.slot_roles.is_empty());
    }

    #[test]
    fn soonest_reset_and_role_ranking_skips_exhausted_preserves_headroom_and_respects_roles() {
        let now = Utc::now();
        let make_cand = |id: &str,
                         is_default: bool,
                         role: AccountSlotSchedulingRole,
                         avail: bool,
                         short_rem: Option<f32>,
                         short_reset_mins: Option<i64>,
                         weekly_rem: Option<f32>,
                         weekly_reset_hours: Option<i64>,
                         running: usize| {
            let short_resets_at = short_reset_mins.map(|m| now + chrono::Duration::minutes(m));
            let weekly_resets_at = weekly_reset_hours.map(|h| now + chrono::Duration::hours(h));
            let eff = match (short_rem, weekly_rem) {
                (Some(s), Some(w)) => Some(s.min(w)),
                (Some(s), None) => Some(s),
                (None, Some(w)) => Some(w),
                (None, None) => None,
            };
            let earliest = match (short_resets_at, weekly_resets_at) {
                (Some(s), Some(w)) => Some(s.min(w)),
                (Some(s), None) => Some(s),
                (None, Some(w)) => Some(w),
                (None, None) => None,
            };
            AccountSlotSelectionCandidate {
                slot_id: id.into(),
                is_default,
                role,
                is_available: avail,
                metrics: SlotPoolQuotaMetrics {
                    short_remaining: short_rem,
                    short_resets_at,
                    weekly_remaining: weekly_rem,
                    weekly_resets_at,
                    effective_remaining: eff,
                    earliest_reset_at: earliest,
                    is_exhausted: eff.is_some_and(|r| r <= 0.01),
                },
                active_running_count: running,
            }
        };

        // 1. DefaultSlot automatically skips an exhausted default slot and picks healthy spare.
        let default_exhausted = vec![
            make_cand(
                "default",
                true,
                AccountSlotSchedulingRole::Auto,
                true,
                Some(0.0),
                Some(30),
                Some(0.0),
                Some(24),
                0,
            ),
            make_cand(
                "slot_1",
                false,
                AccountSlotSchedulingRole::Auto,
                true,
                Some(75.0),
                Some(180),
                Some(80.0),
                Some(96),
                0,
            ),
            make_cand(
                "slot_2",
                false,
                AccountSlotSchedulingRole::Paused,
                true,
                Some(100.0),
                None,
                Some(100.0),
                None,
                0,
            ),
        ];
        let ranked_def = rank_account_slot_candidates(
            &default_exhausted,
            AccountSelectionStrategy::DefaultSlot,
            now,
        );
        assert_eq!(ranked_def, vec!["slot_1"]);

        // 2. SoonestReset prefers healthy ticking slot resetting soonest (slot_soon: 40%, 60m)
        //    over cold 100% slot (slot_cold) and over later reset (slot_later: 85%, 240m),
        //    while avoiding tiny 5% slot (slot_tiny: 5%, 15m) until healthy slots run out!
        let soonest_pool = vec![
            make_cand(
                "slot_tiny",
                false,
                AccountSlotSchedulingRole::Auto,
                true,
                Some(5.0),
                Some(15),
                Some(50.0),
                Some(72),
                0,
            ),
            make_cand(
                "slot_cold",
                false,
                AccountSlotSchedulingRole::Auto,
                true,
                Some(100.0),
                None,
                Some(100.0),
                None,
                0,
            ),
            make_cand(
                "slot_later",
                true,
                AccountSlotSchedulingRole::Auto,
                true,
                Some(85.0),
                Some(240),
                Some(90.0),
                Some(120),
                0,
            ),
            make_cand(
                "slot_soon",
                false,
                AccountSlotSchedulingRole::Auto,
                true,
                Some(40.0),
                Some(60),
                Some(60.0),
                Some(48),
                0,
            ),
            make_cand(
                "slot_standby",
                false,
                AccountSlotSchedulingRole::Standby,
                true,
                Some(90.0),
                Some(30),
                Some(90.0),
                Some(24),
                0,
            ),
            make_cand(
                "slot_paused",
                false,
                AccountSlotSchedulingRole::Paused,
                true,
                Some(95.0),
                Some(10),
                Some(95.0),
                Some(12),
                0,
            ),
        ];
        let ranked_soon = rank_account_slot_candidates(
            &soonest_pool,
            AccountSelectionStrategy::SoonestReset,
            now,
        );
        assert_eq!(
            ranked_soon,
            vec![
                "slot_soon",
                "slot_later",
                "slot_cold",
                "slot_tiny",
                "slot_standby"
            ]
        );

        // 3. Concurrency spill under SoonestReset: once slot_soon already has 2 running sessions,
        //    spill next concurrent spawn to slot_later instead of overloading slot_soon.
        let busy_pool = vec![
            make_cand(
                "slot_soon",
                false,
                AccountSlotSchedulingRole::Auto,
                true,
                Some(40.0),
                Some(60),
                Some(60.0),
                Some(48),
                2,
            ),
            make_cand(
                "slot_later",
                true,
                AccountSlotSchedulingRole::Auto,
                true,
                Some(85.0),
                Some(240),
                Some(90.0),
                Some(120),
                0,
            ),
        ];
        let ranked_busy =
            rank_account_slot_candidates(&busy_pool, AccountSelectionStrategy::SoonestReset, now);
        assert_eq!(ranked_busy, vec!["slot_later", "slot_soon"]);

        // 4. Standby slots take over cleanly once all Auto slots are exhausted.
        let standby_only = vec![
            make_cand(
                "default",
                true,
                AccountSlotSchedulingRole::Auto,
                true,
                Some(0.0),
                Some(45),
                Some(0.0),
                Some(24),
                0,
            ),
            make_cand(
                "slot_standby",
                false,
                AccountSlotSchedulingRole::Standby,
                true,
                Some(80.0),
                Some(180),
                Some(80.0),
                Some(96),
                0,
            ),
            make_cand(
                "slot_paused",
                false,
                AccountSlotSchedulingRole::Paused,
                true,
                Some(100.0),
                None,
                Some(100.0),
                None,
                0,
            ),
        ];
        let ranked_standby = rank_account_slot_candidates(
            &standby_only,
            AccountSelectionStrategy::SoonestReset,
            now,
        );
        assert_eq!(ranked_standby, vec!["slot_standby"]);

        // 5. Verify short (15%) and weekly (10%) headroom floors are evaluated independently,
        //    and unknown future strategy strings fall back cleanly to DefaultSlot.
        let weekly_12_short_80 = SlotPoolQuotaMetrics {
            short_remaining: Some(80.0),
            short_resets_at: Some(now + chrono::Duration::hours(2)),
            weekly_remaining: Some(12.0),
            weekly_resets_at: Some(now + chrono::Duration::days(2)),
            effective_remaining: Some(12.0),
            earliest_reset_at: Some(now + chrono::Duration::hours(2)),
            is_exhausted: false,
        };
        assert!(
            weekly_12_short_80.meets_safe_headroom(),
            "80% short + 12% weekly must clear 15% short / 10% weekly headroom floors independently"
        );
        let future_strategy: AccountSelectionStrategy =
            serde_json::from_str("\"future_unknown_strategy\"").expect("lenient strategy decode");
        assert_eq!(future_strategy, AccountSelectionStrategy::DefaultSlot);
    }
}
