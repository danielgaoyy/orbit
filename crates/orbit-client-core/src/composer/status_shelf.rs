//! Unified `ComposerStatusShelf` kernel (Goal Shelf + Plan-to-Goal criteria extraction +
//! loop cadence formatting) shared across Desktop, macOS, iOS, Android, and HarmonyOS.

use orbit_protocol::{GoalRunRecord, GoalStatus};
use serde::{Deserialize, Serialize};

/// Canonical duration (ms) a freshly-completed goal remains visible before auto-dismissing.
pub const GOAL_SUCCEEDED_AUTO_DISMISS_MS: i64 = 4_000;
/// Grace window (ms) so a goal finished right before entering a thread still confirms once.
pub const GOAL_SUCCEEDED_FRESH_HANDOFF_MS: i64 = 10_000;
/// Maximum recent window (ms) for succeeded-goal visibility checks.
pub const GOAL_SUCCEEDED_RECENT_WINDOW_MS: i64 = 120_000;

/// Returns `true` when a goal is actively executing, verifying, or paused (user-controllable).
pub const fn is_goal_active_or_paused(status: GoalStatus) -> bool {
    matches!(
        status,
        GoalStatus::Running | GoalStatus::Verifying | GoalStatus::Paused
    )
}

/// Count passed vs total acceptance criteria on a goal run.
pub fn count_goal_criteria(goal: &GoalRunRecord) -> (u32, u32) {
    let passed = goal.criteria.iter().filter(|c| c.passed).count() as u32;
    (passed, goal.criteria.len() as u32)
}

/// Compute active elapsed seconds matching Desktop, Apple, Android, and HarmonyOS verbatim:
/// - While `Running` / `Verifying`, adds live delta since `updated_at_ms` to `active_duration_secs`
///   (or falls back to `started_at_ms` when `active_duration_secs == 0`).
/// - While `Paused` or settled, freezes cleanly at `active_duration_secs` (or `finished_at_ms - started_at_ms`).
pub fn compute_goal_elapsed_secs(
    status: GoalStatus,
    active_duration_secs: u64,
    started_at_ms: u64,
    updated_at_ms: u64,
    finished_at_ms: Option<u64>,
    now_ms: u64,
) -> u64 {
    if matches!(status, GoalStatus::Running | GoalStatus::Verifying) {
        if active_duration_secs > 0 {
            let delta_ms = now_ms.saturating_sub(updated_at_ms);
            return active_duration_secs.saturating_add(delta_ms / 1_000);
        }
        let anchor = match (started_at_ms, updated_at_ms) {
            (0, 0) => return 0,
            (0, u) => u,
            (s, 0) => s,
            (s, u) => s.min(u),
        };
        return now_ms.saturating_sub(anchor) / 1_000;
    }
    if active_duration_secs > 0 {
        return active_duration_secs;
    }
    let end_ms = finished_at_ms.filter(|&v| v > 0).unwrap_or(updated_at_ms);
    end_ms.saturating_sub(started_at_ms) / 1_000
}

/// Format compact English goal duration (`45s`, `3m 12s`, `2h 15m`, `1d 4h`).
pub fn format_goal_duration_en(total_secs: u64) -> String {
    if total_secs < 60 {
        return format!("{total_secs}s");
    }
    let mins = total_secs / 60;
    let rem_secs = total_secs % 60;
    if mins < 60 {
        return if rem_secs > 0 {
            format!("{mins}m {rem_secs}s")
        } else {
            format!("{mins}m")
        };
    }
    let hours = mins / 60;
    let rem_mins = mins % 60;
    if hours < 24 {
        return if rem_mins > 0 {
            format!("{hours}h {rem_mins}m")
        } else {
            format!("{hours}h")
        };
    }
    let days = hours / 24;
    let rem_hours = hours % 24;
    if rem_hours > 0 {
        format!("{days}d {rem_hours}h")
    } else {
        format!("{days}d")
    }
}

/// Format `@every Ns` loop cadence expressions cleanly (`@every 30s` -> `30s`, `@every 300s` -> `5m`).
pub fn format_loop_cadence(cron_expr: &str) -> String {
    let trimmed = cron_expr.trim();
    if let Some(rest) = trimmed
        .strip_prefix("@every ")
        .or_else(|| trimmed.strip_prefix("@EVERY "))
    {
        let raw = rest.trim();
        if let Some(secs_str) = raw.strip_suffix('s').or_else(|| raw.strip_suffix('S'))
            && let Ok(secs) = secs_str.trim().parse::<u64>()
        {
            if secs >= 3_600 && secs.is_multiple_of(3_600) {
                return format!("{}h", secs / 3_600);
            }
            if secs >= 60 && secs.is_multiple_of(60) {
                return format!("{}m", secs / 60);
            }
            return format!("{secs}s");
        }
        return raw.to_string();
    }
    trimmed.to_string()
}

/// Deterministically extract actionable acceptance criteria from an approved plan's
/// Markdown checklist (`- [ ] ...` / `* [x] ...`) or top-level numbered steps (`1. ...`),
/// ignoring fenced code blocks (` ``` ` / `~~~`).
pub fn extract_goal_criteria_from_plan_markdown(markdown: &str, max_items: usize) -> Vec<String> {
    let normalized = markdown.replace("\r\n", "\n");
    let mut checklist: Vec<String> = Vec::new();
    let mut numbered: Vec<String> = Vec::new();
    let mut in_fence = false;

    for raw_line in normalized.split('\n') {
        let trimmed = raw_line.trim();
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence || trimmed.is_empty() {
            continue;
        }

        if let Some(rest) = parse_markdown_checkbox_item(trimmed) {
            let label = rest.replace("**", "").trim().to_string();
            if label.chars().count() >= 3 && !checklist.contains(&label) {
                checklist.push(label);
            }
            continue;
        }

        if !raw_line.starts_with("    ")
            && !raw_line.starts_with('\t')
            && let Some(rest) = parse_markdown_numbered_item(raw_line.trim_start())
        {
            let label = rest.replace("**", "").trim().to_string();
            if label.chars().count() >= 3 && !numbered.contains(&label) {
                numbered.push(label);
            }
        }
    }

    let chosen = if !checklist.is_empty() {
        checklist
    } else {
        numbered
    };
    chosen.into_iter().take(max_items.max(1)).collect()
}

fn parse_markdown_checkbox_item(trimmed: &str) -> Option<&str> {
    let first = trimmed.as_bytes().first().copied()?;
    if !matches!(first, b'-' | b'*' | b'+') {
        return None;
    }
    let after_bullet = trimmed[1..].trim_start();
    if after_bullet.len() == trimmed.len() - 1 {
        return None;
    }
    let rest = after_bullet
        .strip_prefix("[ ]")
        .or_else(|| after_bullet.strip_prefix("[x]"))
        .or_else(|| after_bullet.strip_prefix("[X]"))?;
    let body = rest.trim_start();
    if body.len() == rest.len() || body.is_empty() {
        None
    } else {
        Some(body)
    }
}

fn parse_markdown_numbered_item(trimmed_start: &str) -> Option<&str> {
    let digits_len = trimmed_start
        .bytes()
        .take_while(|b| b.is_ascii_digit())
        .count();
    if digits_len == 0 {
        return None;
    }
    let after_digits = &trimmed_start[digits_len..];
    let after_punct = after_digits
        .strip_prefix('.')
        .or_else(|| after_digits.strip_prefix(')'))?;
    let body = after_punct.trim_start();
    if body.len() == after_punct.len() || body.is_empty() {
        None
    } else {
        Some(body)
    }
}

fn is_newer_goal(candidate: &GoalRunRecord, incumbent: &GoalRunRecord) -> bool {
    if candidate.updated_at_ms != incumbent.updated_at_ms {
        candidate.updated_at_ms > incumbent.updated_at_ms
    } else {
        candidate.goal_id > incumbent.goal_id
    }
}

/// Select the canonical session goal run for `agent_id`:
/// deduplicates by `goal_id` keeping newest `updated_at_ms`, preferring active/paused goals
/// ahead of settled ones.
pub fn select_session_goal_run(goals: &[GoalRunRecord], agent_id: &str) -> Option<GoalRunRecord> {
    if agent_id.is_empty() {
        return None;
    }
    let mut merged: std::collections::HashMap<&str, &GoalRunRecord> =
        std::collections::HashMap::new();
    for g in goals.iter().filter(|g| g.agent_id == agent_id) {
        merged
            .entry(g.goal_id.as_str())
            .and_modify(|cur| {
                if g.updated_at_ms >= cur.updated_at_ms {
                    *cur = g;
                }
            })
            .or_insert(g);
    }
    if merged.is_empty() {
        return None;
    }
    let mut active_best: Option<&GoalRunRecord> = None;
    let mut latest_best: Option<&GoalRunRecord> = None;
    for g in merged.values().copied() {
        if is_goal_active_or_paused(g.status) && active_best.is_none_or(|cur| is_newer_goal(g, cur))
        {
            active_best = Some(g);
        }
        if latest_best.is_none_or(|cur| is_newer_goal(g, cur)) {
            latest_best = Some(g);
        }
    }
    active_best.or(latest_best).cloned()
}

/// Cross-client Goal Shelf reconciliation state (mirroring Desktop / Apple / HarmonyOS).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GoalShelfPreferenceView {
    pub goal_id: String,
    pub open: bool,
    pub dismissed: bool,
    pub observed_active: bool,
    pub settled_live: bool,
    pub settled_turn_anchor_seq: Option<i64>,
}

/// Reconcile Goal Shelf visibility, live-settlement auto-dismiss eligibility, and next-turn retirement.
pub fn reconcile_goal_shelf(
    previous: Option<&GoalShelfPreferenceView>,
    goal: Option<&GoalRunRecord>,
    latest_turn_anchor_seq: Option<i64>,
    is_dismissed: bool,
    now_ms: i64,
) -> Option<GoalShelfPreferenceView> {
    let goal = goal?;
    let same_goal = previous.is_some_and(|p| p.goal_id == goal.goal_id);

    if is_goal_active_or_paused(goal.status) {
        return Some(GoalShelfPreferenceView {
            goal_id: goal.goal_id.clone(),
            open: if same_goal {
                previous.is_some_and(|p| p.open)
            } else {
                false
            },
            dismissed: false,
            observed_active: true,
            settled_live: false,
            settled_turn_anchor_seq: None,
        });
    }

    if is_dismissed || (same_goal && previous.is_some_and(|p| p.dismissed)) {
        return Some(GoalShelfPreferenceView {
            goal_id: goal.goal_id.clone(),
            open: false,
            dismissed: true,
            observed_active: same_goal && previous.is_some_and(|p| p.observed_active),
            settled_live: false,
            settled_turn_anchor_seq: if same_goal {
                previous.and_then(|p| p.settled_turn_anchor_seq)
            } else {
                None
            },
        });
    }

    let is_succeeded = goal.status == GoalStatus::Succeeded;
    let was_observed_active = same_goal && previous.is_some_and(|p| p.observed_active);
    let was_settled_live = same_goal && previous.is_some_and(|p| p.settled_live);
    let has_settled_state = was_settled_live
        || (same_goal && previous.and_then(|p| p.settled_turn_anchor_seq).is_some());
    let finished_at = goal
        .finished_at_ms
        .filter(|&v| v > 0)
        .unwrap_or(goal.updated_at_ms) as i64;
    // Allow modest forward clock skew (<= 60s) when a remote daemon's clock runs ahead of client.
    let is_fresh_handoff = !same_goal
        && finished_at > 0
        && now_ms.saturating_sub(finished_at) <= GOAL_SUCCEEDED_FRESH_HANDOFF_MS
        && finished_at.saturating_sub(now_ms) <= 60_000;

    if is_succeeded && !was_observed_active && !was_settled_live && !is_fresh_handoff {
        return Some(GoalShelfPreferenceView {
            goal_id: goal.goal_id.clone(),
            open: false,
            dismissed: true,
            observed_active: false,
            settled_live: false,
            settled_turn_anchor_seq: None,
        });
    }

    let mut settled_anchor = if has_settled_state {
        previous.and_then(|p| p.settled_turn_anchor_seq)
    } else {
        latest_turn_anchor_seq
    };
    if settled_anchor.unwrap_or(0) == 0
        && let Some(anchor) = latest_turn_anchor_seq
        && anchor > 0
    {
        settled_anchor = Some(anchor);
    }

    let had_confirmed_settled_anchor = same_goal
        && previous
            .and_then(|p| p.settled_turn_anchor_seq)
            .unwrap_or(0)
            > 0;
    let started_new_turn_after_settlement = if had_confirmed_settled_anchor
        && let Some(settled) = settled_anchor
        && settled > 0
        && let Some(current) = latest_turn_anchor_seq
    {
        current == 0 || current > settled
    } else {
        false
    };

    if started_new_turn_after_settlement {
        return Some(GoalShelfPreferenceView {
            goal_id: goal.goal_id.clone(),
            open: false,
            dismissed: true,
            observed_active: was_observed_active || !is_succeeded,
            settled_live: false,
            settled_turn_anchor_seq: settled_anchor,
        });
    }

    Some(GoalShelfPreferenceView {
        goal_id: goal.goal_id.clone(),
        open: if same_goal {
            previous.is_some_and(|p| p.open)
        } else {
            false
        },
        dismissed: false,
        observed_active: was_observed_active,
        settled_live: is_succeeded && (was_observed_active || was_settled_live || is_fresh_handoff),
        settled_turn_anchor_seq: settled_anchor,
    })
}

pub const fn should_schedule_goal_auto_dismiss(
    pref: &GoalShelfPreferenceView,
    is_hovered: bool,
) -> bool {
    !pref.dismissed && pref.settled_live && !pref.open && !is_hovered
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extract_goal_criteria_prefers_checkboxes_and_skips_code_fences() {
        let md = r#"
# Plan
```markdown
- [ ] fake item inside code fence
1. fake numbered inside fence
```
1. First fallback step
- [ ] **Ship** Rust safety kernel
- [x] Verify all 5 clients
"#;
        let items = extract_goal_criteria_from_plan_markdown(md, 12);
        assert_eq!(
            items,
            vec!["Ship Rust safety kernel", "Verify all 5 clients"]
        );

        let numbered_only = "1. Build bridge\n    1. nested subitem\n2) Run CI\n";
        assert_eq!(
            extract_goal_criteria_from_plan_markdown(numbered_only, 12),
            vec!["Build bridge", "Run CI"]
        );
    }

    #[test]
    fn elapsed_duration_and_loop_cadence_match_cross_client_rules() {
        assert_eq!(
            compute_goal_elapsed_secs(GoalStatus::Running, 10, 1_000, 5_000, None, 8_500),
            13
        );
        assert_eq!(
            compute_goal_elapsed_secs(GoalStatus::Paused, 42, 1_000, 5_000, None, 99_000),
            42
        );
        // Zero timestamp fallback must not produce ~56 years.
        assert_eq!(
            compute_goal_elapsed_secs(GoalStatus::Running, 0, 0, 5_000, None, 8_500),
            3
        );
        assert_eq!(
            compute_goal_elapsed_secs(GoalStatus::Running, 0, 0, 0, None, 8_500),
            0
        );
        assert_eq!(format_goal_duration_en(45), "45s");
        assert_eq!(format_goal_duration_en(185), "3m 5s");
        assert_eq!(format_goal_duration_en(3660), "1h 1m");
        assert_eq!(format_loop_cadence("@every 300s"), "5m");
        assert_eq!(format_loop_cadence("@every 7200s"), "2h");
        assert_eq!(format_loop_cadence("@every 45s"), "45s");
    }
}
