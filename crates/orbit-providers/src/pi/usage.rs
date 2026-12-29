//! Pi message usage and per-turn reporting.

use serde_json::Value;

use crate::driver::{DriverEvent, StepCacheTracker};

#[derive(Debug, Default, Clone, PartialEq)]
struct PiStepUsage {
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    official_cost_usd: Option<f64>,
    model: Option<String>,
}

#[derive(Debug, Default, Clone, PartialEq)]
pub(super) struct PiTurnUsageAccumulator {
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    pub(super) last_call_prompt_tokens: Option<u64>,
    step_cache: StepCacheTracker,
    model: Option<String>,
    total_steps: u32,
    official_cost_steps: u32,
    official_cost_sum_usd: f64,
}

impl PiTurnUsageAccumulator {
    pub(super) fn record_message(&mut self, message: &Value) -> bool {
        let Some(step) = parse_pi_message_usage(message) else {
            return false;
        };
        self.record_step(step);
        true
    }

    fn record_step(&mut self, step: PiStepUsage) {
        if step.input_tokens == 0
            && step.output_tokens == 0
            && step.cache_read_tokens == 0
            && step.cache_write_tokens == 0
        {
            return;
        }
        self.input_tokens = self.input_tokens.saturating_add(step.input_tokens);
        self.output_tokens = self.output_tokens.saturating_add(step.output_tokens);
        self.cache_read_tokens = self
            .cache_read_tokens
            .saturating_add(step.cache_read_tokens);
        self.cache_write_tokens = self
            .cache_write_tokens
            .saturating_add(step.cache_write_tokens);
        let call_prompt = step
            .input_tokens
            .saturating_add(step.cache_read_tokens)
            .saturating_add(step.cache_write_tokens);
        if call_prompt > 0 {
            self.last_call_prompt_tokens = Some(call_prompt);
            self.step_cache.record_step(
                step.input_tokens,
                step.cache_read_tokens,
                step.cache_write_tokens,
            );
        }
        if step.model.is_some() {
            self.model = step.model;
        }
        self.total_steps = self.total_steps.saturating_add(1);
        if let Some(cost) = step.official_cost_usd {
            self.official_cost_steps = self.official_cost_steps.saturating_add(1);
            self.official_cost_sum_usd += cost;
        }
    }

    fn reported_cost_usd(&self) -> Option<f64> {
        (self.total_steps > 0
            && self.official_cost_steps == self.total_steps
            && self.official_cost_sum_usd.is_finite()
            && self.official_cost_sum_usd > 0.0)
            .then_some(self.official_cost_sum_usd)
    }

    fn is_non_zero(&self) -> bool {
        self.input_tokens > 0
            || self.output_tokens > 0
            || self.cache_read_tokens > 0
            || self.cache_write_tokens > 0
    }

    pub(super) fn to_progress_event(&self) -> Option<DriverEvent> {
        let (last_call_cache_hit_pct, cache_reset_count) = self.step_cache.peek_turn_cache();
        self.is_non_zero().then(|| DriverEvent::TurnUsageProgress {
            input_tokens: self.input_tokens,
            output_tokens: self.output_tokens,
            cache_read_tokens: self.cache_read_tokens,
            cache_write_tokens: self.cache_write_tokens,
            last_call_prompt_tokens: self.last_call_prompt_tokens,
            inference_steps: (self.total_steps > 0).then_some(self.total_steps),
            last_call_cache_hit_pct,
            cache_reset_count,
            reported_cost_usd: self.reported_cost_usd(),
            model: self.model.clone(),
        })
    }

    pub(super) fn into_turn_usage(mut self) -> Option<DriverEvent> {
        let (last_call_cache_hit_pct, cache_reset_count) = self.step_cache.take_turn_cache();
        self.is_non_zero().then(|| {
            let reported_cost_usd = self.reported_cost_usd();
            DriverEvent::TurnUsage {
                input_tokens: self.input_tokens,
                output_tokens: self.output_tokens,
                cache_read_tokens: self.cache_read_tokens,
                cache_write_tokens: self.cache_write_tokens,
                last_call_prompt_tokens: self.last_call_prompt_tokens,
                context_window_tokens: None,
                inference_steps: (self.total_steps > 0).then_some(self.total_steps),
                last_call_cache_hit_pct,
                cache_reset_count,
                reported_cost_usd,
                model: self.model,
            }
        })
    }
}

fn parse_pi_message_usage(msg: &Value) -> Option<PiStepUsage> {
    let usage = msg.get("usage")?;
    let input_tokens = usage
        .get("input")
        .or_else(|| usage.get("inputTokens"))
        .or_else(|| usage.get("input_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let output_tokens = usage
        .get("output")
        .or_else(|| usage.get("outputTokens"))
        .or_else(|| usage.get("output_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cache_read_tokens = usage
        .get("cacheRead")
        .or_else(|| usage.get("cache_read"))
        .or_else(|| usage.get("cacheReadInputTokens"))
        .or_else(|| usage.get("cache_read_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cache_write_tokens = usage
        .get("cacheWrite")
        .or_else(|| usage.get("cache_write"))
        .or_else(|| usage.get("cacheCreationInputTokens"))
        .or_else(|| usage.get("cache_write_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    if input_tokens == 0 && output_tokens == 0 && cache_read_tokens == 0 && cache_write_tokens == 0
    {
        return None;
    }
    let official_cost_usd = usage
        .pointer("/cost/total")
        .or_else(|| usage.get("costUsd"))
        .or_else(|| usage.get("cost_usd"))
        .and_then(Value::as_f64)
        .filter(|c| c.is_finite() && *c > 0.0);
    let model = msg
        .get("model")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    Some(PiStepUsage {
        input_tokens,
        output_tokens,
        cache_read_tokens,
        cache_write_tokens,
        official_cost_usd,
        model,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn pi_message_usage_parses_omp_fields_accumulates_steps_and_preserves_official_cost() {
        let mut accum = PiTurnUsageAccumulator::default();
        let msg1 = json!({
            "role": "assistant",
            "model": "claude-opus-4-6",
            "usage": {
                "input": 400,
                "output": 120,
                "cacheRead": 12_000,
                "cacheWrite": 300,
                "cost": { "total": 0.015 }
            }
        });
        assert!(accum.record_message(&msg1));

        let msg2 = json!({
            "role": "assistant",
            "model": "claude-opus-4-6",
            "usage": {
                "input": 100,
                "output": 80,
                "cacheRead": 12_400,
                "cacheWrite": 0,
                "cost": { "total": 0.011 }
            }
        });
        assert!(accum.record_message(&msg2));

        match accum.to_progress_event().expect("progress") {
            DriverEvent::TurnUsageProgress {
                input_tokens,
                output_tokens,
                cache_read_tokens,
                cache_write_tokens,
                last_call_prompt_tokens,
                inference_steps,
                last_call_cache_hit_pct,
                cache_reset_count,
                reported_cost_usd,
                model,
            } => {
                assert_eq!(input_tokens, 500);
                assert_eq!(output_tokens, 200);
                assert_eq!(cache_read_tokens, 24_400);
                assert_eq!(cache_write_tokens, 300);
                assert_eq!(last_call_prompt_tokens, Some(12_500));
                assert_eq!(inference_steps, Some(2));
                assert_eq!(last_call_cache_hit_pct, Some(99));
                assert_eq!(cache_reset_count, 0);
                assert!((reported_cost_usd.expect("official cost") - 0.026).abs() < 1e-9);
                assert_eq!(model.as_deref(), Some("claude-opus-4-6"));
            }
            other => panic!("expected TurnUsageProgress, got {other:?}"),
        }

        match accum.into_turn_usage().expect("turn usage") {
            DriverEvent::TurnUsage {
                input_tokens,
                output_tokens,
                cache_read_tokens,
                cache_write_tokens,
                last_call_prompt_tokens,
                reported_cost_usd,
                model,
                ..
            } => {
                assert_eq!(input_tokens, 500);
                assert_eq!(output_tokens, 200);
                assert_eq!(cache_read_tokens, 24_400);
                assert_eq!(cache_write_tokens, 300);
                assert_eq!(last_call_prompt_tokens, Some(12_500));
                assert!((reported_cost_usd.expect("official cost") - 0.026).abs() < 1e-9);
                assert_eq!(model.as_deref(), Some("claude-opus-4-6"));
            }
            other => panic!("expected TurnUsage, got {other:?}"),
        }

        // Zero cost.total falls back to None so pricing table handles uncatalogued paid models
        let unknown_cost_msg = json!({
            "role": "assistant",
            "model": "deepseek-v4-pro",
            "usage": {
                "input": 200,
                "output": 50,
                "cacheRead": 0,
                "cacheWrite": 0,
                "cost": { "total": 0.0 }
            }
        });
        let step_unknown = parse_pi_message_usage(&unknown_cost_msg).expect("unknown cost step");
        assert!(step_unknown.official_cost_usd.is_none());
    }
}
