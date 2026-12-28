#[uniffi::export]
pub fn detect_diagram_kind(language: String, source: String) -> Option<FfiDiagramKind> {
    core_detect_diagram_kind(&language, &source).map(Into::into)
}

// --- Pure-Rust Catalog & Formatting Helpers Exported to Swift & Kotlin ---

#[uniffi::export]
pub fn fallback_provider_catalog(provider: FfiProviderKind) -> FfiProviderModelCatalog {
    core_fallback_provider_catalog(provider.into()).into()
}

#[uniffi::export]
pub fn fallback_provider_catalogs() -> Vec<FfiProviderModelCatalog> {
    ProviderKind::all()
        .iter()
        .copied()
        .map(|p| core_fallback_provider_catalog(p).into())
        .collect()
}

#[uniffi::export]
pub fn format_effort_label(effort: FfiReasoningEffort) -> String {
    core_format_effort_label(effort.into()).to_string()
}

#[uniffi::export]
pub fn default_effort_description(effort: FfiReasoningEffort) -> String {
    core_default_effort_description(effort.into()).to_string()
}

#[uniffi::export]
pub fn format_catalog_model_label(
    catalog: FfiProviderModelCatalog,
    raw_model_id: Option<String>,
) -> String {
    let core_cat: ProviderModelCatalog = catalog.into();
    core_format_catalog_model_label(&core_cat, raw_model_id.as_deref())
}

#[uniffi::export]
pub fn resolve_supported_effort_for_model(
    spec: Option<FfiProviderModelSpec>,
    desired: Option<FfiReasoningEffort>,
    catalog_default: Option<FfiReasoningEffort>,
) -> Option<FfiReasoningEffort> {
    let core_spec: Option<ProviderModelSpec> = spec.map(Into::into);
    core_resolve_supported_effort_for_model(
        core_spec.as_ref(),
        desired.map(Into::into),
        catalog_default.map(Into::into),
    )
    .map(Into::into)
}

#[uniffi::export]
pub fn parse_markdown_preview(markdown: String, streaming: bool) -> Vec<FfiRichBlock> {
    core_parse_markdown_blocks(&markdown, streaming)
        .into_iter()
        .map(Into::into)
        .collect()
}

#[uniffi::export]
pub fn suggest_verify_command_from_workspace_files(files: Vec<String>) -> Option<String> {
    orbit_client_core::composer::suggest_verify_command_from_workspace_files(&files)
}

fn map_shell_risk_level(level: orbit_client_core::safety::ShellRiskLevel) -> FfiShellRiskLevel {
    match level {
        orbit_client_core::safety::ShellRiskLevel::Low => FfiShellRiskLevel::Low,
        orbit_client_core::safety::ShellRiskLevel::Medium => FfiShellRiskLevel::Medium,
        orbit_client_core::safety::ShellRiskLevel::High => FfiShellRiskLevel::High,
        orbit_client_core::safety::ShellRiskLevel::Critical => FfiShellRiskLevel::Critical,
    }
}

fn map_notification_actions_mode(
    mode: orbit_client_core::safety::NotificationActionsMode,
) -> FfiNotificationActionsMode {
    match mode {
        orbit_client_core::safety::NotificationActionsMode::ApproveDenyOpen => {
            FfiNotificationActionsMode::ApproveDenyOpen
        }
        orbit_client_core::safety::NotificationActionsMode::OpenToReviewOnly => {
            FfiNotificationActionsMode::OpenToReviewOnly
        }
    }
}

#[uniffi::export]
pub fn assess_shell_command_risk(command: String) -> FfiShellRiskLevel {
    map_shell_risk_level(orbit_client_core::safety::assess_shell_command_risk(&command))
}

#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub fn assess_permission_safety(
    request_id: String,
    title: String,
    command_or_path: String,
    tool_name: Option<String>,
    arguments_json: Option<String>,
    allowed_decisions: Vec<String>,
    is_shell_tool: bool,
    is_plan_approval: bool,
    explicit_human_only: bool,
    guardian_assessment: Option<FfiGuardianAssessment>,
) -> FfiPermissionSafetyVerdict {
    let core_guardian = guardian_assessment.map(|g| orbit_protocol::GuardianAssessment {
        risk_level: match g.risk_level {
            FfiGuardianRiskLevel::Low => orbit_protocol::GuardianRiskLevel::Low,
            FfiGuardianRiskLevel::Medium => orbit_protocol::GuardianRiskLevel::Medium,
            FfiGuardianRiskLevel::High => orbit_protocol::GuardianRiskLevel::High,
            FfiGuardianRiskLevel::Critical => orbit_protocol::GuardianRiskLevel::Critical,
        },
        decision: match g.decision {
            FfiGuardianDecision::AutoAllow => orbit_protocol::GuardianDecision::AutoAllow,
            FfiGuardianDecision::RequireHuman => orbit_protocol::GuardianDecision::RequireHuman,
            FfiGuardianDecision::AutoDeny => orbit_protocol::GuardianDecision::AutoDeny,
        },
        confidence: g.confidence,
        classifier_tier: g.classifier_tier,
        reason: g.reason,
        signals: g.signals,
        latency_ms: g.latency_ms,
    });
    let verdict = orbit_client_core::safety::assess_permission_safety(
        &orbit_client_core::safety::PermissionSafetyInput {
            request_id,
            title,
            command_or_path,
            tool_name,
            arguments_json,
            allowed_decisions,
            is_shell_tool,
            is_plan_approval,
            explicit_human_only,
            guardian_assessment: core_guardian,
        },
    );
    FfiPermissionSafetyVerdict {
        risk_level: map_shell_risk_level(verdict.risk_level),
        is_plan_approval: verdict.is_plan_approval,
        human_only: verdict.human_only,
        batch_eligible: verdict.batch_eligible,
        allow_always_safe: verdict.allow_always_safe,
        notification_actions_mode: map_notification_actions_mode(verdict.notification_actions_mode),
    }
}

#[uniffi::export]
pub fn is_potentially_destructive_shell_snippet(command: String) -> bool {
    orbit_client_core::safety::is_potentially_destructive_shell_snippet(&command)
}

#[uniffi::export]
pub fn resolve_notification_actions_mode(
    permission_request_id: Option<String>,
    is_plan_approval: bool,
    human_only: bool,
    risk_level: Option<String>,
) -> FfiNotificationActionsMode {
    map_notification_actions_mode(orbit_client_core::safety::resolve_notification_actions_mode(
        permission_request_id.as_deref(),
        is_plan_approval,
        human_only,
        risk_level.as_deref(),
    ))
}

#[uniffi::export]
pub fn parse_notification_action_token(raw: String) -> FfiParsedNotificationAction {
    match orbit_client_core::safety::parse_notification_action_token(&raw) {
        orbit_client_core::safety::ParsedNotificationAction::Approve => {
            FfiParsedNotificationAction::Approve
        }
        orbit_client_core::safety::ParsedNotificationAction::Deny => {
            FfiParsedNotificationAction::Deny
        }
        orbit_client_core::safety::ParsedNotificationAction::Open => {
            FfiParsedNotificationAction::Open
        }
        orbit_client_core::safety::ParsedNotificationAction::Dismissed => {
            FfiParsedNotificationAction::Dismissed
        }
    }
}

#[uniffi::export]
pub fn sanitize_notification_text(raw: String, max_chars: u32) -> String {
    orbit_client_core::safety::sanitize_notification_text(&raw, max_chars as usize)
}

#[uniffi::export]
pub fn is_hour_in_quiet_window(hour: i32, start_hour: i32, end_hour: i32) -> bool {
    orbit_client_core::safety::is_hour_in_quiet_window(hour, start_hour, end_hour)
}

#[uniffi::export]
pub fn extract_plan_approval_from_text_or_json(
    tool_name: String,
    arguments_json: Option<String>,
    fallback_text: Option<String>,
) -> Option<FfiPlanApprovalPayload> {
    orbit_client_core::safety::extract_plan_approval_from_text_or_json(
        &tool_name,
        arguments_json.as_deref(),
        fallback_text.as_deref(),
    )
    .map(Into::into)
}

#[uniffi::export]
pub fn extract_goal_criteria_from_plan_markdown(markdown: String, max_items: u32) -> Vec<String> {
    orbit_client_core::composer::extract_goal_criteria_from_plan_markdown(
        &markdown,
        max_items as usize,
    )
}

#[uniffi::export]
pub fn format_loop_cadence(cron_expr: String) -> String {
    orbit_client_core::composer::format_loop_cadence(&cron_expr)
}

#[uniffi::export]
pub fn parse_quota_window_label(provider: String, raw_label: String) -> FfiParsedQuotaWindowLabel {
    let parsed = orbit_client_core::accounts_projection::parse_quota_window_label(
        &provider, &raw_label,
    );
    FfiParsedQuotaWindowLabel {
        raw_label: parsed.raw_label,
        group: parsed.group,
        group_rank: parsed.group_rank,
        kind: parsed.kind.as_str().to_string(),
        fallback_label: parsed.fallback_label,
    }
}

#[uniffi::export]
pub fn resolve_quota_error_key(raw_error: Option<String>) -> String {
    orbit_client_core::accounts_projection::resolve_quota_error_key(raw_error.as_deref())
        .to_string()
}

#[uniffi::export]
pub fn parse_hermes_slot_id(slot_id: String) -> Option<FfiParsedHermesSlot> {
    orbit_client_core::accounts_projection::parse_hermes_slot_id(&slot_id).map(|p| {
        FfiParsedHermesSlot {
            pool: p.pool,
            credential_id: p.credential_id,
        }
    })
}

#[uniffi::export]
pub fn summarize_stage_activity_wave(
    input: FfiStageActivityWaveInput,
) -> Option<FfiStageActivityWave> {
    let core_in: orbit_client_core::stage::StageActivityWaveInput = input.into();
    orbit_client_core::stage::summarize_stage_activity_wave(&core_in).map(Into::into)
}

#[uniffi::export]
pub fn disambiguate_file_paths(paths: Vec<String>) -> Vec<String> {
    orbit_client_core::stage::disambiguate_file_paths(&paths)
}

#[uniffi::export]
pub fn canonical_side_question_scope_key(
    host_id: String,
    agent_id: Option<String>,
    cwd: Option<String>,
    thread_key: Option<String>,
) -> String {
    orbit_client_core::side_question::canonical_side_question_scope_key(
        &host_id,
        agent_id.as_deref(),
        cwd.as_deref(),
        thread_key.as_deref(),
    )
}

#[uniffi::export]
pub fn collect_overview_side_question_entries(
    threads: Vec<FfiOverviewSideQuestionThreadInput>,
) -> FfiOverviewSideQuestionSummary {
    let core_threads: Vec<orbit_client_core::side_question::OverviewSideQuestionThreadInput> =
        threads
            .into_iter()
            .map(|t| {
                orbit_client_core::side_question::OverviewSideQuestionThreadInput {
                    storage_key: t.storage_key,
                    thread_key: t.thread_key,
                    is_streaming: t.is_streaming,
                    entries: t
                        .entries
                        .into_iter()
                        .map(|e| {
                            orbit_client_core::side_question::OverviewSideQuestionItemInput {
                                id: e.id,
                                question: e.question,
                                is_streaming: e.is_streaming,
                            }
                        })
                        .collect(),
                }
            })
            .collect();
    let summary =
        orbit_client_core::side_question::collect_overview_side_question_entries(&core_threads);
    FfiOverviewSideQuestionSummary {
        entries: summary
            .entries
            .into_iter()
            .map(|e| FfiOverviewSideQuestionEntry {
                id: e.id,
                storage_key: e.storage_key,
                thread_key: e.thread_key,
                thread_label: e.thread_label,
                text: e.text,
                is_streaming: e.is_streaming,
            })
            .collect(),
        any_streaming: summary.any_streaming,
    }
}

#[uniffi::export]
pub fn classify_external_link(raw_url: String) -> FfiExternalLinkClassification {
    match orbit_client_core::links::classify_external_link(&raw_url) {
        orbit_client_core::links::ExternalLinkClassification::Unsupported => {
            FfiExternalLinkClassification::Unsupported
        }
        orbit_client_core::links::ExternalLinkClassification::PublicWeb => {
            FfiExternalLinkClassification::PublicWeb
        }
        orbit_client_core::links::ExternalLinkClassification::LocalOrPrivateWeb => {
            FfiExternalLinkClassification::LocalOrPrivateWeb
        }
        orbit_client_core::links::ExternalLinkClassification::NonWebScheme => {
            FfiExternalLinkClassification::NonWebScheme
        }
    }
}

#[uniffi::export]
pub fn is_valid_https_reference_url(raw_url: String) -> bool {
    orbit_client_core::links::is_valid_https_reference_url(&raw_url)
}

#[uniffi::export]
pub fn parse_orbit_link_target(raw_href: String) -> Option<FfiOrbitLinkTarget> {
    orbit_client_core::links::parse_orbit_link_target(&raw_href).map(|t| match t {
        orbit_client_core::links::OrbitLinkTargetView::Anchor { fragment } => {
            FfiOrbitLinkTarget::Anchor { fragment }
        }
        orbit_client_core::links::OrbitLinkTargetView::External { url } => {
            FfiOrbitLinkTarget::External { url }
        }
        orbit_client_core::links::OrbitLinkTargetView::Browser { url } => {
            FfiOrbitLinkTarget::Browser { url }
        }
        orbit_client_core::links::OrbitLinkTargetView::File {
            raw_path,
            start_line,
            end_line,
            column,
        } => FfiOrbitLinkTarget::File {
            raw_path,
            start_line,
            end_line,
            column,
        },
    })
}

#[uniffi::export]
pub fn extract_inline_artifact_directives(markdown: String) -> Vec<FfiInlineArtifactDirective> {
    orbit_client_core::links::extract_inline_artifact_directives(&markdown)
        .into_iter()
        .map(|d| FfiInlineArtifactDirective {
            id: d.id,
            title: d.title,
            resource_uri: d.resource_uri,
            index: d.index,
        })
        .collect()
}

#[uniffi::export]
pub fn resolve_composer_prompt_dispatch(
    input: FfiComposerPromptDispatchInput,
) -> FfiComposerPromptDispatchAction {
    let core_in = orbit_client_core::composer::ComposerPromptDispatchInput {
        has_active_agent: input.has_active_agent,
        is_foreground_running: input.is_foreground_running,
        is_awaiting_permission: input.is_awaiting_permission,
        has_pending_permissions: input.has_pending_permissions,
        has_pending_questions: input.has_pending_questions,
        supports_server_queue: input.supports_server_queue,
        wants_steer: input.wants_steer,
        is_voice: input.is_voice,
    };
    match orbit_client_core::composer::resolve_composer_prompt_dispatch(&core_in) {
        orbit_client_core::composer::ComposerPromptDispatchAction::SendIdle => {
            FfiComposerPromptDispatchAction::SendIdle
        }
        orbit_client_core::composer::ComposerPromptDispatchAction::Steer => {
            FfiComposerPromptDispatchAction::Steer
        }
        orbit_client_core::composer::ComposerPromptDispatchAction::EnqueueServer => {
            FfiComposerPromptDispatchAction::EnqueueServer
        }
        orbit_client_core::composer::ComposerPromptDispatchAction::EnqueueLocal => {
            FfiComposerPromptDispatchAction::EnqueueLocal
        }
    }
}

#[uniffi::export]
pub fn sanitize_composer_draft_utf8(
    raw_text: String,
    max_bytes: Option<u32>,
) -> FfiSanitizedComposerDraft {
    let res = orbit_client_core::composer::sanitize_composer_draft_utf8(
        &raw_text,
        max_bytes.map(|n| n as usize),
    );
    FfiSanitizedComposerDraft {
        text: res.text,
        original_bytes: res.original_bytes,
        sanitized_bytes: res.sanitized_bytes,
        truncated: res.truncated,
    }
}

#[uniffi::export]
pub fn estimate_context_window_label(
    provider: FfiProviderKind,
    model_id: Option<String>,
) -> Option<String> {
    let core_provider: orbit_protocol::ProviderKind = provider.into();
    orbit_client_core::catalog::estimate_context_window_label(core_provider, model_id.as_deref())
        .map(ToString::to_string)
}
