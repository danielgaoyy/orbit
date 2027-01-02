//! Agent session, stage delta, timeline, prompt/queue, permission, rewind, search, draft, and side-question commands.

use std::collections::HashMap;
use std::path::PathBuf;

use orbit_client_core::app_core::{
    AgentTimelineView, AskSideQuestionRequest, ClientThreadPref, CreateAgentRequest,
    PromoteSideQuestionRequest, RewindAgentResultView, SideQuestionStreamEvent,
    SideQuestionThreadView, WarmSideSessionRequest, WarmSideSessionResultView,
};
use orbit_client_core::catalog::ResolvedModelSelectionView;
use orbit_client_core::composer::{
    ClientPlatform, CommandCatalogQuery, ComposePromptRequest, ComposedPromptView,
    ComposerPromptDispatchAction, ComposerPromptDispatchInput, MentionCandidateView,
    ResolveSlashInputRequest, ResolvedSlashPlanView, SanitizedComposerDraftView,
    SlashCommandDescriptorView, SlashCommandView, suggest_verify_command_from_workspace_files,
};
use orbit_client_core::contract::{
    AgentStagePrependRequest, ConversationSearchHit, ForkAgentRequest, ForkAgentResultView,
    MentionRankRequest, ModelSelectionRequest, RewindPreviewView, SearchMessagesRequest,
    SearchMessagesResponse,
};
use orbit_client_core::desktop_ops::{list_local_workspace_files, resolve_user_home};
use orbit_client_core::export::{
    ExportOptions, ExportedTranscript, ExtractedCodeBlock, write_file_atomically,
};
use orbit_client_core::links::{
    ExternalLinkClassification, InlineArtifactDirectiveView, OrbitLinkTargetView,
};
use orbit_client_core::math::{MathDisplay, MathUnicodeFallback};
use orbit_client_core::render::{DiffFileView, parse_markdown_blocks};
use orbit_client_core::side_question::{
    OverviewSideQuestionSummaryView, OverviewSideQuestionThreadInput,
};
use orbit_client_core::stage::{
    AgentStageDeltaView, AgentStagePrependDeltaView, StageActivityWaveInput, StageActivityWaveView,
    StageTurnView,
};
use orbit_client_core::workbench::{
    CronValidationView, DiffHunkInput, GitBranchValidationView, IndexedDiffHunkView,
    ParsedHunkHeaderView, ParsedWorkspaceBoardView,
};
use orbit_protocol::{
    ActiveTurnBehavior, ComposerDraftConfig, ComposerDraftState, ContextOccupancyBreakdown,
    ForkTarget, PlanApprovalAction, PromptBadge, ProviderKind, ProviderModelCatalog,
    ReasoningEffort, ResolvePermissionsBatchResult, SessionMode, SessionTelemetrySnapshot,
    SideQuestionAttachment, SideQuestionQuote, SlashCommandInvocation,
};
use orbit_providers::{SideQuestionSpec, run_side_question};
use tauri::{State, ipc::Channel};

use crate::commands::{core_async, core_blocking, core_blocking_try, core_passthrough};
use crate::{DesktopAppState, next_unique_local_tag};

core_blocking! {
    search_messages(query: String, limit: Option<u32>) -> Vec<ConversationSearchHit>
        => |c| c.search_messages(&query, limit.unwrap_or(20));
    get_agent_stage_delta(
        host_id: String,
        agent_id: String,
        since_revision: u64,
        since_aux_revision: Option<u64>,
        tail_turn_limit: Option<usize>,
        known_tail_turn_key: Option<String>,
        known_tail_live_segment_count: Option<u32>,
        known_tail_display_segment_count: Option<u32>
    ) -> AgentStageDeltaView => |c| c.agent_stage_delta_for_desktop_with_tail_hint(
        &host_id,
        &agent_id,
        since_revision,
        since_aux_revision,
        tail_turn_limit,
        known_tail_turn_key.as_deref(),
        known_tail_live_segment_count,
        known_tail_display_segment_count,
    );
    get_agent_stage_turns_slice(
        host_id: String,
        agent_id: String,
        start_turn_index: usize,
        count: usize
    ) -> Vec<StageTurnView> => |c| c.agent_stage_turns_slice_for_desktop(&host_id, &agent_id, start_turn_index, count);
    get_agent_stage_prepend_delta(
        req: AgentStagePrependRequest
    ) -> AgentStagePrependDeltaView => |c| c.agent_stage_prepend_delta_for_desktop(&req);
    load_older_agent_timeline(host_id: String, agent_id: String, limit_events: Option<u32>) -> bool
        => |c| c.load_older_agent_timeline(&host_id, &agent_id, limit_events.unwrap_or(300));
    get_agent_timeline(host_id: String, agent_id: String) -> AgentTimelineView
        => |c| c.agent_timeline(&host_id, &agent_id);
    open_agent_timeline(host_id: String, agent_id: String) -> ()
        => |c| c.open_agent_timeline(&host_id, &agent_id);
    get_fallback_provider_catalogs() -> Vec<ProviderModelCatalog>
        => |c| c.fallback_provider_catalogs();
    resolve_model_selection(req: ModelSelectionRequest) -> ResolvedModelSelectionView
        => |c| c.resolve_model_selection(&req);
    get_slash_commands(platform: Option<ClientPlatform>, query: Option<String>) -> Vec<SlashCommandView>
        => |c| c.slash_commands(platform.unwrap_or(ClientPlatform::Desktop), query.as_deref());
    query_slash_commands(req: CommandCatalogQuery) -> Vec<SlashCommandDescriptorView>
        => |c| c.query_slash_commands(req);
    resolve_slash_input(req: ResolveSlashInputRequest) -> ResolvedSlashPlanView
        => |c| c.resolve_slash_input(req);
    suggest_workspace_verify_command(host_id: String, cwd: String) -> Option<String> => |c| {
        if let Some(cmd) = c.suggest_workspace_verify_command(&host_id, &cwd) {
            return Some(cmd);
        }
        if c.workspace_files(&host_id, &cwd).is_empty() && c.is_local_host(&host_id) {
            let files = list_local_workspace_files(&cwd, 10_000).unwrap_or_default();
            return suggest_verify_command_from_workspace_files(&files);
        }
        None
    };
    compose_prompt(req: ComposePromptRequest) -> ComposedPromptView
        => |c| c.compose_prompt_for_host(&req);
    rank_mention_candidates(req: MentionRankRequest) -> Vec<MentionCandidateView>
        => |c| c.rank_mention_candidates(&req);
    build_side_question_context(host_id: String, agent_id: String, max_chars: Option<usize>) -> String
        => |c| c.build_side_question_context(&host_id, &agent_id, max_chars);
    summarize_stage_activity_wave(req: StageActivityWaveInput) -> Option<StageActivityWaveView>
        => |_c| orbit_client_core::stage::summarize_stage_activity_wave(&req);
    disambiguate_file_paths(paths: Vec<String>) -> Vec<String>
        => |_c| orbit_client_core::stage::disambiguate_file_paths(&paths);
    collect_overview_side_question_entries(
        threads: Vec<OverviewSideQuestionThreadInput>
    ) -> OverviewSideQuestionSummaryView
        => |_c| orbit_client_core::side_question::collect_overview_side_question_entries(&threads);
    classify_external_link(raw_url: String) -> ExternalLinkClassification
        => |_c| orbit_client_core::links::classify_external_link(&raw_url);
    is_valid_https_reference_url(raw_url: String) -> bool
        => |_c| orbit_client_core::links::is_valid_https_reference_url(&raw_url);
    parse_orbit_link_target(raw_href: String) -> Option<OrbitLinkTargetView>
        => |_c| orbit_client_core::links::parse_orbit_link_target(&raw_href);
    extract_inline_artifact_directives(markdown: String) -> Vec<InlineArtifactDirectiveView>
        => |_c| orbit_client_core::links::extract_inline_artifact_directives(&markdown);
    resolve_composer_prompt_dispatch(req: ComposerPromptDispatchInput) -> ComposerPromptDispatchAction
        => |_c| orbit_client_core::composer::resolve_composer_prompt_dispatch(&req);
    sanitize_composer_draft_utf8(raw_text: String, max_bytes: Option<u32>) -> SanitizedComposerDraftView
        => |_c| orbit_client_core::composer::sanitize_composer_draft_utf8(
            &raw_text,
            max_bytes.map(|n| n as usize),
        );
    estimate_context_window_label(provider: ProviderKind, model_id: Option<String>) -> Option<String>
        => |_c| orbit_client_core::catalog::estimate_context_window_label(
            provider,
            model_id.as_deref(),
        )
        .map(ToString::to_string);
    validate_git_branch_name(raw: String) -> GitBranchValidationView
        => |_c| orbit_client_core::workbench::check_git_branch_name(&raw);
    parse_hunk_header(header: String) -> Option<ParsedHunkHeaderView>
        => |_c| orbit_client_core::workbench::parse_hunk_header(&header);
    extract_file_hunks(file: DiffFileView) -> Vec<IndexedDiffHunkView>
        => |_c| orbit_client_core::workbench::extract_file_hunks(&file);
    derive_default_pr_title(branch: Option<String>, last_commit_summary: Option<String>) -> String
        => |_c| orbit_client_core::workbench::derive_default_pr_title(
            branch.as_deref(),
            last_commit_summary.as_deref(),
        );
    parse_board_markdown(raw: String) -> ParsedWorkspaceBoardView
        => |_c| orbit_client_core::workbench::parse_board_markdown(&raw);
    validate_cron_expr(expr: String) -> CronValidationView
        => |_c| orbit_client_core::workbench::validate_cron_expr(&expr);
    describe_cron_expr(expr: String) -> Option<String>
        => |_c| orbit_client_core::workbench::describe_cron_expr(&expr);
    is_math_code_fence_lang(language: String, raw_code: String) -> bool
        => |_c| orbit_client_core::math::is_math_code_fence_lang(&language, &raw_code);
    preprocess_markdown_math(markdown: String) -> String
        => |_c| orbit_client_core::math::preprocess_markdown_math(&markdown);
    render_latex_to_mathml(latex: String, display_block: bool) -> String
        => |_c| orbit_client_core::math::render_latex_to_mathml(
            &latex,
            if display_block {
                MathDisplay::Block
            } else {
                MathDisplay::Inline
            },
        );
    latex_to_unicode_fallback(tex: String) -> MathUnicodeFallback
        => |_c| orbit_client_core::math::latex_to_unicode_fallback(&tex);
    mark_agent_seen(host_id: String, agent_id: String, seq: u64) -> ()
        => |c| c.mark_agent_seen(&host_id, &agent_id, seq);
    mark_agent_unread(host_id: String, agent_id: String) -> ()
        => |c| c.mark_agent_unread(&host_id, &agent_id);
    mark_agent_read(host_id: String, agent_id: String) -> ()
        => |c| c.mark_agent_read(&host_id, &agent_id);
    toggle_pin_agent(host_id: String, agent_id: String) -> bool
        => |c| c.toggle_pin_agent(&host_id, &agent_id);
    seed_thread_prefs(seeds: Vec<ClientThreadPref>) -> ()
        => |c| c.seed_thread_prefs(seeds);
    get_synced_composer_draft(host_id: String, scope_key: String) -> Option<ComposerDraftState>
        => |c| c.synced_composer_draft(&host_id, &scope_key);
    list_synced_composer_drafts(host_id: String) -> Vec<ComposerDraftState>
        => |c| c.list_synced_composer_drafts(&host_id);
    get_cached_session_telemetry(host_id: String, agent_id: String) -> Option<SessionTelemetrySnapshot>
        => |c| c.cached_session_telemetry(&host_id, &agent_id);
    list_provider_subagents(host_id: String, parent_agent_id: String) -> ()
        => |c| c.list_provider_subagents(&host_id, &parent_agent_id);
    get_provider_subagent_turns(
        host_id: String,
        parent_agent_id: String,
        subagent_id: String,
        fallback_prompt: Option<String>
    ) -> Vec<StageTurnView> => |c| {
        let mut turns = c.provider_subagent_turns(
            &host_id,
            &parent_agent_id,
            &subagent_id,
            fallback_prompt.as_deref(),
        );
        turns.iter_mut().for_each(StageTurnView::compact_for_desktop_ipc);
        turns
    };
}

core_blocking_try! {
    export_agent_transcript(host_id: String, agent_id: String, options: Option<ExportOptions>) -> ExportedTranscript
        => |c| c.export_agent_transcript(&host_id, &agent_id, &options.unwrap_or_default());
    list_agent_code_blocks(host_id: String, agent_id: String) -> Vec<ExtractedCodeBlock>
        => |c| c.list_agent_code_blocks(&host_id, &agent_id);
    get_composer_draft(draft_key: String) -> Option<String>
        => |c| c.get_composer_draft(&draft_key);
    set_composer_draft(draft_key: String, draft_json: String) -> ()
        => |c| c.set_composer_draft(&draft_key, &draft_json);
    delete_composer_draft(draft_key: String) -> ()
        => |c| c.delete_composer_draft(&draft_key);
    normalize_and_validate_patch_path(file_path: String) -> String
        => |_c| orbit_client_core::workbench::normalize_and_validate_patch_path(&file_path);
    build_single_hunk_patch(file_path: String, hunk: DiffHunkInput) -> String
        => |_c| orbit_client_core::workbench::build_single_hunk_patch(&file_path, &hunk);
}

#[tauri::command]
pub async fn save_exported_transcript(
    window: tauri::WebviewWindow,
    state: State<'_, DesktopAppState>,
    host_id: String,
    agent_id: String,
    options: Option<ExportOptions>,
    initial_dir: Option<String>,
) -> Result<Option<String>, String> {
    let opts = options.unwrap_or_default();
    let core = state.core.clone();
    let export_opts = opts.clone();
    let exported = crate::commands::run_blocking_try("export_agent_transcript", move || {
        core.export_agent_transcript(&host_id, &agent_id, &export_opts)
    })
    .await?;

    let chosen = crate::commands::workspace::pick_save_path_for_window(
        &window,
        &exported.suggested_filename,
        opts.format.extension(),
        initial_dir.as_deref(),
        "Export Conversation",
    )
    .await?;

    let Some(chosen) = chosen else {
        return Ok(None);
    };
    let target_path = PathBuf::from(&chosen);
    let content = exported.content;
    crate::commands::run_blocking_try("write_exported_transcript", move || {
        write_file_atomically(&target_path, content.as_bytes())
    })
    .await?;
    Ok(Some(chosen))
}

core_passthrough! {
    create_agent(
        host_id: String,
        cwd: String,
        extra_dirs: Option<Vec<String>>,
        provider: ProviderKind,
        acp_agent_id: Option<String>,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
        mode: SessionMode,
        initial_prompt: String,
        initial_display_prompt: Option<String>,
        initial_badges: Option<Vec<PromptBadge>>,
        worktree_branch: Option<String>,
        profile_id: Option<String>,
        workspace_id: Option<String>,
        handle: Option<String>,
        auto_cluster: Option<bool>,
        account_slot_id: Option<String>,
        command_invocation: Option<SlashCommandInvocation>
    ) -> String => |c| c.create_agent_with_profile(
        CreateAgentRequest {
            host_id: &host_id,
            cwd: &cwd,
            extra_dirs: extra_dirs.unwrap_or_default(),
            provider,
            acp_agent_id,
            model,
            effort,
            fast_mode,
            mode,
            initial_prompt: &initial_prompt,
            initial_display_prompt,
            initial_badges: initial_badges.unwrap_or_default(),
            worktree_branch: worktree_branch.as_deref(),
            workspace_id: workspace_id.as_deref(),
            handle,
            auto_cluster,
            account_slot_id,
            command_invocation,
        },
        profile_id,
    );
    send_prompt(
        host_id: String,
        agent_id: String,
        prompt: String,
        display_prompt: Option<String>,
        badges: Option<Vec<PromptBadge>>,
        active_turn_behavior: Option<ActiveTurnBehavior>,
        command_invocation: Option<SlashCommandInvocation>
    ) => |c| c.send_prompt_with_behavior_id_and_invocation(
        &host_id,
        &agent_id,
        &prompt,
        display_prompt,
        badges.unwrap_or_default(),
        active_turn_behavior.unwrap_or_default(),
        None,
        command_invocation,
    );
    enqueue_prompt(
        host_id: String,
        agent_id: String,
        prompt: String,
        display_prompt: Option<String>,
        badges: Option<Vec<PromptBadge>>,
        queue_id: Option<String>,
        command_invocation: Option<SlashCommandInvocation>
    ) -> String => |c| c.enqueue_prompt_with_invocation(
        &host_id,
        &agent_id,
        &prompt,
        display_prompt,
        badges.unwrap_or_default(),
        queue_id,
        command_invocation,
    );
    interrupt_agent(host_id: String, agent_id: String)
        => |c| c.interrupt_agent(&host_id, &agent_id);
    interrupt_agent_and_continue(host_id: String, agent_id: String)
        => |c| c.interrupt_agent_and_continue(&host_id, &agent_id);
    set_session_mode(host_id: String, agent_id: String, mode: SessionMode)
        => |c| c.set_session_mode(&host_id, &agent_id, mode);
    set_agent_config(
        host_id: String,
        agent_id: String,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>
    ) => |c| c.set_agent_config_with_fast_mode(&host_id, &agent_id, model, effort, fast_mode);
    sync_composer_draft(
        host_id: String,
        scope_key: String,
        text: String,
        config: Option<ComposerDraftConfig>,
        immediate: Option<bool>
    ) => |c| c.sync_composer_draft(&host_id, &scope_key, &text, config, immediate.unwrap_or(false));
    archive_agent(host_id: String, agent_id: String) => |c| c.archive_agent(&host_id, &agent_id);
    unarchive_agent(host_id: String, agent_id: String) => |c| c.unarchive_agent(&host_id, &agent_id);
    delete_agent(host_id: String, agent_id: String) => |c| c.delete_agent(&host_id, &agent_id);
    detach_agent(host_id: String, agent_id: String) => |c| c.detach_agent(&host_id, &agent_id);
    harvest_conversation(
        host_id: String,
        agent_id: String,
        summary_note: Option<String>,
        append_to_workspace_board: Option<bool>
    ) => |c| c.harvest_conversation(&host_id, &agent_id, summary_note, append_to_workspace_board.unwrap_or(false));
    update_agent(
        host_id: String,
        agent_id: String,
        title: Option<String>,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
        mode: Option<SessionMode>,
        labels: Option<HashMap<String, String>>,
        handle: Option<String>
    ) => |c| c.update_agent_full(&host_id, &agent_id, title, model, effort, fast_mode, mode, labels, handle);
    summarize_agent(host_id: String, agent_id: String) => |c| c.summarize_agent(&host_id, &agent_id);
    update_agent_identity(
        host_id: String,
        agent_id: String,
        handle: Option<String>,
        title: Option<String>,
        task_summary: Option<String>,
        lock_handle: bool,
        lock_title: bool
    ) => |c| c.update_agent_identity(&host_id, &agent_id, handle, title, task_summary, lock_handle, lock_title);
    open_provider_subagent_timeline(host_id: String, parent_agent_id: String, subagent_id: String)
        => |c| c.open_provider_subagent_timeline(&host_id, &parent_agent_id, &subagent_id);
    refresh_pending_permissions(host_id: String) => |c| c.refresh_pending_permissions(&host_id);
    resolve_permission(host_id: String, agent_id: String, permission_request_id: String, decision: String)
        => |c| c.resolve_permission(&host_id, &agent_id, &permission_request_id, &decision);
    answer_question(host_id: String, agent_id: String, question_request_id: String, answers: Vec<Vec<String>>)
        => |c| c.answer_question(&host_id, &agent_id, &question_request_id, answers);
}

core_async! {
    remove_queued_prompt(host_id: String, agent_id: String, queue_id: String) -> ()
        => |c| c.remove_queued_prompt_async(&host_id, &agent_id, &queue_id);
    flush_queued_prompt_now(host_id: String, agent_id: String, queue_id: String) -> ()
        => |c| c.flush_queued_prompt_now_preserving_gates_async(&host_id, &agent_id, &queue_id);
    reorder_queued_prompts(host_id: String, agent_id: String, queue_ids: Vec<String>) -> ()
        => |c| c.reorder_queued_prompts_async(&host_id, &agent_id, queue_ids);
    preview_rewind_agent(host_id: String, agent_id: String, to_seq: u64) -> RewindPreviewView
        => |c| c.preview_rewind_agent_on_host(&host_id, &agent_id, to_seq);
    rewind_agent(
        host_id: String,
        agent_id: String,
        to_before_seq: u64,
        restore_files: bool,
        restore_paths: Option<Vec<String>>
    ) -> RewindAgentResultView => |c| c.rewind_agent_on_host(&host_id, &agent_id, to_before_seq, restore_files, restore_paths);
    fork_agent(req: ForkAgentRequest) -> ForkAgentResultView
        => |c| c.fork_agent_on_host(req);
    resolve_plan_approval(
        host_id: String,
        agent_id: String,
        permission_request_id: String,
        action: PlanApprovalAction,
        edited_plan_markdown: Option<String>,
        feedback: Option<String>,
        target_mode: Option<SessionMode>
    ) -> () => |c| c.resolve_plan_approval_on_host(
        &host_id,
        &agent_id,
        &permission_request_id,
        action,
        edited_plan_markdown,
        feedback,
        target_mode,
    );
    resolve_permissions_batch(
        host_id: String,
        items: Vec<(String, String)>,
        decision: String
    ) -> ResolvePermissionsBatchResult => |c| c.resolve_permissions_batch_on_host(&host_id, items, decision);
    get_context_occupancy(host_id: String, agent_id: String) -> ContextOccupancyBreakdown
        => |c| c.get_context_occupancy_on_host(&host_id, &agent_id);
    compact_agent_context(
        host_id: String,
        agent_id: String,
        focus: Option<String>,
        follow_up_prompt: Option<String>
    ) -> () => |c| c.compact_agent_context_with_options(&host_id, &agent_id, focus, follow_up_prompt);
    restart_agent_runtime(host_id: String, agent_id: String) -> () =>
        |c| c.restart_agent_runtime(&host_id, &agent_id);
    get_session_telemetry(host_id: String, agent_id: String) -> SessionTelemetrySnapshot
        => |c| c.get_session_telemetry_on_host(&host_id, &agent_id);
    warm_side_session(
        host_id: String,
        agent_id: Option<String>,
        cwd: String,
        thread_key: Option<String>,
        provider: ProviderKind,
        acp_agent_id: Option<String>,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>
    ) -> WarmSideSessionResultView => |c| c.warm_side_session_on_host(WarmSideSessionRequest {
        host_id,
        agent_id,
        cwd,
        provider,
        acp_agent_id,
        model,
        effort,
        fast_mode,
        thread_key,
    });
    cancel_side_question(host_id: String, request_id: String) -> ()
        => |c| c.cancel_side_question_on_host(&host_id, &request_id);
    get_side_question_thread(host_id: String, agent_id: Option<String>, cwd: String, thread_key: Option<String>) -> Option<SideQuestionThreadView>
        => |c| c.get_side_question_thread_on_host(&host_id, agent_id, cwd, thread_key);
    reset_side_question_thread(host_id: String, agent_id: Option<String>, cwd: String, thread_key: Option<String>, clear_history: bool) -> ()
        => |c| c.reset_side_question_thread_on_host(&host_id, agent_id, cwd, thread_key, clear_history);
}

#[tauri::command]
pub async fn search_messages_remote(
    state: State<'_, DesktopAppState>,
    query: String,
    host_id: Option<String>,
    agent_id: Option<String>,
    limit: Option<u32>,
) -> Result<SearchMessagesResponse, String> {
    Ok(state
        .core
        .search_messages_remote(SearchMessagesRequest {
            query,
            host_id,
            agent_id,
            limit,
        })
        .await)
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub async fn ask_side_question(
    state: State<'_, DesktopAppState>,
    host_id: String,
    agent_id: Option<String>,
    cwd: String,
    thread_key: Option<String>,
    provider: ProviderKind,
    acp_agent_id: Option<String>,
    model: Option<String>,
    effort: Option<ReasoningEffort>,
    fast_mode: Option<bool>,
    question: String,
    context_summary: Option<String>,
    attachments: Option<Vec<SideQuestionAttachment>>,
    quotes: Option<Vec<SideQuestionQuote>>,
    force_fresh_fork: Option<bool>,
    entry_id: Option<String>,
    on_event: Channel<SideQuestionStreamEvent>,
) -> Result<String, String> {
    let context_summary = context_summary.unwrap_or_default();
    let is_local = state.core.is_local_host(&host_id);
    let fallback_payload = is_local.then(|| {
        (
            cwd.clone(),
            model.clone(),
            question.clone(),
            context_summary.clone(),
        )
    });

    let (ev_tx, mut ev_rx) = tokio::sync::mpsc::unbounded_channel::<SideQuestionStreamEvent>();
    match state
        .core
        .ask_side_question_on_host(
            AskSideQuestionRequest {
                host_id,
                agent_id,
                cwd,
                provider,
                acp_agent_id,
                model,
                effort,
                fast_mode,
                question,
                context_summary,
                attachments: attachments.unwrap_or_default(),
                quotes: quotes.unwrap_or_default(),
                force_fresh_fork: force_fresh_fork.unwrap_or(false),
                entry_id,
                thread_key,
            },
            ev_tx,
        )
        .await
    {
        Ok(req_id) => {
            tauri::async_runtime::spawn(async move {
                while let Some(ev) = ev_rx.recv().await {
                    let is_done = matches!(ev, SideQuestionStreamEvent::Done { .. });
                    let _ = on_event.send(ev);
                    if is_done {
                        break;
                    }
                }
            });
            Ok(req_id)
        }
        Err(daemon_err) => {
            let Some((fb_cwd, fb_model, fb_question, fb_context)) = fallback_payload else {
                return Err(daemon_err);
            };
            let req_id = next_unique_local_tag("sq");
            let resolved_cwd = if fb_cwd.trim().is_empty() || fb_cwd.trim() == "~" {
                resolve_user_home().unwrap_or_else(|| PathBuf::from("."))
            } else if let Some(rest) = fb_cwd.trim().strip_prefix("~/") {
                resolve_user_home()
                    .map(|h| h.join(rest))
                    .unwrap_or_else(|| PathBuf::from(fb_cwd.trim()))
            } else {
                PathBuf::from(fb_cwd.trim())
            };
            let req_id_bg = req_id.clone();
            tauri::async_runtime::spawn(async move {
                let (delta_tx, mut delta_rx) = tokio::sync::mpsc::unbounded_channel::<String>();
                let ch_delta = on_event.clone();
                let req_for_delta = req_id_bg.clone();
                let forward = tokio::spawn(async move {
                    while let Some(text_delta) = delta_rx.recv().await {
                        if ch_delta
                            .send(SideQuestionStreamEvent::Delta {
                                request_id: req_for_delta.clone(),
                                text_delta,
                            })
                            .is_err()
                        {
                            break;
                        }
                    }
                });

                let result = run_side_question(
                    SideQuestionSpec {
                        provider,
                        cwd: resolved_cwd,
                        model: fb_model,
                        question: fb_question,
                        context_summary: fb_context,
                    },
                    delta_tx,
                )
                .await;

                let _ = forward.await;
                let done_ev = match result {
                    Ok(full_text) => {
                        let blocks = if full_text.trim().is_empty() {
                            Vec::new()
                        } else {
                            parse_markdown_blocks(&full_text, false)
                        };
                        SideQuestionStreamEvent::Done {
                            request_id: req_id_bg,
                            full_text,
                            error: None,
                            cancelled: false,
                            usage: None,
                            blocks,
                        }
                    }
                    Err(err) => SideQuestionStreamEvent::Done {
                        request_id: req_id_bg,
                        full_text: String::new(),
                        error: Some(err),
                        cancelled: false,
                        usage: None,
                        blocks: Vec::new(),
                    },
                };
                let _ = on_event.send(done_ev);
            });
            Ok(req_id)
        }
    }
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub async fn promote_side_question_to_session(
    state: State<'_, DesktopAppState>,
    host_id: String,
    agent_id: Option<String>,
    cwd: String,
    thread_key: Option<String>,
    worktree: Option<bool>,
    branch: Option<String>,
    base_ref: Option<String>,
    title: Option<String>,
    initial_prompt: Option<String>,
) -> Result<ForkAgentResultView, String> {
    let target = if worktree.unwrap_or(false) || branch.is_some() || base_ref.is_some() {
        ForkTarget::NewWorktree { branch, base_ref }
    } else {
        ForkTarget::SameDirectory
    };
    state
        .core
        .promote_side_question_to_session_on_host(PromoteSideQuestionRequest {
            host_id,
            agent_id,
            cwd,
            target,
            title,
            initial_prompt,
            thread_key,
        })
        .await
}
