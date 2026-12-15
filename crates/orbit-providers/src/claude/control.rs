//! Runtime settings, Claude control requests, and their delivery receipts.

use orbit_protocol::{ReasoningEffort, SessionMode};
use serde_json::{Value, json};

use super::ClaudeActorState;
use crate::driver::{
    ControlCommandReceipt, ControlOpWireKind, DriverEvent, PlannedControlStep,
    submit_planned_control_batch,
};

pub(super) enum ClaudeSettingEffect {
    Mode(SessionMode),
    Model(String),
    Effort(ReasoningEffort),
    FastMode(bool),
}

pub(super) fn apply_settled_claude_control_field(
    tf: &str,
    tv: &str,
    current_mode: &mut SessionMode,
    emitted_model_known: &mut bool,
    session_model: &mut Option<String>,
    active_fast_mode: &mut bool,
    confirmed_fast_mode: &mut bool,
) -> Option<SessionMode> {
    match tf {
        "mode" => serde_json::from_str::<SessionMode>(tv).ok().inspect(|md| {
            *current_mode = md.clone();
        }),
        "model" if !tv.is_empty() => {
            *emitted_model_known = true;
            *session_model = Some(tv.to_string());
            None
        }
        "fast_mode" => {
            let en = tv == "true" || tv == "1";
            *active_fast_mode = en;
            *confirmed_fast_mode = en;
            None
        }
        _ => None,
    }
}

pub(super) fn claude_mode_flag(mode: &SessionMode) -> &'static str {
    match mode {
        SessionMode::Default => "default",
        // Auto (Guardian) maps to Claude's approval-gating mode so Orbit's daemon receives
        // `can_use_tool` control requests and evaluates them through Guardian.
        SessionMode::Auto => "default",
        SessionMode::AcceptEdits => "acceptEdits",
        SessionMode::Plan => "plan",
        SessionMode::FullAccess => "bypassPermissions",
        SessionMode::Custom(_) => "default",
    }
}

fn extract_claude_control_error(val: &Value) -> Option<String> {
    let candidates = [
        val.pointer("/response/error"),
        val.pointer("/response/error/message"),
        val.get("error"),
        val.pointer("/error/message"),
    ];
    for cand in candidates.into_iter().flatten() {
        if let Some(s) = cand.as_str() {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

fn is_claude_unsupported_control_error(msg: &str) -> bool {
    let lower = msg.to_ascii_lowercase();
    lower.contains("unknown control")
        || lower.contains("unknown subtype")
        || lower.contains("unrecognized subtype")
        || lower.contains("unrecognized control")
        || lower.contains("unsupported control")
        || lower.contains("unsupported subtype")
        || lower.contains("invalid subtype")
        || lower.contains("method not found")
        || (lower.contains("apply_flag_settings")
            && (lower.contains("unknown")
                || lower.contains("unsupported")
                || lower.contains("unrecognized")
                || lower.contains("not found")
                || lower.contains("invalid")))
}

fn build_claude_fast_mode_control_request(request_id: &str, enabled: bool) -> Value {
    json!({
        "request_id": request_id,
        "type": "control_request",
        "request": {
            "subtype": "apply_flag_settings",
            "settings": {
                "fastMode": enabled
            }
        }
    })
}

fn build_claude_effort_control_request(request_id: &str, effort: ReasoningEffort) -> Value {
    let eff_slug = match effort {
        ReasoningEffort::Off => {
            return json!({
                "request_id": request_id,
                "type": "control_request",
                "request": {
                    "subtype": "set_max_thinking_tokens",
                    "max_thinking_tokens": 0
                }
            });
        }
        ReasoningEffort::Low => "low",
        ReasoningEffort::Medium => "medium",
        ReasoningEffort::High => "high",
        ReasoningEffort::Xhigh => "xhigh",
        ReasoningEffort::Max | ReasoningEffort::Ultra => "max",
    };
    json!({
        "request_id": request_id,
        "type": "control_request",
        "request": {
            "subtype": "apply_flag_settings",
            "settings": {
                "effortLevel": eff_slug
            }
        }
    })
}

impl ClaudeActorState {
    pub(super) async fn handle_runtime_settings(
        &mut self,
        new_mode: Option<SessionMode>,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
        ack: Option<ControlCommandReceipt>,
    ) {
        if !ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
            return;
        }
        let mut planned: Vec<PlannedControlStep<ClaudeSettingEffect>> = Vec::new();
        if let Some(md) = new_mode {
            let tv = serde_json::to_string(&md).unwrap_or_else(|_| "\"default\"".to_string());
            let req = json!({
                "type": "control_request",
                "request": {
                    "subtype": "set_permission_mode",
                    "mode": claude_mode_flag(&md)
                }
            });
            planned.push(PlannedControlStep {
                method: "set_permission_mode".into(),
                target_field: "mode",
                target_value: tv,
                payload_template: req.to_string(),
                effect: ClaudeSettingEffect::Mode(md),
            });
        }
        if let Some(m) = model.filter(|s| !s.trim().is_empty()) {
            let req = json!({
                "type": "control_request",
                "request": {
                    "subtype": "set_model",
                    "model": m
                }
            });
            planned.push(PlannedControlStep {
                method: "set_model".into(),
                target_field: "model",
                target_value: m.clone(),
                payload_template: req.to_string(),
                effect: ClaudeSettingEffect::Model(m),
            });
        }
        if let Some(eff) = effort {
            let tv = serde_json::to_string(&eff).unwrap_or_default();
            let req = build_claude_effort_control_request("", eff);
            let method = if matches!(eff, ReasoningEffort::Off) {
                "set_max_thinking_tokens"
            } else {
                "apply_flag_settings"
            };
            planned.push(PlannedControlStep {
                method: method.into(),
                target_field: "effort",
                target_value: tv,
                payload_template: req.to_string(),
                effect: ClaudeSettingEffect::Effort(eff),
            });
        }
        let has_in_flight_fast_mode = self.pending_control_batches.values().any(|b| {
            matches!(b.current.effect, ClaudeSettingEffect::FastMode(_))
                || b.remaining
                    .iter()
                    .any(|r| matches!(r.effect, ClaudeSettingEffect::FastMode(_)))
        });
        if let Some(enabled) = fast_mode
            && (enabled != self.active_fast_mode || has_in_flight_fast_mode)
        {
            let req = build_claude_fast_mode_control_request("", enabled);
            planned.push(PlannedControlStep {
                method: "apply_flag_settings".into(),
                target_field: "fast_mode",
                target_value: if enabled { "true" } else { "false" }.to_string(),
                payload_template: req.to_string(),
                effect: ClaudeSettingEffect::FastMode(enabled),
            });
        }

        let current_mode = &mut self.current_mode;
        let emitted_model_known = &mut self.emitted_model_known;
        let active_fast_mode = &mut self.active_fast_mode;
        let pending_fast_mode_reqs = &mut self.pending_fast_mode_reqs;
        let _ = submit_planned_control_batch(
            "Claude",
            ControlOpWireKind::Claude,
            &self.shim,
            &self.evt_tx,
            &mut self.next_ctrl_id,
            &mut self.core.rpc_registry,
            &mut self.pending_control_batches,
            planned,
            ack,
            None,
            false,
            true,
            |key, effect| match effect {
                ClaudeSettingEffect::Mode(md) => *current_mode = md,
                ClaudeSettingEffect::Model(_) => *emitted_model_known = true,
                ClaudeSettingEffect::Effort(_) => {}
                ClaudeSettingEffect::FastMode(enabled) => {
                    *active_fast_mode = enabled;
                    pending_fast_mode_reqs.insert(key.to_string(), enabled);
                }
            },
        )
        .await;
    }

    pub(super) async fn handle_control_response(&mut self, val: &Value) -> bool {
        let Some(resp_rid) = val.pointer("/response/request_id").and_then(|v| v.as_str()) else {
            return true;
        };
        let was_err = val.pointer("/response/subtype").and_then(|v| v.as_str()) != Some("success");
        if let Some(pending_switch) = self.pending_plan_mode_switches.remove(resp_rid) {
            if was_err {
                let raw_err = extract_claude_control_error(val)
                    .unwrap_or_else(|| "Claude set_permission_mode rejected".to_string());
                self.current_mode = pending_switch.previous_mode;
                if let Some((p, _)) = pending_switch.deferred_perm {
                    self.pending_perms
                        .insert(pending_switch.request_id.clone(), p);
                    self.pending_perm_order.push_back(pending_switch.request_id);
                }
                let full_err = format!(
                    "Failed to switch Claude session mode before approving plan: {raw_err}"
                );
                let _ = self
                    .evt_tx
                    .send(DriverEvent::Notice {
                        level: "error".into(),
                        message: full_err.clone(),
                    })
                    .await;
                if let Some(r) = pending_switch.delivery_receipt {
                    r.confirm_err(full_err);
                }
            } else {
                self.current_mode = pending_switch.target_mode;
                if let Some((_p, resp)) = pending_switch.deferred_perm {
                    if self.shim.write_stdin_line(resp.to_string()).await.is_err() {
                        drop(pending_switch.delivery_receipt);
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::Notice {
                                level: "error".into(),
                                message: "Claude applied the target permission mode, but shim stdin closed before ExitPlanMode response could be written".into(),
                            })
                            .await;
                        return false;
                    }
                    if let Some(r) = pending_switch.delivery_receipt {
                        r.confirm_ok();
                    }
                    self.emit_post_perm_status().await;
                } else if let Some(r) = pending_switch.delivery_receipt {
                    r.confirm_ok();
                }
            }
        } else if let Some(batch) = self.pending_control_batches.remove(resp_rid) {
            let mut emit_rejection_notice = true;
            let response_error = if was_err {
                let raw_err = extract_claude_control_error(val)
                    .unwrap_or_else(|| "Claude control_request rejected".to_string());
                if let ClaudeSettingEffect::FastMode(enabled) = batch.current.effect {
                    let state_label = if enabled { "on" } else { "off" };
                    if is_claude_unsupported_control_error(&raw_err) {
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::Notice {
                                level: "info".into(),
                                message: format!(
                                    "Fast mode ({state_label}) saved; takes effect on next Claude session restart."
                                ),
                            })
                            .await;
                        None
                    } else {
                        emit_rejection_notice = false;
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::Notice {
                                level: "error".into(),
                                message: format!(
                                    "Fast mode ({state_label}) rejected by Claude: {raw_err}"
                                ),
                            })
                            .await;
                        Some(format!("{} rejected: {raw_err}", batch.current.method))
                    }
                } else {
                    Some(format!("{} rejected: {raw_err}", batch.current.method))
                }
            } else {
                None
            };
            let current_mode = &mut self.current_mode;
            let emitted_model_known = &mut self.emitted_model_known;
            let session_model = &mut self.session_model;
            let active_fast_mode = &mut self.active_fast_mode;
            let confirmed_fast_mode = &mut self.confirmed_fast_mode;
            let _ = crate::driver::settle_online_control_batch(
                "Claude",
                &self.shim,
                &self.evt_tx,
                &mut self.core.rpc_registry,
                &mut self.pending_control_batches,
                &mut self.core.failed_control_settlements,
                &mut self.core.pending_frame_boundary,
                batch,
                response_error,
                emit_rejection_notice,
                |effect, applied_to_agent, applied| {
                    if !applied_to_agent {
                        return None;
                    }
                    match effect {
                        ClaudeSettingEffect::Mode(md) => {
                            *current_mode = md.clone();
                            applied.mode = Some(md.clone());
                            Some(md)
                        }
                        ClaudeSettingEffect::Model(m) => {
                            *emitted_model_known = true;
                            *session_model = Some(m.clone());
                            applied.model = Some(m);
                            None
                        }
                        ClaudeSettingEffect::Effort(eff) => {
                            applied.effort = Some(eff);
                            None
                        }
                        ClaudeSettingEffect::FastMode(enabled) => {
                            *active_fast_mode = enabled;
                            *confirmed_fast_mode = enabled;
                            applied.fast_mode = Some(enabled);
                            None
                        }
                    }
                },
            )
            .await;
        } else if let Some(enabled) = self.pending_fast_mode_reqs.remove(resp_rid) {
            let _ = self
                .core
                .rpc_registry
                .consume_control_rpc(resp_rid, self.core.pending_frame_boundary)
                .await;
            if !was_err {
                self.confirmed_fast_mode = enabled;
            } else {
                if self.pending_fast_mode_reqs.is_empty() {
                    self.active_fast_mode = self.confirmed_fast_mode;
                }
                let state_label = if enabled { "on" } else { "off" };
                let (level, message) = match extract_claude_control_error(val) {
                    Some(err_msg) if !is_claude_unsupported_control_error(&err_msg) => (
                        "error",
                        format!("Fast mode ({state_label}) rejected by Claude: {err_msg}"),
                    ),
                    _ => (
                        "info",
                        format!(
                            "Fast mode ({state_label}) saved; takes effect on next Claude session restart."
                        ),
                    ),
                };
                let _ = self
                    .evt_tx
                    .send(DriverEvent::Notice {
                        level: level.into(),
                        message,
                    })
                    .await;
            }
        } else if self.core.rpc_registry.has_control_rpc(resp_rid) {
            let response_error = if was_err {
                let raw_err = extract_claude_control_error(val)
                    .unwrap_or_else(|| "Claude control_request rejected".to_string());
                if self.core.rpc_registry.control_target_field(resp_rid) == Some("fast_mode")
                    && is_claude_unsupported_control_error(&raw_err)
                {
                    None
                } else {
                    Some(raw_err)
                }
            } else {
                None
            };
            let can_resume_now = self.core.can_resume_control_now();
            let current_mode = &mut self.current_mode;
            let emitted_model_known = &mut self.emitted_model_known;
            let session_model = &mut self.session_model;
            let active_fast_mode = &mut self.active_fast_mode;
            let confirmed_fast_mode = &mut self.confirmed_fast_mode;
            crate::driver::settle_detached_control_rpc(
                &self.shim,
                &self.evt_tx,
                &mut self.core.rpc_registry,
                &mut self.core.failed_control_settlements,
                &mut self.core.pending_frame_boundary,
                can_resume_now,
                resp_rid,
                response_error,
                |tf, tv| {
                    apply_settled_claude_control_field(
                        tf,
                        tv,
                        current_mode,
                        emitted_model_known,
                        session_model,
                        active_fast_mode,
                        confirmed_fast_mode,
                    )
                },
            )
            .await;
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fast_mode_control_request() {
        let req = build_claude_fast_mode_control_request("ctrl_7", true);
        assert_eq!(req["type"], json!("control_request"));
        assert_eq!(req["request_id"], json!("ctrl_7"));
        assert_eq!(req["request"]["subtype"], json!("apply_flag_settings"));
        assert_eq!(req["request"]["settings"]["fastMode"], json!(true));
    }

    #[test]
    fn build_claude_effort_control_request_uses_apply_flag_settings_for_levels_and_zero_tokens_for_off()
     {
        let high = build_claude_effort_control_request("ctrl_1", ReasoningEffort::High);
        assert_eq!(high["request"]["subtype"], json!("apply_flag_settings"));
        assert_eq!(high["request"]["settings"]["effortLevel"], json!("high"));

        let off = build_claude_effort_control_request("ctrl_2", ReasoningEffort::Off);
        assert_eq!(off["request"]["subtype"], json!("set_max_thinking_tokens"));
        assert_eq!(off["request"]["max_thinking_tokens"], json!(0));
    }
}
