//! Multi-agent `wait` barrier and inline wait fallback helpers.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::{Duration, Instant};

use orbit_protocol::{
    AgentStatus, AgentSummary, PendingPermissionSummary, TimelineEvent, TimelinePayload,
    WireMessage,
};
use serde_json::{Value, json};
use tokio::sync::oneshot;
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::connected_hosts::RemoteHostEvent;
use crate::finish_subscriptions::liveness::{
    AgentLivenessSnapshot, LivenessPolicy, inspect_agent_liveness, is_progress_timeline_event,
};
use crate::finish_subscriptions::settlement::{
    timeline_has_prompt_after, timeline_ready_for_idle_settlement,
    timeline_ready_for_terminal_settlement,
};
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

pub(super) struct WaitTargetSpec {
    pub(super) agent_id: String,
    pub(super) min_settled_seq: Option<u64>,
    pub(super) delivery_ack: Option<oneshot::Receiver<Result<(), String>>>,
}

const DEFAULT_WAIT_IDLE_TIMEOUT_SECS: u64 = 120;
const MAX_WAIT_CEILING_SECS: u64 = 1800;

#[derive(Debug, Clone)]
pub(super) struct WaitBarrierOptions {
    wait_mode: WaitMode,
    pub(super) timeout: Duration,
    pub(super) idle_timeout: Option<Duration>,
    break_on_permission: bool,
    break_on_error: bool,
    suppress_finish_notifications: bool,
    pub(super) max_response_chars: usize,
}

impl WaitBarrierOptions {
    pub(super) fn from_args(args: &Value, default_suppress: bool) -> anyhow::Result<Self> {
        let explicit_timeout = opt_u64(args, "timeout_seconds")
            .map(|v| Duration::from_secs(v.clamp(1, MAX_WAIT_CEILING_SECS)));
        let explicit_idle = opt_u64(args, "idle_timeout_seconds")
            .map(|v| Duration::from_secs(v.clamp(1, MAX_WAIT_CEILING_SECS)));
        let (timeout, idle_timeout) = match (explicit_timeout, explicit_idle) {
            (Some(t), Some(idle)) => (t, Some(idle.min(t))),
            (Some(t), None) => (t, None),
            (None, Some(idle)) => (Duration::from_secs(MAX_WAIT_CEILING_SECS), Some(idle)),
            (None, None) => (
                Duration::from_secs(MAX_WAIT_CEILING_SECS),
                Some(Duration::from_secs(DEFAULT_WAIT_IDLE_TIMEOUT_SECS)),
            ),
        };
        Ok(Self {
            wait_mode: WaitMode::parse(opt_str(args, "wait_mode").as_deref())?,
            timeout,
            idle_timeout,
            break_on_permission: bool_or(args, "break_on_permission", true),
            break_on_error: bool_or(args, "break_on_error", false),
            suppress_finish_notifications: bool_or(
                args,
                "suppress_finish_notifications",
                default_suppress,
            ),
            max_response_chars: opt_u64(args, "max_response_chars")
                .unwrap_or(4000)
                .clamp(200, 16_000) as usize,
        })
    }
}

#[derive(Debug, Clone, Copy, Default)]
struct EvalBreak {
    permission: bool,
    error: bool,
}

impl EvalBreak {
    fn merge(&mut self, other: Self) {
        self.permission |= other.permission;
        self.error |= other.error;
    }
}

#[derive(Debug, Clone)]
struct WaitSettledResult {
    agent_id: String,
    host_id: String,
    title: Option<String>,
    outcome: &'static str,
    status: Option<AgentStatus>,
    error: Option<String>,
    last_assistant_message: Option<String>,
    truncated: bool,
    pending_permissions: Vec<PendingPermissionSummary>,
    liveness: Option<AgentLivenessSnapshot>,
}

impl WaitSettledResult {
    fn is_terminal_for_suppression(&self) -> bool {
        matches!(
            self.outcome,
            "completed" | "error" | "closed" | "archived" | "not_found" | "deleted"
        )
    }

    fn to_json(&self) -> Value {
        let mut obj = json!({
            "agent_id": self.agent_id, "host_id": self.host_id, "title": self.title,
            "outcome": self.outcome, "status": self.status, "error": self.error,
            "last_assistant_message": self.last_assistant_message, "truncated": self.truncated,
            "pending_permissions": self.pending_permissions,
        });
        if let Some(ref live) = self.liveness
            && let Some(map) = obj.as_object_mut()
        {
            map.insert(
                "last_activity_secs_ago".into(),
                json!(live.last_activity_secs_ago),
            );
            map.insert("is_making_progress".into(), json!(live.is_making_progress));
            map.insert("stall_suspected".into(), json!(live.stall_suspected));
            if let Some(ref tool) = live.active_tool_name {
                map.insert("active_tool_name".into(), json!(tool));
            }
            if let Some(kind) = live.last_event_kind {
                map.insert("last_event_kind".into(), json!(kind));
            }
            if live.repeated_failure_count > 0 {
                map.insert(
                    "repeated_failure_count".into(),
                    json!(live.repeated_failure_count),
                );
                if let Some(ref tool) = live.repeated_failure_tool {
                    map.insert("repeated_failure_tool".into(), json!(tool));
                }
            }
        }
        obj
    }
}

struct WaitTargetState {
    spec: WaitTargetSpec,
    saw_active: bool,
    existed_at_start: bool,
    disappeared: bool,
    delivery_error: Option<String>,
    settled: Option<WaitSettledResult>,
}

impl WaitTargetState {
    fn poll_delivery_ack(&mut self) {
        if let Some(ref mut rx) = self.spec.delivery_ack {
            match rx.try_recv() {
                Ok(Ok(())) => {
                    self.spec.delivery_ack = None;
                }
                Ok(Err(err)) => {
                    self.spec.delivery_ack = None;
                    self.delivery_error = Some(err);
                }
                Err(oneshot::error::TryRecvError::Closed) => {
                    self.spec.delivery_ack = None;
                }
                Err(oneshot::error::TryRecvError::Empty) => {}
            }
        }
    }
}

fn clip_wait_response(raw: Option<String>, max_chars: usize) -> (Option<String>, bool) {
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
        (
            Some(format!(
                "{head}\n[truncated {} chars; use get_agent_activity for full response]",
                total - max_chars
            )),
            true,
        )
    } else {
        (Some(trimmed.to_string()), false)
    }
}

fn latest_non_streaming_assistant_text(events: &[TimelineEvent]) -> Option<String> {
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
    fetch_remote_agents(rt, mesh_id, remote_host_id, true, 15)
        .await?
        .into_iter()
        .find(|a| a.agent_id == agent_id)
        .ok_or_else(|| anyhow::anyhow!("remote agent `{agent_id}` not found"))
}

async fn local_child_has_pending_async_work(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    ag: &AgentSummary,
) -> bool {
    if ag.archived_at.is_some()
        || matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. })
    {
        return false;
    }
    let (aid, status, excluded, self_host, grace) = (
        ag.agent_id.clone(),
        ag.status.clone(),
        caller_agent_id.map(ToOwned::to_owned),
        rt.host_info.host_id.clone(),
        rt.orchestrator.active_deferred_grace_ids(),
    );
    rt.orchestrator
        .with_store(move |s| {
            AgentOrchestrator::agent_has_non_cyclic_pending_async_work_excluding(
                s,
                &aid,
                &status,
                Some(&grace),
                excluded.as_deref(),
                Some(&self_host),
            )
        })
        .await
        .unwrap_or(false)
}

async fn fetch_remote_timeline_tail(
    rt: &Arc<DaemonRuntime>,
    mesh_id: Option<&str>,
    remote_host_id: &str,
    agent_id: &str,
    tail_limit: u32,
) -> anyhow::Result<Vec<TimelineEvent>> {
    let request_id = Uuid::new_v4();
    match send_scoped_peer_rpc(
        rt,
        mesh_id,
        remote_host_id,
        request_id,
        WireMessage::SubscribeTimeline {
            request_id,
            agent_id: agent_id.to_string(),
            since_seq: 0,
            tail_limit: Some(tail_limit),
        },
        Duration::from_secs(15),
    )
    .await?
    {
        WireMessage::TimelineCatchup { events, .. } => Ok(events),
        WireMessage::RpcError { message, .. } => anyhow::bail!("{message}"),
        _ => anyhow::bail!("unexpected remote reply to SubscribeTimeline"),
    }
}

#[derive(Clone, Copy)]
enum WaitBackend<'a> {
    Local {
        rt: &'a Arc<DaemonRuntime>,
        caller_agent_id: Option<&'a str>,
    },
    Remote {
        rt: &'a Arc<DaemonRuntime>,
        mesh_id: Option<&'a str>,
        host_id: &'a str,
    },
}

#[derive(Clone, Copy)]
struct EvalCtx<'a> {
    backend: WaitBackend<'a>,
    opts: &'a WaitBarrierOptions,
    deadline: Instant,
}

impl<'a> WaitBackend<'a> {
    fn host_id(&self) -> String {
        match *self {
            Self::Local { rt, .. } => rt.host_info.host_id.clone(),
            Self::Remote { host_id, .. } => host_id.to_string(),
        }
    }

    async fn list_permissions(&self, aid: &str) -> Option<Vec<PendingPermissionSummary>> {
        match *self {
            Self::Local { rt, .. } => {
                Some(rt.orchestrator.list_pending_permissions(Some(aid)).await)
            }
            Self::Remote {
                rt,
                mesh_id,
                host_id,
            } => {
                let request_id = Uuid::new_v4();
                match send_scoped_peer_rpc(
                    rt,
                    mesh_id,
                    host_id,
                    request_id,
                    WireMessage::ListPendingPermissions {
                        request_id,
                        agent_id: Some(aid.to_string()),
                    },
                    Duration::from_secs(10),
                )
                .await
                {
                    Ok(WireMessage::PendingPermissionsSnapshot { permissions, .. }) => {
                        Some(permissions)
                    }
                    _ => None,
                }
            }
        }
    }

    async fn fetch_permissions_with_retry(
        &self,
        aid: &str,
        req_id: &str,
        deadline: Instant,
    ) -> Option<Vec<PendingPermissionSummary>> {
        for attempt in 0..6u32 {
            if let Self::Local { rt, .. } = *self
                && rt
                    .store
                    .get_resolved_permission_decision(aid, req_id)
                    .ok()
                    .flatten()
                    .is_some()
            {
                return None;
            }
            let Some(perms) = self.list_permissions(aid).await else {
                return Some(Vec::new());
            };
            if perms.iter().any(|p| p.request_id == req_id) {
                return Some(perms);
            }
            if let Self::Local { rt, .. } = *self {
                let still_same_gate = rt.store.get_agent(aid).ok().flatten().is_some_and(|a| {
                    matches!(
                        &a.status,
                        AgentStatus::AwaitingPermission { request_id, .. } if request_id == req_id
                    )
                });
                if !still_same_gate {
                    return None;
                }
            }
            if attempt == 5 {
                if let Self::Remote {
                    rt,
                    mesh_id,
                    host_id,
                } = *self
                    && perms.is_empty()
                {
                    let still_same_gate = fetch_remote_agents(rt, mesh_id, host_id, true, 10)
                        .await
                        .ok()
                        .and_then(|agents| agents.into_iter().find(|a| a.agent_id == aid))
                        .is_some_and(|a| {
                            matches!(
                                &a.status,
                                AgentStatus::AwaitingPermission { request_id, .. } if request_id == req_id
                            )
                        });
                    if !still_same_gate {
                        return None;
                    }
                }
                return Some(perms);
            }
            let now = Instant::now();
            if now >= deadline {
                return if matches!(self, Self::Local { .. }) {
                    Some(perms)
                } else {
                    Some(Vec::new())
                };
            }
            tokio::time::sleep(Duration::from_millis(100).min(deadline - now)).await;
        }
        Some(Vec::new())
    }

    async fn last_assistant_text(&self, aid: &str) -> Option<String> {
        match *self {
            Self::Local { rt, .. } => rt.store.last_assistant_message_text(aid).ok().flatten(),
            Self::Remote {
                rt,
                mesh_id,
                host_id,
            } => fetch_remote_timeline_tail(rt, mesh_id, host_id, aid, 60)
                .await
                .ok()
                .and_then(|evs| latest_non_streaming_assistant_text(&evs)),
        }
    }

    async fn has_delivery_pending(&self, aid: &str) -> bool {
        match *self {
            Self::Local { rt, .. } => rt.delivery.has_pending(aid).await,
            Self::Remote { .. } => false,
        }
    }

    async fn has_pending_async_work(&self, ag: &AgentSummary) -> bool {
        match *self {
            Self::Local {
                rt,
                caller_agent_id,
            } => local_child_has_pending_async_work(rt, caller_agent_id, ag).await,
            Self::Remote { .. } => ag.has_pending_async_work,
        }
    }

    async fn fetch_tail_timeline(&self, aid: &str) -> Vec<TimelineEvent> {
        match *self {
            Self::Local { rt, .. } => rt
                .store
                .fetch_timeline_tail_budgeted(aid, 200, usize::MAX)
                .map(|(e, _)| e)
                .unwrap_or_default(),
            Self::Remote {
                rt,
                mesh_id,
                host_id,
            } => fetch_remote_timeline_tail(rt, mesh_id, host_id, aid, 200)
                .await
                .unwrap_or_default(),
        }
    }

    fn completed_assistant_text(&self, aid: &str, events: &[TimelineEvent]) -> Option<String> {
        match *self {
            Self::Local { rt, .. } => rt
                .store
                .last_assistant_message_text(aid)
                .ok()
                .flatten()
                .or_else(|| latest_non_streaming_assistant_text(events)),
            Self::Remote { .. } => latest_non_streaming_assistant_text(events),
        }
    }

    async fn liveness_policy(&self) -> LivenessPolicy {
        let rt = match *self {
            Self::Local { rt, .. } | Self::Remote { rt, .. } => rt,
        };
        let cfg = rt.orch_config.read().await.clone();
        LivenessPolicy::from_orchestration_config(&cfg)
    }

    fn is_suspended_in_wait(&self, aid: &str) -> bool {
        match *self {
            Self::Local { rt, .. } => rt.orchestrator.subagent_scheduler.is_suspended(aid),
            Self::Remote { .. } => false,
        }
    }
}

async fn evaluate_target(
    ec: EvalCtx<'_>,
    ag_opt: Option<&AgentSummary>,
    state: &mut WaitTargetState,
    is_initial: bool,
    final_snapshot: bool,
) -> EvalBreak {
    let (aid, host_id) = (state.spec.agent_id.clone(), ec.backend.host_id());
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
                liveness: None,
            });
        }
        return EvalBreak {
            permission: false,
            error: ec.opts.break_on_error,
        };
    };
    if is_initial {
        state.existed_at_start = true;
    }

    let make = |outcome: &'static str,
                error: Option<String>,
                raw: Option<String>,
                perms: Vec<PendingPermissionSummary>| {
        let (last_assistant_message, truncated) =
            clip_wait_response(raw, ec.opts.max_response_chars);
        WaitSettledResult {
            agent_id: ag.agent_id.clone(),
            host_id: host_id.clone(),
            title: Some(ag.title.clone()),
            outcome,
            status: Some(ag.status.clone()),
            error,
            last_assistant_message,
            truncated,
            pending_permissions: perms,
            liveness: None,
        }
    };

    state.poll_delivery_ack();
    if let Some(dispatch_err) = state.delivery_error.clone() {
        let raw = ec.backend.last_assistant_text(&aid).await;
        state.settled = Some(make(
            "error",
            Some(format!("Follow-up prompt delivery failed: {dispatch_err}")),
            raw,
            Vec::new(),
        ));
        return EvalBreak {
            permission: false,
            error: ec.opts.break_on_error,
        };
    }

    let delivery_pending = ec.backend.has_delivery_pending(&aid).await;
    if ag.archived_at.is_some() {
        let archived_ready = match state.spec.min_settled_seq {
            None => true,
            Some(_) if delivery_pending => false,
            Some(_) if state.saw_active => true,
            Some(base) => {
                let events = ec.backend.fetch_tail_timeline(&aid).await;
                timeline_has_prompt_after(&events, base)
            }
        };
        if archived_ready {
            let raw = ec.backend.last_assistant_text(&aid).await;
            state.settled = Some(make("archived", None, raw, Vec::new()));
            return EvalBreak::default();
        }
    } else {
        match &ag.status {
            AgentStatus::Initializing => {}
            AgentStatus::Running { .. }
            | AgentStatus::AutonomousWakeup { .. }
            | AgentStatus::Waiting { .. } => {
                if state.spec.min_settled_seq.is_none() || !delivery_pending {
                    state.saw_active = true;
                }
            }
            AgentStatus::AwaitingPermission { request_id, .. } => {
                if state.spec.min_settled_seq.is_none() || !delivery_pending {
                    state.saw_active = true;
                }
                if ec.opts.break_on_permission
                    && let Some(perms) = ec
                        .backend
                        .fetch_permissions_with_retry(&aid, request_id, ec.deadline)
                        .await
                {
                    let raw = ec.backend.last_assistant_text(&aid).await;
                    state.settled = Some(make("awaiting_permission", None, raw, perms));
                    return EvalBreak {
                        permission: true,
                        error: false,
                    };
                }
            }
            AgentStatus::Error { .. } | AgentStatus::Closed => {
                let terminal_ready = if state.spec.min_settled_seq.is_none() {
                    true
                } else if delivery_pending {
                    false
                } else {
                    let events = ec.backend.fetch_tail_timeline(&aid).await;
                    timeline_ready_for_terminal_settlement(
                        &events,
                        state.spec.min_settled_seq,
                        state.saw_active,
                        ag.latest_seq,
                        matches!(ag.status, AgentStatus::Closed),
                    )
                };
                if terminal_ready {
                    let raw = ec.backend.last_assistant_text(&aid).await;
                    let (outcome, error) = if let AgentStatus::Error { message, .. } = &ag.status {
                        ("error", Some(message.clone()))
                    } else {
                        ("closed", None)
                    };
                    state.settled = Some(make(outcome, error, raw, Vec::new()));
                    return EvalBreak {
                        permission: false,
                        error: ec.opts.break_on_error,
                    };
                }
            }
            AgentStatus::Idle => {
                if state.spec.min_settled_seq.is_some() && delivery_pending {
                    // Wait for the queued follow-up prompt to dispatch before settling.
                } else if ec.backend.has_pending_async_work(ag).await {
                    state.saw_active = true;
                } else {
                    let events = ec.backend.fetch_tail_timeline(&aid).await;
                    if timeline_ready_for_idle_settlement(
                        &events,
                        state.spec.min_settled_seq,
                        state.saw_active,
                        true,
                        ag.latest_seq,
                    ) {
                        let raw = ec.backend.completed_assistant_text(&aid, &events);
                        state.settled = Some(make("completed", None, raw, Vec::new()));
                        return EvalBreak::default();
                    }
                }
            }
        }
    }

    if final_snapshot && state.settled.is_none() {
        let perms = ec.backend.list_permissions(&aid).await.unwrap_or_default();
        let events = ec.backend.fetch_tail_timeline(&aid).await;
        let raw = ec.backend.completed_assistant_text(&aid, &events);
        let policy = ec.backend.liveness_policy().await;
        let liveness = inspect_agent_liveness(
            ag,
            &events,
            Utc::now(),
            ec.backend.is_suspended_in_wait(&aid),
            &policy,
        );
        let mut settled = make("pending", None, raw, perms);
        settled.liveness = Some(liveness);
        state.settled = Some(settled);
    }
    EvalBreak::default()
}

async fn run_eval_pass(
    ec: EvalCtx<'_>,
    states: &mut [WaitTargetState],
    is_initial: bool,
    final_snapshot: bool,
    timed_out: bool,
) -> EvalBreak {
    let remote_snap: Option<HashMap<String, AgentSummary>> = match ec.backend {
        WaitBackend::Remote {
            rt,
            mesh_id,
            host_id,
        } => Some(
            fetch_remote_agents(
                rt,
                mesh_id,
                host_id,
                true,
                if final_snapshot { 10 } else { 15 },
            )
            .await
            .unwrap_or_default()
            .into_iter()
            .map(|a| (a.agent_id.clone(), a))
            .collect(),
        ),
        WaitBackend::Local { .. } => None,
    };
    let mut broke = EvalBreak::default();
    for st in states.iter_mut().filter(|s| s.settled.is_none()) {
        let local_ag = match ec.backend {
            WaitBackend::Local { rt, .. } => rt.store.get_agent(&st.spec.agent_id).ok().flatten(),
            WaitBackend::Remote { .. } => None,
        };
        let ag_ref = remote_snap
            .as_ref()
            .map_or(local_ag.as_ref(), |m| m.get(&st.spec.agent_id));
        broke.merge(evaluate_target(ec, ag_ref, st, is_initial, final_snapshot).await);
        if final_snapshot
            && timed_out
            && let Some(ref mut res) = st.settled
            && res.outcome == "pending"
        {
            res.outcome = "still_running";
        }
    }
    broke
}

fn mark_active_status(states: &mut [WaitTargetState], agent_id: &str, status: &AgentStatus) {
    if matches!(
        status,
        AgentStatus::Running { .. }
            | AgentStatus::AutonomousWakeup { .. }
            | AgentStatus::Waiting { .. }
            | AgentStatus::AwaitingPermission { .. }
    ) && let Some(st) = states.iter_mut().find(|s| s.spec.agent_id == agent_id)
    {
        st.saw_active = true;
    }
}

pub(super) async fn await_agents_barrier(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    is_side_read_only: bool,
    target_mesh_id: Option<&str>,
    target_host: Option<&str>,
    targets: Vec<WaitTargetSpec>,
    opts: &WaitBarrierOptions,
) -> anyhow::Result<Value> {
    let (mut seen, mut states) = (HashSet::new(), Vec::new());
    for spec in targets {
        let aid = spec.agent_id.trim();
        if aid.is_empty() {
            continue;
        }
        anyhow::ensure!(
            caller_agent_id != Some(aid),
            "cannot wait on self (`{aid}`)"
        );
        if seen.insert(aid.to_string()) {
            states.push(WaitTargetState {
                spec: WaitTargetSpec {
                    agent_id: aid.to_string(),
                    min_settled_seq: spec.min_settled_seq,
                    delivery_ack: spec.delivery_ack,
                },
                saw_active: false,
                existed_at_start: false,
                disappeared: false,
                delivery_error: None,
                settled: None,
            });
        }
    }
    anyhow::ensure!(
        !states.is_empty(),
        "missing required non-empty `agent_ids` or `agent_id` for wait"
    );

    // Temporarily yield the calling subagent's execution slot while parked in the wait barrier so
    // nested parent->child waits can never deadlock under bounded `max_concurrent_subagents`.
    let _wait_slot_guard =
        caller_agent_id.map(|cid| rt.orchestrator.subagent_scheduler.suspend_for_wait(cid));

    let tracked: HashSet<String> = states.iter().map(|s| s.spec.agent_id.clone()).collect();
    if !is_side_read_only {
        for aid in &tracked {
            rt.finish_subs
                .clear_status_poll(caller_agent_id, aid, target_host)
                .await;
        }
    }
    let started_at = Instant::now();
    let hard_deadline = started_at + opts.timeout;
    let mut last_activity_at = started_at;
    let mut last_seen_seqs: HashMap<String, u64> = HashMap::new();
    let backend = match target_host {
        Some(host_id) => WaitBackend::Remote {
            rt,
            mesh_id: target_mesh_id,
            host_id,
        },
        None => WaitBackend::Local {
            rt,
            caller_agent_id,
        },
    };

    let mut remote_rx = target_host.map(|_| rt.connected_hosts.remote_events_tx.subscribe());
    let mut local_rx = if target_host.is_none() {
        let rx = rt.orchestrator.broadcast_tx.subscribe();
        for st in &states {
            rt.delivery.flush_recipient(&st.spec.agent_id).await;
        }
        Some(rx)
    } else {
        None
    };

    let (mut timed_out, mut broken_on_permission, mut broken_on_error, mut first_eval) =
        (false, false, false, true);
    loop {
        let effective_deadline = match opts.idle_timeout {
            Some(idle) => (last_activity_at + idle).min(hard_deadline),
            None => hard_deadline,
        };
        let ec = EvalCtx {
            backend,
            opts,
            deadline: effective_deadline,
        };
        let pass_break = run_eval_pass(ec, &mut states, first_eval, false, false).await;
        if pass_break.permission {
            broken_on_permission = true;
        }
        if pass_break.error {
            broken_on_error = true;
        }
        first_eval = false;
        let settled = states.iter().filter(|s| s.settled.is_some()).count();
        let done = broken_on_permission
            || broken_on_error
            || match opts.wait_mode {
                WaitMode::All => settled == states.len(),
                WaitMode::Any => settled > 0,
            };
        if done {
            break;
        }
        let now = Instant::now();
        let effective_deadline = match opts.idle_timeout {
            Some(idle) => (last_activity_at + idle).min(hard_deadline),
            None => hard_deadline,
        };
        if now >= effective_deadline {
            timed_out = true;
            break;
        }

        if let (Some(remote_host_id), Some(rx)) = (target_host, remote_rx.as_mut()) {
            match tokio::time::timeout(
                (effective_deadline - now).min(Duration::from_millis(500)),
                rx.recv(),
            )
            .await
            {
                Ok(Ok(RemoteHostEvent::TimelineLive {
                    mesh_id: ev_m,
                    host_id,
                    event,
                })) if target_mesh_id.is_none_or(|m| m == ev_m)
                    && host_id == remote_host_id
                    && tracked.contains(&event.agent_id) =>
                {
                    if is_progress_timeline_event(&event.payload) {
                        last_activity_at = Instant::now();
                    }
                    let entry = last_seen_seqs.entry(event.agent_id).or_insert(0);
                    if event.seq > *entry {
                        *entry = event.seq;
                    }
                }
                Ok(Ok(RemoteHostEvent::AgentUpdated {
                    mesh_id: ev_m,
                    host_id,
                    agent,
                })) if target_mesh_id.is_none_or(|m| m == ev_m)
                    && host_id == remote_host_id
                    && tracked.contains(&agent.agent_id) =>
                {
                    let prev_seq = last_seen_seqs.entry(agent.agent_id.clone()).or_insert(0);
                    if agent.latest_seq > *prev_seq {
                        *prev_seq = agent.latest_seq;
                        last_activity_at = Instant::now();
                    }
                    mark_active_status(&mut states, &agent.agent_id, &agent.status);
                }
                Ok(Ok(RemoteHostEvent::HostRemoved {
                    mesh_id: ev_m,
                    host_id,
                })) if target_mesh_id.is_none_or(|m| m == ev_m) && host_id == remote_host_id => {
                    for st in states.iter_mut().filter(|s| s.settled.is_none()) {
                        st.disappeared = true;
                    }
                    break;
                }
                _ => {}
            }
        } else if let Some(rx) = local_rx.as_mut() {
            match tokio::time::timeout(
                (effective_deadline - now).min(Duration::from_millis(200)),
                rx.recv(),
            )
            .await
            {
                Ok(Ok(DaemonBroadcast::TimelineLive(ev))) if tracked.contains(&ev.agent_id) => {
                    if is_progress_timeline_event(&ev.payload) {
                        last_activity_at = Instant::now();
                    }
                    let prev_seq = last_seen_seqs.entry(ev.agent_id.clone()).or_insert(0);
                    if ev.seq > *prev_seq {
                        *prev_seq = ev.seq;
                    }
                }
                Ok(Ok(DaemonBroadcast::AgentUpdated(ag))) if tracked.contains(&ag.agent_id) => {
                    let prev_seq = last_seen_seqs.entry(ag.agent_id.clone()).or_insert(0);
                    if ag.latest_seq > *prev_seq {
                        *prev_seq = ag.latest_seq;
                        last_activity_at = Instant::now();
                    }
                    mark_active_status(&mut states, &ag.agent_id, &ag.status);
                }
                Ok(Ok(DaemonBroadcast::AgentDeleted(id))) if tracked.contains(&id) => {
                    if let Some(st) = states.iter_mut().find(|s| s.spec.agent_id == id) {
                        st.disappeared = true;
                    }
                }
                _ => {}
            }
        }
    }

    if states.iter().any(|s| s.settled.is_none()) {
        let final_ec = EvalCtx {
            backend,
            opts,
            deadline: Instant::now(),
        };
        run_eval_pass(final_ec, &mut states, false, true, timed_out).await;
    }

    let (mut settled_pairs, mut results_json) = (Vec::new(), Vec::with_capacity(states.len()));
    let (mut terminal_count, mut pending_count) = (0usize, 0usize);
    for res in states.iter().filter_map(|s| s.settled.as_ref()) {
        if matches!(res.outcome, "pending" | "still_running") {
            pending_count += 1;
        } else {
            terminal_count += 1;
        }
        if opts.suppress_finish_notifications && res.is_terminal_for_suppression() {
            settled_pairs.push((res.agent_id.clone(), target_host.map(ToOwned::to_owned)));
        }
        results_json.push(res.to_json());
    }

    let suppressed = if opts.suppress_finish_notifications
        && !settled_pairs.is_empty()
        && let Some(cid) = caller_agent_id
    {
        rt.finish_subs.cancel_for_pairs(cid, &settled_pairs).await;
        true
    } else {
        false
    };
    let completed = !timed_out
        && !broken_on_permission
        && !broken_on_error
        && match opts.wait_mode {
            WaitMode::All => pending_count == 0,
            WaitMode::Any => terminal_count > 0,
        };

    let (mut subscribed_pending, mut unsubscribed_pending) = (Vec::new(), Vec::new());
    if !is_side_read_only && timed_out && pending_count > 0 {
        for entry in &mut results_json {
            let is_pending = entry
                .get("outcome")
                .and_then(Value::as_str)
                .is_some_and(|o| matches!(o, "pending" | "still_running"));
            if !is_pending {
                continue;
            }
            let Some(aid) = entry
                .get("agent_id")
                .and_then(Value::as_str)
                .map(ToOwned::to_owned)
            else {
                continue;
            };
            let has_sub = match caller_agent_id {
                Some(cid) => {
                    rt.finish_subs
                        .has_active_watch(cid, &aid, target_host)
                        .await
                }
                None => false,
            };
            if let Some(obj) = entry.as_object_mut() {
                obj.insert("notify_on_finish".into(), Value::Bool(has_sub));
            }
            if has_sub {
                subscribed_pending.push(aid);
            } else {
                unsubscribed_pending.push(aid);
            }
        }
    }

    let mut res = json!({
        "ok": true, "wait_mode": opts.wait_mode.as_str(), "completed": completed,
        "timed_out": timed_out, "checkpoint_reached": timed_out, "workers_killed": false,
        "broken_on_permission": broken_on_permission,
        "broken_on_error": broken_on_error,
        "elapsed_ms": started_at.elapsed().as_millis() as u64,
        "settled_count": terminal_count, "pending_count": pending_count,
        "suppressed_finish_notifications": suppressed, "results": results_json,
    });
    if !is_side_read_only {
        if broken_on_permission {
            attach_next_step(&mut res, PERMISSION_NEXT_STEP);
        } else if timed_out && pending_count > 0 {
            if unsubscribed_pending.is_empty() && !subscribed_pending.is_empty() {
                attach_next_step(
                    &mut res,
                    "Wait checkpoint reached while subscribed agent(s) are still running (NOT killed). Inspect `is_making_progress` / `last_activity_secs_ago` before intervening. Do NOT poll `orbit_agent(status/activity)` in a loop — end your turn now (call no more tools) and Orbit will automatically wake you when they finish or stall.",
                );
            } else if subscribed_pending.is_empty() {
                let id_refs: Vec<&str> = unsubscribed_pending.iter().map(String::as_str).collect();
                let wait_call = format_wait_call(&id_refs, target_host, target_mesh_id);
                attach_next_step(
                    &mut res,
                    &format!(
                        "Wait checkpoint reached while agent(s) are still running (NOT killed) without an active finish notification subscription. Check `is_making_progress` / `last_activity_secs_ago`, and do NOT poll `orbit_agent(status/activity)` in a loop — call `{wait_call}` once if you still need to wait."
                    ),
                );
            } else {
                let sub_list = subscribed_pending.join(", ");
                let unsub_refs: Vec<&str> =
                    unsubscribed_pending.iter().map(String::as_str).collect();
                let wait_call = format_wait_call(&unsub_refs, target_host, target_mesh_id);
                attach_next_step(
                    &mut res,
                    &format!(
                        "Wait checkpoint reached while workers are still running (NOT killed) with partial finish notification coverage: [{sub_list}] will wake you automatically when finished, but [{}] have no active finish subscription. Do NOT poll status in a loop — call `{wait_call}` once to wait on the uncovered agent(s).",
                        unsubscribed_pending.join(", ")
                    ),
                );
            }
        }
    }
    Ok(res)
}

pub(super) fn merge_inline_wait_fields(target: &mut Value, wait_res: Value, update_status: bool) {
    let Some(obj) = target.as_object_mut() else {
        return;
    };
    obj.insert("waited".into(), Value::Bool(true));
    for key in ["timed_out", "broken_on_permission", "broken_on_error"] {
        if let Some(v) = wait_res.get(key).cloned() {
            obj.insert(key.into(), v);
        }
    }
    if let Some(first) = wait_res
        .get("results")
        .and_then(Value::as_array)
        .and_then(|a| a.first())
    {
        for key in ["outcome", "last_assistant_message", "pending_permissions"] {
            if let Some(v) = first.get(key).cloned() {
                obj.insert(key.into(), v);
            }
        }
        if update_status && let Some(s) = first.get("status").filter(|s| !s.is_null()).cloned() {
            obj.insert("status".into(), s);
        }
    }
    obj.insert("wait_result".into(), wait_res);
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn run_inline_wait_with_fallback(
    rt: &Arc<DaemonRuntime>,
    caller_agent_id: Option<&str>,
    target_mesh_id: Option<&str>,
    target_host: Option<&str>,
    child_agent_id: &str,
    min_settled_seq: Option<u64>,
    delivery_ack: Option<oneshot::Receiver<Result<(), String>>>,
    explicit_notify: Option<bool>,
    require_parent_owner: bool,
    args: &Value,
) -> anyhow::Result<(Value, bool)> {
    let opts = WaitBarrierOptions::from_args(args, explicit_notify != Some(true))?;
    let target = WaitTargetSpec {
        agent_id: child_agent_id.to_string(),
        min_settled_seq,
        delivery_ack,
    };
    let mut barrier = Box::pin(await_agents_barrier(
        rt,
        caller_agent_id,
        false,
        target_mesh_id,
        target_host,
        vec![target],
        &opts,
    ))
    .await?;
    let registered_fallback = if barrier["timed_out"].as_bool() == Some(true)
        && barrier["pending_count"].as_u64().unwrap_or(0) > 0
        && explicit_notify.is_none()
        && let Some(cid) = caller_agent_id
    {
        rt.finish_subs
            .register_with_baseline(
                cid.to_string(),
                child_agent_id.to_string(),
                target_host.map(ToOwned::to_owned),
                require_parent_owner,
                min_settled_seq,
                None,
            )
            .await?;
        if let Some(first) = barrier
            .get_mut("results")
            .and_then(Value::as_array_mut)
            .and_then(|arr| arr.first_mut())
            .and_then(Value::as_object_mut)
        {
            first.insert("notify_on_finish".into(), Value::Bool(true));
        }
        attach_next_step(&mut barrier, INLINE_WAIT_TIMEOUT_ASYNC_NEXT_STEP);
        true
    } else {
        false
    };
    Ok((barrier, registered_fallback))
}
