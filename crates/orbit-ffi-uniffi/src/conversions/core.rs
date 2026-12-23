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

ffi_from_struct!(ConversationSearchHit => FfiConversationSearchHit {
    host_id, host_name, agent_id, seq, role, title, project_name, snippet, updated_at_rfc3339
});
ffi_bi_enum!(ExportFormat <=> FfiExportFormat { Markdown, Json, Html });
ffi_from_struct!(FfiExportOptions => ExportOptions {
    format, include_thinking, include_tool_calls, include_timestamps
});
ffi_from_struct!(ExportedTranscript => FfiExportedTranscript {
    suggested_filename, mime_type, content, turn_count as u64, byte_len as u64
});
ffi_from_struct!(ExtractedCodeBlock => FfiExtractedCodeBlock {
    index as u64, turn_index as u64, language, preview, line_count as u64, code
});
ffi_bi_enum!(ProviderKind <=> FfiProviderKind {
    Antigravity, Codex, ClaudeCode, OpenCode, GeminiCli, CursorAgent,
    Copilot, Goose, Pi, Kimi, Cline, MistralVibe, Augment, Dsh, Acp
});
ffi_bi_enum!(AcpAgentSource <=> FfiAcpAgentSource { BuiltinCatalog, RemoteRegistry, Custom });
ffi_bi_struct!(AcpAgentSpec <=> FfiAcpAgentSpec {
    id, name, description, command, args, env, install_hint, homepage, version, source, enabled
});
impl From<AcpAgentAvailability> for FfiAcpAgentAvailability {
    fn from(v: AcpAgentAvailability) -> Self {
        Self {
            spec: v.spec.into(),
            installed: v.installed,
            resolved_path: v.resolved_path,
            available_models: v.available_models.into_iter().map(Into::into).collect(),
        }
    }
}
ffi_from_struct!(AcpProbeResult => FfiAcpProbeResult {
    agent_id, ok, protocol_version, server_name, server_version,
    capabilities_summary, auth_methods, latency_ms, error
});
ffi_bi_enum!(ReasoningEffort <=> FfiReasoningEffort { Off, Low, Medium, High, Xhigh, Max, Ultra });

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

ffi_bi_enum!(HostRouteMode <=> FfiHostRouteMode { Auto, SshTunnel, DirectOnly, RelayOnly });
ffi_from_enum!(HostConnectionState => FfiConnectionState {
    Disconnected, ConnectingDirect, ConnectingRelay, OnlineDirect, OnlineRelay
});
ffi_bi_struct!(orbit_protocol::ComposerDraftConfig <=> FfiComposerDraftConfig {
    opt provider, acp_agent_id, model, opt effort, fast_mode, opt mode
});
ffi_from_struct!(orbit_protocol::ComposerDraftState => FfiComposerDraftState {
    scope_key, text, opt config, revision, updated_at_ms, origin_client_id
});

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
