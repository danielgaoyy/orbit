use std::sync::Arc;

use orbit_client_core::app_core::{CoreEventSubscriber, CoreNotification};
use orbit_client_core::contract::ConversationSearchHit;
use orbit_client_core::export::{
    ExportFormat, ExportOptions, ExportedTranscript, ExtractedCodeBlock,
};
use orbit_client_core::{HostConnectionState, HostRouteMode};
use orbit_protocol::{
    AcpAgentAvailability, AcpAgentSource, AcpAgentSpec, AcpProbeResult, ProviderKind,
    ReasoningEffort, SessionMode,
};

use crate::*;

impl From<ConversationSearchHit> for FfiConversationSearchHit {
    fn from(v: ConversationSearchHit) -> Self {
        Self {
            host_id: v.host_id,
            host_name: v.host_name,
            agent_id: v.agent_id,
            seq: v.seq,
            role: v.role,
            title: v.title,
            project_name: v.project_name,
            snippet: v.snippet,
            updated_at_rfc3339: v.updated_at_rfc3339,
        }
    }
}

impl From<FfiExportFormat> for ExportFormat {
    fn from(v: FfiExportFormat) -> Self {
        match v {
            FfiExportFormat::Markdown => Self::Markdown,
            FfiExportFormat::Json => Self::Json,
            FfiExportFormat::Html => Self::Html,
        }
    }
}

impl From<ExportFormat> for FfiExportFormat {
    fn from(v: ExportFormat) -> Self {
        match v {
            ExportFormat::Markdown => Self::Markdown,
            ExportFormat::Json => Self::Json,
            ExportFormat::Html => Self::Html,
        }
    }
}

impl From<FfiExportOptions> for ExportOptions {
    fn from(v: FfiExportOptions) -> Self {
        Self {
            format: v.format.into(),
            include_thinking: v.include_thinking,
            include_tool_calls: v.include_tool_calls,
            include_timestamps: v.include_timestamps,
        }
    }
}

impl From<ExportedTranscript> for FfiExportedTranscript {
    fn from(v: ExportedTranscript) -> Self {
        Self {
            suggested_filename: v.suggested_filename,
            mime_type: v.mime_type,
            content: v.content,
            turn_count: v.turn_count as u64,
            byte_len: v.byte_len as u64,
        }
    }
}

impl From<ExtractedCodeBlock> for FfiExtractedCodeBlock {
    fn from(v: ExtractedCodeBlock) -> Self {
        Self {
            index: v.index as u64,
            turn_index: v.turn_index as u64,
            language: v.language,
            preview: v.preview,
            line_count: v.line_count as u64,
            code: v.code,
        }
    }
}

impl From<ProviderKind> for FfiProviderKind {
    fn from(v: ProviderKind) -> Self {
        match v {
            ProviderKind::Antigravity => Self::Antigravity,
            ProviderKind::Codex => Self::Codex,
            ProviderKind::ClaudeCode => Self::ClaudeCode,
            ProviderKind::OpenCode => Self::OpenCode,
            ProviderKind::GeminiCli => Self::GeminiCli,
            ProviderKind::CursorAgent => Self::CursorAgent,
            ProviderKind::Copilot => Self::Copilot,
            ProviderKind::Goose => Self::Goose,
            ProviderKind::Pi => Self::Pi,
            ProviderKind::Kimi => Self::Kimi,
            ProviderKind::Cline => Self::Cline,
            ProviderKind::MistralVibe => Self::MistralVibe,
            ProviderKind::Augment => Self::Augment,
            ProviderKind::Acp => Self::Acp,
        }
    }
}

impl From<FfiProviderKind> for ProviderKind {
    fn from(v: FfiProviderKind) -> Self {
        match v {
            FfiProviderKind::Antigravity => Self::Antigravity,
            FfiProviderKind::Codex => Self::Codex,
            FfiProviderKind::ClaudeCode => Self::ClaudeCode,
            FfiProviderKind::OpenCode => Self::OpenCode,
            FfiProviderKind::GeminiCli => Self::GeminiCli,
            FfiProviderKind::CursorAgent => Self::CursorAgent,
            FfiProviderKind::Copilot => Self::Copilot,
            FfiProviderKind::Goose => Self::Goose,
            FfiProviderKind::Pi => Self::Pi,
            FfiProviderKind::Kimi => Self::Kimi,
            FfiProviderKind::Cline => Self::Cline,
            FfiProviderKind::MistralVibe => Self::MistralVibe,
            FfiProviderKind::Augment => Self::Augment,
            FfiProviderKind::Acp => Self::Acp,
        }
    }
}

impl From<AcpAgentSource> for FfiAcpAgentSource {
    fn from(v: AcpAgentSource) -> Self {
        match v {
            AcpAgentSource::BuiltinCatalog => Self::BuiltinCatalog,
            AcpAgentSource::RemoteRegistry => Self::RemoteRegistry,
            AcpAgentSource::Custom => Self::Custom,
        }
    }
}

impl From<FfiAcpAgentSource> for AcpAgentSource {
    fn from(v: FfiAcpAgentSource) -> Self {
        match v {
            FfiAcpAgentSource::BuiltinCatalog => Self::BuiltinCatalog,
            FfiAcpAgentSource::RemoteRegistry => Self::RemoteRegistry,
            FfiAcpAgentSource::Custom => Self::Custom,
        }
    }
}

impl From<AcpAgentSpec> for FfiAcpAgentSpec {
    fn from(v: AcpAgentSpec) -> Self {
        Self {
            id: v.id,
            name: v.name,
            description: v.description,
            command: v.command,
            args: v.args,
            env: v.env,
            install_hint: v.install_hint,
            homepage: v.homepage,
            version: v.version,
            source: v.source.into(),
            enabled: v.enabled,
        }
    }
}

impl From<FfiAcpAgentSpec> for AcpAgentSpec {
    fn from(v: FfiAcpAgentSpec) -> Self {
        Self {
            id: v.id,
            name: v.name,
            description: v.description,
            command: v.command,
            args: v.args,
            env: v.env,
            install_hint: v.install_hint,
            homepage: v.homepage,
            version: v.version,
            source: v.source.into(),
            enabled: v.enabled,
        }
    }
}

impl From<AcpAgentAvailability> for FfiAcpAgentAvailability {
    fn from(v: AcpAgentAvailability) -> Self {
        Self {
            spec: v.spec.into(),
            installed: v.installed,
            resolved_path: v.resolved_path,
        }
    }
}

impl From<AcpProbeResult> for FfiAcpProbeResult {
    fn from(v: AcpProbeResult) -> Self {
        Self {
            agent_id: v.agent_id,
            ok: v.ok,
            protocol_version: v.protocol_version,
            server_name: v.server_name,
            server_version: v.server_version,
            capabilities_summary: v.capabilities_summary,
            auth_methods: v.auth_methods,
            latency_ms: v.latency_ms,
            error: v.error,
        }
    }
}

impl From<ReasoningEffort> for FfiReasoningEffort {
    fn from(v: ReasoningEffort) -> Self {
        match v {
            ReasoningEffort::Off => Self::Off,
            ReasoningEffort::Low => Self::Low,
            ReasoningEffort::Medium => Self::Medium,
            ReasoningEffort::High => Self::High,
            ReasoningEffort::Xhigh => Self::Xhigh,
            ReasoningEffort::Max => Self::Max,
            ReasoningEffort::Ultra => Self::Ultra,
        }
    }
}

impl From<FfiReasoningEffort> for ReasoningEffort {
    fn from(v: FfiReasoningEffort) -> Self {
        match v {
            FfiReasoningEffort::Off => Self::Off,
            FfiReasoningEffort::Low => Self::Low,
            FfiReasoningEffort::Medium => Self::Medium,
            FfiReasoningEffort::High => Self::High,
            FfiReasoningEffort::Xhigh => Self::Xhigh,
            FfiReasoningEffort::Max => Self::Max,
            FfiReasoningEffort::Ultra => Self::Ultra,
        }
    }
}

impl From<SessionMode> for FfiSessionMode {
    fn from(v: SessionMode) -> Self {
        match v {
            SessionMode::Default => Self::Default,
            SessionMode::Auto => Self::Auto,
            SessionMode::Plan => Self::Plan,
            SessionMode::AcceptEdits => Self::AcceptEdits,
            SessionMode::FullAccess => Self::FullAccess,
            SessionMode::Custom(name) => Self::Custom { name },
        }
    }
}

impl From<FfiSessionMode> for SessionMode {
    fn from(v: FfiSessionMode) -> Self {
        match v {
            FfiSessionMode::Default => Self::Default,
            FfiSessionMode::Auto => Self::Auto,
            FfiSessionMode::Plan => Self::Plan,
            FfiSessionMode::AcceptEdits => Self::AcceptEdits,
            FfiSessionMode::FullAccess => Self::FullAccess,
            FfiSessionMode::Custom { name } => Self::Custom(name),
        }
    }
}

impl From<HostRouteMode> for FfiHostRouteMode {
    fn from(v: HostRouteMode) -> Self {
        match v {
            HostRouteMode::Auto => Self::Auto,
            HostRouteMode::SshTunnel => Self::SshTunnel,
            HostRouteMode::DirectOnly => Self::DirectOnly,
            HostRouteMode::RelayOnly => Self::RelayOnly,
        }
    }
}

impl From<FfiHostRouteMode> for HostRouteMode {
    fn from(v: FfiHostRouteMode) -> Self {
        match v {
            FfiHostRouteMode::Auto => Self::Auto,
            FfiHostRouteMode::SshTunnel => Self::SshTunnel,
            FfiHostRouteMode::DirectOnly => Self::DirectOnly,
            FfiHostRouteMode::RelayOnly => Self::RelayOnly,
        }
    }
}

impl From<HostConnectionState> for FfiConnectionState {
    fn from(v: HostConnectionState) -> Self {
        match v {
            HostConnectionState::Disconnected => Self::Disconnected,
            HostConnectionState::ConnectingDirect => Self::ConnectingDirect,
            HostConnectionState::ConnectingRelay => Self::ConnectingRelay,
            HostConnectionState::OnlineDirect => Self::OnlineDirect,
            HostConnectionState::OnlineRelay => Self::OnlineRelay,
        }
    }
}

impl From<FfiComposerDraftConfig> for orbit_protocol::ComposerDraftConfig {
    fn from(v: FfiComposerDraftConfig) -> Self {
        Self {
            provider: v.provider.map(Into::into),
            acp_agent_id: v.acp_agent_id,
            model: v.model,
            effort: v.effort.map(Into::into),
            fast_mode: v.fast_mode,
            mode: v.mode.map(Into::into),
        }
    }
}

impl From<orbit_protocol::ComposerDraftConfig> for FfiComposerDraftConfig {
    fn from(v: orbit_protocol::ComposerDraftConfig) -> Self {
        Self {
            provider: v.provider.map(Into::into),
            acp_agent_id: v.acp_agent_id,
            model: v.model,
            effort: v.effort.map(Into::into),
            fast_mode: v.fast_mode,
            mode: v.mode.map(Into::into),
        }
    }
}

impl From<orbit_protocol::ComposerDraftState> for FfiComposerDraftState {
    fn from(v: orbit_protocol::ComposerDraftState) -> Self {
        Self {
            scope_key: v.scope_key,
            text: v.text,
            config: v.config.map(Into::into),
            revision: v.revision,
            updated_at_ms: v.updated_at_ms,
            origin_client_id: v.origin_client_id,
        }
    }
}

pub(crate) struct BridgeSubscriber {
    pub(crate) foreign: Arc<dyn MobileCoreListener>,
}

impl CoreEventSubscriber for BridgeSubscriber {
    fn on_notification(&self, event: CoreNotification) {
        let mapped = match event {
            CoreNotification::FleetChanged { revision } => FfiCoreEvent::FleetChanged { revision },
            CoreNotification::HostChanged { revision, host_id } => {
                FfiCoreEvent::HostChanged { revision, host_id }
            }
            CoreNotification::TimelineChanged {
                revision,
                host_id,
                agent_id,
            } => FfiCoreEvent::TimelineChanged {
                revision,
                host_id,
                agent_id,
            },
            CoreNotification::GitChanged {
                revision,
                host_id,
                cwd,
            } => FfiCoreEvent::GitChanged {
                revision,
                host_id,
                cwd,
            },
            CoreNotification::TerminalChanged {
                revision,
                host_id,
                slot,
                ..
            } => FfiCoreEvent::TerminalChanged {
                revision,
                host_id,
                slot,
            },
            CoreNotification::ComposerDraftChanged {
                revision,
                host_id,
                scope_key,
            } => FfiCoreEvent::ComposerDraftChanged {
                revision,
                host_id,
                scope_key,
            },
            CoreNotification::UiPreferencesChanged { revision } => {
                FfiCoreEvent::UiPreferencesChanged { revision }
            }
        };
        self.foreign.on_core_event(mapped);
    }
}
