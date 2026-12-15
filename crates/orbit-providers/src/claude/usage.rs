//! Claude token accounting, model attribution, and process-cumulative result snapshots.

use std::collections::HashMap;

use serde_json::Value;

#[cfg(test)]
mod tests;

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(super) struct ClaudeUsageQuad {
    pub(super) input: u64,
    pub(super) output: u64,
    pub(super) cache_read: u64,
    pub(super) cache_write: u64,
}

impl ClaudeUsageQuad {
    pub(super) fn from_value(v: &Value) -> Self {
        Self {
            input: v
                .get("inputTokens")
                .or_else(|| v.get("input_tokens"))
                .and_then(|x| x.as_u64())
                .unwrap_or(0),
            output: v
                .get("outputTokens")
                .or_else(|| v.get("output_tokens"))
                .and_then(|x| x.as_u64())
                .unwrap_or(0),
            cache_read: v
                .get("cacheReadInputTokens")
                .or_else(|| v.get("cache_read_input_tokens"))
                .and_then(|x| x.as_u64())
                .unwrap_or(0),
            cache_write: v
                .get("cacheCreationInputTokens")
                .or_else(|| v.get("cache_creation_input_tokens"))
                .and_then(|x| x.as_u64())
                .unwrap_or(0),
        }
    }

    pub(super) fn is_non_zero(self) -> bool {
        self.input > 0 || self.output > 0 || self.cache_read > 0 || self.cache_write > 0
    }

    fn total_tokens(self) -> u64 {
        self.input
            .saturating_add(self.output)
            .saturating_add(self.cache_read)
            .saturating_add(self.cache_write)
    }

    fn is_monotonic_from(self, prev: Self) -> bool {
        self.input >= prev.input
            && self.output >= prev.output
            && self.cache_read >= prev.cache_read
            && self.cache_write >= prev.cache_write
    }

    pub(super) fn delta_since(self, prev: Self) -> Self {
        if self.is_monotonic_from(prev) {
            Self {
                input: self.input - prev.input,
                output: self.output - prev.output,
                cache_read: self.cache_read - prev.cache_read,
                cache_write: self.cache_write - prev.cache_write,
            }
        } else {
            self
        }
    }

    pub(super) fn max_componentwise(self, other: Self) -> Self {
        Self {
            input: self.input.max(other.input),
            output: self.output.max(other.output),
            cache_read: self.cache_read.max(other.cache_read),
            cache_write: self.cache_write.max(other.cache_write),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct ClaudeModelCumulative {
    quad: ClaudeUsageQuad,
    cost_usd: Option<f64>,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct ClaudeTurnPrimaryUsage {
    pub(super) model: Option<String>,
    pub(super) context_window: Option<u64>,
    pub(super) quad: ClaudeUsageQuad,
    pub(super) reported_cost_usd: Option<f64>,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct ClaudeTurnAuxUsage {
    pub(super) model: String,
    pub(super) quad: ClaudeUsageQuad,
    pub(super) reported_cost_usd: Option<f64>,
}

fn strip_claude_1m_suffix(model: &str) -> &str {
    let trimmed = model.trim();
    match trimmed.split_at_checked(trimmed.len().saturating_sub(4)) {
        Some((base, suffix)) if suffix.eq_ignore_ascii_case("[1m]") => base.trim(),
        _ => trimmed,
    }
}

/// Match a root model preference against candidate model keys (exact case-insensitive, stripped
/// `[1m]` suffix, then Claude family alias `opus`/`sonnet`/`haiku`).
fn match_preferred_claude_model_index<T>(
    items: &[T],
    preferred_clean: Option<&str>,
    name_of: impl Fn(&T) -> &str,
) -> Option<usize> {
    let pref = preferred_clean?;
    if let Some(idx) = items
        .iter()
        .position(|item| name_of(item).trim().eq_ignore_ascii_case(pref))
    {
        return Some(idx);
    }
    let pref_base = strip_claude_1m_suffix(pref);
    if !pref_base.is_empty() {
        if let Some(idx) = items
            .iter()
            .position(|item| strip_claude_1m_suffix(name_of(item)).eq_ignore_ascii_case(pref_base))
        {
            return Some(idx);
        }
        let pref_lower = pref_base.to_ascii_lowercase();
        if matches!(pref_lower.as_str(), "opus" | "sonnet" | "haiku")
            && let Some(idx) = items.iter().position(|item| {
                strip_claude_1m_suffix(name_of(item))
                    .to_ascii_lowercase()
                    .contains(&pref_lower)
            })
        {
            return Some(idx);
        }
    }
    None
}

/// Process-scoped tracker for Claude CLI `"result"` `modelUsage` snapshots.
///
/// In bidirectional `stream-json` sessions, Claude Code reports session-cumulative per-model
/// token & cost totals inside `result.modelUsage` on every turn while top-level `result.usage`
/// carries per-invocation totals. This tracker diffs monotonic `modelUsage` snapshots against the
/// prior turn baseline so multi-turn sessions and inactive auxiliary models never re-record
/// cumulative totals, while safely handling hot-reattach and counter resets.
#[derive(Debug, Default)]
pub(super) struct ClaudeResultUsageTracker {
    reattached_without_baseline: bool,
    prev_model_usage: HashMap<String, ClaudeModelCumulative>,
    prev_total_cost_usd: Option<f64>,
}

impl ClaudeResultUsageTracker {
    pub(super) fn new(is_reattached: bool) -> Self {
        Self {
            reattached_without_baseline: is_reattached,
            prev_model_usage: HashMap::new(),
            prev_total_cost_usd: None,
        }
    }

    pub(super) fn reset_for_fresh_process(&mut self) {
        self.prev_model_usage.clear();
        self.prev_total_cost_usd = None;
        self.reattached_without_baseline = false;
    }

    fn parse_model_usage_map(val: &Value) -> Option<Vec<(String, ClaudeModelCumulative)>> {
        let map = val.get("modelUsage").and_then(Value::as_object)?;
        let mut entries: Vec<(String, ClaudeModelCumulative)> = map
            .iter()
            .filter(|(k, _)| !k.trim().is_empty())
            .map(|(k, v)| {
                let cost_usd = v
                    .get("costUSD")
                    .or_else(|| v.get("cost_usd"))
                    .and_then(Value::as_f64)
                    .filter(|c| c.is_finite() && *c >= 0.0);
                (
                    k.clone(),
                    ClaudeModelCumulative {
                        quad: ClaudeUsageQuad::from_value(v),
                        cost_usd,
                    },
                )
            })
            .collect();
        if entries.is_empty() {
            return None;
        }
        entries.sort_by(|a, b| a.0.cmp(&b.0));
        Some(entries)
    }

    fn parse_top_total_cost_usd(val: &Value) -> Option<f64> {
        val.get("total_cost_usd")
            .or_else(|| val.get("totalCostUsd"))
            .and_then(Value::as_f64)
            .filter(|c| c.is_finite() && *c >= 0.0)
    }

    pub(super) fn observe_historical_result(&mut self, val: &Value) {
        if let Some(entries) = Self::parse_model_usage_map(val) {
            for (k, v) in entries {
                self.prev_model_usage.insert(k, v);
            }
            self.reattached_without_baseline = false;
        }
        if let Some(tc) = Self::parse_top_total_cost_usd(val) {
            self.prev_total_cost_usd = Some(tc);
        }
    }

    pub(super) fn extract_turn_usages(
        &mut self,
        val: &Value,
        preferred_root_model: Option<&str>,
        step_usage_sum: ClaudeUsageQuad,
    ) -> (Option<ClaudeTurnPrimaryUsage>, Vec<ClaudeTurnAuxUsage>) {
        let preferred_clean = preferred_root_model
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let top_quad = val
            .get("usage")
            .map(ClaudeUsageQuad::from_value)
            .unwrap_or_default();
        let cur_total_cost = Self::parse_top_total_cost_usd(val);

        if let Some(cur_entries) = Self::parse_model_usage_map(val) {
            if self.reattached_without_baseline {
                for (model_key, cur_cum) in &cur_entries {
                    self.prev_model_usage.insert(model_key.clone(), *cur_cum);
                }
                self.prev_total_cost_usd = cur_total_cost;
                self.reattached_without_baseline = false;

                let turn_quad = if top_quad.is_non_zero() {
                    top_quad
                } else {
                    step_usage_sum
                };
                if !turn_quad.is_non_zero() {
                    return (None, Vec::new());
                }
                let reported_model =
                    match_preferred_claude_model_index(&cur_entries, preferred_clean, |(k, _)| {
                        k.as_str()
                    })
                    .map(|idx| cur_entries[idx].0.clone())
                    .or_else(|| preferred_clean.map(ToOwned::to_owned))
                    .or_else(|| select_dominant_claude_model(val));
                let reported_window =
                    extract_claude_model_context_window(val, reported_model.as_deref());
                return (
                    Some(ClaudeTurnPrimaryUsage {
                        model: reported_model,
                        context_window: reported_window,
                        quad: turn_quad,
                        reported_cost_usd: None,
                    }),
                    Vec::new(),
                );
            }

            let cur_entries_len = cur_entries.len();
            let any_model_non_zero = cur_entries.iter().any(|(_, c)| c.quad.is_non_zero());
            let mut any_monotonic_from_prev = false;
            let mut all_had_prev_and_zero_delta = true;
            let mut delta_entries: Vec<(String, ClaudeUsageQuad, Option<f64>, bool)> =
                Vec::with_capacity(cur_entries_len);

            for (model_key, cur_cum) in cur_entries {
                let prev_opt = self.prev_model_usage.get(&model_key).copied();
                let (delta_quad, delta_cost, had_prev) = match prev_opt {
                    Some(prev) => {
                        let mono = cur_cum.quad.is_monotonic_from(prev.quad);
                        if mono {
                            any_monotonic_from_prev = true;
                        }
                        let dq = cur_cum.quad.delta_since(prev.quad);
                        let dc = match (cur_cum.cost_usd, prev.cost_usd, mono) {
                            (Some(c), Some(pc), true) if c + 1e-9 >= pc => Some((c - pc).max(0.0)),
                            (Some(c), Some(_), true) => Some(c),
                            (Some(_), None, true) => None,
                            (Some(c), _, false) => Some(c),
                            (None, _, _) => None,
                        };
                        (dq, dc, true)
                    }
                    None => {
                        all_had_prev_and_zero_delta = false;
                        (cur_cum.quad, cur_cum.cost_usd, false)
                    }
                };
                self.prev_model_usage.insert(model_key.clone(), cur_cum);
                if delta_quad.is_non_zero() {
                    all_had_prev_and_zero_delta = false;
                    delta_entries.push((model_key, delta_quad, delta_cost, had_prev));
                }
            }

            let prev_total_cost = self.prev_total_cost_usd;
            if cur_total_cost.is_some() {
                self.prev_total_cost_usd = cur_total_cost;
            }

            if delta_entries.is_empty() {
                if any_model_non_zero && all_had_prev_and_zero_delta {
                    return (None, Vec::new());
                }
            } else {
                let dom_idx = match_preferred_claude_model_index(
                    &delta_entries,
                    preferred_clean,
                    |(k, _, _, _)| k.as_str(),
                )
                .or_else(|| {
                    delta_entries
                        .iter()
                        .enumerate()
                        .max_by(|(_, a), (_, b)| {
                            a.1.total_tokens()
                                .cmp(&b.1.total_tokens())
                                .then_with(|| a.0.cmp(&b.0))
                        })
                        .map(|(idx, _)| idx)
                })
                .unwrap_or(0);
                let (dom_name, mut dom_quad, dom_model_cost, dom_had_prev) =
                    delta_entries.remove(dom_idx);
                let reported_window = extract_claude_model_context_window(val, Some(&dom_name));
                if delta_entries.is_empty() && cur_entries_len == 1 && !dom_had_prev {
                    dom_quad = dom_quad.max_componentwise(top_quad);
                }
                let primary_cost_usd = dom_model_cost.or_else(|| {
                    if delta_entries.is_empty()
                        && let Some(ct) = cur_total_cost
                    {
                        if any_monotonic_from_prev {
                            Some(match prev_total_cost {
                                Some(pt) if ct + 1e-9 >= pt => (ct - pt).max(0.0),
                                Some(_) | None => ct,
                            })
                        } else {
                            Some(ct)
                        }
                    } else {
                        None
                    }
                });
                let extras = delta_entries
                    .into_iter()
                    .map(|(model, quad, reported_cost_usd, _)| ClaudeTurnAuxUsage {
                        model,
                        quad,
                        reported_cost_usd,
                    })
                    .collect();
                return (
                    Some(ClaudeTurnPrimaryUsage {
                        model: Some(dom_name),
                        context_window: reported_window,
                        quad: dom_quad,
                        reported_cost_usd: primary_cost_usd,
                    }),
                    extras,
                );
            }
        } else if cur_total_cost.is_some() {
            let prev_total_cost = self.prev_total_cost_usd;
            self.prev_total_cost_usd = cur_total_cost;
            let effective_quad = if top_quad.is_non_zero() {
                top_quad
            } else {
                step_usage_sum
            };
            if effective_quad.is_non_zero() {
                let fallback_model = preferred_clean
                    .map(ToOwned::to_owned)
                    .or_else(|| select_dominant_claude_model(val));
                let reported_window =
                    extract_claude_model_context_window(val, fallback_model.as_deref());
                let reported_cost_usd = if self.reattached_without_baseline {
                    self.reattached_without_baseline = false;
                    None
                } else {
                    match (cur_total_cost, prev_total_cost) {
                        (Some(ct), Some(pt)) if ct + 1e-9 >= pt => Some((ct - pt).max(0.0)),
                        (Some(ct), _) => Some(ct),
                        _ => None,
                    }
                };
                return (
                    Some(ClaudeTurnPrimaryUsage {
                        model: fallback_model,
                        context_window: reported_window,
                        quad: effective_quad,
                        reported_cost_usd,
                    }),
                    Vec::new(),
                );
            }
        }

        if top_quad.is_non_zero() {
            let fallback_model = preferred_clean
                .map(ToOwned::to_owned)
                .or_else(|| select_dominant_claude_model(val));
            let reported_window =
                extract_claude_model_context_window(val, fallback_model.as_deref());
            let reported_cost_usd = if self.reattached_without_baseline {
                None
            } else {
                cur_total_cost
            };
            return (
                Some(ClaudeTurnPrimaryUsage {
                    model: fallback_model,
                    context_window: reported_window,
                    quad: top_quad,
                    reported_cost_usd,
                }),
                Vec::new(),
            );
        }
        (None, Vec::new())
    }
}

/// Extract instantaneous single-call prompt token count from a top-level Claude `"assistant"` event.
pub(super) fn extract_claude_message_prompt_tokens(val: &Value) -> Option<u64> {
    let usage = val.pointer("/message/usage")?;
    let quad = ClaudeUsageQuad::from_value(usage);
    let total = quad
        .input
        .saturating_add(quad.cache_read)
        .saturating_add(quad.cache_write);
    (total > 0).then_some(total)
}

fn select_dominant_claude_model(val: &Value) -> Option<String> {
    if let Some(map) = val.get("modelUsage").and_then(|v| v.as_object()) {
        let best = map
            .iter()
            .filter(|(k, _)| !k.trim().is_empty())
            .map(|(model, value)| (ClaudeUsageQuad::from_value(value).total_tokens(), model))
            .max()
            .map(|(_, model)| model.clone());
        if best.is_some() {
            return best;
        }
    }
    val.get("model")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .map(ToOwned::to_owned)
}

fn extract_claude_model_context_window(val: &Value, dominant_model: Option<&str>) -> Option<u64> {
    let map = val.get("modelUsage").and_then(|v| v.as_object())?;
    let entry = dominant_model
        .and_then(|m| map.get(m))
        .or_else(|| map.values().next())?;
    entry
        .get("contextWindow")
        .or_else(|| entry.get("context_window"))
        .and_then(|v| v.as_u64())
        .filter(|&w| w > 0)
}
