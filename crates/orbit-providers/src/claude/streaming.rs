//! Streamed message blocks, assistant messages, and completed tool calls.

use orbit_protocol::{BackgroundTaskInfo, TimelinePayload, ToolCallDetail, ToolCallStatus};
use serde_json::{Value, json};
use uuid::Uuid;

use super::usage::extract_claude_message_prompt_tokens;
use super::{
    ClaudeActorState, map_claude_tool_detail, sanitize_claude_visible_text, truncate_claude,
};
use crate::driver::DriverEvent;

impl ClaudeActorState {
    pub(super) async fn handle_stream_event(&mut self, val: &Value) {
        if val.get("parent_tool_use_id").is_some_and(|v| !v.is_null()) {
            return;
        }
        self.ensure_autonomous_wakeup_if_idle().await;
        let Some(ev) = val.get("event") else { return };
        let ev_type = ev.get("type").and_then(|v| v.as_str()).unwrap_or("");
        match ev_type {
            "message_start" => {
                if let Some(mid) = ev.pointer("/message/id").and_then(|v| v.as_str())
                    && self.active_msg_id != mid
                {
                    self.active_msg_id = mid.to_string();
                    self.streamed_blocks.clear();
                }
            }
            "content_block_start" => {
                let idx = ev.get("index").and_then(|v| v.as_u64()).unwrap_or(0);
                let btype = ev
                    .pointer("/content_block/type")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let initial_text = if btype == "text" {
                    let raw_item_id = format!("{}_{idx}", self.active_msg_id);
                    let (effective_mid, _) =
                        self.reattach_guard.resolve_replay_item_id(&raw_item_id);
                    self.deferred_open_segments
                        .take(&effective_mid)
                        .unwrap_or_default()
                } else {
                    String::new()
                };
                self.streamed_blocks.insert(idx, (btype, initial_text));
            }
            "content_block_delta" => {
                let idx = ev.get("index").and_then(|v| v.as_u64()).unwrap_or(0);
                let dtype = ev
                    .pointer("/delta/type")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                if dtype == "text_delta" {
                    let chunk = ev
                        .pointer("/delta/text")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    if !chunk.is_empty() {
                        let raw_item_id = format!("{}_{idx}", self.active_msg_id);
                        let (effective_mid, _) =
                            self.reattach_guard.resolve_replay_item_id(&raw_item_id);
                        let entry = self
                            .streamed_blocks
                            .entry(idx)
                            .or_insert_with(|| ("text".into(), String::new()));
                        if let Some(preloaded) = self.deferred_open_segments.take(&effective_mid)
                            && preloaded.len() > entry.1.len()
                        {
                            entry.1 = preloaded;
                        }
                        if !self.reattach_guard.apply_chunk(
                            &raw_item_id,
                            &mut entry.1,
                            chunk,
                            self.core.pending_frame_boundary,
                        ) {
                            return;
                        }
                        let cleaned = sanitize_claude_visible_text(&entry.1);
                        if !cleaned.is_empty() {
                            self.emitted_text_in_turn = true;
                            let _ = self
                                .evt_tx
                                .send(DriverEvent::AssistantText {
                                    item_id: effective_mid,
                                    text: cleaned.into_owned(),
                                    streaming: true,
                                })
                                .await;
                        }
                    }
                } else if dtype == "thinking_delta" {
                    let chunk = ev
                        .pointer("/delta/thinking")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    if !chunk.is_empty() {
                        let entry = self
                            .streamed_blocks
                            .entry(idx)
                            .or_insert_with(|| ("thinking".into(), String::new()));
                        entry.1.push_str(chunk);
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::ThinkingText {
                                item_id: format!("{}_th_{idx}", self.active_msg_id),
                                text: entry.1.clone(),
                            })
                            .await;
                    }
                }
            }
            "content_block_stop" => {
                let idx = ev.get("index").and_then(|v| v.as_u64()).unwrap_or(0);
                if let Some((btype, full_txt)) = self.streamed_blocks.get(&idx)
                    && btype == "text"
                {
                    let raw_item_id = format!("{}_{idx}", self.active_msg_id);
                    let (effective_mid, is_reconcile) =
                        self.reattach_guard.resolve_replay_item_id(&raw_item_id);
                    let cleaned = sanitize_claude_visible_text(full_txt);
                    if !cleaned.is_empty() {
                        let cleaned_owned = cleaned.into_owned();
                        self.last_assistant_text = Some(cleaned_owned.clone());
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::AssistantText {
                                item_id: effective_mid,
                                text: cleaned_owned,
                                streaming: is_reconcile,
                            })
                            .await;
                    }
                }
            }
            _ => {}
        }
    }

    pub(super) async fn handle_assistant_frame(&mut self, val: &Value) {
        if let Some(parent_tuid) = val.get("parent_tool_use_id").and_then(|v| v.as_str()) {
            if let Some(sub_id) = self.tool_use_to_task.get(parent_tuid).cloned()
                && let Some(blocks) = val.pointer("/message/content").and_then(|v| v.as_array())
            {
                for (i, b) in blocks.iter().enumerate() {
                    let btype = b.get("type").and_then(|v| v.as_str()).unwrap_or("");
                    if btype == "text"
                        && let Some(txt) = b.get("text").and_then(|v| v.as_str())
                        && !txt.trim().is_empty()
                    {
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::ProviderSubagentTimeline {
                                subagent_id: sub_id.clone(),
                                payload: TimelinePayload::AssistantMessage {
                                    item_id: format!("sub_{i}_{}", Uuid::new_v4().simple()),
                                    text: txt.to_string(),
                                    streaming: false,
                                },
                                dedupe_key: None,
                            })
                            .await;
                    } else if btype == "tool_use" {
                        let cid = b
                            .get("id")
                            .and_then(|v| v.as_str())
                            .unwrap_or("sub_t")
                            .to_string();
                        let name = b.get("name").and_then(|v| v.as_str()).unwrap_or("Tool");
                        let detail = map_claude_tool_detail(name, &b["input"], None);
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::ProviderSubagentTimeline {
                                subagent_id: sub_id.clone(),
                                payload: TimelinePayload::ToolCall {
                                    call_id: cid,
                                    status: ToolCallStatus::Completed,
                                    detail,
                                    background_task: None,
                                },
                                dedupe_key: None,
                            })
                            .await;
                    }
                }
            }
            return;
        }
        self.ensure_autonomous_wakeup_if_idle().await;
        if val.get("parent_tool_use_id").is_none_or(Value::is_null)
            && let Some(m) = val
                .pointer("/message/model")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
        {
            self.root_turn_model = Some(m.to_string());
        }
        if let Some(call_prompt) = extract_claude_message_prompt_tokens(val) {
            self.last_call_prompt_tokens = Some(call_prompt);
            let _ = self
                .evt_tx
                .send(DriverEvent::ContextTelemetry {
                    prompt_tokens: call_prompt,
                    context_window_tokens: None,
                })
                .await;
        }
        if !self.core.active_turn_is_historical_recovery
            && let Some(totals) = self.turn_step_usage.record(val)
        {
            let progress_model = self
                .root_turn_model
                .clone()
                .or_else(|| self.session_model.clone())
                .or_else(|| self.cfg.model.clone());
            let (last_call_cache_hit_pct, cache_reset_count) =
                self.turn_step_usage.peek_cache_telemetry();
            let _ = self
                .evt_tx
                .send(DriverEvent::TurnUsageProgress {
                    input_tokens: totals.input,
                    output_tokens: totals.output,
                    cache_read_tokens: totals.cache_read,
                    cache_write_tokens: totals.cache_write,
                    last_call_prompt_tokens: self.last_call_prompt_tokens,
                    inference_steps: (self.turn_step_usage.step_count() > 0)
                        .then_some(self.turn_step_usage.step_count()),
                    last_call_cache_hit_pct,
                    cache_reset_count,
                    reported_cost_usd: None,
                    model: progress_model,
                })
                .await;
        }
        let mid = val
            .pointer("/message/id")
            .and_then(|v| v.as_str())
            .unwrap_or("claude_msg");
        if let Some(blocks) = val.pointer("/message/content").and_then(|v| v.as_array()) {
            for (i, b) in blocks.iter().enumerate() {
                let btype = b.get("type").and_then(|v| v.as_str()).unwrap_or("");
                if btype == "tool_use" {
                    let call_id = b
                        .get("id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("toolu")
                        .to_string();
                    let name = b.get("name").and_then(|v| v.as_str()).unwrap_or("Tool");
                    let input = &b["input"];
                    if crate::managed_dispatch::is_launch(name) {
                        self.managed_dispatches.insert(call_id.clone());
                    }
                    let detail = map_claude_tool_detail(name, input, None);
                    if matches!(name, "Write" | "Edit" | "MultiEdit")
                        && let Some(fp) = input.get("file_path").and_then(|v| v.as_str())
                        && orbit_protocol::looks_like_plan_file_path(fp)
                    {
                        self.last_plan_file_path = Some(fp.to_string());
                    }
                    let bg_info = if name == "Bash"
                        && input.get("run_in_background").and_then(|v| v.as_bool()) == Some(true)
                    {
                        let info = BackgroundTaskInfo {
                            task_id: None,
                            label: input
                                .get("description")
                                .and_then(|v| v.as_str())
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .map(ToOwned::to_owned),
                            log_path: None,
                        };
                        self.bg_tool_uses.insert(call_id.clone(), info.clone());
                        Some(info)
                    } else {
                        None
                    };
                    self.core.tool_cache.insert(call_id.clone(), detail.clone());
                    let _ = self
                        .evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id,
                            status: ToolCallStatus::Running,
                            detail,
                            background_task: bg_info,
                        })
                        .await;
                } else if btype == "text"
                    && self.streamed_blocks.is_empty()
                    && let Some(txt) = b.get("text").and_then(|v| v.as_str())
                {
                    let cleaned = sanitize_claude_visible_text(txt);
                    if !cleaned.is_empty() {
                        let cleaned_owned = cleaned.into_owned();
                        let raw_item_id = format!("{mid}_{i}");
                        let (effective_mid, is_reconcile) =
                            self.reattach_guard.resolve_replay_item_id(&raw_item_id);
                        self.emitted_text_in_turn = true;
                        self.last_assistant_text = Some(cleaned_owned.clone());
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::AssistantText {
                                item_id: effective_mid,
                                text: cleaned_owned,
                                streaming: is_reconcile,
                            })
                            .await;
                    }
                }
            }
        }
    }

    pub(super) async fn handle_user_frame(&mut self, val: &Value) {
        if val.get("isReplay").and_then(|v| v.as_bool()) == Some(true) {
            return;
        }
        if let Some(blocks) = val.pointer("/message/content").and_then(|v| v.as_array()) {
            for b in blocks {
                if b.get("type").and_then(|v| v.as_str()) == Some("tool_result")
                    && let Some(call_id) = b.get("tool_use_id").and_then(|v| v.as_str())
                {
                    let is_err = b.get("is_error").and_then(|v| v.as_bool()).unwrap_or(false);
                    let out_text = extract_claude_tool_result_text(&b["content"]);
                    let keep_running_bg = !is_err
                        && (self.bg_tool_use_to_task.contains_key(call_id)
                            || (self.bg_tool_uses.contains_key(call_id)
                                && looks_like_claude_bg_launch(&out_text)));
                    let existing_bg = if keep_running_bg {
                        self.bg_tool_uses.get(call_id).cloned()
                    } else {
                        self.bg_tool_uses.remove(call_id)
                    };
                    let cached_detail = self.core.tool_cache.get(call_id).cloned();
                    let detail = match cached_detail {
                        Some(ToolCallDetail::Shell {
                            command,
                            cwd,
                            output_preview,
                            ..
                        }) => ToolCallDetail::Shell {
                            command,
                            cwd,
                            exit_code: if keep_running_bg {
                                None
                            } else {
                                Some(if is_err { 1 } else { 0 })
                            },
                            output_preview: if !out_text.trim().is_empty() {
                                Some(out_text)
                            } else {
                                output_preview
                            },
                        },
                        Some(detail) if self.managed_dispatches.remove(call_id) => {
                            crate::managed_dispatch::detail(
                                &Value::Null,
                                &b["content"],
                                Some(&detail),
                            )
                        }
                        Some(other) => other,
                        None => ToolCallDetail::Generic {
                            tool_name: "tool".into(),
                            arguments_json: if out_text.trim().is_empty() {
                                "{}".into()
                            } else {
                                json!({ "output_preview": out_text }).to_string()
                            },
                        },
                    };
                    if keep_running_bg {
                        self.core
                            .tool_cache
                            .insert(call_id.to_string(), detail.clone());
                    } else {
                        self.core.tool_cache.complete(call_id);
                    }
                    let _ = self
                        .evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: call_id.to_string(),
                            status: if is_err {
                                ToolCallStatus::Failed
                            } else if keep_running_bg {
                                ToolCallStatus::Running
                            } else {
                                ToolCallStatus::Completed
                            },
                            detail,
                            background_task: existing_bg,
                        })
                        .await;
                }
            }
        }
    }
}

fn looks_like_claude_bg_launch(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    lower.contains("running in the background")
        || lower.contains("running in background")
        || lower.contains("background task")
        || lower.contains("background shell")
}

fn extract_claude_tool_result_text(v: &Value) -> String {
    if let Some(s) = v.as_str() {
        return truncate_claude(&sanitize_claude_visible_text(s), 800);
    }
    if let Some(arr) = v.as_array() {
        let joined: String = arr
            .iter()
            .filter_map(|b| b.get("text").and_then(|t| t.as_str()))
            .collect::<Vec<_>>()
            .join("\n");
        return truncate_claude(&sanitize_claude_visible_text(&joined), 800);
    }
    String::new()
}
