//! Pi extension notifications, permission gates, and questions.

use std::collections::HashMap;

use orbit_protocol::{AgentStatus, PlanApprovalAction, QuestionItem, SessionMode, ToolCallDetail};
use serde_json::{Value, json};

use super::PiActorState;
use crate::driver::{
    DriverEvent, PermissionDeliveryReceipt, PersistedPendingPermission, ResolvedPermissionTracker,
};

pub(super) struct PendingExtensionRequest {
    rpc_id: String,
    method: String,
    source_shim_seq: u64,
}

pub(super) fn restore_pending_extension_requests(
    permissions: &[PersistedPendingPermission],
    resolved_perms: &mut ResolvedPermissionTracker,
) -> HashMap<String, PendingExtensionRequest> {
    let mut pending_ext_reqs = HashMap::new();
    for p in permissions {
        if p.resolved {
            resolved_perms.record(
                p.provider_rpc_id_json.clone(),
                p.source_shim_seq,
                p.request_id.clone(),
            );
            continue;
        }
        if let Ok(rpc_id) = serde_json::from_str::<String>(&p.provider_rpc_id_json)
            && !rpc_id.is_empty()
        {
            let method = serde_json::from_str::<Value>(&p.provider_routing_json)
                .ok()
                .and_then(|v| {
                    v.get("method")
                        .and_then(Value::as_str)
                        .map(ToOwned::to_owned)
                })
                .unwrap_or_else(|| "confirm".to_string());
            pending_ext_reqs.insert(
                p.request_id.clone(),
                PendingExtensionRequest {
                    rpc_id,
                    method,
                    source_shim_seq: p.source_shim_seq,
                },
            );
        }
    }
    pending_ext_reqs
}

impl PiActorState {
    pub(super) async fn cancel_pending_ext_reqs(&mut self) {
        for (_, req) in self.pending_ext_reqs.drain() {
            let cancel = json!({
                "type": "extension_ui_response",
                "id": req.rpc_id,
                "cancelled": true
            })
            .to_string();
            let _ = self.shim.write_stdin_line(cancel).await;
        }
    }

    async fn emit_status_after_ext_resolve(&self) {
        if let Some(next_req_id) = self.pending_ext_reqs.keys().next().cloned() {
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: self.active_turn_id.clone().unwrap_or_default(),
                        request_id: next_req_id,
                    },
                ))
                .await;
        } else if let Some(tid) = &self.active_turn_id {
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Running {
                    turn_id: tid.clone(),
                }))
                .await;
        }
    }

    pub(super) async fn handle_extension_ui_request(&mut self, val: &Value) {
        let frame_seq = self.core.pending_frame_boundary;
        let rpc_id = val
            .get("id")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        let method = val
            .get("method")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();

        if method == "notify" {
            if let Some(msg) = val.get("message").and_then(Value::as_str) {
                let level = val
                    .get("notifyType")
                    .and_then(Value::as_str)
                    .unwrap_or("info")
                    .to_string();
                let _ = self
                    .evt_tx
                    .send(DriverEvent::Notice {
                        level,
                        message: msg.to_string(),
                    })
                    .await;
            }
            return;
        }

        if rpc_id.is_empty() {
            return;
        }

        if method == "confirm" {
            let provider_rpc_id_json =
                serde_json::to_string(&rpc_id).unwrap_or_else(|_| "null".to_string());
            if self
                .core
                .resolved_perms
                .lookup_resolved(&provider_rpc_id_json, frame_seq)
                .is_some()
            {
                return;
            }
            if matches!(self.mode, SessionMode::FullAccess) {
                let resp = json!({
                    "type": "extension_ui_response",
                    "id": rpc_id,
                    "confirmed": true
                })
                .to_string();
                let _ = self.shim.write_stdin_line(resp).await;
                return;
            }
            let existing_req_id = self
                .pending_ext_reqs
                .iter()
                .find(|(_, r)| r.rpc_id == rpc_id && r.method == method)
                .map(|(id, _)| id.clone());
            let req_id = existing_req_id
                .unwrap_or_else(|| format!("pi_perm_{}", uuid::Uuid::new_v4().simple()));
            let title = val
                .get("title")
                .and_then(Value::as_str)
                .unwrap_or("Confirm Pi action")
                .to_string();
            let message = val
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let provider_routing_json = json!({ "method": method }).to_string();
            self.pending_ext_reqs.insert(
                req_id.clone(),
                PendingExtensionRequest {
                    rpc_id,
                    method,
                    source_shim_seq: frame_seq.unwrap_or(0),
                },
            );
            let _ = self
                .evt_tx
                .send(DriverEvent::PermissionRouteRegistered {
                    request_id: req_id.clone(),
                    provider_rpc_id_json,
                    provider_routing_json,
                })
                .await;
            let _ = self
                .evt_tx
                .send(DriverEvent::PermissionRequest {
                    request_id: req_id.clone(),
                    title: title.clone(),
                    detail: ToolCallDetail::Generic {
                        tool_name: title,
                        arguments_json: message,
                    },
                    // Pi `confirm` extension dialogs carry only free-text display titles without an
                    // authoritative tool/command/path identity; keep them individual (never allow_always).
                    allowed_decisions: vec!["allow".into(), "deny".into()],
                    plan_approval: None,
                })
                .await;
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: self.active_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
            return;
        }

        if matches!(method.as_str(), "select" | "input" | "editor") {
            let req_id = format!("pi_q_{}", uuid::Uuid::new_v4().simple());
            let question = val
                .get("title")
                .and_then(Value::as_str)
                .unwrap_or("Pi input requested")
                .to_string();
            let options = val
                .get("options")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_str)
                        .map(ToOwned::to_owned)
                        .collect()
                })
                .unwrap_or_default();
            self.pending_ext_reqs.insert(
                req_id.clone(),
                PendingExtensionRequest {
                    rpc_id,
                    method,
                    source_shim_seq: frame_seq.unwrap_or(0),
                },
            );
            let _ = self
                .evt_tx
                .send(DriverEvent::QuestionRequest {
                    request_id: req_id.clone(),
                    questions: vec![QuestionItem {
                        id: "q0".into(),
                        header: None,
                        question,
                        options,
                        is_multi_select: false,
                    }],
                })
                .await;
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: self.active_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
    }

    pub(super) async fn resolve_extension_permission(
        &mut self,
        request_id: String,
        decision: String,
        delivery_receipt: Option<PermissionDeliveryReceipt>,
    ) {
        if let Some(req) = self.pending_ext_reqs.remove(&request_id) {
            let confirmed = matches!(decision.as_str(), "allow" | "allow_always");
            let resp = json!({
                "type": "extension_ui_response",
                "id": req.rpc_id,
                "confirmed": confirmed,
            })
            .to_string();
            let require_ack = delivery_receipt.is_some();
            if let Err(err) = crate::driver::write_permission_response_to_shim(
                &self.shim,
                &request_id,
                decision.as_str(),
                resp,
                require_ack,
            )
            .await
            {
                self.pending_ext_reqs.insert(request_id.clone(), req);
                if let Some(receipt) = delivery_receipt {
                    receipt.confirm_err(format!(
                        "failed to write Pi permission response to child stdin: {err}"
                    ));
                }
            } else {
                let rpc_id_json =
                    serde_json::to_string(&req.rpc_id).unwrap_or_else(|_| "null".to_string());
                self.core.resolved_perms.record(
                    rpc_id_json,
                    req.source_shim_seq,
                    request_id.clone(),
                );
                if let Some(receipt) = delivery_receipt {
                    receipt.confirm_ok();
                }
                self.emit_status_after_ext_resolve().await;
            }
        } else if let Some(receipt) = delivery_receipt {
            receipt.confirm_err(format!(
                "permission request `{request_id}` not found in attached Pi driver"
            ));
        }
    }

    pub(super) async fn resolve_extension_plan(
        &mut self,
        request_id: String,
        action: PlanApprovalAction,
        target_mode: SessionMode,
        delivery_receipt: Option<PermissionDeliveryReceipt>,
    ) -> bool {
        if matches!(action, PlanApprovalAction::ApproveAndBuild) {
            self.mode = target_mode;
        }
        if let Some(req) = self.pending_ext_reqs.remove(&request_id) {
            let confirmed = matches!(action, PlanApprovalAction::ApproveAndBuild);
            let resp = json!({
                "type": "extension_ui_response",
                "id": req.rpc_id,
                "confirmed": confirmed,
            })
            .to_string();
            if self.shim.write_stdin_line(resp).await.is_err() {
                if let Some(r) = delivery_receipt {
                    r.confirm_err("Pi shim stdin closed while sending plan approval");
                }
                self.finalize_and_unexpected_exit().await;
                return false;
            }
            if let Some(r) = delivery_receipt {
                r.confirm_ok();
            }
            self.emit_status_after_ext_resolve().await;
        } else if let Some(r) = delivery_receipt {
            r.confirm_ok();
        }
        true
    }

    pub(super) async fn answer_extension_question(
        &mut self,
        request_id: String,
        answers: Vec<Vec<String>>,
    ) -> bool {
        if let Some(req) = self.pending_ext_reqs.remove(&request_id) {
            let first = answers.first().map(|v| v.join(", ")).unwrap_or_default();
            let resp = if req.method == "confirm" {
                json!({
                    "type": "extension_ui_response",
                    "id": req.rpc_id,
                    "confirmed": matches!(
                        first.to_ascii_lowercase().as_str(),
                        "yes" | "true" | "allow" | "ok"
                    ),
                })
            } else {
                json!({
                    "type": "extension_ui_response",
                    "id": req.rpc_id,
                    "value": first,
                })
            };
            if self.shim.write_stdin_line(resp.to_string()).await.is_err() {
                self.finalize_and_unexpected_exit().await;
                return false;
            }
            self.emit_status_after_ext_resolve().await;
        }
        true
    }
}
