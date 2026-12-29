//! Per-turn token accounting and latest-call context occupancy for Codex.

use serde_json::Value;

use crate::driver::{DriverEvent, StepCacheTracker};

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
struct CodexUsageBreakdown {
    /// Total prompt/input tokens reported by Codex (includes cached input tokens).
    raw_input_tokens: u64,
    /// Output tokens reported by Codex (already includes reasoning output tokens).
    output_tokens: u64,
    /// Cached portion of `raw_input_tokens`.
    cache_read_tokens: u64,
}

impl CodexUsageBreakdown {
    fn from_value(u: &Value) -> Option<Self> {
        let raw_input_tokens = u
            .get("inputTokens")
            .or_else(|| u.get("input_tokens"))
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        let output_tokens = u
            .get("outputTokens")
            .or_else(|| u.get("output_tokens"))
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        let cache_read_tokens = u
            .get("cachedInputTokens")
            .or_else(|| u.get("cached_input_tokens"))
            .or_else(|| u.get("cache_read_tokens"))
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        if raw_input_tokens == 0 && output_tokens == 0 && cache_read_tokens == 0 {
            return None;
        }
        Some(Self {
            raw_input_tokens,
            output_tokens,
            cache_read_tokens,
        })
    }

    fn is_non_zero(self) -> bool {
        self.raw_input_tokens > 0 || self.output_tokens > 0 || self.cache_read_tokens > 0
    }

    fn saturating_add(self, rhs: Self) -> Self {
        Self {
            raw_input_tokens: self.raw_input_tokens.saturating_add(rhs.raw_input_tokens),
            output_tokens: self.output_tokens.saturating_add(rhs.output_tokens),
            cache_read_tokens: self.cache_read_tokens.saturating_add(rhs.cache_read_tokens),
        }
    }

    fn delta_since(self, prev: Self) -> Self {
        if self.raw_input_tokens < prev.raw_input_tokens || self.output_tokens < prev.output_tokens
        {
            return self;
        }
        Self {
            raw_input_tokens: self.raw_input_tokens.saturating_sub(prev.raw_input_tokens),
            output_tokens: self.output_tokens.saturating_sub(prev.output_tokens),
            cache_read_tokens: self
                .cache_read_tokens
                .saturating_sub(prev.cache_read_tokens),
        }
    }

    fn uncached_input_tokens(self) -> u64 {
        self.raw_input_tokens.saturating_sub(self.cache_read_tokens)
    }
}

/// Tracks Codex per-turn token usage across multi-step tool loops so exactly one
/// `DriverEvent::TurnUsage` is emitted per completed turn with accurate turn delta
/// and instantaneous single-call prompt occupancy.
#[derive(Debug, Default)]
pub(super) struct CodexTurnUsageTracker {
    prev_total: Option<CodexUsageBreakdown>,
    latest_total: Option<CodexUsageBreakdown>,
    accum_last: CodexUsageBreakdown,
    last_call_prompt_tokens: Option<u64>,
    context_window_tokens: Option<u64>,
    inference_steps: u32,
    step_cache: StepCacheTracker,
    model: Option<String>,
}

impl CodexTurnUsageTracker {
    pub(super) fn reset_context(&mut self) -> DriverEvent {
        self.last_call_prompt_tokens = None;
        self.step_cache.record_compaction();
        self.context_telemetry_with_prompt(0)
    }

    pub(super) fn context_telemetry(&self) -> Option<DriverEvent> {
        self.last_call_prompt_tokens
            .map(|tokens| self.context_telemetry_with_prompt(tokens))
    }

    fn context_telemetry_with_prompt(&self, prompt_tokens: u64) -> DriverEvent {
        DriverEvent::ContextTelemetry {
            prompt_tokens,
            context_window_tokens: self.context_window_tokens,
        }
    }

    pub(super) fn on_token_usage_updated(&mut self, params: &Value) {
        if let Some(m) = params
            .get("model")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
        {
            self.model = Some(m.to_string());
        }
        if let Some(window) = params
            .pointer("/tokenUsage/modelContextWindow")
            .or_else(|| params.pointer("/token_usage/model_context_window"))
            .or_else(|| params.pointer("/info/model_context_window"))
            .or_else(|| params.get("modelContextWindow"))
            .or_else(|| params.get("model_context_window"))
            .and_then(|v| v.as_u64())
            .filter(|&w| w > 0)
        {
            self.context_window_tokens = Some(window);
        }
        let total = params
            .pointer("/tokenUsage/total")
            .or_else(|| params.pointer("/token_usage/total"))
            .or_else(|| params.get("total"))
            .and_then(CodexUsageBreakdown::from_value);
        let last = params
            .pointer("/tokenUsage/last")
            .or_else(|| params.pointer("/token_usage/last"))
            .or_else(|| params.get("last"))
            .and_then(CodexUsageBreakdown::from_value);

        if self.prev_total.is_none()
            && self.latest_total.is_none()
            && let (Some(t), Some(l)) = (total, last)
        {
            self.prev_total = Some(t.delta_since(l));
        }
        let total_changed = total.is_some_and(|t| self.latest_total != Some(t));
        if let Some(l) = last {
            if l.raw_input_tokens > 0 {
                self.last_call_prompt_tokens = Some(l.raw_input_tokens);
            }
            if total.is_none() || total_changed {
                self.step_cache
                    .record_step(l.uncached_input_tokens(), l.cache_read_tokens, 0);
            }
            if total.is_none() {
                self.accum_last = self.accum_last.saturating_add(l);
                self.inference_steps = self.inference_steps.saturating_add(1);
            }
        }
        if let Some(t) = total {
            if total_changed {
                self.inference_steps = self.inference_steps.saturating_add(1);
            }
            self.latest_total = Some(t);
        }
    }

    pub(super) fn finalize_turn(&mut self, params: &Value) -> Option<DriverEvent> {
        let completed_usage = params
            .pointer("/turn/usage")
            .or_else(|| params.get("usage"))
            .and_then(CodexUsageBreakdown::from_value);
        let model = params
            .pointer("/turn/model")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(ToOwned::to_owned)
            .or_else(|| self.model.take());

        let latest_total = self.latest_total.take();
        let accum_last = std::mem::take(&mut self.accum_last);
        let last_call_prompt_tokens = self.last_call_prompt_tokens.take();
        let context_window_tokens = self.context_window_tokens;
        let inference_steps = std::mem::take(&mut self.inference_steps);
        let (last_call_cache_hit_pct, cache_reset_count) = self.step_cache.take_turn_cache();

        let breakdown = if let Some(u) = completed_usage {
            if let Some(t) = latest_total {
                self.prev_total = Some(t);
            }
            Some(u)
        } else if let Some(t) = latest_total {
            let delta = match self.prev_total {
                Some(prev) => t.delta_since(prev),
                None => t,
            };
            self.prev_total = Some(t);
            delta.is_non_zero().then_some(delta)
        } else if accum_last.is_non_zero() {
            Some(accum_last)
        } else {
            None
        }?;

        Some(DriverEvent::TurnUsage {
            input_tokens: breakdown.uncached_input_tokens(),
            output_tokens: breakdown.output_tokens,
            cache_read_tokens: breakdown.cache_read_tokens,
            cache_write_tokens: 0,
            last_call_prompt_tokens,
            context_window_tokens,
            inference_steps: (inference_steps > 0).then_some(inference_steps),
            last_call_cache_hit_pct,
            cache_reset_count,
            reported_cost_usd: None,
            model,
        })
    }

    pub(super) fn current_turn_progress(&self) -> Option<DriverEvent> {
        let breakdown = if let Some(t) = self.latest_total {
            let delta = match self.prev_total {
                Some(prev) => t.delta_since(prev),
                None => t,
            };
            delta.is_non_zero().then_some(delta)?
        } else if self.accum_last.is_non_zero() {
            self.accum_last
        } else {
            return None;
        };
        let (last_call_cache_hit_pct, cache_reset_count) = self.step_cache.peek_turn_cache();
        Some(DriverEvent::TurnUsageProgress {
            input_tokens: breakdown.uncached_input_tokens(),
            output_tokens: breakdown.output_tokens,
            cache_read_tokens: breakdown.cache_read_tokens,
            cache_write_tokens: 0,
            last_call_prompt_tokens: self.last_call_prompt_tokens,
            inference_steps: (self.inference_steps > 0).then_some(self.inference_steps),
            last_call_cache_hit_pct,
            cache_reset_count,
            reported_cost_usd: None,
            model: self.model.clone(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn codex_turn_usage_tracker_emits_once_per_turn_without_reasoning_double_count() {
        let mut tracker = CodexTurnUsageTracker::default();

        // Turn 1: 3 tool-call steps. `outputTokens` ALREADY includes `reasoningOutputTokens`.
        // `tokenUsage.total` is cumulative across the thread; `tokenUsage.last` is the single call.
        tracker.on_token_usage_updated(&json!({
            "model": "gpt-5.4",
            "tokenUsage": {
                "modelContextWindow": 272000,
                "last": { "inputTokens": 20000, "cachedInputTokens": 12000, "outputTokens": 800, "reasoningOutputTokens": 500 },
                "total": { "inputTokens": 20000, "cachedInputTokens": 12000, "outputTokens": 800, "reasoningOutputTokens": 500 }
            }
        }));
        tracker.on_token_usage_updated(&json!({
            "tokenUsage": {
                "last": { "inputTokens": 28000, "cachedInputTokens": 20000, "outputTokens": 1100, "reasoningOutputTokens": 700 },
                "total": { "inputTokens": 48000, "cachedInputTokens": 32000, "outputTokens": 1900, "reasoningOutputTokens": 1200 }
            }
        }));
        tracker.on_token_usage_updated(&json!({
            "tokenUsage": {
                "last": { "inputTokens": 35000, "cachedInputTokens": 30000, "outputTokens": 900, "reasoningOutputTokens": 400 },
                "total": { "inputTokens": 83000, "cachedInputTokens": 62000, "outputTokens": 2800, "reasoningOutputTokens": 1600 }
            }
        }));

        // Emit once on `turn/completed` (without inline turn.usage -> uses total delta)
        let ev1 = tracker
            .finalize_turn(&json!({ "turn": { "status": "completed" } }))
            .expect("turn 1 usage");
        match ev1 {
            DriverEvent::TurnUsage {
                input_tokens,
                output_tokens,
                cache_read_tokens,
                cache_write_tokens,
                last_call_prompt_tokens,
                context_window_tokens,
                inference_steps,
                last_call_cache_hit_pct,
                cache_reset_count,
                reported_cost_usd,
                model,
            } => {
                assert!(reported_cost_usd.is_none());
                // Uncached input = 83000 - 62000 = 21000
                assert_eq!(input_tokens, 21_000);
                // Output is 2800 (NOT 2800 + 1600!)
                assert_eq!(output_tokens, 2_800);
                assert_eq!(cache_read_tokens, 62_000);
                assert_eq!(cache_write_tokens, 0);
                // Instantaneous single-call prompt occupancy is 35000 (NOT 83000!)
                assert_eq!(last_call_prompt_tokens, Some(35_000));
                assert_eq!(context_window_tokens, Some(272_000));
                assert_eq!(inference_steps, Some(3));
                assert_eq!(last_call_cache_hit_pct, Some(86));
                assert_eq!(cache_reset_count, 0);
                assert_eq!(model.as_deref(), Some("gpt-5.4"));
            }
            other => panic!("expected TurnUsage, got {other:?}"),
        }

        // Turn 2: `total` continues growing cumulatively; tracker must emit ONLY the delta for Turn 2.
        tracker.on_token_usage_updated(&json!({
            "tokenUsage": {
                "last": { "inputTokens": 42000, "cachedInputTokens": 36000, "outputTokens": 600, "reasoningOutputTokens": 200 },
                "total": { "inputTokens": 125000, "cachedInputTokens": 98000, "outputTokens": 3400, "reasoningOutputTokens": 1800 }
            }
        }));
        match tracker
            .current_turn_progress()
            .expect("mid-turn incremental progress")
        {
            DriverEvent::TurnUsageProgress {
                input_tokens,
                output_tokens,
                cache_read_tokens,
                cache_write_tokens,
                reported_cost_usd,
                ..
            } => {
                assert_eq!(input_tokens, 6_000);
                assert_eq!(output_tokens, 600);
                assert_eq!(cache_read_tokens, 36_000);
                assert_eq!(cache_write_tokens, 0);
                assert!(reported_cost_usd.is_none());
            }
            other => panic!("expected TurnUsageProgress, got {other:?}"),
        }
        let ev2 = tracker
            .finalize_turn(&json!({ "turn": { "status": "completed" } }))
            .expect("turn 2 usage");
        match ev2 {
            DriverEvent::TurnUsage {
                input_tokens,
                output_tokens,
                cache_read_tokens,
                last_call_prompt_tokens,
                ..
            } => {
                // Delta total input = 125000 - 83000 = 42000; delta cache = 98000 - 62000 = 36000; uncached = 6000
                assert_eq!(input_tokens, 6_000);
                assert_eq!(output_tokens, 600);
                assert_eq!(cache_read_tokens, 36_000);
                assert_eq!(last_call_prompt_tokens, Some(42_000));
            }
            other => panic!("expected TurnUsage, got {other:?}"),
        }
    }

    #[test]
    fn codex_usage_tracker_resume_and_reattach_turn_2_does_not_rebill_turn_1() {
        // Fresh Turn 1: Step 1 (`total == last`), then Step 2 (`total = step1 + step2`).
        let mut fresh_tracker = CodexTurnUsageTracker::default();
        fresh_tracker.on_token_usage_updated(&json!({
            "model": "gpt-5.4",
            "tokenUsage": {
                "modelContextWindow": 1_050_000,
                "total": { "inputTokens": 5_000, "outputTokens": 200, "cachedInputTokens": 4_000 },
                "last":  { "inputTokens": 5_000, "outputTokens": 200, "cachedInputTokens": 4_000 }
            }
        }));
        fresh_tracker.on_token_usage_updated(&json!({
            "tokenUsage": {
                "total": { "inputTokens": 11_000, "outputTokens": 500, "cachedInputTokens": 9_000 },
                "last":  { "inputTokens": 6_000,  "outputTokens": 300, "cachedInputTokens": 5_000 }
            }
        }));
        match fresh_tracker
            .finalize_turn(&json!({}))
            .expect("turn 1 usage")
        {
            DriverEvent::TurnUsage {
                input_tokens,
                output_tokens,
                cache_read_tokens,
                last_call_prompt_tokens,
                context_window_tokens,
                ..
            } => {
                assert_eq!(input_tokens, 2_000);
                assert_eq!(output_tokens, 500);
                assert_eq!(cache_read_tokens, 9_000);
                assert_eq!(last_call_prompt_tokens, Some(6_000));
                assert_eq!(context_window_tokens, Some(1_050_000));
            }
            other => panic!("unexpected event: {other:?}"),
        }

        // Simulate hot-reattach or `thread/resume` starting a brand-new `CodexTurnUsageTracker`
        // before Turn 2 while upstream `total` already carries Turn 1's cumulative (11k / 500 / 9k).
        let mut resumed_tracker = CodexTurnUsageTracker::default();
        // Turn 2 Step 1: last = (7k in, 300 out, 6k cached) -> total = (18k in, 800 out, 15k cached)
        resumed_tracker.on_token_usage_updated(&json!({
            "model": "gpt-5.4",
            "tokenUsage": {
                "modelContextWindow": 1_050_000,
                "total": { "inputTokens": 18_000, "outputTokens": 800, "cachedInputTokens": 15_000 },
                "last":  { "inputTokens": 7_000,  "outputTokens": 300, "cachedInputTokens": 6_000 }
            }
        }));
        // Turn 2 Step 2: last = (8k in, 400 out, 7k cached) -> total = (26k in, 1200 out, 22k cached)
        resumed_tracker.on_token_usage_updated(&json!({
            "tokenUsage": {
                "total": { "inputTokens": 26_000, "outputTokens": 1_200, "cachedInputTokens": 22_000 },
                "last":  { "inputTokens": 8_000,  "outputTokens": 400,   "cachedInputTokens": 7_000 }
            }
        }));
        // Turn 2 total delta must equal Step 1 + Step 2 ONLY:
        // raw_input = 15_000, cache_read = 13_000 => uncached input = 2_000, output = 700.
        match resumed_tracker
            .finalize_turn(&json!({}))
            .expect("turn 2 usage")
        {
            DriverEvent::TurnUsage {
                input_tokens,
                output_tokens,
                cache_read_tokens,
                last_call_prompt_tokens,
                context_window_tokens,
                ..
            } => {
                assert_eq!(input_tokens, 2_000, "must not re-bill Turn 1 input tokens");
                assert_eq!(output_tokens, 700, "must not re-bill Turn 1 output tokens");
                assert_eq!(
                    cache_read_tokens, 13_000,
                    "must not re-bill Turn 1 cached tokens"
                );
                assert_eq!(last_call_prompt_tokens, Some(8_000));
                assert_eq!(context_window_tokens, Some(1_050_000));
            }
            other => panic!("unexpected event: {other:?}"),
        }
    }
}
