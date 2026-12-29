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

/// Individual top context-window consumer (file read, tool output, skill, or instruction block).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextConsumerItem {
    pub label: String,
    pub category: String,
    pub tokens: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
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
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub top_consumers: Vec<ContextConsumerItem>,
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
            #[serde(default)]
            top_consumers: Vec<ContextConsumerItem>,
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
            top_consumers: raw.top_consumers,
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

/// Compute rounded cache hit percentage (`cache_read / (uncached_input + cache_write + cache_read)`),
/// returning `None` when no cache read occurred.
pub fn compute_cache_hit_pct(
    input_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
) -> Option<u8> {
    if cache_read_tokens == 0 {
        return None;
    }
    let denom = input_tokens
        .saturating_add(cache_read_tokens)
        .saturating_add(cache_write_tokens);
    if denom == 0 {
        return None;
    }
    let pct = ((cache_read_tokens as f64) / (denom as f64) * 100.0)
        .round()
        .clamp(0.0, 100.0) as u8;
    Some(pct)
}

/// Compute rounded single-call cache hit percentage (`cache_read / prompt_tokens`).
///
/// Returns `Some(0)` when `cache_read_tokens == 0` after warm prior context (`had_warm_prior`),
/// so genuine cache resets surface as `0%` instead of silently disappearing, while cold step 1
/// (`!had_warm_prior` and `cache_read_tokens == 0`) returns `None`.
pub fn compute_step_cache_hit_pct(
    prompt_tokens: u64,
    cache_read_tokens: u64,
    had_warm_prior: bool,
) -> Option<u8> {
    if prompt_tokens == 0 {
        return None;
    }
    if cache_read_tokens == 0 {
        return had_warm_prior.then_some(0);
    }
    let effective_read = cache_read_tokens.min(prompt_tokens);
    let pct = ((effective_read as f64) / (prompt_tokens as f64) * 100.0)
        .round()
        .clamp(0.0, 100.0) as u8;
    Some(pct)
}

/// Live or settled runtime performance & token telemetry for a single turn.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct TurnTelemetry {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_tps: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ttft_ms: Option<u64>,
    #[serde(default)]
    pub active_generation_ms: u64,
    #[serde(default)]
    pub total_duration_ms: u64,
    #[serde(default)]
    pub steps: u32,
    #[serde(default)]
    pub model_duration_ms: u64,
    #[serde(default)]
    pub tool_duration_ms: u64,
    #[serde(default)]
    pub ttft_sum_ms: u64,
    #[serde(default)]
    pub ttft_samples: u32,
    #[serde(default)]
    pub input_tokens: u64,
    #[serde(default)]
    pub output_tokens: u64,
    /// Strictly matched-scope output tokens generated during `active_generation_ms` (zero when
    /// no valid live streaming window was observed, preventing billable multi-step totals from
    /// inflating TPS).
    #[serde(default)]
    pub timed_output_tokens: u64,
    #[serde(default)]
    pub cache_read_tokens: u64,
    #[serde(default)]
    pub cache_write_tokens: u64,
    /// Cache hit percentage (`0..=100`) for the latest single LLM inference call in this turn.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_call_cache_hit_pct: Option<u8>,
    /// Number of genuine prefix cache resets (compaction, model switch, eviction) observed in this turn.
    #[serde(default)]
    pub cache_reset_count: u32,
    #[serde(default)]
    pub estimated_cost_usd: f64,
    #[serde(default)]
    pub cost_is_official: bool,
    #[serde(default)]
    pub is_streaming: bool,
    #[serde(default)]
    pub is_estimated: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default)]
    pub updated_at_ms: i64,
}

/// Aggregated session-level timing, throughput, token, cache, and cost telemetry
/// (persisted SQLite history merged cleanly with any active live turn overlay).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct SessionTelemetryStats {
    #[serde(default)]
    pub turns: u64,
    #[serde(default)]
    pub steps: u64,
    #[serde(default)]
    pub model_duration_ms: u64,
    #[serde(default)]
    pub tool_duration_ms: u64,
    #[serde(default)]
    pub active_generation_ms: u64,
    #[serde(default)]
    pub ttft_sum_ms: u64,
    #[serde(default)]
    pub ttft_samples: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_tps: Option<f64>,
    #[serde(default)]
    pub input_tokens: u64,
    #[serde(default)]
    pub output_tokens: u64,
    #[serde(default)]
    pub cache_read_tokens: u64,
    #[serde(default)]
    pub cache_write_tokens: u64,
    /// Authoritative cumulative session cache hit percentage (`0..=100`), computed strictly
    /// over measured (non-estimated) turns so interrupted fallback estimates never dilute cache %.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_hit_pct: Option<u8>,
    /// Most recent measured inference call (or turn) cache hit percentage (`0..=100`),
    /// distinguishing steady-state cache health from cold-start/large-read cumulative dilution.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_cache_hit_pct: Option<u8>,
    /// Cumulative number of genuine prefix cache resets observed across the session.
    #[serde(default)]
    pub cache_reset_count: u64,
    #[serde(default)]
    pub cost_usd: f64,
    #[serde(default)]
    pub cache_savings_usd: f64,
    #[serde(default)]
    pub cost_is_official: bool,
}

/// Authoritative per-session runtime telemetry snapshot (latest/streaming turn + session totals).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct SessionTelemetrySnapshot {
    pub agent_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_turn: Option<TurnTelemetry>,
    #[serde(default)]
    pub session_usage: SessionUsage,
    #[serde(default)]
    pub session_stats: SessionTelemetryStats,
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

    #[test]
    fn session_telemetry_snapshot_roundtrip_and_defaults() {
        let minimal = serde_json::json!({
            "agent_id": "ag_tel_min"
        });
        let parsed_min: SessionTelemetrySnapshot =
            serde_json::from_value(minimal).expect("minimal snapshot deserializes with defaults");
        assert_eq!(parsed_min.agent_id, "ag_tel_min");
        assert!(parsed_min.last_turn.is_none());
        assert_eq!(parsed_min.session_usage.turns, 0);
        assert_eq!(parsed_min.session_stats, SessionTelemetryStats::default());

        let legacy_turn = serde_json::json!({
            "agent_id": "ag_tel_legacy",
            "last_turn": {
                "output_tps": 55.0,
                "ttft_ms": 500,
                "active_generation_ms": 2000,
                "total_duration_ms": 4000,
                "input_tokens": 1000,
                "output_tokens": 110,
                "cache_read_tokens": 500,
                "cache_write_tokens": 0,
                "estimated_cost_usd": 0.01,
                "is_streaming": false,
                "is_estimated": false,
                "updated_at_ms": 1760000000000_i64
            },
            "session_usage": {
                "agent_id": "ag_tel_legacy",
                "turns": 1,
                "input_tokens": 1000,
                "output_tokens": 110,
                "cache_read_tokens": 500,
                "cache_write_tokens": 0,
                "estimated_cost_usd": 0.01,
                "cache_savings_usd": 0.004
            }
        });
        let parsed_legacy: SessionTelemetrySnapshot = serde_json::from_value(legacy_turn)
            .expect("legacy snapshot deserializes with defaults");
        let lt = parsed_legacy.last_turn.expect("legacy last_turn");
        assert_eq!(lt.steps, 0);
        assert_eq!(lt.model_duration_ms, 0);
        assert_eq!(lt.tool_duration_ms, 0);
        assert!(!lt.cost_is_official);
        assert_eq!(lt.last_call_cache_hit_pct, None);
        assert_eq!(lt.cache_reset_count, 0);
        assert_eq!(parsed_legacy.session_stats.turns, 0);
        assert_eq!(parsed_legacy.session_stats.cache_hit_pct, None);
        assert_eq!(parsed_legacy.session_stats.latest_cache_hit_pct, None);
        assert_eq!(parsed_legacy.session_stats.cache_reset_count, 0);

        let full = SessionTelemetrySnapshot {
            agent_id: "ag_tel_1".into(),
            last_turn: Some(TurnTelemetry {
                output_tps: Some(68.4),
                ttft_ms: Some(820),
                active_generation_ms: 4_200,
                total_duration_ms: 19_500,
                steps: 6,
                model_duration_ms: 7_500,
                tool_duration_ms: 11_200,
                ttft_sum_ms: 3_600,
                ttft_samples: 6,
                input_tokens: 14_000,
                output_tokens: 288,
                timed_output_tokens: 288,
                cache_read_tokens: 11_000,
                cache_write_tokens: 500,
                last_call_cache_hit_pct: Some(96),
                cache_reset_count: 1,
                estimated_cost_usd: 0.042,
                cost_is_official: true,
                is_streaming: false,
                is_estimated: false,
                model: Some("claude-opus-4-6".into()),
                updated_at_ms: 1_760_000_000_000,
            }),
            session_usage: SessionUsage {
                agent_id: "ag_tel_1".into(),
                turns: 3,
                input_tokens: 42_000,
                output_tokens: 1_200,
                cache_read_tokens: 30_000,
                cache_write_tokens: 1_500,
                estimated_cost_usd: 0.145,
                cache_savings_usd: 0.09,
            },
            session_stats: SessionTelemetryStats {
                turns: 3,
                steps: 18,
                model_duration_ms: 21_000,
                tool_duration_ms: 34_000,
                active_generation_ms: 15_000,
                ttft_sum_ms: 10_800,
                ttft_samples: 18,
                output_tps: Some(80.0),
                input_tokens: 42_000,
                output_tokens: 1_200,
                cache_read_tokens: 30_000,
                cache_write_tokens: 1_500,
                cache_hit_pct: Some(41),
                latest_cache_hit_pct: Some(96),
                cache_reset_count: 1,
                cost_usd: 0.145,
                cache_savings_usd: 0.09,
                cost_is_official: true,
            },
        };
        let json = serde_json::to_value(&full).expect("serialize full snapshot");
        let decoded: SessionTelemetrySnapshot =
            serde_json::from_value(json).expect("deserialize full snapshot");
        assert_eq!(decoded, full);
    }

    #[test]
    fn cache_hit_percent_helpers_handle_cold_warm_and_reset_cases() {
        assert_eq!(compute_cache_hit_pct(10_000, 0, 0), None);
        assert_eq!(compute_cache_hit_pct(2_500, 7_500, 0), Some(75));
        assert_eq!(compute_cache_hit_pct(1_000, 8_000, 1_000), Some(80));
        assert_eq!(compute_cache_hit_pct(0, 1_000, 0), Some(100));

        assert_eq!(compute_step_cache_hit_pct(0, 0, false), None);
        assert_eq!(compute_step_cache_hit_pct(18_000, 0, false), None);
        assert_eq!(compute_step_cache_hit_pct(18_000, 0, true), Some(0));
        assert_eq!(compute_step_cache_hit_pct(99_394, 96_019, true), Some(97));
    }
}
