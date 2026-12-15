//! Pi assistant text and reasoning segments, including replay hydration.

use std::collections::HashMap;

use serde_json::Value;
use tokio::sync::mpsc;

use crate::driver::{DriverEvent, OpenSegmentReattachProvenance};

#[derive(Default)]
pub(super) struct PiStreamSegmentState {
    turn_tag: String,
    pub(super) step_seq: u64,
    active_msg_id: Option<String>,
    active_thought_id: Option<String>,
    msg_accum: HashMap<String, String>,
    thought_accum: HashMap<String, String>,
    emitted_text_in_message: bool,
    reattach_guard: crate::driver::ReattachSegmentGuard,
    deferred_open_segments: crate::driver::DeferredOpenSegments,
    pub(super) current_frame_seq: Option<u64>,
}

impl PiStreamSegmentState {
    pub(super) fn reset_for_turn(&mut self, turn_id: &str) {
        self.reset_for_turn_with_step(turn_id, 0);
    }

    pub(super) fn reset_for_turn_with_step(&mut self, turn_id: &str, step_seq: u64) {
        self.turn_tag = turn_id.to_string();
        self.step_seq = step_seq;
        self.active_msg_id = None;
        self.active_thought_id = None;
        self.msg_accum.clear();
        self.thought_accum.clear();
        self.emitted_text_in_message = false;
        self.reattach_guard.clear();
        self.deferred_open_segments.clear();
    }

    pub(super) fn clear_active_thought(&mut self) {
        if let Some(tid) = self.active_thought_id.take() {
            self.thought_accum.remove(&tid);
        }
    }

    pub(super) async fn finalize_active_message(&mut self, evt_tx: &mpsc::Sender<DriverEvent>) {
        if let Some(mid) = self.active_msg_id.take() {
            let (effective_mid, is_reconcile) = self.reattach_guard.resolve_replay_item_id(&mid);
            if let Some(text) = self.msg_accum.remove(&effective_mid) {
                let _ = evt_tx
                    .send(DriverEvent::AssistantText {
                        item_id: effective_mid,
                        text,
                        streaming: is_reconcile,
                    })
                    .await;
            }
        }
    }

    pub(super) async fn finalize_all_messages(&mut self, evt_tx: &mpsc::Sender<DriverEvent>) {
        self.active_msg_id = None;
        self.active_thought_id = None;
        self.thought_accum.clear();
        self.deferred_open_segments.clear();
        for (mid, text) in self.msg_accum.drain() {
            let keep_open = mid.ends_with("__reconcile_replay");
            let _ = evt_tx
                .send(DriverEvent::AssistantText {
                    item_id: mid,
                    text,
                    streaming: keep_open,
                })
                .await;
        }
    }

    pub(super) fn hydrate_turn_open_segments(
        &mut self,
        turn_id: &str,
        boot_seq: u64,
        historical_open_segments: &mut HashMap<String, Vec<crate::driver::PersistedOpenSegment>>,
    ) {
        let Some(open_segs) = historical_open_segments.remove(turn_id) else {
            return;
        };
        let implicit_prefix = format!("pi_msg_{turn_id}_");
        for seg in open_segs {
            if seg.item_id.is_empty() {
                continue;
            }
            if seg.covered_through_shim_seq > 0 {
                self.reattach_guard.insert_provenance(
                    seg.item_id.clone(),
                    crate::driver::OpenSegmentReattachProvenance {
                        covered_through_shim_seq: seg.covered_through_shim_seq,
                        first_source_shim_seq: seg.effective_first_seq(),
                        has_legacy_unsequenced: false,
                        ambiguous_ring_evicted_legacy: false,
                    },
                );
            }
            if seg.effective_first_seq() > boot_seq {
                self.deferred_open_segments.insert(seg.item_id, seg.text);
                continue;
            }
            self.msg_accum.insert(seg.item_id.clone(), seg.text);
            self.emitted_text_in_message = true;
            if let Some(suffix) = seg.item_id.strip_prefix(&implicit_prefix)
                && let Ok(n) = suffix.parse::<u64>()
            {
                self.step_seq = self.step_seq.max(n);
                self.active_msg_id = Some(seg.item_id.clone());
            }
        }
    }

    pub(super) fn hydrate_live_open_segments(
        &mut self,
        open_segments: &[(String, String)],
        provenance: &HashMap<String, OpenSegmentReattachProvenance>,
        reattach_boot_seq: u64,
    ) {
        for (mid, text) in open_segments {
            if !mid.is_empty() {
                let prov = provenance.get(mid);
                let is_ambig = prov.is_some_and(|p| p.ambiguous_ring_evicted_legacy);
                let first_seq = prov.map(|p| p.effective_first_seq()).unwrap_or(0);
                if !is_ambig && first_seq > reattach_boot_seq {
                    self.deferred_open_segments
                        .insert(mid.clone(), text.clone());
                    continue;
                }
                if !is_ambig {
                    self.msg_accum.insert(mid.clone(), text.clone());
                }
                self.active_msg_id = Some(mid.clone());
                self.emitted_text_in_message = true;
            }
        }
        self.reattach_guard = crate::driver::ReattachSegmentGuard::new(provenance);
    }

    pub(super) fn start_message(&mut self) {
        self.emitted_text_in_message = false;
    }

    pub(super) async fn finish_message(&mut self, msg: &Value, evt_tx: &mpsc::Sender<DriverEvent>) {
        if !self.emitted_text_in_message
            && let Some(text) = extract_assistant_message_text(msg)
        {
            let mid = self.next_item_id("pi_msg");
            let _ = evt_tx
                .send(DriverEvent::AssistantText {
                    item_id: mid,
                    text,
                    streaming: false,
                })
                .await;
        } else {
            self.finalize_active_message(evt_tx).await;
        }
        self.clear_active_thought();
        self.emitted_text_in_message = false;
    }

    fn next_item_id(&mut self, prefix: &str) -> String {
        let turn_tag = if self.turn_tag.is_empty() {
            "init"
        } else {
            &self.turn_tag
        };
        self.step_seq += 1;
        format!("{prefix}_{turn_tag}_{}", self.step_seq)
    }

    pub(super) async fn handle_message_update(
        &mut self,
        val: &Value,
        evt_tx: &mpsc::Sender<DriverEvent>,
    ) {
        let ev = val.get("assistantMessageEvent").unwrap_or(val);
        let kind = ev.get("type").and_then(Value::as_str).unwrap_or("");
        match kind {
            "text_delta" | "text_start" => {
                let chunk = ev.get("delta").and_then(Value::as_str).unwrap_or("");
                if chunk.is_empty() {
                    return;
                }
                self.clear_active_thought();
                self.emitted_text_in_message = true;
                let mid = if let Some(ref cur) = self.active_msg_id {
                    cur.clone()
                } else {
                    let id = self.next_item_id("pi_msg");
                    self.active_msg_id = Some(id.clone());
                    id
                };
                let (effective_mid, _) = self.reattach_guard.resolve_replay_item_id(&mid);
                let deferred_preload = self.deferred_open_segments.take(&effective_mid);
                let entry = self.msg_accum.entry(effective_mid.clone()).or_default();
                if let Some(preloaded_text) = deferred_preload
                    && preloaded_text.len() > entry.len()
                {
                    *entry = preloaded_text;
                }
                if !self
                    .reattach_guard
                    .apply_chunk(&mid, entry, chunk, self.current_frame_seq)
                {
                    return;
                }
                let _ = evt_tx
                    .send(DriverEvent::AssistantText {
                        item_id: effective_mid,
                        text: entry.clone(),
                        streaming: true,
                    })
                    .await;
            }
            "text_end" => {
                if self.active_msg_id.is_some() {
                    self.finalize_active_message(evt_tx).await;
                } else if let Some(content) = ev
                    .get("content")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                {
                    self.emitted_text_in_message = true;
                    let mid = self.next_item_id("pi_msg");
                    let _ = evt_tx
                        .send(DriverEvent::AssistantText {
                            item_id: mid,
                            text: content.to_string(),
                            streaming: false,
                        })
                        .await;
                }
            }
            "thinking_delta" | "thinking_start" => {
                let chunk = ev.get("delta").and_then(Value::as_str).unwrap_or("");
                if chunk.is_empty() {
                    return;
                }
                self.finalize_active_message(evt_tx).await;
                let tid = if let Some(ref cur) = self.active_thought_id {
                    cur.clone()
                } else {
                    let id = self.next_item_id("pi_th");
                    self.active_thought_id = Some(id.clone());
                    id
                };
                let entry = self.thought_accum.entry(tid.clone()).or_default();
                entry.push_str(chunk);
                let _ = evt_tx
                    .send(DriverEvent::ThinkingText {
                        item_id: tid,
                        text: entry.clone(),
                    })
                    .await;
            }
            "thinking_end" => {
                self.clear_active_thought();
            }
            "error" => {
                let msg = ev
                    .get("error")
                    .and_then(|e| {
                        e.as_str()
                            .or_else(|| e.get("errorMessage").and_then(Value::as_str))
                            .or_else(|| e.get("message").and_then(Value::as_str))
                    })
                    .or_else(|| ev.get("reason").and_then(Value::as_str))
                    .unwrap_or("Pi model stream error")
                    .to_string();
                let _ = evt_tx
                    .send(DriverEvent::Notice {
                        level: "warning".into(),
                        message: msg,
                    })
                    .await;
            }
            _ => {}
        }
    }
}

fn extract_assistant_message_text(msg: &Value) -> Option<String> {
    if let Some(s) = msg.get("content").and_then(Value::as_str)
        && !s.is_empty()
    {
        return Some(s.to_string());
    }
    let blocks = msg.get("content").and_then(Value::as_array)?;
    let mut combined = String::new();
    for block in blocks {
        if block.get("type").and_then(Value::as_str) == Some("text")
            && let Some(t) = block.get("text").and_then(Value::as_str)
        {
            combined.push_str(t);
        }
    }
    (!combined.is_empty()).then_some(combined)
}
