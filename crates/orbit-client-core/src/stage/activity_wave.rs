//! Unified Stage Live Activity Wave & Touched-File Path Disambiguation Kernel.
//!
//! Consolidates the live background dependency summary previously duplicated across Desktop
//! (`stage-activity-wave-model.ts`), Apple (`OrbitStageActivityWaveLogic.swift`), and HarmonyOS
//! (`StageActivityWaveLogic.ets`), plus minimal unique trailing path disambiguation for touched
//! files in Stage Overview.

use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};

use super::{SessionBackgroundTaskKind, SessionTouchedFileView};

/// Maximum character budget for `StageActivityWaveView::secondary_hint`.
pub const MAX_STAGE_ACTIVITY_HINT_CHARS: usize = 60;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StageActivityBackgroundTaskInput {
    pub id: String,
    #[serde(default = "default_bg_task_kind")]
    pub kind: SessionBackgroundTaskKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
}

fn default_bg_task_kind() -> SessionBackgroundTaskKind {
    SessionBackgroundTaskKind::Shell
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct StageActivityWaveInput {
    #[serde(default)]
    pub running_subagents_count: u32,
    #[serde(default)]
    pub awaiting_subagents_count: u32,
    #[serde(default)]
    pub running_background_tasks: Vec<StageActivityBackgroundTaskInput>,
    #[serde(default)]
    pub armed_timers_count: u32,
    #[serde(default)]
    pub has_active_goal: bool,
    #[serde(default)]
    pub is_foreground_running: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StageActivityWavePartKind {
    AwaitingSubagents,
    RunningSubagents,
    BackgroundTasks,
    Timers,
    Goal,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StageActivityWaveTone {
    Normal,
    Warning,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StageActivityWavePrimarySection {
    Subagents,
    Tasks,
    Goals,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StageActivityWavePartView {
    pub kind: StageActivityWavePartKind,
    pub count: u32,
    pub tone: StageActivityWaveTone,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StageActivityWaveView {
    pub parts: Vec<StageActivityWavePartView>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secondary_hint: Option<String>,
    pub tone: StageActivityWaveTone,
    pub primary_section: StageActivityWavePrimarySection,
    pub awaiting_subagent_count: u32,
    pub running_subagent_count: u32,
    pub background_task_count: u32,
    pub armed_timer_count: u32,
    pub has_goal: bool,
}

/// Format a single concise task hint bounded to [`MAX_STAGE_ACTIVITY_HINT_CHARS`] Unicode chars.
pub fn format_concise_task_hint(title: Option<&str>, command: Option<&str>) -> Option<String> {
    let raw = title
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| command.map(str::trim).filter(|s| !s.is_empty()))?;
    let collapsed = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        return None;
    }
    let count = collapsed.chars().count();
    if count <= MAX_STAGE_ACTIVITY_HINT_CHARS {
        return Some(collapsed);
    }
    let prefix: String = collapsed
        .chars()
        .take(MAX_STAGE_ACTIVITY_HINT_CHARS - 1)
        .collect();
    Some(format!("{}…", prefix.trim_end()))
}

fn contains_ascii_timer_word(text: &str) -> bool {
    let bytes = text.as_bytes();
    let lower = text.to_ascii_lowercase();
    let mut start = 0;
    while let Some(rel) = lower[start..].find("timer") {
        let pos = start + rel;
        let before_ok =
            pos == 0 || !(bytes[pos - 1].is_ascii_alphanumeric() || bytes[pos - 1] == b'_');
        let mut end = pos + 5;
        if end < bytes.len() && lower.as_bytes()[end] == b's' {
            end += 1;
        }
        let after_ok =
            end == bytes.len() || !(bytes[end].is_ascii_alphanumeric() || bytes[end] == b'_');
        if before_ok && after_ok {
            return true;
        }
        start = pos + 5;
    }
    false
}

/// True when a synthetic `Wakeup` background task represents timer waiting (EN/ZH/JA).
pub fn is_synthetic_timer_wakeup_task(task: &StageActivityBackgroundTaskInput) -> bool {
    if task.kind != SessionBackgroundTaskKind::Wakeup {
        return false;
    }
    let title = task.title.as_deref().map(str::trim).unwrap_or("");
    if title.is_empty() {
        return false;
    }
    title.contains("定时器") || title.contains("タイマー") || contains_ascii_timer_word(title)
}

fn parse_leading_ascii_u32(s: &str) -> Option<u32> {
    let digits: String = s.chars().take_while(|c| c.is_ascii_digit()).collect();
    if digits.is_empty() {
        return None;
    }
    digits.parse::<u32>().ok().filter(|&n| n > 0)
}

fn parse_trailing_ascii_u32(s: &str) -> Option<u32> {
    let trimmed = s.trim_end();
    let rev: String = trimmed
        .chars()
        .rev()
        .take_while(|c| c.is_ascii_digit())
        .collect();
    if rev.is_empty() {
        return None;
    }
    let digits: String = rev.chars().rev().collect();
    digits.parse::<u32>().ok().filter(|&n| n > 0)
}

fn parse_trailing_ascii_u32_word_bounded(s: &str) -> Option<u32> {
    let trimmed = s.trim_end();
    let bytes = trimmed.as_bytes();
    let mut digit_start = bytes.len();
    while digit_start > 0 && bytes[digit_start - 1].is_ascii_digit() {
        digit_start -= 1;
    }
    if digit_start == bytes.len() {
        return None;
    }
    if digit_start > 0 {
        let prev = bytes[digit_start - 1];
        if prev.is_ascii_alphanumeric() || prev == b'_' {
            return None;
        }
    }
    trimmed[digit_start..]
        .parse::<u32>()
        .ok()
        .filter(|&n| n > 0)
}

/// Extract positive timer count from synthetic wakeup titles such as `"Waiting for 3 timers"`,
/// `"等待 2 个定时器"`, or `"タイマー 4 件を待機中"`. Defaults to `1`.
pub fn parse_synthetic_timer_wakeup_count(title: Option<&str>) -> u32 {
    let text = title.map(str::trim).unwrap_or("");
    if text.is_empty() {
        return 1;
    }
    // English: `\b(\d+)\s+timers?\b` (strict ASCII word boundary before digits and after timer(s)).
    let lower = text.to_ascii_lowercase();
    let mut start = 0;
    while let Some(rel) = lower[start..].find("timer") {
        let pos = start + rel;
        let end = pos + 5;
        let next_after_timer = if lower.as_bytes().get(end) == Some(&b's') {
            end + 1
        } else {
            end
        };
        let after_ok = next_after_timer == lower.len()
            || !(lower.as_bytes()[next_after_timer].is_ascii_alphanumeric()
                || lower.as_bytes()[next_after_timer] == b'_');
        let before_ws = pos > 0 && lower.as_bytes()[pos - 1].is_ascii_whitespace();
        if before_ws
            && after_ok
            && let Some(n) = parse_trailing_ascii_u32_word_bounded(&text[..pos])
        {
            return n;
        }
        start = pos + 5;
    }
    // Chinese: scan every occurrence of `(\d+)\s*个?定时器`.
    let mut zh_start = 0;
    while let Some(rel) = text[zh_start..].find("定时器") {
        let idx = zh_start + rel;
        let before = text[..idx].trim_end();
        let before_no_ge = before.strip_suffix('个').unwrap_or(before).trim_end();
        if let Some(n) = parse_trailing_ascii_u32(before_no_ge) {
            return n;
        }
        zh_start = idx + "定时器".len();
    }
    // Japanese: scan every occurrence of `タイマー\s*(\d+)`.
    let mut ja_start = 0;
    while let Some(rel) = text[ja_start..].find("タイマー") {
        let idx = ja_start + rel;
        let after = text[idx + "タイマー".len()..].trim_start();
        if let Some(n) = parse_leading_ascii_u32(after) {
            return n;
        }
        ja_start = idx + "タイマー".len();
    }
    1
}

/// Authoritative Stage Activity Wave summarizer shared across Desktop, Apple, Android, and HarmonyOS.
///
/// - Returns `None` when idle (zero chrome).
/// - While `is_foreground_running == true`, suppresses non-blocking background rows so the stage
///   never stacks two animated status lines, while ALWAYS surfacing `awaiting_subagents` immediately.
/// - Deduplicates concrete provider `Timer` tasks by `id` and sums them with Orbit conditional timers.
pub fn summarize_stage_activity_wave(
    input: &StageActivityWaveInput,
) -> Option<StageActivityWaveView> {
    let is_fg = input.is_foreground_running;
    let awaiting_subagents = input.awaiting_subagents_count;
    let running_subagents = if is_fg {
        0
    } else {
        input.running_subagents_count
    };

    let mut seen_timer_ids: HashSet<&str> = HashSet::new();
    let mut concrete_timer_tasks: Vec<&StageActivityBackgroundTaskInput> = Vec::new();
    let mut wakeup_timer_tasks: Vec<&StageActivityBackgroundTaskInput> = Vec::new();
    let mut non_timer_bg_tasks: Vec<&StageActivityBackgroundTaskInput> = Vec::new();

    if !is_fg {
        for task in &input.running_background_tasks {
            if task.kind == SessionBackgroundTaskKind::Timer {
                if seen_timer_ids.insert(task.id.as_str()) {
                    concrete_timer_tasks.push(task);
                }
            } else if is_synthetic_timer_wakeup_task(task) {
                wakeup_timer_tasks.push(task);
            } else {
                non_timer_bg_tasks.push(task);
            }
        }
    }

    let bg_count = non_timer_bg_tasks.len() as u32;
    let conditional_timers = if is_fg { 0 } else { input.armed_timers_count };
    let provider_timer_count: u32 = if !concrete_timer_tasks.is_empty() {
        concrete_timer_tasks.len() as u32
    } else {
        wakeup_timer_tasks.iter().fold(0u32, |acc, task| {
            acc.saturating_add(parse_synthetic_timer_wakeup_count(task.title.as_deref()))
        })
    };
    let armed_timers = conditional_timers.saturating_add(provider_timer_count);
    let show_goal = !is_fg
        && input.has_active_goal
        && running_subagents == 0
        && awaiting_subagents == 0
        && bg_count == 0
        && armed_timers == 0;

    let mut parts = Vec::new();
    if awaiting_subagents > 0 {
        parts.push(StageActivityWavePartView {
            kind: StageActivityWavePartKind::AwaitingSubagents,
            count: awaiting_subagents,
            tone: StageActivityWaveTone::Warning,
        });
    }
    if running_subagents > 0 {
        parts.push(StageActivityWavePartView {
            kind: StageActivityWavePartKind::RunningSubagents,
            count: running_subagents,
            tone: StageActivityWaveTone::Normal,
        });
    }
    if bg_count > 0 {
        parts.push(StageActivityWavePartView {
            kind: StageActivityWavePartKind::BackgroundTasks,
            count: bg_count,
            tone: StageActivityWaveTone::Normal,
        });
    }
    if armed_timers > 0 {
        parts.push(StageActivityWavePartView {
            kind: StageActivityWavePartKind::Timers,
            count: armed_timers,
            tone: StageActivityWaveTone::Normal,
        });
    }
    if show_goal {
        parts.push(StageActivityWavePartView {
            kind: StageActivityWavePartKind::Goal,
            count: 1,
            tone: StageActivityWaveTone::Normal,
        });
    }

    if parts.is_empty() {
        return None;
    }

    let secondary_hint = if bg_count == 1
        && running_subagents == 0
        && awaiting_subagents == 0
        && armed_timers == 0
    {
        non_timer_bg_tasks
            .first()
            .and_then(|t| format_concise_task_hint(t.title.as_deref(), t.command.as_deref()))
    } else if bg_count == 0
        && running_subagents == 0
        && awaiting_subagents == 0
        && armed_timers == 1
        && concrete_timer_tasks.len() == 1
    {
        concrete_timer_tasks
            .first()
            .and_then(|t| format_concise_task_hint(t.title.as_deref(), t.command.as_deref()))
    } else {
        None
    };

    let primary_section = if awaiting_subagents > 0 || running_subagents > 0 {
        StageActivityWavePrimarySection::Subagents
    } else if bg_count > 0 {
        StageActivityWavePrimarySection::Tasks
    } else if conditional_timers > 0 {
        StageActivityWavePrimarySection::Goals
    } else if !concrete_timer_tasks.is_empty() || !wakeup_timer_tasks.is_empty() {
        StageActivityWavePrimarySection::Tasks
    } else {
        StageActivityWavePrimarySection::Goals
    };

    let tone = if awaiting_subagents > 0 {
        StageActivityWaveTone::Warning
    } else {
        StageActivityWaveTone::Normal
    };

    Some(StageActivityWaveView {
        parts,
        secondary_hint,
        tone,
        primary_section,
        awaiting_subagent_count: awaiting_subagents,
        running_subagent_count: running_subagents,
        background_task_count: bg_count,
        armed_timer_count: armed_timers,
        has_goal: show_goal,
    })
}

/// Compute minimal unique trailing path labels for a list of file paths (e.g. `["src/a/mod.rs",
/// "src/b/mod.rs", "src/lib.rs"]` -> `["a/mod.rs", "b/mod.rs", "lib.rs"]`).
///
/// Preserves exact input order and handles both Unix (`/`) and Windows (`\`) path separators.
pub fn disambiguate_file_paths(paths: &[String]) -> Vec<String> {
    if paths.is_empty() {
        return Vec::new();
    }
    let split_paths: Vec<Vec<String>> = paths
        .iter()
        .map(|raw| {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                return Vec::new();
            }
            trimmed
                .replace('\\', "/")
                .split('/')
                .filter(|seg| !seg.is_empty())
                .map(ToString::to_string)
                .collect()
        })
        .collect();

    let mut depth: Vec<usize> = vec![1; paths.len()];
    let mut labels: Vec<String> = vec![String::new(); paths.len()];

    let render = |segs: &[String], d: usize| -> String {
        if segs.is_empty() {
            return String::new();
        }
        let take = d.min(segs.len());
        segs[segs.len() - take..].join("/")
    };

    loop {
        let mut counts: HashMap<String, Vec<usize>> = HashMap::new();
        for (idx, segs) in split_paths.iter().enumerate() {
            let lbl = render(segs, depth[idx]);
            counts.entry(lbl.clone()).or_default().push(idx);
            labels[idx] = lbl;
        }
        let mut grew = false;
        for indices in counts.values() {
            if indices.len() <= 1 {
                continue;
            }
            for &idx in indices {
                if depth[idx] < split_paths[idx].len() {
                    depth[idx] += 1;
                    grew = true;
                }
            }
        }
        if !grew {
            break;
        }
    }

    labels
}

/// Populate `short_label` on every [`SessionTouchedFileView`] with minimal disambiguated paths.
pub fn disambiguate_touched_file_labels(files: &mut [SessionTouchedFileView]) {
    if files.is_empty() {
        return;
    }
    let sources: Vec<String> = files
        .iter()
        .map(|f| {
            if !f.display_path.trim().is_empty() {
                f.display_path.clone()
            } else {
                f.path.clone()
            }
        })
        .collect();
    let labels = disambiguate_file_paths(&sources);
    for (file, label) in files.iter_mut().zip(labels) {
        file.short_label = label;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn activity_wave_suppresses_non_blocking_during_foreground_but_keeps_awaiting_subagents() {
        let idle = summarize_stage_activity_wave(&StageActivityWaveInput::default());
        assert!(idle.is_none());

        let fg_only = summarize_stage_activity_wave(&StageActivityWaveInput {
            running_subagents_count: 2,
            awaiting_subagents_count: 0,
            running_background_tasks: vec![StageActivityBackgroundTaskInput {
                id: "bg_1".into(),
                kind: SessionBackgroundTaskKind::Shell,
                title: Some("cargo test".into()),
                command: None,
            }],
            armed_timers_count: 1,
            has_active_goal: true,
            is_foreground_running: true,
        });
        assert!(fg_only.is_none());

        let fg_with_awaiting = summarize_stage_activity_wave(&StageActivityWaveInput {
            running_subagents_count: 2,
            awaiting_subagents_count: 1,
            armed_timers_count: 2,
            is_foreground_running: true,
            ..Default::default()
        })
        .expect("awaiting subagent must surface during foreground turn");
        assert_eq!(fg_with_awaiting.tone, StageActivityWaveTone::Warning);
        assert_eq!(
            fg_with_awaiting.primary_section,
            StageActivityWavePrimarySection::Subagents
        );
        assert_eq!(fg_with_awaiting.parts.len(), 1);
        assert_eq!(
            fg_with_awaiting.parts[0].kind,
            StageActivityWavePartKind::AwaitingSubagents
        );
    }

    #[test]
    fn activity_wave_dedupes_concrete_timers_sums_conditional_and_parses_i18n_wakeups() {
        let wave = summarize_stage_activity_wave(&StageActivityWaveInput {
            running_background_tasks: vec![
                StageActivityBackgroundTaskInput {
                    id: "t1".into(),
                    kind: SessionBackgroundTaskKind::Timer,
                    title: Some("Check CI".into()),
                    command: None,
                },
                StageActivityBackgroundTaskInput {
                    id: "t1".into(),
                    kind: SessionBackgroundTaskKind::Timer,
                    title: Some("Check CI duplicate".into()),
                    command: None,
                },
            ],
            armed_timers_count: 2,
            ..Default::default()
        })
        .expect("timers should produce wave");
        assert_eq!(wave.armed_timer_count, 3);
        assert_eq!(wave.primary_section, StageActivityWavePrimarySection::Goals);
        assert!(wave.secondary_hint.is_none());

        assert_eq!(
            parse_synthetic_timer_wakeup_count(Some("Waiting for 3 timers")),
            3
        );
        assert_eq!(
            parse_synthetic_timer_wakeup_count(Some("等待 2 个定时器")),
            2
        );
        assert_eq!(parse_synthetic_timer_wakeup_count(Some("v2 timers")), 1);
        assert_eq!(parse_synthetic_timer_wakeup_count(Some("job3 timer")), 1);
        assert_eq!(
            parse_synthetic_timer_wakeup_count(Some("定时器: 等待 2 个定时器")),
            2
        );
        assert_eq!(
            parse_synthetic_timer_wakeup_count(Some("タイマー待機: タイマー 3 件")),
            3
        );
        assert_eq!(
            parse_synthetic_timer_wakeup_count(Some("タイマー 4 件を待機中")),
            4
        );
        assert_eq!(
            parse_synthetic_timer_wakeup_count(Some("Waiting for timer")),
            1
        );

        let sole_timer = summarize_stage_activity_wave(&StageActivityWaveInput {
            running_background_tasks: vec![StageActivityBackgroundTaskInput {
                id: "t1".into(),
                kind: SessionBackgroundTaskKind::Timer,
                title: Some("  Monitor   release build  ".into()),
                command: None,
            }],
            ..Default::default()
        })
        .expect("sole concrete timer");
        assert_eq!(
            sole_timer.secondary_hint.as_deref(),
            Some("Monitor release build")
        );
        assert_eq!(
            sole_timer.primary_section,
            StageActivityWavePrimarySection::Tasks
        );
    }

    #[test]
    fn disambiguate_file_paths_expands_only_colliding_basenames() {
        let paths = vec![
            "crates/a/src/mod.rs".to_string(),
            "crates/b/src/mod.rs".to_string(),
            "crates/a/src/lib.rs".to_string(),
            r"apps\win\src\index.ts".to_string(),
        ];
        assert_eq!(
            disambiguate_file_paths(&paths),
            vec!["a/src/mod.rs", "b/src/mod.rs", "lib.rs", "index.ts"]
        );
    }
}
