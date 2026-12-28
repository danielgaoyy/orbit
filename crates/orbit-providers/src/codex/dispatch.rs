//! Turn dispatch and control RPCs through the attached Codex shim.

use orbit_protocol::{AgentMessageDeliveryStatus, AgentStatus, SessionMode};
use serde_json::{Value, json};
use tokio::sync::mpsc;

use super::CodexActorState;
use super::requests::build_codex_turn_start_params;
use crate::attachments::build_codex_input_items_async;
use crate::driver::{
    DriverEvent, PromptDeliveryReceipt, QueuedDriverPrompt, emit_prompt_delivery,
    emit_turn_activated,
};

#[derive(Default)]
pub(super) struct TurnDelivery<'a> {
    pub(super) shim_idempotency_key: Option<String>,
    pub(super) emit_turn_activated_message_id: Option<Option<String>>,
    pub(super) delivery_receipt: Option<&'a PromptDeliveryReceipt>,
    pub(super) reused_rpc_id: Option<u64>,
    pub(super) out_rpc_id: Option<&'a mut Option<u64>>,
    pub(super) out_next_plan_collab: Option<&'a mut bool>,
}

impl CodexActorState {
    pub(super) async fn dispatch_turn(
        &mut self,
        turn_id: &str,
        prompt: &str,
        delivery: TurnDelivery<'_>,
    ) -> Result<(), orbit_shim::ShimError> {
        let TurnDelivery {
            shim_idempotency_key,
            emit_turn_activated_message_id,
            delivery_receipt,
            reused_rpc_id,
            out_rpc_id,
            out_next_plan_collab,
        } = delivery;
        let input_items =
            build_codex_input_items_async(prompt.to_string(), self.cfg.attachments_dir.clone())
                .await;

        let explicit_default_collab =
            self.had_plan_collaboration_mode && !matches!(self.mode, SessionMode::Plan);
        let mut next_had_plan_collab = self.had_plan_collaboration_mode;
        if matches!(self.mode, SessionMode::Plan) {
            next_had_plan_collab = true;
        }

        let is_compact = orbit_protocol::parse_native_compact_command(prompt).is_some();
        let method_str = if is_compact {
            "thread/compact/start"
        } else {
            "turn/start"
        };
        let mut next_i64 = self.next_id.max(1) as i64;
        let (allocated_i64, req_rpc_key) = self
            .core
            .rpc_registry
            .allocate_or_reuse_prompt_rpc(
                &mut next_i64,
                reused_rpc_id.map(|id| id as i64),
                turn_id,
                method_str,
            )
            .await
            .map_err(|e| orbit_shim::ShimError::Io(std::io::Error::other(e)))?;
        self.next_id = next_i64.max(1) as u64;
        let req_id: u64 = allocated_i64.max(1) as u64;
        if let Some(slot) = out_rpc_id {
            *slot = Some(req_id);
        }
        let req_line = if is_compact {
            json!({"id":req_id,"method":"thread/compact/start","params":{"threadId":self.thread_id}})
                .to_string()
        } else {
            let params = build_codex_turn_start_params(
                &self.cfg,
                &self.thread_id,
                &self.mode,
                explicit_default_collab,
                &self.resolved_model,
                self.current_effort,
                self.current_fast_mode,
                self.service_tier_explicitly_controlled,
                Value::Array(input_items),
            );
            if explicit_default_collab && params.get("collaborationMode").is_some() {
                next_had_plan_collab = false;
            }
            json!({
                "id": req_id,
                "method": "turn/start",
                "params": params
            })
            .to_string()
        };
        if let Some(slot) = out_next_plan_collab {
            *slot = next_had_plan_collab;
        }

        // R15-01 / R16-01 / R22-01: Write the JSON-RPC prompt to the shim with a stable
        // `idempotency_key` AND child-pipe confirmation STRICTLY BEFORE acknowledging
        // `delivery_receipt` or emitting `TurnActivated` / `StatusChanged(Running)`.
        if let Err(err) = crate::driver::write_prompt_to_shim(
            &self.shim,
            req_line,
            shim_idempotency_key.clone(),
            Some(turn_id.to_string()),
        )
        .await
        {
            if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                self.core
                    .rpc_registry
                    .rollback_prompt_rpc(turn_id, &req_rpc_key)
                    .await;
            }
            return Err(err);
        }

        self.had_plan_collaboration_mode = next_had_plan_collab;
        self.pending_turn_start_rpc_id = Some(req_id);
        self.pending_active_turn_probe_rpc_id = None;
        self.pending_native_steer_turn_ids.clear();
        self.native_turn_id = None;
        self.client_turn_id = Some(turn_id.to_string());
        self.msg_accum.clear();
        self.thought_accum.clear();
        if let Some(receipt) = delivery_receipt {
            receipt
                .acknowledge_on(shim_idempotency_key, &self.evt_tx, turn_id)
                .await;
        } else if let Some(msg_id_opt) = emit_turn_activated_message_id {
            emit_turn_activated(&self.evt_tx, turn_id, msg_id_opt).await;
        }
        let _ = self
            .evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Running {
                turn_id: turn_id.to_string(),
            }))
            .await;
        Ok(())
    }

    /// Dispatches a queued prompt to Codex. Returns `false` if the actor must break & exit.
    pub(super) async fn dispatch_queued_turn(
        &mut self,
        next_q: QueuedDriverPrompt,
        fatal_on_err: bool,
    ) -> bool {
        self.pending_interrupt_on_turn_started = false;
        self.core.active_turn_message_ids = next_q.message_ids;
        if self
            .dispatch_turn(
                &next_q.turn_id,
                &next_q.prompt,
                TurnDelivery {
                    shim_idempotency_key: next_q.message_id.clone(),
                    emit_turn_activated_message_id: Some(next_q.message_id),
                    ..TurnDelivery::default()
                },
            )
            .await
            .is_err()
        {
            let dropped = std::mem::take(&mut self.core.active_turn_message_ids);
            emit_prompt_delivery(
                &self.evt_tx,
                &next_q.turn_id,
                &dropped,
                AgentMessageDeliveryStatus::Dropped,
                None,
            )
            .await;
            if fatal_on_err {
                self.core.drop_queued_prompts(&self.evt_tx).await;
                return false;
            }
            return true;
        }
        emit_prompt_delivery(
            &self.evt_tx,
            &next_q.turn_id,
            &self.core.active_turn_message_ids,
            AgentMessageDeliveryStatus::Dispatched,
            None,
        )
        .await;
        true
    }

    pub(super) async fn send_turn_interrupt(&mut self, nat_tid: &str) {
        let _ = send_codex_control_rpc(
            &self.shim,
            &mut self.next_id,
            &mut self.core.rpc_registry,
            &self.evt_tx,
            "turn/interrupt",
            json!({
                "threadId": self.thread_id,
                "turnId": nat_tid
            }),
        )
        .await;
    }
}

/// Unified pre-write persistence + send path for Codex runtime control RPCs (`turn/interrupt`,
/// etc.) (`R36-03`): atomically reserves a monotonic ID in `shim_rpc_id_watermarks` and persists a
/// `Control` row in `shim_rpc_bindings` BEFORE writing any bytes to `shim.stdin`.
async fn send_codex_control_rpc(
    shim: &orbit_shim::ShimClient,
    next_id: &mut u64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    evt_tx: &mpsc::Sender<DriverEvent>,
    method: &str,
    params: Value,
) -> Result<u64, String> {
    let mut next_i64 = (*next_id).max(1) as i64;
    let (alloc_id, rpc_key) = match rpc_registry
        .allocate_and_persist_control_rpc(&mut next_i64, method)
        .await
    {
        Ok(pair) => pair,
        Err(err) => {
            let _ = evt_tx
                .send(DriverEvent::Notice {
                    level: "error".into(),
                    message: format!("Failed to persist Codex {method} RPC binding: {err}"),
                })
                .await;
            return Err(err);
        }
    };
    *next_id = next_i64.max(1) as u64;
    let req_id = alloc_id.max(1) as u64;
    let req = json!({
        "id": req_id,
        "method": method,
        "params": params,
    });
    if let Err(err) = shim.write_stdin_line(req.to_string()).await {
        if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
            rpc_registry.rollback_control_rpc(&rpc_key).await;
        }
        let msg = format!("Failed to send Codex {method} to shim stdin: {err}");
        let _ = evt_tx
            .send(DriverEvent::Notice {
                level: "error".into(),
                message: msg.clone(),
            })
            .await;
        return Err(msg);
    }
    Ok(req_id)
}
