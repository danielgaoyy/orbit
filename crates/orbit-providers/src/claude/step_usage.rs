//! Per-turn usage from assistant message frames, deduplicated by message ID.

use std::collections::HashMap;

use serde_json::Value;

use super::usage::ClaudeUsageQuad;
use crate::driver::StepCacheTracker;

#[derive(Default)]
pub(super) struct ClaudeStepUsage {
    steps: HashMap<String, ClaudeUsageQuad>,
    anonymous_seq: u64,
    totals: ClaudeUsageQuad,
    active_step_key: Option<String>,
    active_step_quad: ClaudeUsageQuad,
    step_cache: StepCacheTracker,
}

impl ClaudeStepUsage {
    fn flush_active_step_cache(&mut self) {
        if self.active_step_key.take().is_some() {
            let quad = std::mem::take(&mut self.active_step_quad);
            self.step_cache
                .record_step(quad.input, quad.cache_read, quad.cache_write);
        }
    }

    pub(super) fn record(&mut self, message: &Value) -> Option<ClaudeUsageQuad> {
        let frame = ClaudeUsageQuad::from_value(message.pointer("/message/usage")?);
        if !frame.is_non_zero() {
            return None;
        }
        let key = message
            .pointer("/message/id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|id| !id.is_empty())
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| {
                self.anonymous_seq = self.anonymous_seq.saturating_add(1);
                format!("__anon_{}", self.anonymous_seq)
            });
        let previous = self.steps.entry(key.clone()).or_default();
        let merged = previous.max_componentwise(frame);
        if merged == *previous {
            return None;
        }
        let delta = merged.delta_since(*previous);
        *previous = merged;
        self.totals.input = self.totals.input.saturating_add(delta.input);
        self.totals.output = self.totals.output.saturating_add(delta.output);
        self.totals.cache_read = self.totals.cache_read.saturating_add(delta.cache_read);
        self.totals.cache_write = self.totals.cache_write.saturating_add(delta.cache_write);
        if self.active_step_key.as_deref() != Some(key.as_str()) {
            self.flush_active_step_cache();
            self.active_step_key = Some(key);
        }
        self.active_step_quad = merged;
        Some(self.totals)
    }

    pub(super) fn peek_cache_telemetry(&self) -> (Option<u8>, u32) {
        if self.active_step_key.is_some() {
            let mut preview = self.step_cache.clone();
            preview.record_step(
                self.active_step_quad.input,
                self.active_step_quad.cache_read,
                self.active_step_quad.cache_write,
            );
            preview.peek_turn_cache()
        } else {
            self.step_cache.peek_turn_cache()
        }
    }

    pub(super) fn step_count(&self) -> u32 {
        self.steps.len().min(u32::MAX as usize) as u32
    }

    pub(super) fn reset(&mut self) -> (ClaudeUsageQuad, u32, Option<u8>, u32) {
        self.flush_active_step_cache();
        let (last_call_cache_hit_pct, cache_reset_count) = self.step_cache.take_turn_cache();
        let count = self.step_count();
        self.steps.clear();
        self.anonymous_seq = 0;
        (
            std::mem::take(&mut self.totals),
            count,
            last_call_cache_hit_pct,
            cache_reset_count,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn step_usage_deduplicates_message_updates() {
        let mut steps = ClaudeStepUsage::default();
        let fields = |totals: ClaudeUsageQuad| {
            (
                totals.input,
                totals.output,
                totals.cache_read,
                totals.cache_write,
            )
        };

        let step1_a = json!({
            "message": {
                "id": "msg_1",
                "usage": {
                    "input_tokens": 200,
                    "output_tokens": 40,
                    "cache_read_input_tokens": 1_000,
                    "cache_creation_input_tokens": 100
                }
            }
        });
        assert_eq!(
            steps.record(&step1_a).map(fields),
            Some((200, 40, 1_000, 100))
        );
        // Repeat identical frame for same message id does not emit duplicate increment
        assert_eq!(steps.record(&step1_a).map(fields), None);
        // Updated final output count for msg_1 takes max rather than summing twice
        let step1_b = json!({
            "message": {
                "id": "msg_1",
                "usage": {
                    "input_tokens": 200,
                    "output_tokens": 95,
                    "cache_read_input_tokens": 1_000,
                    "cache_creation_input_tokens": 100
                }
            }
        });
        assert_eq!(
            steps.record(&step1_b).map(fields),
            Some((200, 95, 1_000, 100))
        );

        let step2 = json!({
            "message": {
                "id": "msg_2",
                "usage": {
                    "input_tokens": 50,
                    "output_tokens": 60,
                    "cache_read_input_tokens": 1_300,
                    "cache_creation_input_tokens": 0
                }
            }
        });
        assert_eq!(
            steps.record(&step2).map(fields),
            Some((250, 155, 2_300, 100))
        );
        assert_eq!(steps.record(&step1_a), None);
        let (reset_totals, reset_steps, last_pct, resets) = steps.reset();
        assert_eq!(fields(reset_totals), (250, 155, 2_300, 100));
        assert_eq!(reset_steps, 2);
        assert_eq!(last_pct, Some(96));
        assert_eq!(resets, 0);
        assert_eq!(steps.record(&step2).map(fields), Some((50, 60, 1_300, 0)));
    }
}
