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

impl From<BridgeInfoView> for FfiBridgeInfo {
    fn from(v: BridgeInfoView) -> Self {
        Self {
            protocol_version: v.protocol_version,
            core_version: v.core_version,
            capabilities: v.capabilities,
        }
    }
}

impl From<FfiClientPlatform> for ClientPlatform {
    fn from(v: FfiClientPlatform) -> Self {
        match v {
            FfiClientPlatform::Desktop => Self::Desktop,
            FfiClientPlatform::Ios => Self::Ios,
            FfiClientPlatform::Android => Self::Android,
            FfiClientPlatform::Harmony => Self::Harmony,
        }
    }
}

impl From<SlashDirective> for FfiSlashDirective {
    fn from(v: SlashDirective) -> Self {
        match v {
            SlashDirective::Plan => Self::Plan,
            SlashDirective::Goal => Self::Goal,
            SlashDirective::Review => Self::Review,
            SlashDirective::Verify => Self::Verify,
            SlashDirective::Compact => Self::Compact,
            SlashDirective::Orbit => Self::Orbit,
            SlashDirective::OrbitHandoff => Self::OrbitHandoff,
            SlashDirective::OrbitCommittee => Self::OrbitCommittee,
            SlashDirective::OrbitAdvisor => Self::OrbitAdvisor,
        }
    }
}

impl From<FfiSlashDirective> for SlashDirective {
    fn from(v: FfiSlashDirective) -> Self {
        match v {
            FfiSlashDirective::Plan => Self::Plan,
            FfiSlashDirective::Goal => Self::Goal,
            FfiSlashDirective::Review => Self::Review,
            FfiSlashDirective::Verify => Self::Verify,
            FfiSlashDirective::Compact => Self::Compact,
            FfiSlashDirective::Orbit => Self::Orbit,
            FfiSlashDirective::OrbitHandoff => Self::OrbitHandoff,
            FfiSlashDirective::OrbitCommittee => Self::OrbitCommittee,
            FfiSlashDirective::OrbitAdvisor => Self::OrbitAdvisor,
        }
    }
}

impl From<SlashCommandView> for FfiSlashCommand {
    fn from(v: SlashCommandView) -> Self {
        Self {
            id: v.id,
            command: v.command,
            label: v.label,
            description: v.description,
            shortcut_key: v.shortcut_key,
            icon_key: v.icon_key,
            keywords: v.keywords,
            desktop_only: v.desktop_only,
        }
    }
}

impl From<FfiPickedElementBox> for PickedElementBox {
    fn from(v: FfiPickedElementBox) -> Self {
        Self {
            x: v.x,
            y: v.y,
            width: v.width,
            height: v.height,
        }
    }
}

impl From<FfiComposerContextInput> for ComposerContextInput {
    fn from(v: FfiComposerContextInput) -> Self {
        match v {
            FfiComposerContextInput::Image { path, filename } => Self::Image { path, filename },
            FfiComposerContextInput::Pdf { path, filename } => Self::Pdf { path, filename },
            FfiComposerContextInput::Audio { path, filename } => Self::Audio { path, filename },
            FfiComposerContextInput::Video { path, filename } => Self::Video { path, filename },
            FfiComposerContextInput::StagedFile { path, filename } => {
                Self::StagedFile { path, filename }
            }
            FfiComposerContextInput::WorkspaceFile { path } => Self::WorkspaceFile { path },
            FfiComposerContextInput::GitDiff {
                staged,
                label,
                diff_text,
            } => Self::GitDiff {
                staged,
                label,
                diff_text,
            },
            FfiComposerContextInput::TerminalOutput { label, content } => {
                Self::TerminalOutput { label, content }
            }
            FfiComposerContextInput::AssistantQuote { label, content } => {
                Self::AssistantQuote { label, content }
            }
            FfiComposerContextInput::WorkspacePeer { handle, summary } => {
                Self::WorkspacePeer { handle, summary }
            }
            FfiComposerContextInput::CodeSymbol {
                name,
                symbol_kind,
                path,
                start_line,
                end_line,
                signature,
                container,
                language,
                snippet,
            } => Self::CodeSymbol {
                name,
                symbol_kind,
                path,
                start_line,
                end_line,
                signature,
                container,
                language,
                snippet,
            },
            FfiComposerContextInput::DomElement {
                selector,
                tag,
                text_preview,
                attributes,
                computed_box,
                outer_html_excerpt,
                page_url,
            } => Self::DomElement {
                selector,
                tag,
                text_preview,
                attributes: attributes.into_iter().collect(),
                computed_box: computed_box.map(Into::into),
                outer_html_excerpt,
                page_url,
            },
            FfiComposerContextInput::WorkspaceFolder {
                path,
                file_count,
                tree_summary,
            } => Self::WorkspaceFolder {
                path,
                file_count,
                tree_summary,
            },
            FfiComposerContextInput::PullRequest {
                number,
                title,
                url,
                state,
                head_ref,
                base_ref,
                summary,
            } => Self::PullRequest {
                number,
                title,
                url,
                state,
                head_ref,
                base_ref,
                summary,
            },
            FfiComposerContextInput::WebUrl { url, label } => Self::WebUrl { url, label },
        }
    }
}

impl From<FfiComposerQuoteInput> for ComposerQuoteInput {
    fn from(v: FfiComposerQuoteInput) -> Self {
        Self {
            path: v.path,
            line_number: v.line_number,
            code: v.code,
        }
    }
}

impl From<FfiComposerPasteInput> for ComposerPasteInput {
    fn from(v: FfiComposerPasteInput) -> Self {
        Self {
            label: v.label,
            filename: v.filename,
            content: v.content,
        }
    }
}

impl From<FfiComposePromptRequest> for ComposePromptRequest {
    fn from(v: FfiComposePromptRequest) -> Self {
        Self {
            provider: v.provider.into(),
            raw_text: v.raw_text,
            explicit_directive: v.explicit_directive.map(Into::into),
            host_id: v.host_id,
            cwd: v.cwd,
            contexts: v.contexts.into_iter().map(Into::into).collect(),
            quotes: v.quotes.into_iter().map(Into::into).collect(),
            pastes: v.pastes.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<FastModeSlashAction> for FfiFastModeSlashAction {
    fn from(v: FastModeSlashAction) -> Self {
        match v {
            FastModeSlashAction::Toggle => Self::Toggle,
            FastModeSlashAction::Enable => Self::Enable,
            FastModeSlashAction::Disable => Self::Disable,
        }
    }
}

impl From<ComposedPromptView> for FfiComposedPrompt {
    fn from(v: ComposedPromptView) -> Self {
        Self {
            wire_prompt: v.wire_prompt,
            display_prompt: v.display_prompt,
            badges: v.badges.into_iter().map(Into::into).collect(),
            effective_directive: v.effective_directive.map(Into::into),
            is_compact: v.is_compact,
            is_btw: v.is_btw,
            btw_question: v.btw_question,
            is_fork: v.is_fork,
            fork_worktree: v.fork_worktree,
            fork_branch: v.fork_branch,
            fork_prompt: v.fork_prompt,
            fast_mode_action: v.fast_mode_action.map(Into::into),
            is_empty: v.is_empty,
        }
    }
}

impl From<MentionCandidateView> for FfiMentionCandidate {
    fn from(v: MentionCandidateView) -> Self {
        Self {
            key: v.key,
            kind: v.kind,
            token_label: v.token_label,
            title: v.title,
            subtitle: v.subtitle,
            file_path: v.file_path,
            git_status: v.git_status,
            score: v.score,
        }
    }
}

impl From<FfiMentionRankRequest> for MentionRankRequest {
    fn from(v: FfiMentionRankRequest) -> Self {
        Self {
            host_id: v.host_id,
            cwd: v.cwd,
            query: v.query,
            limit: v.limit as usize,
            workspace_id: v.workspace_id,
            active_agent_id: v.active_agent_id,
        }
    }
}

impl From<FfiModelSelectionRequest> for ModelSelectionRequest {
    fn from(v: FfiModelSelectionRequest) -> Self {
        Self {
            host_id: v.host_id,
            provider: v.provider.into(),
            desired_model: v.desired_model,
            desired_effort: v.desired_effort.map(Into::into),
        }
    }
}

impl From<ResolvedModelSelectionView> for FfiResolvedModelSelection {
    fn from(v: ResolvedModelSelectionView) -> Self {
        Self {
            provider: v.provider.into(),
            catalog: v.catalog.into(),
            selected_model_id: v.selected_model_id,
            selected_model_label: v.selected_model_label,
            selected_effort: v.selected_effort.map(Into::into),
            selected_effort_label: v.selected_effort_label,
            thinking_options: v.thinking_options.into_iter().map(Into::into).collect(),
            supports_fast_mode: v.supports_fast_mode,
        }
    }
}

impl From<FfiCreateSessionRequest> for CreateSessionRequest {
    fn from(v: FfiCreateSessionRequest) -> Self {
        Self {
            host_id: v.host_id,
            cwd: v.cwd,
            extra_dirs: v.extra_dirs,
            provider: v.provider.into(),
            acp_agent_id: v.acp_agent_id,
            model: v.model,
            effort: v.effort.map(Into::into),
            fast_mode: v.fast_mode,
            mode: v.mode.into(),
            initial_prompt: v.initial_prompt,
            initial_display_prompt: v.initial_display_prompt,
            initial_badges: v.initial_badges.into_iter().map(Into::into).collect(),
            worktree_branch: v.worktree_branch,
            workspace_id: v.workspace_id,
            handle: v.handle,
            auto_cluster: v.auto_cluster,
        }
    }
}

impl From<FfiSendPromptRequest> for SendPromptRequest {
    fn from(v: FfiSendPromptRequest) -> Self {
        Self {
            host_id: v.host_id,
            agent_id: v.agent_id,
            prompt: v.prompt,
            display_prompt: v.display_prompt,
            badges: v.badges.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<FfiUpdateHostConfigRequest> for UpdateHostConfigRequest {
    fn from(v: FfiUpdateHostConfigRequest) -> Self {
        Self {
            host_id: v.host_id,
            custom_name: v.custom_name,
            route_mode: v.route_mode.map(Into::into),
            ssh_alias: v.ssh_alias,
            remote_daemon_port: v.remote_daemon_port,
            custom_direct_endpoint: v.custom_direct_endpoint,
            relay_url: v.relay_url,
            reconnect: v.reconnect,
        }
    }
}

impl From<FfiFleetSidebarRequest> for FleetSidebarRequest {
    fn from(v: FfiFleetSidebarRequest) -> Self {
        Self {
            sort: v.sort.into(),
            filter: v.filter.into(),
            use_persisted_prefs: v.use_persisted_prefs,
            query: v.query,
            active_host_id: v.active_host_id,
            active_agent_id: v.active_agent_id,
            active_cwd: v.active_cwd,
        }
    }
}

impl From<FfiAgentStageDeltaRequest> for AgentStageDeltaRequest {
    fn from(v: FfiAgentStageDeltaRequest) -> Self {
        Self {
            host_id: v.host_id,
            agent_id: v.agent_id,
            since_revision: v.since_revision,
            since_aux_revision: v.since_aux_revision,
            turn_limit: v.turn_limit,
            since_window_start_turn_index: v.since_window_start_turn_index,
        }
    }
}

impl From<FfiRewindAgentRequest> for RewindAgentRequest {
    fn from(v: FfiRewindAgentRequest) -> Self {
        Self {
            host_id: v.host_id,
            agent_id: v.agent_id,
            to_before_seq: v.to_before_seq,
            restore_files: v.restore_files,
            restore_paths: v.restore_paths,
        }
    }
}

impl From<PrimaryRouterSelection> for FfiPrimaryRouterSelection {
    fn from(v: PrimaryRouterSelection) -> Self {
        Self {
            host_id: v.host_id,
            agent_id: v.agent_id,
            updated_at_ms: v.updated_at_ms,
        }
    }
}

impl From<FfiPrimaryRouterSelection> for PrimaryRouterSelection {
    fn from(v: FfiPrimaryRouterSelection) -> Self {
        Self {
            host_id: v.host_id,
            agent_id: v.agent_id,
            updated_at_ms: v.updated_at_ms,
        }
    }
}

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

impl From<FfiPreviewWorktreeHandoffRequest> for PreviewWorktreeHandoffRequest {
    fn from(v: FfiPreviewWorktreeHandoffRequest) -> Self {
        Self {
            host_id: v.host_id,
            workspace_id: v.workspace_id,
            source_agent_id: v.source_agent_id,
            direction: v.direction.into(),
            target_workspace_id: v.target_workspace_id,
            include_committed: v.include_committed,
        }
    }
}

impl From<FfiExecuteWorktreeHandoffRequest> for ExecuteWorktreeHandoffRequest {
    fn from(v: FfiExecuteWorktreeHandoffRequest) -> Self {
        Self {
            host_id: v.host_id,
            workspace_id: v.workspace_id,
            source_agent_id: v.source_agent_id,
            direction: v.direction.into(),
            mode: v.mode.into(),
            target_workspace_id: v.target_workspace_id,
            include_committed: v.include_committed,
            branch: v.branch,
            allow_three_way_conflicts: v.allow_three_way_conflicts,
        }
    }
}

impl From<FfiReadWorkspaceFileRequest> for ReadWorkspaceFileRequest {
    fn from(v: FfiReadWorkspaceFileRequest) -> Self {
        Self {
            host_id: v.host_id,
            cwd: v.cwd,
            path: v.path,
            offset_bytes: v.offset_bytes,
            max_bytes: v.max_bytes,
            expected_etag: v.expected_etag,
        }
    }
}

impl From<FfiWriteWorkspaceFileRequest> for WriteWorkspaceFileRequest {
    fn from(v: FfiWriteWorkspaceFileRequest) -> Self {
        Self {
            host_id: v.host_id,
            cwd: v.cwd,
            path: v.path,
            content: v.content,
            expected_etag: v.expected_etag,
            force: v.force,
        }
    }
}

impl From<FfiCreateWorkspaceEntryRequest> for CreateWorkspaceEntryRequest {
    fn from(v: FfiCreateWorkspaceEntryRequest) -> Self {
        Self {
            host_id: v.host_id,
            cwd: v.cwd,
            path: v.path,
            is_dir: v.is_dir,
            initial_content: v.initial_content,
        }
    }
}

impl From<FfiRenameWorkspaceEntryRequest> for RenameWorkspaceEntryRequest {
    fn from(v: FfiRenameWorkspaceEntryRequest) -> Self {
        Self {
            host_id: v.host_id,
            cwd: v.cwd,
            old_path: v.old_path,
            new_path: v.new_path,
        }
    }
}

impl From<FfiDeleteWorkspaceEntryRequest> for DeleteWorkspaceEntryRequest {
    fn from(v: FfiDeleteWorkspaceEntryRequest) -> Self {
        Self {
            host_id: v.host_id,
            cwd: v.cwd,
            path: v.path,
        }
    }
}

impl From<FfiSpawnWorkspacePeerRequest> for SpawnWorkspacePeerRequest {
    fn from(v: FfiSpawnWorkspacePeerRequest) -> Self {
        Self {
            host_id: v.host_id,
            workspace_id: v.workspace_id,
            cwd: v.cwd,
            extra_dirs: v.extra_dirs,
            provider: v.provider.into(),
            acp_agent_id: v.acp_agent_id,
            model: v.model,
            effort: v.effort.map(Into::into),
            fast_mode: v.fast_mode,
            mode: v.mode.into(),
            initial_prompt: v.initial_prompt,
            worktree_branch: v.worktree_branch,
            handle: v.handle,
            profile_id: v.profile_id,
        }
    }
}
