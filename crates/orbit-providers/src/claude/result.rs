//! Final Claude result frames and turn settlement.

use chrono::Utc;
use orbit_protocol::{AgentStatus, ProviderSubagentStatus};
use serde_json::Value;
use uuid::Uuid;

use super::background_tasks::{
    MAX_DECLARED_CLAUDE_TASKS, claude_waiting_summary, prune_completed_declared_tasks,
};
use super::{ClaudeActorState, sanitize_claude_visible_text};
use crate::driver::{DriverEvent, emit_turn_activated};

impl ClaudeActorState {
    pub(super) async fn handle_result_frame(&mut self, val: &Value) -> bool {
        let finished_tid = self.active_turn_id.take();
        let _finished_wakeup_tid = self.autonomous_wakeup_turn_id.take();
        let turn_interrupted_for_steer = std::mem::take(&mut self.steer_interrupt_sent_for_turn);
        let was_user_interrupted = self.user_interrupted;
        let is_err = val
            .get("is_error")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let subtype = val
            .get("subtype")
            .and_then(|v| v.as_str())
            .unwrap_or("success");
        if !self.core.active_turn_is_historical_recovery {
            self.pending_perms.clear();
            self.pending_perm_order.clear();
            if was_user_interrupted || turn_interrupted_for_steer || is_err {
                let terminal = if was_user_interrupted || turn_interrupted_for_steer {
                    ProviderSubagentStatus::Canceled
                } else {
                    ProviderSubagentStatus::Failed
                };
                let now = Utc::now();
                for desc in self.declared_tasks.values_mut() {
                    if desc.status == ProviderSubagentStatus::Running {
                        desc.status = terminal;
                        desc.updated_at = now;
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::ProviderSubagentUpsert(desc.clone()))
                            .await;
                    }
                }
                prune_completed_declared_tasks(
                    &mut self.declared_tasks,
                    &mut self.tool_use_to_task,
                    MAX_DECLARED_CLAUDE_TASKS,
                );
            }
        }
        let single_call_prompt = self.last_call_prompt_tokens.take();
        let turn_root_model = self.root_turn_model.take();
        let (step_usage_sum, claude_step_count, last_call_cache_hit_pct, cache_reset_count) =
            self.turn_step_usage.reset();
        if self.core.active_turn_is_historical_recovery {
            self.result_usage_tracker.observe_historical_result(val);
        } else {
            let preferred_root_model = turn_root_model
                .as_deref()
                .or(self.session_model.as_deref())
                .or(self.cfg.model.as_deref());
            let (primary_usage, extra_model_usages) = self
                .result_usage_tracker
                .extract_turn_usages(val, preferred_root_model, step_usage_sum);
            if let Some(primary) = primary_usage {
                let _ = self
                    .evt_tx
                    .send(DriverEvent::TurnUsage {
                        input_tokens: primary.quad.input,
                        output_tokens: primary.quad.output,
                        cache_read_tokens: primary.quad.cache_read,
                        cache_write_tokens: primary.quad.cache_write,
                        last_call_prompt_tokens: single_call_prompt,
                        context_window_tokens: primary.context_window,
                        inference_steps: (claude_step_count > 0).then_some(claude_step_count),
                        last_call_cache_hit_pct,
                        cache_reset_count,
                        reported_cost_usd: primary.reported_cost_usd,
                        model: primary.model,
                    })
                    .await;
                for aux in extra_model_usages {
                    let _ = self
                        .evt_tx
                        .send(DriverEvent::SubagentTurnUsage {
                            subagent_id: format!("model:{}", aux.model),
                            input_tokens: aux.quad.input,
                            output_tokens: aux.quad.output,
                            cache_read_tokens: aux.quad.cache_read,
                            cache_write_tokens: aux.quad.cache_write,
                            last_call_prompt_tokens: None,
                            reported_cost_usd: aux.reported_cost_usd,
                            model: Some(aux.model),
                        })
                        .await;
                }
            }
        }

        self.core
            .emit_settled_active_turn(finished_tid.as_deref(), &self.evt_tx)
            .await;

        if !is_err
            && subtype == "success"
            && !self.emitted_text_in_turn
            && !was_user_interrupted
            && !turn_interrupted_for_steer
            && let Some(res_txt) = val.get("result").and_then(|v| v.as_str())
        {
            let cleaned = sanitize_claude_visible_text(res_txt);
            if !cleaned.trim().is_empty() {
                let _ = self
                    .evt_tx
                    .send(DriverEvent::AssistantText {
                        item_id: format!("slash_{}", Uuid::new_v4().simple()),
                        text: cleaned.into_owned(),
                        streaming: false,
                    })
                    .await;
            }
        }

        self.reattach_guard.clear();
        self.deferred_open_segments.clear();
        let was_historical_recovery =
            std::mem::take(&mut self.core.active_turn_is_historical_recovery);
        let replay_still_pending = self.core.is_replay_still_pending(was_historical_recovery);
        if let Some(already) = self
            .core
            .reattach_router
            .pop_ready_on_turn_end(self.core.pending_frame_boundary)
        {
            self.activate_reattach_turn(already, false).await;
        } else if was_historical_recovery
            && !self.core.reattach_router.has_pending_turns()
            && let Some(suspended) = self.suspended_live_turn.take()
        {
            let tid = self.restore_suspended_turn_fields(suspended, None);
            emit_turn_activated(&self.evt_tx, &tid, None).await;
        } else if !replay_still_pending && let Some(next_q) = self.core.pop_next_queued_prompt() {
            return self.dispatch_queued_prompt(next_q, true).await;
        } else if was_historical_recovery {
            // R19-01: Preserve live status after historical turn recovery.
        } else if was_user_interrupted {
            self.bg_wait_turn_id = None;
            self.user_interrupted = false;
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                .await;
        } else if is_err || subtype != "success" {
            self.bg_wait_turn_id = None;
            let raw_err = val
                .get("result")
                .and_then(|v| v.as_str())
                .map(ToOwned::to_owned)
                .or_else(|| {
                    val.get("errors")
                        .and_then(|v| v.as_array())
                        .and_then(|a| a.first())
                        .and_then(|x| x.as_str())
                        .map(ToOwned::to_owned)
                })
                .unwrap_or_else(|| format!("Claude turn failed ({subtype})"));
            let cleaned_err = sanitize_claude_visible_text(&raw_err);
            let err_msg = if cleaned_err.is_empty() {
                format!("Claude turn failed ({subtype})")
            } else {
                cleaned_err.into_owned()
            };
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Error {
                    message: err_msg,
                    recoverable: true,
                }))
                .await;
        } else if !self.user_interrupted
            && !claude_waiting_summary(&self.bg_bash_tasks, &self.declared_tasks).is_empty()
        {
            let wait_tid = format!("bgwait_{}", Uuid::new_v4().simple());
            let waiting_on = claude_waiting_summary(&self.bg_bash_tasks, &self.declared_tasks);
            self.bg_wait_turn_id = Some(wait_tid.clone());
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Waiting {
                    turn_id: Some(wait_tid),
                    waiting_on,
                }))
                .await;
        } else {
            self.bg_wait_turn_id = None;
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                .await;
        }
        true
    }
}
