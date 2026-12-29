//! Incremental `transcript_full.jsonl` monitor, post-turn wakeup & replay deduplication
//! (`PostWakeupAcpReplayFilter`), background-task lifecycle tracker, and unified tool registry.

use std::borrow::Cow;
use std::collections::{HashMap, HashSet, VecDeque};
use std::ffi::{OsStr, OsString};
use std::io::{BufRead, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime};

use chrono::{DateTime, Utc};
use orbit_protocol::{BackgroundTaskInfo, ToolCallDetail, ToolCallStatus};
use rusqlite::{Connection, OpenFlags};
use serde::Deserialize;
use serde_json::Value;
use tokio::sync::mpsc;

use super::probes::{resolve_agy_data_dir, truncate_preview};
use super::subagents::{
    extract_system_message_content, extract_uuids_from_text, is_manage_subagents_tool_name,
    is_send_message_tool_name,
};
use crate::driver::{DriverEvent, StepCacheTracker};

pub(super) enum ReplayBufferMatch {
    MatchedAll,
    PendingPrefix,
    Mismatch,
}

pub(super) enum ReplayChunkOutcome {
    EmitNormal,
    Suppress,
    FlushAndExit {
        flushed_other: Option<(Option<String>, String)>,
        flushed_same: (Option<String>, String),
        emit_incoming: bool,
    },
}

#[derive(Default)]
pub(super) struct PostWakeupAcpReplayFilter {
    pub(super) active: bool,
    pub(super) had_wakeup_activity: bool,
    pub(super) wakeup_thoughts_by_id: HashMap<String, String>,
    pub(super) wakeup_thoughts: VecDeque<String>,
    pub(super) wakeup_messages: VecDeque<String>,
    pub(super) pending_msg_id: Option<String>,
    pub(super) pending_msg_raw: String,
    pub(super) pending_thought_id: Option<String>,
    pub(super) pending_thought_raw: String,
}

impl PostWakeupAcpReplayFilter {
    pub(super) fn is_active(&self) -> bool {
        self.active
    }

    pub(super) fn mark_wakeup_activity(&mut self) {
        self.had_wakeup_activity = true;
    }

    pub(super) fn record_wakeup_thinking(&mut self, id: &str, text: &str) {
        self.had_wakeup_activity = true;
        let norm = normalize_replay_text(text);
        if norm.is_empty() || norm == "Thinking…" {
            return;
        }
        if self.wakeup_thoughts_by_id.len() >= 64 && !self.wakeup_thoughts_by_id.contains_key(id) {
            return;
        }
        self.wakeup_thoughts_by_id.insert(id.to_string(), norm);
    }

    pub(super) fn record_wakeup_message(&mut self, text: &str) {
        self.had_wakeup_activity = true;
        let norm = normalize_replay_text(text);
        if norm.is_empty() {
            return;
        }
        if self.wakeup_messages.len() < 64
            && !self
                .wakeup_messages
                .back()
                .is_some_and(|last| last == &norm)
        {
            self.wakeup_messages.push_back(norm);
        }
    }

    pub(super) fn begin_foreground_turn(&mut self) {
        self.pending_msg_id = None;
        self.pending_msg_raw.clear();
        self.pending_thought_id = None;
        self.pending_thought_raw.clear();
        let mut thoughts: Vec<(String, String)> = self.wakeup_thoughts_by_id.drain().collect();
        thoughts.sort_by(|a, b| a.0.cmp(&b.0));
        for (_, norm) in thoughts {
            if self.wakeup_thoughts.len() < 64
                && !self
                    .wakeup_thoughts
                    .iter()
                    .any(|existing| existing == &norm)
            {
                self.wakeup_thoughts.push_back(norm);
            }
        }
        self.active = self.had_wakeup_activity
            || !self.wakeup_messages.is_empty()
            || !self.wakeup_thoughts.is_empty();
        self.had_wakeup_activity = false;
    }

    pub(super) fn clear_all(&mut self) {
        self.deactivate();
        self.pending_msg_id = None;
        self.pending_msg_raw.clear();
        self.pending_thought_id = None;
        self.pending_thought_raw.clear();
    }

    pub(super) fn deactivate(&mut self) {
        self.active = false;
        self.had_wakeup_activity = false;
        self.wakeup_thoughts_by_id.clear();
        self.wakeup_thoughts.clear();
        self.wakeup_messages.clear();
    }

    pub(super) fn take_pending_thought(&mut self) -> Option<(Option<String>, String)> {
        if self.pending_thought_raw.is_empty() {
            self.pending_thought_id = None;
            None
        } else {
            Some((
                self.pending_thought_id.take(),
                std::mem::take(&mut self.pending_thought_raw),
            ))
        }
    }

    pub(super) fn take_pending_message(&mut self) -> Option<(Option<String>, String)> {
        if self.pending_msg_raw.is_empty() {
            self.pending_msg_id = None;
            None
        } else {
            Some((
                self.pending_msg_id.take(),
                std::mem::take(&mut self.pending_msg_raw),
            ))
        }
    }

    pub(super) fn handle_message_chunk(
        &mut self,
        explicit_id: Option<&str>,
        cleaned_text: &str,
    ) -> ReplayChunkOutcome {
        let outcome = evaluate_replay_chunk(
            &mut self.active,
            &mut self.pending_msg_id,
            &mut self.pending_msg_raw,
            &mut self.wakeup_messages,
            &mut self.pending_thought_id,
            &mut self.pending_thought_raw,
            explicit_id,
            cleaned_text,
        );
        if matches!(outcome, ReplayChunkOutcome::FlushAndExit { .. }) {
            self.deactivate();
        }
        outcome
    }

    pub(super) fn handle_thought_chunk(
        &mut self,
        explicit_id: Option<&str>,
        chunk: &str,
    ) -> ReplayChunkOutcome {
        let outcome = evaluate_replay_chunk(
            &mut self.active,
            &mut self.pending_thought_id,
            &mut self.pending_thought_raw,
            &mut self.wakeup_thoughts,
            &mut self.pending_msg_id,
            &mut self.pending_msg_raw,
            explicit_id,
            chunk,
        );
        if matches!(outcome, ReplayChunkOutcome::FlushAndExit { .. }) {
            self.deactivate();
        }
        outcome
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) fn evaluate_replay_chunk(
    active: &mut bool,
    pending_id: &mut Option<String>,
    pending_raw: &mut String,
    targets: &mut VecDeque<String>,
    other_pending_id: &mut Option<String>,
    other_pending_raw: &mut String,
    explicit_id: Option<&str>,
    incoming_text: &str,
) -> ReplayChunkOutcome {
    if !*active {
        return ReplayChunkOutcome::EmitNormal;
    }
    let explicit_owned = explicit_id.map(ToOwned::to_owned);
    if !pending_raw.is_empty() && *pending_id != explicit_owned {
        *active = false;
        let flushed_other = if other_pending_raw.is_empty() {
            *other_pending_id = None;
            None
        } else {
            Some((other_pending_id.take(), std::mem::take(other_pending_raw)))
        };
        let flushed_same = (pending_id.take(), std::mem::take(pending_raw));
        return ReplayChunkOutcome::FlushAndExit {
            flushed_other,
            flushed_same,
            emit_incoming: true,
        };
    }
    if pending_raw.is_empty() {
        *pending_id = explicit_owned;
    }
    pending_raw.push_str(incoming_text);
    match try_consume_replay_buffer(pending_raw, targets) {
        ReplayBufferMatch::MatchedAll => {
            *pending_id = None;
            ReplayChunkOutcome::Suppress
        }
        ReplayBufferMatch::PendingPrefix => ReplayChunkOutcome::Suppress,
        ReplayBufferMatch::Mismatch => {
            *active = false;
            let flushed_other = if other_pending_raw.is_empty() {
                *other_pending_id = None;
                None
            } else {
                Some((other_pending_id.take(), std::mem::take(other_pending_raw)))
            };
            let flushed_same = (pending_id.take(), std::mem::take(pending_raw));
            ReplayChunkOutcome::FlushAndExit {
                flushed_other,
                flushed_same,
                emit_incoming: false,
            }
        }
    }
}

pub(super) fn normalize_replay_text(raw: &str) -> String {
    raw.split_whitespace().collect::<Vec<_>>().join(" ")
}

pub(super) fn strip_normalized_prefix(raw: &str, target_norm: &str) -> Option<usize> {
    let mut target_words = target_norm.split_whitespace();
    let mut expected = target_words.next()?;
    let mut raw_bytes = raw.char_indices().peekable();
    loop {
        while let Some(&(_, ch)) = raw_bytes.peek() {
            if ch.is_whitespace() {
                raw_bytes.next();
            } else {
                break;
            }
        }
        let &(tok_start, _) = raw_bytes.peek()?;
        let mut tok_end = raw.len();
        for (idx, ch) in raw_bytes.by_ref() {
            if ch.is_whitespace() {
                tok_end = idx;
                break;
            }
        }
        if &raw[tok_start..tok_end] != expected {
            return None;
        }
        if let Some(next_expected) = target_words.next() {
            expected = next_expected;
        } else {
            let rem = &raw[tok_end..];
            if rem.is_empty() || rem.chars().next().is_some_and(char::is_whitespace) {
                return Some(tok_end);
            }
            return None;
        }
    }
}

pub(super) fn try_consume_replay_buffer(
    pending_raw: &mut String,
    targets: &mut VecDeque<String>,
) -> ReplayBufferMatch {
    while !pending_raw.is_empty() {
        let norm = normalize_replay_text(pending_raw);
        if norm.is_empty() {
            return ReplayBufferMatch::PendingPrefix;
        }
        if let Some(idx) = targets.iter().position(|t| t == &norm) {
            let _ = targets.remove(idx);
            pending_raw.clear();
            return ReplayBufferMatch::MatchedAll;
        }
        let mut stripped_idx: Option<(usize, usize)> = None;
        for (idx, t) in targets.iter().enumerate() {
            if norm.starts_with(t.as_str())
                && let Some(cut) = strip_normalized_prefix(pending_raw, t)
            {
                stripped_idx = Some((idx, cut));
                break;
            }
        }
        if let Some((idx, cut)) = stripped_idx {
            let _ = targets.remove(idx);
            *pending_raw = pending_raw[cut..].trim_start().to_string();
            continue;
        }
        if targets.iter().any(|t| t.starts_with(norm.as_str())) {
            return ReplayBufferMatch::PendingPrefix;
        }
        return ReplayBufferMatch::Mismatch;
    }
    ReplayBufferMatch::MatchedAll
}

// --- Post-turn `transcript_full.jsonl` incremental reader, unified tool reconciliation & self-healing ---

#[derive(Debug)]
pub(super) enum WakeupStep {
    Started {
        source: String,
    },
    UserMessage {
        id: String,
        text: String,
    },
    Thinking {
        id: String,
        text: String,
    },
    Message {
        id: String,
        text: String,
    },
    Tool {
        call_id: String,
        status: ToolCallStatus,
        detail: ToolCallDetail,
    },
    BackgroundTaskStarted {
        task_id: String,
        call_id: Option<String>,
        description: Option<String>,
        log_path: Option<String>,
        expires_at: Option<DateTime<Utc>>,
        command: Option<String>,
    },
    BackgroundTaskCompleted {
        task_id: String,
        canceled: bool,
    },
    SubagentSpawned {
        subagent_id: String,
        role: String,
        prompt_preview: String,
    },
    SubagentMessaged {
        subagent_id: String,
    },
    SubagentsCanceled {
        ids: Option<Vec<String>>,
    },
    Notice {
        level: String,
        message: String,
        dedupe_key: Option<String>,
    },
    Failed {
        message: String,
    },
    Settled,
}

pub(super) const WAKEUP_ERROR_STALL_TIMEOUT: Duration = Duration::from_secs(90);
pub(super) const WAKEUP_ERROR_EXHAUSTED_TIMEOUT: Duration = Duration::from_secs(15);
pub(super) const WAKEUP_ERROR_EXHAUSTED_COUNT: u32 = 8;
pub(super) const WAKEUP_IDLE_SETTLE_GRACE: Duration = Duration::from_secs(3);
pub(super) const FOREGROUND_BG_WAIT_SETTLE_GRACE: Duration = Duration::from_millis(1500);
pub(super) const FOREGROUND_BG_WAIT_STALE_OPEN_TOOL_GRACE: Duration = Duration::from_secs(8);
pub(super) const FOREGROUND_BG_WAIT_NO_PROSE_GRACE: Duration = Duration::from_secs(20);
pub(super) const SELF_HEAL_GRACE_PERIOD: Duration = Duration::from_secs(4);
pub(super) const MAX_CONSECUTIVE_SELF_HEALS: u32 = 3;
pub(super) const MAX_CONCURRENT_BUSY_RETRIES: u32 = 2;

pub(super) const IN_PROGRESS_HEARTBEAT_INTERVAL: Duration = Duration::from_secs(10);
pub(super) const ACTIVE_WATCH_SAFETY_NET: Duration = Duration::from_secs(2);
pub(super) const UNHEALTHY_WATCH_FALLBACK: Duration = Duration::from_millis(500);
pub(super) const UNHEALTHY_IDLE_FALLBACK: Duration = Duration::from_secs(2);
pub(super) const UNBOUND_BG_SYNTH_GRACE: Duration = Duration::from_millis(400);
pub(super) const ONE_SHOT_TIMER_EXPIRY_GRACE_SECS: i64 = 90;
pub(super) const STALE_NON_TIMER_BG_TASK_MAX_AGE_SECS: i64 = 24 * 60 * 60;
pub(super) const STALE_NON_TIMER_BG_LOG_RECENT_SECS: i64 = 60 * 60;

pub(super) fn is_one_shot_timer_expired(
    expires_at: Option<DateTime<Utc>>,
    now: DateTime<Utc>,
) -> bool {
    expires_at
        .is_some_and(|exp| now > exp + chrono::Duration::seconds(ONE_SHOT_TIMER_EXPIRY_GRACE_SECS))
}

/// Returns `true` when a non-timer, non-recurring background command (e.g., an abandoned shell job
/// or long-lived dev server recorded without an expiry) is older than 24 hours and its log file
/// either no longer exists or has had no writes in the last hour.
pub(super) fn is_stale_non_timer_bg_task(
    expires_at: Option<DateTime<Utc>>,
    created_at: Option<DateTime<Utc>>,
    is_recurring: bool,
    description: Option<&str>,
    log_path: Option<&str>,
    now: DateTime<Utc>,
) -> bool {
    if expires_at.is_some()
        || is_recurring
        || is_timer_bg_description(description)
        || is_recurring_bg_task_description(description)
    {
        return false;
    }
    let Some(started_at) = created_at else {
        return false;
    };
    if now <= started_at + chrono::Duration::seconds(STALE_NON_TIMER_BG_TASK_MAX_AGE_SECS) {
        return false;
    }
    if let Some(path) = log_path.map(str::trim).filter(|s| !s.is_empty())
        && let Ok(meta) = std::fs::metadata(path)
        && let Ok(modified) = meta.modified()
    {
        let modified_utc: DateTime<Utc> = modified.into();
        if now <= modified_utc + chrono::Duration::seconds(STALE_NON_TIMER_BG_LOG_RECENT_SECS) {
            return false;
        }
    }
    true
}

pub(super) fn is_timer_bg_description(desc: Option<&str>) -> bool {
    let Some(raw) = desc else {
        return false;
    };
    let lower = raw.to_ascii_lowercase();
    lower.contains("timer")
        || lower.contains("schedule")
        || lower.contains("cron")
        || lower.contains("alarm")
        || lower.contains("wakeup")
}

#[derive(Debug, Clone)]
pub(super) struct BgTaskInfo {
    pub(super) task_id: String,
    pub(super) call_id: Option<String>,
    pub(super) log_path: Option<String>,
    pub(super) meta: Option<BackgroundTaskInfo>,
    pub(super) expires_at: Option<DateTime<Utc>>,
    pub(super) is_timer: bool,
    pub(super) blocks_bg_wait: bool,
}

#[derive(Debug, Clone)]
pub(super) enum BgTaskDelta {
    Started {
        task_id: String,
        call_id: Option<String>,
        description: Option<String>,
        log_path: Option<String>,
        expires_at: Option<DateTime<Utc>>,
        created_at: Option<DateTime<Utc>>,
        is_recurring: bool,
        command: Option<String>,
        schedule_spec: Option<NormalizedScheduleSpec>,
    },
    Completed {
        task_id: String,
        canceled: bool,
    },
    SubagentSpawned {
        subagent_id: String,
        role: String,
        prompt_preview: String,
    },
    SubagentMessaged {
        subagent_id: String,
    },
    SubagentsCanceled {
        ids: Option<Vec<String>>,
    },
    WakeupActivity,
    Compacting {
        step_idx: u64,
    },
    Compacted {
        manual: bool,
    },
}

#[derive(Debug, Clone)]
pub(super) struct PendingUnboundBgTask {
    pub(super) task_id: String,
    pub(super) description: Option<String>,
    pub(super) command: Option<String>,
    pub(super) schedule_spec: Option<NormalizedScheduleSpec>,
    pub(super) log_path: Option<String>,
    pub(super) bg_info: BackgroundTaskInfo,
    pub(super) expires_at: Option<DateTime<Utc>>,
    pub(super) seen_at: Instant,
}

#[derive(Debug, Default)]
pub(super) struct BackgroundTaskTracker {
    pub(super) tasks: HashMap<String, BgTaskInfo>,
    pub(super) finished_tasks: HashSet<String>,
    pub(super) pending_unbound: Vec<PendingUnboundBgTask>,
}

impl BackgroundTaskTracker {
    pub(super) fn record_started(
        &mut self,
        task_id: String,
        call_id: Option<String>,
        log_path: Option<String>,
        meta: Option<BackgroundTaskInfo>,
    ) {
        self.record_started_with_expiry(task_id, call_id, log_path, meta, None);
    }

    pub(super) fn record_started_with_expiry(
        &mut self,
        task_id: String,
        call_id: Option<String>,
        log_path: Option<String>,
        meta: Option<BackgroundTaskInfo>,
        expires_at: Option<DateTime<Utc>>,
    ) {
        self.record_started_with_options(task_id, call_id, log_path, meta, expires_at, true);
    }

    pub(super) fn record_started_with_options(
        &mut self,
        task_id: String,
        call_id: Option<String>,
        log_path: Option<String>,
        meta: Option<BackgroundTaskInfo>,
        expires_at: Option<DateTime<Utc>>,
        blocks_bg_wait: bool,
    ) {
        if self.finished_tasks.contains(&task_id) {
            return;
        }
        let meta_is_timer = expires_at.is_some()
            || meta
                .as_ref()
                .and_then(|m| m.label.as_deref())
                .is_some_and(|l| is_timer_bg_description(Some(l)));
        let entry = self
            .tasks
            .entry(task_id.clone())
            .or_insert_with(|| BgTaskInfo {
                task_id: task_id.clone(),
                call_id: None,
                log_path: None,
                meta: None,
                expires_at: None,
                is_timer: false,
                blocks_bg_wait,
            });
        if blocks_bg_wait {
            entry.blocks_bg_wait = true;
        }
        if meta_is_timer {
            entry.is_timer = true;
        }
        if call_id.is_some() {
            entry.call_id = call_id;
            self.pending_unbound.retain(|p| p.task_id != task_id);
        }
        if log_path.is_some() {
            entry.log_path = log_path;
        }
        if meta.is_some() {
            entry.meta = meta;
        }
        if expires_at.is_some() {
            entry.expires_at = expires_at;
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn defer_unbound_bg_task(
        &mut self,
        task_id: String,
        description: Option<String>,
        command: Option<String>,
        schedule_spec: Option<NormalizedScheduleSpec>,
        log_path: Option<String>,
        bg_info: BackgroundTaskInfo,
        expires_at: Option<DateTime<Utc>>,
        now: Instant,
    ) {
        if self.finished_tasks.contains(&task_id) {
            return;
        }
        self.record_started_with_expiry(
            task_id.clone(),
            None,
            log_path.clone(),
            Some(bg_info.clone()),
            expires_at,
        );
        if self
            .tasks
            .get(&task_id)
            .and_then(|t| t.call_id.as_deref())
            .is_some()
        {
            return;
        }
        if let Some(existing) = self
            .pending_unbound
            .iter_mut()
            .find(|p| p.task_id == task_id)
        {
            if description.is_some() {
                existing.description = description;
            }
            if command.is_some() {
                existing.command = command;
            }
            if schedule_spec.is_some() {
                existing.schedule_spec = schedule_spec;
            }
            if log_path.is_some() {
                existing.log_path = log_path;
            }
            existing.bg_info = merge_bg_task_info(Some(&existing.bg_info), bg_info);
            if expires_at.is_some() {
                existing.expires_at = expires_at;
            }
            return;
        }
        self.pending_unbound.push(PendingUnboundBgTask {
            task_id,
            description,
            command,
            schedule_spec,
            log_path,
            bg_info,
            expires_at,
            seen_at: now,
        });
    }

    pub(super) fn bind_unbound_task(
        &mut self,
        task_id: &str,
        call_id: String,
        meta: Option<BackgroundTaskInfo>,
    ) {
        self.pending_unbound.retain(|p| p.task_id != task_id);
        if let Some(entry) = self.tasks.get_mut(task_id) {
            entry.call_id = Some(call_id);
            if let Some(m) = meta {
                entry.meta = Some(m);
            }
        }
    }

    pub(super) fn next_unbound_synth_instant(&self) -> Option<Instant> {
        self.pending_unbound
            .iter()
            .map(|p| p.seen_at + UNBOUND_BG_SYNTH_GRACE)
            .min()
    }

    pub(super) fn take_due_unbound_bg_tasks(
        &mut self,
        now: Instant,
        force_all: bool,
    ) -> Vec<PendingUnboundBgTask> {
        if self.pending_unbound.is_empty() {
            return Vec::new();
        }
        let mut due = Vec::new();
        let mut remaining = Vec::new();
        for p in std::mem::take(&mut self.pending_unbound) {
            let already_bound = self
                .tasks
                .get(&p.task_id)
                .and_then(|t| t.call_id.as_deref())
                .is_some();
            if self.finished_tasks.contains(&p.task_id) || already_bound {
                continue;
            }
            if force_all || now.saturating_duration_since(p.seen_at) >= UNBOUND_BG_SYNTH_GRACE {
                due.push(p);
            } else {
                remaining.push(p);
            }
        }
        self.pending_unbound = remaining;
        due
    }

    pub(super) fn is_unbound_timer_or_schedule(p: &PendingUnboundBgTask) -> bool {
        is_schedule_bg_task_description(p.description.as_deref())
            || (p.command.is_none()
                && (p.expires_at.is_some() || is_timer_bg_description(p.description.as_deref())))
    }

    pub(super) fn find_matching_unbound_bg_task(
        &self,
        incoming_detail: &ToolCallDetail,
        incoming_status: ToolCallStatus,
        acp_indicates_completion: bool,
    ) -> Option<(String, BackgroundTaskInfo)> {
        if self.pending_unbound.is_empty() {
            return None;
        }
        if incoming_status != ToolCallStatus::Running
            && (WakeupToolRegistry::shell_detail_is_finished(incoming_detail)
                || acp_indicates_completion)
        {
            return None;
        }
        let incoming_sig = normalize_tool_signature(incoming_detail);
        if incoming_sig.kind == "generic" && incoming_sig.target == "schedule" {
            if let Some(found) = self.pending_unbound.iter().find(|p| {
                Self::is_unbound_timer_or_schedule(p)
                    && schedule_spec_matches_detail(
                        p.schedule_spec.as_ref(),
                        p.description.as_deref(),
                        incoming_detail,
                    )
            }) {
                return Some((found.task_id.clone(), found.bg_info.clone()));
            }
            if detail_is_argless_schedule(incoming_detail) {
                return self
                    .pending_unbound
                    .iter()
                    .find(|p| Self::is_unbound_timer_or_schedule(p))
                    .map(|p| (p.task_id.clone(), p.bg_info.clone()));
            }
            return None;
        }
        if incoming_sig.kind == "shell" {
            if let Some(found) = self.pending_unbound.iter().find(|p| {
                !Self::is_unbound_timer_or_schedule(p)
                    && p.command.as_deref().map(str::trim).is_some_and(|cmd| {
                        !cmd.is_empty()
                            && signatures_match(
                                &incoming_sig,
                                &ToolSignature {
                                    kind: "shell",
                                    target: cmd.split_whitespace().collect::<Vec<_>>().join(" "),
                                },
                            )
                    })
            }) {
                return Some((found.task_id.clone(), found.bg_info.clone()));
            }
            return self
                .pending_unbound
                .iter()
                .find(|p| {
                    if Self::is_unbound_timer_or_schedule(p) || p.command.is_some() {
                        return false;
                    }
                    let Some(desc) = p
                        .description
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    else {
                        return false;
                    };
                    let norm_desc = desc.split_whitespace().collect::<Vec<_>>().join(" ");
                    if incoming_status != ToolCallStatus::Running
                        && WakeupToolRegistry::is_ambiguous_shell_prefix(&norm_desc)
                    {
                        return false;
                    }
                    let desc_sig = ToolSignature {
                        kind: "shell",
                        target: norm_desc.clone(),
                    };
                    signatures_match(&incoming_sig, &desc_sig)
                        || (!incoming_sig.target.is_empty()
                            && (norm_desc.contains(&incoming_sig.target)
                                || incoming_sig.target.contains(&norm_desc)))
                })
                .map(|p| (p.task_id.clone(), p.bg_info.clone()));
        }
        None
    }

    pub(super) fn reap_expired_timers(&mut self, now: DateTime<Utc>) -> Vec<BgTaskInfo> {
        let expired_ids: Vec<String> = self
            .tasks
            .iter()
            .filter(|(_, info)| is_one_shot_timer_expired(info.expires_at, now))
            .map(|(k, _)| k.clone())
            .collect();
        let mut out = Vec::with_capacity(expired_ids.len());
        for tid in expired_ids {
            self.finished_tasks.insert(tid.clone());
            self.pending_unbound.retain(|p| p.task_id != tid);
            if let Some(info) = self.tasks.remove(&tid) {
                out.push(info);
            }
        }
        out
    }

    pub(super) fn next_timer_expiry_instant(
        &self,
        now_utc: DateTime<Utc>,
        now_inst: Instant,
    ) -> Option<Instant> {
        let mut earliest: Option<Instant> = None;
        for info in self.tasks.values() {
            let Some(exp) = info.expires_at else {
                continue;
            };
            // Add +10ms so `is_one_shot_timer_expired`'s strict `>` comparison is guaranteed true
            // on the first wakeup.
            let reap_utc = exp
                + chrono::Duration::seconds(ONE_SHOT_TIMER_EXPIRY_GRACE_SECS)
                + chrono::Duration::milliseconds(10);
            let wait = (reap_utc - now_utc).to_std().unwrap_or(Duration::ZERO);
            let target = now_inst + wait;
            earliest = Some(match earliest {
                Some(prev) => prev.min(target),
                None => target,
            });
        }
        earliest
    }

    pub(super) fn mark_finished(&mut self, task_id: String) {
        self.pending_unbound.retain(|p| p.task_id != task_id);
        self.tasks.remove(&task_id);
        self.finished_tasks.insert(task_id);
    }

    pub(super) fn is_finished(&self, task_id: &str) -> bool {
        self.finished_tasks.contains(task_id)
    }

    pub(super) fn call_id_for(&self, task_id: &str) -> Option<&str> {
        self.tasks.get(task_id).and_then(|t| t.call_id.as_deref())
    }

    pub(super) fn remove(&mut self, task_id: &str) -> Option<BgTaskInfo> {
        self.pending_unbound.retain(|p| p.task_id != task_id);
        self.finished_tasks.insert(task_id.to_string());
        self.tasks.remove(task_id)
    }

    pub(super) fn remove_by_call_id(&mut self, call_id: &str) -> Option<BgTaskInfo> {
        let key = self
            .tasks
            .iter()
            .find(|(_, info)| info.call_id.as_deref() == Some(call_id))
            .map(|(k, _)| k.clone())?;
        self.pending_unbound.retain(|p| p.task_id != key);
        self.finished_tasks.insert(key.clone());
        self.tasks.remove(&key)
    }

    #[cfg(test)]
    pub(super) fn is_empty(&self) -> bool {
        self.tasks.is_empty()
    }

    pub(super) fn drain_and_finish_call_ids(&mut self) -> Vec<String> {
        self.pending_unbound.clear();
        let mut call_ids = Vec::new();
        for (task_id, info) in self.tasks.drain() {
            self.finished_tasks.insert(task_id);
            if let Some(cid) = info.call_id {
                call_ids.push(cid);
            }
        }
        call_ids
    }

    pub(super) fn active_call_ids(&self) -> HashSet<String> {
        self.tasks
            .values()
            .filter_map(|t| t.call_id.clone())
            .collect()
    }

    pub(super) fn has_active_call_id(&self, call_id: &str) -> bool {
        self.tasks
            .values()
            .any(|t| t.call_id.as_deref() == Some(call_id))
    }

    pub(super) fn has_blocking_tasks(&self) -> bool {
        self.tasks.values().any(|t| t.blocks_bg_wait)
    }

    /// Independent structured counts `(timers, background_tasks)` for all active blocking tasks.
    /// Mixed workloads (e.g. 1 background shell + 1 timer) preserve BOTH counts without losing either.
    pub(super) fn blocking_counts(&self) -> (u32, u32) {
        let mut timers: u32 = 0;
        let mut bg_tasks: u32 = 0;
        for t in self.tasks.values().filter(|t| t.blocks_bg_wait) {
            if t.is_timer {
                timers = timers.saturating_add(1);
            } else {
                bg_tasks = bg_tasks.saturating_add(1);
            }
        }
        (timers, bg_tasks)
    }

    pub(super) fn blocking_waiting_summary(&self) -> orbit_protocol::AgentWaitingSummary {
        let (timers, background_tasks) = self.blocking_counts();
        orbit_protocol::AgentWaitingSummary {
            timers,
            subagents: 0,
            background_tasks,
            goals: 0,
        }
    }
}

#[derive(Debug, Clone)]
pub(super) struct AcpSignalCancelEvent {
    pub(super) task_id: String,
    pub(super) reason: String,
    pub(super) log_path: Option<String>,
    pub(super) output_tail: Option<String>,
}

#[derive(Debug, Clone)]
pub(super) struct UndeliveredCancelEvent {
    pub(super) task_id: String,
    pub(super) reason: String,
    pub(super) log_path: Option<String>,
}

#[derive(Debug, Clone)]
pub(super) struct PendingSelfHeal {
    pub(super) task_id: String,
    pub(super) reason: String,
    pub(super) log_path: Option<String>,
    pub(super) output_tail: Option<String>,
    pub(super) detected_at: Instant,
    pub(super) transcript_step_at_detect: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(super) struct ToolSignature {
    pub(super) kind: &'static str,
    pub(super) target: String,
}

pub(super) fn normalize_tool_signature(detail: &ToolCallDetail) -> ToolSignature {
    let norm = |s: &str| s.split_whitespace().collect::<Vec<_>>().join(" ");
    match detail {
        ToolCallDetail::Shell { command, .. } => ToolSignature {
            kind: "shell",
            target: norm(command),
        },
        ToolCallDetail::FileRead { path, .. } => ToolSignature {
            kind: "read",
            target: path.trim().to_string(),
        },
        ToolCallDetail::FileEdit { path, .. } => ToolSignature {
            kind: "edit",
            target: path.trim().to_string(),
        },
        ToolCallDetail::Search { query, .. } => ToolSignature {
            kind: "search",
            target: norm(query),
        },
        ToolCallDetail::Subagent { role, .. } => ToolSignature {
            kind: "subagent",
            target: role.trim().to_ascii_lowercase(),
        },
        ToolCallDetail::Generic { tool_name, .. } => {
            let lower = tool_name.trim().to_ascii_lowercase();
            let canonical = lower
                .strip_prefix("run ")
                .unwrap_or(&lower)
                .trim()
                .to_string();
            ToolSignature {
                kind: "generic",
                target: canonical,
            }
        }
    }
}

pub(super) fn merge_tool_details(
    existing: &ToolCallDetail,
    incoming: ToolCallDetail,
) -> ToolCallDetail {
    match (existing, incoming) {
        (
            ToolCallDetail::Shell {
                command: old_cmd,
                cwd: old_cwd,
                exit_code: old_code,
                output_preview: old_out,
            },
            ToolCallDetail::Shell {
                command: new_cmd,
                cwd: new_cwd,
                exit_code: new_code,
                output_preview: new_out,
            },
        ) => ToolCallDetail::Shell {
            command: if new_cmd.trim().is_empty() || new_cmd == "tool" {
                old_cmd.clone()
            } else {
                new_cmd
            },
            cwd: new_cwd.or_else(|| old_cwd.clone()),
            exit_code: new_code.or(*old_code),
            output_preview: new_out.or_else(|| old_out.clone()),
        },
        (
            ToolCallDetail::Subagent {
                child_agent_id: old_child,
                role: old_role,
                prompt_preview: old_prompt,
                provider: old_provider,
                model: old_model,
                error_preview: old_error,
            },
            ToolCallDetail::Subagent {
                child_agent_id: new_child,
                role: new_role,
                prompt_preview: new_prompt,
                provider: new_provider,
                model: new_model,
                error_preview: new_error,
            },
        ) => ToolCallDetail::Subagent {
            child_agent_id: new_child.or_else(|| old_child.clone()),
            role: if new_role.trim().is_empty() || new_role.trim().eq_ignore_ascii_case("subagent")
            {
                old_role.clone()
            } else {
                new_role
            },
            prompt_preview: if new_prompt.trim().is_empty() {
                old_prompt.clone()
            } else {
                new_prompt
            },
            provider: new_provider.or(*old_provider),
            model: new_model.or_else(|| old_model.clone()),
            error_preview: new_error.or_else(|| old_error.clone()),
        },
        (_, other) => other,
    }
}

#[derive(Debug, Clone)]
pub(super) struct WakeupToolEntry {
    pub(super) call_id: String,
    pub(super) signature: ToolSignature,
    pub(super) detail: ToolCallDetail,
    pub(super) status: ToolCallStatus,
    pub(super) has_bg_task: bool,
    pub(super) bg_info: Option<BackgroundTaskInfo>,
    pub(super) in_wakeup_acp: bool,
    pub(super) claimed_by_wake: bool,
    pub(super) claimed_by_acp: bool,
    pub(super) turn_gen: u64,
}

#[derive(Debug)]
#[allow(clippy::large_enum_variant)]
pub(super) enum AcpToolResolution {
    SkipDuplicate,
    Emit {
        call_id: String,
        detail: ToolCallDetail,
        background_task: Option<BackgroundTaskInfo>,
        matched_prior_replay: bool,
    },
}

#[derive(Debug)]
#[allow(clippy::large_enum_variant)]
pub(super) enum WakeupToolResolution {
    SkipDuplicate,
    Emit {
        call_id: String,
        status: ToolCallStatus,
        detail: ToolCallDetail,
        background_task: Option<BackgroundTaskInfo>,
    },
}

/// Bidirectionally reconciles synthetic `wake_tool_{step}_{idx}` IDs from `transcript_full.jsonl`
/// with native ACP `call_*` IDs (whichever arrives first) so tool updates always converge onto one
/// canonical card and never leave zombie `running` items or duplicate background-task entries.
#[derive(Debug, Default)]
pub(super) struct WakeupToolRegistry {
    pub(super) entries: HashMap<String, WakeupToolEntry>,
    pub(super) order: Vec<String>,
    pub(super) acp_to_canonical: HashMap<String, String>,
    pub(super) wake_to_canonical: HashMap<String, String>,
    pub(super) daemon_tool_call_ids: HashSet<String>,
    pub(super) current_turn_gen: u64,
    pub(super) replay_min_turn_gen: Option<u64>,
    pub(super) replay_claimed_cids: HashSet<String>,
    pub(super) agy_data_dir: Option<PathBuf>,
}

impl WakeupToolRegistry {
    pub(super) fn with_data_dir(agy_data_dir: PathBuf) -> Self {
        Self {
            agy_data_dir: Some(agy_data_dir),
            ..Self::default()
        }
    }

    pub(super) fn mark_daemon_tool(&mut self, call_id: &str) {
        self.daemon_tool_call_ids.insert(call_id.to_string());
        if let Some(canon) = self.lookup_canonical_id(call_id).map(ToOwned::to_owned) {
            self.daemon_tool_call_ids.insert(canon);
        }
    }

    pub(super) fn is_daemon_tool(&self, call_id: &str) -> bool {
        self.daemon_tool_call_ids.contains(call_id)
            || self
                .lookup_canonical_id(call_id)
                .is_some_and(|canon| self.daemon_tool_call_ids.contains(canon))
    }

    pub(super) fn begin_turn(&mut self) {
        self.current_turn_gen = self.current_turn_gen.saturating_add(1);
        self.replay_claimed_cids.clear();
    }

    pub(super) fn mark_wakeup_generation(&mut self) {
        self.replay_min_turn_gen
            .get_or_insert(self.current_turn_gen);
    }

    pub(super) fn clear_replay_generation(&mut self) {
        self.replay_min_turn_gen = None;
        self.replay_claimed_cids.clear();
    }

    pub(super) fn canonical_id_for_wakeup<'a>(&'a self, wake_call_id: &'a str) -> &'a str {
        self.wake_to_canonical
            .get(wake_call_id)
            .map(String::as_str)
            .unwrap_or(wake_call_id)
    }

    pub(super) fn resolve_wakeup_tool(
        &mut self,
        wake_call_id: &str,
        status: ToolCallStatus,
        incoming_detail: ToolCallDetail,
    ) -> WakeupToolResolution {
        let incoming_sig = normalize_tool_signature(&incoming_detail);

        // 1. Already mapped to an existing canonical (e.g. ACP `call_*`) entry
        if let Some(canon_id) = self.wake_to_canonical.get(wake_call_id).cloned()
            && let Some(entry) = self.entries.get_mut(&canon_id)
        {
            return Self::apply_wakeup_update(entry, status, incoming_detail, incoming_sig);
        }

        // 2. Direct ID match
        if let Some(entry) = self.entries.get_mut(wake_call_id) {
            return Self::apply_wakeup_update(entry, status, incoming_detail, incoming_sig);
        }

        // 3. Reverse-reconcile synthetic `wake_tool_*` against an already-emitted ACP `call_*`
        //    from the current turn (FIFO scan so parallel identical calls map cleanly 1-to-1).
        if wake_call_id.starts_with("wake_tool_") {
            let current_gen = self.current_turn_gen;
            let matched_id = self
                .order
                .iter()
                .find(|cid| {
                    self.entries.get(*cid).is_some_and(|e| {
                        !e.call_id.starts_with("wake_tool_")
                            && !e.claimed_by_wake
                            && e.turn_gen == current_gen
                            && (e.status == ToolCallStatus::Running
                                || e.has_bg_task
                                || e.in_wakeup_acp)
                            && signatures_match(&e.signature, &incoming_sig)
                    })
                })
                .cloned();

            if let Some(canon_id) = matched_id
                && let Some(entry) = self.entries.get_mut(&canon_id)
            {
                entry.claimed_by_wake = true;
                self.wake_to_canonical
                    .insert(wake_call_id.to_string(), canon_id);
                return Self::apply_wakeup_update(entry, status, incoming_detail, incoming_sig);
            }
        }

        // 4. First time seeing this wakeup tool -> register as canonical
        self.order.push(wake_call_id.to_string());
        self.entries.insert(
            wake_call_id.to_string(),
            WakeupToolEntry {
                call_id: wake_call_id.to_string(),
                signature: incoming_sig,
                detail: incoming_detail.clone(),
                status,
                has_bg_task: false,
                bg_info: None,
                in_wakeup_acp: false,
                claimed_by_wake: true,
                claimed_by_acp: false,
                turn_gen: self.current_turn_gen,
            },
        );
        WakeupToolResolution::Emit {
            call_id: wake_call_id.to_string(),
            status,
            detail: incoming_detail,
            background_task: None,
        }
    }

    pub(super) fn apply_wakeup_update(
        entry: &mut WakeupToolEntry,
        incoming_status: ToolCallStatus,
        incoming_detail: ToolCallDetail,
        incoming_sig: ToolSignature,
    ) -> WakeupToolResolution {
        // Never regress an already-settled (Completed/Failed) non-background entry back to Running
        if entry.status != ToolCallStatus::Running
            && incoming_status == ToolCallStatus::Running
            && !entry.has_bg_task
        {
            return WakeupToolResolution::SkipDuplicate;
        }
        let had_exit_or_out = tool_detail_has_result(&entry.detail);
        let merged = merge_tool_details(&entry.detail, incoming_detail);
        let now_has_exit_or_out = tool_detail_has_result(&merged);
        let same_status = entry.status == incoming_status;
        entry.detail = merged.clone();
        entry.status = incoming_status;
        if !incoming_sig.target.is_empty() {
            entry.signature = incoming_sig;
        }
        if same_status
            && incoming_status == ToolCallStatus::Running
            && !entry.has_bg_task
            && had_exit_or_out == now_has_exit_or_out
        {
            return WakeupToolResolution::SkipDuplicate;
        }
        WakeupToolResolution::Emit {
            call_id: entry.call_id.clone(),
            status: entry.status,
            detail: merged,
            background_task: entry.bg_info.clone(),
        }
    }

    pub(super) fn register_synthetic_bg_task(
        &mut self,
        call_id: &str,
        detail: ToolCallDetail,
        bg_info: BackgroundTaskInfo,
    ) {
        let sig = normalize_tool_signature(&detail);
        if let Some(entry) = self.entries.get_mut(call_id) {
            entry.has_bg_task = true;
            entry.bg_info = Some(bg_info);
            entry.status = ToolCallStatus::Running;
            entry.detail = merge_tool_details(&entry.detail, detail);
        } else {
            self.order.push(call_id.to_string());
            self.entries.insert(
                call_id.to_string(),
                WakeupToolEntry {
                    call_id: call_id.to_string(),
                    signature: sig,
                    detail,
                    status: ToolCallStatus::Running,
                    has_bg_task: true,
                    bg_info: Some(bg_info),
                    in_wakeup_acp: false,
                    claimed_by_wake: true,
                    claimed_by_acp: false,
                    turn_gen: self.current_turn_gen,
                },
            );
        }
    }

    pub(super) fn shell_detail_is_finished(detail: &ToolCallDetail) -> bool {
        match detail {
            ToolCallDetail::Shell {
                exit_code,
                output_preview,
                ..
            } => {
                exit_code.is_some()
                    || output_preview.as_deref().is_some_and(|s| {
                        let t = s.trim();
                        !t.is_empty()
                            && !t
                                .to_ascii_lowercase()
                                .contains("running as a background task")
                    })
            }
            _ => false,
        }
    }

    pub(super) fn is_ambiguous_shell_prefix(norm: &str) -> bool {
        let lower = norm.trim().to_ascii_lowercase();
        let trimmed = lower.trim_end_matches(['"', '\'', ' ']).trim();
        matches!(
            trimmed,
            "python"
                | "python3"
                | "bash"
                | "sh"
                | "zsh"
                | "node"
                | "perl"
                | "ruby"
                | "python -c"
                | "python3 -c"
                | "bash -c"
                | "sh -c"
                | "zsh -c"
                | "node -e"
                | "perl -e"
                | "ruby -e"
        ) || (trimmed.len() <= 24
            && (trimmed.ends_with(" -c")
                || trimmed.ends_with(" -lc")
                || trimmed.ends_with(" -e")
                || trimmed.contains("<<")))
    }

    /// Marks `call_id` as an active background task. Returns `(detail, merged_bg_info, changed)`
    /// where `changed` is `false` when the entry was already `Running` with identical metadata,
    /// preventing redundant post-reply re-emissions that would move the tool card below the reply.
    /// Never resurrects a failed tool call or regresses a finished shell entry.
    pub(super) fn mark_background_task(
        &mut self,
        call_id: &str,
        info: BackgroundTaskInfo,
    ) -> Option<(ToolCallDetail, BackgroundTaskInfo, bool)> {
        let canon = self.canonical_id_for_wakeup(call_id).to_string();
        let entry = self.entries.get_mut(&canon)?;
        if entry.status == ToolCallStatus::Failed {
            return None;
        }
        if entry.status != ToolCallStatus::Running && Self::shell_detail_is_finished(&entry.detail)
        {
            return None;
        }
        let merged = merge_bg_task_info(entry.bg_info.as_ref(), info);
        let changed = !entry.has_bg_task
            || entry.status != ToolCallStatus::Running
            || entry.bg_info.as_ref() != Some(&merged);
        entry.has_bg_task = true;
        entry.status = ToolCallStatus::Running;
        entry.bg_info = Some(merged.clone());
        Some((entry.detail.clone(), merged, changed))
    }

    pub(super) fn find_matching_call_id_for_bg_task(
        &self,
        description: Option<&str>,
        full_command: Option<&str>,
        schedule_spec: Option<&NormalizedScheduleSpec>,
    ) -> Option<String> {
        let current_gen = self.current_turn_gen;
        let is_unbound_in_turn = |e: &WakeupToolEntry| {
            !e.has_bg_task
                && e.bg_info.is_none()
                && e.turn_gen == current_gen
                && e.status != ToolCallStatus::Failed
        };

        let is_schedule_desc = description.map(str::trim).is_some_and(|d| {
            let lower = d.to_ascii_lowercase();
            lower.starts_with("timer:")
                || lower.starts_with("cron:")
                || lower.starts_with("recurring:")
        });
        if schedule_spec.is_some() || is_schedule_desc {
            // Match unbound `schedule` tool calls (Timer / Cron) from this turn strictly by
            // schedule spec (`DurationSeconds` / `CronExpression` / `Prompt` / `TimerCondition`),
            // excluding `Failed` calls so a newly armed timer can NEVER hijack a prior failed or
            // differently-configured `schedule` call in the same turn. Prefer still-Running cards.
            // Only fall back to arg-less ACP placeholder `schedule` cards (`arguments_json == "{}"`)
            // when no concrete spec-matched entry exists.
            let is_unbound_schedule = |e: &WakeupToolEntry| {
                is_unbound_in_turn(e)
                    && e.signature.kind == "generic"
                    && e.signature.target == "schedule"
            };
            let matches_schedule_strict = |e: &WakeupToolEntry| {
                is_unbound_schedule(e)
                    && schedule_spec_matches_detail(schedule_spec, description, &e.detail)
            };
            let matches_schedule_argless = |e: &WakeupToolEntry| {
                is_unbound_schedule(e) && detail_is_argless_schedule(&e.detail)
            };
            return self
                .order
                .iter()
                .rev()
                .find(|cid| {
                    self.entries.get(*cid).is_some_and(|e| {
                        e.status == ToolCallStatus::Running && matches_schedule_strict(e)
                    })
                })
                .or_else(|| {
                    self.order
                        .iter()
                        .rev()
                        .find(|cid| self.entries.get(*cid).is_some_and(matches_schedule_strict))
                })
                .or_else(|| {
                    self.order.iter().rev().find(|cid| {
                        self.entries.get(*cid).is_some_and(|e| {
                            e.status == ToolCallStatus::Running && matches_schedule_argless(e)
                        })
                    })
                })
                .or_else(|| {
                    self.order
                        .iter()
                        .rev()
                        .find(|cid| self.entries.get(*cid).is_some_and(matches_schedule_argless))
                })
                .cloned();
        }

        let not_finished_shell = |e: &WakeupToolEntry| {
            e.signature.kind == "shell"
                && (e.status == ToolCallStatus::Running
                    || !Self::shell_detail_is_finished(&e.detail))
        };

        // Prefer matching against the full command recorded in PLANNER_RESPONSE before falling back
        // to the potentially truncated `bg_task` first-line description (e.g. `python3 -c`).
        if let Some(cmd) = full_command.map(str::trim).filter(|s| !s.is_empty()) {
            let norm_cmd = cmd.split_whitespace().collect::<Vec<_>>().join(" ");
            let cmd_sig = ToolSignature {
                kind: "shell",
                target: norm_cmd,
            };
            if let Some(cid) = self.order.iter().find(|cid| {
                self.entries.get(*cid).is_some_and(|e| {
                    is_unbound_in_turn(e)
                        && e.status == ToolCallStatus::Running
                        && e.signature.kind == "shell"
                        && signatures_match(&e.signature, &cmd_sig)
                })
            }) {
                return Some(cid.clone());
            }
            if let Some(cid) = self.order.iter().find(|cid| {
                self.entries.get(*cid).is_some_and(|e| {
                    is_unbound_in_turn(e)
                        && not_finished_shell(e)
                        && signatures_match(&e.signature, &cmd_sig)
                })
            }) {
                return Some(cid.clone());
            }
        }

        if let Some(desc) = description.map(str::trim).filter(|s| !s.is_empty()) {
            let norm_desc = desc.split_whitespace().collect::<Vec<_>>().join(" ");
            let ambiguous = Self::is_ambiguous_shell_prefix(&norm_desc);
            let desc_sig = ToolSignature {
                kind: "shell",
                target: norm_desc.clone(),
            };
            let shell_matches = |e: &WakeupToolEntry| {
                e.signature.kind == "shell"
                    && (signatures_match(&e.signature, &desc_sig)
                        || (!e.signature.target.is_empty()
                            && (norm_desc.contains(&e.signature.target)
                                || e.signature.target.contains(&norm_desc))))
            };
            // FIFO scan across unbound running shells first so parallel commands sharing a common
            // prefix (e.g. `set -a && source runtime.env && ...`) map cleanly 1-to-1 without overwriting.
            if let Some(cid) = self.order.iter().find(|cid| {
                self.entries.get(*cid).is_some_and(|e| {
                    is_unbound_in_turn(e) && e.status == ToolCallStatus::Running && shell_matches(e)
                })
            }) {
                return Some(cid.clone());
            }
            // Fallback: unbound shell in the current turn whose ACP update already emitted a
            // dispatch-ack `completed` status (without exit code / real output). Skip ambiguous
            // short prefixes like `python3 -c` unless full_command already matched above.
            if !ambiguous
                && let Some(cid) = self.order.iter().find(|cid| {
                    self.entries.get(*cid).is_some_and(|e| {
                        is_unbound_in_turn(e) && not_finished_shell(e) && shell_matches(e)
                    })
                })
            {
                return Some(cid.clone());
            }
        }
        // Fallback: if there is exactly one currently-running unbound shell tool in this turn, bind to it
        let open_shells: Vec<&String> = self
            .order
            .iter()
            .filter(|cid| {
                self.entries.get(*cid).is_some_and(|e| {
                    is_unbound_in_turn(e)
                        && e.status == ToolCallStatus::Running
                        && e.signature.kind == "shell"
                })
            })
            .collect();
        if open_shells.len() == 1 {
            return Some(open_shells[0].clone());
        }
        None
    }

    pub(super) fn find_active_bg_task_entry(
        &self,
        acp_call_id: &str,
        incoming_detail: &ToolCallDetail,
        bg_tracker: &BackgroundTaskTracker,
    ) -> Option<String> {
        let entry_is_live_bg = |e: &WakeupToolEntry| {
            e.has_bg_task
                && e.bg_info
                    .as_ref()
                    .and_then(|bg| bg.task_id.as_deref())
                    .is_some_and(|tid| bg_tracker.tasks.contains_key(tid))
        };
        if let Some(canon_id) = self.lookup_canonical_id(acp_call_id)
            && let Some(entry) = self.entries.get(canon_id)
        {
            return entry_is_live_bg(entry).then(|| canon_id.to_string());
        }
        let incoming_sig = normalize_tool_signature(incoming_detail);
        let is_schedule = matches!(
            incoming_detail,
            ToolCallDetail::Generic { tool_name, .. } if is_schedule_tool_name(tool_name)
        );
        let matches_live_wake_bg = |e: &WakeupToolEntry| {
            e.call_id.starts_with("wake_tool_")
                && entry_is_live_bg(e)
                && signatures_match(&e.signature, &incoming_sig)
                && if is_schedule {
                    // Concurrent dispatch during foreground_bg_wait preserves `current_turn_gen`,
                    // so schedule candidates without an explicit call_id mapping MUST always
                    // satisfy positive ScheduleTimerKind + parameter matching even within the
                    // same `turn_gen`.
                    generic_args_compatible_for_bg_preserve(&e.detail, incoming_detail)
                } else {
                    e.turn_gen == self.current_turn_gen
                        || generic_args_compatible_for_bg_preserve(&e.detail, incoming_detail)
                }
        };
        self.order
            .iter()
            .rev()
            .find(|cid| {
                self.entries
                    .get(*cid)
                    .is_some_and(|e| !e.claimed_by_acp && matches_live_wake_bg(e))
            })
            .or_else(|| {
                self.order
                    .iter()
                    .rev()
                    .find(|cid| self.entries.get(*cid).is_some_and(matches_live_wake_bg))
            })
            .cloned()
    }

    pub(super) fn finish_tool(
        &mut self,
        call_id: &str,
        final_status: ToolCallStatus,
    ) -> Option<(ToolCallDetail, Option<BackgroundTaskInfo>)> {
        let canon = self.canonical_id_for_wakeup(call_id).to_string();
        let entry = self.entries.get_mut(&canon)?;
        if entry.status != ToolCallStatus::Running {
            return None;
        }
        entry.status = final_status;
        entry.has_bg_task = false;
        Some((entry.detail.clone(), entry.bg_info.clone()))
    }

    pub(super) fn has_background_task(&self, acp_call_id: &str) -> bool {
        self.lookup_canonical_id(acp_call_id)
            .and_then(|cid| self.entries.get(cid))
            .is_some_and(|e| e.has_bg_task || e.bg_info.is_some())
    }

    pub(super) fn lookup_canonical_id(&self, acp_call_id: &str) -> Option<&str> {
        self.acp_to_canonical
            .get(acp_call_id)
            .map(String::as_str)
            .or_else(|| self.entries.get(acp_call_id).map(|e| e.call_id.as_str()))
    }

    #[cfg(test)]
    pub(super) fn resolve_acp_tool(
        &mut self,
        acp_call_id: &str,
        status: ToolCallStatus,
        incoming_detail: ToolCallDetail,
        incoming_bg: Option<BackgroundTaskInfo>,
        in_post_turn_wakeup: bool,
        in_acp_replay_window: bool,
    ) -> AcpToolResolution {
        self.resolve_acp_tool_with_preserved_bg(
            acp_call_id,
            status,
            incoming_detail,
            incoming_bg,
            in_post_turn_wakeup,
            in_acp_replay_window,
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn resolve_acp_tool_with_preserved_bg(
        &mut self,
        acp_call_id: &str,
        status: ToolCallStatus,
        incoming_detail: ToolCallDetail,
        incoming_bg: Option<BackgroundTaskInfo>,
        in_post_turn_wakeup: bool,
        in_acp_replay_window: bool,
        preserved_active_bg_canon: Option<&str>,
    ) -> AcpToolResolution {
        let current_gen = self.current_turn_gen;

        // 0. If `preserve_active_bg_running` matched a live canonical background entry, reconcile
        //    directly onto that entry (even across `turn_gen` boundaries and for non-shell tools
        //    such as `schedule` timers) so an ACP dispatch-ack replay can never create an orphan
        //    non-background `Running` entry.
        if let Some(canon_id) = preserved_active_bg_canon
            && let Some(entry_turn_gen) = self.entries.get(canon_id).map(|e| e.turn_gen)
        {
            let is_prior = entry_turn_gen < current_gen;
            let suppress_prior = !in_post_turn_wakeup && is_prior;
            let matched_prior = in_acp_replay_window && suppress_prior;
            if suppress_prior {
                self.replay_claimed_cids.insert(canon_id.to_string());
            }
            if let Some(entry) = self.entries.get_mut(canon_id) {
                entry.claimed_by_acp = true;
                if in_post_turn_wakeup {
                    entry.in_wakeup_acp = true;
                }
                if acp_call_id != canon_id {
                    self.acp_to_canonical
                        .insert(acp_call_id.to_string(), canon_id.to_string());
                }
                return Self::apply_acp_update(
                    entry,
                    status,
                    incoming_detail,
                    incoming_bg,
                    suppress_prior,
                    matched_prior,
                );
            }
        }

        // 1. Already mapped from an earlier ACP update to a canonical wakeup/replay tool ID
        if let Some(canon_id) = self.acp_to_canonical.get(acp_call_id).cloned()
            && self.entries.contains_key(&canon_id)
        {
            let is_prior = self
                .entries
                .get(&canon_id)
                .is_some_and(|e| e.turn_gen < current_gen);
            let matched_prior = in_acp_replay_window && !in_post_turn_wakeup && is_prior;
            if matched_prior {
                self.replay_claimed_cids.insert(canon_id.clone());
            }
            if let Some(entry) = self.entries.get_mut(&canon_id) {
                return Self::apply_acp_update(
                    entry,
                    status,
                    incoming_detail,
                    incoming_bg,
                    matched_prior,
                    matched_prior,
                );
            }
        }

        // 2. Direct ID match (ACP `call_*` already registered when it started, or transcript recorded native call ID)
        if let Some(entry_turn_gen) = self.entries.get(acp_call_id).map(|e| e.turn_gen) {
            let matched_prior =
                in_acp_replay_window && !in_post_turn_wakeup && entry_turn_gen < current_gen;
            if matched_prior {
                self.replay_claimed_cids.insert(acp_call_id.to_string());
            }
            if let Some(entry) = self.entries.get_mut(acp_call_id) {
                entry.claimed_by_acp = true;
                if in_post_turn_wakeup {
                    entry.in_wakeup_acp = true;
                }
                return Self::apply_acp_update(
                    entry,
                    status,
                    incoming_detail,
                    incoming_bg,
                    matched_prior,
                    matched_prior,
                );
            }
        }

        // 3. Reconcile ACP native `call_*` against an unclaimed, currently-running `wake_tool_*`
        //    by signature, OR during `in_acp_replay_window`, reconcile against prior post-turn
        //    wakeup tools or still-running background tasks once per prior entry.
        let incoming_sig = normalize_tool_signature(&incoming_detail);
        let is_schedule = matches!(
            &incoming_detail,
            ToolCallDetail::Generic { tool_name, .. } if is_schedule_tool_name(tool_name)
        );
        let is_terminal = matches!(status, ToolCallStatus::Completed | ToolCallStatus::Failed);
        let matched_id = self
            .order
            .iter()
            .rev()
            .find(|cid| {
                self.entries.get(*cid).is_some_and(|e| {
                    let schedule_args_ok = !is_schedule
                        || generic_args_compatible_for_bg_preserve(&e.detail, &incoming_detail);
                    let replay_eligible = in_acp_replay_window
                        && !in_post_turn_wakeup
                        && e.turn_gen < current_gen
                        && !self.replay_claimed_cids.contains(*cid)
                        && (self
                            .replay_min_turn_gen
                            .is_some_and(|min_g| e.turn_gen >= min_g)
                            || e.has_bg_task);
                    if replay_eligible {
                        return signatures_match(&e.signature, &incoming_sig) && schedule_args_ok;
                    }
                    let turn_ok = e.turn_gen == current_gen
                        || (is_terminal && e.has_bg_task && incoming_sig.kind == "shell");
                    e.call_id.starts_with("wake_tool_")
                        && !e.claimed_by_acp
                        && e.status == ToolCallStatus::Running
                        && turn_ok
                        && signatures_match(&e.signature, &incoming_sig)
                        && schedule_args_ok
                })
            })
            .cloned()
            .or_else(|| {
                // Also match a single open unclaimed background-task shell `wake_tool_*` when
                // a terminal ACP update omits command text (never hijack `schedule`/generic timers).
                if is_terminal && incoming_sig.kind == "shell" {
                    let open_bg: Vec<&String> = self
                        .order
                        .iter()
                        .filter(|cid| {
                            self.entries.get(*cid).is_some_and(|e| {
                                e.call_id.starts_with("wake_tool_")
                                    && !e.claimed_by_acp
                                    && e.status == ToolCallStatus::Running
                                    && e.has_bg_task
                                    && e.signature.kind == "shell"
                            })
                        })
                        .collect();
                    if open_bg.len() == 1 {
                        return Some(open_bg[0].clone());
                    }
                }
                None
            });

        if let Some(canon_id) = matched_id
            && let Some(entry_turn_gen) = self.entries.get(&canon_id).map(|e| e.turn_gen)
        {
            let matched_prior =
                in_acp_replay_window && !in_post_turn_wakeup && entry_turn_gen < current_gen;
            if matched_prior {
                self.replay_claimed_cids.insert(canon_id.clone());
            }
            if let Some(entry) = self.entries.get_mut(&canon_id) {
                entry.claimed_by_acp = true;
                self.acp_to_canonical
                    .insert(acp_call_id.to_string(), canon_id);
                return Self::apply_acp_update(
                    entry,
                    status,
                    incoming_detail,
                    incoming_bg,
                    matched_prior,
                    matched_prior,
                );
            }
        }

        // 4. First time seeing this ACP `call_*`: register it as canonical so subsequent
        //    ACP updates AND delayed `transcript_full.jsonl` `wake_tool_*` steps converge onto it!
        let has_bg = incoming_bg.is_some();
        self.order.push(acp_call_id.to_string());
        self.entries.insert(
            acp_call_id.to_string(),
            WakeupToolEntry {
                call_id: acp_call_id.to_string(),
                signature: incoming_sig,
                detail: incoming_detail.clone(),
                status,
                has_bg_task: has_bg,
                bg_info: incoming_bg.clone(),
                in_wakeup_acp: in_post_turn_wakeup,
                claimed_by_wake: false,
                claimed_by_acp: true,
                turn_gen: self.current_turn_gen,
            },
        );
        AcpToolResolution::Emit {
            call_id: acp_call_id.to_string(),
            detail: incoming_detail,
            background_task: incoming_bg,
            matched_prior_replay: false,
        }
    }

    pub(super) fn apply_acp_update(
        entry: &mut WakeupToolEntry,
        status: ToolCallStatus,
        incoming_detail: ToolCallDetail,
        incoming_bg: Option<BackgroundTaskInfo>,
        suppress_replay: bool,
        matched_prior_replay: bool,
    ) -> AcpToolResolution {
        let bg_newly_attached = if let Some(bg) = incoming_bg {
            let prev = entry.bg_info.clone();
            let merged_bg = merge_bg_task_info(prev.as_ref(), bg);
            let changed = prev.as_ref() != Some(&merged_bg);
            entry.has_bg_task = true;
            entry.bg_info = Some(merged_bg);
            changed
        } else {
            false
        };
        if suppress_replay
            && entry.status != ToolCallStatus::Running
            && status == ToolCallStatus::Running
        {
            if !bg_newly_attached {
                return AcpToolResolution::SkipDuplicate;
            }
            return AcpToolResolution::Emit {
                call_id: entry.call_id.clone(),
                detail: entry.detail.clone(),
                background_task: entry.bg_info.clone(),
                matched_prior_replay,
            };
        }
        let merged = merge_tool_details(&entry.detail, incoming_detail);
        let same_terminal =
            entry.status == status && status != ToolCallStatus::Running && !bg_newly_attached;
        let unchanged_running_replay = suppress_replay
            && entry.status == ToolCallStatus::Running
            && status == ToolCallStatus::Running
            && !bg_newly_attached
            && (entry.has_bg_task || !tool_detail_materially_changed(&entry.detail, &merged));
        entry.detail = merged.clone();
        entry.status = status;
        if status != ToolCallStatus::Running {
            entry.has_bg_task = false;
        }
        if same_terminal || unchanged_running_replay {
            return AcpToolResolution::SkipDuplicate;
        }
        AcpToolResolution::Emit {
            call_id: entry.call_id.clone(),
            detail: merged,
            background_task: entry.bg_info.clone(),
            matched_prior_replay,
        }
    }

    /// Close all still-open entries (both `wake_tool_*` and ACP `call_*`) except those tied to active background tasks.
    pub(super) fn settle_open_tools(
        &mut self,
        active_bg_call_ids: &HashSet<String>,
    ) -> Vec<(String, ToolCallDetail, Option<BackgroundTaskInfo>)> {
        let mut closed = Vec::new();
        for cid in &self.order {
            if active_bg_call_ids.contains(cid) {
                continue;
            }
            if let Some(entry) = self.entries.get_mut(cid)
                && entry.status == ToolCallStatus::Running
            {
                entry.status = ToolCallStatus::Completed;
                entry.has_bg_task = false;
                closed.push((
                    entry.call_id.clone(),
                    entry.detail.clone(),
                    entry.bg_info.clone(),
                ));
            }
        }
        closed
    }

    /// True when at least one tracked non-daemon tool call is still `Running` and is NOT
    /// registered as an active background task/timer.
    pub(super) fn has_open_non_bg_tools(&self, active_bg_call_ids: &HashSet<String>) -> bool {
        self.order.iter().any(|cid| {
            !active_bg_call_ids.contains(cid)
                && !self.daemon_tool_call_ids.contains(cid)
                && self
                    .entries
                    .get(cid)
                    .is_some_and(|entry| entry.status == ToolCallStatus::Running)
        })
    }
}

pub(super) fn detail_is_argless_schedule(detail: &ToolCallDetail) -> bool {
    let ToolCallDetail::Generic {
        tool_name,
        arguments_json,
    } = detail
    else {
        return false;
    };
    if !is_schedule_tool_name(tool_name) {
        return false;
    }
    let trimmed = arguments_json.trim();
    if trimmed.is_empty() || trimmed == "{}" {
        return true;
    }
    matches!(serde_json::from_str::<Value>(trimmed).ok(), Some(Value::Object(map)) if map.is_empty())
}

pub(super) fn parse_schedule_spec_from_detail(
    detail: &ToolCallDetail,
) -> Option<NormalizedScheduleSpec> {
    let ToolCallDetail::Generic {
        tool_name,
        arguments_json,
    } = detail
    else {
        return None;
    };
    if !is_schedule_tool_name(tool_name) {
        return None;
    }
    let Value::Object(map) = serde_json::from_str::<Value>(arguments_json.trim()).ok()? else {
        return None;
    };
    Some(parse_normalized_schedule_spec(&map))
}

pub(super) fn parse_schedule_spec_from_description(
    desc: Option<&str>,
) -> Option<NormalizedScheduleSpec> {
    let trimmed = desc.map(str::trim).filter(|s| !s.is_empty())?;
    if is_recurring_bg_task_description(Some(trimmed)) {
        let lower = trimmed.to_ascii_lowercase();
        let after = if let Some(rest) = lower.strip_prefix("cron:") {
            &trimmed[trimmed.len() - rest.len()..]
        } else if let Some(rest) = lower.strip_prefix("recurring:") {
            &trimmed[trimmed.len() - rest.len()..]
        } else {
            ""
        };
        let expr = after
            .split(", Prompt:")
            .next()
            .unwrap_or(after)
            .trim()
            .to_string();
        let kind = if expr.is_empty() {
            ScheduleTimerKind::Unknown
        } else {
            ScheduleTimerKind::Cron(expr)
        };
        let prompt = trimmed
            .split_once("Prompt:")
            .map(|(_, p)| p.trim().to_string())
            .filter(|p| !p.is_empty());
        return Some(NormalizedScheduleSpec {
            kind,
            prompt,
            timer_condition: None,
        });
    }
    if let Some(secs) = parse_timer_duration_secs(trimmed) {
        let prompt = trimmed
            .split_once("Prompt:")
            .map(|(_, p)| p.trim().to_string())
            .filter(|p| !p.is_empty());
        return Some(NormalizedScheduleSpec {
            kind: ScheduleTimerKind::OneShot(secs),
            prompt,
            timer_condition: None,
        });
    }
    None
}

pub(super) fn schedule_spec_matches_detail(
    expected_spec: Option<&NormalizedScheduleSpec>,
    description: Option<&str>,
    detail: &ToolCallDetail,
) -> bool {
    let incoming_spec = expected_spec
        .cloned()
        .or_else(|| parse_schedule_spec_from_description(description));
    let detail_spec = parse_schedule_spec_from_detail(detail);
    match (incoming_spec, detail_spec) {
        (Some(exp), Some(cand)) => {
            if matches!(exp.kind, ScheduleTimerKind::Unknown)
                || matches!(cand.kind, ScheduleTimerKind::Unknown)
            {
                return matches!(exp.kind, ScheduleTimerKind::Unknown)
                    && matches!(cand.kind, ScheduleTimerKind::Unknown);
            }
            if exp.kind != cand.kind {
                return false;
            }
            if let (Some(ep), Some(cp)) = (exp.prompt.as_deref(), cand.prompt.as_deref()) {
                let ep_norm = ep.trim();
                let cp_norm = cp.trim();
                if !ep_norm.is_empty()
                    && !cp_norm.is_empty()
                    && !(ep_norm == cp_norm
                        || ep_norm.starts_with(cp_norm)
                        || cp_norm.starts_with(ep_norm))
                {
                    return false;
                }
            }
            if let (Some(ec), Some(cc)) = (
                exp.timer_condition.as_deref(),
                cand.timer_condition.as_deref(),
            ) && ec != cc
            {
                return false;
            }
            true
        }
        (None, None) => true,
        (Some(exp), None) => matches!(exp.kind, ScheduleTimerKind::Unknown),
        (None, Some(cand)) => matches!(cand.kind, ScheduleTimerKind::Unknown),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum ScheduleTimerKind {
    OneShot(u64),
    Cron(String),
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct NormalizedScheduleSpec {
    pub(super) kind: ScheduleTimerKind,
    pub(super) prompt: Option<String>,
    pub(super) timer_condition: Option<String>,
}

pub(super) fn is_schedule_tool_name(name: &str) -> bool {
    let lower = name.trim().to_ascii_lowercase();
    let stripped = lower.strip_prefix("run ").unwrap_or(&lower).trim();
    let leaf = stripped
        .rsplit_once(':')
        .or_else(|| stripped.rsplit_once('/'))
        .or_else(|| stripped.rsplit_once("__"))
        .map(|(_, l)| l)
        .unwrap_or(stripped);
    matches!(leaf, "schedule" | "orbit_timer")
}

pub(super) fn parse_normalized_schedule_spec(
    map: &serde_json::Map<String, Value>,
) -> NormalizedScheduleSpec {
    let obj = Value::Object(map.clone());
    let cron = transcript_arg_str(Some(&obj), &["CronExpression", "cron_expression"])
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let duration_secs = map
        .get("DurationSeconds")
        .or_else(|| map.get("duration_seconds"))
        .and_then(|v| {
            v.as_u64()
                .or_else(|| unquote_transcript_arg(v).and_then(|s| s.trim().parse::<u64>().ok()))
        });
    let kind = if let Some(expr) = cron {
        ScheduleTimerKind::Cron(expr)
    } else if let Some(secs) = duration_secs {
        ScheduleTimerKind::OneShot(secs)
    } else {
        ScheduleTimerKind::Unknown
    };
    let prompt = transcript_arg_str(Some(&obj), &["Prompt", "prompt"])
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let timer_condition = transcript_arg_str(
        Some(&obj),
        &["TimerCondition", "timer_condition", "condition"],
    )
    .map(|s| s.trim().to_string())
    .filter(|s| !s.is_empty());
    NormalizedScheduleSpec {
        kind,
        prompt,
        timer_condition,
    }
}

pub(super) fn generic_args_compatible_for_bg_preserve(
    existing: &ToolCallDetail,
    incoming: &ToolCallDetail,
) -> bool {
    let (
        ToolCallDetail::Generic {
            tool_name: existing_name,
            arguments_json: existing_args,
        },
        ToolCallDetail::Generic {
            tool_name: incoming_name,
            arguments_json: incoming_args,
        },
    ) = (existing, incoming)
    else {
        return true;
    };
    let existing_val = serde_json::from_str::<Value>(existing_args.trim()).ok();
    let incoming_val = serde_json::from_str::<Value>(incoming_args.trim()).ok();
    let (Some(Value::Object(e_map)), Some(Value::Object(i_map))) = (existing_val, incoming_val)
    else {
        return false;
    };
    if is_schedule_tool_name(existing_name) || is_schedule_tool_name(incoming_name) {
        let e_spec = parse_normalized_schedule_spec(&e_map);
        let i_spec = parse_normalized_schedule_spec(&i_map);
        // Cross-turn schedule preservation requires a positive match on concrete timer kind
        // (`OneShot(duration)` vs `Cron(expr)`) and key schedule fields so a new-turn timer with
        // disjoint parameters (e.g. CronExpression vs prior OneShot DurationSeconds) can never
        // hijack a prior turn's active `wake_tool_*`.
        if matches!(e_spec.kind, ScheduleTimerKind::Unknown)
            || matches!(i_spec.kind, ScheduleTimerKind::Unknown)
        {
            return false;
        }
        return e_spec == i_spec;
    }
    !e_map.is_empty() && !i_map.is_empty() && e_map == i_map
}

pub(super) fn tool_detail_has_result(detail: &ToolCallDetail) -> bool {
    match detail {
        ToolCallDetail::Shell {
            exit_code,
            output_preview,
            ..
        } => exit_code.is_some() || output_preview.as_ref().is_some_and(|s| !s.is_empty()),
        _ => false,
    }
}

pub(super) fn tool_detail_materially_changed(
    prev: &ToolCallDetail,
    merged: &ToolCallDetail,
) -> bool {
    match (prev, merged) {
        (
            ToolCallDetail::Shell {
                command: c1,
                cwd: w1,
                exit_code: e1,
                output_preview: o1,
            },
            ToolCallDetail::Shell {
                command: c2,
                cwd: w2,
                exit_code: e2,
                output_preview: o2,
            },
        ) => c1 != c2 || w1 != w2 || e1 != e2 || o1 != o2,
        _ => {
            normalize_tool_signature(prev) != normalize_tool_signature(merged)
                || tool_detail_has_result(prev) != tool_detail_has_result(merged)
                || serde_json::to_value(prev).ok() != serde_json::to_value(merged).ok()
        }
    }
}

pub(super) fn merge_bg_task_info(
    prev: Option<&BackgroundTaskInfo>,
    incoming: BackgroundTaskInfo,
) -> BackgroundTaskInfo {
    match prev {
        Some(p) => BackgroundTaskInfo {
            task_id: incoming.task_id.or_else(|| p.task_id.clone()),
            label: incoming.label.or_else(|| p.label.clone()),
            log_path: incoming.log_path.or_else(|| p.log_path.clone()),
        },
        None => incoming,
    }
}

pub(super) fn sanitize_bg_task_id(raw: &str) -> String {
    raw.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

pub(super) fn signatures_match(a: &ToolSignature, b: &ToolSignature) -> bool {
    if a.kind == b.kind && !a.target.is_empty() && a.target == b.target {
        return true;
    }
    if a.kind == "shell" && b.kind == "shell" && !a.target.is_empty() && !b.target.is_empty() {
        return a.target.contains(&b.target) || b.target.contains(&a.target);
    }
    false
}

pub(super) fn extract_acp_raw_output_text(raw_out: Option<&Value>) -> Option<String> {
    let o = raw_out?;
    if let Some(s) = o.as_str() {
        return Some(s.to_string());
    }
    o.get("output")
        .or_else(|| o.get("content"))
        .or_else(|| o.get("result"))
        .or_else(|| o.get("error"))
        .and_then(|v| v.as_str())
        .map(ToOwned::to_owned)
}

fn decode_hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn percent_decode_utf8(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out: Vec<u8> = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (
                decode_hex_nibble(bytes[i + 1]),
                decode_hex_nibble(bytes[i + 2]),
            )
        {
            out.push((hi << 4) | lo);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into_owned())
}

fn is_windows_drive_path(s: &str) -> bool {
    let bytes = s.as_bytes();
    bytes.len() >= 2
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && (bytes.len() == 2 || bytes[2] == b'/' || bytes[2] == b'\\')
}

/// Decode an RFC 8089 `file://` URI (or raw/quoted local path) into a native path string:
/// - `file:///C:/Users/Alice%20Smith/log.txt` -> `C:\Users\Alice Smith\log.txt`
/// - `file:///C%3A/Users/Alice%20Smith/log.txt` -> `C:\Users\Alice Smith\log.txt`
/// - `file://localhost/C:/Users/Alice/log.txt` -> `C:\Users\Alice\log.txt`
/// - `file://server/share/dir/log.txt` -> `\\server\share\dir\log.txt`
/// - `file:////server/share/dir/log.txt` -> `\\server\share\dir\log.txt`
/// - `file:///tmp/task-1290.log` -> `/tmp/task-1290.log`
pub(super) fn decode_file_uri_to_path(raw: &str) -> Option<String> {
    let trimmed = raw
        .trim()
        .trim_matches('"')
        .trim_matches('\'')
        .trim_end_matches('.');
    if trimmed.is_empty() {
        return None;
    }

    if trimmed.len() >= 7
        && trimmed
            .get(..7)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case("file://"))
    {
        let after_scheme = trimmed.get(7..)?;
        if after_scheme.is_empty() {
            return None;
        }
        // RFC 8089 4-slash UNC form: `file:////server/share/dir/log.txt`
        if let Some(unc_tail) = after_scheme.strip_prefix("//") {
            let clean_tail = unc_tail.trim_start_matches('/');
            if clean_tail.is_empty() {
                return None;
            }
            let decoded = percent_decode_utf8(clean_tail);
            return Some(format!(r"\\{}", decoded.replace('/', r"\")));
        }
        // Local authority omitted: `file:///...`
        if after_scheme.starts_with('/') {
            let decoded = percent_decode_utf8(after_scheme);
            if let Some(after_slash) = decoded.strip_prefix('/')
                && is_windows_drive_path(after_slash)
            {
                return Some(after_slash.replace('/', r"\"));
            }
            return Some(decoded);
        }
        // Explicit `localhost` authority: `file://localhost/...`
        if after_scheme.len() >= 10
            && after_scheme
                .get(..9)
                .is_some_and(|prefix| prefix.eq_ignore_ascii_case("localhost"))
            && after_scheme.as_bytes()[9] == b'/'
        {
            let local_path = after_scheme.get(9..)?;
            let decoded = percent_decode_utf8(local_path);
            if let Some(after_slash) = decoded.strip_prefix('/')
                && is_windows_drive_path(after_slash)
            {
                return Some(after_slash.replace('/', r"\"));
            }
            return Some(decoded);
        }
        // Informal Windows drive URI without 3rd slash: `file://C:/...` or `file://C:\...`
        let decoded = percent_decode_utf8(after_scheme);
        if is_windows_drive_path(&decoded) {
            return Some(decoded.replace('/', r"\"));
        }
        // RFC 8089 remote authority UNC path: `file://server/share/dir/log.txt`
        if decoded.contains('/') || decoded.contains('\\') {
            return Some(format!(r"\\{}", decoded.replace('/', r"\")));
        }
        return Some(decoded);
    }

    Some(trimmed.to_string())
}

fn extract_log_path_from_marker_rest(rest: &str) -> Option<String> {
    let trimmed = rest.trim_start();
    if trimmed.is_empty() {
        return None;
    }
    let line_only = trimmed.split(['\r', '\n']).next().unwrap_or("").trim();
    if line_only.is_empty() {
        return None;
    }

    // Quoted URI or path: preserves spaces verbatim inside matching quotes.
    if let Some(quote) = line_only.chars().next().filter(|c| *c == '"' || *c == '\'') {
        let inner = &line_only[quote.len_utf8()..];
        let token = inner.split(quote).next().unwrap_or("").trim();
        return decode_file_uri_to_path(token);
    }

    // Check whether this is an unquoted `file://` URI (possibly containing unencoded Windows spaces).
    if line_only.len() >= 7
        && line_only
            .get(..7)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case("file://"))
    {
        let up_to_delim = line_only
            .split(['"', '\'', ')'])
            .next()
            .unwrap_or("")
            .trim()
            .trim_end_matches('.');
        let after_scheme = up_to_delim.get(7..)?;
        let is_windows_unencoded_uri = !up_to_delim.contains("%20")
            && (after_scheme
                .strip_prefix('/')
                .is_some_and(is_windows_drive_path)
                || is_windows_drive_path(after_scheme)
                || after_scheme.starts_with("//")
                || (!after_scheme.starts_with('/') && after_scheme.contains('/')));
        let token = if is_windows_unencoded_uri {
            up_to_delim
        } else {
            up_to_delim
                .split(char::is_whitespace)
                .next()
                .unwrap_or("")
                .trim_end_matches('.')
        };
        return decode_file_uri_to_path(token);
    }

    // Raw filesystem path without `file://` scheme (e.g. `C:\Users\Alice Smith\task.log` or `/tmp/a.log`).
    let up_to_delim = line_only
        .split(['"', '\'', ')'])
        .next()
        .unwrap_or("")
        .trim()
        .trim_end_matches('.');
    if is_windows_drive_path(up_to_delim) || up_to_delim.starts_with(r"\\") {
        return decode_file_uri_to_path(up_to_delim);
    }
    let token = up_to_delim
        .split(char::is_whitespace)
        .next()
        .unwrap_or("")
        .trim_end_matches('.');
    decode_file_uri_to_path(token)
}

pub(super) fn extract_log_path_from_text(text: &str) -> Option<String> {
    for marker in ["Task logs are available at:", "Log:"] {
        if let Some(idx) = text.find(marker) {
            let rest = &text[idx + marker.len()..];
            if let Some(decoded) = extract_log_path_from_marker_rest(rest) {
                return Some(decoded);
            }
        }
    }
    None
}

pub(super) fn parse_bg_task_started(
    text: &str,
    expected_session_id: &str,
) -> Option<(String, Option<String>, Option<String>)> {
    let expected_session = expected_session_id.trim();
    if expected_session.is_empty() {
        return None;
    }
    const MARKER: &str = "Tool is running as a background task with task id:";

    // Anchor strictly to the top metadata header emitted by `agy` when a tool transitions to a
    // background task: only leading blank lines and `Created At:` lines may precede the marker
    // at column 0. Completed tool outputs (`Completed At:`, `Command exited with code`,
    // `Showing lines `, `Command output:`), source code, or JSON quotes are immediately rejected.
    let mut lines = text.lines().enumerate();
    let mut marker_rest: Option<&str> = None;
    let mut marker_idx: usize = 0;

    for (idx, raw_line) in lines.by_ref() {
        let line = raw_line.trim_end_matches('\r');
        if line.trim().is_empty() {
            if idx >= 4 {
                return None;
            }
            continue;
        }
        if line.starts_with("Created At:") {
            if idx >= 4 {
                return None;
            }
            continue;
        }
        if let Some(rest) = line.strip_prefix(MARKER) {
            marker_rest = Some(rest);
            marker_idx = idx;
        }
        break;
    }

    let rest = marker_rest?.trim();
    let task_id = rest.trim_end_matches('.');
    if task_id.is_empty()
        || !task_id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '/' | ':' | '.'))
    {
        return None;
    }

    // Strict session ownership check: reject foreign session task IDs and test literals.
    let expected_prefix = format!("{expected_session}/");
    if !task_id.starts_with(&expected_prefix) || task_id.len() <= expected_prefix.len() {
        return None;
    }

    // Extract optional metadata headers immediately following the marker, stopping before `Log output:`.
    let mut description: Option<String> = None;
    let mut log_path: Option<String> = None;
    for (idx, raw_line) in lines {
        if idx > marker_idx + 10 {
            break;
        }
        let line = raw_line.trim_end_matches('\r');
        if line.starts_with("Log output:") {
            break;
        }
        if description.is_none()
            && let Some(desc) = line.strip_prefix("Task Description:")
        {
            let trimmed = desc.trim();
            if !trimmed.is_empty() {
                description = Some(truncate_preview(trimmed, 240));
            }
        } else if log_path.is_none() {
            for log_marker in ["Task logs are available at:", "Log:"] {
                if let Some(lp) = line.strip_prefix(log_marker) {
                    if let Some(decoded) = extract_log_path_from_marker_rest(lp) {
                        log_path = Some(decoded);
                    }
                    break;
                }
            }
        }
    }

    Some((task_id.to_string(), description, log_path))
}

pub(super) fn is_transcript_compact_user_input(content: &str) -> bool {
    let candidate = if let Some(start) = content.find("<USER_REQUEST>") {
        let after = &content[start + "<USER_REQUEST>".len()..];
        match after.find("</USER_REQUEST>") {
            Some(end) => &after[..end],
            None => after,
        }
    } else {
        content
    };
    orbit_protocol::is_compaction_command(candidate, &[])
}

pub(super) fn is_system_message_step(step_type: &str, content: &str) -> bool {
    if step_type == "SYSTEM_MESSAGE" {
        return true;
    }
    // Never treat tool results (`GENERIC`), planner replies, user inputs, checkpoints, or API
    // errors as system wakeup messages just because their body quotes `<SYSTEM_MESSAGE>`.
    if matches!(
        step_type,
        "GENERIC" | "PLANNER_RESPONSE" | "USER_INPUT" | "CHECKPOINT" | "ERROR_MESSAGE"
    ) {
        return false;
    }
    for raw_line in content.lines().take(4) {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() || trimmed.starts_with("Created At:") {
            continue;
        }
        return trimmed.starts_with("<SYSTEM_MESSAGE>");
    }
    false
}

pub(super) fn parse_bg_task_completed_or_canceled(
    text: &str,
) -> Vec<(String, bool, Option<String>)> {
    let mut out = Vec::new();
    let log_path = extract_log_path_from_text(text);
    let mut cursor = text;
    while let Some(idx) = cursor.find("Task id \"") {
        let after = &cursor[idx + "Task id \"".len()..];
        let Some(end_q) = after.find('"') else {
            break;
        };
        let task_id = after[..end_q].trim().to_string();
        let tail = &after[end_q + 1..];
        let trimmed_tail = tail.trim_start();
        if trimmed_tail.starts_with("finished") && !task_id.is_empty() {
            out.push((task_id, false, log_path.clone()));
        } else if (trimmed_tail.starts_with("was canceled")
            || trimmed_tail.starts_with("was cancelled"))
            && !task_id.is_empty()
        {
            out.push((task_id, true, log_path.clone()));
        }
        cursor = tail;
    }
    out
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct SystemMessageEntry {
    pub(super) sender: String,
    pub(super) first_line_content: String,
}

/// Extracts `sender=<id>` and its first-line `content=` payload from Antigravity `[Message]` lines, e.g.:
/// `[Message] timestamp=2026-11-20T10:18:46Z sender=e17d47cc-.../task-46 priority=MESSAGE_PRIORITY_HIGH content=...`
pub(super) fn parse_system_message_entries(text: &str) -> Vec<SystemMessageEntry> {
    let mut out = Vec::new();
    for raw_line in text.lines() {
        let line = raw_line.trim_start();
        if !line.starts_with("[Message]") {
            continue;
        }
        if let Some(idx) = line.find("sender=") {
            let rest = &line[idx + "sender=".len()..];
            let token = rest
                .split(|c: char| c.is_ascii_whitespace())
                .next()
                .unwrap_or("")
                .trim_matches(|c: char| matches!(c, '"' | '\'' | ',' | ';'));
            if !token.is_empty()
                && token
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '/' | ':' | '.'))
            {
                let first_line_content = line
                    .find("content=")
                    .map(|cidx| line[cidx + "content=".len()..].trim().to_string())
                    .unwrap_or_default();
                out.push(SystemMessageEntry {
                    sender: token.to_string(),
                    first_line_content,
                });
            }
        }
    }
    out
}

/// Returns true for non-terminal progress alerts (such as `run_command` `NotificationTimeoutSeconds`
/// wakeups) that reuse `sender=<session_id>/task-XX` while the background task is still running.
pub(super) fn is_non_terminal_bg_progress_message(first_line_content: &str) -> bool {
    let lower = first_line_content.trim().to_ascii_lowercase();
    lower.starts_with("background command is still running")
        || lower.starts_with("command is still running")
        || lower.starts_with("background task is still running")
        || (lower.starts_with("task id \"") && lower.contains(" is still running"))
}

/// Distinguishes recurring `Cron:` schedules from one-shot `Timer:` schedules or background shells.
pub(super) fn is_recurring_bg_task_description(desc: Option<&str>) -> bool {
    let Some(trimmed) = desc.map(str::trim).filter(|s| !s.is_empty()) else {
        return false;
    };
    let lower = trimmed.to_ascii_lowercase();
    lower.starts_with("cron:") || lower.starts_with("recurring:")
}

pub(super) fn is_schedule_bg_task_description(desc: Option<&str>) -> bool {
    let Some(trimmed) = desc.map(str::trim).filter(|s| !s.is_empty()) else {
        return false;
    };
    let lower = trimmed.to_ascii_lowercase();
    lower.starts_with("timer:") || lower.starts_with("cron:") || lower.starts_with("recurring:")
}

/// Parses one-shot timer duration from Antigravity `Task Description:` lines such as
/// `Timer: 8m, Prompt: ...`, `Timer: 90s, ...`, `Timer: 1h30m, ...`.
pub(super) fn parse_timer_duration_secs(desc: &str) -> Option<u64> {
    let trimmed = desc.trim();
    let lower = trimmed.to_ascii_lowercase();
    let after = lower.strip_prefix("timer:")?.trim_start();
    let token = after
        .split(|c: char| c == ',' || c.is_ascii_whitespace())
        .next()
        .unwrap_or("")
        .trim();
    if token.is_empty() {
        return None;
    }
    let mut total: u64 = 0;
    let mut num: u64 = 0;
    let mut has_digit = false;
    let mut matched_unit = false;
    for ch in token.chars() {
        if let Some(d) = ch.to_digit(10) {
            num = num.saturating_mul(10).saturating_add(u64::from(d));
            has_digit = true;
        } else if has_digit {
            let mult = match ch {
                'h' => 3600,
                'm' => 60,
                's' => 1,
                _ => return None,
            };
            total = total.saturating_add(num.saturating_mul(mult));
            num = 0;
            has_digit = false;
            matched_unit = true;
        } else {
            return None;
        }
    }
    if has_digit && !matched_unit {
        total = num;
        matched_unit = true;
    } else if has_digit {
        return None;
    }
    (matched_unit && total > 0).then_some(total)
}

pub(super) fn parse_step_created_at(step: &Value, content: &str) -> Option<DateTime<Utc>> {
    if let Some(raw) = step.get("created_at").and_then(|v| v.as_str())
        && let Ok(dt) = DateTime::parse_from_rfc3339(raw.trim())
    {
        return Some(dt.with_timezone(&Utc));
    }
    for line in content.lines().take(4) {
        if let Some(rest) = line.trim_end_matches('\r').strip_prefix("Created At:")
            && let Ok(dt) = DateTime::parse_from_rfc3339(rest.trim())
        {
            return Some(dt.with_timezone(&Utc));
        }
    }
    None
}

pub(super) fn compute_timer_expires_at(
    is_recurring: bool,
    duration_secs: Option<u64>,
    desc: Option<&str>,
    created_at: Option<DateTime<Utc>>,
) -> Option<DateTime<Utc>> {
    if is_recurring {
        return None;
    }
    let secs = duration_secs.or_else(|| desc.and_then(parse_timer_duration_secs))?;
    let started = created_at?;
    let secs_i64 = i64::try_from(secs).ok()?;
    started.checked_add_signed(chrono::Duration::seconds(secs_i64))
}

/// Skips leading blank / `Created At:` / `Completed At:` headers on Antigravity `GENERIC` tool outputs.
pub(super) fn body_lines_after_agy_headers(text: &str) -> Vec<&str> {
    let mut iter = text.lines().peekable();
    let mut skipped = 0usize;
    while let Some(&raw) = iter.peek() {
        let line = raw.trim_end_matches('\r');
        if skipped < 8
            && (line.trim().is_empty()
                || line.starts_with("Created At:")
                || line.starts_with("Completed At:"))
        {
            iter.next();
            skipped += 1;
        } else {
            break;
        }
    }
    iter.map(|l| l.trim_end_matches('\r')).collect()
}

/// Parses `manage_task(Action: "kill")` output:
/// `Task "<session_id>/task-XX" cancelled.` (or `canceled.`).
pub(super) fn parse_manage_task_cancelled(text: &str, expected_session_id: &str) -> Vec<String> {
    let expected_session = expected_session_id.trim();
    if expected_session.is_empty() {
        return Vec::new();
    }
    let prefix = format!("{expected_session}/");
    let mut out = Vec::new();
    for line in body_lines_after_agy_headers(text).into_iter().take(4) {
        let trimmed = line.trim();
        if let Some(after) = trimmed.strip_prefix("Task \"")
            && let Some(end_q) = after.find('"')
        {
            let tid = after[..end_q].trim();
            let tail = after[end_q + 1..].trim().to_ascii_lowercase();
            if tid.starts_with(&prefix)
                && tid.len() > prefix.len()
                && (tail.starts_with("cancelled")
                    || tail.starts_with("canceled")
                    || tail.starts_with("killed")
                    || tail.starts_with("stopped"))
            {
                out.push(tid.to_string());
            }
        }
    }
    out
}

/// Detects authoritative `manage_task(Action: "list")` empty output.
pub(super) fn is_no_background_tasks_running_output(text: &str) -> bool {
    let body = body_lines_after_agy_headers(text);
    body.first()
        .is_some_and(|l| l.trim() == "No background tasks are currently running.")
}

/// Parses terminal status from `manage_task(Action: "status")`:
/// `Task: <session_id>/task-XX` followed by `Status: COMPLETED|FAILED|CANCELLED|...`.
pub(super) fn parse_manage_task_terminal_status(
    text: &str,
    expected_session_id: &str,
) -> Option<(String, bool)> {
    let expected_session = expected_session_id.trim();
    if expected_session.is_empty() {
        return None;
    }
    let prefix = format!("{expected_session}/");
    let body = body_lines_after_agy_headers(text);
    let task_line = body.first()?.trim();
    let tid = task_line.strip_prefix("Task:")?.trim();
    if !tid.starts_with(&prefix) || tid.len() <= prefix.len() {
        return None;
    }
    let status_line = body
        .iter()
        .skip(1)
        .take(3)
        .find_map(|l| l.trim().strip_prefix("Status:"))?
        .trim()
        .to_ascii_uppercase();
    if matches!(status_line.as_str(), "RUNNING" | "PENDING" | "STARTING") {
        return None;
    }
    let canceled_or_failed = matches!(
        status_line.as_str(),
        "FAILED" | "ERROR" | "CANCELLED" | "CANCELED" | "KILLED" | "STOPPED" | "TIMED_OUT"
    );
    Some((tid.to_string(), canceled_or_failed))
}

/// Strictly classifies subagent launch tools (`invoke_subagent` / `spawn_subagent`),
/// explicitly excluding management tools like `manage_subagents` or `define_subagent`.
pub(super) fn is_subagent_launch_tool(name_or_title: &str, args_or_raw_in: Option<&Value>) -> bool {
    let lower = name_or_title.trim().to_ascii_lowercase();
    let clean = lower.strip_prefix("run ").unwrap_or(&lower).trim();
    if clean.contains("manage_subagent")
        || clean.contains("define_subagent")
        || clean.contains("list_subagent")
        || clean.contains("kill_subagent")
        || clean.contains("send_message")
    {
        return false;
    }
    if clean == "invoke_subagent"
        || clean == "spawn_subagent"
        || clean == "invoke subagent"
        || clean == "spawn subagent"
        || clean.starts_with("invoke_subagent ")
        || clean.starts_with("spawn_subagent ")
        || clean.starts_with("invoke subagent ")
        || clean.starts_with("spawn subagent ")
    {
        return true;
    }
    if let Some(obj) = args_or_raw_in {
        let has_prompt = obj.get("Prompt").or_else(|| obj.get("prompt")).is_some();
        let has_role = obj
            .get("Role")
            .or_else(|| obj.get("TypeName"))
            .or_else(|| obj.get("role"))
            .is_some();
        if has_prompt && has_role {
            return true;
        }
    }
    false
}

/// Extracts `conversationId` from either structured JSON (`rawOutput.conversationId`)
/// or plain text output containing `"conversationId": "<uuid>"` (Antigravity `invoke_subagent` output).
pub(super) fn extract_subagent_conversation_id(
    raw_out: Option<&Value>,
    text_fallback: Option<&str>,
) -> Option<String> {
    if let Some(o) = raw_out
        && let Some(id) = o
            .get("conversationId")
            .or_else(|| o.get("conversation_id"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
    {
        return Some(id.to_string());
    }
    let extracted_text = extract_acp_raw_output_text(raw_out);
    let candidate_text = text_fallback.or(extracted_text.as_deref())?;
    for key in ["\"conversationId\"", "\"conversation_id\""] {
        if let Some(pos) = candidate_text.find(key) {
            let after_key = candidate_text[pos + key.len()..].trim_start();
            let Some(after_colon) = after_key.strip_prefix(':') else {
                continue;
            };
            let after_ws = after_colon.trim_start();
            let Some(after_quote) = after_ws.strip_prefix('"') else {
                continue;
            };
            let Some(end_quote) = after_quote.find('"') else {
                continue;
            };
            let id = after_quote[..end_quote].trim();
            if !id.is_empty()
                && id
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
            {
                return Some(id.to_string());
            }
        }
    }
    for key in [
        "conversationId=",
        "conversation_id=",
        "conversationId:",
        "conversation_id:",
    ] {
        if let Some(pos) = candidate_text.find(key) {
            let after = candidate_text[pos + key.len()..]
                .trim_start()
                .trim_start_matches(['"', '\'']);
            let id: String = after
                .chars()
                .take_while(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
                .collect();
            if !id.is_empty() {
                return Some(id);
            }
        }
    }
    None
}

pub(super) fn acp_output_indicates_bg_completion(
    raw_out: Option<&Value>,
    raw_output_text: Option<&str>,
) -> bool {
    if raw_out.and_then(|o| o.get("exitCode")).is_some() {
        return true;
    }
    if let Some(text) = raw_output_text
        && (!parse_bg_task_completed_or_canceled(text).is_empty()
            || text.contains("Command exited with code ")
            || is_signal_termination_text(text))
    {
        return true;
    }
    false
}

pub(super) fn is_signal_termination_text(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    lower.contains("command was terminated by signal or canceled")
        || lower.contains("terminated by signal")
        || lower.contains("tool execution was canceled")
        || lower.contains("killed by signal")
        || lower.contains("sigkill")
        || lower.contains("sigterm")
}

pub(super) fn detect_acp_signal_cancel(
    call_id: &str,
    status: ToolCallStatus,
    raw_output: Option<&str>,
    bg_tracker: &mut BackgroundTaskTracker,
) -> Option<AcpSignalCancelEvent> {
    if status != ToolCallStatus::Failed {
        return None;
    }
    let out_str = raw_output?;
    if !is_signal_termination_text(out_str) {
        return None;
    }
    let tracked = bg_tracker.remove_by_call_id(call_id);
    let task_id = tracked
        .as_ref()
        .map(|t| t.task_id.clone())
        .or_else(|| {
            parse_bg_task_completed_or_canceled(out_str)
                .into_iter()
                .next()
                .map(|(id, _, _)| id)
        })
        .unwrap_or_else(|| call_id.to_string());
    let log_path = extract_log_path_from_text(out_str)
        .or_else(|| tracked.as_ref().and_then(|t| t.log_path.clone()));
    let output_tail = log_path
        .as_deref()
        .and_then(|p| read_log_tail(Path::new(p), 1500))
        .or_else(|| Some(truncate_preview(out_str.trim(), 1200)));
    Some(AcpSignalCancelEvent {
        task_id,
        reason: truncate_preview(out_str.trim(), 300),
        log_path,
        output_tail,
    })
}

pub(super) async fn read_log_tail_async(
    path: PathBuf,
    max_chars: usize,
    workspace: PathBuf,
    provider: PathBuf,
) -> Option<String> {
    tokio::task::spawn_blocking(move || {
        read_log_tail_under(&path, max_chars, &[workspace, provider])
    })
    .await
    .ok()
    .flatten()
}

pub(super) fn read_log_tail(path: &Path, max_chars: usize) -> Option<String> {
    read_log_tail_under(path, max_chars, &[])
}

// The daemon owns cap-std and supplies its descriptor-relative opener at bootstrap.
// Embedded consumers without an opener fail closed.
type LogOpener = fn(&Path, &Path) -> Option<std::fs::File>;
static LOG_OPENER: std::sync::OnceLock<LogOpener> = std::sync::OnceLock::new();
pub fn install_log_opener(opener: LogOpener) {
    let _ = LOG_OPENER.set(opener);
}

#[cfg(test)]
pub(super) fn pin_test_log(path: &Path) -> std::io::Result<()> {
    // Unit fixtures inject an already-open descriptor. The production capability
    // implementation is exercised in orbit-daemon's plugin IO tests.
    thread_local! {
        static FIXTURE:std::cell::RefCell<Option<(PathBuf,std::fs::File)>>=const{std::cell::RefCell::new(None)};
    }
    let file = std::fs::File::open(path)?;
    FIXTURE.set(Some((path.to_owned(), file)));
    install_log_opener(|root, relative| {
        FIXTURE.with_borrow(|entry| {
            let (path, file) = entry.as_ref()?;
            if root.join(relative) != *path {
                return None;
            }
            file.try_clone().ok()
        })
    });
    Ok(())
}

fn read_log_tail_under(path: &Path, max_chars: usize, extra_roots: &[PathBuf]) -> Option<String> {
    let decoded_storage: Option<PathBuf> = path
        .to_str()
        .filter(|s| {
            s.len() >= 7
                && s.get(..7)
                    .is_some_and(|prefix| prefix.eq_ignore_ascii_case("file://"))
        })
        .and_then(decode_file_uri_to_path)
        .map(PathBuf::from);
    let effective_path = decoded_storage.as_deref().unwrap_or(path);
    use std::io::{Read, Seek, SeekFrom};
    // URI decoding for display also supports UNC. Never probe a network path for auto-tail.
    let raw = effective_path.to_str()?;
    if raw.replace('\\', "/").starts_with("//")
        || !effective_path.is_absolute()
        || effective_path
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
        || !effective_path
            .extension()?
            .to_str()?
            .eq_ignore_ascii_case("log")
    {
        return None;
    }
    let mut roots = vec![std::env::temp_dir()];
    if let Some(home) = std::env::var_os(if cfg!(windows) { "USERPROFILE" } else { "HOME" }) {
        roots.push(PathBuf::from(home).join(".gemini/antigravity"));
    }
    let root = roots
        .iter()
        .chain(extra_roots)
        .find(|r| r.is_absolute() && r.parent().is_some() && effective_path.starts_with(r))?;
    let relative = effective_path.strip_prefix(root).ok()?;
    for part in relative.components() {
        let std::path::Component::Normal(name) = part else {
            return None;
        };
        if name.to_str()?.contains(':') {
            return None;
        }
    }
    let mut file = LOG_OPENER.get()?(root, relative)?;
    let meta = file.metadata().ok()?;
    if !meta.is_file() {
        return None;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if meta.nlink() != 1 {
            return None;
        }
    }
    let limit = max_chars.saturating_mul(4).clamp(4096, 256 * 1024) as u64;
    let offset = meta.len().saturating_sub(limit);
    file.seek(SeekFrom::Start(offset)).ok()?;
    let mut bytes = Vec::new();
    file.take(limit).read_to_end(&mut bytes).ok()?;
    let content = String::from_utf8_lossy(&bytes);
    let trimmed = content.trim();
    if trimmed.is_empty() {
        return None;
    }
    let chars: Vec<char> = trimmed.chars().collect();
    if chars.len() <= max_chars {
        Some(trimmed.to_string())
    } else {
        let tail: String = chars[chars.len() - max_chars..].iter().collect();
        Some(format!("...[truncated]...\n{tail}"))
    }
}

pub(super) fn build_self_heal_prompt(heal: &PendingSelfHeal, attempt: u32) -> String {
    let mut parts = vec![format!(
        "[Orbit Self-Healing Wakeup #{attempt}/{MAX_CONSECUTIVE_SELF_HEALS}]\n\
         Background task `{}` terminated unexpectedly due to an OS signal (NOT canceled by the user).\n\
         Reason: {}",
        heal.task_id, heal.reason
    )];
    if let Some(ref lp) = heal.log_path {
        parts.push(format!("Task log file: `{lp}`"));
    }
    if let Some(ref tail) = heal.output_tail
        && !tail.trim().is_empty()
    {
        parts.push(format!("Last task output:\n```\n{}\n```", tail.trim()));
    }
    parts.push(
        "Please inspect the output/log above, identify what caused the signal interruption (if applicable), and continue your remaining unfinished work."
            .to_string(),
    );
    parts.join("\n\n")
}

/// Split provider-injected runtime warning lines (e.g. `\n⚠ API error (attempt 1): ...` or
/// `\n⚠ The stream was interrupted...`) out of an ACP `agent_message_chunk` so they surface as
/// visible `Notice` alerts rather than getting merged/folded as assistant prose.
pub(super) fn split_acp_runtime_warnings(chunk: &str) -> (Vec<String>, String) {
    if !chunk.contains('⚠') {
        return (Vec::new(), chunk.to_string());
    }

    let mut warnings = Vec::new();
    let mut kept_lines = Vec::new();

    for segment in chunk.split_inclusive('\n') {
        let trimmed = segment.trim();
        if let Some(rest) = trimmed.strip_prefix('⚠') {
            let clean = rest.trim();
            if is_acp_runtime_warning_body(clean) {
                warnings.push(clean.to_string());
                continue;
            }
        }
        kept_lines.push(segment);
    }

    if warnings.is_empty() {
        return (Vec::new(), chunk.to_string());
    }

    let kept = kept_lines.concat();
    if kept.trim().is_empty() {
        (warnings, String::new())
    } else {
        (warnings, kept)
    }
}

pub(super) fn is_acp_runtime_warning_body(body: &str) -> bool {
    orbit_protocol::is_provider_runtime_warning_body(body)
}

/// Unwrap double-encoded JSON string arguments emitted in `transcript.jsonl` `tool_calls[].args`.
pub(super) fn unquote_transcript_arg(val: &Value) -> Option<String> {
    if let Some(s) = val.as_str() {
        let trimmed = s.trim();
        if trimmed.starts_with('"')
            && trimmed.ends_with('"')
            && trimmed.len() >= 2
            && let Ok(parsed) = serde_json::from_str::<String>(trimmed)
        {
            return Some(parsed);
        }
        return Some(s.to_string());
    }
    if val.is_number() || val.is_boolean() {
        return Some(val.to_string());
    }
    None
}

pub(super) fn transcript_arg_str(args: Option<&Value>, keys: &[&str]) -> Option<String> {
    let obj = args?.as_object()?;
    for key in keys {
        if let Some(val) = obj.get(*key).and_then(unquote_transcript_arg)
            && !val.trim().is_empty()
        {
            return Some(val);
        }
    }
    None
}

pub(super) fn transcript_arg_u32(args: Option<&Value>, keys: &[&str]) -> Option<u32> {
    let obj = args?.as_object()?;
    for key in keys {
        if let Some(v) = obj.get(*key) {
            if let Some(n) = v.as_u64() {
                return u32::try_from(n).ok();
            }
            if let Some(s) = unquote_transcript_arg(v)
                && let Ok(n) = s.trim().parse::<u32>()
            {
                return Some(n);
            }
        }
    }
    None
}

pub(super) fn transcript_arg_bool(args: Option<&Value>, keys: &[&str]) -> Option<bool> {
    let obj = args?.as_object()?;
    for key in keys {
        if let Some(v) = obj.get(*key) {
            if let Some(b) = v.as_bool() {
                return Some(b);
            }
            if let Some(s) = unquote_transcript_arg(v) {
                match s.trim().to_ascii_lowercase().as_str() {
                    "true" | "1" | "yes" => return Some(true),
                    "false" | "0" | "no" => return Some(false),
                    _ => {}
                }
            }
        }
    }
    None
}

pub(super) fn map_transcript_tool_detail(tool_name: &str, args: Option<&Value>) -> ToolCallDetail {
    let lower = tool_name.to_ascii_lowercase();

    if matches!(
        lower.as_str(),
        "run_command" | "execute_command" | "bash" | "shell" | "terminal"
    ) {
        let cmd = transcript_arg_str(args, &["CommandLine", "command", "cmd"])
            .unwrap_or_else(|| tool_name.to_string());
        let cwd = transcript_arg_str(args, &["Cwd", "cwd"]);
        return ToolCallDetail::Shell {
            command: cmd,
            cwd,
            exit_code: None,
            output_preview: None,
        };
    }

    if matches!(lower.as_str(), "read_file" | "view_file" | "open_file") {
        let path = transcript_arg_str(args, &["Path", "AbsolutePath", "file_path", "path"])
            .unwrap_or_else(|| tool_name.to_string());
        let start_line = transcript_arg_u32(args, &["StartLine", "start_line", "offset"]);
        let end_line = transcript_arg_u32(args, &["EndLine", "end_line"]);
        return ToolCallDetail::FileRead {
            path,
            start_line,
            end_line,
        };
    }

    if matches!(
        lower.as_str(),
        "edit_file"
            | "write_file"
            | "replace_file_content"
            | "multi_replace_file_content"
            | "write_to_file"
    ) {
        let path = transcript_arg_str(args, &["Path", "TargetFile", "file_path", "path"])
            .unwrap_or_else(|| tool_name.to_string());
        let unified_diff = match (
            transcript_arg_str(args, &["Target", "old_string"]),
            transcript_arg_str(args, &["Replacement", "new_string", "Content"]),
        ) {
            (Some(old_t), Some(new_t)) => crate::build_compact_unified_diff(&path, &old_t, &new_t),
            (None, Some(new_t)) if lower.starts_with("write") => {
                crate::build_compact_unified_diff(&path, "", &new_t)
            }
            _ => None,
        };
        return ToolCallDetail::FileEdit { path, unified_diff };
    }

    if matches!(
        lower.as_str(),
        "search_web" | "grep_search" | "find_by_name" | "grep" | "glob" | "search"
    ) {
        let query = transcript_arg_str(args, &["query", "Query", "Pattern", "pattern"])
            .unwrap_or_else(|| tool_name.to_string());
        let scope = transcript_arg_str(
            args,
            &["domain", "SearchPath", "SearchDirectory", "path", "scope"],
        );
        return ToolCallDetail::Search { query, scope };
    }

    if crate::managed_dispatch::is_launch_call(tool_name, args) {
        return crate::managed_dispatch::detail_for_call(
            tool_name,
            args.unwrap_or(&Value::Null),
            &Value::Null,
            None,
        );
    }

    if is_subagent_launch_tool(tool_name, args) {
        let role = transcript_arg_str(args, &["Role", "TypeName", "role"])
            .unwrap_or_else(|| "Subagent".into());
        let prompt = transcript_arg_str(args, &["Prompt", "prompt"]).unwrap_or_default();
        let model = transcript_arg_str(args, &["Model", "model"])
            .filter(|m| !m.eq_ignore_ascii_case("inherit") && !m.eq_ignore_ascii_case("default"));
        return ToolCallDetail::Subagent {
            child_agent_id: None,
            role,
            prompt_preview: truncate_preview(&prompt, 240),
            provider: Some(orbit_protocol::ProviderKind::Antigravity),
            model,
            error_preview: None,
        };
    }

    if let Some(orbit_generic) =
        crate::managed_dispatch::generic_orbit_mcp_detail(tool_name, args, None, Some(400))
    {
        return orbit_generic;
    }

    ToolCallDetail::Generic {
        tool_name: tool_name.to_string(),
        arguments_json: args
            .map(|v| truncate_preview(&v.to_string(), 400))
            .unwrap_or_default(),
    }
}

pub(super) fn attach_transcript_tool_result(
    mut detail: ToolCallDetail,
    content: &str,
) -> ToolCallDetail {
    let preview = (!content.trim().is_empty()).then(|| truncate_preview(content.trim(), 800));
    match &mut detail {
        ToolCallDetail::Shell {
            output_preview,
            exit_code,
            ..
        } => {
            if preview.is_some() {
                *output_preview = preview;
            }
            if let Some(code_line) = content
                .lines()
                .find(|l| l.starts_with("Command exited with code "))
                && let Some(num_str) = code_line
                    .strip_prefix("Command exited with code ")
                    .map(|s| s.trim_end_matches('.').trim())
                && let Ok(code) = num_str.parse::<i32>()
            {
                *exit_code = Some(code);
            }
        }
        ToolCallDetail::Subagent { child_agent_id, .. } => {
            if child_agent_id.is_none() {
                *child_agent_id = crate::managed_dispatch::child_id(&Value::String(content.into()))
                    .or_else(|| extract_subagent_conversation_id(None, Some(content)));
            }
        }
        ToolCallDetail::Generic { arguments_json, .. } => {
            if arguments_json.is_empty()
                && let Some(p) = preview
            {
                *arguments_json = p;
            }
        }
        _ => {}
    }
    detail
}

#[derive(Debug, Clone)]
pub(super) enum PendingTranscriptToolMeta {
    Other,
    Shell {
        command: Option<String>,
        is_daemon: bool,
    },
    Subagent {
        role: String,
        prompt_preview: String,
    },
    Schedule {
        is_cron: bool,
        cron_expr: Option<String>,
        duration_secs: Option<u64>,
        timer_condition: Option<String>,
        prompt: Option<String>,
    },
    ManageTask {
        action: String,
        task_id: Option<String>,
    },
    ManageSubagents {
        action: String,
        ids: Vec<String>,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum TranscriptBgTaskKind {
    OneShotTimer,
    RecurringCron,
    CommandOrOther,
}

#[derive(Debug, Clone)]
pub(super) struct ActiveTranscriptBgTask {
    pub(super) kind: TranscriptBgTaskKind,
    pub(super) timer_condition: Option<String>,
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub(super) struct AgyTurnUsageAccumulator {
    pub(super) input_tokens: u64,
    pub(super) output_tokens: u64,
    pub(super) cache_read_tokens: u64,
    pub(super) cache_write_tokens: u64,
    pub(super) last_call_prompt_tokens: Option<u64>,
    pub(super) inference_steps: u32,
    pub(super) model: Option<String>,
}

pub(super) fn agy_context_window_for_model(model: Option<&str>) -> Option<u64> {
    let m = model.unwrap_or("").trim().to_ascii_lowercase();
    if m.is_empty() {
        None
    } else if m.contains("gemini") {
        if m.contains("1m") || m.contains("[1m]") {
            Some(1_000_000)
        } else {
            Some(512_000)
        }
    } else if m.contains("claude") || m.contains("opus") || m.contains("sonnet") {
        if m.contains("1m") || m.contains("[1m]") {
            Some(1_000_000)
        } else {
            Some(200_000)
        }
    } else if m.contains("gpt-oss") {
        Some(128_000)
    } else {
        None
    }
}

/// Hard upper bound on a single transcript line retained in memory (16 MiB). Lines larger than
/// this are still streamed past their terminating `\n` so `byte_offset` never stalls or OOMs.
const MAX_TRANSCRIPT_LINE_BYTES: usize = 16 * 1024 * 1024;
/// Bounded per-batch byte budget when streaming transcript deltas across `spawn_blocking`.
const ASYNC_TRANSCRIPT_BATCH_MAX_BYTES: usize = 2 * 1024 * 1024;
/// Bounded per-batch line count when streaming transcript deltas across `spawn_blocking`.
const ASYNC_TRANSCRIPT_BATCH_MAX_LINES: usize = 512;
/// Hard capacity bound for seen files in `.system_generated/messages/undelivered/`.
pub(super) const MAX_SEEN_UNDELIVERED_FILES: usize = 2048;

/// Lightweight header-only view used to skip already-seen steps without allocating a full
/// `serde_json::Value` DOM when a transcript re-scans from byte 0.
#[derive(Deserialize)]
struct TranscriptStepHeader<'a> {
    step_index: Option<u64>,
    #[serde(rename = "type")]
    step_type: Option<Cow<'a, str>>,
    status: Option<Cow<'a, str>>,
}

#[derive(Debug, Clone)]
pub(super) enum DeferredTailKind {
    InProgressPlanner { step_idx: u64, thinking: String },
    InProgressCheckpoint,
    InProgressGenericPending,
    IncompleteLine,
}

#[derive(Debug, Clone)]
pub(super) struct DeferredTailState {
    pub(super) path: PathBuf,
    pub(super) file_len: u64,
    pub(super) mtime: Option<SystemTime>,
    pub(super) silent: bool,
    pub(super) wakeup_active: bool,
    pub(super) kind: DeferredTailKind,
}

enum LineStepControl {
    Continue,
    StopDeferred(DeferredTailKind),
}

enum BoundedLineRead {
    Eof,
    IncompleteLine,
    CompleteLine { byte_len: u64, oversized: bool },
}

fn read_bounded_line_bytes<R: BufRead>(
    reader: &mut R,
    out: &mut Vec<u8>,
    max_line_bytes: usize,
) -> std::io::Result<BoundedLineRead> {
    out.clear();
    let mut total_read = 0u64;
    let mut oversized = false;
    loop {
        let avail = reader.fill_buf()?;
        if avail.is_empty() {
            return if total_read == 0 {
                Ok(BoundedLineRead::Eof)
            } else {
                Ok(BoundedLineRead::IncompleteLine)
            };
        }
        if let Some(nl_pos) = avail.iter().position(|&b| b == b'\n') {
            let take = nl_pos + 1;
            if !oversized && out.len().saturating_add(take) <= max_line_bytes {
                out.extend_from_slice(&avail[..take]);
            } else {
                oversized = true;
                out.clear();
            }
            reader.consume(take);
            total_read = total_read.saturating_add(take as u64);
            return Ok(BoundedLineRead::CompleteLine {
                byte_len: total_read,
                oversized,
            });
        }
        let take = avail.len();
        if !oversized && out.len().saturating_add(take) <= max_line_bytes {
            out.extend_from_slice(avail);
        } else {
            oversized = true;
            out.clear();
        }
        reader.consume(take);
        total_read = total_read.saturating_add(take as u64);
    }
}

fn decode_line_utf8_lossy(raw: &[u8]) -> Cow<'_, str> {
    match std::str::from_utf8(raw) {
        Ok(s) => Cow::Borrowed(s),
        Err(_) => String::from_utf8_lossy(raw),
    }
}

fn resolve_active_transcript_path(full_path: &Path, compact_path: &Path) -> Option<PathBuf> {
    if full_path.exists() {
        Some(full_path.to_path_buf())
    } else if compact_path.exists() {
        Some(compact_path.to_path_buf())
    } else {
        None
    }
}

fn open_transcript_at_safe_offset(
    path: &Path,
    mut byte_offset: u64,
) -> Option<(std::fs::File, u64, Option<SystemTime>, u64)> {
    let mut file = std::fs::File::open(path).ok()?;
    let meta = file.metadata().ok()?;
    let file_len = meta.len();
    let file_mtime = meta.modified().ok();
    if file_len < byte_offset {
        byte_offset = 0;
    }
    if byte_offset > 0 {
        if file.seek(SeekFrom::Start(byte_offset - 1)).is_ok() {
            let mut b = [0u8; 1];
            if file.read_exact(&mut b).is_err() || b[0] != b'\n' {
                byte_offset = 0;
            }
        } else {
            byte_offset = 0;
        }
    }
    file.seek(SeekFrom::Start(byte_offset)).ok()?;
    Some((file, file_len, file_mtime, byte_offset))
}

enum AsyncTranscriptBatch {
    Unchanged,
    Missing,
    Chunk {
        path: PathBuf,
        file_len: u64,
        file_mtime: Option<SystemTime>,
        effective_start_offset: u64,
        lines: Vec<(u64, Option<Vec<u8>>)>,
        hit_incomplete_eof: bool,
        more_remaining: bool,
    },
}

/// Bounded FIFO set for tracking processed `.system_generated/messages/undelivered/` files with
/// an `(mtime, file_name)` eviction watermark so overflowing beyond `max_entries` NEVER clears the
/// whole set, NEVER triggers 2,048 sync `stat()` calls, and NEVER re-emits historical cancellations.
#[derive(Debug)]
pub(super) struct BoundedSeenPaths {
    set: HashSet<PathBuf>,
    order: VecDeque<(PathBuf, Option<SystemTime>, OsString)>,
    evicted_watermark: Option<(SystemTime, OsString)>,
    max_entries: usize,
}

impl Default for BoundedSeenPaths {
    fn default() -> Self {
        Self::new(MAX_SEEN_UNDELIVERED_FILES)
    }
}

impl BoundedSeenPaths {
    pub(super) fn new(max_entries: usize) -> Self {
        Self {
            set: HashSet::new(),
            order: VecDeque::new(),
            evicted_watermark: None,
            max_entries: max_entries.max(1),
        }
    }

    #[cfg(test)]
    pub(super) fn len(&self) -> usize {
        self.set.len()
    }

    pub(super) fn contains(&self, path: &Path) -> bool {
        self.set.contains(path)
    }

    pub(super) fn is_covered_by_eviction_watermark(
        &self,
        mtime: Option<SystemTime>,
        file_name: &OsStr,
    ) -> bool {
        let Some((wm_time, wm_name)) = &self.evicted_watermark else {
            return false;
        };
        let Some(mt) = mtime else {
            return false;
        };
        (mt, file_name) <= (*wm_time, wm_name.as_os_str())
    }

    pub(super) fn insert(&mut self, path: PathBuf, mtime: Option<SystemTime>, file_name: OsString) {
        if !self.set.insert(path.clone()) {
            return;
        }
        self.order.push_back((path, mtime, file_name));
        while self.order.len() > self.max_entries {
            let Some((oldest_path, oldest_mtime, oldest_name)) = self.order.pop_front() else {
                break;
            };
            self.set.remove(&oldest_path);
            if let Some(mt) = oldest_mtime {
                let replace = match &self.evicted_watermark {
                    None => true,
                    Some((wm_t, wm_n)) => (mt, oldest_name.as_os_str()) > (*wm_t, wm_n.as_os_str()),
                };
                if replace {
                    self.evicted_watermark = Some((mt, oldest_name));
                }
            }
        }
    }
}

struct UndeliveredCandidate {
    path: PathBuf,
    file_name: OsString,
    mtime: Option<SystemTime>,
}

fn list_undelivered_dir_paths(dir: &Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    entries
        .flatten()
        .filter_map(|entry| {
            let path = entry.path();
            entry
                .file_type()
                .ok()
                .is_some_and(|ft| ft.is_file())
                .then_some(path)
        })
        .collect()
}

fn read_undelivered_candidates(paths: Vec<PathBuf>) -> Vec<(UndeliveredCandidate, String)> {
    let mut candidates: Vec<UndeliveredCandidate> = paths
        .into_iter()
        .filter_map(|path| {
            let meta = std::fs::metadata(&path).ok()?;
            if !meta.is_file() {
                return None;
            }
            let file_name = path.file_name()?.to_os_string();
            let mtime = meta.modified().ok();
            Some(UndeliveredCandidate {
                path,
                file_name,
                mtime,
            })
        })
        .collect();
    candidates.sort_by(|a, b| {
        a.mtime
            .cmp(&b.mtime)
            .then_with(|| a.file_name.cmp(&b.file_name))
    });

    let mut out = Vec::with_capacity(candidates.len());
    for cand in candidates {
        if let Ok(raw_bytes) = std::fs::read(&cand.path) {
            let raw = String::from_utf8_lossy(&raw_bytes).into_owned();
            out.push((cand, raw));
        }
    }
    out
}

pub(super) struct AgyTranscriptMonitor {
    pub(super) session_id: String,
    pub(super) brain_dir: PathBuf,
    pub(super) full_path: PathBuf,
    pub(super) compact_path: PathBuf,
    pub(super) byte_offset: u64,
    pub(super) seen_steps: HashSet<u64>,
    pub(super) max_seen_step: u64,
    pub(super) always_active: bool,
    pub(super) in_wakeup: bool,
    pub(super) wakeup_idle_settled: bool,
    pub(super) has_in_progress_planner: bool,
    pub(super) pending_tools: Vec<(String, ToolCallDetail)>,
    pub(super) pending_silent_tools: VecDeque<PendingTranscriptToolMeta>,
    pub(super) active_bg_tasks: HashMap<String, ActiveTranscriptBgTask>,
    pub(super) consecutive_errors: u32,
    pub(super) error_burst_start_step: Option<u64>,
    pub(super) last_error_at: Option<Instant>,
    pub(super) last_error_message: Option<String>,
    pub(super) in_progress_thinking_lens: HashMap<u64, usize>,
    pub(super) last_in_progress_heartbeat: Option<Instant>,
    pub(super) last_wakeup_activity_at: Option<Instant>,
    pub(super) seen_undelivered_files: BoundedSeenPaths,
    pub(super) last_checked_path: Option<PathBuf>,
    pub(super) last_checked_mtime: Option<SystemTime>,
    pub(super) deferred_tail: Option<DeferredTailState>,
    pub(super) committed_planner_texts: Vec<String>,
    pub(super) foreground_planner_settled: bool,
    pub(super) foreground_settled_at: Option<Instant>,
    pub(super) foreground_bg_tool_only_at: Option<Instant>,
    pub(super) has_unfinished_foreground_step: bool,
    pub(super) last_user_input_was_compact: bool,
    pub(super) observed_model: Option<String>,
    pub(super) pending_usage: AgyTurnUsageAccumulator,
    pub(super) step_cache: StepCacheTracker,
    pub(super) pending_live_context_update: Option<Option<u64>>,
    pub(super) pending_live_usage_dirty: bool,
    pub(super) notified_live_checkpoint_steps: HashSet<u64>,
    #[cfg(test)]
    pub(super) json_parse_count: u64,
}

impl AgyTranscriptMonitor {
    pub(super) fn new_subagent(session_id: &str) -> Self {
        let data_dir = resolve_agy_data_dir();
        let brain_dir = data_dir.join("brain").join(session_id);
        Self::from_brain_dir_subagent(brain_dir, session_id)
    }

    pub(super) fn from_brain_dir_with_session(
        brain_dir: PathBuf,
        session_id: impl Into<String>,
    ) -> Self {
        let logs_dir = brain_dir.join(".system_generated/logs");
        Self {
            session_id: session_id.into(),
            brain_dir,
            full_path: logs_dir.join("transcript_full.jsonl"),
            compact_path: logs_dir.join("transcript.jsonl"),
            byte_offset: 0,
            seen_steps: HashSet::new(),
            max_seen_step: 0,
            always_active: false,
            in_wakeup: false,
            wakeup_idle_settled: false,
            has_in_progress_planner: false,
            pending_tools: Vec::new(),
            pending_silent_tools: VecDeque::new(),
            active_bg_tasks: HashMap::new(),
            consecutive_errors: 0,
            error_burst_start_step: None,
            last_error_at: None,
            last_error_message: None,
            in_progress_thinking_lens: HashMap::new(),
            last_in_progress_heartbeat: None,
            last_wakeup_activity_at: None,
            seen_undelivered_files: BoundedSeenPaths::default(),
            last_checked_path: None,
            last_checked_mtime: None,
            deferred_tail: None,
            committed_planner_texts: Vec::new(),
            foreground_planner_settled: false,
            foreground_settled_at: None,
            foreground_bg_tool_only_at: None,
            has_unfinished_foreground_step: false,
            last_user_input_was_compact: false,
            observed_model: None,
            pending_usage: AgyTurnUsageAccumulator::default(),
            step_cache: StepCacheTracker::default(),
            pending_live_context_update: None,
            pending_live_usage_dirty: false,
            notified_live_checkpoint_steps: HashSet::new(),
            #[cfg(test)]
            json_parse_count: 0,
        }
    }

    pub(super) fn from_brain_dir_subagent(
        brain_dir: PathBuf,
        session_id: impl Into<String>,
    ) -> Self {
        let mut mon = Self::from_brain_dir_with_session(brain_dir, session_id);
        mon.always_active = true;
        mon.in_wakeup = true;
        mon
    }

    pub(super) fn max_seen_step(&self) -> u64 {
        self.max_seen_step
    }

    pub(super) fn mark_live_checkpoint_notified(&mut self, step_idx: u64) -> bool {
        if self.notified_live_checkpoint_steps.len() >= 64
            && let Some(&min_step) = self.notified_live_checkpoint_steps.iter().min()
        {
            self.notified_live_checkpoint_steps.remove(&min_step);
        }
        self.notified_live_checkpoint_steps.insert(step_idx)
    }

    pub(super) fn active_path(&self) -> Option<&Path> {
        if self.full_path.exists() {
            Some(&self.full_path)
        } else if self.compact_path.exists() {
            Some(&self.compact_path)
        } else {
            None
        }
    }

    pub(super) fn watch_dirs(&self) -> Vec<PathBuf> {
        let mut dirs = Vec::with_capacity(4);
        if let Some(p) = self.full_path.parent() {
            dirs.push(p.to_path_buf());
        }
        if let Some(p) = self.compact_path.parent()
            && !dirs.iter().any(|d| d == p)
        {
            dirs.push(p.to_path_buf());
        }
        dirs.push(self.brain_dir.clone());
        dirs.push(
            self.brain_dir
                .join(".system_generated/messages/undelivered"),
        );
        dirs
    }

    pub(super) fn clear_wakeup_idle_settled(&mut self) {
        self.wakeup_idle_settled = false;
        self.has_in_progress_planner = false;
        self.deferred_tail = None;
    }

    pub(super) fn next_deadline(&self, now: Instant) -> Option<Instant> {
        let mut earliest: Option<Instant> = None;
        let mut push_deadline = |d: Instant| {
            earliest = Some(match earliest {
                Some(prev) => prev.min(d),
                None => d,
            });
        };

        if self.in_wakeup
            && self.consecutive_errors > 0
            && let Some(last_err) = self.last_error_at
        {
            push_deadline(last_err + WAKEUP_ERROR_STALL_TIMEOUT);
            if self.consecutive_errors >= WAKEUP_ERROR_EXHAUSTED_COUNT {
                push_deadline(last_err + WAKEUP_ERROR_EXHAUSTED_TIMEOUT);
            }
        }

        if !self.always_active
            && self.in_wakeup
            && self.pending_tools.is_empty()
            && !self.active_bg_tasks.is_empty()
            && self.consecutive_errors == 0
            && !self.has_in_progress_planner
            && let Some(last_act) = self.last_wakeup_activity_at
        {
            push_deadline(last_act + WAKEUP_IDLE_SETTLE_GRACE);
        }

        if self.has_in_progress_planner && (self.in_wakeup || self.wakeup_idle_settled) {
            match self.last_in_progress_heartbeat {
                Some(last_hb) => push_deadline(last_hb + IN_PROGRESS_HEARTBEAT_INTERVAL),
                None => push_deadline(now),
            }
        }

        earliest
    }

    /// Cheap `stat()` probe used to detect follow-up activity on previously settled subagents.
    pub(super) fn has_unconsumed_growth(&self) -> bool {
        let Some(path) = self.active_path() else {
            return false;
        };
        let Ok(meta) = std::fs::metadata(path) else {
            return false;
        };
        meta.len() != self.byte_offset
    }

    pub(super) fn sync_silent(&mut self) {
        let _ = self.sync_silent_with_bg_tasks();
    }

    pub(super) fn clear_committed_planner_texts(&mut self) {
        self.committed_planner_texts.clear();
    }

    pub(super) fn discard_historical_usage(&mut self) {
        self.pending_usage = AgyTurnUsageAccumulator::default();
        self.step_cache.discard_historical_turn();
        self.pending_live_usage_dirty = false;
    }

    pub(super) fn take_live_context_update(&mut self) -> Option<Option<u64>> {
        self.pending_live_context_update.take()
    }

    pub(super) async fn emit_live_context_telemetry(
        &mut self,
        fallback_model: Option<&str>,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) {
        let live_ctx = self.take_live_context_update();
        let usage_dirty = std::mem::take(&mut self.pending_live_usage_dirty);
        let eff_model = self.observed_model.as_deref().or(fallback_model);
        if let Some(update) = live_ctx {
            let _ = evt_tx
                .send(DriverEvent::ContextTelemetry {
                    prompt_tokens: update.unwrap_or(0),
                    context_window_tokens: agy_context_window_for_model(eff_model),
                })
                .await;
        }
        if usage_dirty
            && (self.pending_usage.input_tokens > 0
                || self.pending_usage.output_tokens > 0
                || self.pending_usage.cache_read_tokens > 0
                || self.pending_usage.cache_write_tokens > 0)
        {
            let model = self
                .pending_usage
                .model
                .clone()
                .or_else(|| eff_model.map(ToOwned::to_owned));
            let (last_call_cache_hit_pct, cache_reset_count) = self.step_cache.peek_turn_cache();
            let _ = evt_tx
                .send(DriverEvent::TurnUsageProgress {
                    input_tokens: self.pending_usage.input_tokens,
                    output_tokens: self.pending_usage.output_tokens,
                    cache_read_tokens: self.pending_usage.cache_read_tokens,
                    cache_write_tokens: self.pending_usage.cache_write_tokens,
                    last_call_prompt_tokens: self.pending_usage.last_call_prompt_tokens,
                    inference_steps: (self.pending_usage.inference_steps > 0)
                        .then_some(self.pending_usage.inference_steps),
                    last_call_cache_hit_pct,
                    cache_reset_count,
                    reported_cost_usd: None,
                    model,
                })
                .await;
        }
    }

    pub(super) fn take_turn_usage(&mut self) -> Option<DriverEvent> {
        self.pending_live_usage_dirty = false;
        let usage = std::mem::take(&mut self.pending_usage);
        let (last_call_cache_hit_pct, cache_reset_count) = self.step_cache.take_turn_cache();
        if usage.input_tokens == 0
            && usage.output_tokens == 0
            && usage.cache_read_tokens == 0
            && usage.cache_write_tokens == 0
        {
            return None;
        }
        let model = usage.model.or_else(|| self.observed_model.clone());
        let context_window_tokens = agy_context_window_for_model(model.as_deref());
        Some(DriverEvent::TurnUsage {
            input_tokens: usage.input_tokens,
            output_tokens: usage.output_tokens,
            cache_read_tokens: usage.cache_read_tokens,
            cache_write_tokens: usage.cache_write_tokens,
            last_call_prompt_tokens: usage.last_call_prompt_tokens,
            context_window_tokens,
            inference_steps: (usage.inference_steps > 0).then_some(usage.inference_steps),
            last_call_cache_hit_pct,
            cache_reset_count,
            reported_cost_usd: None,
            model,
        })
    }

    pub(super) async fn emit_pending_usage(&mut self, evt_tx: &mpsc::Sender<DriverEvent>) {
        if let Some(ev) = self.take_turn_usage() {
            let _ = evt_tx.send(ev).await;
        }
    }

    pub(super) fn take_subagent_usage(&mut self, subagent_id: &str) -> Option<DriverEvent> {
        let usage = std::mem::take(&mut self.pending_usage);
        if usage.input_tokens == 0
            && usage.output_tokens == 0
            && usage.cache_read_tokens == 0
            && usage.cache_write_tokens == 0
        {
            return None;
        }
        let model = usage.model.or_else(|| self.observed_model.clone());
        Some(DriverEvent::SubagentTurnUsage {
            subagent_id: subagent_id.to_string(),
            input_tokens: usage.input_tokens,
            output_tokens: usage.output_tokens,
            cache_read_tokens: usage.cache_read_tokens,
            cache_write_tokens: usage.cache_write_tokens,
            last_call_prompt_tokens: usage.last_call_prompt_tokens,
            reported_cost_usd: None,
            model,
        })
    }

    pub(super) fn reset_foreground_settle_state(&mut self) {
        self.foreground_planner_settled = false;
        self.foreground_settled_at = None;
        self.foreground_bg_tool_only_at = None;
        self.has_unfinished_foreground_step = false;
        self.deferred_tail = None;
    }

    pub(super) fn next_foreground_bg_wait_deadline(
        &self,
        last_acp_update_at: Option<Instant>,
        has_open_non_bg_tools: bool,
    ) -> Option<Instant> {
        if self.has_unfinished_foreground_step {
            return None;
        }
        if self.foreground_planner_settled {
            let grace = if has_open_non_bg_tools {
                FOREGROUND_BG_WAIT_STALE_OPEN_TOOL_GRACE
            } else {
                FOREGROUND_BG_WAIT_SETTLE_GRACE
            };
            return self.foreground_settled_at.map(|a| {
                last_acp_update_at.map_or(a, |b| a.max(b)) + grace + Duration::from_millis(5)
            });
        }
        self.foreground_bg_tool_only_at.map(|a| {
            last_acp_update_at.map_or(a, |b| a.max(b))
                + FOREGROUND_BG_WAIT_NO_PROSE_GRACE
                + Duration::from_millis(5)
        })
    }

    /// True once foreground transcript steps have settled (final `PLANNER_RESPONSE(DONE)` with
    /// no tool calls, or a background-task/subagent-only dispatch that stayed quiet beyond the
    /// no-prose grace), no unfinished foreground step remains, no synchronous tool is open, and
    /// ACP streaming updates have also gone quiet.
    pub(super) fn foreground_bg_wait_ready(
        &self,
        now: Instant,
        last_acp_update_at: Option<Instant>,
        has_open_non_bg_tools: bool,
    ) -> bool {
        if self.has_unfinished_foreground_step || has_open_non_bg_tools {
            return false;
        }
        if self.foreground_planner_settled {
            let acp_quiet_settled = last_acp_update_at.is_none_or(|t| {
                now.saturating_duration_since(t) >= FOREGROUND_BG_WAIT_SETTLE_GRACE
            });
            let transcript_quiet_settled = self.foreground_settled_at.is_some_and(|t| {
                now.saturating_duration_since(t) >= FOREGROUND_BG_WAIT_SETTLE_GRACE
            });
            return acp_quiet_settled && transcript_quiet_settled;
        }
        if let Some(bg_only_at) = self.foreground_bg_tool_only_at {
            let acp_quiet_long = last_acp_update_at.is_none_or(|t| {
                now.saturating_duration_since(t) >= FOREGROUND_BG_WAIT_NO_PROSE_GRACE
            });
            return acp_quiet_long
                && now.saturating_duration_since(bg_only_at) >= FOREGROUND_BG_WAIT_NO_PROSE_GRACE;
        }
        false
    }

    /// Fallback liveness guard: when a final `PLANNER_RESPONSE(DONE, tool_calls=[])` has already
    /// committed and BOTH transcript and ACP have stayed completely quiet beyond
    /// [`FOREGROUND_BG_WAIT_STALE_OPEN_TOOL_GRACE`], no synchronous tool can still be executing;
    /// any remaining open non-bg tool card in `WakeupToolRegistry` is an orphaned/missed ACP
    /// close frame that must be settled so the session cannot deadlock in `Running` for 40+ mins.
    pub(super) fn foreground_bg_wait_stale_open_tools_ready(
        &self,
        now: Instant,
        last_acp_update_at: Option<Instant>,
    ) -> bool {
        if self.has_unfinished_foreground_step || !self.foreground_planner_settled {
            return false;
        }
        let acp_quiet = last_acp_update_at.is_none_or(|t| {
            now.saturating_duration_since(t) >= FOREGROUND_BG_WAIT_STALE_OPEN_TOOL_GRACE
        });
        let transcript_quiet = self.foreground_settled_at.is_some_and(|t| {
            now.saturating_duration_since(t) >= FOREGROUND_BG_WAIT_STALE_OPEN_TOOL_GRACE
        });
        acp_quiet && transcript_quiet
    }

    pub(super) fn sync_silent_for_turn_end(&mut self) -> (Vec<BgTaskDelta>, Vec<String>) {
        let deltas = self.sync_silent_with_bg_tasks();
        let texts = std::mem::take(&mut self.committed_planner_texts);
        (deltas, texts)
    }

    /// Reads newly flushed foreground transcript lines for background-task / subagent metadata
    /// mid-turn WITHOUT clearing `pending_silent_tools`.
    pub(super) fn poll_foreground_bg_deltas(&mut self) -> Vec<BgTaskDelta> {
        let mut bg_deltas = Vec::new();
        let _ = self.read_new_lines(true, &mut bg_deltas);
        self.in_wakeup = self.always_active;
        bg_deltas
    }

    /// Async counterpart of [`Self::poll_foreground_bg_deltas`] offloading bounded disk reads to
    /// Tokio's blocking pool so worker threads never stall on transcript filesystem I/O.
    pub(super) async fn poll_foreground_bg_deltas_async(&mut self) -> Vec<BgTaskDelta> {
        let mut bg_deltas = Vec::new();
        let _ = self.read_new_lines_async(true, &mut bg_deltas).await;
        self.in_wakeup = self.always_active;
        bg_deltas
    }

    pub(super) fn sync_silent_with_bg_tasks(&mut self) -> Vec<BgTaskDelta> {
        let mut bg_deltas = Vec::new();
        let _ = self.read_new_lines(true, &mut bg_deltas);
        self.in_wakeup = self.always_active;
        self.wakeup_idle_settled = false;
        self.has_in_progress_planner = false;
        self.pending_tools.clear();
        self.pending_silent_tools.clear();
        self.consecutive_errors = 0;
        self.error_burst_start_step = None;
        self.last_error_at = None;
        self.last_error_message = None;
        self.in_progress_thinking_lens.clear();
        self.last_in_progress_heartbeat = None;
        self.last_wakeup_activity_at = None;
        bg_deltas
    }

    #[cfg(test)]
    pub(super) fn poll_post_turn_wakeup(&mut self) -> Vec<WakeupStep> {
        let mut bg_deltas = Vec::new();
        let mut out = self.read_new_lines(false, &mut bg_deltas);
        let now = Instant::now();
        self.check_error_stall(&mut out, now);
        self.check_wakeup_idle_settle(&mut out, now);
        out
    }

    /// Async counterpart of [`Self::poll_post_turn_wakeup`] offloading bounded disk reads to
    /// Tokio's blocking pool.
    pub(super) async fn poll_post_turn_wakeup_async(&mut self) -> Vec<WakeupStep> {
        let mut bg_deltas = Vec::new();
        let mut out = self.read_new_lines_async(false, &mut bg_deltas).await;
        let now = Instant::now();
        self.check_error_stall(&mut out, now);
        self.check_wakeup_idle_settle(&mut out, now);
        out
    }

    /// When a post-turn wakeup arms a background timer/task (e.g. `schedule`) and finishes its
    /// tool call without a trailing empty-tool `PLANNER_RESPONSE(DONE)`, settle UI cleanly once
    /// no pending tool calls or in-progress planner response remain so the conversation returns
    /// to talkable `waiting:*` state, while still allowing late `PLANNER_RESPONSE` replies to
    /// flush automatically via `wakeup_idle_settled`.
    pub(super) fn check_wakeup_idle_settle(&mut self, out: &mut Vec<WakeupStep>, now: Instant) {
        if self.always_active
            || !self.in_wakeup
            || !self.pending_tools.is_empty()
            || self.active_bg_tasks.is_empty()
            || self.consecutive_errors != 0
            || self.has_in_progress_planner
        {
            return;
        }
        let Some(last_act) = self.last_wakeup_activity_at else {
            return;
        };
        if now.saturating_duration_since(last_act) >= WAKEUP_IDLE_SETTLE_GRACE {
            self.in_wakeup = false;
            self.wakeup_idle_settled = true;
            self.last_wakeup_activity_at = None;
            out.push(WakeupStep::Settled);
        }
    }

    /// Scan `<brain_dir>/.system_generated/messages/undelivered/` for `MESSAGE_PRIORITY_LOW`
    /// cancellation notices targeting tracked background tasks (or signal-killed tasks).
    #[cfg(test)]
    pub(super) fn poll_undelivered_cancellations(
        &mut self,
        bg_tracker: &BackgroundTaskTracker,
    ) -> Vec<UndeliveredCancelEvent> {
        let dir = self
            .brain_dir
            .join(".system_generated/messages/undelivered");
        let paths = list_undelivered_dir_paths(&dir);
        let unseen: Vec<PathBuf> = paths
            .into_iter()
            .filter(|p| !self.seen_undelivered_files.contains(p))
            .collect();
        if unseen.is_empty() {
            return Vec::new();
        }
        let loaded = read_undelivered_candidates(unseen);
        self.consume_undelivered_candidates(loaded, bg_tracker)
    }

    /// Async counterpart of [`Self::poll_undelivered_cancellations`] offloading `read_dir` and
    /// unseen file reads to `tokio::task::spawn_blocking`.
    pub(super) async fn poll_undelivered_cancellations_async(
        &mut self,
        bg_tracker: &BackgroundTaskTracker,
    ) -> Vec<UndeliveredCancelEvent> {
        let dir = self
            .brain_dir
            .join(".system_generated/messages/undelivered");
        let paths = tokio::task::spawn_blocking(move || list_undelivered_dir_paths(&dir))
            .await
            .unwrap_or_default();
        let unseen: Vec<PathBuf> = paths
            .into_iter()
            .filter(|p| !self.seen_undelivered_files.contains(p))
            .collect();
        if unseen.is_empty() {
            return Vec::new();
        }
        let loaded = tokio::task::spawn_blocking(move || read_undelivered_candidates(unseen))
            .await
            .unwrap_or_default();
        self.consume_undelivered_candidates(loaded, bg_tracker)
    }

    fn consume_undelivered_candidates(
        &mut self,
        loaded: Vec<(UndeliveredCandidate, String)>,
        bg_tracker: &BackgroundTaskTracker,
    ) -> Vec<UndeliveredCancelEvent> {
        let mut out = Vec::new();
        for (cand, raw) in loaded {
            if self.seen_undelivered_files.contains(&cand.path)
                || self
                    .seen_undelivered_files
                    .is_covered_by_eviction_watermark(cand.mtime, &cand.file_name)
            {
                continue;
            }
            self.seen_undelivered_files
                .insert(cand.path, cand.mtime, cand.file_name);

            let lower = raw.to_ascii_lowercase();
            let is_low_or_hidden =
                raw.contains("MESSAGE_PRIORITY_LOW") || lower.contains("hidefromuser");
            let is_cancel = is_signal_termination_text(&raw)
                || lower.contains("was canceled")
                || lower.contains("was cancelled");
            if !(is_low_or_hidden && is_cancel) {
                continue;
            }

            let parsed_tasks = parse_bg_task_completed_or_canceled(&raw);
            let matched_task_id = parsed_tasks
                .into_iter()
                .find(|(_, canceled, _)| *canceled)
                .map(|(tid, _, lp)| (tid, lp))
                .or_else(|| {
                    bg_tracker
                        .tasks
                        .keys()
                        .find(|tid| raw.contains(tid.as_str()))
                        .map(|tid| (tid.clone(), extract_log_path_from_text(&raw)))
                });
            if let Some((task_id, log_path)) = matched_task_id {
                out.push(UndeliveredCancelEvent {
                    task_id,
                    reason: "Background task terminated by signal or canceled (undelivered low-priority notice)".to_string(),
                    log_path,
                });
            }
        }
        out
    }

    pub(super) fn check_error_stall(&mut self, out: &mut Vec<WakeupStep>, now: Instant) {
        if !self.in_wakeup || self.consecutive_errors == 0 {
            return;
        }
        let Some(last_err) = self.last_error_at else {
            return;
        };
        let elapsed = now.saturating_duration_since(last_err);
        let timed_out = elapsed >= WAKEUP_ERROR_STALL_TIMEOUT
            || (self.consecutive_errors >= WAKEUP_ERROR_EXHAUSTED_COUNT
                && elapsed >= WAKEUP_ERROR_EXHAUSTED_TIMEOUT);
        if timed_out {
            let reason = self
                .last_error_message
                .take()
                .unwrap_or_else(|| "Background task stalled after repeated API errors".into());
            let attempts = self.consecutive_errors;
            self.in_wakeup = false;
            self.wakeup_idle_settled = false;
            self.has_in_progress_planner = false;
            self.pending_tools.clear();
            self.consecutive_errors = 0;
            self.error_burst_start_step = None;
            self.last_error_at = None;
            out.push(WakeupStep::Failed {
                message: format!("Background wakeup stopped after {attempts} error(s): {reason}"),
            });
        }
    }

    fn matches_deferred_tail(
        &self,
        path: &Path,
        file_len: u64,
        mtime: Option<SystemTime>,
        silent: bool,
    ) -> bool {
        let wakeup_active = self.in_wakeup || self.wakeup_idle_settled;
        let Some(ref dt) = self.deferred_tail else {
            return false;
        };
        dt.path == path
            && dt.file_len == file_len
            && dt.mtime.is_some()
            && dt.mtime == mtime
            && dt.silent == silent
            && dt.wakeup_active == wakeup_active
    }

    fn apply_deferred_tail_hit(&mut self, silent: bool, out: &mut Vec<WakeupStep>) {
        let Some(kind) = self.deferred_tail.as_ref().map(|dt| dt.kind.clone()) else {
            return;
        };
        match kind {
            DeferredTailKind::InProgressPlanner { step_idx, thinking } => {
                if !silent && (self.in_wakeup || self.wakeup_idle_settled) {
                    self.has_in_progress_planner = true;
                    let heartbeat_due = self
                        .last_in_progress_heartbeat
                        .is_none_or(|t| t.elapsed() >= IN_PROGRESS_HEARTBEAT_INTERVAL);
                    if !thinking.is_empty() && heartbeat_due {
                        self.in_progress_thinking_lens
                            .insert(step_idx, thinking.len());
                        self.last_in_progress_heartbeat = Some(Instant::now());
                        out.push(WakeupStep::Thinking {
                            id: format!("wake_th_{step_idx}"),
                            text: thinking,
                        });
                    } else if thinking.is_empty() && heartbeat_due {
                        self.last_in_progress_heartbeat = Some(Instant::now());
                        out.push(WakeupStep::Thinking {
                            id: format!("wake_th_{step_idx}"),
                            text: "Thinking…".to_string(),
                        });
                    }
                }
                self.has_unfinished_foreground_step = true;
                self.foreground_planner_settled = false;
                self.foreground_settled_at = None;
                self.foreground_bg_tool_only_at = None;
            }
            DeferredTailKind::InProgressCheckpoint => {
                self.has_unfinished_foreground_step = true;
                self.foreground_planner_settled = false;
                self.foreground_settled_at = None;
                self.foreground_bg_tool_only_at = None;
                if !silent && self.in_wakeup {
                    self.last_wakeup_activity_at = Some(Instant::now());
                }
            }
            DeferredTailKind::InProgressGenericPending => {
                self.has_unfinished_foreground_step = true;
                self.foreground_planner_settled = false;
                self.foreground_settled_at = None;
                self.foreground_bg_tool_only_at = None;
                if !silent && self.in_wakeup {
                    self.last_wakeup_activity_at = Some(Instant::now());
                }
            }
            DeferredTailKind::IncompleteLine => {}
        }
    }

    pub(super) fn read_new_lines(
        &mut self,
        silent: bool,
        bg_deltas: &mut Vec<BgTaskDelta>,
    ) -> Vec<WakeupStep> {
        let Some(path) = self.active_path().map(Path::to_path_buf) else {
            return Vec::new();
        };
        let Ok(stat_meta) = std::fs::metadata(&path) else {
            return Vec::new();
        };
        let stat_len = stat_meta.len();
        let stat_mtime = stat_meta.modified().ok();
        // Fast path 1: caught up at EOF and neither file length nor mtime changed.
        if stat_len == self.byte_offset
            && self.last_checked_path.as_deref() == Some(path.as_path())
            && self.last_checked_mtime == stat_mtime
        {
            return Vec::new();
        }
        // Fast path 2: parked on an unchanged deferred step (e.g. `PLANNER_RESPONSE(RUNNING)`),
        // avoid re-opening, re-reading, and O(N²) JSON re-parsing unchanged bytes on every poll!
        if self.matches_deferred_tail(&path, stat_len, stat_mtime, silent) {
            let mut out = Vec::new();
            self.apply_deferred_tail_hit(silent, &mut out);
            return out;
        }
        let Some((file, file_len, file_mtime, effective_offset)) =
            open_transcript_at_safe_offset(&path, self.byte_offset)
        else {
            return Vec::new();
        };
        self.byte_offset = effective_offset;
        self.deferred_tail = None;

        if self.byte_offset >= file_len {
            self.last_checked_path = Some(path);
            self.last_checked_mtime = file_mtime;
            return Vec::new();
        }

        self.has_unfinished_foreground_step = false;
        let mut out = Vec::new();
        let mut consumed_bytes = 0u64;
        if !silent {
            self.has_in_progress_planner = false;
        }

        let mut reader = std::io::BufReader::with_capacity(64 * 1024, file);
        let mut line_buf: Vec<u8> = Vec::with_capacity(4096);
        let mut stopped_deferred: Option<DeferredTailKind> = None;
        loop {
            match read_bounded_line_bytes(&mut reader, &mut line_buf, MAX_TRANSCRIPT_LINE_BYTES) {
                Ok(BoundedLineRead::Eof) => break,
                Ok(BoundedLineRead::IncompleteLine) => {
                    stopped_deferred = Some(DeferredTailKind::IncompleteLine);
                    break;
                }
                Ok(BoundedLineRead::CompleteLine {
                    byte_len,
                    oversized,
                }) => {
                    if oversized {
                        consumed_bytes = consumed_bytes.saturating_add(byte_len);
                        continue;
                    }
                    let decoded = decode_line_utf8_lossy(&line_buf);
                    match self.process_transcript_line(&decoded, silent, bg_deltas, &mut out) {
                        LineStepControl::Continue => {
                            consumed_bytes = consumed_bytes.saturating_add(byte_len);
                        }
                        LineStepControl::StopDeferred(kind) => {
                            stopped_deferred = Some(kind);
                            break;
                        }
                    }
                }
                Err(_) => break,
            }
        }

        self.byte_offset = self.byte_offset.saturating_add(consumed_bytes);
        self.finalize_read_cache(path, file_len, file_mtime, silent, stopped_deferred);
        out
    }

    pub(super) async fn read_new_lines_async(
        &mut self,
        silent: bool,
        bg_deltas: &mut Vec<BgTaskDelta>,
    ) -> Vec<WakeupStep> {
        let mut out = Vec::new();
        let mut started_scan = false;

        loop {
            let full_path = self.full_path.clone();
            let compact_path = self.compact_path.clone();
            let byte_offset = self.byte_offset;
            let last_checked_path = self.last_checked_path.clone();
            let last_checked_mtime = self.last_checked_mtime;
            let wakeup_active = self.in_wakeup || self.wakeup_idle_settled;
            let deferred_match_meta = self.deferred_tail.as_ref().and_then(|dt| {
                (dt.mtime.is_some() && dt.silent == silent && dt.wakeup_active == wakeup_active)
                    .then(|| (dt.path.clone(), dt.file_len, dt.mtime))
            });
            let single_line_hint = !started_scan && self.deferred_tail.is_some();

            let batch = tokio::task::spawn_blocking(move || {
                let Some(path) = resolve_active_transcript_path(&full_path, &compact_path) else {
                    return AsyncTranscriptBatch::Missing;
                };
                let Ok(stat_meta) = std::fs::metadata(&path) else {
                    return AsyncTranscriptBatch::Missing;
                };
                let stat_len = stat_meta.len();
                let stat_mtime = stat_meta.modified().ok();
                if stat_len == byte_offset
                    && last_checked_path.as_deref() == Some(path.as_path())
                    && last_checked_mtime == stat_mtime
                {
                    return AsyncTranscriptBatch::Unchanged;
                }
                if let Some((ref dp, dlen, dmtime)) = deferred_match_meta
                    && dp == &path
                    && dlen == stat_len
                    && dmtime == stat_mtime
                {
                    return AsyncTranscriptBatch::Unchanged;
                }
                let Some((file, file_len, file_mtime, effective_offset)) =
                    open_transcript_at_safe_offset(&path, byte_offset)
                else {
                    return AsyncTranscriptBatch::Missing;
                };
                if effective_offset >= file_len {
                    return AsyncTranscriptBatch::Chunk {
                        path,
                        file_len,
                        file_mtime,
                        effective_start_offset: effective_offset,
                        lines: Vec::new(),
                        hit_incomplete_eof: false,
                        more_remaining: false,
                    };
                }

                let max_lines = if single_line_hint {
                    1
                } else {
                    ASYNC_TRANSCRIPT_BATCH_MAX_LINES
                };
                let mut reader = std::io::BufReader::with_capacity(64 * 1024, file);
                let mut line_buf: Vec<u8> = Vec::with_capacity(4096);
                let mut lines: Vec<(u64, Option<Vec<u8>>)> = Vec::new();
                let mut batch_bytes = 0usize;
                let mut hit_incomplete_eof = false;
                let mut hit_eof = false;

                while lines.len() < max_lines && batch_bytes < ASYNC_TRANSCRIPT_BATCH_MAX_BYTES {
                    match read_bounded_line_bytes(
                        &mut reader,
                        &mut line_buf,
                        MAX_TRANSCRIPT_LINE_BYTES,
                    ) {
                        Ok(BoundedLineRead::Eof) => {
                            hit_eof = true;
                            break;
                        }
                        Ok(BoundedLineRead::IncompleteLine) => {
                            hit_incomplete_eof = true;
                            break;
                        }
                        Ok(BoundedLineRead::CompleteLine {
                            byte_len,
                            oversized,
                        }) => {
                            if oversized {
                                lines.push((byte_len, None));
                            } else {
                                batch_bytes = batch_bytes.saturating_add(line_buf.len());
                                lines.push((byte_len, Some(line_buf.clone())));
                            }
                        }
                        Err(_) => {
                            hit_eof = true;
                            break;
                        }
                    }
                }

                AsyncTranscriptBatch::Chunk {
                    path,
                    file_len,
                    file_mtime,
                    effective_start_offset: effective_offset,
                    lines,
                    hit_incomplete_eof,
                    more_remaining: !hit_eof && !hit_incomplete_eof,
                }
            })
            .await
            .unwrap_or(AsyncTranscriptBatch::Missing);

            match batch {
                AsyncTranscriptBatch::Missing => break,
                AsyncTranscriptBatch::Unchanged => {
                    if !started_scan && self.deferred_tail.is_some() {
                        self.apply_deferred_tail_hit(silent, &mut out);
                    }
                    break;
                }
                AsyncTranscriptBatch::Chunk {
                    path,
                    file_len,
                    file_mtime,
                    effective_start_offset,
                    lines,
                    hit_incomplete_eof,
                    more_remaining,
                } => {
                    self.byte_offset = effective_start_offset;
                    self.deferred_tail = None;
                    if !started_scan {
                        started_scan = true;
                        self.has_unfinished_foreground_step = false;
                        if !silent {
                            self.has_in_progress_planner = false;
                        }
                    }
                    let mut consumed_bytes = 0u64;
                    let mut stopped_deferred: Option<DeferredTailKind> = None;
                    for (byte_len, maybe_raw) in lines {
                        let Some(raw) = maybe_raw else {
                            consumed_bytes = consumed_bytes.saturating_add(byte_len);
                            continue;
                        };
                        let decoded = decode_line_utf8_lossy(&raw);
                        match self.process_transcript_line(&decoded, silent, bg_deltas, &mut out) {
                            LineStepControl::Continue => {
                                consumed_bytes = consumed_bytes.saturating_add(byte_len);
                            }
                            LineStepControl::StopDeferred(kind) => {
                                stopped_deferred = Some(kind);
                                break;
                            }
                        }
                    }
                    self.byte_offset = self.byte_offset.saturating_add(consumed_bytes);
                    if stopped_deferred.is_none() && hit_incomplete_eof {
                        stopped_deferred = Some(DeferredTailKind::IncompleteLine);
                    }
                    if stopped_deferred.is_some() || !more_remaining {
                        self.finalize_read_cache(
                            path,
                            file_len,
                            file_mtime,
                            silent,
                            stopped_deferred,
                        );
                        break;
                    }
                }
            }
        }

        out
    }

    fn finalize_read_cache(
        &mut self,
        path: PathBuf,
        file_len: u64,
        file_mtime: Option<SystemTime>,
        silent: bool,
        stopped_deferred: Option<DeferredTailKind>,
    ) {
        if let Some(kind) = stopped_deferred {
            self.last_checked_mtime = None;
            self.deferred_tail = Some(DeferredTailState {
                path,
                file_len,
                mtime: file_mtime,
                silent,
                wakeup_active: self.in_wakeup || self.wakeup_idle_settled,
                kind,
            });
        } else if self.byte_offset == file_len {
            self.last_checked_path = Some(path);
            self.last_checked_mtime = file_mtime;
            self.deferred_tail = None;
        } else {
            self.last_checked_mtime = None;
            self.deferred_tail = None;
        }
    }

    fn process_transcript_line(
        &mut self,
        chunk: &str,
        silent: bool,
        bg_deltas: &mut Vec<BgTaskDelta>,
        out: &mut Vec<WakeupStep>,
    ) -> LineStepControl {
        // Fast header-only skip for already-seen settled steps when re-scanning from byte 0.
        if !self.seen_steps.is_empty()
            && let Ok(hdr) = serde_json::from_str::<TranscriptStepHeader<'_>>(chunk)
            && let Some(step_idx) = hdr.step_index
            && self.seen_steps.contains(&step_idx)
        {
            let st_type = hdr.step_type.as_deref().unwrap_or("");
            let is_deferrable = (st_type == "PLANNER_RESPONSE"
                && hdr.status.as_deref().is_some_and(|s| {
                    s.eq_ignore_ascii_case("PENDING")
                        || s.eq_ignore_ascii_case("RUNNING")
                        || s.eq_ignore_ascii_case("GENERATING")
                        || s.eq_ignore_ascii_case("WAITING")
                        || s.eq_ignore_ascii_case("WAITING_FOR_USER")
                }))
                || (st_type == "CHECKPOINT"
                    && hdr.status.as_deref().is_some_and(|s| {
                        s.eq_ignore_ascii_case("PENDING")
                            || s.eq_ignore_ascii_case("RUNNING")
                            || s.eq_ignore_ascii_case("GENERATING")
                            || s.eq_ignore_ascii_case("WAITING")
                            || s.eq_ignore_ascii_case("QUEUED")
                    }))
                || (st_type == "GENERIC"
                    && hdr.status.as_deref().is_some_and(|s| {
                        s.eq_ignore_ascii_case("PENDING")
                            || (silent && s.eq_ignore_ascii_case("RUNNING"))
                    }));
            if !is_deferrable {
                return LineStepControl::Continue;
            }
        }

        #[cfg(test)]
        {
            self.json_parse_count = self.json_parse_count.saturating_add(1);
        }

        let Ok(step) = serde_json::from_str::<Value>(chunk) else {
            return LineStepControl::Continue;
        };
        let step_idx = step
            .get("step_index")
            .and_then(|v| v.as_u64())
            .unwrap_or(u64::MAX);
        let step_type = step.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let status = step
            .get("status")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_ascii_uppercase();

        // Defer unfinished `PLANNER_RESPONSE` steps (agy rewrites them in place),
        // BUT stream incremental `thinking` & periodic progress heartbeats so long
        // reasoning/compaction phases never trigger false 45s `waiting for response` stalls.
        if step_type == "PLANNER_RESPONSE"
            && matches!(
                status.as_str(),
                "PENDING" | "RUNNING" | "GENERATING" | "WAITING" | "WAITING_FOR_USER"
            )
        {
            let th = step
                .get("thinking")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            if !silent && (self.in_wakeup || self.wakeup_idle_settled) {
                self.has_in_progress_planner = true;
                if !self.in_wakeup {
                    self.in_wakeup = true;
                    self.wakeup_idle_settled = false;
                    self.last_wakeup_activity_at = Some(Instant::now());
                    self.last_in_progress_heartbeat = None;
                    out.push(WakeupStep::Started {
                        source: "background_task".into(),
                    });
                }
                let prev_len = self
                    .in_progress_thinking_lens
                    .get(&step_idx)
                    .copied()
                    .unwrap_or(0);
                let heartbeat_due = self
                    .last_in_progress_heartbeat
                    .is_none_or(|t| t.elapsed() >= IN_PROGRESS_HEARTBEAT_INTERVAL);
                if !th.is_empty() && (th.len() > prev_len || heartbeat_due) {
                    self.in_progress_thinking_lens.insert(step_idx, th.len());
                    self.last_in_progress_heartbeat = Some(Instant::now());
                    out.push(WakeupStep::Thinking {
                        id: format!("wake_th_{step_idx}"),
                        text: th.to_string(),
                    });
                } else if th.is_empty() && heartbeat_due {
                    self.last_in_progress_heartbeat = Some(Instant::now());
                    out.push(WakeupStep::Thinking {
                        id: format!("wake_th_{step_idx}"),
                        text: "Thinking…".to_string(),
                    });
                }
            }
            self.has_unfinished_foreground_step = true;
            self.foreground_planner_settled = false;
            self.foreground_settled_at = None;
            self.foreground_bg_tool_only_at = None;
            return LineStepControl::StopDeferred(DeferredTailKind::InProgressPlanner {
                step_idx,
                thinking: th.to_string(),
            });
        }

        if step_type == "CHECKPOINT"
            && matches!(
                status.as_str(),
                "PENDING" | "RUNNING" | "GENERATING" | "WAITING" | "QUEUED"
            )
        {
            if step_idx != u64::MAX && self.mark_live_checkpoint_notified(step_idx) {
                bg_deltas.push(BgTaskDelta::Compacting { step_idx });
                if !silent {
                    self.last_in_progress_heartbeat = Some(Instant::now());
                    if self.in_wakeup {
                        self.last_wakeup_activity_at = Some(Instant::now());
                    }
                    out.push(WakeupStep::Notice {
                        level: "compaction_live".into(),
                        message: "Compacting context…".into(),
                        dedupe_key: Some(format!("notice:compaction_live:{step_idx}")),
                    });
                }
            }
            self.has_unfinished_foreground_step = true;
            self.foreground_planner_settled = false;
            self.foreground_settled_at = None;
            self.foreground_bg_tool_only_at = None;
            return LineStepControl::StopDeferred(DeferredTailKind::InProgressCheckpoint);
        }

        if step_type == "GENERIC"
            && (status == "PENDING"
                || (silent
                    && status == "RUNNING"
                    && parse_bg_task_started(
                        step.get("content").and_then(|v| v.as_str()).unwrap_or(""),
                        &self.session_id,
                    )
                    .is_none()))
        {
            self.has_unfinished_foreground_step = true;
            self.foreground_planner_settled = false;
            self.foreground_settled_at = None;
            self.foreground_bg_tool_only_at = None;
            if !silent && self.in_wakeup {
                self.last_wakeup_activity_at = Some(Instant::now());
            }
            return LineStepControl::StopDeferred(DeferredTailKind::InProgressGenericPending);
        }

        if self.seen_steps.contains(&step_idx) {
            return LineStepControl::Continue;
        }
        self.seen_steps.insert(step_idx);
        if step_idx != u64::MAX && step_idx > self.max_seen_step {
            self.max_seen_step = step_idx;
        }
        self.in_progress_thinking_lens.remove(&step_idx);

        let content = step.get("content").and_then(|v| v.as_str()).unwrap_or("");
        if step_type == "PLANNER_RESPONSE" {
            if let Some(m) = step
                .get("model")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                self.observed_model = Some(m.to_string());
            }
            if status == "DONE" {
                let in_toks = step
                    .get("input_tokens")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0);
                let out_toks = step
                    .get("output_tokens")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0);
                let cache_read = step
                    .get("cache_read_tokens")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0);
                let cache_write = step
                    .get("cache_write_tokens")
                    .or_else(|| step.get("cache_creation_input_tokens"))
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0);
                if in_toks > 0 || out_toks > 0 || cache_read > 0 || cache_write > 0 {
                    self.pending_usage.input_tokens =
                        self.pending_usage.input_tokens.saturating_add(in_toks);
                    self.pending_usage.output_tokens =
                        self.pending_usage.output_tokens.saturating_add(out_toks);
                    self.pending_usage.cache_read_tokens = self
                        .pending_usage
                        .cache_read_tokens
                        .saturating_add(cache_read);
                    self.pending_usage.cache_write_tokens = self
                        .pending_usage
                        .cache_write_tokens
                        .saturating_add(cache_write);
                    self.pending_usage.inference_steps =
                        self.pending_usage.inference_steps.saturating_add(1);
                    let call_prompt = in_toks
                        .saturating_add(cache_read)
                        .saturating_add(cache_write);
                    if call_prompt > 0 {
                        self.pending_usage.last_call_prompt_tokens = Some(call_prompt);
                        self.pending_live_context_update = Some(Some(call_prompt));
                        self.step_cache
                            .record_step(in_toks, cache_read, cache_write);
                    }
                    if let Some(ref m) = self.observed_model {
                        self.pending_usage.model = Some(m.clone());
                    }
                    self.pending_live_usage_dirty = true;
                }
                if !content.trim().is_empty() && self.committed_planner_texts.len() < 128 {
                    self.committed_planner_texts.push(content.to_string());
                }
                let calls_empty = step
                    .get("tool_calls")
                    .and_then(|v| v.as_array())
                    .is_none_or(|a| a.is_empty());
                if calls_empty {
                    self.foreground_planner_settled = true;
                    self.foreground_settled_at = Some(Instant::now());
                    self.foreground_bg_tool_only_at = None;
                } else {
                    self.foreground_planner_settled = false;
                    self.foreground_settled_at = None;
                    self.foreground_bg_tool_only_at = None;
                }
            } else {
                self.foreground_planner_settled = false;
                self.foreground_settled_at = None;
                self.foreground_bg_tool_only_at = None;
            }
        }

        // Track tool calls emitted by `PLANNER_RESPONSE` even in silent foreground sync mode
        // so subsequent `GENERIC` steps can pair `invoke_subagent`, `schedule` (`TimerCondition`
        // / `DurationSeconds`), and `manage_task` metadata 1-to-1.
        if step_type == "PLANNER_RESPONSE"
            && let Some(calls) = step.get("tool_calls").and_then(|v| v.as_array())
        {
            for c in calls {
                let tname = c.get("name").and_then(|v| v.as_str()).unwrap_or("tool");
                let args = c.get("args");
                if is_subagent_launch_tool(tname, args) {
                    let role = transcript_arg_str(args, &["Role", "TypeName", "role"])
                        .unwrap_or_else(|| "Subagent".into());
                    let prompt = transcript_arg_str(args, &["Prompt", "prompt"])
                        .map(|s| truncate_preview(&s, 240))
                        .unwrap_or_default();
                    self.pending_silent_tools
                        .push_back(PendingTranscriptToolMeta::Subagent {
                            role,
                            prompt_preview: prompt,
                        });
                } else if tname.eq_ignore_ascii_case("schedule") {
                    let cron_expr =
                        transcript_arg_str(args, &["CronExpression", "cron_expression"])
                            .map(|s| s.trim().to_string())
                            .filter(|s| !s.is_empty());
                    let is_cron = cron_expr.is_some();
                    let duration_secs =
                        transcript_arg_u32(args, &["DurationSeconds", "duration_seconds"])
                            .map(u64::from);
                    let timer_condition =
                        transcript_arg_str(args, &["TimerCondition", "timer_condition"])
                            .map(|s| s.trim().to_string())
                            .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("never"));
                    let prompt = transcript_arg_str(args, &["Prompt", "prompt"])
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty());
                    self.pending_silent_tools
                        .push_back(PendingTranscriptToolMeta::Schedule {
                            is_cron,
                            cron_expr,
                            duration_secs,
                            timer_condition,
                            prompt,
                        });
                } else if tname.eq_ignore_ascii_case("manage_task") {
                    let action = transcript_arg_str(args, &["Action", "action"])
                        .unwrap_or_default()
                        .to_ascii_lowercase();
                    let task_id = transcript_arg_str(args, &["TaskId", "task_id"]);
                    self.pending_silent_tools
                        .push_back(PendingTranscriptToolMeta::ManageTask { action, task_id });
                } else if is_manage_subagents_tool_name(tname) {
                    let action = transcript_arg_str(args, &["Action", "action"])
                        .unwrap_or_default()
                        .to_ascii_lowercase();
                    let mut ids: Vec<String> = args
                        .and_then(|a| {
                            a.get("ConversationIds")
                                .or_else(|| a.get("conversation_ids"))
                                .and_then(|v| v.as_array())
                        })
                        .map(|arr| {
                            arr.iter()
                                .filter_map(|v| v.as_str())
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .map(ToOwned::to_owned)
                                .collect()
                        })
                        .unwrap_or_default();
                    if ids.is_empty()
                        && let Some(single) =
                            transcript_arg_str(args, &["ConversationId", "conversation_id"])
                    {
                        ids.push(single);
                    }
                    self.pending_silent_tools
                        .push_back(PendingTranscriptToolMeta::ManageSubagents { action, ids });
                } else if is_send_message_tool_name(tname) {
                    if let Some(recipient_id) = transcript_arg_str(
                        args,
                        &[
                            "Recipient",
                            "recipient",
                            "conversationId",
                            "conversation_id",
                            "agent_id",
                        ],
                    ) {
                        bg_deltas.push(BgTaskDelta::SubagentMessaged {
                            subagent_id: recipient_id.clone(),
                        });
                        if !silent {
                            out.push(WakeupStep::SubagentMessaged {
                                subagent_id: recipient_id,
                            });
                        }
                    }
                    self.pending_silent_tools
                        .push_back(PendingTranscriptToolMeta::Other);
                } else if matches!(
                    tname
                        .rsplit_once(':')
                        .or_else(|| tname.rsplit_once('/'))
                        .or_else(|| tname.rsplit_once("__"))
                        .map(|(_, leaf)| leaf)
                        .unwrap_or(tname)
                        .to_ascii_lowercase()
                        .as_str(),
                    "run_command" | "execute_command" | "bash" | "shell" | "terminal"
                ) {
                    let command = transcript_arg_str(args, &["CommandLine", "command", "cmd"]);
                    let is_daemon =
                        transcript_arg_bool(args, &["IsDaemon", "is_daemon", "isDaemon"])
                            .unwrap_or(false);
                    if command.is_some() || is_daemon {
                        self.pending_silent_tools
                            .push_back(PendingTranscriptToolMeta::Shell { command, is_daemon });
                    } else {
                        self.pending_silent_tools
                            .push_back(PendingTranscriptToolMeta::Other);
                    }
                } else {
                    self.pending_silent_tools
                        .push_back(PendingTranscriptToolMeta::Other);
                }
            }
        }

        // Collect completed background tasks from explicit `Task id "..." finished/canceled`
        // messages, one-shot timer `[Message] ... sender=<session_id>/task-XX` notifications,
        // `TimerCondition` early cancellations, and `manage_task` (`kill`/`list`/`status`) results.
        let mut completed_bg_tasks: Vec<(String, bool)> = Vec::new();
        let mut started_bg_expires_at: Option<DateTime<Utc>> = None;
        let mut started_shell_command: Option<String> = None;
        let mut started_is_daemon = false;

        // Capture background-task & subagent lifecycle even in silent foreground sync mode.
        // Only `GENERIC` steps in `RUNNING` state with strict session-scoped header match
        // count as a real background task start; `DONE` tool outputs (read_file, grep, sqlite)
        // can never enqueue phantom background tasks.
        if step_type == "GENERIC" {
            let pending_meta = self
                .pending_silent_tools
                .pop_front()
                .unwrap_or(PendingTranscriptToolMeta::Other);
            let popped_subagent = match &pending_meta {
                PendingTranscriptToolMeta::Subagent {
                    role,
                    prompt_preview,
                } => Some((role.clone(), prompt_preview.clone())),
                _ => None,
            };
            let (shell_command, shell_is_daemon) = match &pending_meta {
                PendingTranscriptToolMeta::Shell { command, is_daemon } => {
                    (command.clone(), *is_daemon)
                }
                _ => (None, false),
            };
            started_is_daemon = shell_is_daemon;
            let mut spawned_subagent_in_step = false;
            let is_error_step = matches!(status.as_str(), "ERROR" | "FAILED" | "CANCELED");
            if !is_error_step
                && (popped_subagent.is_some()
                    || content.contains("Created the following subagent:"))
                && let Some(sub_id) = extract_subagent_conversation_id(None, Some(content))
            {
                let (role, prompt_preview) =
                    popped_subagent.unwrap_or_else(|| ("Subagent".to_string(), String::new()));
                bg_deltas.push(BgTaskDelta::SubagentSpawned {
                    subagent_id: sub_id.clone(),
                    role: role.clone(),
                    prompt_preview: prompt_preview.clone(),
                });
                if !silent {
                    out.push(WakeupStep::SubagentSpawned {
                        subagent_id: sub_id,
                        role,
                        prompt_preview,
                    });
                }
                spawned_subagent_in_step = true;
            }
            let started_bg_task = if status == "RUNNING" && !shell_is_daemon {
                parse_bg_task_started(content, &self.session_id)
            } else {
                None
            };
            if let Some((task_id, description, log_path)) = started_bg_task {
                let (sched_is_cron, sched_duration_secs, sched_condition, sched_spec) =
                    match &pending_meta {
                        PendingTranscriptToolMeta::Schedule {
                            is_cron,
                            cron_expr,
                            duration_secs,
                            timer_condition,
                            prompt,
                        } => {
                            let kind = if let Some(expr) = cron_expr {
                                ScheduleTimerKind::Cron(expr.clone())
                            } else if let Some(secs) = duration_secs {
                                ScheduleTimerKind::OneShot(*secs)
                            } else {
                                ScheduleTimerKind::Unknown
                            };
                            (
                                *is_cron,
                                *duration_secs,
                                timer_condition.clone(),
                                Some(NormalizedScheduleSpec {
                                    kind,
                                    prompt: prompt.clone(),
                                    timer_condition: timer_condition.clone(),
                                }),
                            )
                        }
                        _ => (false, None, None, None),
                    };
                let is_recurring =
                    sched_is_cron || is_recurring_bg_task_description(description.as_deref());
                let step_created_at = parse_step_created_at(&step, content);
                let expires_at = compute_timer_expires_at(
                    is_recurring,
                    sched_duration_secs,
                    description.as_deref(),
                    step_created_at,
                );
                started_bg_expires_at = expires_at;
                started_shell_command = shell_command.clone();
                let is_shell_tool = matches!(pending_meta, PendingTranscriptToolMeta::Shell { .. });
                let is_schedule_tool =
                    matches!(pending_meta, PendingTranscriptToolMeta::Schedule { .. });
                let task_kind = if is_recurring {
                    TranscriptBgTaskKind::RecurringCron
                } else if is_shell_tool {
                    TranscriptBgTaskKind::CommandOrOther
                } else if is_schedule_tool
                    || is_schedule_bg_task_description(description.as_deref())
                    || (log_path.is_none() && is_timer_bg_description(description.as_deref()))
                {
                    TranscriptBgTaskKind::OneShotTimer
                } else {
                    TranscriptBgTaskKind::CommandOrOther
                };
                self.active_bg_tasks.insert(
                    task_id.clone(),
                    ActiveTranscriptBgTask {
                        kind: task_kind,
                        timer_condition: if is_recurring { None } else { sched_condition },
                    },
                );
                let schedule_spec = sched_spec.or_else(|| {
                    (task_kind != TranscriptBgTaskKind::CommandOrOther)
                        .then(|| parse_schedule_spec_from_description(description.as_deref()))
                        .flatten()
                });
                bg_deltas.push(BgTaskDelta::Started {
                    task_id,
                    call_id: None,
                    description,
                    log_path,
                    expires_at,
                    created_at: step_created_at,
                    is_recurring,
                    command: shell_command,
                    schedule_spec,
                });
                self.foreground_planner_settled = false;
                self.foreground_settled_at = None;
                self.foreground_bg_tool_only_at = Some(Instant::now());
            } else {
                self.foreground_planner_settled = false;
                self.foreground_settled_at = None;
                self.foreground_bg_tool_only_at = spawned_subagent_in_step.then(Instant::now);
                if status != "RUNNING" {
                    // Authoritative completions/cancellations returned by `manage_task` tools:
                    // 1) `Task "<session_id>/task-XX" cancelled.`
                    for tid in parse_manage_task_cancelled(content, &self.session_id) {
                        self.active_bg_tasks.remove(&tid);
                        if !completed_bg_tasks.iter().any(|(id, _)| id == &tid) {
                            completed_bg_tasks.push((tid, true));
                        }
                    }
                    // 2) `manage_task(Action: "list")` -> `No background tasks are currently running.`
                    if is_no_background_tasks_running_output(content) {
                        for (tid, _) in self.active_bg_tasks.drain() {
                            if !completed_bg_tasks.iter().any(|(id, _)| id == &tid) {
                                completed_bg_tasks.push((tid, false));
                            }
                        }
                    }
                    // 3) `manage_task(Action: "status")` returning a non-RUNNING terminal state
                    if let Some((tid, canceled)) =
                        parse_manage_task_terminal_status(content, &self.session_id)
                    {
                        self.active_bg_tasks.remove(&tid);
                        if !completed_bg_tasks.iter().any(|(id, _)| id == &tid) {
                            completed_bg_tasks.push((tid, canceled));
                        }
                    }
                    // 4) Direct paired `manage_task(Action: "kill", TaskId: ...)` completion fallback
                    if status == "DONE"
                        && let PendingTranscriptToolMeta::ManageTask {
                            action,
                            task_id: Some(tid),
                        } = &pending_meta
                        && action == "kill"
                    {
                        let session_prefix = format!("{}/", self.session_id);
                        if tid.starts_with(&session_prefix) && tid.len() > session_prefix.len() {
                            self.active_bg_tasks.remove(tid);
                            if !completed_bg_tasks.iter().any(|(id, _)| id == tid) {
                                completed_bg_tasks.push((tid.clone(), true));
                            }
                        }
                    }
                    // 5) Paired `manage_subagents(Action: "kill" | "kill_all")` subagent cancellation
                    if status == "DONE"
                        && let PendingTranscriptToolMeta::ManageSubagents { action, ids } =
                            &pending_meta
                    {
                        if action == "kill_all" {
                            bg_deltas.push(BgTaskDelta::SubagentsCanceled { ids: None });
                            if !silent {
                                out.push(WakeupStep::SubagentsCanceled { ids: None });
                            }
                        } else if action == "kill" {
                            let resolved_ids = if ids.is_empty() {
                                extract_uuids_from_text(content)
                            } else {
                                ids.clone()
                            };
                            if !resolved_ids.is_empty() {
                                bg_deltas.push(BgTaskDelta::SubagentsCanceled {
                                    ids: Some(resolved_ids.clone()),
                                });
                                if !silent {
                                    out.push(WakeupStep::SubagentsCanceled {
                                        ids: Some(resolved_ids),
                                    });
                                }
                            }
                        }
                    }
                    for (task_id, canceled) in &completed_bg_tasks {
                        bg_deltas.push(BgTaskDelta::Completed {
                            task_id: task_id.clone(),
                            canceled: *canceled,
                        });
                        if !silent {
                            out.push(WakeupStep::BackgroundTaskCompleted {
                                task_id: task_id.clone(),
                                canceled: *canceled,
                            });
                        }
                    }
                }
            }
        } else if is_system_message_step(step_type, content) {
            for (task_id, canceled, _) in parse_bg_task_completed_or_canceled(content) {
                self.active_bg_tasks.remove(&task_id);
                if !completed_bg_tasks.iter().any(|(id, _)| id == &task_id) {
                    completed_bg_tasks.push((task_id, canceled));
                }
            }
            let session_prefix = format!("{}/", self.session_id);
            let entries = parse_system_message_entries(content);
            for entry in &entries {
                if entry.sender.starts_with(&session_prefix)
                    && entry.sender.len() > session_prefix.len()
                    && !completed_bg_tasks.iter().any(|(id, _)| id == &entry.sender)
                    && !is_non_terminal_bg_progress_message(&entry.first_line_content)
                {
                    let allow_sender_completion = match self.active_bg_tasks.get(&entry.sender) {
                        Some(meta) => meta.kind == TranscriptBgTaskKind::OneShotTimer,
                        None => true,
                    };
                    if allow_sender_completion {
                        self.active_bg_tasks.remove(&entry.sender);
                        completed_bg_tasks.push((entry.sender.clone(), false));
                    }
                }
            }
            // Early cancellation of `TimerCondition` timers: when a real `[Message] sender=...`
            // arrives, Antigravity silently cancels matching `TimerCondition: "any"` or
            // `TimerCondition: "<sender>"` timers without emitting a separate cancel notice.
            let mut cond_canceled: Vec<String> = Vec::new();
            for entry in &entries {
                let sender = &entry.sender;
                if sender.eq_ignore_ascii_case("system") {
                    continue;
                }
                for (tid, meta) in &self.active_bg_tasks {
                    if tid == sender {
                        continue;
                    }
                    if let Some(ref cond) = meta.timer_condition
                        && (cond.eq_ignore_ascii_case("any") || cond == sender)
                        && !cond_canceled.contains(tid)
                    {
                        cond_canceled.push(tid.clone());
                    }
                }
            }
            for tid in cond_canceled {
                self.active_bg_tasks.remove(&tid);
                if !completed_bg_tasks.iter().any(|(id, _)| id == &tid) {
                    completed_bg_tasks.push((tid, false));
                }
            }
            if content.contains("All your subagents and background tasks have been stopped") {
                for (tid, _) in self.active_bg_tasks.drain() {
                    if !completed_bg_tasks.iter().any(|(id, _)| id == &tid) {
                        completed_bg_tasks.push((tid, true));
                    }
                }
                bg_deltas.push(BgTaskDelta::SubagentsCanceled { ids: None });
                if !silent {
                    out.push(WakeupStep::SubagentsCanceled { ids: None });
                }
            } else {
                self.foreground_planner_settled = false;
                self.foreground_settled_at = None;
                self.foreground_bg_tool_only_at = None;
                bg_deltas.push(BgTaskDelta::WakeupActivity);
            }
            for (task_id, canceled) in &completed_bg_tasks {
                bg_deltas.push(BgTaskDelta::Completed {
                    task_id: task_id.clone(),
                    canceled: *canceled,
                });
            }
        }

        if matches!(step_type, "USER_INPUT" | "ERROR_MESSAGE") {
            self.foreground_planner_settled = false;
            self.foreground_settled_at = None;
            self.foreground_bg_tool_only_at = None;
        }
        if step_type == "USER_INPUT" {
            self.last_user_input_was_compact = is_transcript_compact_user_input(content);
        } else if matches!(step_type, "PLANNER_RESPONSE" | "ERROR_MESSAGE") {
            self.last_user_input_was_compact = false;
        }

        if step_type == "CHECKPOINT" {
            self.notified_live_checkpoint_steps.remove(&step_idx);
            if status == "DONE" {
                let in_toks = step
                    .get("input_tokens")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0);
                let out_toks = step
                    .get("output_tokens")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0);
                let cache_read = step
                    .get("cache_read_tokens")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0);
                let cache_write = step
                    .get("cache_write_tokens")
                    .or_else(|| step.get("cache_creation_input_tokens"))
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0);
                if in_toks > 0 || out_toks > 0 || cache_read > 0 || cache_write > 0 {
                    self.pending_usage.input_tokens =
                        self.pending_usage.input_tokens.saturating_add(in_toks);
                    self.pending_usage.output_tokens =
                        self.pending_usage.output_tokens.saturating_add(out_toks);
                    self.pending_usage.cache_read_tokens = self
                        .pending_usage
                        .cache_read_tokens
                        .saturating_add(cache_read);
                    self.pending_usage.cache_write_tokens = self
                        .pending_usage
                        .cache_write_tokens
                        .saturating_add(cache_write);
                    if let Some(ref m) = self.observed_model {
                        self.pending_usage.model = Some(m.clone());
                    }
                    self.pending_live_usage_dirty = true;
                }
            }
            self.step_cache.record_compaction();
            self.pending_usage.last_call_prompt_tokens = None;
            self.pending_live_context_update = Some(None);
            let manual = std::mem::take(&mut self.last_user_input_was_compact);
            let message = if manual {
                "Context compacted"
            } else {
                "Context compacted automatically"
            };
            bg_deltas.push(BgTaskDelta::Compacted { manual });
            if !silent {
                self.consecutive_errors = 0;
                self.error_burst_start_step = None;
                self.last_error_at = None;
                self.last_error_message = None;
                self.last_in_progress_heartbeat = Some(Instant::now());
                if self.in_wakeup {
                    self.last_wakeup_activity_at = Some(Instant::now());
                }
                out.push(WakeupStep::Notice {
                    level: "compaction".into(),
                    message: message.into(),
                    dedupe_key: Some(format!("notice:compaction:{step_idx}")),
                });
            }
            return LineStepControl::Continue;
        }

        if silent {
            return LineStepControl::Continue;
        }

        if is_system_message_step(step_type, content) {
            for (task_id, canceled) in completed_bg_tasks {
                out.push(WakeupStep::BackgroundTaskCompleted { task_id, canceled });
            }
            if !self.in_wakeup {
                self.in_wakeup = true;
                self.wakeup_idle_settled = false;
                self.consecutive_errors = 0;
                self.error_burst_start_step = None;
                self.last_error_at = None;
                self.last_error_message = None;
                self.last_in_progress_heartbeat = Some(Instant::now());
                self.last_wakeup_activity_at = Some(Instant::now());
                out.push(WakeupStep::Started {
                    source: if self.always_active {
                        "message".into()
                    } else {
                        "background_task".into()
                    },
                });
                if self.always_active
                    && step_idx > 0
                    && let Some(msg_text) = extract_system_message_content(content)
                {
                    out.push(WakeupStep::UserMessage {
                        id: format!("sub_msg_{step_idx}"),
                        text: msg_text,
                    });
                }
            } else {
                self.last_wakeup_activity_at = Some(Instant::now());
            }
        } else if self.always_active && step_type == "USER_INPUT" {
            let was_idle = !self.in_wakeup;
            self.in_wakeup = true;
            self.consecutive_errors = 0;
            self.error_burst_start_step = None;
            self.last_error_at = None;
            self.last_error_message = None;
            if was_idle {
                out.push(WakeupStep::Started {
                    source: "user_input".into(),
                });
            }
        } else if step_type == "ERROR_MESSAGE" {
            let err_msg = step
                .get("error")
                .or_else(|| step.get("content"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Upstream API request failed during background task");
            self.consecutive_errors = self.consecutive_errors.saturating_add(1);
            self.last_error_at = Some(Instant::now());
            self.last_error_message = Some(err_msg.to_string());
            let dedupe_key = if orbit_protocol::parse_api_retry_notice(err_msg).is_some() {
                let burst_step = *self.error_burst_start_step.get_or_insert(step_idx);
                Some(format!("notice:error_burst:{burst_step}"))
            } else {
                self.error_burst_start_step = None;
                Some(format!("notice:step:{step_idx}"))
            };
            out.push(WakeupStep::Notice {
                level: if self.consecutive_errors >= WAKEUP_ERROR_EXHAUSTED_COUNT {
                    "error".into()
                } else {
                    "warning".into()
                },
                message: err_msg.to_string(),
                dedupe_key,
            });
        } else if (self.in_wakeup || self.wakeup_idle_settled) && step_type == "PLANNER_RESPONSE" {
            let recovered_after_settle = !self.in_wakeup && self.wakeup_idle_settled;
            let calls = step
                .get("tool_calls")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let settles_immediately = calls.is_empty() && status == "DONE";
            if recovered_after_settle && !settles_immediately {
                self.in_wakeup = true;
                self.wakeup_idle_settled = false;
                out.push(WakeupStep::Started {
                    source: "background_task".into(),
                });
            }
            self.consecutive_errors = 0;
            self.error_burst_start_step = None;
            self.last_error_at = None;
            self.last_error_message = None;
            self.last_in_progress_heartbeat = Some(Instant::now());
            self.last_wakeup_activity_at = Some(Instant::now());
            if let Some(th) = step.get("thinking").and_then(|v| v.as_str())
                && !th.trim().is_empty()
            {
                out.push(WakeupStep::Thinking {
                    id: format!("wake_th_{step_idx}"),
                    text: th.to_string(),
                });
            }
            if !content.trim().is_empty() {
                out.push(WakeupStep::Message {
                    id: format!("wake_msg_{step_idx}"),
                    text: content.to_string(),
                });
            }
            if settles_immediately {
                self.in_wakeup = false;
                self.wakeup_idle_settled = false;
                self.last_wakeup_activity_at = None;
                self.pending_tools.clear();
                out.push(WakeupStep::Settled);
            } else {
                for (call_idx, c) in calls.into_iter().enumerate() {
                    let cid = c
                        .get("id")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.trim().is_empty())
                        .map(ToOwned::to_owned)
                        .unwrap_or_else(|| format!("wake_tool_{step_idx}_{call_idx}"));
                    let tname = c.get("name").and_then(|v| v.as_str()).unwrap_or("tool");
                    let detail = map_transcript_tool_detail(tname, c.get("args"));
                    self.pending_tools.push((cid.clone(), detail.clone()));
                    out.push(WakeupStep::Tool {
                        call_id: cid,
                        status: ToolCallStatus::Running,
                        detail,
                    });
                }
            }
        } else if (self.in_wakeup || self.wakeup_idle_settled)
            && step_type == "GENERIC"
            && !self.pending_tools.is_empty()
        {
            if !self.in_wakeup && self.wakeup_idle_settled {
                self.in_wakeup = true;
                self.wakeup_idle_settled = false;
                out.push(WakeupStep::Started {
                    source: "background_task".into(),
                });
            }
            self.consecutive_errors = 0;
            self.error_burst_start_step = None;
            self.last_error_at = None;
            self.last_error_message = None;
            self.last_in_progress_heartbeat = Some(Instant::now());
            self.last_wakeup_activity_at = Some(Instant::now());
            let (cid, orig_detail) = self.pending_tools.remove(0);
            let detail = attach_transcript_tool_result(orig_detail, content);
            if status == "RUNNING"
                && !started_is_daemon
                && let Some((task_id, description, log_path)) =
                    parse_bg_task_started(content, &self.session_id)
            {
                let command = started_shell_command.or_else(|| match &detail {
                    ToolCallDetail::Shell { command, .. } => Some(command.clone()),
                    _ => None,
                });
                out.push(WakeupStep::BackgroundTaskStarted {
                    task_id,
                    call_id: Some(cid.clone()),
                    description,
                    log_path,
                    expires_at: started_bg_expires_at,
                    command,
                });
                // Keep the tool call visibly running while the background task executes
                out.push(WakeupStep::Tool {
                    call_id: cid,
                    status: ToolCallStatus::Running,
                    detail,
                });
            } else {
                out.push(WakeupStep::Tool {
                    call_id: cid,
                    status: if status == "ERROR" {
                        ToolCallStatus::Failed
                    } else {
                        ToolCallStatus::Completed
                    },
                    detail,
                });
            }
        } else if step_type == "GENERIC"
            && status == "RUNNING"
            && !started_is_daemon
            && let Some((task_id, description, log_path)) =
                parse_bg_task_started(content, &self.session_id)
        {
            out.push(WakeupStep::BackgroundTaskStarted {
                task_id,
                call_id: None,
                description,
                log_path,
                expires_at: started_bg_expires_at,
                command: started_shell_command,
            });
        }

        LineStepControl::Continue
    }
}

const AGY_DB_STEP_TYPE_CHECKPOINT: i64 = 23;

const fn is_agy_db_in_progress_status(status: i64) -> bool {
    matches!(status, 1 | 2 | 8 | 9 | 11)
}

type CheckpointFileSig = (u64, Option<SystemTime>);
type CheckpointDbFingerprint = (Option<CheckpointFileSig>, Option<CheckpointFileSig>);

fn read_checkpoint_file_sig(path: &Path) -> Option<CheckpointFileSig> {
    let meta = std::fs::metadata(path).ok()?;
    Some((meta.len(), meta.modified().ok()))
}

fn open_readonly_checkpoint_conn(db_path: &Path) -> Result<Connection, rusqlite::Error> {
    let conn = Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    conn.busy_timeout(Duration::from_millis(50))?;
    conn.pragma_update(None, "query_only", "ON")?;
    Ok(conn)
}

fn query_latest_in_progress_checkpoint_on_conn(
    conn: &Connection,
    max_seen_step: u64,
) -> Result<Option<u64>, rusqlite::Error> {
    let mut stmt =
        conn.prepare_cached("SELECT idx, step_type, status FROM steps ORDER BY idx DESC LIMIT 4")?;
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let idx: i64 = row.get(0)?;
        let step_type: i64 = row.get(1)?;
        let status: i64 = row.get(2)?;
        if step_type == AGY_DB_STEP_TYPE_CHECKPOINT
            && is_agy_db_in_progress_status(status)
            && idx >= 0
            && (idx as u64) > max_seen_step
        {
            return Ok(Some(idx as u64));
        }
    }
    Ok(None)
}

fn query_latest_in_progress_checkpoint_cached(
    conn_slot: &std::sync::Mutex<Option<Connection>>,
    db_path: &Path,
    max_seen_step: u64,
) -> Result<Option<u64>, rusqlite::Error> {
    let mut guard = match conn_slot.lock() {
        Ok(g) => g,
        Err(poisoned) => poisoned.into_inner(),
    };
    if let Some(ref conn) = *guard {
        match query_latest_in_progress_checkpoint_on_conn(conn, max_seen_step) {
            Ok(res) => return Ok(res),
            Err(_) => {
                *guard = None;
            }
        }
    }
    let fresh = open_readonly_checkpoint_conn(db_path)?;
    let res = query_latest_in_progress_checkpoint_on_conn(&fresh, max_seen_step)?;
    *guard = Some(fresh);
    Ok(res)
}

/// Strictly read-only, change-fingerprinted probe of `agy`'s per-conversation SQLite WAL database
/// (`$AGY_DATA_DIR/conversations/<session_id>.db`) used to surface in-progress auto-compaction
/// (`CHECKPOINT`, `step_type = 23`) immediately before `transcript_full.jsonl` flushes `DONE`.
pub(super) struct AgyLiveCheckpointProbe {
    db_path: PathBuf,
    wal_path: PathBuf,
    last_fingerprint: Option<CheckpointDbFingerprint>,
    emitted_steps: HashSet<u64>,
    cached_conn: std::sync::Arc<std::sync::Mutex<Option<Connection>>>,
}

impl AgyLiveCheckpointProbe {
    pub(super) fn new(agy_data_dir: &Path, session_id: &str) -> Self {
        let conv_dir = agy_data_dir.join("conversations");
        Self {
            db_path: conv_dir.join(format!("{session_id}.db")),
            wal_path: conv_dir.join(format!("{session_id}.db-wal")),
            last_fingerprint: None,
            emitted_steps: HashSet::new(),
            cached_conn: std::sync::Arc::new(std::sync::Mutex::new(None)),
        }
    }

    pub(super) fn mark_emitted(&mut self, step_idx: u64) {
        if self.emitted_steps.len() >= 64
            && let Some(&min_step) = self.emitted_steps.iter().min()
        {
            self.emitted_steps.remove(&min_step);
        }
        self.emitted_steps.insert(step_idx);
    }

    pub(super) async fn poll_new_in_progress_checkpoint_async(
        &mut self,
        max_seen_step: u64,
    ) -> Option<u64> {
        let db_path = self.db_path.clone();
        let wal_path = self.wal_path.clone();
        let prev_fp = self.last_fingerprint;
        let conn_slot = std::sync::Arc::clone(&self.cached_conn);
        let (next_fp, found) = tokio::task::spawn_blocking(move || {
            let db_sig = read_checkpoint_file_sig(&db_path);
            if db_sig.is_none() {
                if let Ok(mut g) = conn_slot.lock() {
                    *g = None;
                }
                return (None, None);
            }
            let fp: CheckpointDbFingerprint = (db_sig, read_checkpoint_file_sig(&wal_path));
            if prev_fp.as_ref() == Some(&fp) {
                return (Some(fp), None);
            }
            match query_latest_in_progress_checkpoint_cached(&conn_slot, &db_path, max_seen_step) {
                Ok(hit) => (Some(fp), hit),
                Err(_) => (prev_fp, None),
            }
        })
        .await
        .ok()?;

        self.last_fingerprint = next_fp;
        if let Some(step_idx) = found
            && !self.emitted_steps.contains(&step_idx)
        {
            self.mark_emitted(step_idx);
            return Some(step_idx);
        }
        None
    }
}

#[test]
fn log_auto_tail_is_bounded_and_local() -> std::io::Result<()> {
    for c in ["中", "あ", "🔑"] {
        for i in 0..=9 {
            let line = format!("{}{c} abc.log", "x".repeat(i));
            let _ = extract_log_path_from_marker_rest(&line);
            let _ = decode_file_uri_to_path(&format!("file://{line}"));
            assert!(read_log_tail(Path::new(&line), 10).is_none());
        }
    }
    for path in [
        r"\\server\share\a.log",
        "file://server/path/a.log",
        "/etc/private.log",
        "/tmp/../etc/private.log",
    ] {
        assert!(read_log_tail(Path::new(path), 10).is_none());
    }
    let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
    std::fs::create_dir(&dir)?;
    let file = dir.join("task.log");
    let mut f = std::fs::File::create(&file)?;
    use std::io::{Seek, Write};
    f.seek(std::io::SeekFrom::Start(8 * 1024 * 1024))?;
    f.write_all(b"finished")?;
    drop(f);
    pin_test_log(&file)?;
    assert!(read_log_tail(&file, 8).is_some_and(|s| s.ends_with("finished")));
    #[cfg(unix)]
    {
        let link = dir.join("link.log");
        std::os::unix::fs::symlink(&file, &link)?;
        assert!(read_log_tail(&link, 8).is_none());
    }
    std::fs::remove_dir_all(dir)
}
