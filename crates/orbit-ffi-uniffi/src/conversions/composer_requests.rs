use orbit_client_core::catalog::ResolvedModelSelectionView;
use orbit_client_core::composer::{
    ClientPlatform, ComposePromptRequest, ComposedPromptView, ComposerContextInput,
    ComposerPasteInput, ComposerQuoteInput, FastModeSlashAction, MentionCandidateView,
    SlashCommandView, SlashDirective,
};
use orbit_client_core::contract::{
    AgentStageDeltaRequest, BridgeInfoView, CreateSessionRequest, CreateWorkspaceEntryRequest,
    DeleteWorkspaceEntryRequest, ExecuteWorktreeHandoffRequest, FleetSidebarRequest,
    ForkAgentRequest, MentionRankRequest, ModelSelectionRequest, PreviewWorktreeHandoffRequest,
    ReadWorkspaceFileRequest, RenameWorkspaceEntryRequest, RewindAgentRequest, SendPromptRequest,
    SpawnWorkspacePeerRequest, UpdateHostConfigRequest, WriteWorkspaceFileRequest,
};
use orbit_protocol::{ForkTarget, PickedElementBox, PrimaryRouterSelection};

use crate::*;

ffi_from_struct!(BridgeInfoView => FfiBridgeInfo { protocol_version, core_version, capabilities });
ffi_from_enum!(FfiClientPlatform => ClientPlatform { Desktop, Ios, Android, Harmony });
ffi_bi_enum!(SlashDirective <=> FfiSlashDirective {
    Plan, Goal, Review, Compact, Orbit, OrbitHandoff, OrbitCommittee, OrbitAdvisor
});
ffi_from_struct!(SlashCommandView => FfiSlashCommand {
    id, command, label, description, shortcut_key, icon_key, keywords, desktop_only
});
ffi_from_struct!(FfiPickedElementBox => PickedElementBox { x, y, width, height });
ffi_from_data_enum!(FfiComposerContextInput => ComposerContextInput {
    Image { path, filename },
    Pdf { path, filename },
    Audio { path, filename },
    Video { path, filename },
    StagedFile { path, filename },
    WorkspaceFile { path },
    GitDiff { staged, label, diff_text },
    TerminalOutput { label, content },
    AssistantQuote { label, content },
    WorkspacePeer { handle, summary },
    CodeSymbol { name, symbol_kind, path, start_line, end_line, signature, container, language, snippet },
    DomElement { selector, tag, text_preview, col attributes, opt computed_box, outer_html_excerpt, page_url },
    WorkspaceFolder { path, file_count, tree_summary },
    PullRequest { number, title, url, state, head_ref, base_ref, summary },
    WebUrl { url, label },
});
ffi_from_struct!(FfiComposerQuoteInput => ComposerQuoteInput { path, line_number, code });
ffi_from_struct!(FfiComposerPasteInput => ComposerPasteInput { label, filename, content });
ffi_from_struct!(FfiComposePromptRequest => ComposePromptRequest {
    provider, raw_text, opt explicit_directive, host_id, cwd, vec contexts, vec quotes, vec pastes
});
ffi_from_enum!(FastModeSlashAction => FfiFastModeSlashAction { Toggle, Enable, Disable });
ffi_from_struct!(ComposedPromptView => FfiComposedPrompt {
    wire_prompt, display_prompt, vec badges, opt effective_directive, is_compact, is_btw,
    btw_question, is_fork, fork_worktree, fork_branch, fork_prompt, opt fast_mode_action, is_empty
});
ffi_from_struct!(MentionCandidateView => FfiMentionCandidate {
    key, kind, token_label, title, subtitle, file_path, git_status, score
});
ffi_from_struct!(FfiMentionRankRequest => MentionRankRequest {
    host_id, cwd, query, limit as usize, workspace_id, active_agent_id
});
ffi_from_struct!(FfiModelSelectionRequest => ModelSelectionRequest {
    host_id, provider, desired_model, opt desired_effort
});
ffi_from_struct!(ResolvedModelSelectionView => FfiResolvedModelSelection {
    provider, catalog, selected_model_id, selected_model_label, opt selected_effort,
    selected_effort_label, vec thinking_options, supports_fast_mode
});
ffi_from_struct!(FfiCreateSessionRequest => CreateSessionRequest {
    host_id, cwd, extra_dirs, provider, acp_agent_id, model, opt effort, fast_mode, mode,
    initial_prompt, initial_display_prompt, vec initial_badges, worktree_branch,
    workspace_id, handle, auto_cluster, account_slot_id
});
ffi_from_struct!(FfiSendPromptRequest => SendPromptRequest {
    host_id, agent_id, prompt, display_prompt, vec badges
});
ffi_from_struct!(FfiUpdateHostConfigRequest => UpdateHostConfigRequest {
    host_id, custom_name, opt route_mode, ssh_alias, remote_daemon_port,
    custom_direct_endpoint, relay_url, reconnect
});
ffi_from_struct!(FfiFleetSidebarRequest => FleetSidebarRequest {
    sort, filter, use_persisted_prefs, query, active_host_id, active_agent_id, active_cwd
});
ffi_from_struct!(FfiAgentStageDeltaRequest => AgentStageDeltaRequest {
    host_id, agent_id, since_revision, since_aux_revision, turn_limit, since_window_start_turn_index,
    known_tail_turn_key, known_tail_live_segment_count, known_tail_display_segment_count
});
ffi_from_struct!(FfiRewindAgentRequest => RewindAgentRequest {
    host_id, agent_id, to_before_seq, restore_files, restore_paths
});
ffi_bi_struct!(PrimaryRouterSelection <=> FfiPrimaryRouterSelection {
    host_id, agent_id, updated_at_ms
});

impl From<FfiForkAgentRequest> for ForkAgentRequest {
    fn from(v: FfiForkAgentRequest) -> Self {
        let target = if v.worktree || v.branch.is_some() || v.base_ref.is_some() {
            ForkTarget::NewWorktree {
                branch: v.branch,
                base_ref: v.base_ref,
            }
        } else {
            ForkTarget::SameDirectory
        };
        Self {
            host_id: v.host_id,
            source_agent_id: v.source_agent_id,
            up_to_seq: v.up_to_seq,
            target,
            title: v.title,
            initial_prompt: v.initial_prompt,
        }
    }
}

ffi_from_struct!(FfiPreviewWorktreeHandoffRequest => PreviewWorktreeHandoffRequest {
    host_id, workspace_id, source_agent_id, direction, target_workspace_id, include_committed
});
ffi_from_struct!(FfiExecuteWorktreeHandoffRequest => ExecuteWorktreeHandoffRequest {
    host_id, workspace_id, source_agent_id, direction, mode, target_workspace_id,
    include_committed, branch, allow_three_way_conflicts
});
ffi_from_struct!(FfiReadWorkspaceFileRequest => ReadWorkspaceFileRequest {
    host_id, cwd, path, offset_bytes, max_bytes, expected_etag
});
ffi_from_struct!(FfiWriteWorkspaceFileRequest => WriteWorkspaceFileRequest {
    host_id, cwd, path, content, expected_etag, force
});
ffi_from_struct!(FfiCreateWorkspaceEntryRequest => CreateWorkspaceEntryRequest {
    host_id, cwd, path, is_dir, initial_content
});
ffi_from_struct!(FfiRenameWorkspaceEntryRequest => RenameWorkspaceEntryRequest {
    host_id, cwd, old_path, new_path
});
ffi_from_struct!(FfiDeleteWorkspaceEntryRequest => DeleteWorkspaceEntryRequest {
    host_id, cwd, path
});
ffi_from_struct!(FfiSpawnWorkspacePeerRequest => SpawnWorkspacePeerRequest {
    host_id, workspace_id, cwd, extra_dirs, provider, acp_agent_id, model, opt effort,
    fast_mode, mode, initial_prompt, worktree_branch, handle, profile_id
});
