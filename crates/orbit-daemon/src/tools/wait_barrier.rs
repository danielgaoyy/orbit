//! Multi-agent `wait` barrier and inline wait fallback helpers.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::{Duration, Instant};

use orbit_protocol::{
    AgentMessageDeliveryStatus, AgentStatus, AgentSummary, PendingPermissionSummary,
    TimelinePayload, WireMessage,
};
use serde_json::{Value, json};
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::connected_hosts::RemoteHostEvent;
use crate::manager::{AgentOrchestrator, DaemonBroadcast};

use super::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum WaitMode {
    All,
    Any,
}

impl WaitMode {
    pub(super) fn parse(raw: Option<&str>) -> anyhow::Result<Self> {
        match raw.map(str::trim).filter(|s| !s.is_empty()) {
            None => Ok(Self::All),
            Some(s) if s.eq_ignore_ascii_case("all") => Ok(Self::All),
            Some(s) if s.eq_ignore_ascii_case("any") => Ok(Self::Any),
            Some(other) => {
                anyhow::bail!("unsupported wait_mode `{other}` (expected `all` or `any`)")
            }
        }
    }

    pub(super) fn as_str(self) -> &'static str {
        match self {
            Self::All => "all",
            Self::Any => "any",
        }
    }
}

#[derive(Debug, Clone)]
pub(super) struct WaitTargetSpec {
    pub(super) agent_id: String,
    pub(super) min_settled_seq: Option<u64>,
}

#[derive(Debug, Clone)]
pub(super) struct WaitBarrierOptions {
    wait_mode: WaitMode,
    pub(super) timeout: Duration,
    break_on_permission: bool,
    suppress_finish_notifications: bool,
    pub(super) max_response_chars: usize,
}

impl WaitBarrierOptions {
    pub(super) fn from_args(args: &Value, default_suppress: bool) -> anyhow::Result<Self> {
        let wait_mode = WaitMode::parse(opt_str(args, "wait_mode").as_deref())?;
        let timeout_secs = args
            .get("timeout_seconds")
            .and_then(Value::as_u64)
            .unwrap_or(120)
            .clamp(1, 300);
        let break_on_permission = args
            .get("break_on_permission")
            .and_then(Value::as_bool)
            .unwrap_or(true);
        let suppress_finish_notifications = args
            .get("suppress_finish_notifications")
            .and_then(Value::as_bool)
            .unwrap_or(default_suppress);
        let max_response_chars = args
            .get("max_response_chars")
            .and_then(Value::as_u64)
            .unwrap_or(4000)
            .clamp(200, 16_000) as usize;
        Ok(Self {
            wait_mode,
            timeout: Duration::from_secs(timeout_secs),
            break_on_permission,
            suppress_finish_notifications,
            max_response_chars,
        })
    }
}

#[derive(Debug, Clone)]
pub(super) struct WaitSettledResult {
    pub(super) agent_id: String,
    host_id: String,
    title: Option<String>,
    outcome: &'static str,
    status: Option<AgentStatus>,
    error: Option<String>,
    last_assistant_message: Option<String>,
    truncated: bool,
    pending_permissions: Vec<PendingPermissionSummary>,
}

impl WaitSettledResult {
    fn is_terminal_for_suppression(&self) -> bool {
        matches!(
            self.outcome,
            "completed" | "error" | "closed" | "archived" | "not_found" | "deleted"
        )
    }

    fn to_json(&self) -> Value {
        json!({
            "agent_id": self.agent_id,
            "host_id": self.host_id,
            "title": self.title,
            "outcome": self.outcome,
            "status": self.status,
            "error": self.error,
            "last_assistant_message": self.last_assistant_message,
            "truncated": self.truncated,
            "pending_permissions": self.pending_permissions,
        })
    }
}

pub(super) struct WaitTargetState {
    spec: WaitTargetSpec,
    saw_active: bool,
    existed_at_start: bool,
    disappeared: bool,
    settled: Option<WaitSettledResult>,
}

pub(super) fn clip_wait_response(raw: Option<String>, max_chars: usize) -> (Option<String>, bool) {
    let Some(text) = raw else {
        return (None, false);
    };
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return (None, false);
    }
    let total = trimmed.chars().count();
    if total > max_chars {
        let head: String = trimmed.chars().take(max_chars).collect();
        let omitted = total - max_chars;
        (
            Some(format!(
                "{head}\n[truncated {omitted} chars; use get_agent_activity for full response]"
            )),
            true,
        )
    } else {
        (Some(trimmed.to_string()), false)
    }
}

pub(super) fn timeline_ready_for_wait(
    events: &[orbit_protocol::TimelineEvent],
    min_settled_seq: Option<u64>,
    saw_active: bool,
) -> bool {
    let latest_prompt = events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::UserPrompt { .. } => Some((e.seq, false)),
        TimelinePayload::AgentMessage {
            delivery_status, ..
        } => Some((
            e.seq,
            matches!(delivery_status, Some(AgentMessageDeliveryStatus::Queued)),
        )),
        _ => None,
    });
    if matches!(latest_prompt, Some((_, true))) {
        return false;
    }
    let last_prompt_seq = latest_prompt.map(|(s, _)| s);
    let last_reply_seq = events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::AssistantMessage {
            streaming: false, ..
        } => Some(e.seq),
        _ => None,
    });
    if let Some(base_seq) = min_settled_seq {
        let completed_after_base =
            last_reply_seq.is_some_and(|r| r > base_seq && last_prompt_seq.is_none_or(|p| r > p));
        let active_after_base = saw_active && last_prompt_seq.is_some_and(|p| p > base_seq);
        completed_after_base || active_after_base
    } else {
        saw_active || crate::finish_subscriptions::timeline_has_completed_latest_turn(events)
    }
}

pub(super) fn latest_non_streaming_assistant_text(
    events: &[orbit_protocol::TimelineEvent],
) -> Option<String> {
    events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::AssistantMessage {
            streaming: false,
            text,
            ..
        } if !text.trim().is_empty() => Some(text.clone()),
        _ => None,
    })
}

pub(super) fn local_agent_max_seq(rt: &Arc<DaemonRuntime>, ag: &AgentSummary) -> u64 {
    let tail_seq = rt
        .store
        .fetch_timeline_tail_budgeted(&ag.agent_id, 4, usize::MAX)
        .ok()
        .and_then(|(evs, _)| evs.last().map(|e| e.seq))
        .unwrap_or(0);
    ag.latest_seq.max(tail_seq)
}

pub(super) async fn fetch_remote_agent_summary(
    rt: &Arc<DaemonRuntime>,
    mesh_id: Option<&str>,
    remote_host_id: &str,
    agent_id: &str,
) -> anyhow::Result<AgentSummary> {
    let req_id = Uuid::new_v4();
    let resp = send_scoped_peer_rpc(
        rt,
        mesh_id,
        remote_host_id,
        req_id,
        WireMessage::ListAgents {
            request_id: req_id,
            workspace_id: None,
            include_archived: true,
            include_background: true,
            parent_agent_id: None,
        },
        Duration::from_secs(15),
    )
    .await?;
    match resp {
        WireMessage::AgentsSnapshot { agents, .. } => agents
            .into_iter()
            .find(|a| a.agent_id == agent_id)
            .ok_or_else(|| anyhow::anyhow!("remote agent `{agent_id}` not found")),
        WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
        _ => anyhow::bail!("unexpected remote response to ListAgents"),
    }
}

pub(super) async fn local_child_has_pending_async_work(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    ag: &AgentSummary,
) -> bool {
    if ag.archived_at.is_some()
        || matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. })
    {
        return false;
    }
    let aid = ag.agent_id.clone();
    let status = ag.status.clone();
    let excluded_caller = caller_agent_id.map(ToOwned::to_owned);
    let self_host_id = rt.host_info.host_id.clone();
    let grace_ids = rt.orchestrator.active_deferred_grace_ids();
    rt.orchestrator
        .with_store(move |s| {
            AgentOrchestrator::agent_has_non_cyclic_pending_async_work_excluding(
                s,
                &aid,
                &status,
                Some(&grace_ids),
                excluded_caller.as_deref(),
                Some(&self_host_id),
            )
        })
        .await
        .unwrap_or(false)
}

pub(super) async fn fetch_local_permissions_with_retry(
    rt: &Arc<DaemonRuntime>,
    agent_id: &str,
    request_id: &str,
    deadline: Instant,
) -> Vec<PendingPermissionSummary> {
    for attempt in 0..6u32 {
        let perms = rt
            .orchestrator
            .list_pending_permissions(Some(agent_id))
            .await;
        if perms.iter().any(|p| p.request_id == request_id) || attempt == 5 {
            return perms;
        }
        let now = Instant::now();
        if now >= deadline {
            return perms;
        }
        let sleep_dur = Duration::from_millis(100).min(deadline - now);
        tokio::time::sleep(sleep_dur).await;
    }
    Vec::new()
}

pub(super) async fn fetch_remote_permissions_with_retry(
    rt: &Arc<DaemonRuntime>,
    mesh_id: Option<&str>,
    remote_host_id: &str,
    agent_id: &str,
    request_id: &str,
    deadline: Instant,
) -> Vec<PendingPermissionSummary> {
    for attempt in 0..6u32 {
        let req_id = Uuid::new_v4();
        let resp = send_scoped_peer_rpc(
            rt,
            mesh_id,
            remote_host_id,
            req_id,
            WireMessage::ListPendingPermissions {
                request_id: req_id,
                agent_id: Some(agent_id.to_string()),
            },
            Duration::from_secs(10),
        )
        .await;
        match resp {
            Ok(WireMessage::PendingPermissionsSnapshot { permissions, .. }) => {
                if permissions.iter().any(|p| p.request_id == request_id) || attempt == 5 {
                    return permissions;
                }
            }
            _ => return Vec::new(),
        }
        let now = Instant::now();
        if now >= deadline {
            return Vec::new();
        }
        let sleep_dur = Duration::from_millis(100).min(deadline - now);
        tokio::time::sleep(sleep_dur).await;
    }
    Vec::new()
}

pub(super) async fn fetch_remote_timeline_tail(
    rt: &Arc<DaemonRuntime>,
    mesh_id: Option<&str>,
    remote_host_id: &str,
    agent_id: &str,
    tail_limit: u32,
) -> anyhow::Result<Vec<orbit_protocol::TimelineEvent>> {
    let req_id = Uuid::new_v4();
    let resp = send_scoped_peer_rpc(
        rt,
        mesh_id,
        remote_host_id,
        req_id,
        WireMessage::SubscribeTimeline {
            request_id: req_id,
            agent_id: agent_id.to_string(),
            since_seq: 0,
            tail_limit: Some(tail_limit),
        },
        Duration::from_secs(15),
    )
    .await?;
    match resp {
        WireMessage::TimelineCatchup { events, .. } => Ok(events),
        WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
        _ => anyhow::bail!("unexpected remote response to SubscribeTimeline"),
    }
}

pub(super) async fn evaluate_local_wait_target(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    state: &mut WaitTargetState,
    opts: &WaitBarrierOptions,
    deadline: Instant,
    is_initial: bool,
    final_snapshot: bool,
) -> bool {
    let aid = state.spec.agent_id.clone();
    let host_id = rt.host_info.host_id.clone();
    let ag_opt = rt.store.get_agent(&aid).ok().flatten();
    let Some(ag) = ag_opt else {
        let outcome = if state.disappeared || (!is_initial && state.existed_at_start) {
            "deleted"
        } else {
            "not_found"
        };
        if !final_snapshot || state.settled.is_none() {
            state.settled = Some(WaitSettledResult {
                agent_id: aid,
                host_id,
                title: None,
                outcome,
                status: None,
                error: None,
                last_assistant_message: None,
                truncated: false,
                pending_permissions: Vec::new(),
            });
        }
        return false;
    };
    if is_initial {
        state.existed_at_start = true;
    }

    if ag.archived_at.is_some() {
        let raw = rt.store.last_assistant_message_text(&aid).ok().flatten();
        let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
        state.settled = Some(WaitSettledResult {
            agent_id: aid,
            host_id,
            title: Some(ag.title),
            outcome: "archived",
            status: Some(ag.status),
            error: None,
            last_assistant_message: msg,
            truncated,
            pending_permissions: Vec::new(),
        });
        return false;
    }

    let build_result = |outcome: &'static str,
                        error: Option<String>,
                        msg: Option<String>,
                        truncated: bool,
                        perms: Vec<PendingPermissionSummary>,
                        ag_ref: &AgentSummary| WaitSettledResult {
        agent_id: ag_ref.agent_id.clone(),
        host_id: host_id.clone(),
        title: Some(ag_ref.title.clone()),
        outcome,
        status: Some(ag_ref.status.clone()),
        error,
        last_assistant_message: msg,
        truncated,
        pending_permissions: perms,
    };

    match &ag.status {
        AgentStatus::Initializing => {}
        AgentStatus::Running { .. } | AgentStatus::AutonomousWakeup { .. } => {
            state.saw_active = true;
        }
        AgentStatus::AwaitingPermission { request_id, .. } => {
            state.saw_active = true;
            if opts.break_on_permission {
                let perms =
                    fetch_local_permissions_with_retry(rt, &aid, request_id, deadline).await;
                let raw = rt.store.last_assistant_message_text(&aid).ok().flatten();
                let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
                state.settled = Some(build_result(
                    "awaiting_permission",
                    None,
                    msg,
                    truncated,
                    perms,
                    &ag,
                ));
                return true;
            }
        }
        AgentStatus::Error { message, .. } => {
            let raw = rt.store.last_assistant_message_text(&aid).ok().flatten();
            let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
            state.settled = Some(build_result(
                "error",
                Some(message.clone()),
                msg,
                truncated,
                Vec::new(),
                &ag,
            ));
            return false;
        }
        AgentStatus::Closed => {
            let raw = rt.store.last_assistant_message_text(&aid).ok().flatten();
            let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
            state.settled = Some(build_result(
                "closed",
                None,
                msg,
                truncated,
                Vec::new(),
                &ag,
            ));
            return false;
        }
        AgentStatus::Idle => {
            let has_delivery = rt.delivery.has_pending(&aid).await;
            let has_async = local_child_has_pending_async_work(rt, caller_agent_id, &ag).await;
            if has_delivery || has_async {
                state.saw_active = true;
            } else {
                let events = rt
                    .store
                    .fetch_timeline_tail_budgeted(&aid, 80, usize::MAX)
                    .map(|(evs, _)| evs)
                    .unwrap_or_default();
                if timeline_ready_for_wait(&events, state.spec.min_settled_seq, state.saw_active) {
                    let raw = rt
                        .store
                        .last_assistant_message_text(&aid)
                        .ok()
                        .flatten()
                        .or_else(|| latest_non_streaming_assistant_text(&events));
                    let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
                    state.settled = Some(build_result(
                        "completed",
                        None,
                        msg,
                        truncated,
                        Vec::new(),
                        &ag,
                    ));
                    return false;
                }
            }
        }
    }

    if final_snapshot && state.settled.is_none() {
        let perms = rt.orchestrator.list_pending_permissions(Some(&aid)).await;
        let raw = rt.store.last_assistant_message_text(&aid).ok().flatten();
        let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
        state.settled = Some(build_result("pending", None, msg, truncated, perms, &ag));
    }
    false
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn evaluate_remote_wait_target(
    rt: &Arc<DaemonRuntime>,
    mesh_id: Option<&str>,
    remote_host_id: &str,
    ag_opt: Option<&AgentSummary>,
    state: &mut WaitTargetState,
    opts: &WaitBarrierOptions,
    deadline: Instant,
    is_initial: bool,
    final_snapshot: bool,
) -> bool {
    let aid = state.spec.agent_id.clone();
    let host_id = remote_host_id.to_string();
    let Some(ag) = ag_opt else {
        let outcome = if state.disappeared || (!is_initial && state.existed_at_start) {
            "deleted"
        } else {
            "not_found"
        };
        if !final_snapshot || state.settled.is_none() {
            state.settled = Some(WaitSettledResult {
                agent_id: aid,
                host_id,
                title: None,
                outcome,
                status: None,
                error: None,
                last_assistant_message: None,
                truncated: false,
                pending_permissions: Vec::new(),
            });
        }
        return false;
    };
    if is_initial {
        state.existed_at_start = true;
    }

    if ag.archived_at.is_some() {
        let raw = fetch_remote_timeline_tail(rt, mesh_id, remote_host_id, &aid, 60)
            .await
            .ok()
            .and_then(|evs| latest_non_streaming_assistant_text(&evs));
        let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
        state.settled = Some(WaitSettledResult {
            agent_id: aid,
            host_id,
            title: Some(ag.title.clone()),
            outcome: "archived",
            status: Some(ag.status.clone()),
            error: None,
            last_assistant_message: msg,
            truncated,
            pending_permissions: Vec::new(),
        });
        return false;
    }

    match &ag.status {
        AgentStatus::Initializing => {}
        AgentStatus::Running { .. } | AgentStatus::AutonomousWakeup { .. } => {
            state.saw_active = true;
        }
        AgentStatus::AwaitingPermission { request_id, .. } => {
            state.saw_active = true;
            if opts.break_on_permission {
                let perms = fetch_remote_permissions_with_retry(
                    rt,
                    mesh_id,
                    remote_host_id,
                    &aid,
                    request_id,
                    deadline,
                )
                .await;
                let raw = fetch_remote_timeline_tail(rt, mesh_id, remote_host_id, &aid, 60)
                    .await
                    .ok()
                    .and_then(|evs| latest_non_streaming_assistant_text(&evs));
                let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
                state.settled = Some(WaitSettledResult {
                    agent_id: aid,
                    host_id,
                    title: Some(ag.title.clone()),
                    outcome: "awaiting_permission",
                    status: Some(ag.status.clone()),
                    error: None,
                    last_assistant_message: msg,
                    truncated,
                    pending_permissions: perms,
                });
                return true;
            }
        }
        AgentStatus::Error { message, .. } => {
            let raw = fetch_remote_timeline_tail(rt, mesh_id, remote_host_id, &aid, 60)
                .await
                .ok()
                .and_then(|evs| latest_non_streaming_assistant_text(&evs));
            let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
            state.settled = Some(WaitSettledResult {
                agent_id: aid,
                host_id,
                title: Some(ag.title.clone()),
                outcome: "error",
                status: Some(ag.status.clone()),
                error: Some(message.clone()),
                last_assistant_message: msg,
                truncated,
                pending_permissions: Vec::new(),
            });
            return false;
        }
        AgentStatus::Closed => {
            let raw = fetch_remote_timeline_tail(rt, mesh_id, remote_host_id, &aid, 60)
                .await
                .ok()
                .and_then(|evs| latest_non_streaming_assistant_text(&evs));
            let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
            state.settled = Some(WaitSettledResult {
                agent_id: aid,
                host_id,
                title: Some(ag.title.clone()),
                outcome: "closed",
                status: Some(ag.status.clone()),
                error: None,
                last_assistant_message: msg,
                truncated,
                pending_permissions: Vec::new(),
            });
            return false;
        }
        AgentStatus::Idle => {
            if ag.has_pending_async_work {
                state.saw_active = true;
            } else {
                let events = fetch_remote_timeline_tail(rt, mesh_id, remote_host_id, &aid, 80)
                    .await
                    .unwrap_or_default();
                if timeline_ready_for_wait(&events, state.spec.min_settled_seq, state.saw_active) {
                    let raw = latest_non_streaming_assistant_text(&events);
                    let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
                    state.settled = Some(WaitSettledResult {
                        agent_id: aid,
                        host_id,
                        title: Some(ag.title.clone()),
                        outcome: "completed",
                        status: Some(ag.status.clone()),
                        error: None,
                        last_assistant_message: msg,
                        truncated,
                        pending_permissions: Vec::new(),
                    });
                    return false;
                }
            }
        }
    }

    if final_snapshot && state.settled.is_none() {
        let perm_req_id = Uuid::new_v4();
        let perms = if let Ok(WireMessage::PendingPermissionsSnapshot { permissions, .. }) =
            send_scoped_peer_rpc(
                rt,
                mesh_id,
                remote_host_id,
                perm_req_id,
                WireMessage::ListPendingPermissions {
                    request_id: perm_req_id,
                    agent_id: Some(aid.clone()),
                },
                Duration::from_secs(10),
            )
            .await
        {
            permissions
        } else {
            Vec::new()
        };
        let raw = fetch_remote_timeline_tail(rt, mesh_id, remote_host_id, &aid, 60)
            .await
            .ok()
            .and_then(|evs| latest_non_streaming_assistant_text(&evs));
        let (msg, truncated) = clip_wait_response(raw, opts.max_response_chars);
        state.settled = Some(WaitSettledResult {
            agent_id: aid,
            host_id,
            title: Some(ag.title.clone()),
            outcome: "pending",
            status: Some(ag.status.clone()),
            error: None,
            last_assistant_message: msg,
            truncated,
            pending_permissions: perms,
        });
    }
    false
}

pub(super) async fn await_agents_barrier(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    target_mesh_id: Option<&str>,
    target_host: Option<&str>,
    targets: &[WaitTargetSpec],
    opts: &WaitBarrierOptions,
) -> anyhow::Result<Value> {
    let mut seen = HashSet::new();
    let mut states: Vec<WaitTargetState> = Vec::new();
    for spec in targets {
        let aid = spec.agent_id.trim();
        if aid.is_empty() {
            continue;
        }
        if caller_agent_id.is_some_and(|cid| cid == aid) {
            anyhow::bail!("cannot wait on self (`{aid}`)");
        }
        if seen.insert(aid.to_string()) {
            states.push(WaitTargetState {
                spec: WaitTargetSpec {
                    agent_id: aid.to_string(),
                    min_settled_seq: spec.min_settled_seq,
                },
                saw_active: false,
                existed_at_start: false,
                disappeared: false,
                settled: None,
            });
        }
    }
    if states.is_empty() {
        anyhow::bail!("missing required non-empty `agent_ids` or `agent_id` for wait");
    }

    let tracked_ids: HashSet<String> = states.iter().map(|s| s.spec.agent_id.clone()).collect();
    let started_at = Instant::now();
    let deadline = started_at + opts.timeout;
    let mut timed_out = false;
    let mut broken_on_permission = false;

    if let Some(remote_host_id) = target_host {
        let mut remote_rx = rt.connected_hosts.remote_events_tx.subscribe();
        let mut first_eval = true;
        loop {
            let req_id = Uuid::new_v4();
            let snapshot_map: HashMap<String, AgentSummary> = match send_scoped_peer_rpc(
                rt,
                target_mesh_id,
                remote_host_id,
                req_id,
                WireMessage::ListAgents {
                    request_id: req_id,
                    workspace_id: None,
                    include_archived: true,
                    include_background: true,
                    parent_agent_id: None,
                },
                Duration::from_secs(15),
            )
            .await
            {
                Ok(WireMessage::AgentsSnapshot { agents, .. }) => agents
                    .into_iter()
                    .map(|a| (a.agent_id.clone(), a))
                    .collect(),
                _ => HashMap::new(),
            };

            for st in &mut states {
                if st.settled.is_some() {
                    continue;
                }
                let ag_opt = snapshot_map.get(&st.spec.agent_id);
                if evaluate_remote_wait_target(
                    rt,
                    target_mesh_id,
                    remote_host_id,
                    ag_opt,
                    st,
                    opts,
                    deadline,
                    first_eval,
                    false,
                )
                .await
                {
                    broken_on_permission = true;
                }
            }
            first_eval = false;

            let settled_count = states.iter().filter(|s| s.settled.is_some()).count();
            let done = broken_on_permission
                || match opts.wait_mode {
                    WaitMode::All => settled_count == states.len(),
                    WaitMode::Any => settled_count > 0,
                };
            if done {
                break;
            }
            let now = Instant::now();
            if now >= deadline {
                timed_out = true;
                break;
            }
            let wait_for = (deadline - now).min(Duration::from_millis(500));
            match tokio::time::timeout(wait_for, remote_rx.recv()).await {
                Ok(Ok(RemoteHostEvent::AgentUpdated {
                    mesh_id: ev_mesh,
                    host_id,
                    agent,
                })) if target_mesh_id.is_none_or(|m| m == ev_mesh)
                    && host_id == remote_host_id
                    && tracked_ids.contains(&agent.agent_id) =>
                {
                    if let Some(st) = states
                        .iter_mut()
                        .find(|s| s.spec.agent_id == agent.agent_id)
                        && matches!(
                            agent.status,
                            AgentStatus::Running { .. }
                                | AgentStatus::AutonomousWakeup { .. }
                                | AgentStatus::AwaitingPermission { .. }
                        )
                    {
                        st.saw_active = true;
                    }
                }
                Ok(Ok(RemoteHostEvent::HostRemoved {
                    mesh_id: ev_mesh,
                    host_id,
                })) if target_mesh_id.is_none_or(|m| m == ev_mesh) && host_id == remote_host_id => {
                    for st in &mut states {
                        if st.settled.is_none() {
                            st.disappeared = true;
                        }
                    }
                    break;
                }
                Ok(Ok(_)) => {
                    // Drain closely spaced unrelated events briefly before re-polling? No, loop checks
                    // deadline/poll cleanly; unrelated events simply wake or re-wait next iter.
                }
                _ => {}
            }
        }

        if states.iter().any(|s| s.settled.is_none()) {
            let final_req_id = Uuid::new_v4();
            let final_map: HashMap<String, AgentSummary> = match send_scoped_peer_rpc(
                rt,
                target_mesh_id,
                remote_host_id,
                final_req_id,
                WireMessage::ListAgents {
                    request_id: final_req_id,
                    workspace_id: None,
                    include_archived: true,
                    include_background: true,
                    parent_agent_id: None,
                },
                Duration::from_secs(10),
            )
            .await
            {
                Ok(WireMessage::AgentsSnapshot { agents, .. }) => agents
                    .into_iter()
                    .map(|a| (a.agent_id.clone(), a))
                    .collect(),
                _ => HashMap::new(),
            };
            for st in &mut states {
                if st.settled.is_none() {
                    let ag_opt = final_map.get(&st.spec.agent_id);
                    evaluate_remote_wait_target(
                        rt,
                        target_mesh_id,
                        remote_host_id,
                        ag_opt,
                        st,
                        opts,
                        deadline,
                        false,
                        true,
                    )
                    .await;
                    if timed_out
                        && let Some(ref mut res) = st.settled
                        && res.outcome == "pending"
                    {
                        res.outcome = "timed_out";
                    }
                }
            }
        }
    } else {
        let mut rx = rt.orchestrator.broadcast_tx.subscribe();
        for st in &states {
            rt.delivery.flush_recipient(&st.spec.agent_id).await;
        }
        let mut first_eval = true;
        loop {
            for st in &mut states {
                if st.settled.is_some() {
                    continue;
                }
                if evaluate_local_wait_target(
                    rt,
                    caller_agent_id,
                    st,
                    opts,
                    deadline,
                    first_eval,
                    false,
                )
                .await
                {
                    broken_on_permission = true;
                }
            }
            first_eval = false;

            let settled_count = states.iter().filter(|s| s.settled.is_some()).count();
            let done = broken_on_permission
                || match opts.wait_mode {
                    WaitMode::All => settled_count == states.len(),
                    WaitMode::Any => settled_count > 0,
                };
            if done {
                break;
            }
            let now = Instant::now();
            if now >= deadline {
                timed_out = true;
                break;
            }
            let wait_for = (deadline - now).min(Duration::from_millis(200));
            match tokio::time::timeout(wait_for, rx.recv()).await {
                Ok(Ok(DaemonBroadcast::AgentUpdated(ag))) if tracked_ids.contains(&ag.agent_id) => {
                    if let Some(st) = states.iter_mut().find(|s| s.spec.agent_id == ag.agent_id)
                        && matches!(
                            ag.status,
                            AgentStatus::Running { .. }
                                | AgentStatus::AutonomousWakeup { .. }
                                | AgentStatus::AwaitingPermission { .. }
                        )
                    {
                        st.saw_active = true;
                    }
                }
                Ok(Ok(DaemonBroadcast::AgentDeleted(deleted_id)))
                    if tracked_ids.contains(&deleted_id) =>
                {
                    if let Some(st) = states.iter_mut().find(|s| s.spec.agent_id == deleted_id) {
                        st.disappeared = true;
                    }
                }
                _ => {}
            }
        }

        if states.iter().any(|s| s.settled.is_none()) {
            for st in &mut states {
                if st.settled.is_none() {
                    evaluate_local_wait_target(
                        rt,
                        caller_agent_id,
                        st,
                        opts,
                        deadline,
                        false,
                        true,
                    )
                    .await;
                    if timed_out
                        && let Some(ref mut res) = st.settled
                        && res.outcome == "pending"
                    {
                        res.outcome = "timed_out";
                    }
                }
            }
        }
    }

    let mut settled_pairs: Vec<(String, Option<String>)> = Vec::new();
    let mut results_json = Vec::with_capacity(states.len());
    let mut terminal_count = 0usize;
    let mut pending_count = 0usize;
    for st in &states {
        if let Some(ref res) = st.settled {
            if matches!(res.outcome, "pending" | "timed_out") {
                pending_count += 1;
            } else {
                terminal_count += 1;
            }
            if opts.suppress_finish_notifications && res.is_terminal_for_suppression() {
                settled_pairs.push((res.agent_id.clone(), target_host.map(ToOwned::to_owned)));
            }
            results_json.push(res.to_json());
        }
    }

    let suppressed = if opts.suppress_finish_notifications && !settled_pairs.is_empty() {
        if let Some(cid) = caller_agent_id {
            rt.finish_subs.cancel_for_pairs(cid, &settled_pairs).await;
            true
        } else {
            false
        }
    } else {
        false
    };

    let completed = !timed_out
        && !broken_on_permission
        && match opts.wait_mode {
            WaitMode::All => pending_count == 0,
            WaitMode::Any => terminal_count > 0,
        };

    Ok(json!({
        "ok": true,
        "wait_mode": opts.wait_mode.as_str(),
        "completed": completed,
        "timed_out": timed_out,
        "broken_on_permission": broken_on_permission,
        "elapsed_ms": started_at.elapsed().as_millis() as u64,
        "settled_count": terminal_count,
        "pending_count": pending_count,
        "suppressed_finish_notifications": suppressed,
        "results": results_json,
    }))
}

pub(super) fn merge_inline_wait_fields(target: &mut Value, wait_res: Value, update_status: bool) {
    let Some(obj) = target.as_object_mut() else {
        return;
    };
    obj.insert("waited".to_string(), Value::Bool(true));
    if let Some(v) = wait_res.get("timed_out").cloned() {
        obj.insert("timed_out".to_string(), v);
    }
    if let Some(v) = wait_res.get("broken_on_permission").cloned() {
        obj.insert("broken_on_permission".to_string(), v);
    }
    if let Some(first) = wait_res
        .get("results")
        .and_then(Value::as_array)
        .and_then(|arr| arr.first())
    {
        if let Some(v) = first.get("outcome").cloned() {
            obj.insert("outcome".to_string(), v);
        }
        if let Some(v) = first.get("last_assistant_message").cloned() {
            obj.insert("last_assistant_message".to_string(), v);
        }
        if let Some(v) = first.get("pending_permissions").cloned() {
            obj.insert("pending_permissions".to_string(), v);
        }
        if update_status && let Some(status) = first.get("status").filter(|s| !s.is_null()).cloned()
        {
            obj.insert("status".to_string(), status);
        }
    }
    obj.insert("wait_result".to_string(), wait_res);
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn run_inline_wait_with_fallback(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    target_mesh_id: Option<&str>,
    target_host: Option<&str>,
    child_agent_id: &str,
    min_settled_seq: Option<u64>,
    explicit_notify: Option<bool>,
    require_parent_owner: bool,
    args: &Value,
) -> anyhow::Result<(Value, bool)> {
    let opts = WaitBarrierOptions::from_args(args, explicit_notify != Some(true))?;
    let target = WaitTargetSpec {
        agent_id: child_agent_id.to_string(),
        min_settled_seq,
    };
    let barrier = Box::pin(await_agents_barrier(
        rt,
        caller_agent_id,
        target_mesh_id,
        target_host,
        &[target],
        &opts,
    ))
    .await?;
    let registered_fallback = if barrier["timed_out"].as_bool() == Some(true)
        && explicit_notify.is_none()
        && let Some(cid) = caller_agent_id
    {
        rt.finish_subs
            .register(
                cid.to_string(),
                child_agent_id.to_string(),
                target_host.map(ToOwned::to_owned),
                require_parent_owner,
            )
            .await?;
        true
    } else {
        false
    };
    Ok((barrier, registered_fallback))
}
