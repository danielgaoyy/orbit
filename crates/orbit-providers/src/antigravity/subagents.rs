//! Native Antigravity subagent transcript monitors, lifecycle transitions, and watch targets.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use chrono::{DateTime, Utc};
use orbit_protocol::{
    BackgroundTaskInfo, ProviderSubagentDescriptor, ProviderSubagentStatus, TimelinePayload,
    ToolCallDetail, ToolCallStatus,
};
use serde_json::Value;
use tokio::sync::mpsc;

use super::probes::truncate_preview;
use super::transcript::{
    AgyTranscriptMonitor, WakeupStep, sanitize_bg_task_id, transcript_arg_str,
};
use crate::driver::DriverEvent;

/// Maximum number of completed/failed/canceled subagent monitors retained in memory for
/// late follow-up `send_message` self-healing before oldest terminal entries are evicted.
pub(super) const MAX_TERMINAL_SUBAGENT_MONITORS: usize = 32;
/// How long a settled terminal subagent monitor (no running status, no pending background tasks)
/// is kept before eviction stops polling `std::fs::metadata()` and releases its OS watches.
pub(super) const TERMINAL_SUBAGENT_IDLE_TTL: Duration = Duration::from_secs(300);

pub(super) fn collect_agy_watch_targets(
    transcript_monitor: &AgyTranscriptMonitor,
    subagent_monitors: &HashMap<String, AgySubagentMonitorEntry>,
) -> Vec<PathBuf> {
    let mut dirs = transcript_monitor.watch_dirs();
    for entry in subagent_monitors.values() {
        dirs.extend(entry.monitor.watch_dirs());
    }
    dirs
}

pub(super) fn extract_system_message_content(raw: &str) -> Option<String> {
    let idx = raw.find("content=")?;
    let body = raw[idx + "content=".len()..]
        .trim_end()
        .trim_end_matches("</SYSTEM_MESSAGE>")
        .trim();
    if body.is_empty() {
        None
    } else {
        Some(body.to_string())
    }
}

pub(super) fn is_send_message_tool_name(name: &str) -> bool {
    let trimmed = name.trim();
    let without_run = trimmed
        .strip_prefix("Run ")
        .or_else(|| trimmed.strip_prefix("run "))
        .unwrap_or(trimmed);
    let lower_without_run = without_run.to_ascii_lowercase();
    if lower_without_run == "send message" || lower_without_run.starts_with("send message ") {
        return true;
    }
    let first_tok = without_run.split_whitespace().next().unwrap_or("");
    let leaf = first_tok
        .rsplit([':', '/', '.'])
        .next()
        .unwrap_or(first_tok)
        .rsplit("__")
        .next()
        .unwrap_or(first_tok);
    leaf.eq_ignore_ascii_case("send_message") || leaf.eq_ignore_ascii_case("sendmessage")
}

pub(super) fn is_manage_subagents_tool_name(name: &str) -> bool {
    let trimmed = name.trim();
    let without_run = trimmed
        .strip_prefix("Run ")
        .or_else(|| trimmed.strip_prefix("run "))
        .unwrap_or(trimmed);
    let first_tok = without_run.split_whitespace().next().unwrap_or("");
    let leaf = first_tok
        .rsplit([':', '/', '.'])
        .next()
        .unwrap_or(first_tok)
        .rsplit("__")
        .next()
        .unwrap_or(first_tok);
    leaf.eq_ignore_ascii_case("manage_subagents") || leaf.eq_ignore_ascii_case("managesubagents")
}

pub(super) fn extract_uuids_from_text(text: &str) -> Vec<String> {
    let bytes = text.as_bytes();
    let mut out = Vec::new();
    if bytes.len() < 36 {
        return out;
    }
    let is_hex = |b: u8| b.is_ascii_hexdigit();
    let mut i = 0;
    while i + 36 <= bytes.len() {
        let slice = &bytes[i..i + 36];
        let matches_shape = slice[8] == b'-'
            && slice[13] == b'-'
            && slice[18] == b'-'
            && slice[23] == b'-'
            && slice[0..8].iter().all(|&b| is_hex(b))
            && slice[9..13].iter().all(|&b| is_hex(b))
            && slice[14..18].iter().all(|&b| is_hex(b))
            && slice[19..23].iter().all(|&b| is_hex(b))
            && slice[24..36].iter().all(|&b| is_hex(b));
        if matches_shape {
            let left_ok = i == 0 || !bytes[i - 1].is_ascii_alphanumeric();
            let right_ok = i + 36 == bytes.len() || !bytes[i + 36].is_ascii_alphanumeric();
            if left_ok
                && right_ok
                && let Ok(s) = std::str::from_utf8(slice)
            {
                let id = s.to_string();
                if !out.contains(&id) {
                    out.push(id);
                }
                i += 36;
                continue;
            }
        }
        i += 1;
    }
    out
}

pub(super) fn extract_manage_subagents_cancel(
    args: Option<&Value>,
    text_fallback: Option<&str>,
) -> Option<Option<Vec<String>>> {
    let action = transcript_arg_str(args, &["Action", "action"])
        .unwrap_or_default()
        .to_ascii_lowercase();
    if action == "kill_all" {
        return Some(None);
    }
    if action != "kill" {
        return None;
    }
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
        && let Some(single) = transcript_arg_str(args, &["ConversationId", "conversation_id"])
    {
        ids.push(single);
    }
    if ids.is_empty()
        && let Some(txt) = text_fallback
    {
        ids = extract_uuids_from_text(txt);
    }
    if ids.is_empty() {
        None
    } else {
        Some(Some(ids))
    }
}

pub(super) fn extract_send_message_recipient_from_detail(
    detail: &ToolCallDetail,
) -> Option<String> {
    let ToolCallDetail::Generic {
        tool_name,
        arguments_json,
    } = detail
    else {
        return None;
    };
    if !is_send_message_tool_name(tool_name) {
        return None;
    }
    let parsed: Value = serde_json::from_str(arguments_json).ok()?;
    transcript_arg_str(
        Some(&parsed),
        &[
            "Recipient",
            "recipient",
            "conversationId",
            "conversation_id",
            "agent_id",
        ],
    )
}

pub(super) struct SubagentBgTaskEntry {
    pub(super) call_id: String,
    pub(super) detail: ToolCallDetail,
    pub(super) background_task: Option<BackgroundTaskInfo>,
    pub(super) expires_at: Option<DateTime<Utc>>,
    pub(super) tracked_in_monitor: bool,
}

pub(super) struct AgySubagentMonitorEntry {
    pub(super) desc: ProviderSubagentDescriptor,
    pub(super) monitor: AgyTranscriptMonitor,
    pub(super) bg_tasks: HashMap<String, SubagentBgTaskEntry>,
    pub(super) open_tools: HashMap<String, (ToolCallDetail, Option<BackgroundTaskInfo>)>,
    pub(super) last_running_tool: Option<(String, ToolCallDetail)>,
    pub(super) settle_deferred: bool,
    pub(super) terminal_since: Option<Instant>,
}

impl AgySubagentMonitorEntry {
    pub(super) fn new(desc: ProviderSubagentDescriptor, monitor: AgyTranscriptMonitor) -> Self {
        let terminal_since = (desc.status != ProviderSubagentStatus::Running).then(Instant::now);
        Self {
            desc,
            monitor,
            bg_tasks: HashMap::new(),
            open_tools: HashMap::new(),
            last_running_tool: None,
            settle_deferred: false,
            terminal_since,
        }
    }

    pub(super) fn is_evictable_terminal(&self) -> bool {
        self.desc.status != ProviderSubagentStatus::Running
            && !self.settle_deferred
            && self.bg_tasks.is_empty()
            && self.monitor.active_bg_tasks.is_empty()
    }

    pub(super) fn sync_terminal_since(&mut self, now: Instant) {
        if self.is_evictable_terminal() {
            let _ = self.terminal_since.get_or_insert(now);
        } else {
            self.terminal_since = None;
        }
    }

    pub(super) fn prune_and_reconcile_bg_tasks(
        &mut self,
        now: DateTime<Utc>,
    ) -> Vec<TimelinePayload> {
        let stale_ids: Vec<String> = self
            .bg_tasks
            .iter()
            .filter_map(|(tid, task)| {
                let expired = task.expires_at.is_some_and(|deadline| deadline <= now);
                let silently_drained =
                    task.tracked_in_monitor && !self.monitor.active_bg_tasks.contains_key(tid);
                (expired || silently_drained).then(|| tid.clone())
            })
            .collect();
        let mut out = Vec::new();
        for tid in stale_ids {
            self.monitor.active_bg_tasks.remove(&tid);
            if let Some(task) = self.bg_tasks.remove(&tid) {
                self.open_tools.remove(&task.call_id);
                if self
                    .last_running_tool
                    .as_ref()
                    .is_some_and(|(lc, _)| lc == &task.call_id)
                {
                    self.last_running_tool = None;
                }
                out.push(TimelinePayload::ToolCall {
                    call_id: task.call_id,
                    status: ToolCallStatus::Completed,
                    detail: task.detail,
                    background_task: task.background_task,
                });
            }
        }
        out
    }

    pub(super) fn reconcile_bg_tasks_and_deferred_settlement(
        &mut self,
        now: DateTime<Utc>,
    ) -> (Vec<TimelinePayload>, Option<ProviderSubagentStatus>) {
        let mut payloads = self.prune_and_reconcile_bg_tasks(now);
        if self.settle_deferred
            && self.desc.status == ProviderSubagentStatus::Running
            && self.bg_tasks.is_empty()
            && self.monitor.active_bg_tasks.is_empty()
        {
            self.settle_deferred = false;
            payloads.extend(self.drain_open_tool_timelines(ToolCallStatus::Completed));
            self.desc.status = ProviderSubagentStatus::Completed;
            self.desc.updated_at = now;
            self.terminal_since = Some(Instant::now());
            return (payloads, Some(ProviderSubagentStatus::Completed));
        }
        (payloads, None)
    }

    pub(super) fn drain_non_background_open_tool_timelines(
        &mut self,
        final_status: ToolCallStatus,
    ) -> Vec<TimelinePayload> {
        let active_bg_calls: HashSet<String> = self
            .bg_tasks
            .values()
            .map(|task| task.call_id.clone())
            .collect();
        let non_bg_ids: Vec<String> = self
            .open_tools
            .keys()
            .filter(|cid| !active_bg_calls.contains(*cid))
            .cloned()
            .collect();
        let mut sorted_ids = non_bg_ids;
        sorted_ids.sort();
        let mut out = Vec::with_capacity(sorted_ids.len());
        for cid in sorted_ids {
            if let Some((detail, background_task)) = self.open_tools.remove(&cid) {
                out.push(TimelinePayload::ToolCall {
                    call_id: cid,
                    status: final_status,
                    detail,
                    background_task,
                });
            }
        }
        if self
            .last_running_tool
            .as_ref()
            .is_some_and(|(lc, _)| !active_bg_calls.contains(lc))
        {
            self.last_running_tool = None;
        }
        out
    }

    pub(super) fn drain_open_tool_timelines(
        &mut self,
        final_status: ToolCallStatus,
    ) -> Vec<TimelinePayload> {
        let mut seen_call_ids = HashSet::new();
        let mut out = Vec::new();
        let mut open: Vec<_> = self.open_tools.drain().collect();
        open.sort_by(|a, b| a.0.cmp(&b.0));
        for (call_id, (detail, background_task)) in open {
            seen_call_ids.insert(call_id.clone());
            out.push(TimelinePayload::ToolCall {
                call_id,
                status: final_status,
                detail,
                background_task,
            });
        }
        let mut bg: Vec<_> = self.bg_tasks.drain().collect();
        bg.sort_by(|a, b| a.1.call_id.cmp(&b.1.call_id));
        for (_, task) in bg {
            if seen_call_ids.insert(task.call_id.clone()) {
                out.push(TimelinePayload::ToolCall {
                    call_id: task.call_id,
                    status: final_status,
                    detail: task.detail,
                    background_task: task.background_task,
                });
            }
        }
        self.last_running_tool = None;
        out
    }
}

pub(super) async fn cancel_agy_subagent_monitors(
    target_ids: Option<&[String]>,
    subagent_monitors: &mut HashMap<String, AgySubagentMonitorEntry>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let now = Utc::now();
    for (sub_id, entry) in subagent_monitors.iter_mut() {
        if entry.desc.status != ProviderSubagentStatus::Running {
            continue;
        }
        let matches = match target_ids {
            None => true,
            Some(ids) => ids.iter().any(|id| id.trim() == sub_id.as_str()),
        };
        if !matches {
            continue;
        }
        for payload in entry.drain_open_tool_timelines(ToolCallStatus::Failed) {
            let _ = evt_tx
                .send(DriverEvent::ProviderSubagentTimeline {
                    subagent_id: sub_id.clone(),
                    payload,
                    dedupe_key: None,
                })
                .await;
        }
        entry.desc.status = ProviderSubagentStatus::Canceled;
        entry.desc.updated_at = now;
        entry.settle_deferred = false;
        entry.monitor.active_bg_tasks.clear();
        entry.monitor.in_wakeup = false;
        entry.sync_terminal_since(Instant::now());
        if let Some(sub_usage) = entry.monitor.take_subagent_usage(sub_id) {
            let _ = evt_tx.send(sub_usage).await;
        }
        let _ = evt_tx
            .send(DriverEvent::ProviderSubagentUpsert(entry.desc.clone()))
            .await;
    }
}

pub(super) async fn fail_agy_subagent_monitor(
    subagent_id: &str,
    subagent_monitors: &mut HashMap<String, AgySubagentMonitorEntry>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let clean_id = subagent_id.trim();
    if clean_id.is_empty() {
        return;
    }
    let Some(entry) = subagent_monitors.get_mut(clean_id) else {
        return;
    };
    if entry.desc.status != ProviderSubagentStatus::Running {
        return;
    }
    for payload in entry.drain_open_tool_timelines(ToolCallStatus::Failed) {
        let _ = evt_tx
            .send(DriverEvent::ProviderSubagentTimeline {
                subagent_id: clean_id.to_string(),
                payload,
                dedupe_key: None,
            })
            .await;
    }
    entry.desc.status = ProviderSubagentStatus::Failed;
    entry.desc.updated_at = Utc::now();
    entry.settle_deferred = false;
    entry.monitor.active_bg_tasks.clear();
    entry.monitor.in_wakeup = false;
    entry.sync_terminal_since(Instant::now());
    if let Some(sub_usage) = entry.monitor.take_subagent_usage(clean_id) {
        let _ = evt_tx.send(sub_usage).await;
    }
    let _ = evt_tx
        .send(DriverEvent::ProviderSubagentUpsert(entry.desc.clone()))
        .await;
}

pub(super) async fn resume_agy_subagent_monitor(
    recipient_id: &str,
    subagent_monitors: &mut HashMap<String, AgySubagentMonitorEntry>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let clean_id = recipient_id.trim();
    if clean_id.is_empty() {
        return;
    }
    let Some(entry) = subagent_monitors.get_mut(clean_id) else {
        return;
    };
    entry.settle_deferred = false;
    entry.monitor.in_wakeup = true;
    entry.terminal_since = None;
    if entry.desc.status != ProviderSubagentStatus::Running {
        entry.desc.status = ProviderSubagentStatus::Running;
        entry.desc.updated_at = Utc::now();
        let _ = evt_tx
            .send(DriverEvent::ProviderSubagentUpsert(entry.desc.clone()))
            .await;
    }
}

pub(super) fn apply_subagent_wakeup_steps(
    entry: &mut AgySubagentMonitorEntry,
    steps: Vec<WakeupStep>,
    force_terminal_cancel: bool,
) -> (
    Vec<(TimelinePayload, Option<String>)>,
    Option<ProviderSubagentStatus>,
) {
    let mut payloads: Vec<(TimelinePayload, Option<String>)> = Vec::new();
    let mut status_transition: Option<ProviderSubagentStatus> = None;
    for wake_ev in steps {
        match wake_ev {
            WakeupStep::Started { .. } => {
                entry.settle_deferred = false;
                if !force_terminal_cancel && entry.desc.status != ProviderSubagentStatus::Running {
                    entry.desc.status = ProviderSubagentStatus::Running;
                    entry.desc.updated_at = Utc::now();
                    status_transition = Some(ProviderSubagentStatus::Running);
                }
            }
            WakeupStep::UserMessage { id, text } => {
                entry.settle_deferred = false;
                if !force_terminal_cancel && entry.desc.status != ProviderSubagentStatus::Running {
                    entry.desc.status = ProviderSubagentStatus::Running;
                    entry.desc.updated_at = Utc::now();
                    status_transition = Some(ProviderSubagentStatus::Running);
                }
                payloads.push((
                    TimelinePayload::UserPrompt {
                        message_id: id,
                        text,
                        badges: Vec::new(),
                    },
                    None,
                ));
            }
            WakeupStep::Thinking { id, text } => {
                entry.settle_deferred = false;
                if !force_terminal_cancel && entry.desc.status != ProviderSubagentStatus::Running {
                    entry.desc.status = ProviderSubagentStatus::Running;
                    entry.desc.updated_at = Utc::now();
                    status_transition = Some(ProviderSubagentStatus::Running);
                }
                payloads.push((
                    TimelinePayload::AssistantThinking { item_id: id, text },
                    None,
                ));
            }
            WakeupStep::Message { id, text } => {
                entry.settle_deferred = false;
                if !force_terminal_cancel && entry.desc.status != ProviderSubagentStatus::Running {
                    entry.desc.status = ProviderSubagentStatus::Running;
                    entry.desc.updated_at = Utc::now();
                    status_transition = Some(ProviderSubagentStatus::Running);
                }
                payloads.push((
                    TimelinePayload::AssistantMessage {
                        item_id: id,
                        text,
                        streaming: false,
                    },
                    None,
                ));
            }
            WakeupStep::Tool {
                call_id,
                status,
                detail,
            } => {
                if status == ToolCallStatus::Running {
                    entry.settle_deferred = false;
                }
                if !force_terminal_cancel && entry.desc.status != ProviderSubagentStatus::Running {
                    entry.desc.status = ProviderSubagentStatus::Running;
                    entry.desc.updated_at = Utc::now();
                    status_transition = Some(ProviderSubagentStatus::Running);
                }
                if status == ToolCallStatus::Running {
                    let existing_bg = entry
                        .open_tools
                        .get(&call_id)
                        .and_then(|(_, bg)| bg.clone());
                    entry
                        .open_tools
                        .insert(call_id.clone(), (detail.clone(), existing_bg));
                    entry.last_running_tool = Some((call_id.clone(), detail.clone()));
                } else {
                    entry.open_tools.remove(&call_id);
                    entry.bg_tasks.retain(|tid, task| {
                        let keep = task.call_id != call_id;
                        if !keep {
                            entry.monitor.active_bg_tasks.remove(tid);
                        }
                        keep
                    });
                    if entry
                        .last_running_tool
                        .as_ref()
                        .is_some_and(|(cid, _)| cid == &call_id)
                    {
                        entry.last_running_tool = None;
                    }
                }
                payloads.push((
                    TimelinePayload::ToolCall {
                        call_id,
                        status,
                        detail,
                        background_task: None,
                    },
                    None,
                ));
            }
            WakeupStep::BackgroundTaskStarted {
                task_id,
                call_id,
                description,
                log_path,
                command,
                expires_at,
                ..
            } => {
                if !force_terminal_cancel && entry.desc.status != ProviderSubagentStatus::Running {
                    entry.desc.status = ProviderSubagentStatus::Running;
                    entry.desc.updated_at = Utc::now();
                    status_transition = Some(ProviderSubagentStatus::Running);
                }
                let (cid, det) = if let Some(c) = call_id {
                    let matched = entry
                        .open_tools
                        .get(&c)
                        .map(|(d, _)| d.clone())
                        .or_else(|| {
                            entry
                                .last_running_tool
                                .as_ref()
                                .filter(|(lc, _)| lc == &c)
                                .map(|(_, d)| d.clone())
                        })
                        .unwrap_or_else(|| ToolCallDetail::Shell {
                            command: command
                                .clone()
                                .or_else(|| description.clone())
                                .unwrap_or_else(|| "Background task".to_string()),
                            cwd: None,
                            exit_code: None,
                            output_preview: None,
                        });
                    (c, matched)
                } else if let Some((lc, ld)) = entry.last_running_tool.clone() {
                    (lc, ld)
                } else {
                    (
                        format!("sub_bg_{}", sanitize_bg_task_id(&task_id)),
                        ToolCallDetail::Shell {
                            command: command
                                .clone()
                                .or_else(|| description.clone())
                                .unwrap_or_else(|| "Background task".to_string()),
                            cwd: None,
                            exit_code: None,
                            output_preview: None,
                        },
                    )
                };
                let bg_info = BackgroundTaskInfo {
                    task_id: Some(task_id.clone()),
                    label: description,
                    log_path,
                };
                let tracked_in_monitor = entry.monitor.active_bg_tasks.contains_key(&task_id);
                entry.settle_deferred = false;
                entry
                    .open_tools
                    .insert(cid.clone(), (det.clone(), Some(bg_info.clone())));
                entry.bg_tasks.insert(
                    task_id,
                    SubagentBgTaskEntry {
                        call_id: cid.clone(),
                        detail: det.clone(),
                        background_task: Some(bg_info.clone()),
                        expires_at,
                        tracked_in_monitor,
                    },
                );
                payloads.push((
                    TimelinePayload::ToolCall {
                        call_id: cid,
                        status: ToolCallStatus::Running,
                        detail: det,
                        background_task: Some(bg_info),
                    },
                    None,
                ));
            }
            WakeupStep::BackgroundTaskCompleted { task_id, canceled } => {
                entry.monitor.active_bg_tasks.remove(&task_id);
                if let Some(task) = entry.bg_tasks.remove(&task_id) {
                    entry.open_tools.remove(&task.call_id);
                    if entry
                        .last_running_tool
                        .as_ref()
                        .is_some_and(|(lc, _)| lc == &task.call_id)
                    {
                        entry.last_running_tool = None;
                    }
                    payloads.push((
                        TimelinePayload::ToolCall {
                            call_id: task.call_id,
                            status: if canceled {
                                ToolCallStatus::Failed
                            } else {
                                ToolCallStatus::Completed
                            },
                            detail: task.detail,
                            background_task: task.background_task,
                        },
                        None,
                    ));
                }
            }
            WakeupStep::Settled => {
                payloads.extend(
                    entry
                        .prune_and_reconcile_bg_tasks(Utc::now())
                        .into_iter()
                        .map(|p| (p, None)),
                );
                if entry.bg_tasks.is_empty() && entry.monitor.active_bg_tasks.is_empty() {
                    entry.settle_deferred = false;
                    payloads.extend(
                        entry
                            .drain_open_tool_timelines(ToolCallStatus::Completed)
                            .into_iter()
                            .map(|p| (p, None)),
                    );
                    entry.desc.status = ProviderSubagentStatus::Completed;
                    entry.desc.updated_at = Utc::now();
                    status_transition = Some(ProviderSubagentStatus::Completed);
                } else {
                    entry.settle_deferred = true;
                    payloads.extend(
                        entry
                            .drain_non_background_open_tool_timelines(ToolCallStatus::Completed)
                            .into_iter()
                            .map(|p| (p, None)),
                    );
                }
            }
            WakeupStep::Failed { message } => {
                entry.settle_deferred = false;
                entry.monitor.active_bg_tasks.clear();
                payloads.extend(
                    entry
                        .drain_open_tool_timelines(ToolCallStatus::Failed)
                        .into_iter()
                        .map(|p| (p, None)),
                );
                entry.desc.status = ProviderSubagentStatus::Failed;
                entry.desc.subtitle = Some(message);
                entry.desc.updated_at = Utc::now();
                status_transition = Some(ProviderSubagentStatus::Failed);
            }
            WakeupStep::Notice {
                level,
                message,
                dedupe_key,
            } => {
                let next_payload = TimelinePayload::Notice { level, message };
                if let Some(ref k) = dedupe_key
                    && let Some((prev_payload, Some(prev_k))) = payloads.last_mut()
                    && prev_k == k
                {
                    let is_downgrade = match (&*prev_payload, &next_payload) {
                        (
                            TimelinePayload::Notice {
                                level: prev_level,
                                message: prev_msg,
                            },
                            TimelinePayload::Notice {
                                level: next_level,
                                message: next_msg,
                            },
                        ) => match (
                            orbit_protocol::parse_api_retry_notice(prev_msg),
                            orbit_protocol::parse_api_retry_notice(next_msg),
                        ) {
                            (Some(prev_r), Some(next_r)) => {
                                next_r.attempt < prev_r.attempt
                                    || (next_r.attempt == prev_r.attempt
                                        && prev_level == "error"
                                        && next_level != "error"
                                        && !next_r.already_recovered)
                            }
                            _ => false,
                        },
                        _ => false,
                    };
                    if !is_downgrade {
                        *prev_payload = next_payload;
                    }
                } else {
                    payloads.push((next_payload, dedupe_key));
                }
            }
            WakeupStep::SubagentSpawned { .. }
            | WakeupStep::SubagentMessaged { .. }
            | WakeupStep::SubagentsCanceled { .. } => {}
        }
    }
    if !force_terminal_cancel && (entry.settle_deferred || !entry.bg_tasks.is_empty()) {
        let (reconciled_payloads, deferred_transition) =
            entry.reconcile_bg_tasks_and_deferred_settlement(Utc::now());
        payloads.extend(reconciled_payloads.into_iter().map(|p| (p, None)));
        if let Some(transition) = deferred_transition {
            status_transition = Some(transition);
        }
    }
    if force_terminal_cancel && entry.desc.status == ProviderSubagentStatus::Running {
        entry.settle_deferred = false;
        entry.monitor.active_bg_tasks.clear();
        payloads.extend(
            entry
                .drain_open_tool_timelines(ToolCallStatus::Failed)
                .into_iter()
                .map(|p| (p, None)),
        );
        entry.desc.status = ProviderSubagentStatus::Canceled;
        entry.desc.updated_at = Utc::now();
        entry.monitor.in_wakeup = false;
        status_transition = Some(ProviderSubagentStatus::Canceled);
    }
    entry.sync_terminal_since(Instant::now());
    (payloads, status_transition)
}

/// Evicts settled terminal subagent monitors that have exceeded `idle_ttl` or the bounded
/// `max_terminal` cap so long-running sessions never leak memory, OS watches, or `stat()` calls
/// on dead historical subagents. Active (`Running`, `settle_deferred`, or open background tasks)
/// subagents are NEVER evicted.
pub(super) fn prune_terminal_subagent_monitors(
    subagent_monitors: &mut HashMap<String, AgySubagentMonitorEntry>,
    now: Instant,
    max_terminal: usize,
    idle_ttl: Duration,
) -> usize {
    let mut expired_ids: Vec<String> = Vec::new();
    let mut surviving_terminal: Vec<(String, Instant, DateTime<Utc>)> = Vec::new();

    for (sub_id, entry) in subagent_monitors.iter_mut() {
        if !entry.is_evictable_terminal() {
            entry.terminal_since = None;
            continue;
        }
        let settled_at = *entry.terminal_since.get_or_insert(now);
        if now.saturating_duration_since(settled_at) >= idle_ttl {
            expired_ids.push(sub_id.clone());
        } else {
            surviving_terminal.push((sub_id.clone(), settled_at, entry.desc.updated_at));
        }
    }

    let mut evicted = 0usize;
    for id in expired_ids {
        if subagent_monitors.remove(&id).is_some() {
            evicted += 1;
        }
    }

    if surviving_terminal.len() > max_terminal {
        surviving_terminal.sort_by(|a, b| {
            a.1.cmp(&b.1)
                .then_with(|| a.2.cmp(&b.2))
                .then_with(|| a.0.cmp(&b.0))
        });
        let overflow = surviving_terminal.len() - max_terminal;
        for (id, _, _) in surviving_terminal.into_iter().take(overflow) {
            if subagent_monitors.remove(&id).is_some() {
                evicted += 1;
            }
        }
    }
    evicted
}

pub(super) fn prune_terminal_subagent_monitors_default(
    subagent_monitors: &mut HashMap<String, AgySubagentMonitorEntry>,
) -> usize {
    prune_terminal_subagent_monitors(
        subagent_monitors,
        Instant::now(),
        MAX_TERMINAL_SUBAGENT_MONITORS,
        TERMINAL_SUBAGENT_IDLE_TTL,
    )
}

pub(super) async fn poll_agy_subagent_monitor(
    sub_id: &str,
    entry: &mut AgySubagentMonitorEntry,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let steps = entry.monitor.poll_post_turn_wakeup_async().await;
    let prev_status = entry.desc.status;
    let prev_model = entry.desc.model.clone();
    let (payloads, status_transition) = if steps.is_empty() {
        if !entry.settle_deferred && entry.bg_tasks.is_empty() {
            return;
        }
        let (reconciled_payloads, deferred_transition) =
            entry.reconcile_bg_tasks_and_deferred_settlement(Utc::now());
        if reconciled_payloads.is_empty() && deferred_transition.is_none() {
            return;
        }
        (
            reconciled_payloads.into_iter().map(|p| (p, None)).collect(),
            deferred_transition,
        )
    } else {
        apply_subagent_wakeup_steps(entry, steps, false)
    };
    if let Some(ref observed) = entry.monitor.observed_model
        && entry.desc.model.as_deref() != Some(observed.as_str())
    {
        entry.desc.model = Some(observed.clone());
    }
    let model_changed = entry.desc.model != prev_model;
    // If the subagent transitioned back to Running (resume/follow-up turn) or discovered its model,
    // upsert BEFORE streaming the new turn's timeline items so clients reflect it immediately.
    if (status_transition == Some(ProviderSubagentStatus::Running)
        && prev_status != ProviderSubagentStatus::Running)
        || (model_changed && status_transition.is_none())
    {
        let _ = evt_tx
            .send(DriverEvent::ProviderSubagentUpsert(entry.desc.clone()))
            .await;
    }
    for (payload, dedupe_key) in payloads {
        let _ = evt_tx
            .send(DriverEvent::ProviderSubagentTimeline {
                subagent_id: sub_id.to_string(),
                payload,
                dedupe_key,
            })
            .await;
    }
    if matches!(
        status_transition,
        Some(
            ProviderSubagentStatus::Completed
                | ProviderSubagentStatus::Failed
                | ProviderSubagentStatus::Canceled
        )
    ) {
        if let Some(sub_usage) = entry.monitor.take_subagent_usage(sub_id) {
            let _ = evt_tx.send(sub_usage).await;
        }
        let _ = evt_tx
            .send(DriverEvent::ProviderSubagentUpsert(entry.desc.clone()))
            .await;
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn register_agy_subagent_monitor_in_dir(
    parent_agent_id: &str,
    child_conv_id: &str,
    role: &str,
    prompt_preview: &str,
    is_historical: bool,
    force_canceled: bool,
    data_dir: Option<&Path>,
    subagent_monitors: &mut HashMap<String, AgySubagentMonitorEntry>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let clean_id = child_conv_id.trim();
    if clean_id.is_empty() || clean_id.starts_with("ag_") {
        return;
    }
    if subagent_monitors.contains_key(clean_id) {
        if force_canceled {
            let target = vec![clean_id.to_string()];
            cancel_agy_subagent_monitors(Some(&target), subagent_monitors, evt_tx).await;
        }
        return;
    }
    let now = Utc::now();
    let title = if role.trim().is_empty() || role.trim().eq_ignore_ascii_case("subagent") {
        "Subagent".to_string()
    } else {
        role.trim().to_string()
    };
    let subtitle = if !prompt_preview.trim().is_empty() {
        Some(truncate_preview(prompt_preview.trim(), 240))
    } else {
        Some("Antigravity".into())
    };
    let desc = ProviderSubagentDescriptor {
        subagent_id: clean_id.to_string(),
        parent_agent_id: parent_agent_id.to_string(),
        parent_subagent_id: None,
        title,
        subtitle,
        model: None,
        status: if force_canceled {
            ProviderSubagentStatus::Canceled
        } else {
            ProviderSubagentStatus::Running
        },
        created_at: now,
        updated_at: now,
    };
    let sub_mon = match data_dir {
        Some(dir) => AgyTranscriptMonitor::from_brain_dir_subagent(
            dir.join("brain").join(clean_id),
            clean_id,
        ),
        None => AgyTranscriptMonitor::new_subagent(clean_id),
    };
    let mut entry = AgySubagentMonitorEntry::new(desc, sub_mon);

    if is_historical || force_canceled {
        if entry.monitor.active_path().is_none() {
            // Historical/canceled subagent without transcript on disk: settle immediately without Running flash.
            entry.desc.status = if force_canceled {
                ProviderSubagentStatus::Canceled
            } else {
                ProviderSubagentStatus::Completed
            };
            entry.monitor.in_wakeup = false;
            entry.sync_terminal_since(Instant::now());
            let _ = evt_tx
                .send(DriverEvent::ProviderSubagentUpsert(entry.desc.clone()))
                .await;
            subagent_monitors.insert(clean_id.to_string(), entry);
            prune_terminal_subagent_monitors_default(subagent_monitors);
            return;
        }
        let initial_steps = entry.monitor.poll_post_turn_wakeup_async().await;
        entry.monitor.discard_historical_usage();
        let (initial_timeline, _) =
            apply_subagent_wakeup_steps(&mut entry, initial_steps, force_canceled);
        if let Some(ref observed) = entry.monitor.observed_model {
            entry.desc.model = Some(observed.clone());
        }
        let _ = evt_tx
            .send(DriverEvent::ProviderSubagentUpsert(entry.desc.clone()))
            .await;
        for (payload, dedupe_key) in initial_timeline {
            let _ = evt_tx
                .send(DriverEvent::ProviderSubagentTimeline {
                    subagent_id: clean_id.to_string(),
                    payload,
                    dedupe_key,
                })
                .await;
        }
        subagent_monitors.insert(clean_id.to_string(), entry);
        prune_terminal_subagent_monitors_default(subagent_monitors);
        return;
    }

    let _ = evt_tx
        .send(DriverEvent::ProviderSubagentUpsert(entry.desc.clone()))
        .await;
    poll_agy_subagent_monitor(clean_id, &mut entry, evt_tx).await;
    subagent_monitors.insert(clean_id.to_string(), entry);
    prune_terminal_subagent_monitors_default(subagent_monitors);
}
