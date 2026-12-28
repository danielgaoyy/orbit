//! Desktop session, multi-thread `/btw` side-question, full schedule creation, and confirmed
//! prompt-queue removal RPCs on [`OrbitDesktopCore`].

use std::sync::Arc;

use orbit_client_core::app_core::{AskSideQuestionRequest, CreateAgentRequest};
use orbit_client_core::contract::CreateSessionRequest;
use orbit_protocol::{
    ProviderKind, ReasoningEffort, ScheduleTarget, SideQuestionAttachment, SideQuestionQuote,
};

use crate::conversions::{ffi_err, opt_trimmed};
use crate::desktop::OrbitDesktopCore;
use crate::{FfiCreateSessionRequest, FfiOrbitError, SideQuestionListener};

/// Permissive JSON request for [`OrbitDesktopCore::ask_side_question_json`].
///
/// Matches [`AskSideQuestionRequest`] 1:1 while also accepting explicit JSON `null` values for
/// defaulted fields (`context_summary`, `attachments`, `quotes`, `force_fresh_fork`).
#[derive(Debug, Clone, serde::Deserialize)]
struct DesktopAskSideQuestionRequest {
    host_id: String,
    #[serde(default)]
    agent_id: Option<String>,
    cwd: String,
    provider: ProviderKind,
    #[serde(default)]
    acp_agent_id: Option<String>,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    effort: Option<ReasoningEffort>,
    #[serde(default)]
    fast_mode: Option<bool>,
    question: String,
    #[serde(default)]
    context_summary: Option<String>,
    #[serde(default)]
    attachments: Option<Vec<SideQuestionAttachment>>,
    #[serde(default)]
    quotes: Option<Vec<SideQuestionQuote>>,
    #[serde(default)]
    force_fresh_fork: Option<bool>,
    #[serde(default)]
    entry_id: Option<String>,
    #[serde(default)]
    thread_key: Option<String>,
}

/// Full schedule-creation JSON payload for [`OrbitDesktopCore::create_schedule_json`].
///
/// Supports both `ScheduleTarget::NewAgent` (including `profile_id`, `base_ref`, `background`,
/// `mode_exact`, etc.) and `ScheduleTarget::ExistingAgent`.
#[derive(Debug, Clone, serde::Deserialize)]
pub(crate) struct DesktopCreateScheduleRequest {
    pub(crate) host_id: String,
    pub(crate) name: String,
    pub(crate) cron_expr: String,
    #[serde(default)]
    pub(crate) timezone: Option<String>,
    pub(crate) prompt: String,
    pub(crate) target: ScheduleTarget,
    #[serde(default)]
    pub(crate) max_runs: Option<u32>,
}

pub(crate) fn parse_desktop_ask_side_question_request(
    req_json: &str,
) -> Result<AskSideQuestionRequest, FfiOrbitError> {
    let raw: DesktopAskSideQuestionRequest = ffi_from_json!(
        req_json,
        DesktopAskSideQuestionRequest,
        "AskSideQuestionRequest"
    )?;
    let host_id = raw.host_id.trim().to_string();
    if host_id.is_empty() {
        return Err(ffi_err("host_id is required"));
    }
    Ok(AskSideQuestionRequest {
        host_id,
        agent_id: opt_trimmed(raw.agent_id),
        cwd: raw.cwd,
        provider: raw.provider,
        acp_agent_id: opt_trimmed(raw.acp_agent_id),
        model: opt_trimmed(raw.model),
        effort: raw.effort,
        fast_mode: raw.fast_mode,
        question: raw.question,
        context_summary: raw.context_summary.unwrap_or_default(),
        attachments: raw.attachments.unwrap_or_default(),
        quotes: raw.quotes.unwrap_or_default(),
        force_fresh_fork: raw.force_fresh_fork.unwrap_or(false),
        entry_id: opt_trimmed(raw.entry_id),
        thread_key: opt_trimmed(raw.thread_key),
    })
}

pub(crate) fn parse_desktop_create_schedule_request(
    req_json: &str,
) -> Result<DesktopCreateScheduleRequest, FfiOrbitError> {
    let mut req: DesktopCreateScheduleRequest = ffi_from_json!(
        req_json,
        DesktopCreateScheduleRequest,
        "CreateScheduleRequest"
    )?;
    req.host_id = req.host_id.trim().to_string();
    if req.host_id.is_empty() {
        return Err(ffi_err("host_id is required"));
    }
    if let ScheduleTarget::ExistingAgent { ref mut agent_id } = req.target {
        *agent_id = agent_id.trim().to_string();
        if agent_id.is_empty() {
            return Err(ffi_err(
                "target.agent_id is required for existing_agent schedule",
            ));
        }
    }
    req.timezone = opt_trimmed(req.timezone);
    Ok(req)
}

#[uniffi::export]
impl OrbitDesktopCore {
    /// Create a new session using full [`FfiCreateSessionRequest`] parameters plus an optional
    /// host-side Agent Profile ID (`profile_id`), leaving [`crate::OrbitMobileCore::create_session`]
    /// untouched for iOS/Android compatibility.
    pub fn create_session_with_profile(
        &self,
        req: FfiCreateSessionRequest,
        profile_id: Option<String>,
    ) -> String {
        let core_req: CreateSessionRequest = req.into();
        let clean_profile_id = opt_trimmed(profile_id);
        self.inner.create_agent_with_profile(
            CreateAgentRequest {
                host_id: &core_req.host_id,
                cwd: &core_req.cwd,
                extra_dirs: core_req.extra_dirs,
                provider: core_req.provider,
                acp_agent_id: core_req.acp_agent_id,
                model: core_req.model,
                effort: core_req.effort,
                fast_mode: core_req.fast_mode,
                mode: core_req.mode,
                initial_prompt: &core_req.initial_prompt,
                initial_display_prompt: core_req.initial_display_prompt,
                initial_badges: core_req.initial_badges,
                worktree_branch: core_req.worktree_branch.as_deref(),
                workspace_id: core_req.workspace_id.as_deref(),
                handle: core_req.handle,
                auto_cluster: core_req.auto_cluster,
                account_slot_id: core_req.account_slot_id,
                command_invocation: core_req.command_invocation,
            },
            clean_profile_id,
        )
    }

    /// Ask a `/btw` side question via full JSON [`AskSideQuestionRequest`] (supporting
    /// `thread_key`, `attachments`, and `quotes`). When `context_summary` is empty and `agent_id`
    /// is provided, builds the default parent-session summary automatically.
    pub fn ask_side_question_json(
        &self,
        req_json: String,
        listener: Arc<dyn SideQuestionListener>,
    ) -> Result<String, FfiOrbitError> {
        let mut req = parse_desktop_ask_side_question_request(&req_json)?;
        if req.context_summary.trim().is_empty() {
            req.context_summary = req
                .agent_id
                .as_deref()
                .map(|ag_id| {
                    self.inner
                        .build_side_question_context(&req.host_id, ag_id, Some(3000))
                })
                .unwrap_or_default();
        }
        self.inner
            .ask_side_question_with_callback(req, move |ev| {
                listener.on_side_question_event(ev.into())
            })
            .map_err(ffi_err)
    }

    /// Load a daemon-persisted `/btw` side thread for a specific optional `thread_key`.
    pub fn get_side_question_thread_for_key_json(
        &self,
        host_id: String,
        agent_id: Option<String>,
        cwd: String,
        thread_key: Option<String>,
    ) -> Result<Option<String>, FfiOrbitError> {
        let host = host_id.trim();
        if host.is_empty() {
            return Err(ffi_err("host_id is required"));
        }
        self.inner
            .run_mobile_rpc(self.inner.get_side_question_thread_on_host(
                host,
                agent_id,
                cwd,
                opt_trimmed(thread_key),
            ))
            .map_err(ffi_err)?
            .map(|thread| ffi_to_json!(thread))
            .transpose()
    }

    /// Reset a warm `/btw` side thread for a specific optional `thread_key` (and optionally clear
    /// its persisted history).
    pub fn reset_side_question_thread_for_key(
        &self,
        host_id: String,
        agent_id: Option<String>,
        cwd: String,
        thread_key: Option<String>,
        clear_history: bool,
    ) -> Result<(), FfiOrbitError> {
        let host = host_id.trim();
        if host.is_empty() {
            return Err(ffi_err("host_id is required"));
        }
        self.rpc_ok(self.inner.reset_side_question_thread_on_host(
            host,
            agent_id,
            cwd,
            opt_trimmed(thread_key),
            clear_history,
        ))
    }

    /// Create a Cron Schedule from JSON supporting the full [`ScheduleTarget`] enum (`new_agent`
    /// with `profile_id`/`base_ref`/`background` AND `existing_agent`).
    pub fn create_schedule_json(&self, req_json: String) -> Result<(), FfiOrbitError> {
        let req = parse_desktop_create_schedule_request(&req_json)?;
        self.inner.create_schedule(
            &req.host_id,
            req.name,
            req.cron_expr,
            req.timezone,
            req.prompt,
            req.target,
            req.max_runs,
        );
        Ok(())
    }

    /// Remove a queued prompt and await daemon confirmation (rolling back the optimistic removal
    /// if the daemon rejects or disconnects).
    pub fn remove_queued_prompt_confirmed(
        &self,
        host_id: String,
        agent_id: String,
        queue_id: String,
    ) -> Result<(), FfiOrbitError> {
        let host = host_id.trim();
        let agent = agent_id.trim();
        let qid = queue_id.trim();
        if host.is_empty() || agent.is_empty() || qid.is_empty() {
            return Err(ffi_err("host_id, agent_id, and queue_id are required"));
        }
        self.rpc_ok(self.inner.remove_queued_prompt_async(host, agent, qid))
    }
}
