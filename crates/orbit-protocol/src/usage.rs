//! Usage insights, cost/token ledger, quota depletion forecasting, and context occupancy wire types.

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

/// Typed classification of an upstream provider quota/rate-limit signal.
///
/// Crucially distinguishes transient concurrency limits (`BurstBackoff`) from true quota-window
/// depletion (`EntitlementExhausted`) and authentication errors (`AuthRequired`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QuotaSignalKind {
    Available,
    BurstBackoff,
    EntitlementExhausted,
    AuthRequired,
    #[default]
    Unknown,
}

/// Structured classification result for an upstream provider error or usage probe.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QuotaSignal {
    pub kind: QuotaSignalKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status_code: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_after_secs: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resets_at: Option<DateTime<Utc>>,
    #[serde(default)]
    pub message: String,
}

/// Single persisted turn-level token & cost ledger entry.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UsageLedgerEntry {
    pub id: String,
    pub agent_id: String,
    pub workspace_cwd: String,
    pub provider: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_slot_id: Option<String>,
    pub model: String,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub estimated_cost_usd: f64,
    pub cache_savings_usd: f64,
    pub recorded_at_ms: i64,
}

/// Aggregated daily usage point (`YYYY-MM-DD`, UTC).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UsageDailyPoint {
    pub date: String,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    #[serde(default)]
    pub cache_write_tokens: u64,
    pub cost_usd: f64,
    pub turns: u32,
}

/// Aggregated usage breakdown by `(provider, model)`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UsageModelBreakdown {
    pub provider: String,
    pub model: String,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    #[serde(default)]
    pub cache_write_tokens: u64,
    pub cost_usd: f64,
    pub turns: u32,
}

/// Aggregated usage breakdown by project / workspace directory.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UsageProjectBreakdown {
    pub workspace_cwd: String,
    pub cost_usd: f64,
    pub total_tokens: u64,
    pub turns: u32,
}

/// Observed burn-rate & depletion forecast for a provider quota window.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct QuotaDepletionForecast {
    pub provider: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_slot_id: Option<String>,
    pub window_label: String,
    pub remaining_percent: f64,
    pub burn_rate_pct_per_hour: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub estimated_depletion_secs: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resets_in_secs: Option<u64>,
    pub likely_to_exhaust_before_reset: bool,
}

/// Single non-overlapping segment within an agent's context window occupancy breakdown.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ContextSegment {
    /// Canonical category slug: `instructions`, `rules`, `skills`, `history`, `tool_outputs`, `reasoning`, `free`.
    pub category: String,
    pub label: String,
    pub tokens: u64,
    pub percent: f64,
}

/// Coarse severity tier for context-window occupancy pills across all clients.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ContextOccupancyLevel {
    #[default]
    Normal,
    Warning,
    Critical,
}

impl ContextOccupancyLevel {
    pub const WARNING_THRESHOLD_PERCENT: f64 = 70.0;
    pub const CRITICAL_THRESHOLD_PERCENT: f64 = 90.0;

    /// Maps a context-window occupancy percentage (`0.0..=100.0`) to a canonical severity level.
    pub fn from_percent(occupancy_percent: f64) -> Self {
        if !occupancy_percent.is_finite() {
            return Self::Normal;
        }
        if occupancy_percent >= Self::CRITICAL_THRESHOLD_PERCENT {
            Self::Critical
        } else if occupancy_percent >= Self::WARNING_THRESHOLD_PERCENT {
            Self::Warning
        } else {
            Self::Normal
        }
    }
}

/// Full context-window occupancy snapshot for a specific agent session.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ContextOccupancyBreakdown {
    pub agent_id: String,
    pub model: String,
    pub context_window_tokens: u64,
    pub total_used_tokens: u64,
    pub occupancy_percent: f64,
    pub level: ContextOccupancyLevel,
    pub segments: Vec<ContextSegment>,
}

impl<'de> Deserialize<'de> for ContextOccupancyBreakdown {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        #[derive(Deserialize)]
        struct RawContextOccupancyBreakdown {
            agent_id: String,
            model: String,
            context_window_tokens: u64,
            total_used_tokens: u64,
            occupancy_percent: f64,
            #[serde(default)]
            level: Option<ContextOccupancyLevel>,
            segments: Vec<ContextSegment>,
        }
        let raw = RawContextOccupancyBreakdown::deserialize(deserializer)?;
        let level = raw
            .level
            .unwrap_or_else(|| ContextOccupancyLevel::from_percent(raw.occupancy_percent));
        Ok(Self {
            agent_id: raw.agent_id,
            model: raw.model,
            context_window_tokens: raw.context_window_tokens,
            total_used_tokens: raw.total_used_tokens,
            occupancy_percent: raw.occupancy_percent,
            level,
            segments: raw.segments,
        })
    }
}

/// Host-wide usage insights & quota depletion forecast payload.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct UsageInsightsSnapshot {
    pub days: u32,
    pub total_cost_usd: f64,
    pub total_cache_savings_usd: f64,
    pub total_input_tokens: u64,
    pub total_output_tokens: u64,
    pub total_cache_read_tokens: u64,
    #[serde(default)]
    pub total_cache_write_tokens: u64,
    pub total_turns: u32,
    #[serde(default)]
    pub daily: Vec<UsageDailyPoint>,
    #[serde(default)]
    pub by_model: Vec<UsageModelBreakdown>,
    #[serde(default)]
    pub by_project: Vec<UsageProjectBreakdown>,
    #[serde(default)]
    pub forecasts: Vec<QuotaDepletionForecast>,
}

/// Totals for one session across all retained turn-level ledger entries.
#[derive(Debug, Default, Clone, PartialEq, Serialize, Deserialize)]
pub struct SessionUsage {
    pub agent_id: String,
    pub turns: u64,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub estimated_cost_usd: f64,
    pub cache_savings_usd: f64,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn context_occupancy_level_thresholds_are_canonical() {
        assert_eq!(
            ContextOccupancyLevel::from_percent(0.0),
            ContextOccupancyLevel::Normal
        );
        assert_eq!(
            ContextOccupancyLevel::from_percent(69.9),
            ContextOccupancyLevel::Normal
        );
        assert_eq!(
            ContextOccupancyLevel::from_percent(70.0),
            ContextOccupancyLevel::Warning
        );
        assert_eq!(
            ContextOccupancyLevel::from_percent(89.9),
            ContextOccupancyLevel::Warning
        );
        assert_eq!(
            ContextOccupancyLevel::from_percent(90.0),
            ContextOccupancyLevel::Critical
        );
        assert_eq!(
            ContextOccupancyLevel::from_percent(105.0),
            ContextOccupancyLevel::Critical
        );
        assert_eq!(
            ContextOccupancyLevel::from_percent(f64::NAN),
            ContextOccupancyLevel::Normal
        );
        assert_eq!(
            ContextOccupancyLevel::from_percent(f64::INFINITY),
            ContextOccupancyLevel::Normal
        );
    }

    #[test]
    fn context_occupancy_breakdown_derives_level_when_omitted_by_legacy_daemon() {
        for (pct, expected) in [
            (50.0, ContextOccupancyLevel::Normal),
            (70.0, ContextOccupancyLevel::Warning),
            (90.0, ContextOccupancyLevel::Critical),
            (105.0, ContextOccupancyLevel::Critical),
        ] {
            let json = serde_json::json!({
                "agent_id": "ag_1",
                "model": "claude-sonnet-4-6",
                "context_window_tokens": 200_000,
                "total_used_tokens": 100_000,
                "occupancy_percent": pct,
                "segments": []
            });
            let parsed: ContextOccupancyBreakdown =
                serde_json::from_value(json).expect("legacy breakdown json must deserialize");
            assert_eq!(parsed.level, expected, "pct={pct}");
        }
    }
}
