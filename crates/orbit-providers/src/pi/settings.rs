//! Pi model and reasoning updates and their RPC confirmations.

use orbit_protocol::{ReasoningEffort, SessionMode};
use serde_json::{Value, json};

use super::{PiActorState, pi_thinking_level};
use crate::driver::{
    ControlCommandReceipt, ControlOpWireKind, PlannedControlStep, submit_planned_control_batch,
};

pub(super) fn apply_settled_pi_field(
    active_pi_provider: &mut Option<String>,
    tf: &str,
    tv: &str,
) -> Option<SessionMode> {
    if tf == "model"
        && let Some((prov, _)) = tv.split_once('/')
        && !prov.trim().is_empty()
    {
        *active_pi_provider = Some(prov.trim().to_string());
    }
    None
}

pub(super) enum PiSettingEffect {
    Model {
        raw_model: String,
        new_provider: Option<String>,
    },
    Effort(ReasoningEffort),
}

impl PiActorState {
    /// Dispatches settings as a batch and waits for the provider response before applying changes.
    pub(super) async fn start_runtime_settings(
        &mut self,
        new_mode: Option<SessionMode>,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        ack: Option<ControlCommandReceipt>,
    ) {
        if ack.as_ref().is_some_and(|tx| !tx.try_begin_dispatch()) {
            return;
        }

        let mut planned: Vec<PlannedControlStep<PiSettingEffect>> = Vec::new();
        if let Some(m) = model
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("default"))
        {
            let new_prov = m
                .split_once('/')
                .map(|(p, _)| p.trim().to_string())
                .filter(|p| !p.is_empty());
            let obj = if let Some((prov, mid)) = m.split_once('/') {
                json!({ "type": "set_model", "provider": prov.trim(), "modelId": mid.trim() })
            } else if let Some(ref cp) = self.active_pi_provider {
                json!({ "type": "set_model", "provider": cp, "modelId": m })
            } else {
                json!({ "type": "set_model", "modelId": m })
            };
            planned.push(PlannedControlStep {
                method: "set_model".to_string(),
                target_field: "model",
                target_value: m.to_string(),
                payload_template: obj.to_string(),
                effect: PiSettingEffect::Model {
                    raw_model: m.to_string(),
                    new_provider: new_prov,
                },
            });
        }
        if let Some(eff) = effort {
            let tv = serde_json::to_string(&eff).unwrap_or_default();
            planned.push(PlannedControlStep {
                method: "set_thinking_level".to_string(),
                target_field: "effort",
                target_value: tv,
                payload_template: json!({
                    "type": "set_thinking_level",
                    "level": pi_thinking_level(eff),
                })
                .to_string(),
                effect: PiSettingEffect::Effort(eff),
            });
        }
        let mut next_i64 = self.next_cmd_id.max(1) as i64;
        let apply_local = submit_planned_control_batch(
            "Pi",
            ControlOpWireKind::Pi,
            &self.shim,
            &self.evt_tx,
            &mut next_i64,
            &mut self.core.rpc_registry,
            &mut self.pending_control_batches,
            planned,
            ack,
            new_mode.clone(),
            false,
            false,
            |_key, effect| {
                if let PiSettingEffect::Model {
                    new_provider: Some(p),
                    ..
                } = effect
                {
                    self.active_pi_provider = Some(p);
                }
            },
        )
        .await;
        self.next_cmd_id = next_i64.max(1) as u64;
        if apply_local && let Some(md) = new_mode {
            self.mode = md;
        }
    }

    /// Returns whether the response belonged to a settings command.
    pub(super) async fn handle_settings_response(
        &mut self,
        val: &Value,
        cmd_name: &str,
        ok: bool,
    ) -> bool {
        let parsed_rpc_key = val
            .get("id")
            .and_then(Value::as_str)
            .and_then(|cid| cid.strip_prefix("pi_cmd_"))
            .and_then(|n| n.parse::<i64>().ok())
            .map(|n| crate::driver::RpcId::Num(n).as_key());
        let matched_batch_key = parsed_rpc_key
            .as_ref()
            .filter(|k| self.pending_control_batches.contains_key(*k))
            .cloned()
            .or_else(|| {
                if parsed_rpc_key.is_none()
                    && matches!(cmd_name, "set_model" | "set_thinking_level")
                {
                    self.pending_control_batches
                        .iter()
                        .find(|(_, b)| b.current.method == cmd_name)
                        .map(|(k, _)| k.clone())
                } else {
                    None
                }
            });
        if let Some(bkey) = matched_batch_key
            && let Some(batch) = self.pending_control_batches.remove(&bkey)
        {
            let response_error = if ok {
                None
            } else {
                let raw_err = val
                    .get("error")
                    .and_then(Value::as_str)
                    .unwrap_or("Pi RPC command failed");
                Some(format!("{} rejected: {raw_err}", batch.current.method))
            };
            let prov_ref = &mut self.active_pi_provider;
            let res = crate::driver::settle_online_control_batch(
                "Pi",
                &self.shim,
                &self.evt_tx,
                &mut self.core.rpc_registry,
                &mut self.pending_control_batches,
                &mut self.core.failed_control_settlements,
                &mut self.core.pending_frame_boundary,
                batch,
                response_error,
                false,
                |effect, applied_to_agent, applied| {
                    if !applied_to_agent {
                        return None;
                    }
                    match effect {
                        PiSettingEffect::Model {
                            raw_model,
                            new_provider,
                        } => {
                            if let Some(p) = new_provider {
                                *prov_ref = Some(p);
                            }
                            applied.model = Some(raw_model);
                        }
                        PiSettingEffect::Effort(eff) => {
                            applied.effort = Some(eff);
                        }
                    }
                    None
                },
            )
            .await;
            if let Some((Some(md), _)) = res.completed_local_only {
                self.mode = md;
            }
            return true;
        }
        if let Some(ref bkey) = parsed_rpc_key
            && self.core.rpc_registry.has_control_rpc(bkey)
        {
            let response_error = if ok {
                None
            } else {
                Some(
                    val.get("error")
                        .and_then(Value::as_str)
                        .unwrap_or("Pi RPC command failed")
                        .to_string(),
                )
            };
            let can_resume_now = self.core.can_resume_control_now();
            let prov_ref = &mut self.active_pi_provider;
            crate::driver::settle_detached_control_rpc(
                &self.shim,
                &self.evt_tx,
                &mut self.core.rpc_registry,
                &mut self.core.failed_control_settlements,
                &mut self.core.pending_frame_boundary,
                can_resume_now,
                bkey,
                response_error,
                |tf, tv| apply_settled_pi_field(prov_ref, tf, tv),
            )
            .await;
            return true;
        }
        false
    }
}
