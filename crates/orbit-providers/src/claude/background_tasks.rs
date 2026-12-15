//! Background commands, timers, and provider subagent events from Claude Code.

use std::collections::{HashMap, HashSet};

use chrono::Utc;
use orbit_protocol::{
    AgentStatus, BackgroundTaskInfo, ProviderSubagentDescriptor, ProviderSubagentStatus,
    TimelinePayload, ToolCallDetail, ToolCallStatus,
};
use serde_json::{Value, json};
use tokio::sync::mpsc;
use uuid::Uuid;

use super::{ClaudeActorState, truncate_claude};
use crate::driver::DriverEvent;

pub(super) const MAX_DECLARED_CLAUDE_TASKS: usize = 256;

/// Evicts oldest terminal (non-`Running`) subagent descriptors from `declared_tasks` (and their
/// reverse mappings in `tool_use_to_task`) once the map exceeds `max_entries`, while preserving
/// every still-`Running` subagent.
pub(super) fn prune_completed_declared_tasks(
    declared_tasks: &mut HashMap<String, ProviderSubagentDescriptor>,
    tool_use_to_task: &mut HashMap<String, String>,
    max_entries: usize,
) {
    if declared_tasks.len() <= max_entries {
        return;
    }
    let mut terminal: Vec<(String, chrono::DateTime<Utc>)> = declared_tasks
        .iter()
        .filter(|(_, d)| d.status != ProviderSubagentStatus::Running)
        .map(|(k, d)| (k.clone(), d.updated_at))
        .collect();
    terminal.sort_by_key(|(_, ts)| *ts);
    let to_remove = declared_tasks.len().saturating_sub(max_entries);
    let mut removed_ids: HashSet<String> = HashSet::new();
    for (tid, _) in terminal.into_iter().take(to_remove) {
        declared_tasks.remove(&tid);
        removed_ids.insert(tid);
    }
    if !removed_ids.is_empty() {
        tool_use_to_task.retain(|_, tid| !removed_ids.contains(tid));
    }
}

pub(super) fn hydrate_reattached_claude_bg_tasks(
    persisted: &[crate::PersistedBackgroundTask],
    tool_cache: &mut crate::driver::ToolCallCache<ToolCallDetail>,
    bg_bash_tasks: &mut HashMap<String, (String, ToolCallDetail, BackgroundTaskInfo)>,
    bg_tool_use_to_task: &mut HashMap<String, String>,
    bg_tool_uses: &mut HashMap<String, BackgroundTaskInfo>,
) {
    for item in persisted {
        tool_cache.insert(item.call_id.clone(), item.detail.clone());
        let Some(ref bg_info) = item.info else {
            continue;
        };
        let task_id = bg_info
            .task_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| item.call_id.clone());
        bg_tool_use_to_task.insert(item.call_id.clone(), task_id.clone());
        bg_tool_uses.insert(item.call_id.clone(), bg_info.clone());
        bg_bash_tasks.insert(
            task_id,
            (item.call_id.clone(), item.detail.clone(), bg_info.clone()),
        );
    }
}

#[allow(clippy::too_many_arguments)]
async fn handle_claude_task_notification(
    parent_agent_id: &str,
    is_reattached: bool,
    val: &Value,
    bg_bash_tasks: &mut HashMap<String, (String, ToolCallDetail, BackgroundTaskInfo)>,
    bg_tool_use_to_task: &mut HashMap<String, String>,
    bg_tool_uses: &mut HashMap<String, BackgroundTaskInfo>,
    tool_cache: &mut crate::driver::ToolCallCache<ToolCallDetail>,
    declared_tasks: &mut HashMap<String, ProviderSubagentDescriptor>,
    tool_use_to_task: &mut HashMap<String, String>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let raw_task_id = val
        .get("task_id")
        .and_then(|v| v.as_str())
        .map(ToOwned::to_owned);
    let raw_tool_use_id = val
        .get("tool_use_id")
        .and_then(|v| v.as_str())
        .map(ToOwned::to_owned);
    let bg_tid = raw_task_id
        .clone()
        .filter(|id| bg_bash_tasks.contains_key(id))
        .or_else(|| {
            raw_tool_use_id
                .as_deref()
                .and_then(|id| bg_tool_use_to_task.get(id).cloned())
        });
    if let Some(tid) = bg_tid
        && let Some((call_id, mut detail, mut bg_info)) = bg_bash_tasks.remove(&tid)
    {
        bg_tool_use_to_task.remove(&call_id);
        bg_tool_uses.remove(&call_id);
        tool_cache.complete(&call_id);
        if bg_info.log_path.is_none() {
            bg_info.log_path = val
                .get("output_file")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
        }
        let st = val
            .get("status")
            .and_then(|v| v.as_str())
            .unwrap_or("completed");
        let is_failed = matches!(
            st,
            "failed" | "error" | "stopped" | "canceled" | "cancelled"
        );
        if let Some(summary) = val
            .get("summary")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            && let ToolCallDetail::Shell {
                ref mut output_preview,
                ref mut exit_code,
                ..
            } = detail
        {
            *output_preview = Some(truncate_claude(summary, 800));
            if exit_code.is_none() {
                *exit_code = Some(if is_failed { 1 } else { 0 });
            }
        }
        let _ = evt_tx
            .send(DriverEvent::ToolCall {
                call_id,
                status: if is_failed {
                    ToolCallStatus::Failed
                } else {
                    ToolCallStatus::Completed
                },
                detail,
                background_task: Some(bg_info),
            })
            .await;
        return;
    }
    let lookup_id = raw_task_id.or_else(|| {
        raw_tool_use_id
            .as_deref()
            .and_then(|id| tool_use_to_task.get(id).cloned())
    });
    if let Some(tid) = lookup_id {
        let st = val
            .get("status")
            .and_then(|v| v.as_str())
            .unwrap_or("completed");
        let terminal_status = match st {
            "failed" | "error" => ProviderSubagentStatus::Failed,
            "stopped" | "canceled" | "cancelled" => ProviderSubagentStatus::Canceled,
            _ => ProviderSubagentStatus::Completed,
        };
        let now = Utc::now();
        let desc = if let Some(existing) = declared_tasks.get_mut(&tid) {
            existing.status = terminal_status;
            existing.updated_at = now;
            existing.clone()
        } else {
            let task_type = val.get("task_type").and_then(|v| v.as_str());
            let skip_transcript = val
                .get("skip_transcript")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            // Only synthesize an undeclared terminal subagent after a daemon hot-restart
            // (`is_reattached == true`), and never for background bash or skipped transcripts.
            if !is_reattached || task_type == Some("local_bash") || skip_transcript {
                return;
            }
            let title = val
                .get("description")
                .or_else(|| val.get("title"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(tid.as_str())
                .to_string();
            let model = val
                .get("model")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
            let synthesized = ProviderSubagentDescriptor {
                subagent_id: tid.clone(),
                parent_agent_id: parent_agent_id.to_string(),
                parent_subagent_id: None,
                title,
                subtitle: None,
                model,
                status: terminal_status,
                created_at: now,
                updated_at: now,
            };
            declared_tasks.insert(tid.clone(), synthesized.clone());
            synthesized
        };
        prune_completed_declared_tasks(declared_tasks, tool_use_to_task, MAX_DECLARED_CLAUDE_TASKS);
        let _ = evt_tx.send(DriverEvent::ProviderSubagentUpsert(desc)).await;
        if let Some(summary) = val.get("summary").and_then(|v| v.as_str())
            && !summary.trim().is_empty()
        {
            let _ = evt_tx
                .send(DriverEvent::ProviderSubagentTimeline {
                    subagent_id: tid,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: format!("task_notif_{}", Uuid::new_v4().simple()),
                        text: summary.to_string(),
                        streaming: false,
                    },
                    dedupe_key: None,
                })
                .await;
        }
    }
}

pub(super) fn claude_waiting_summary(
    bg_bash_tasks: &HashMap<String, (String, ToolCallDetail, BackgroundTaskInfo)>,
    declared_tasks: &HashMap<String, ProviderSubagentDescriptor>,
) -> orbit_protocol::AgentWaitingSummary {
    let mut timers: u32 = 0;
    let mut background_tasks: u32 = 0;
    for (_, detail, bg_info) in bg_bash_tasks.values() {
        let is_timer = matches!(
            detail,
            ToolCallDetail::Generic { tool_name, .. }
                if tool_name.eq_ignore_ascii_case("schedule")
                    || tool_name.eq_ignore_ascii_case("croncreate")
        ) || bg_info.label.as_deref().is_some_and(|l| {
            let lower = l.trim().to_ascii_lowercase();
            lower.starts_with("timer:") || lower.starts_with("cron:")
        });
        if is_timer {
            timers = timers.saturating_add(1);
        } else {
            background_tasks = background_tasks.saturating_add(1);
        }
    }
    let subagents = declared_tasks
        .values()
        .filter(|d| d.status == ProviderSubagentStatus::Running)
        .count() as u32;
    orbit_protocol::AgentWaitingSummary {
        timers,
        subagents,
        background_tasks,
        goals: 0,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ClaudeBgTaskKind {
    Shell,
    Timer,
}

fn classify_claude_background_task_type(task_type: &str) -> Option<ClaudeBgTaskKind> {
    let lower = task_type.trim().to_ascii_lowercase();
    if lower == "local_bash" {
        Some(ClaudeBgTaskKind::Shell)
    } else if matches!(
        lower.as_str(),
        "local_timer" | "timer" | "cron" | "schedule" | "monitor" | "local_monitor"
    ) || lower.contains("timer")
        || lower.contains("cron")
        || lower.contains("schedule")
        || lower.contains("monitor")
    {
        Some(ClaudeBgTaskKind::Timer)
    } else {
        None
    }
}

impl ClaudeActorState {
    pub(super) async fn handle_task_started(&mut self, val: &Value) {
        let task_type = val
            .get("task_type")
            .and_then(|v| v.as_str())
            .unwrap_or("local_agent");
        let skip_transcript = val
            .get("skip_transcript")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        if let Some(bg_kind) = classify_claude_background_task_type(task_type) {
            let task_id = val
                .get("task_id")
                .or_else(|| val.get("tool_use_id"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            if !task_id.is_empty() {
                let call_id = val
                    .get("tool_use_id")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .map(ToOwned::to_owned)
                    .unwrap_or_else(|| format!("claude_bg_{task_id}"));
                let desc = val
                    .get("description")
                    .or_else(|| val.get("summary"))
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned);
                let log_path = val
                    .get("output_file")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned);
                let bg_info = BackgroundTaskInfo {
                    task_id: Some(task_id.clone()),
                    label: desc.clone(),
                    log_path,
                };
                let detail = self
                    .core
                    .tool_cache
                    .get(&call_id)
                    .cloned()
                    .unwrap_or_else(|| match bg_kind {
                        ClaudeBgTaskKind::Shell => ToolCallDetail::Shell {
                            command: desc.clone().unwrap_or_else(|| "Background command".into()),
                            cwd: None,
                            exit_code: None,
                            output_preview: None,
                        },
                        ClaudeBgTaskKind::Timer => ToolCallDetail::Generic {
                            tool_name: "schedule".to_string(),
                            arguments_json: json!({
                                "task_type": task_type,
                                "description": desc,
                            })
                            .to_string(),
                        },
                    });
                self.core.tool_cache.insert(call_id.clone(), detail.clone());
                self.bg_tool_use_to_task
                    .insert(call_id.clone(), task_id.clone());
                self.bg_tool_uses.insert(call_id.clone(), bg_info.clone());
                self.bg_bash_tasks
                    .insert(task_id, (call_id.clone(), detail.clone(), bg_info.clone()));
                let _ = self
                    .evt_tx
                    .send(DriverEvent::ToolCall {
                        call_id,
                        status: ToolCallStatus::Running,
                        detail,
                        background_task: Some(bg_info),
                    })
                    .await;
            }
        } else if !skip_transcript {
            let task_id = val
                .get("task_id")
                .or_else(|| val.get("tool_use_id"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            if !task_id.is_empty() {
                if let Some(tuid) = val.get("tool_use_id").and_then(|v| v.as_str()) {
                    self.tool_use_to_task
                        .insert(tuid.to_string(), task_id.clone());
                }
                let title = val
                    .get("description")
                    .or_else(|| val.get("summary"))
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or(if task_type == "local_workflow" {
                        "Workflow"
                    } else {
                        "Subagent"
                    })
                    .to_string();
                let parent_sub = val
                    .get("parent_tool_use_id")
                    .and_then(|v| v.as_str())
                    .and_then(|p| self.tool_use_to_task.get(p).cloned());
                let model = val
                    .get("model")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned);
                let now = Utc::now();
                let desc = ProviderSubagentDescriptor {
                    subagent_id: task_id.clone(),
                    parent_agent_id: self.cfg.agent_id.clone(),
                    parent_subagent_id: parent_sub,
                    title,
                    subtitle: None,
                    model,
                    status: ProviderSubagentStatus::Running,
                    created_at: now,
                    updated_at: now,
                };
                self.declared_tasks.insert(task_id, desc.clone());
                prune_completed_declared_tasks(
                    &mut self.declared_tasks,
                    &mut self.tool_use_to_task,
                    MAX_DECLARED_CLAUDE_TASKS,
                );
                let _ = self
                    .evt_tx
                    .send(DriverEvent::ProviderSubagentUpsert(desc))
                    .await;
            }
        }
    }

    pub(super) async fn handle_task_progress(&mut self, val: &Value) {
        let lookup_id = val
            .get("task_id")
            .and_then(|v| v.as_str())
            .map(ToOwned::to_owned)
            .or_else(|| {
                val.get("tool_use_id")
                    .and_then(|v| v.as_str())
                    .and_then(|id| self.tool_use_to_task.get(id).cloned())
            });
        if let Some(tid) = lookup_id
            && let Some(desc) = self.declared_tasks.get_mut(&tid)
        {
            if let Some(title) = val
                .pointer("/patch/description")
                .or_else(|| val.get("description"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
            {
                desc.title = title.to_string();
            }
            if let Some(model) = val
                .pointer("/patch/model")
                .or_else(|| val.get("model"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                desc.model = Some(model.to_string());
            }
            desc.updated_at = Utc::now();
            let _ = self
                .evt_tx
                .send(DriverEvent::ProviderSubagentUpsert(desc.clone()))
                .await;
        }
    }

    pub(super) async fn handle_task_notification(&mut self, val: &Value) {
        handle_claude_task_notification(
            &self.cfg.agent_id,
            self.is_reattached,
            val,
            &mut self.bg_bash_tasks,
            &mut self.bg_tool_use_to_task,
            &mut self.bg_tool_uses,
            &mut self.core.tool_cache,
            &mut self.declared_tasks,
            &mut self.tool_use_to_task,
            &self.evt_tx,
        )
        .await;
        if self.active_turn_id.is_none()
            && self.autonomous_wakeup_turn_id.is_none()
            && self.bg_wait_turn_id.is_some()
        {
            let waiting_on = claude_waiting_summary(&self.bg_bash_tasks, &self.declared_tasks);
            if waiting_on.is_empty() {
                self.bg_wait_turn_id = None;
                let _ = self
                    .evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                    .await;
            } else if let Some(ref wait_tid) = self.bg_wait_turn_id {
                let _ = self
                    .evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Waiting {
                        turn_id: Some(wait_tid.clone()),
                        waiting_on,
                    }))
                    .await;
            }
        }
    }
}

#[cfg(test)]
mod tests;
