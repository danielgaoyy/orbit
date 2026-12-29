//! Authoritative per-turn & per-session streaming TPS, TTFT, step count, model/tool durations,
//! active generation window, and token/cache/cost telemetry.

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::Path;
use std::sync::Arc;

use chrono::Utc;
use orbit_protocol::{
    SessionTelemetrySnapshot, SessionTelemetryStats, SessionUsage, ToolCallStatus, TurnTelemetry,
    UsageLedgerEntry,
};
use orbit_store::{SessionTelemetryTotals, TurnTimingMetrics, UsageEntryKind};

use super::slots::AgentSlotState;
use super::{AgentOrchestrator, DaemonBroadcast};

const SLIDING_WINDOW_MS: i64 = 2_000;
const MAX_CHUNK_GAP_MS: i64 = 2_500;
const MAX_STEP_WAIT_MS: i64 = 120_000;
const MAX_TOOL_SPAN_MS: i64 = 1_800_000;
const MIN_LIVE_WINDOW_MS: i64 = 350;
const MIN_LIVE_TOKENS: u64 = 6;
const MIN_ACTIVE_GEN_MS: u64 = 250;
const LIVE_EMIT_INTERVAL_MS: i64 = 350;
const MAX_PLAUSIBLE_TPS: f64 = 5_000.0;
const MIN_PLAUSIBLE_TPS: f64 = 0.1;

#[derive(Debug, Clone)]
pub(super) struct SettledTurnUsage {
    pub(super) input_tokens: u64,
    pub(super) output_tokens: u64,
    pub(super) cache_read_tokens: u64,
    pub(super) cache_write_tokens: u64,
    pub(super) inference_steps: Option<u32>,
    pub(super) last_call_cache_hit_pct: Option<u8>,
    pub(super) cache_reset_count: u32,
    pub(super) estimated_cost_usd: f64,
    pub(super) cost_is_official: bool,
    pub(super) is_estimated: bool,
    pub(super) model: Option<String>,
}

#[derive(Debug, Clone)]
pub(super) struct LiveUsageProgressInput<'a> {
    pub(super) home_dir: Option<&'a Path>,
    pub(super) provider_slug: Option<&'a str>,
    pub(super) input_tokens: u64,
    pub(super) output_tokens: u64,
    pub(super) cache_read_tokens: u64,
    pub(super) cache_write_tokens: u64,
    pub(super) last_call_prompt_tokens: Option<u64>,
    pub(super) inference_steps: Option<u32>,
    pub(super) last_call_cache_hit_pct: Option<u8>,
    pub(super) cache_reset_count: u32,
    pub(super) reported_cost_usd: Option<f64>,
    pub(super) model: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
struct LiveTurnUsage {
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    last_call_cache_hit_pct: Option<u8>,
    cache_reset_count: u32,
    estimated_cost_usd: f64,
    cache_savings_usd: f64,
    cost_is_official: bool,
    model: Option<String>,
}

fn clamp_tps(raw: f64) -> Option<f64> {
    if !raw.is_finite() || raw < MIN_PLAUSIBLE_TPS {
        return None;
    }
    Some(raw.min(MAX_PLAUSIBLE_TPS))
}

#[derive(Debug, Default)]
pub(super) struct TurnTelemetryTracker {
    pub(super) is_active: bool,
    turn_seq: u64,
    active_turn_id: Option<String>,
    last_settled_turn_id: Option<String>,
    turn_started_at_ms: i64,
    first_token_at_ms: Option<i64>,
    last_stream_chunk_at_ms: Option<i64>,
    last_stream_item_id: Option<String>,
    last_live_emit_ms: i64,
    last_usage_emit_ms: i64,
    active_generation_ms: u64,
    model_duration_ms: u64,
    tool_duration_ms: u64,
    steps: u32,
    authoritative_steps: Option<u32>,
    current_step_counted: bool,
    step_llm_wait_started_at_ms: Option<i64>,
    step_first_token_seen: bool,
    active_tool_ids: HashSet<String>,
    tool_span_started_at_ms: Option<i64>,
    in_human_gate: bool,
    ttft_sum_ms: u64,
    ttft_samples: u32,
    paused_for_tool_or_gate: bool,
    saw_tool_or_gate: bool,
    model: Option<String>,
    item_token_counts: HashMap<String, u32>,
    item_weighted_units: HashMap<String, (usize, usize)>,
    est_output_tokens: u64,
    /// Estimated tokens strictly generated during measured live-streaming intervals
    /// (`is_live_streaming == true`, same item, `dt <= MAX_CHUNK_GAP_MS`). Always scope-matched
    /// with `active_generation_ms` so unstreamed multi-step tokens never inflate TPS.
    timed_stream_tokens: u64,
    /// Cumulative `(timestamp_ms, timed_stream_tokens)` anchors inside the current contiguous
    /// live-streaming segment.
    sliding_samples: VecDeque<(i64, u64)>,
    live_usage: Option<LiveTurnUsage>,
    pub(super) last_settled: Option<TurnTelemetry>,
}

impl TurnTelemetryTracker {
    pub(super) fn current_turn_seq(&self) -> u64 {
        self.turn_seq
    }

    pub(super) fn active_turn_id(&self) -> Option<&str> {
        self.active_turn_id.as_deref()
    }

    pub(super) fn last_settled_turn_id(&self) -> Option<&str> {
        self.last_settled_turn_id.as_deref()
    }

    fn reset_stream_segment(&mut self) {
        self.last_stream_chunk_at_ms = None;
        self.last_stream_item_id = None;
        self.sliding_samples.clear();
    }

    pub(super) fn on_turn_started(
        &mut self,
        now_ms: i64,
        turn_id: Option<&str>,
        model: Option<String>,
    ) {
        let normalized_tid = turn_id.map(str::trim).filter(|s| !s.is_empty());
        let normalized_model = model
            .map(|m| m.trim().to_string())
            .filter(|m| !m.is_empty());
        if self.is_active
            && (normalized_tid.is_none()
                || self.active_turn_id.is_none()
                || self.active_turn_id.as_deref() == normalized_tid)
        {
            if self.active_turn_id.is_none() && normalized_tid.is_some() {
                self.active_turn_id = normalized_tid.map(ToOwned::to_owned);
            }
            if normalized_model.is_some() {
                self.model = normalized_model;
            }
            if self.in_human_gate {
                self.on_human_gate_exited(now_ms);
            }
            return;
        }
        self.reset_active_only();
        self.turn_seq = self.turn_seq.wrapping_add(1);
        self.is_active = true;
        self.active_turn_id = normalized_tid.map(ToOwned::to_owned);
        self.turn_started_at_ms = now_ms;
        self.step_llm_wait_started_at_ms = Some(now_ms);
        self.model = normalized_model;
    }

    /// Record cumulative `full_text` for a thinking/assistant `item_id`.
    /// When `is_live_streaming` is `false` (final snapshot or transcript replay), the text updates
    /// token/step baselines without contributing to live-streaming `active_generation_ms` or
    /// `timed_stream_tokens`.
    /// Returns `true` when throttled live telemetry should be broadcast.
    pub(super) fn on_stream_text(
        &mut self,
        item_id: &str,
        full_text: &str,
        is_live_streaming: bool,
        now_ms: i64,
    ) -> bool {
        let (prev_len, prev_units) = self
            .item_weighted_units
            .get(item_id)
            .copied()
            .unwrap_or((0, 0));
        let prev_total = self.item_token_counts.get(item_id).copied().unwrap_or(0);
        let new_units = if prev_len > 0
            && prev_units > 0
            && full_text.len() > prev_len
            && full_text.is_char_boundary(prev_len)
        {
            prev_units.saturating_add(crate::rules::estimate_weighted_units(
                &full_text[prev_len..],
            ))
        } else if prev_units == 0 && full_text.trim().is_empty() {
            return false;
        } else {
            crate::rules::estimate_weighted_units(full_text)
        };
        let new_total = new_units.div_ceil(4).min(u32::MAX as usize) as u32;
        if new_total <= prev_total {
            if !is_live_streaming {
                self.reset_stream_segment();
            }
            return false;
        }
        let delta = new_total - prev_total;
        if !self.is_active {
            self.on_turn_started(now_ms, None, None);
        }
        if !self.active_tool_ids.is_empty() {
            if !self.in_human_gate {
                self.flush_open_tool_span(now_ms);
            } else {
                self.tool_span_started_at_ms = None;
            }
            self.active_tool_ids.clear();
            self.current_step_counted = false;
            self.step_first_token_seen = false;
        }
        if self.in_human_gate {
            self.in_human_gate = false;
        }
        self.item_weighted_units
            .insert(item_id.to_string(), (full_text.len(), new_units));
        self.item_token_counts
            .insert(item_id.to_string(), new_total);
        self.est_output_tokens = self.est_output_tokens.saturating_add(u64::from(delta));

        if !self.current_step_counted {
            self.steps = self.steps.saturating_add(1);
            self.current_step_counted = true;
        }
        if !self.step_first_token_seen {
            self.step_first_token_seen = true;
            if self.first_token_at_ms.is_none() {
                self.first_token_at_ms = Some(now_ms);
            }
            if let Some(wait_start) = self.step_llm_wait_started_at_ms.take() {
                let wait_ms = now_ms.saturating_sub(wait_start).clamp(0, MAX_STEP_WAIT_MS) as u64;
                self.model_duration_ms = self.model_duration_ms.saturating_add(wait_ms);
                if wait_ms > 0 {
                    self.ttft_sum_ms = self.ttft_sum_ms.saturating_add(wait_ms);
                    self.ttft_samples = self.ttft_samples.saturating_add(1);
                }
            }
        }
        if !is_live_streaming {
            self.reset_stream_segment();
        } else {
            let same_item = self.last_stream_item_id.as_deref() == Some(item_id);
            let mut joined_segment = false;
            if !self.paused_for_tool_or_gate
                && same_item
                && let Some(prev_ts) = self.last_stream_chunk_at_ms
            {
                let dt = now_ms.saturating_sub(prev_ts);
                if dt > 0 && dt <= MAX_CHUNK_GAP_MS {
                    let dt_u64 = dt as u64;
                    self.active_generation_ms = self.active_generation_ms.saturating_add(dt_u64);
                    self.model_duration_ms = self.model_duration_ms.saturating_add(dt_u64);
                    self.timed_stream_tokens =
                        self.timed_stream_tokens.saturating_add(u64::from(delta));
                    self.sliding_samples
                        .push_back((now_ms, self.timed_stream_tokens));
                    joined_segment = true;
                } else if dt == 0 {
                    if self.sliding_samples.len() >= 2 {
                        self.timed_stream_tokens =
                            self.timed_stream_tokens.saturating_add(u64::from(delta));
                        if let Some(back) = self.sliding_samples.back_mut() {
                            back.1 = self.timed_stream_tokens;
                        }
                    } else if let Some(back) = self.sliding_samples.back_mut() {
                        back.0 = now_ms;
                        back.1 = self.timed_stream_tokens;
                    }
                    joined_segment = true;
                }
            }
            if !joined_segment {
                self.sliding_samples.clear();
                self.sliding_samples
                    .push_back((now_ms, self.timed_stream_tokens));
            }
            self.paused_for_tool_or_gate = false;
            self.last_stream_chunk_at_ms = Some(now_ms);
            self.last_stream_item_id = Some(item_id.to_string());

            let cutoff = now_ms.saturating_sub(SLIDING_WINDOW_MS);
            while self.sliding_samples.len() > 2
                && self
                    .sliding_samples
                    .get(1)
                    .is_some_and(|(ts, _)| *ts <= cutoff)
            {
                self.sliding_samples.pop_front();
            }
        }

        if self.last_live_emit_ms == 0
            || now_ms.saturating_sub(self.last_live_emit_ms) >= LIVE_EMIT_INTERVAL_MS
        {
            self.last_live_emit_ms = now_ms;
            true
        } else {
            false
        }
    }

    pub(super) fn on_tool_call(
        &mut self,
        call_id: &str,
        status: ToolCallStatus,
        is_background: bool,
        now_ms: i64,
    ) -> bool {
        if !self.is_active || is_background || call_id.trim().is_empty() {
            return false;
        }
        match status {
            ToolCallStatus::Running => {
                self.paused_for_tool_or_gate = true;
                self.saw_tool_or_gate = true;
                self.reset_stream_segment();
                if !self.current_step_counted {
                    self.steps = self.steps.saturating_add(1);
                    self.current_step_counted = true;
                    if let Some(wait_start) = self.step_llm_wait_started_at_ms.take() {
                        let wait_ms =
                            now_ms.saturating_sub(wait_start).clamp(0, MAX_STEP_WAIT_MS) as u64;
                        self.model_duration_ms = self.model_duration_ms.saturating_add(wait_ms);
                    }
                }
                self.active_tool_ids.insert(call_id.to_string());
                if !self.in_human_gate && self.tool_span_started_at_ms.is_none() {
                    self.tool_span_started_at_ms = Some(now_ms);
                }
            }
            ToolCallStatus::Completed | ToolCallStatus::Failed | ToolCallStatus::Denied => {
                self.active_tool_ids.remove(call_id);
                if self.active_tool_ids.is_empty() {
                    if !self.in_human_gate {
                        self.flush_open_tool_span(now_ms);
                        self.step_llm_wait_started_at_ms = Some(now_ms);
                    } else {
                        self.tool_span_started_at_ms = None;
                    }
                    self.current_step_counted = false;
                    self.step_first_token_seen = false;
                }
            }
        }
        if self.last_live_emit_ms == 0
            || now_ms.saturating_sub(self.last_live_emit_ms) >= LIVE_EMIT_INTERVAL_MS
        {
            self.last_live_emit_ms = now_ms;
            true
        } else {
            false
        }
    }

    pub(super) fn on_human_gate_entered(&mut self, now_ms: i64) {
        if !self.is_active {
            return;
        }
        if !self.in_human_gate {
            self.flush_open_tool_span(now_ms);
        } else {
            self.tool_span_started_at_ms = None;
        }
        self.step_llm_wait_started_at_ms = None;
        self.in_human_gate = true;
        self.paused_for_tool_or_gate = true;
        self.saw_tool_or_gate = true;
        self.reset_stream_segment();
    }

    pub(super) fn on_human_gate_exited(&mut self, now_ms: i64) {
        if !self.is_active || !self.in_human_gate {
            return;
        }
        self.in_human_gate = false;
        if !self.active_tool_ids.is_empty() {
            if self.tool_span_started_at_ms.is_none() {
                self.tool_span_started_at_ms = Some(now_ms);
            }
        } else if !self.step_first_token_seen && self.step_llm_wait_started_at_ms.is_none() {
            self.step_llm_wait_started_at_ms = Some(now_ms);
        }
    }

    pub(super) fn on_live_usage_progress(
        &mut self,
        input: LiveUsageProgressInput<'_>,
        now_ms: i64,
    ) -> bool {
        if !self.is_active {
            return false;
        }
        let mut steps_changed = false;
        if let Some(steps) = input.inference_steps.filter(|&s| s > 0)
            && self.authoritative_steps != Some(steps)
        {
            self.authoritative_steps = Some(steps);
            steps_changed = true;
        }
        let normalized_model = input
            .model
            .map(|m| m.trim().to_string())
            .filter(|m| !m.is_empty())
            .or_else(|| self.model.clone());
        let effective_provider = input.provider_slug.unwrap_or("unknown");
        let effective_model = normalized_model
            .as_deref()
            .filter(|m| !m.trim().is_empty())
            .unwrap_or(effective_provider);
        let (table_cost, table_savings) = crate::usage::estimate_at(
            input.home_dir,
            effective_provider,
            effective_model,
            [
                input.input_tokens,
                input.output_tokens,
                input.cache_read_tokens,
                input.cache_write_tokens,
            ],
            input.last_call_prompt_tokens.unwrap_or(input.input_tokens),
        );
        let (estimated_cost_usd, cost_is_official) = match input.reported_cost_usd {
            Some(c) if c.is_finite() && c >= 0.0 => (c, true),
            _ => (table_cost, false),
        };
        let next = LiveTurnUsage {
            input_tokens: input.input_tokens,
            output_tokens: input.output_tokens,
            cache_read_tokens: input.cache_read_tokens,
            cache_write_tokens: input.cache_write_tokens,
            last_call_cache_hit_pct: input.last_call_cache_hit_pct,
            cache_reset_count: input.cache_reset_count,
            estimated_cost_usd,
            cache_savings_usd: table_savings,
            cost_is_official,
            model: normalized_model.clone(),
        };
        if normalized_model.is_some() && self.model.is_none() {
            self.model = normalized_model;
        }
        let was_empty = self.live_usage.is_none();
        if self.live_usage.as_ref() == Some(&next) && !steps_changed {
            return false;
        }
        self.live_usage = Some(next);
        if was_empty
            || self.last_usage_emit_ms == 0
            || now_ms.saturating_sub(self.last_usage_emit_ms) >= LIVE_EMIT_INTERVAL_MS
        {
            self.last_usage_emit_ms = now_ms;
            true
        } else {
            false
        }
    }

    pub(super) fn on_turn_settled(
        &mut self,
        input: SettledTurnUsage,
        now_ms: i64,
    ) -> TurnTelemetry {
        let model = input
            .model
            .map(|m| m.trim().to_string())
            .filter(|m| !m.is_empty())
            .or_else(|| self.model.clone());

        let (
            ttft_ms,
            total_duration_ms,
            active_gen_ms,
            timed_stream_tokens,
            est_output_tokens,
            saw_tool_or_gate,
            steps,
            model_duration_ms,
            tool_duration_ms,
            ttft_sum_ms,
            ttft_samples,
            settled_turn_id,
        ) = if self.is_active {
            if !self.in_human_gate {
                self.flush_open_tool_span(now_ms);
            } else {
                self.tool_span_started_at_ms = None;
            }
            self.active_tool_ids.clear();
            let ttft = self
                .first_token_at_ms
                .map(|ft| ft.saturating_sub(self.turn_started_at_ms).max(0) as u64);
            let total = now_ms.saturating_sub(self.turn_started_at_ms).max(0) as u64;
            let heuristic_steps = if self.steps > 0 {
                self.steps
            } else if self.first_token_at_ms.is_some()
                || input.output_tokens > 0
                || input.input_tokens > 0
                || input.cache_read_tokens > 0
            {
                1
            } else {
                0
            };
            let resolved_steps = input
                .inference_steps
                .filter(|&s| s > 0)
                .or(self.authoritative_steps.filter(|&s| s > 0))
                .unwrap_or(heuristic_steps);
            (
                ttft,
                total,
                self.active_generation_ms,
                self.timed_stream_tokens,
                self.est_output_tokens,
                self.saw_tool_or_gate,
                resolved_steps,
                self.model_duration_ms,
                self.tool_duration_ms,
                self.ttft_sum_ms,
                self.ttft_samples,
                self.active_turn_id.clone(),
            )
        } else if let Some(ref prev) = self.last_settled
            && prev.is_estimated
            && now_ms.saturating_sub(prev.updated_at_ms) <= 10_000
        {
            let resolved_steps = input
                .inference_steps
                .filter(|&s| s > 0)
                .unwrap_or_else(|| prev.steps.max(1));
            (
                prev.ttft_ms,
                prev.total_duration_ms,
                prev.active_generation_ms,
                prev.timed_output_tokens,
                prev.output_tokens,
                prev.total_duration_ms > prev.active_generation_ms.saturating_add(1_500)
                    || prev.tool_duration_ms > 0,
                resolved_steps,
                prev.model_duration_ms,
                prev.tool_duration_ms,
                prev.ttft_sum_ms,
                prev.ttft_samples,
                self.last_settled_turn_id.clone(),
            )
        } else {
            let resolved_steps = input.inference_steps.filter(|&s| s > 0).unwrap_or_else(|| {
                u32::from(
                    input.output_tokens > 0
                        || input.input_tokens > 0
                        || input.cache_read_tokens > 0,
                )
            });
            (None, 0, 0, 0, 0, false, resolved_steps, 0, 0, 0, 0, None)
        };

        let (resolved_active_ms, resolved_timed_tokens, output_tps, is_estimated) =
            if active_gen_ms >= MIN_ACTIVE_GEN_MS && timed_stream_tokens >= MIN_LIVE_TOKENS {
                // Only calibrate to authoritative provider `output_tokens` for single-step pure
                // streaming turns where the timed stream genuinely covered the turn output.
                // Multi-step turns (tool-call JSON, hidden thinking, snapshot-only steps) stay
                // strictly scoped to matched `(timed_stream_tokens, active_gen_ms)`.
                let can_calibrate_single_step = !saw_tool_or_gate
                    && steps <= 1
                    && !input.is_estimated
                    && input.output_tokens > 0
                    && est_output_tokens > 0
                    && (timed_stream_tokens as f64 / est_output_tokens as f64) >= 0.5
                    && {
                        let ratio = input.output_tokens as f64 / est_output_tokens as f64;
                        (0.5..=2.0).contains(&ratio)
                    };
                let effective_timed_tokens = if can_calibrate_single_step {
                    input.output_tokens
                } else {
                    timed_stream_tokens
                };
                let tps =
                    clamp_tps((effective_timed_tokens as f64) / ((active_gen_ms as f64) / 1000.0));
                if tps.is_some() {
                    (
                        active_gen_ms,
                        effective_timed_tokens,
                        tps,
                        input.is_estimated,
                    )
                } else {
                    (0, 0, None, input.is_estimated)
                }
            } else {
                // Option A: no reliable live-streaming sample -> hide TPS and record zero timed
                // generation metrics so session-wide TPS is never diluted or inflated.
                (0, 0, None, input.is_estimated)
            };

        let resolved_model_ms = model_duration_ms.max(resolved_active_ms);
        let telemetry = TurnTelemetry {
            output_tps,
            ttft_ms,
            active_generation_ms: resolved_active_ms,
            timed_output_tokens: resolved_timed_tokens,
            total_duration_ms,
            steps,
            model_duration_ms: resolved_model_ms,
            tool_duration_ms,
            ttft_sum_ms,
            ttft_samples,
            input_tokens: input.input_tokens,
            output_tokens: input.output_tokens,
            cache_read_tokens: input.cache_read_tokens,
            cache_write_tokens: input.cache_write_tokens,
            last_call_cache_hit_pct: input.last_call_cache_hit_pct,
            cache_reset_count: input.cache_reset_count,
            estimated_cost_usd: input.estimated_cost_usd,
            cost_is_official: input.cost_is_official,
            is_streaming: false,
            is_estimated,
            model,
            updated_at_ms: now_ms,
        };
        self.last_settled = Some(telemetry.clone());
        self.last_settled_turn_id = settled_turn_id;
        self.reset_active_only();
        telemetry
    }

    pub(super) fn apply_settled_cost(
        &mut self,
        settled_at_ms: i64,
        estimated_cost_usd: f64,
        cost_is_official: bool,
        model: Option<String>,
    ) {
        if self.is_active {
            return;
        }
        if let Some(ref mut last) = self.last_settled
            && last.updated_at_ms == settled_at_ms
        {
            last.estimated_cost_usd = estimated_cost_usd;
            last.cost_is_official = cost_is_official;
            if let Some(m) = model
                .map(|v| v.trim().to_string())
                .filter(|v| !v.is_empty())
            {
                last.model = Some(m);
            }
        }
    }

    pub(super) fn on_turn_settled_if_seq(
        &mut self,
        expected_turn_seq: u64,
        input: SettledTurnUsage,
        now_ms: i64,
    ) -> Option<TurnTelemetry> {
        if self.turn_seq != expected_turn_seq {
            return None;
        }
        Some(self.on_turn_settled(input, now_ms))
    }

    pub(super) fn on_turn_aborted_if_seq(
        &mut self,
        expected_turn_seq: u64,
        now_ms: i64,
    ) -> Option<TurnTelemetry> {
        if self.turn_seq != expected_turn_seq {
            return None;
        }
        self.on_turn_aborted(now_ms)
    }

    pub(super) fn on_turn_aborted(&mut self, now_ms: i64) -> Option<TurnTelemetry> {
        if !self.is_active {
            return None;
        }
        if !self.in_human_gate {
            self.flush_open_tool_span(now_ms);
        } else {
            self.tool_span_started_at_ms = None;
        }
        self.active_tool_ids.clear();
        let has_partial = self.first_token_at_ms.is_some()
            || self.est_output_tokens > 0
            || self.steps > 0
            || self.live_usage.is_some();
        let out = if has_partial {
            let ttft_ms = self
                .first_token_at_ms
                .map(|ft| ft.saturating_sub(self.turn_started_at_ms).max(0) as u64);
            let total_duration_ms = now_ms.saturating_sub(self.turn_started_at_ms).max(0) as u64;
            let live_out = self
                .live_usage
                .as_ref()
                .map_or(self.est_output_tokens, |lu| {
                    lu.output_tokens.max(self.est_output_tokens)
                });
            let (resolved_active_ms, resolved_timed_tokens, output_tps) =
                if self.active_generation_ms >= MIN_ACTIVE_GEN_MS
                    && self.timed_stream_tokens >= MIN_LIVE_TOKENS
                {
                    let tps = clamp_tps(
                        (self.timed_stream_tokens as f64)
                            / ((self.active_generation_ms as f64) / 1000.0),
                    );
                    if tps.is_some() {
                        (self.active_generation_ms, self.timed_stream_tokens, tps)
                    } else {
                        (0, 0, None)
                    }
                } else {
                    (0, 0, None)
                };
            let (
                input_tokens,
                cache_read_tokens,
                cache_write_tokens,
                last_call_cache_hit_pct,
                cache_reset_count,
                estimated_cost_usd,
                official,
            ) = match self.live_usage.as_ref() {
                Some(lu) => (
                    lu.input_tokens,
                    lu.cache_read_tokens,
                    lu.cache_write_tokens,
                    lu.last_call_cache_hit_pct,
                    lu.cache_reset_count,
                    lu.estimated_cost_usd,
                    lu.cost_is_official,
                ),
                None => (0, 0, 0, None, 0, 0.0, false),
            };
            let resolved_steps = self
                .authoritative_steps
                .filter(|&s| s > 0)
                .unwrap_or_else(|| self.steps.max(1));
            let settled = TurnTelemetry {
                output_tps,
                ttft_ms,
                active_generation_ms: resolved_active_ms,
                timed_output_tokens: resolved_timed_tokens,
                total_duration_ms,
                steps: resolved_steps,
                model_duration_ms: self.model_duration_ms.max(resolved_active_ms),
                tool_duration_ms: self.tool_duration_ms,
                ttft_sum_ms: self.ttft_sum_ms,
                ttft_samples: self.ttft_samples,
                input_tokens,
                output_tokens: live_out,
                cache_read_tokens,
                cache_write_tokens,
                last_call_cache_hit_pct,
                cache_reset_count,
                estimated_cost_usd,
                cost_is_official: official,
                is_streaming: false,
                is_estimated: self.live_usage.is_none(),
                model: self
                    .live_usage
                    .as_ref()
                    .and_then(|lu| lu.model.clone())
                    .or_else(|| self.model.clone()),
                updated_at_ms: now_ms,
            };
            self.last_settled = Some(settled.clone());
            self.last_settled_turn_id = self.active_turn_id.clone();
            Some(settled)
        } else {
            None
        };
        self.reset_active_only();
        out
    }

    pub(super) fn current_snapshot(&self, now_ms: i64) -> Option<TurnTelemetry> {
        if self.is_active
            && (self.first_token_at_ms.is_some()
                || self.est_output_tokens > 0
                || self.steps > 0
                || self.live_usage.is_some())
        {
            let ttft_ms = self
                .first_token_at_ms
                .map(|ft| ft.saturating_sub(self.turn_started_at_ms).max(0) as u64);
            let total_duration_ms = now_ms.saturating_sub(self.turn_started_at_ms).max(0) as u64;
            let output_tps = self.live_tps(now_ms);
            let (
                in_toks,
                out_toks,
                cr_toks,
                cw_toks,
                last_call_pct,
                resets,
                cost_usd,
                cost_official,
                lu_model,
            ) = match self.live_usage.as_ref() {
                Some(lu) => (
                    lu.input_tokens,
                    lu.output_tokens.max(self.est_output_tokens),
                    lu.cache_read_tokens,
                    lu.cache_write_tokens,
                    lu.last_call_cache_hit_pct,
                    lu.cache_reset_count,
                    lu.estimated_cost_usd,
                    lu.cost_is_official,
                    lu.model.clone(),
                ),
                None => (0, self.est_output_tokens, 0, 0, None, 0, 0.0, false, None),
            };
            return Some(TurnTelemetry {
                output_tps,
                ttft_ms,
                active_generation_ms: self.active_generation_ms,
                timed_output_tokens: self.timed_stream_tokens,
                total_duration_ms,
                steps: self
                    .authoritative_steps
                    .filter(|&s| s > 0)
                    .unwrap_or(self.steps),
                model_duration_ms: self.live_model_duration_ms(now_ms),
                tool_duration_ms: self.live_tool_duration_ms(now_ms),
                ttft_sum_ms: self.ttft_sum_ms,
                ttft_samples: self.ttft_samples,
                input_tokens: in_toks,
                output_tokens: out_toks,
                cache_read_tokens: cr_toks,
                cache_write_tokens: cw_toks,
                last_call_cache_hit_pct: last_call_pct,
                cache_reset_count: resets,
                estimated_cost_usd: cost_usd,
                cost_is_official: cost_official,
                is_streaming: true,
                is_estimated: self.live_usage.is_none(),
                model: lu_model.or_else(|| self.model.clone()),
                updated_at_ms: now_ms,
            });
        }
        self.last_settled.clone()
    }

    fn live_model_duration_ms(&self, now_ms: i64) -> u64 {
        let inflight = if !self.in_human_gate
            && let Some(start) = self.step_llm_wait_started_at_ms
        {
            now_ms.saturating_sub(start).clamp(0, MAX_STEP_WAIT_MS) as u64
        } else {
            0
        };
        self.model_duration_ms
            .saturating_add(inflight)
            .max(self.active_generation_ms)
    }

    fn live_tool_duration_ms(&self, now_ms: i64) -> u64 {
        let inflight = if !self.in_human_gate
            && let Some(start) = self.tool_span_started_at_ms
        {
            now_ms.saturating_sub(start).clamp(0, MAX_TOOL_SPAN_MS) as u64
        } else {
            0
        };
        self.tool_duration_ms.saturating_add(inflight)
    }

    fn flush_open_tool_span(&mut self, now_ms: i64) {
        if let Some(start) = self.tool_span_started_at_ms.take() {
            let dt = now_ms.saturating_sub(start).clamp(0, MAX_TOOL_SPAN_MS) as u64;
            self.tool_duration_ms = self.tool_duration_ms.saturating_add(dt);
        }
    }

    fn live_tps(&self, now_ms: i64) -> Option<f64> {
        if !self.paused_for_tool_or_gate
            && self.sliding_samples.len() >= 2
            && let (Some(&(first_ts, first_tok)), Some(&(last_ts, last_tok))) =
                (self.sliding_samples.front(), self.sliding_samples.back())
            && now_ms.saturating_sub(last_ts) <= MAX_CHUNK_GAP_MS
        {
            let span_ms = last_ts.saturating_sub(first_ts);
            let delta_tokens = last_tok.saturating_sub(first_tok);
            if span_ms >= MIN_LIVE_WINDOW_MS && delta_tokens >= MIN_LIVE_TOKENS {
                return clamp_tps((delta_tokens as f64) / ((span_ms as f64) / 1000.0));
            }
        }
        if self.active_generation_ms >= 400 && self.timed_stream_tokens >= 8 {
            return clamp_tps(
                (self.timed_stream_tokens as f64) / ((self.active_generation_ms as f64) / 1000.0),
            );
        }
        None
    }

    fn reset_active_only(&mut self) {
        self.is_active = false;
        self.active_turn_id = None;
        self.first_token_at_ms = None;
        self.last_stream_chunk_at_ms = None;
        self.last_stream_item_id = None;
        self.last_live_emit_ms = 0;
        self.last_usage_emit_ms = 0;
        self.active_generation_ms = 0;
        self.model_duration_ms = 0;
        self.tool_duration_ms = 0;
        self.steps = 0;
        self.authoritative_steps = None;
        self.current_step_counted = false;
        self.step_llm_wait_started_at_ms = None;
        self.step_first_token_seen = false;
        self.active_tool_ids.clear();
        self.tool_span_started_at_ms = None;
        self.in_human_gate = false;
        self.ttft_sum_ms = 0;
        self.ttft_samples = 0;
        self.paused_for_tool_or_gate = false;
        self.saw_tool_or_gate = false;
        self.item_token_counts.clear();
        self.item_weighted_units.clear();
        self.est_output_tokens = 0;
        self.timed_stream_tokens = 0;
        self.sliding_samples.clear();
        self.live_usage = None;
    }
}

pub(super) fn timing_metrics_from_turn_telemetry(
    t: &TurnTelemetry,
    entry_kind: UsageEntryKind,
    turn_id: Option<String>,
) -> TurnTimingMetrics {
    TurnTimingMetrics {
        steps: t.steps,
        model_duration_ms: t.model_duration_ms,
        tool_duration_ms: t.tool_duration_ms,
        active_generation_ms: t.active_generation_ms,
        timed_output_tokens: t.timed_output_tokens,
        ttft_sum_ms: t.ttft_sum_ms,
        ttft_samples: t.ttft_samples,
        cost_is_official: t.cost_is_official,
        is_estimated: t.is_estimated,
        last_call_cache_hit_pct: t.last_call_cache_hit_pct,
        cache_reset_count: t.cache_reset_count,
        entry_kind,
        turn_id,
    }
}

pub(super) fn apply_cached_telemetry_totals(
    st: &mut AgentSlotState,
    totals: SessionTelemetryTotals,
    rev: u64,
) {
    if rev > st.telemetry_totals_rev || st.cached_telemetry_totals.is_none() {
        st.cached_telemetry_totals = Some(totals);
        st.telemetry_totals_rev = rev;
        st.telemetry_totals_hydrated = true;
    }
}

/// Shared assembly helper merging persisted `SessionTelemetryTotals` with any unsettled in-flight
/// turn overlay so live UI updates and cold-reopened sessions share one exact formula with zero
/// double-counting.
pub(super) fn assemble_telemetry_snapshot(
    agent_id: &str,
    st: Option<&AgentSlotState>,
    persisted: Option<&SessionTelemetryTotals>,
    fallback_last_turn: Option<TurnTelemetry>,
    now_ms: i64,
) -> SessionTelemetrySnapshot {
    let last_turn = st
        .and_then(|s| s.telemetry.current_snapshot(now_ms))
        .or(fallback_last_turn);

    let base = persisted
        .cloned()
        .or_else(|| st.and_then(|s| s.cached_telemetry_totals.clone()))
        .unwrap_or_else(|| SessionTelemetryTotals {
            usage: SessionUsage {
                agent_id: agent_id.to_string(),
                ..Default::default()
            },
            ..Default::default()
        });

    let active_overlay = st
        .filter(|s| s.telemetry.is_active && !s.turn_usage_recorded)
        .and_then(|s| {
            let live_turn = s.telemetry.current_snapshot(now_ms)?;
            let (live_savings, live_official) = match s.telemetry.live_usage.as_ref() {
                Some(lu) => (lu.cache_savings_usd, lu.cost_is_official),
                None => (0.0, false),
            };
            Some((live_turn, live_savings, live_official))
        });

    let session_stats = if let Some((live_turn, live_savings, live_official)) = active_overlay {
        let has_live_progress = live_turn.steps > 0
            || live_turn.output_tokens > 0
            || live_turn.input_tokens > 0
            || live_turn.cache_read_tokens > 0
            || live_turn.model_duration_ms > 0
            || live_turn.tool_duration_ms > 0;
        let (overlay_active_ms, overlay_timed_out) = if live_turn.active_generation_ms
            >= MIN_ACTIVE_GEN_MS
            && live_turn.timed_output_tokens >= MIN_LIVE_TOKENS
        {
            (
                live_turn.active_generation_ms,
                live_turn.timed_output_tokens,
            )
        } else {
            (0, 0)
        };
        let combined_active_ms = base.active_generation_ms.saturating_add(overlay_active_ms);
        let combined_timed_out = base.timed_output_tokens.saturating_add(overlay_timed_out);
        let calibrated_session_tps =
            if combined_active_ms >= MIN_ACTIVE_GEN_MS && combined_timed_out > 0 {
                clamp_tps((combined_timed_out as f64) / ((combined_active_ms as f64) / 1000.0))
            } else {
                None
            };
        let combined_cost = base.usage.estimated_cost_usd + live_turn.estimated_cost_usd;
        let cost_is_official = if live_turn.estimated_cost_usd > 0.0 {
            (base.cost_is_official || base.usage.estimated_cost_usd <= 0.0) && live_official
        } else {
            base.cost_is_official
        };
        let (measured_in, measured_cr, measured_cw) = if !live_turn.is_estimated {
            (
                base.cache_measured_input_tokens
                    .saturating_add(live_turn.input_tokens),
                base.cache_measured_read_tokens
                    .saturating_add(live_turn.cache_read_tokens),
                base.cache_measured_write_tokens
                    .saturating_add(live_turn.cache_write_tokens),
            )
        } else {
            (
                base.cache_measured_input_tokens,
                base.cache_measured_read_tokens,
                base.cache_measured_write_tokens,
            )
        };
        let cache_hit_pct =
            orbit_protocol::compute_cache_hit_pct(measured_in, measured_cr, measured_cw);
        let latest_cache_hit_pct = if !live_turn.is_estimated {
            live_turn
                .last_call_cache_hit_pct
                .or_else(|| {
                    orbit_protocol::compute_cache_hit_pct(
                        live_turn.input_tokens,
                        live_turn.cache_read_tokens,
                        live_turn.cache_write_tokens,
                    )
                })
                .or(base.latest_measured_cache_hit_pct)
        } else {
            base.latest_measured_cache_hit_pct
        };
        let cache_reset_count = base
            .cache_reset_count
            .saturating_add(u64::from(live_turn.cache_reset_count));
        SessionTelemetryStats {
            turns: base
                .usage
                .turns
                .saturating_add(u64::from(has_live_progress)),
            steps: base.steps.saturating_add(u64::from(live_turn.steps)),
            model_duration_ms: base
                .model_duration_ms
                .saturating_add(live_turn.model_duration_ms),
            tool_duration_ms: base
                .tool_duration_ms
                .saturating_add(live_turn.tool_duration_ms),
            active_generation_ms: combined_active_ms,
            ttft_sum_ms: base.ttft_sum_ms.saturating_add(live_turn.ttft_sum_ms),
            ttft_samples: base
                .ttft_samples
                .saturating_add(u64::from(live_turn.ttft_samples)),
            output_tps: live_turn.output_tps.or(calibrated_session_tps),
            input_tokens: base
                .usage
                .input_tokens
                .saturating_add(live_turn.input_tokens),
            output_tokens: base
                .usage
                .output_tokens
                .saturating_add(live_turn.output_tokens),
            cache_read_tokens: base
                .usage
                .cache_read_tokens
                .saturating_add(live_turn.cache_read_tokens),
            cache_write_tokens: base
                .usage
                .cache_write_tokens
                .saturating_add(live_turn.cache_write_tokens),
            cache_hit_pct,
            latest_cache_hit_pct,
            cache_reset_count,
            cost_usd: combined_cost,
            cache_savings_usd: base.usage.cache_savings_usd + live_savings,
            cost_is_official,
        }
    } else {
        let calibrated_tps = if base.active_generation_ms >= MIN_ACTIVE_GEN_MS
            && base.timed_output_tokens > 0
        {
            clamp_tps(
                (base.timed_output_tokens as f64) / ((base.active_generation_ms as f64) / 1000.0),
            )
        } else {
            last_turn.as_ref().and_then(|t| t.output_tps)
        };
        let cache_hit_pct = orbit_protocol::compute_cache_hit_pct(
            base.cache_measured_input_tokens,
            base.cache_measured_read_tokens,
            base.cache_measured_write_tokens,
        );
        let latest_cache_hit_pct = last_turn
            .as_ref()
            .filter(|t| !t.is_estimated)
            .and_then(|t| {
                t.last_call_cache_hit_pct.or_else(|| {
                    orbit_protocol::compute_cache_hit_pct(
                        t.input_tokens,
                        t.cache_read_tokens,
                        t.cache_write_tokens,
                    )
                })
            })
            .or(base.latest_measured_cache_hit_pct);
        SessionTelemetryStats {
            turns: base.usage.turns,
            steps: base.steps,
            model_duration_ms: base.model_duration_ms,
            tool_duration_ms: base.tool_duration_ms,
            active_generation_ms: base.active_generation_ms,
            ttft_sum_ms: base.ttft_sum_ms,
            ttft_samples: base.ttft_samples,
            output_tps: calibrated_tps,
            input_tokens: base.usage.input_tokens,
            output_tokens: base.usage.output_tokens,
            cache_read_tokens: base.usage.cache_read_tokens,
            cache_write_tokens: base.usage.cache_write_tokens,
            cache_hit_pct,
            latest_cache_hit_pct,
            cache_reset_count: base.cache_reset_count,
            cost_usd: base.usage.estimated_cost_usd,
            cache_savings_usd: base.usage.cache_savings_usd,
            cost_is_official: base.cost_is_official,
        }
    };

    SessionTelemetrySnapshot {
        agent_id: agent_id.to_string(),
        last_turn,
        session_usage: base.usage,
        session_stats,
    }
}

fn fallback_turn_telemetry_from_ledger(
    entry: UsageLedgerEntry,
    metrics: TurnTimingMetrics,
) -> TurnTelemetry {
    let output_tps = if metrics.active_generation_ms >= MIN_ACTIVE_GEN_MS
        && metrics.timed_output_tokens > 0
    {
        clamp_tps(
            (metrics.timed_output_tokens as f64) / ((metrics.active_generation_ms as f64) / 1000.0),
        )
    } else {
        None
    };
    let ttft_ms = metrics
        .ttft_sum_ms
        .checked_div(u64::from(metrics.ttft_samples))
        .filter(|&ms| ms > 0);
    TurnTelemetry {
        output_tps,
        ttft_ms,
        active_generation_ms: metrics.active_generation_ms,
        timed_output_tokens: metrics.timed_output_tokens,
        total_duration_ms: metrics
            .model_duration_ms
            .saturating_add(metrics.tool_duration_ms),
        steps: metrics.steps,
        model_duration_ms: metrics.model_duration_ms,
        tool_duration_ms: metrics.tool_duration_ms,
        ttft_sum_ms: metrics.ttft_sum_ms,
        ttft_samples: metrics.ttft_samples,
        input_tokens: entry.input_tokens,
        output_tokens: entry.output_tokens,
        cache_read_tokens: entry.cache_read_tokens,
        cache_write_tokens: entry.cache_write_tokens,
        last_call_cache_hit_pct: metrics.last_call_cache_hit_pct,
        cache_reset_count: metrics.cache_reset_count,
        estimated_cost_usd: entry.estimated_cost_usd,
        cost_is_official: metrics.cost_is_official,
        is_streaming: false,
        is_estimated: metrics.is_estimated,
        model: Some(entry.model),
        updated_at_ms: entry.recorded_at_ms,
    }
}

impl AgentOrchestrator {
    pub(super) fn broadcast_live_telemetry(self: &Arc<Self>, agent_id: &str, now_ms: i64) {
        if self.broadcast_tx.receiver_count() == 0 {
            return;
        }
        enum BroadcastOrHydrate {
            Send(Box<SessionTelemetrySnapshot>),
            StartHydration,
            SkipWaitHydration,
        }
        let action = self.slots.with_existing_state_mut(agent_id, |st| {
            if st.cached_telemetry_totals.is_some() || st.telemetry_totals_hydrated {
                BroadcastOrHydrate::Send(Box::new(assemble_telemetry_snapshot(
                    agent_id,
                    Some(st),
                    None,
                    None,
                    now_ms,
                )))
            } else if !st.telemetry_totals_hydrating {
                st.telemetry_totals_hydrating = true;
                BroadcastOrHydrate::StartHydration
            } else {
                BroadcastOrHydrate::SkipWaitHydration
            }
        });
        match action {
            Some(BroadcastOrHydrate::Send(snap)) => {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::SessionTelemetryUpdated(*snap));
            }
            Some(BroadcastOrHydrate::StartHydration) => {
                let mgr = Arc::clone(self);
                let aid = agent_id.to_string();
                tokio::spawn(async move {
                    let aid_q = aid.clone();
                    let fetched = mgr
                        .with_store(move |s| s.session_telemetry_totals_with_rev(&aid_q))
                        .await;
                    let now = Utc::now().timestamp_millis();
                    let snap = mgr.slots.with_existing_state_mut(&aid, |st| {
                        st.telemetry_totals_hydrating = false;
                        if let Ok(Ok((totals, rev))) = fetched {
                            apply_cached_telemetry_totals(st, totals, rev);
                        }
                        assemble_telemetry_snapshot(&aid, Some(st), None, None, now)
                    });
                    if let Some(snap) = snap
                        && mgr.broadcast_tx.receiver_count() > 0
                    {
                        let _ = mgr
                            .broadcast_tx
                            .send(DaemonBroadcast::SessionTelemetryUpdated(snap));
                    }
                });
            }
            Some(BroadcastOrHydrate::SkipWaitHydration) => {}
            None => {
                let snap = assemble_telemetry_snapshot(agent_id, None, None, None, now_ms);
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::SessionTelemetryUpdated(snap));
            }
        }
    }

    pub fn build_session_telemetry_snapshot(&self, agent_id: &str) -> SessionTelemetrySnapshot {
        let now_ms = Utc::now().timestamp_millis();
        let (totals, rev) = self
            .store
            .session_telemetry_totals_with_rev(agent_id)
            .unwrap_or_else(|_| {
                (
                    SessionTelemetryTotals {
                        usage: SessionUsage {
                            agent_id: agent_id.to_string(),
                            ..Default::default()
                        },
                        ..Default::default()
                    },
                    0,
                )
            });
        let agent_meta = self.store.get_agent(agent_id).ok().flatten();
        let fallback_last_turn = self
            .store
            .latest_usage_entry_with_metrics_for_agent(agent_id)
            .ok()
            .flatten()
            .map(|(entry, metrics)| fallback_turn_telemetry_from_ledger(entry, metrics));
        self.slots
            .with_existing_state_mut(agent_id, |st| {
                apply_cached_telemetry_totals(st, totals.clone(), rev);
                if let Some(ref ag) = agent_meta {
                    st.telemetry_provider_slug = Some(ag.provider.slug().to_string());
                    st.telemetry_fallback_model = ag.model.clone();
                }
                assemble_telemetry_snapshot(
                    agent_id,
                    Some(st),
                    Some(&totals),
                    fallback_last_turn.clone(),
                    now_ms,
                )
            })
            .unwrap_or_else(|| {
                assemble_telemetry_snapshot(
                    agent_id,
                    None,
                    Some(&totals),
                    fallback_last_turn,
                    now_ms,
                )
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pure_streaming_computes_ttft_live_tps_and_calibrated_tps() {
        let mut tr = TurnTelemetryTracker::default();
        tr.on_turn_started(1_000, Some("turn_1"), Some("claude-opus-4-6".into()));

        // Chunk 1 at +400ms (TTFT = 400ms) -> immediate emit
        assert!(tr.on_stream_text("msg_1", "Hello world from Orbit", true, 1_400));
        // Duplicate identical text heartbeat -> ignored, zero inflation
        assert!(!tr.on_stream_text("msg_1", "Hello world from Orbit", true, 1_900));

        // Chunk 2 at +900ms (500ms active generation)
        let long_chunk = "Hello world from Orbit ".repeat(12);
        assert!(tr.on_stream_text("msg_1", &long_chunk, true, 1_900));
        let live = tr.current_snapshot(1_900).expect("live snapshot");
        assert!(live.is_streaming);
        assert!(live.is_estimated);
        assert_eq!(live.ttft_ms, Some(400));
        assert_eq!(live.steps, 1);
        assert!(live.output_tps.is_some());

        // Chunk 3 at +2400ms (another 1500ms active generation -> total 2000ms active)
        let longer_chunk = "Hello world from Orbit ".repeat(30);
        assert!(tr.on_stream_text("msg_1", &longer_chunk, true, 3_400));

        // Authoritative TurnUsage with 160 output tokens across 2_000ms active = 80.0 tok/s
        let settled = tr.on_turn_settled(
            SettledTurnUsage {
                input_tokens: 1_200,
                output_tokens: 160,
                cache_read_tokens: 800,
                cache_write_tokens: 0,
                inference_steps: None,
                last_call_cache_hit_pct: None,
                cache_reset_count: 0,
                estimated_cost_usd: 0.015,
                cost_is_official: false,
                is_estimated: false,
                model: Some("claude-opus-4-6".into()),
            },
            3_500,
        );
        assert!(!settled.is_streaming);
        assert!(!settled.is_estimated);
        assert_eq!(settled.ttft_ms, Some(400));
        assert_eq!(settled.steps, 1);
        assert_eq!(settled.ttft_sum_ms, 400);
        assert_eq!(settled.ttft_samples, 1);
        assert_eq!(settled.active_generation_ms, 2_000);
        assert_eq!(settled.model_duration_ms, 2_400);
        assert_eq!(settled.tool_duration_ms, 0);
        assert_eq!(settled.total_duration_ms, 2_500);
        let tps = settled.output_tps.expect("calibrated tps");
        assert!((tps - 80.0).abs() < 0.01, "expected 80.0 tok/s, got {tps}");
    }

    #[test]
    fn tool_and_permission_waits_are_excluded_from_active_generation_time() {
        let mut tr = TurnTelemetryTracker::default();
        tr.on_turn_started(10_000, Some("turn_2"), None);

        // Thinking phase: 500ms TTFT + 1000ms active generation (10_500 -> 11_500)
        assert!(tr.on_stream_text("th_1", "Analyzing repository layout", true, 10_500));
        assert!(tr.on_stream_text(
            "th_1",
            "Analyzing repository layout and checking workspace crate dependencies now.",
            true,
            11_500,
        ));

        // Tool + 30s human approval gate pause (11_500 -> 30_500 = 19s gate, then 1s tool -> 31_000)
        tr.on_tool_call("c1", ToolCallStatus::Running, false, 11_500);
        tr.on_human_gate_entered(11_500);
        tr.on_turn_started(30_000, Some("turn_2"), None);
        tr.on_tool_call("c1", ToolCallStatus::Completed, false, 31_000);

        // Final answer phase: wait 500ms (31_000 -> 31_500 TTFT step 2), then 1000ms generation (31_500 -> 32_500)
        assert!(tr.on_stream_text("msg_2", "Everything looks clean and ready.", true, 31_500));
        assert!(tr.on_stream_text(
            "msg_2",
            "Everything looks clean and ready. Here are the verified test outputs and notes.",
            true,
            32_500,
        ));

        let expected_timed = tr.timed_stream_tokens;
        let settled = tr.on_turn_settled(
            SettledTurnUsage {
                input_tokens: 4_000,
                output_tokens: 180,
                cache_read_tokens: 2_500,
                cache_write_tokens: 100,
                inference_steps: Some(2),
                last_call_cache_hit_pct: None,
                cache_reset_count: 0,
                estimated_cost_usd: 0.02,
                cost_is_official: true,
                is_estimated: false,
                model: None,
            },
            32_600,
        );
        // Active generation is 2_000ms (NOT 22_600ms total!), and multi-step TPS uses strictly
        // matched `timed_stream_tokens / 2.0s` (never inflated by unstreamed tool-call tokens).
        assert_eq!(settled.active_generation_ms, 2_000);
        assert_eq!(settled.timed_output_tokens, expected_timed);
        assert_eq!(settled.steps, 2);
        assert_eq!(settled.tool_duration_ms, 1_000);
        assert_eq!(settled.model_duration_ms, 3_000); // 2 * 500ms TTFT + 2_000ms gen
        assert_eq!(settled.ttft_sum_ms, 1_000);
        assert_eq!(settled.ttft_samples, 2);
        assert!(settled.cost_is_official);
        assert_eq!(settled.total_duration_ms, 22_600);
        let tps = settled.output_tps.expect("tps excludes tool wait");
        let expected_tps = (expected_timed as f64) / 2.0;
        assert!(
            (tps - expected_tps).abs() < 0.01,
            "expected {expected_tps:.2} tok/s, got {tps}"
        );
    }

    #[test]
    fn parallel_tools_deduplicate_wall_time_and_ignore_background_tasks() {
        let mut tr = TurnTelemetryTracker::default();
        tr.on_turn_started(1_000, Some("turn_par"), None);

        // Background task starts -> ignored by foreground tool duration
        assert!(!tr.on_tool_call("bg_1", ToolCallStatus::Running, true, 1_100));

        // Step 1 streams at 1_300ms (TTFT = 300ms), then launches 2 parallel tools c1 & c2 at 1_500ms
        assert!(tr.on_stream_text("m1", "Checking multiple files now...", true, 1_300));
        tr.on_tool_call("c1", ToolCallStatus::Running, false, 1_500);
        tr.on_tool_call("c2", ToolCallStatus::Running, false, 1_600);
        // c1 finishes at 3_000ms, c2 finishes at 4_500ms -> parallel wall duration = 4_500 - 1_500 = 3_000ms (NOT 4_400ms!)
        tr.on_tool_call("c1", ToolCallStatus::Completed, false, 3_000);
        tr.on_tool_call("c2", ToolCallStatus::Completed, false, 4_500);

        // Step 2 streams at 5_200ms (TTFT = 700ms) -> 6_200ms
        assert!(tr.on_stream_text("m2", "Both checks completed cleanly.", true, 5_200));
        assert!(tr.on_stream_text(
            "m2",
            "Both checks completed cleanly and all assertions passed.",
            true,
            6_200,
        ));

        let settled = tr.on_turn_settled(
            SettledTurnUsage {
                input_tokens: 2_000,
                output_tokens: 120,
                cache_read_tokens: 1_000,
                cache_write_tokens: 0,
                inference_steps: None,
                last_call_cache_hit_pct: None,
                cache_reset_count: 0,
                estimated_cost_usd: 0.01,
                cost_is_official: false,
                is_estimated: false,
                model: None,
            },
            6_300,
        );
        assert_eq!(settled.steps, 2);
        assert_eq!(settled.tool_duration_ms, 3_000);
        assert_eq!(settled.ttft_sum_ms, 1_000);
        assert_eq!(settled.ttft_samples, 2);
        assert_eq!(settled.model_duration_ms, 2_000);
    }

    #[test]
    fn live_usage_progress_merges_with_persisted_totals_without_double_count() {
        let persisted = SessionTelemetryTotals {
            usage: SessionUsage {
                agent_id: "ag_merge".into(),
                turns: 2,
                input_tokens: 10_000,
                output_tokens: 1_000,
                cache_read_tokens: 40_000,
                cache_write_tokens: 500,
                estimated_cost_usd: 0.10,
                cache_savings_usd: 0.05,
            },
            steps: 8,
            model_duration_ms: 12_000,
            tool_duration_ms: 18_000,
            active_generation_ms: 5_000,
            ttft_sum_ms: 4_000,
            ttft_samples: 8,
            timed_output_tokens: 1_000,
            cost_is_official: true,
            cache_measured_input_tokens: 10_000,
            cache_measured_read_tokens: 40_000,
            cache_measured_write_tokens: 500,
            cache_reset_count: 1,
            latest_measured_cache_hit_pct: Some(85),
        };
        let mut slot = AgentSlotState {
            cached_telemetry_totals: Some(persisted.clone()),
            ..Default::default()
        };
        slot.telemetry
            .on_turn_started(50_000, Some("turn_live"), Some("claude-opus-4-6".into()));
        slot.telemetry
            .on_stream_text("m_live", "Generating reply now...", true, 50_600);
        assert!(slot.telemetry.on_live_usage_progress(
            LiveUsageProgressInput {
                home_dir: None,
                provider_slug: Some("claude_code"),
                input_tokens: 2_000,
                output_tokens: 400,
                cache_read_tokens: 20_000,
                cache_write_tokens: 0,
                last_call_prompt_tokens: Some(22_000),
                inference_steps: Some(1),
                last_call_cache_hit_pct: Some(91),
                cache_reset_count: 1,
                reported_cost_usd: Some(0.05),
                model: Some("claude-opus-4-6".into()),
            },
            51_000,
        ));

        let mid_snap = assemble_telemetry_snapshot("ag_merge", Some(&slot), None, None, 51_500);
        assert_eq!(mid_snap.session_stats.turns, 3);
        assert_eq!(mid_snap.session_stats.steps, 9);
        assert_eq!(mid_snap.session_stats.input_tokens, 12_000);
        assert_eq!(mid_snap.session_stats.output_tokens, 1_400);
        assert_eq!(mid_snap.session_stats.cache_read_tokens, 60_000);
        assert_eq!(mid_snap.session_stats.cache_hit_pct, Some(83));
        assert_eq!(mid_snap.session_stats.latest_cache_hit_pct, Some(91));
        assert_eq!(mid_snap.session_stats.cache_reset_count, 2);
        // Zero-duration live overlay must NOT add untimed `output_tokens` into session TPS!
        assert!(
            (mid_snap.session_stats.output_tps.expect("persisted tps") - 200.0).abs() < 0.01,
            "zero-duration live turn must not inflate persisted 200 tok/s"
        );
        assert!((mid_snap.session_stats.cost_usd - 0.15).abs() < 1e-9);
        assert!(mid_snap.session_stats.cost_is_official);

        // Settle turn -> `turn_usage_recorded = true`, persisted DB totals include Turn 3; NO double count!
        let settled = slot.telemetry.on_turn_settled(
            SettledTurnUsage {
                input_tokens: 2_000,
                output_tokens: 400,
                cache_read_tokens: 20_000,
                cache_write_tokens: 0,
                inference_steps: Some(1),
                last_call_cache_hit_pct: Some(91),
                cache_reset_count: 1,
                estimated_cost_usd: 0.05,
                cost_is_official: true,
                is_estimated: false,
                model: Some("claude-opus-4-6".into()),
            },
            52_000,
        );
        slot.turn_usage_recorded = true;
        let persisted_after = SessionTelemetryTotals {
            usage: SessionUsage {
                agent_id: "ag_merge".into(),
                turns: 3,
                input_tokens: 12_000,
                output_tokens: 1_400,
                cache_read_tokens: 60_000,
                cache_write_tokens: 500,
                estimated_cost_usd: 0.15,
                cache_savings_usd: 0.08,
            },
            steps: 9,
            model_duration_ms: 12_000 + settled.model_duration_ms,
            tool_duration_ms: 18_000,
            active_generation_ms: 5_000 + settled.active_generation_ms,
            ttft_sum_ms: 4_600,
            ttft_samples: 9,
            timed_output_tokens: 1_400,
            cost_is_official: true,
            cache_measured_input_tokens: 12_000,
            cache_measured_read_tokens: 60_000,
            cache_measured_write_tokens: 500,
            cache_reset_count: 2,
            latest_measured_cache_hit_pct: Some(91),
        };
        slot.cached_telemetry_totals = Some(persisted_after.clone());
        let final_snap = assemble_telemetry_snapshot(
            "ag_merge",
            Some(&slot),
            Some(&persisted_after),
            None,
            52_100,
        );
        assert_eq!(final_snap.session_stats.turns, 3);
        assert_eq!(final_snap.session_stats.input_tokens, 12_000);
        assert_eq!(final_snap.session_stats.output_tokens, 1_400);
        assert!((final_snap.session_stats.cost_usd - 0.15).abs() < 1e-9);
    }

    #[test]
    fn turn_started_is_idempotent_across_turn_activated_and_running_status() {
        let mut tr = TurnTelemetryTracker::default();
        tr.on_turn_started(5_000, Some("t_same"), None);
        assert!(tr.on_stream_text("m1", "First chunk arrives", true, 5_300));
        // Duplicate StatusChanged(Running) for same turn must NOT reset TTFT
        tr.on_turn_started(5_400, Some("t_same"), Some("gpt-5.4".into()));
        let live = tr.current_snapshot(5_400).expect("live");
        assert_eq!(live.ttft_ms, Some(300));
        assert_eq!(live.model.as_deref(), Some("gpt-5.4"));
    }

    #[test]
    fn interrupted_turn_freezes_without_staying_streaming() {
        let mut tr = TurnTelemetryTracker::default();
        tr.on_turn_started(1_000, Some("t_abort"), None);
        assert!(tr.on_stream_text("m1", "Partial output streaming text...", true, 1_200));
        assert!(tr.on_stream_text(
            "m1",
            "Partial output streaming text continues for another second before abort.",
            true,
            1_800,
        ));
        let aborted = tr.on_turn_aborted(2_000).expect("aborted snapshot");
        assert!(!aborted.is_streaming);
        assert!(aborted.is_estimated);
        assert_eq!(aborted.active_generation_ms, 600);
        assert!(aborted.timed_output_tokens >= MIN_LIVE_TOKENS);
        assert!(aborted.output_tps.is_some());
    }

    #[test]
    fn turn_seq_guards_reject_stale_fallback_settle_or_abort() {
        let mut tr = TurnTelemetryTracker::default();
        tr.on_turn_started(1_000, Some("turn_a"), None);
        let seq_a = tr.current_turn_seq();
        assert!(tr.on_stream_text("m1", "Turn A partial text", true, 1_300));

        // Next turn starts before delayed fallback finishes.
        tr.on_turn_started(2_000, Some("turn_b"), None);
        let seq_b = tr.current_turn_seq();
        assert_ne!(seq_a, seq_b);

        assert!(
            tr.on_turn_settled_if_seq(
                seq_a,
                SettledTurnUsage {
                    input_tokens: 10,
                    output_tokens: 5,
                    cache_read_tokens: 0,
                    cache_write_tokens: 0,
                    inference_steps: None,
                    last_call_cache_hit_pct: None,
                    cache_reset_count: 0,
                    estimated_cost_usd: 0.01,
                    cost_is_official: false,
                    is_estimated: true,
                    model: None,
                },
                2_100,
            )
            .is_none()
        );
        assert!(tr.on_turn_aborted_if_seq(seq_a, 2_100).is_none());
        assert!(tr.is_active);
    }

    #[test]
    fn incremental_stream_token_estimate_matches_full_scan() {
        let mut tr = TurnTelemetryTracker::default();
        tr.on_turn_started(1_000, Some("turn_inc"), None);
        let samples = [
            "   ",
            "   Hello",
            "   Hello, 世界",
            "   Hello, 世界! More ASCII words and 中文内容.",
        ];
        for (idx, s) in samples.iter().enumerate() {
            tr.on_stream_text("item_1", s, true, 1_000 + (idx as i64) * 400);
        }
        assert_eq!(
            tr.est_output_tokens,
            u64::from(crate::rules::estimate_tokens(
                samples.last().copied().unwrap_or("")
            ))
        );
    }

    #[tokio::test]
    async fn build_session_telemetry_snapshot_handles_zero_ttft_samples_without_panicking() {
        use orbit_protocol::OrchestrationConfig;
        use orbit_store::OrbitStore;
        use tokio::sync::RwLock;
        use uuid::Uuid;

        use crate::hooks::HooksEngine;
        use crate::keep_awake::KeepAwakeManager;
        use crate::workspace_runtime::WorkspaceScriptRegistry;

        let dir = std::env::temp_dir().join(format!(
            "orbit_telemetry_ttft_zero_{}",
            Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(dir.join("shims")).expect("create shims dir");
        let store = Arc::new(OrbitStore::open(dir.join("orbit.db")).expect("open store"));
        let orch = AgentOrchestrator::new(
            dir.clone(),
            "host_test".into(),
            "tok_test".into(),
            Arc::new(RwLock::new(0u16)),
            Arc::new(RwLock::new(OrchestrationConfig::default())),
            store.clone(),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            HooksEngine::new(dir.clone()),
        )
        .await;

        let now_ms = Utc::now().timestamp_millis();
        // 1. Legacy row inserted before v0.15.14: all TurnTimingMetrics fields are 0 (ttft_samples == 0).
        store
            .record_usage_entry(&UsageLedgerEntry {
                id: "u_legacy_zero".into(),
                agent_id: "ag_legacy".into(),
                workspace_cwd: "/tmp/ws".into(),
                provider: "antigravity".into(),
                account_slot_id: None,
                model: "gemini-3-pro".into(),
                input_tokens: 1_500,
                output_tokens: 320,
                cache_read_tokens: 400,
                cache_write_tokens: 0,
                estimated_cost_usd: 0.012,
                cache_savings_usd: 0.002,
                recorded_at_ms: now_ms,
            })
            .expect("record legacy usage entry");

        let snap_legacy = orch.build_session_telemetry_snapshot("ag_legacy");
        let lt_legacy = snap_legacy
            .last_turn
            .expect("legacy session must expose fallback last_turn");
        assert_eq!(lt_legacy.ttft_ms, None);
        assert_eq!(lt_legacy.ttft_samples, 0);
        assert_eq!(lt_legacy.output_tokens, 320);

        // 2. Corrupted/partial row with non-zero ttft_sum_ms but ttft_samples == 0 must also not panic.
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_zero_samples_nonzero_sum".into(),
                    agent_id: "ag_partial".into(),
                    workspace_cwd: "/tmp/ws".into(),
                    provider: "claude_code".into(),
                    account_slot_id: None,
                    model: "claude-opus-4-6".into(),
                    input_tokens: 800,
                    output_tokens: 120,
                    cache_read_tokens: 0,
                    cache_write_tokens: 0,
                    estimated_cost_usd: 0.01,
                    cache_savings_usd: 0.0,
                    recorded_at_ms: now_ms,
                },
                Some(&TurnTimingMetrics {
                    steps: 1,
                    model_duration_ms: 900,
                    tool_duration_ms: 0,
                    active_generation_ms: 500,
                    timed_output_tokens: 0,
                    ttft_sum_ms: 400,
                    ttft_samples: 0,
                    cost_is_official: true,
                    entry_kind: UsageEntryKind::Primary,
                    turn_id: None,
                    ..Default::default()
                }),
            )
            .expect("record partial metrics entry");

        let snap_partial = orch.build_session_telemetry_snapshot("ag_partial");
        let lt_partial = snap_partial
            .last_turn
            .expect("partial session must expose fallback last_turn");
        assert_eq!(lt_partial.ttft_ms, None);
        assert_eq!(lt_partial.ttft_samples, 0);
        assert_eq!(
            lt_partial.output_tps, None,
            "legacy row with timed_output_tokens=0 must hide TPS under Option A"
        );

        // 3. Valid row with positive ttft_samples and matched timed_output_tokens computes TPS accurately.
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_valid_ttft".into(),
                    agent_id: "ag_valid".into(),
                    workspace_cwd: "/tmp/ws".into(),
                    provider: "claude_code".into(),
                    account_slot_id: None,
                    model: "claude-opus-4-6".into(),
                    input_tokens: 1_000,
                    output_tokens: 200,
                    cache_read_tokens: 0,
                    cache_write_tokens: 0,
                    estimated_cost_usd: 0.02,
                    cache_savings_usd: 0.0,
                    recorded_at_ms: now_ms,
                },
                Some(&TurnTimingMetrics {
                    steps: 2,
                    model_duration_ms: 2_500,
                    tool_duration_ms: 500,
                    active_generation_ms: 1_000,
                    timed_output_tokens: 200,
                    ttft_sum_ms: 1_500,
                    ttft_samples: 3,
                    cost_is_official: true,
                    entry_kind: UsageEntryKind::Primary,
                    turn_id: Some("turn_valid".into()),
                    ..Default::default()
                }),
            )
            .expect("record valid metrics entry");

        let snap_valid = orch.build_session_telemetry_snapshot("ag_valid");
        let lt_valid = snap_valid
            .last_turn
            .expect("valid session must expose fallback last_turn");
        assert_eq!(lt_valid.ttft_ms, Some(500));
        assert_eq!(lt_valid.ttft_samples, 3);
        assert_eq!(lt_valid.total_duration_ms, 3_000);
        let tps = lt_valid.output_tps.expect("expected valid output_tps");
        assert!(
            (tps - 200.0).abs() < 0.01,
            "expected 200.0 tok/s, got {tps}"
        );

        // 4. Positive ttft_samples with zero ttft_sum_ms yields None rather than Some(0).
        let zero_sum_turn = fallback_turn_telemetry_from_ledger(
            UsageLedgerEntry {
                id: "u_zero_sum".into(),
                agent_id: "ag_zero_sum".into(),
                workspace_cwd: "/tmp/ws".into(),
                provider: "claude_code".into(),
                account_slot_id: None,
                model: "claude-opus-4-6".into(),
                input_tokens: 100,
                output_tokens: 50,
                cache_read_tokens: 0,
                cache_write_tokens: 0,
                estimated_cost_usd: 0.001,
                cache_savings_usd: 0.0,
                recorded_at_ms: now_ms,
            },
            TurnTimingMetrics {
                ttft_sum_ms: 0,
                ttft_samples: 2,
                ..Default::default()
            },
        );
        assert_eq!(zero_sum_turn.ttft_ms, None);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn option_a_hides_tps_for_non_streaming_snapshots_and_prevents_83_step_inflation() {
        // Reproduces the 83-step Antigravity scenario: 82 single-shot tool/thinking steps
        // (no multi-chunk streaming) plus 1 short streamed final reply -> provider reports
        // 35_000 billable output tokens across all 83 steps. TPS must reflect ONLY the
        // measured streaming segment (never 35_000 / 2s = 17_500 -> 1171 tok/s!).
        let mut tr = TurnTelemetryTracker::default();
        tr.on_turn_started(1_000, Some("turn_83"), Some("gemini-4-neon-xhigh".into()));

        // Simulate 5 non-streaming snapshot steps with tool calls (zero timed streaming).
        let mut ts = 2_000i64;
        for step in 0..5 {
            assert!(tr.on_stream_text(
                &format!("th_snap_{step}"),
                "Planning the next tool call in a single non-streaming snapshot.",
                true,
                ts,
            ));
            ts += 50;
            tr.on_stream_text(
                &format!("msg_snap_{step}"),
                "Running verification command now.",
                false,
                ts,
            );
            tr.on_tool_call(&format!("call_{step}"), ToolCallStatus::Running, false, ts);
            ts += 500;
            tr.on_tool_call(
                &format!("call_{step}"),
                ToolCallStatus::Completed,
                false,
                ts,
            );
            ts += 500;
        }

        // Before any multi-chunk live streaming happens, live TPS must be None (Option A).
        assert!(tr.on_live_usage_progress(
            LiveUsageProgressInput {
                home_dir: None,
                provider_slug: Some("antigravity"),
                input_tokens: 400_000,
                output_tokens: 34_800,
                cache_read_tokens: 2_600_000,
                cache_write_tokens: 0,
                last_call_prompt_tokens: Some(120_000),
                inference_steps: Some(82),
                last_call_cache_hit_pct: Some(97),
                cache_reset_count: 0,
                reported_cost_usd: None,
                model: Some("gemini-4-neon-xhigh".into()),
            },
            ts,
        ));
        let mid = tr.current_snapshot(ts).expect("mid snapshot");
        assert_eq!(mid.steps, 82);
        assert_eq!(
            mid.output_tps, None,
            "snapshot-only steps must hide TPS even with 34.8K live output tokens"
        );

        // Final reply streams incrementally at ~60 tok/s over 1_000ms.
        let base = "Final summary of all verified findings: ";
        assert!(tr.on_stream_text("final_msg", base, true, ts + 400));
        let grown = format!("{base}{}", "verified token stream item ".repeat(10));
        assert!(tr.on_stream_text("final_msg", &grown, true, ts + 1_400));
        let expected_timed = tr.timed_stream_tokens;
        assert!(expected_timed > 0 && expected_timed < 120);

        let settled = tr.on_turn_settled(
            SettledTurnUsage {
                input_tokens: 450_000,
                output_tokens: 35_000,
                cache_read_tokens: 2_650_000,
                cache_write_tokens: 0,
                inference_steps: Some(83),
                last_call_cache_hit_pct: Some(98),
                cache_reset_count: 0,
                estimated_cost_usd: 1.66,
                cost_is_official: false,
                is_estimated: false,
                model: Some("gemini-4-neon-xhigh".into()),
            },
            ts + 1_500,
        );
        assert_eq!(settled.steps, 83);
        assert_eq!(settled.active_generation_ms, 1_000);
        assert_eq!(settled.timed_output_tokens, expected_timed);
        let tps = settled.output_tps.expect("timed streaming segment TPS");
        assert!(
            tps < 150.0,
            "TPS must reflect measured stream (~60 tok/s), never 35_000/1s inflation (got {tps})"
        );

        // Pure non-streaming turn (Option A): zero multi-chunk intervals -> TPS is None,
        // active_generation_ms = 0, timed_output_tokens = 0.
        let mut tr_snap = TurnTelemetryTracker::default();
        tr_snap.on_turn_started(10_000, Some("turn_snap"), None);
        tr_snap.on_stream_text(
            "m_snap",
            "Complete non-streaming reply arriving in a single final payload.",
            false,
            12_000,
        );
        let settled_snap = tr_snap.on_turn_settled(
            SettledTurnUsage {
                input_tokens: 5_000,
                output_tokens: 1_200,
                cache_read_tokens: 0,
                cache_write_tokens: 0,
                inference_steps: Some(1),
                last_call_cache_hit_pct: None,
                cache_reset_count: 0,
                estimated_cost_usd: 0.02,
                cost_is_official: false,
                is_estimated: false,
                model: None,
            },
            12_500,
        );
        assert_eq!(settled_snap.output_tps, None);
        assert_eq!(settled_snap.active_generation_ms, 0);
        assert_eq!(settled_snap.timed_output_tokens, 0);
    }

    #[test]
    fn duplicate_stream_text_does_not_clear_active_tools_or_distort_tool_duration() {
        let mut tr = TurnTelemetryTracker::default();
        tr.on_turn_started(1_000, Some("turn_dup"), None);
        assert!(tr.on_stream_text("m1", "Running tool now", true, 1_200));
        tr.on_tool_call("c1", ToolCallStatus::Running, false, 1_500);
        // Re-emitting finalized identical pre-tool text while tool is running must be a no-op
        // on `active_tool_ids` and `tool_duration_ms`.
        assert!(!tr.on_stream_text("m1", "Running tool now", false, 2_000));
        tr.on_tool_call("c1", ToolCallStatus::Completed, false, 4_500);

        let settled = tr.on_turn_settled(
            SettledTurnUsage {
                input_tokens: 1_000,
                output_tokens: 100,
                cache_read_tokens: 0,
                cache_write_tokens: 0,
                inference_steps: None,
                last_call_cache_hit_pct: None,
                cache_reset_count: 0,
                estimated_cost_usd: 0.01,
                cost_is_official: false,
                is_estimated: false,
                model: None,
            },
            4_600,
        );
        assert_eq!(
            settled.tool_duration_ms, 3_000,
            "tool span 1_500..4_500 must not be prematurely truncated at 2_000"
        );
        assert_eq!(settled.steps, 1);
    }

    #[test]
    fn sliding_window_live_tps_has_no_first_sample_bias() {
        let mut tr = TurnTelemetryTracker::default();
        tr.on_turn_started(1_000, Some("turn_slide"), None);
        // Large initial anchor chunk (40 tokens) at t=1_500 must NOT inflate subsequent rate.
        let anchor = "abcd ".repeat(40);
        assert!(tr.on_stream_text("m1", &anchor, true, 1_500));
        assert_eq!(tr.current_snapshot(1_500).and_then(|s| s.output_tps), None);
        // Add 20 tokens over 1_000ms (t=1_500 -> t=2_500) -> exact 20 tok/s (not 60 tok/s!).
        let next = format!("{anchor}{}", "abcd ".repeat(16));
        assert!(tr.on_stream_text("m1", &next, true, 2_500));
        let tps = tr
            .current_snapshot(2_500)
            .and_then(|s| s.output_tps)
            .expect("sliding tps");
        assert!(
            (tps - 20.0).abs() < 2.0,
            "expected ~20 tok/s without anchor bias, got {tps}"
        );
    }
}
