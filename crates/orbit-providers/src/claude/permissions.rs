//! Tool permission requests, questions, and plan approval commands.

use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};

use orbit_protocol::{AgentStatus, PlanApprovalAction, QuestionItem, SessionMode};
use serde_json::{Value, json};
use tokio::sync::mpsc;
use uuid::Uuid;

use super::{
    ClaudeActorState, PendingClaudePerm, PendingClaudePlanModeSwitch, claude_mode_flag,
    map_claude_tool_detail,
};
use crate::driver::{DriverEvent, PermissionDeliveryReceipt};

impl ClaudeActorState {
    pub(super) async fn deny_pending_perms(&mut self, interrupt: bool) {
        self.pending_perm_order.clear();
        for (_, p) in self.pending_perms.drain() {
            let resp = json!({
                "type": "control_response",
                "response": {
                    "subtype": "success",
                    "request_id": p.control_request_id,
                    "response": {
                        "behavior": "deny",
                        "message": "Turn interrupted from Orbit",
                        "interrupt": interrupt,
                        "toolUseID": p.tool_use_id,
                        "decisionClassification": "user_reject"
                    }
                }
            });
            let _ = self.shim.write_stdin_line(resp.to_string()).await;
        }
    }

    pub(super) async fn emit_post_perm_status(&mut self) {
        while let Some(front) = self.pending_perm_order.front() {
            if self.pending_perms.contains_key(front) {
                break;
            }
            self.pending_perm_order.pop_front();
        }
        let next_req_id = self
            .pending_perm_order
            .front()
            .cloned()
            .or_else(|| self.pending_perms.keys().next().cloned());
        if let Some(req_id) = next_req_id {
            let turn_id = self
                .active_turn_id
                .clone()
                .or_else(|| self.autonomous_wakeup_turn_id.clone())
                .unwrap_or_default();
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id,
                        request_id: req_id,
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
        } else if let Some(wake_tid) = &self.autonomous_wakeup_turn_id {
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                    turn_id: wake_tid.clone(),
                    source: "background_task".into(),
                }))
                .await;
        }
    }

    pub(super) async fn resolve_permission(
        &mut self,
        request_id: String,
        decision: String,
        delivery_receipt: Option<PermissionDeliveryReceipt>,
    ) {
        if let Some(p) = self.pending_perms.remove(&request_id) {
            let resp = if decision == "allow" || decision == "allow_always" {
                let (updated_perms, classification) = if decision == "allow_always" {
                    (p.permission_suggestions.clone(), "user_permanent")
                } else {
                    (json!([]), "user_temporary")
                };
                json!({
                    "type": "control_response",
                    "response": {
                        "subtype": "success",
                        "request_id": &p.control_request_id,
                        "response": {
                            "behavior": "allow",
                            "updatedInput": &p.original_input,
                            "updatedPermissions": updated_perms,
                            "toolUseID": &p.tool_use_id,
                            "decisionClassification": classification
                        }
                    }
                })
            } else {
                json!({
                    "type": "control_response",
                    "response": {
                        "subtype": "success",
                        "request_id": &p.control_request_id,
                        "response": {
                            "behavior": "deny",
                            "message": "User denied permission from Orbit",
                            "interrupt": false,
                            "toolUseID": &p.tool_use_id,
                            "decisionClassification": "user_reject"
                        }
                    }
                })
            };
            let require_ack = delivery_receipt.is_some();
            if let Err(err) = crate::driver::write_permission_response_to_shim(
                &self.shim,
                &request_id,
                decision.as_str(),
                resp.to_string(),
                require_ack,
            )
            .await
            {
                self.pending_perms.insert(request_id.clone(), p);
                if let Some(receipt) = delivery_receipt {
                    receipt.confirm_err(format!(
                        "failed to write Claude permission response to child stdin: {err}"
                    ));
                }
            } else {
                let rpc_id_json = serde_json::to_string(&p.control_request_id)
                    .unwrap_or_else(|_| "null".to_string());
                self.core
                    .resolved_perms
                    .record(rpc_id_json, p.source_shim_seq, request_id);
                if let Some(receipt) = delivery_receipt {
                    receipt.confirm_ok();
                }
                self.emit_post_perm_status().await;
            }
        } else if let Some(receipt) = delivery_receipt {
            receipt.confirm_err(format!(
                "permission request `{request_id}` not found in attached Claude driver"
            ));
        }
    }

    pub(super) async fn resolve_plan_approval(
        &mut self,
        request_id: String,
        action: PlanApprovalAction,
        edited_plan_markdown: Option<String>,
        feedback: Option<String>,
        target_mode: SessionMode,
        delivery_receipt: Option<PermissionDeliveryReceipt>,
    ) {
        if matches!(action, PlanApprovalAction::ApproveAndBuild) {
            let mode_rid = self.next_ctrl_request_id().await;
            let mode_req = json!({
                "request_id": mode_rid,
                "type": "control_request",
                "request": {
                    "subtype": "set_permission_mode",
                    "mode": claude_mode_flag(&target_mode)
                }
            });
            if self
                .shim
                .write_stdin_line(mode_req.to_string())
                .await
                .is_err()
            {
                if let Some(r) = delivery_receipt {
                    r.confirm_err(
                        "Claude shim stdin closed while sending plan-approval set_permission_mode",
                    );
                }
                return;
            }
            let deferred_perm = self.pending_perms.remove(&request_id).map(|p| {
                self.pending_perm_order.retain(|id| id != &request_id);
                let resp = crate::plan_approval::build_claude_plan_control_response(
                    &p.control_request_id,
                    &p.tool_use_id,
                    &p.original_input,
                    &p.original_plan_markdown,
                    claude_mode_flag(&target_mode),
                    action,
                    edited_plan_markdown.as_deref(),
                    feedback.as_deref(),
                );
                (p, resp)
            });
            self.pending_plan_mode_switches.insert(
                mode_rid,
                PendingClaudePlanModeSwitch {
                    request_id,
                    target_mode,
                    previous_mode: self.current_mode.clone(),
                    deferred_perm,
                    delivery_receipt,
                },
            );
            return;
        }
        if let Some(p) = self.pending_perms.get(&request_id) {
            let resp = crate::plan_approval::build_claude_plan_control_response(
                &p.control_request_id,
                &p.tool_use_id,
                &p.original_input,
                &p.original_plan_markdown,
                claude_mode_flag(&target_mode),
                action,
                edited_plan_markdown.as_deref(),
                feedback.as_deref(),
            );
            if self.shim.write_stdin_line(resp.to_string()).await.is_err() {
                if let Some(r) = delivery_receipt {
                    r.confirm_err("Claude shim stdin closed while sending plan approval");
                }
                return;
            }
            self.pending_perms.remove(&request_id);
            self.pending_perm_order.retain(|id| id != &request_id);
            if let Some(r) = delivery_receipt {
                r.confirm_ok();
            }
            self.emit_post_perm_status().await;
        } else if let Some(r) = delivery_receipt {
            r.confirm_ok();
        }
    }

    pub(super) async fn answer_question(&mut self, request_id: String, answers: Vec<Vec<String>>) {
        if let Some(p) = self.pending_perms.remove(&request_id)
            && p.is_question
        {
            let mut answers_obj = serde_json::Map::new();
            for (idx, q_text) in p.question_texts.iter().enumerate() {
                let ans_str = answers.get(idx).map(|v| v.join(", ")).unwrap_or_default();
                answers_obj.insert(q_text.clone(), Value::String(ans_str));
            }
            let mut updated = p.original_input.clone();
            if let Some(obj) = updated.as_object_mut() {
                obj.insert("answers".into(), Value::Object(answers_obj));
            }
            let resp = json!({
                "type": "control_response",
                "response": {
                    "subtype": "success",
                    "request_id": p.control_request_id,
                    "response": {
                        "behavior": "allow",
                        "updatedInput": updated,
                        "toolUseID": p.tool_use_id
                    }
                }
            });
            let _ = self.shim.write_stdin_line(resp.to_string()).await;
            self.emit_post_perm_status().await;
        }
    }
}

#[cfg(all(test, unix))]
#[allow(clippy::too_many_arguments)]
pub(super) async fn handle_claude_control_request(
    val: &Value,
    current_mode: &SessionMode,
    workspace_cwd: &Path,
    last_plan_file_path: Option<&str>,
    last_assistant_text: Option<&str>,
    active_turn_id: &Option<String>,
    frame_seq: Option<u64>,
    shim: &orbit_shim::ShimClient,
    pending_perms: &mut HashMap<String, PendingClaudePerm>,
    pending_perm_order: &mut VecDeque<String>,
    resolved_perms: &crate::driver::ResolvedPermissionTracker,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    handle_claude_control_request_with_extra_roots(
        val,
        current_mode,
        workspace_cwd,
        last_plan_file_path,
        last_assistant_text,
        &[],
        active_turn_id,
        frame_seq,
        shim,
        pending_perms,
        pending_perm_order,
        resolved_perms,
        evt_tx,
    )
    .await;
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn handle_claude_control_request_with_extra_roots(
    val: &Value,
    current_mode: &SessionMode,
    workspace_cwd: &Path,
    last_plan_file_path: Option<&str>,
    last_assistant_text: Option<&str>,
    extra_plan_roots: &[PathBuf],
    active_turn_id: &Option<String>,
    frame_seq: Option<u64>,
    shim: &orbit_shim::ShimClient,
    pending_perms: &mut HashMap<String, PendingClaudePerm>,
    pending_perm_order: &mut VecDeque<String>,
    resolved_perms: &crate::driver::ResolvedPermissionTracker,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let Some(ctrl_req_id) = val.get("request_id").and_then(|v| v.as_str()) else {
        return;
    };
    let provider_rpc_id_json =
        serde_json::to_string(ctrl_req_id).unwrap_or_else(|_| "null".to_string());
    if resolved_perms
        .lookup_resolved(&provider_rpc_id_json, frame_seq)
        .is_some()
    {
        return;
    }
    let req = &val["request"];
    if req.get("subtype").and_then(|v| v.as_str()) != Some("can_use_tool") {
        return;
    }

    let tool_name = req
        .get("tool_name")
        .and_then(|v| v.as_str())
        .unwrap_or("Tool");
    let tool_use_id = req
        .get("tool_use_id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let input = req.get("input").cloned().unwrap_or_else(|| json!({}));
    let suggestions = req
        .get("permission_suggestions")
        .cloned()
        .unwrap_or_else(|| json!([]));

    if tool_name == "AskUserQuestion" {
        let q_arr = input
            .get("questions")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        let mut items = Vec::new();
        let mut q_texts = Vec::new();
        for (i, q) in q_arr.iter().enumerate() {
            let qt = q
                .get("question")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let opts = q
                .get("options")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|o| {
                            o.get("label")
                                .and_then(|l| l.as_str())
                                .map(ToOwned::to_owned)
                        })
                        .collect()
                })
                .unwrap_or_default();
            q_texts.push(qt.clone());
            items.push(QuestionItem {
                id: format!("cq_{i}"),
                header: q
                    .get("header")
                    .and_then(|v| v.as_str())
                    .map(ToOwned::to_owned),
                question: qt,
                options: opts,
                is_multi_select: q
                    .get("multiSelect")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false),
            });
        }
        let req_id = format!("clq_{}", Uuid::new_v4().simple());
        pending_perms.insert(
            req_id.clone(),
            PendingClaudePerm {
                control_request_id: ctrl_req_id.to_string(),
                tool_use_id,
                original_input: input,
                permission_suggestions: suggestions,
                is_question: true,
                question_texts: q_texts,
                original_plan_markdown: String::new(),
                source_shim_seq: frame_seq.unwrap_or(0),
            },
        );
        pending_perm_order.push_back(req_id.clone());
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(
                AgentStatus::AwaitingPermission {
                    turn_id: active_turn_id.clone().unwrap_or_default(),
                    request_id: req_id.clone(),
                },
            ))
            .await;
        let _ = evt_tx
            .send(DriverEvent::QuestionRequest {
                request_id: req_id,
                questions: items,
            })
            .await;
        return;
    }

    let existing_req_id = pending_perms
        .iter()
        .find(|(_, p)| !p.is_question && p.control_request_id == ctrl_req_id)
        .map(|(id, _)| id.clone());
    let req_id = existing_req_id.unwrap_or_else(|| format!("clp_{}", Uuid::new_v4().simple()));
    let raw_title = req
        .get("title")
        .or_else(|| req.get("description"))
        .and_then(|v| v.as_str())
        .map(ToOwned::to_owned);

    let mut plan_approval = orbit_protocol::extract_plan_approval_from_tool_input(
        tool_name,
        &input,
        raw_title.as_deref(),
        matches!(current_mode, SessionMode::Plan),
        Some("exit_plan_mode"),
    );
    if let Some(ref mut plan) = plan_approval {
        crate::plan_approval::enrich_plan_payload_with_extra_roots(
            plan,
            workspace_cwd,
            last_plan_file_path,
            last_assistant_text,
            extra_plan_roots,
        );
    }

    // In `SessionMode::FullAccess`, auto-approve any non-plan, non-question `can_use_tool` request
    // (parity with Codex, Antigravity, Pi, and ACP drivers; Orbit PreToolUse hooks & Deny rules
    // already ran via `internal-pre-tool-use` before `can_use_tool`).
    if plan_approval.is_none() && matches!(current_mode, SessionMode::FullAccess) {
        let resp = json!({
            "type": "control_response",
            "response": {
                "subtype": "success",
                "request_id": ctrl_req_id,
                "response": {
                    "behavior": "allow",
                    "updatedInput": &input,
                    "updatedPermissions": json!([]),
                    "toolUseID": &tool_use_id,
                    "decisionClassification": "user_temporary"
                }
            }
        });
        let _ = shim.write_stdin_line(resp.to_string()).await;
        return;
    }

    let title = if let Some(ref plan) = plan_approval {
        plan.plan_title
            .clone()
            .unwrap_or_else(|| "Review implementation plan".to_string())
    } else {
        raw_title.unwrap_or_else(|| format!("Claude wants to use {tool_name}"))
    };
    let detail = map_claude_tool_detail(tool_name, &input, None);
    let allowed_decisions = if plan_approval.is_some() {
        vec!["allow".into(), "deny".into()]
    } else {
        vec!["allow".into(), "allow_always".into(), "deny".into()]
    };
    let original_plan_markdown = plan_approval
        .as_ref()
        .map(|p| p.plan_markdown.clone())
        .unwrap_or_default();
    let provider_routing_json = json!({
        "tool_use_id": tool_use_id,
        "original_input": input,
        "permission_suggestions": suggestions,
        "original_plan_markdown": original_plan_markdown,
    })
    .to_string();

    pending_perms.insert(
        req_id.clone(),
        PendingClaudePerm {
            control_request_id: ctrl_req_id.to_string(),
            tool_use_id,
            original_input: input,
            permission_suggestions: suggestions,
            is_question: false,
            question_texts: Vec::new(),
            original_plan_markdown,
            source_shim_seq: frame_seq.unwrap_or(0),
        },
    );
    if !pending_perm_order.contains(&req_id) {
        pending_perm_order.push_back(req_id.clone());
    }

    let _ = evt_tx
        .send(DriverEvent::PermissionRouteRegistered {
            request_id: req_id.clone(),
            provider_rpc_id_json,
            provider_routing_json,
        })
        .await;
    let _ = evt_tx
        .send(DriverEvent::PermissionRequest {
            request_id: req_id.clone(),
            title,
            detail,
            allowed_decisions,
            plan_approval,
        })
        .await;
    let _ = evt_tx
        .send(DriverEvent::StatusChanged(
            AgentStatus::AwaitingPermission {
                turn_id: active_turn_id.clone().unwrap_or_default(),
                request_id: req_id,
            },
        ))
        .await;
}
