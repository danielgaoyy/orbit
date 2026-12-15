//! Codex app-server approval and user-input requests, including post-resolution status.

use std::collections::{HashMap, VecDeque};

use orbit_protocol::{AgentStatus, QuestionItem, SessionMode, ToolCallDetail};
use serde_json::{Value, json};
use tokio::sync::mpsc;

use super::tools::{codex_file_change_single_concrete_path, format_codex_cmd};
use crate::driver::DriverEvent;

#[derive(Debug, Clone)]
pub(super) enum PendingCodexApprovalKind {
    Standard,
    PermissionsGrant { permissions: Value },
    LegacyReview,
}

impl PendingCodexApprovalKind {
    pub(super) fn from_routing(route: &Value) -> Self {
        match route.get("kind").and_then(Value::as_str) {
            Some("permissions_grant") => Self::PermissionsGrant {
                permissions: route
                    .get("permissions")
                    .cloned()
                    .unwrap_or_else(|| json!({})),
            },
            Some("legacy_review") => Self::LegacyReview,
            _ => Self::Standard,
        }
    }

    pub(super) fn response_result(&self, decision: &str) -> Value {
        match self {
            Self::Standard => {
                let wire_dec = match decision {
                    "allow" | "allow_always" => "accept",
                    _ => "decline",
                };
                json!({ "decision": wire_dec })
            }
            Self::PermissionsGrant { permissions } => match decision {
                "allow_always" => json!({ "permissions": permissions, "scope": "session" }),
                "allow" => json!({ "permissions": permissions, "scope": "turn" }),
                _ => json!({ "permissions": {}, "scope": "turn" }),
            },
            Self::LegacyReview => {
                let wire_dec = match decision {
                    "allow_always" => "approved_for_session",
                    "allow" => "approved",
                    _ => "abort",
                };
                json!({ "decision": wire_dec })
            }
        }
    }
}

pub(super) struct PendingCodexApproval {
    pub(super) rpc_id: Value,
    pub(super) source_shim_seq: u64,
    pub(super) kind: PendingCodexApprovalKind,
}

pub(super) struct PendingCodexQuestion {
    pub(super) rpc_id: Value,
    pub(super) question_ids: Vec<String>,
}

fn codex_rpc_id_key(rpc_id: &Value) -> String {
    if let Some(s) = rpc_id.as_str() {
        s.to_string()
    } else if let Some(u) = rpc_id.as_u64() {
        u.to_string()
    } else if let Some(i) = rpc_id.as_i64() {
        i.to_string()
    } else {
        rpc_id.to_string()
    }
}

pub(super) async fn cancel_pending_codex_approvals_and_questions(
    shim: &orbit_shim::ShimClient,
    pending_approvals: &mut HashMap<String, PendingCodexApproval>,
    pending_questions: &mut HashMap<String, PendingCodexQuestion>,
    pending_gate_order: &mut VecDeque<String>,
) {
    pending_gate_order.clear();
    for (_, app) in pending_approvals.drain() {
        let resp = json!({
            "id": app.rpc_id,
            "result": app.kind.response_result("deny")
        });
        let _ = shim.write_stdin_line(resp.to_string()).await;
    }
    for (_, pq) in pending_questions.drain() {
        let resp = json!({
            "id": pq.rpc_id,
            "result": { "answers": {} }
        });
        let _ = shim.write_stdin_line(resp.to_string()).await;
    }
}

pub(super) async fn emit_codex_post_gate_status(
    pending_approvals: &HashMap<String, PendingCodexApproval>,
    pending_questions: &HashMap<String, PendingCodexQuestion>,
    pending_synthetic_plan_gate: &Option<String>,
    pending_gate_order: &mut VecDeque<String>,
    client_turn_id: &Option<String>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    while let Some(front) = pending_gate_order.front() {
        let still_pending = pending_approvals.contains_key(front)
            || pending_questions.contains_key(front)
            || pending_synthetic_plan_gate.as_deref() == Some(front.as_str());
        if still_pending {
            break;
        }
        pending_gate_order.pop_front();
    }
    let next_req_id = pending_gate_order
        .front()
        .cloned()
        .or_else(|| pending_approvals.keys().next().cloned())
        .or_else(|| pending_questions.keys().next().cloned())
        .or_else(|| pending_synthetic_plan_gate.clone());
    if let Some(req_id) = next_req_id {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(
                AgentStatus::AwaitingPermission {
                    turn_id: client_turn_id.clone().unwrap_or_default(),
                    request_id: req_id,
                },
            ))
            .await;
    } else if let Some(tid) = client_turn_id {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Running {
                turn_id: tid.clone(),
            }))
            .await;
    } else {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn handle_codex_server_request(
    rpc_id: &Value,
    method: &str,
    params: &Value,
    mode: &SessionMode,
    client_turn_id: &Option<String>,
    frame_seq: Option<u64>,
    tool_detail_cache: &crate::driver::ToolCallCache<ToolCallDetail>,
    shim: &orbit_shim::ShimClient,
    pending_approvals: &mut HashMap<String, PendingCodexApproval>,
    pending_questions: &mut HashMap<String, PendingCodexQuestion>,
    pending_gate_order: &mut VecDeque<String>,
    resolved_perms: &crate::driver::ResolvedPermissionTracker,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let rpc_id_json = rpc_id.to_string();
    let rpc_id_key = codex_rpc_id_key(rpc_id);
    if matches!(
        method,
        "item/commandExecution/requestApproval"
            | "item/fileChange/requestApproval"
            | "item/permissions/requestApproval"
            | "execCommandApproval"
            | "applyPatchApproval"
            | "item/plan/requestApproval"
            | "plan/requestApproval"
    ) && resolved_perms
        .lookup_resolved(&rpc_id_json, frame_seq)
        .is_some()
    {
        return;
    }
    match method {
        "item/commandExecution/requestApproval" => {
            if matches!(mode, SessionMode::FullAccess) {
                let _ = shim
                    .write_stdin_line(
                        json!({ "id": rpc_id, "result": { "decision": "accept" } }).to_string(),
                    )
                    .await;
                return;
            }
            let req_id = format!("cperm_{rpc_id_key}");
            let cmd = format_codex_cmd(&params["command"]);
            let cwd = params
                .get("cwd")
                .and_then(|v| v.as_str())
                .map(ToOwned::to_owned);
            pending_approvals.insert(
                req_id.clone(),
                PendingCodexApproval {
                    rpc_id: rpc_id.clone(),
                    source_shim_seq: frame_seq.unwrap_or(0),
                    kind: PendingCodexApprovalKind::Standard,
                },
            );
            if !pending_gate_order.contains(&req_id) {
                pending_gate_order.push_back(req_id.clone());
            }
            let _ = evt_tx
                .send(DriverEvent::PermissionRouteRegistered {
                    request_id: req_id.clone(),
                    provider_rpc_id_json: rpc_id_json.clone(),
                    provider_routing_json: "{}".to_string(),
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::PermissionRequest {
                    request_id: req_id.clone(),
                    title: format!("Run command: {cmd}"),
                    detail: ToolCallDetail::Shell {
                        command: cmd,
                        cwd,
                        exit_code: None,
                        output_preview: None,
                    },
                    allowed_decisions: vec!["allow".into(), "allow_always".into(), "deny".into()],
                    plan_approval: None,
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
        "item/fileChange/requestApproval" => {
            if matches!(mode, SessionMode::FullAccess | SessionMode::AcceptEdits) {
                let _ = shim
                    .write_stdin_line(
                        json!({ "id": rpc_id, "result": { "decision": "accept" } }).to_string(),
                    )
                    .await;
                return;
            }
            let req_id = format!("cfile_{rpc_id_key}");
            let item_id = params.get("itemId").and_then(|v| v.as_str()).unwrap_or("");
            let cached_detail = tool_detail_cache.get(item_id).cloned();
            let allow_always_eligible = cached_detail
                .as_ref()
                .is_some_and(codex_file_change_single_concrete_path);
            let detail = cached_detail.unwrap_or_else(|| ToolCallDetail::FileEdit {
                path: "workspace files".into(),
                unified_diff: None,
            });
            let allowed_decisions = if allow_always_eligible {
                vec!["allow".into(), "allow_always".into(), "deny".into()]
            } else {
                vec!["allow".into(), "deny".into()]
            };
            pending_approvals.insert(
                req_id.clone(),
                PendingCodexApproval {
                    rpc_id: rpc_id.clone(),
                    source_shim_seq: frame_seq.unwrap_or(0),
                    kind: PendingCodexApprovalKind::Standard,
                },
            );
            if !pending_gate_order.contains(&req_id) {
                pending_gate_order.push_back(req_id.clone());
            }
            let _ = evt_tx
                .send(DriverEvent::PermissionRouteRegistered {
                    request_id: req_id.clone(),
                    provider_rpc_id_json: rpc_id_json.clone(),
                    provider_routing_json: "{}".to_string(),
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::PermissionRequest {
                    request_id: req_id.clone(),
                    title: "Approve file modifications".into(),
                    detail,
                    allowed_decisions,
                    plan_approval: None,
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
        "item/plan/requestApproval" | "plan/requestApproval" => {
            let req_id = format!("cplan_rpc_{rpc_id_key}");
            let plan_markdown = params
                .get("plan")
                .or_else(|| params.get("text"))
                .or_else(|| params.get("markdown"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .unwrap_or_default()
                .to_string();
            let plan_title = params
                .get("title")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .or_else(|| orbit_protocol::extract_plan_title(&plan_markdown));
            let title = plan_title
                .clone()
                .unwrap_or_else(|| "Review implementation plan".to_string());
            let payload = orbit_protocol::PlanApprovalPayload {
                plan_markdown: plan_markdown.clone(),
                plan_title,
                plan_file_path: orbit_protocol::extract_plan_file_path(params),
                summary: None,
                plan_file_backed: false,
                allowed_prompts: Vec::new(),
                source: Some("codex_plan_rpc".to_string()),
            };
            pending_approvals.insert(
                req_id.clone(),
                PendingCodexApproval {
                    rpc_id: rpc_id.clone(),
                    source_shim_seq: frame_seq.unwrap_or(0),
                    kind: PendingCodexApprovalKind::Standard,
                },
            );
            if !pending_gate_order.contains(&req_id) {
                pending_gate_order.push_back(req_id.clone());
            }
            let _ = evt_tx
                .send(DriverEvent::PermissionRouteRegistered {
                    request_id: req_id.clone(),
                    provider_rpc_id_json: rpc_id_json.clone(),
                    provider_routing_json: "{}".to_string(),
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::PermissionRequest {
                    request_id: req_id.clone(),
                    title,
                    detail: ToolCallDetail::Generic {
                        tool_name: "ExitPlanMode".into(),
                        arguments_json: params.to_string(),
                    },
                    allowed_decisions: vec!["allow".into(), "deny".into()],
                    plan_approval: Some(payload),
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
        "item/permissions/requestApproval" => {
            let requested_perms = params
                .get("permissions")
                .cloned()
                .unwrap_or_else(|| json!({}));
            if matches!(mode, SessionMode::FullAccess) {
                let _ = shim
                    .write_stdin_line(
                        json!({
                            "id": rpc_id,
                            "result": {
                                "permissions": requested_perms,
                                "scope": "session"
                            }
                        })
                        .to_string(),
                    )
                    .await;
                return;
            }
            let req_id = format!("cgrant_{rpc_id_key}");
            let reason = params
                .get("reason")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Grant additional sandbox permissions");
            let routing_json = json!({
                "kind": "permissions_grant",
                "permissions": &requested_perms,
            })
            .to_string();
            pending_approvals.insert(
                req_id.clone(),
                PendingCodexApproval {
                    rpc_id: rpc_id.clone(),
                    source_shim_seq: frame_seq.unwrap_or(0),
                    kind: PendingCodexApprovalKind::PermissionsGrant {
                        permissions: requested_perms.clone(),
                    },
                },
            );
            if !pending_gate_order.contains(&req_id) {
                pending_gate_order.push_back(req_id.clone());
            }
            let _ = evt_tx
                .send(DriverEvent::PermissionRouteRegistered {
                    request_id: req_id.clone(),
                    provider_rpc_id_json: rpc_id_json.clone(),
                    provider_routing_json: routing_json,
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::PermissionRequest {
                    request_id: req_id.clone(),
                    title: reason.to_string(),
                    detail: ToolCallDetail::Generic {
                        tool_name: "RequestPermissions".into(),
                        arguments_json: requested_perms.to_string(),
                    },
                    allowed_decisions: vec!["allow".into(), "allow_always".into(), "deny".into()],
                    plan_approval: None,
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
        "execCommandApproval" => {
            if matches!(mode, SessionMode::FullAccess) {
                let _ = shim
                    .write_stdin_line(
                        json!({ "id": rpc_id, "result": { "decision": "approved" } }).to_string(),
                    )
                    .await;
                return;
            }
            let req_id = format!("cexec_{rpc_id_key}");
            let cmd = format_codex_cmd(&params["command"]);
            let cwd = params
                .get("cwd")
                .and_then(|v| v.as_str())
                .map(ToOwned::to_owned);
            pending_approvals.insert(
                req_id.clone(),
                PendingCodexApproval {
                    rpc_id: rpc_id.clone(),
                    source_shim_seq: frame_seq.unwrap_or(0),
                    kind: PendingCodexApprovalKind::LegacyReview,
                },
            );
            if !pending_gate_order.contains(&req_id) {
                pending_gate_order.push_back(req_id.clone());
            }
            let _ = evt_tx
                .send(DriverEvent::PermissionRouteRegistered {
                    request_id: req_id.clone(),
                    provider_rpc_id_json: rpc_id_json.clone(),
                    provider_routing_json: json!({ "kind": "legacy_review" }).to_string(),
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::PermissionRequest {
                    request_id: req_id.clone(),
                    title: format!("Run command: {cmd}"),
                    detail: ToolCallDetail::Shell {
                        command: cmd,
                        cwd,
                        exit_code: None,
                        output_preview: None,
                    },
                    allowed_decisions: vec!["allow".into(), "allow_always".into(), "deny".into()],
                    plan_approval: None,
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
        "applyPatchApproval" => {
            if matches!(mode, SessionMode::FullAccess | SessionMode::AcceptEdits) {
                let _ = shim
                    .write_stdin_line(
                        json!({ "id": rpc_id, "result": { "decision": "approved" } }).to_string(),
                    )
                    .await;
                return;
            }
            let req_id = format!("cpatch_{rpc_id_key}");
            let path = params
                .get("fileChanges")
                .and_then(Value::as_object)
                .and_then(|m| m.keys().next())
                .cloned()
                .unwrap_or_else(|| "workspace files".into());
            pending_approvals.insert(
                req_id.clone(),
                PendingCodexApproval {
                    rpc_id: rpc_id.clone(),
                    source_shim_seq: frame_seq.unwrap_or(0),
                    kind: PendingCodexApprovalKind::LegacyReview,
                },
            );
            if !pending_gate_order.contains(&req_id) {
                pending_gate_order.push_back(req_id.clone());
            }
            let _ = evt_tx
                .send(DriverEvent::PermissionRouteRegistered {
                    request_id: req_id.clone(),
                    provider_rpc_id_json: rpc_id_json.clone(),
                    provider_routing_json: json!({ "kind": "legacy_review" }).to_string(),
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::PermissionRequest {
                    request_id: req_id.clone(),
                    title: "Approve file modifications".into(),
                    detail: ToolCallDetail::FileEdit {
                        path,
                        unified_diff: None,
                    },
                    allowed_decisions: vec!["allow".into(), "deny".into()],
                    plan_approval: None,
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
        "item/tool/requestUserInput" | "tool/requestUserInput" => {
            let Some(q_arr) = params.get("questions").and_then(|v| v.as_array()) else {
                let _ = shim
                    .write_stdin_line(
                        json!({ "id": rpc_id, "result": { "answers": {} } }).to_string(),
                    )
                    .await;
                return;
            };
            let mut items = Vec::new();
            let mut q_ids = Vec::new();
            for (idx, q) in q_arr.iter().enumerate() {
                let qid = q
                    .get("id")
                    .and_then(|v| v.as_str())
                    .map(ToOwned::to_owned)
                    .unwrap_or_else(|| format!("q{idx}"));
                let opts = q
                    .get("options")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|o| {
                                o.get("label")
                                    .and_then(|l| l.as_str())
                                    .or_else(|| o.as_str())
                                    .map(ToOwned::to_owned)
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                q_ids.push(qid.clone());
                items.push(QuestionItem {
                    id: qid,
                    header: q
                        .get("header")
                        .and_then(|v| v.as_str())
                        .map(ToOwned::to_owned),
                    question: q
                        .get("question")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string(),
                    options: opts,
                    is_multi_select: q
                        .get("multiSelect")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false),
                });
            }
            let req_id = format!("cq_{rpc_id_key}");
            pending_questions.insert(
                req_id.clone(),
                PendingCodexQuestion {
                    rpc_id: rpc_id.clone(),
                    question_ids: q_ids,
                },
            );
            pending_gate_order.push_back(req_id.clone());
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: client_turn_id.clone().unwrap_or_default(),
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
        }
        "mcpServer/elicitation/request" => {
            let _ = shim
                .write_stdin_line(
                    json!({
                        "id": rpc_id,
                        "result": { "action": "decline", "content": null }
                    })
                    .to_string(),
                )
                .await;
        }
        "item/tool/call" => {
            let _ = shim
                .write_stdin_line(
                    json!({
                        "id": rpc_id,
                        "result": { "contentItems": [], "success": false }
                    })
                    .to_string(),
                )
                .await;
        }
        _ => {
            let _ = shim
                .write_stdin_line(json!({ "id": rpc_id, "result": {} }).to_string())
                .await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codex_pending_approval_kind_serializes_exact_wire_responses() {
        let requested = json!({ "network": { "enabled": true } });
        let grant = PendingCodexApprovalKind::PermissionsGrant {
            permissions: requested.clone(),
        };
        assert_eq!(
            grant.response_result("allow"),
            json!({ "permissions": requested, "scope": "turn" })
        );
        assert_eq!(
            grant.response_result("allow_always"),
            json!({ "permissions": requested, "scope": "session" })
        );
        assert_eq!(
            grant.response_result("deny"),
            json!({ "permissions": {}, "scope": "turn" })
        );

        let routing = json!({
            "rpc_id": 77,
            "kind": "permissions_grant",
            "permissions": requested,
        });
        let hydrated = PendingCodexApprovalKind::from_routing(&routing);
        assert_eq!(
            hydrated.response_result("allow"),
            grant.response_result("allow")
        );

        let legacy = PendingCodexApprovalKind::LegacyReview;
        assert_eq!(
            legacy.response_result("allow"),
            json!({ "decision": "approved" })
        );
        assert_eq!(
            legacy.response_result("allow_always"),
            json!({ "decision": "approved_for_session" })
        );
        assert_eq!(
            legacy.response_result("deny"),
            json!({ "decision": "abort" })
        );
    }
}
