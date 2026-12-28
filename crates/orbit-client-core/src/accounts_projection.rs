//! Unified multi-account, quota window parsing/grouping, error classification, Hermes slot
//! parsing, and auto-selection ranking facade wrapping `orbit_protocol::accounts`.
//!
//! Single source of truth eliminating 4–5 divergent client-side copies across Desktop, macOS,
//! iOS, Android, and HarmonyOS.

use std::collections::HashMap;

use chrono::{DateTime, Utc};
use orbit_protocol::{
    AccountFailoverPolicy, AccountSlotAuthState, AccountSlotSchedulingRole,
    AccountSlotSelectionCandidate, ProviderAccountSlot, ProviderKind, ProviderQuotaSnapshot,
    account_slot_role_key, normalize_account_slot_id, quota_snapshot_pool_metrics,
    rank_account_slot_candidates,
};
use serde::{Deserialize, Serialize};

/// Canonical normalized cadence kind for a daemon `QuotaWindow` label.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QuotaWindowKind {
    FiveHour,
    Weekly,
    WeeklyOpus,
    RateLimit,
    Custom,
}

impl QuotaWindowKind {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::FiveHour => "five_hour",
            Self::Weekly => "weekly",
            Self::WeeklyOpus => "weekly_opus",
            Self::RateLimit => "rate_limit",
            Self::Custom => "custom",
        }
    }

    pub const fn sort_rank(self) -> u32 {
        match self {
            Self::FiveHour => 0,
            Self::Weekly => 1,
            Self::WeeklyOpus => 2,
            Self::RateLimit => 3,
            Self::Custom => 4,
        }
    }
}

/// Parsed representation of a raw `QuotaWindow.label`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParsedQuotaWindowLabelView {
    pub raw_label: String,
    pub group: Option<String>,
    pub group_rank: u32,
    pub kind: QuotaWindowKind,
    pub fallback_label: String,
}

/// Parsed representation of a virtual Hermes credential slot (`hermes:<pool>:<credential_id>`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParsedHermesSlotView {
    pub pool: String,
    pub credential_id: String,
}

/// Result of predicting the effective auto-selected account slot for a new session or draft.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PredictedAutoSlotView {
    pub slot_id: String,
    pub source: String,
}

fn canonical_provider_slug(provider: &str) -> &str {
    match provider.trim().to_ascii_lowercase().as_str() {
        "claude" | "claude-code" | "claude_code" => "claude_code",
        "antigravity" | "agy" => "antigravity",
        "codex" => "codex",
        "gemini" | "gemini-cli" | "gemini_cli" => "gemini_cli",
        "hermes" => "hermes",
        _ => provider.trim(),
    }
}

fn is_redundant_provider_prefix(provider: &str, prefix_lower: &str) -> bool {
    match canonical_provider_slug(provider) {
        "codex" => prefix_lower == "codex",
        "claude_code" => matches!(prefix_lower, "claude" | "claude code" | "claude_code"),
        "antigravity" => matches!(prefix_lower, "antigravity" | "agy"),
        "gemini_cli" => matches!(prefix_lower, "gemini cli" | "gemini_cli"),
        _ => false,
    }
}

fn strip_suffix_ascii_ci<'a>(s: &'a str, suffix: &str) -> &'a str {
    if s.len() >= suffix.len() {
        let split = s.len() - suffix.len();
        if s.is_char_boundary(split) && s[split..].eq_ignore_ascii_case(suffix) {
            return s[..split].trim_end();
        }
    }
    s
}

/// Deterministic column sort rank for quota group headings (`Gemini Models` left, `Claude & GPT Models` right).
pub fn quota_group_heading_rank(group: Option<&str>) -> u32 {
    match group {
        Some("Gemini Models") => 0,
        Some("Claude & GPT Models") => 1,
        _ => 100,
    }
}

/// Parse a raw `QuotaWindow.label` into an optional model-group heading, canonical cadence kind,
/// and clean fallback label, matching Desktop / Apple / Android / HarmonyOS verbatim.
pub fn parse_quota_window_label(provider: &str, raw_label: &str) -> ParsedQuotaWindowLabelView {
    let trimmed = raw_label.trim();
    let (raw_prefix, raw_rest) = if let Some((left, right)) = trimmed.split_once('·') {
        let l = left.trim();
        let r = right.trim();
        if !l.is_empty() && !r.is_empty() {
            (Some(l), r)
        } else {
            (None, trimmed)
        }
    } else {
        (None, trimmed)
    };

    let group = raw_prefix.and_then(|prefix| {
        let lower = prefix.to_ascii_lowercase();
        if is_redundant_provider_prefix(provider, &lower) {
            None
        } else if lower == "claude and gpt models" {
            Some("Claude & GPT Models".to_string())
        } else {
            Some(prefix.to_string())
        }
    });

    let mut cleaned = strip_suffix_ascii_ci(raw_rest.trim(), " limit remaining");
    cleaned = strip_suffix_ascii_ci(cleaned, " remaining");
    let without_window = strip_suffix_ascii_ci(cleaned, " window");
    if !without_window.is_empty() {
        cleaned = without_window;
    }

    let kind = match cleaned.to_ascii_lowercase().as_str() {
        "five hour" | "five-hour" | "5-hour" | "5 hour" | "5h" | "5-h" | "five hour limit"
        | "5-hour limit" => QuotaWindowKind::FiveHour,
        "weekly" | "7-day" | "7 day" | "7d" | "seven day" | "weekly limit" => {
            QuotaWindowKind::Weekly
        }
        "weekly opus" | "7-day opus" | "seven day opus" | "opus weekly" | "opus weekly limit" => {
            QuotaWindowKind::WeeklyOpus
        }
        "rate" | "rate limit" => QuotaWindowKind::RateLimit,
        _ => QuotaWindowKind::Custom,
    };

    let fallback_label = if !cleaned.is_empty() {
        cleaned.to_string()
    } else if !raw_rest.is_empty() {
        raw_rest.to_string()
    } else {
        raw_label.to_string()
    };

    let group_rank = quota_group_heading_rank(group.as_deref());
    ParsedQuotaWindowLabelView {
        raw_label: raw_label.to_string(),
        group,
        group_rank,
        kind,
        fallback_label,
    }
}

/// Map raw daemon/HTTP quota probe errors to canonical cross-client i18n keys without leaking
/// filesystem paths or credentials.
pub fn resolve_quota_error_key(raw_error: Option<&str>) -> &'static str {
    let lower = raw_error.unwrap_or_default().trim().to_ascii_lowercase();
    if lower.contains("401")
        || lower.contains("403")
        || lower.contains("unauthorized")
        || lower.contains("invalid_grant")
        || lower.contains("revoked")
        || lower.contains("expired")
    {
        return "usage.quotaErrorAuthExpired";
    }
    if lower.contains("429") || lower.contains("rate limit") || lower.contains("too many requests")
    {
        return "usage.quotaErrorRateLimited";
    }
    if lower.contains("timed out") || lower.contains("timeout") {
        return "usage.quotaErrorTimeout";
    }
    if lower.contains("already in progress") {
        return "usage.quotaErrorBusy";
    }
    if lower.contains("http 5")
        || lower.contains("network")
        || lower.contains("dns")
        || lower.contains("connect")
        || lower.contains("error sending request")
        || lower.contains("failed to send")
    {
        return "usage.quotaErrorUnavailable";
    }
    "usage.quotaErrorGeneric"
}

/// Parse a virtual Hermes account slot ID (`hermes:<pool>:<credential_id>`).
pub fn parse_hermes_slot_id(slot_id: &str) -> Option<ParsedHermesSlotView> {
    let rest = slot_id.trim().strip_prefix("hermes:")?;
    let (pool, credential_id) = rest.split_once(':')?;
    let pool = pool.trim();
    let credential_id = credential_id.trim();
    if pool.is_empty() || credential_id.is_empty() {
        return None;
    }
    Some(ParsedHermesSlotView {
        pool: pool.to_string(),
        credential_id: credential_id.to_string(),
    })
}

fn normalize_path_for_prefix(path: &str) -> String {
    let mut replaced = path.trim().replace('\\', "/");
    if replaced.is_empty() {
        return String::new();
    }
    if replaced.bytes().all(|b| b == b'/') {
        return "/".to_string();
    }
    let bytes = replaced.as_bytes();
    if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
        let lower_drive = (bytes[0] as char).to_ascii_lowercase();
        replaced.replace_range(0..1, &lower_drive.to_string());
        if replaced.len() > 2 && replaced[2..].bytes().all(|b| b == b'/') {
            return format!("{lower_drive}:/");
        }
        return replaced.trim_end_matches('/').to_string();
    }
    replaced.trim_end_matches('/').to_string()
}

/// Resolve the longest ancestor directory prefix match in `project_account_pins`
/// with deterministic tie-breaking across equal-length normalized paths.
pub fn resolve_project_account_slot_id(
    project_pins: &HashMap<String, String>,
    cwd: &str,
) -> Option<String> {
    let target = normalize_path_for_prefix(cwd);
    if target.is_empty() {
        return None;
    }
    let mut best: Option<(usize, String, &str)> = None;
    for (pin_path, slot_id) in project_pins {
        let norm_pin = normalize_path_for_prefix(pin_path);
        let trimmed_slot = slot_id.trim();
        if norm_pin.is_empty() || trimmed_slot.is_empty() {
            continue;
        }
        let matches = target == norm_pin
            || (norm_pin == "/" && target.starts_with('/'))
            || (norm_pin.len() == 3 && norm_pin.ends_with(":/") && target.starts_with(&norm_pin))
            || (target.starts_with(&norm_pin)
                && target.as_bytes().get(norm_pin.len()) == Some(&b'/'));
        if matches {
            let better = match &best {
                None => true,
                Some((best_len, best_raw, _)) => {
                    norm_pin.len() > *best_len
                        || (norm_pin.len() == *best_len && pin_path.as_str() < best_raw.as_str())
                }
            };
            if better {
                best = Some((norm_pin.len(), pin_path.clone(), trimmed_slot));
            }
        }
    }
    best.map(|(_, _, slot)| slot.to_string())
}

/// Predict the effective account slot selected for a provider/model/project using
/// `orbit_protocol::rank_account_slot_candidates` as the single source of truth.
#[allow(clippy::too_many_arguments)]
pub fn predict_auto_selected_slot(
    slots: &[ProviderAccountSlot],
    quotas: &[ProviderQuotaSnapshot],
    policy: &AccountFailoverPolicy,
    project_pins: &HashMap<String, String>,
    active_running_by_slot: &HashMap<String, usize>,
    provider: ProviderKind,
    model: Option<&str>,
    project_cwd: Option<&str>,
    default_slot_id: Option<&str>,
    now: DateTime<Utc>,
) -> Option<PredictedAutoSlotView> {
    let provider_slots: Vec<&ProviderAccountSlot> =
        slots.iter().filter(|s| s.provider == provider).collect();
    if provider_slots.is_empty() {
        return None;
    }

    let build_candidate = |slot: &ProviderAccountSlot| -> AccountSlotSelectionCandidate {
        let role = policy
            .slot_roles
            .get(&account_slot_role_key(provider, &slot.slot_id))
            .copied()
            .unwrap_or(AccountSlotSchedulingRole::Auto);
        let norm_slot = normalize_account_slot_id(Some(&slot.slot_id));
        let matching_quota = quotas
            .iter()
            .find(|q| {
                q.provider == provider
                    && (normalize_account_slot_id(q.account_slot_id.as_deref()) == norm_slot
                        || (slot.is_system_default && q.account_slot_id.is_none()))
            })
            .filter(|q| q.error.is_none());
        let metrics = matching_quota
            .map(|q| quota_snapshot_pool_metrics(q, model))
            .unwrap_or_default();
        // Mirrors daemon `account_slots.rs`: allow Ready & unprobed Unknown slots (and expired
        // cooldowns); only block AuthRequired / Unauthenticated / Exhausted or active cooldown.
        let auth_blocked = matches!(
            slot.auth_state,
            AccountSlotAuthState::AuthRequired
                | AccountSlotAuthState::Unauthenticated
                | AccountSlotAuthState::Exhausted
        );
        let in_cooldown = slot.cooldown_until.is_some_and(|until| until > now);
        let is_available = !auth_blocked && !in_cooldown && !metrics.is_exhausted;
        let is_default = if let Some(explicit_default) = default_slot_id {
            slot.slot_id == explicit_default
        } else {
            slot.is_default || slot.is_system_default
        };
        AccountSlotSelectionCandidate {
            slot_id: slot.slot_id.clone(),
            is_default,
            role,
            is_available,
            metrics,
            active_running_count: active_running_by_slot
                .get(&slot.slot_id)
                .copied()
                .unwrap_or(0),
        }
    };

    let candidates: Vec<AccountSlotSelectionCandidate> =
        provider_slots.iter().map(|s| build_candidate(s)).collect();

    // 1. Check longest-prefix project pin when the pinned slot is eligible (available, unexhausted, non-paused).
    if let Some(cwd) = project_cwd
        && let Some(pinned_id) = resolve_project_account_slot_id(project_pins, cwd)
        && candidates.iter().any(|c| {
            c.slot_id == pinned_id
                && c.is_available
                && !c.metrics.is_exhausted
                && c.role != AccountSlotSchedulingRole::Paused
        })
    {
        return Some(PredictedAutoSlotView {
            slot_id: pinned_id,
            source: "project_pin".to_string(),
        });
    }

    // 2. Delegate directly to canonical `orbit_protocol::rank_account_slot_candidates`.
    let ranked = rank_account_slot_candidates(&candidates, policy.new_session_strategy, now);
    ranked
        .into_iter()
        .next()
        .map(|slot_id| PredictedAutoSlotView {
            slot_id,
            source: "host_policy".to_string(),
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quota_window_parser_normalizes_groups_and_cadences() {
        let p1 = parse_quota_window_label(
            "antigravity",
            "Claude and GPT Models · 5-Hour Limit Remaining",
        );
        assert_eq!(p1.group.as_deref(), Some("Claude & GPT Models"));
        assert_eq!(p1.group_rank, 1);
        assert_eq!(p1.kind, QuotaWindowKind::FiveHour);

        let p2 = parse_quota_window_label("codex", "Codex · Weekly Window");
        assert_eq!(p2.group, None);
        assert_eq!(p2.kind, QuotaWindowKind::Weekly);

        let p3 = parse_quota_window_label("antigravity", "Gemini Models · 7-day Opus remaining");
        assert_eq!(p3.group.as_deref(), Some("Gemini Models"));
        assert_eq!(p3.group_rank, 0);
        assert_eq!(p3.kind, QuotaWindowKind::WeeklyOpus);
    }

    #[test]
    fn quota_error_classifier_and_hermes_slot_parser_match_golden_vectors() {
        assert_eq!(
            resolve_quota_error_key(Some("HTTP 401 Unauthorized")),
            "usage.quotaErrorAuthExpired"
        );
        assert_eq!(
            resolve_quota_error_key(Some("HTTP 429 too many requests")),
            "usage.quotaErrorRateLimited"
        );
        assert_eq!(
            resolve_quota_error_key(Some("request timed out")),
            "usage.quotaErrorTimeout"
        );
        assert_eq!(
            resolve_quota_error_key(Some("refresh already in progress")),
            "usage.quotaErrorBusy"
        );
        assert_eq!(
            resolve_quota_error_key(Some("HTTP 503 service unavailable")),
            "usage.quotaErrorUnavailable"
        );
        assert_eq!(resolve_quota_error_key(None), "usage.quotaErrorGeneric");

        let hermes = parse_hermes_slot_id("hermes:openai:cred_42").expect("parse hermes");
        assert_eq!(hermes.pool, "openai");
        assert_eq!(hermes.credential_id, "cred_42");
        assert_eq!(parse_hermes_slot_id("slot_1"), None);
    }

    #[test]
    fn project_pin_matches_longest_ancestor_directory() {
        let mut pins = HashMap::new();
        pins.insert("/Users/jess/Code".into(), "slot_general".into());
        pins.insert("/Users/jess/Code/orbit".into(), "slot_orbit".into());
        assert_eq!(
            resolve_project_account_slot_id(&pins, "/Users/jess/Code/orbit/crates/orbit-cli")
                .as_deref(),
            Some("slot_orbit")
        );
        assert_eq!(
            resolve_project_account_slot_id(&pins, "/Users/jess/Code/orbit-other").as_deref(),
            Some("slot_general")
        );

        // Root slash preservation and Windows drive-letter case insensitivity.
        let mut win_pins = HashMap::new();
        win_pins.insert("///".into(), "slot_root".into());
        win_pins.insert(r"C:\Users\Orbit".into(), "slot_win".into());
        assert_eq!(
            resolve_project_account_slot_id(&win_pins, "/var/data").as_deref(),
            Some("slot_root")
        );
        assert_eq!(
            resolve_project_account_slot_id(&win_pins, r"c:\Users\Orbit\repo").as_deref(),
            Some("slot_win")
        );

        // Unprobed Unknown slots remain eligible (matching daemon account_slots.rs).
        let now = Utc::now();
        let unknown_slot = ProviderAccountSlot {
            slot_id: "slot_1".into(),
            provider: ProviderKind::Codex,
            label: "Primary".into(),
            isolation_kind: Default::default(),
            account_email: None,
            is_system_default: true,
            principal_hash: None,
            is_default: true,
            auth_state: AccountSlotAuthState::Unknown,
            cooldown_until: None,
            created_at: now,
            last_used_at: None,
        };
        let pred = predict_auto_selected_slot(
            &[unknown_slot],
            &[],
            &AccountFailoverPolicy::default(),
            &HashMap::new(),
            &HashMap::new(),
            ProviderKind::Codex,
            None,
            None,
            None,
            now,
        );
        assert_eq!(pred.map(|p| p.slot_id).as_deref(), Some("slot_1"));
    }
}
