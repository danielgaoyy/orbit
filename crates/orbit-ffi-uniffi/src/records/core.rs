#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum FfiOrbitError {
    #[error("{detail}")]
    Core { detail: String },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiConversationSearchHit {
    pub host_id: String,
    pub host_name: String,
    pub agent_id: String,
    pub seq: u64,
    pub role: String,
    pub title: String,
    pub project_name: String,
    pub snippet: String,
    pub updated_at_rfc3339: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiExportFormat {
    Markdown,
    Json,
    Html,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiExportOptions {
    pub format: FfiExportFormat,
    pub include_thinking: bool,
    pub include_tool_calls: bool,
    pub include_timestamps: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiExportedTranscript {
    pub suggested_filename: String,
    pub mime_type: String,
    pub content: String,
    pub turn_count: u64,
    pub byte_len: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiExtractedCodeBlock {
    pub index: u64,
    pub turn_index: u64,
    pub language: String,
    pub preview: String,
    pub line_count: u64,
    pub code: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiProviderKind {
    Antigravity,
    Codex,
    ClaudeCode,
    OpenCode,
    GeminiCli,
    CursorAgent,
    Copilot,
    Goose,
    Pi,
    Kimi,
    Cline,
    MistralVibe,
    Augment,
    Dsh,
    Acp,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiAcpAgentSource {
    BuiltinCatalog,
    RemoteRegistry,
    Custom,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAcpAgentSpec {
    pub id: String,
    pub name: String,
    pub description: String,
    pub command: String,
    pub args: Vec<String>,
    pub env: HashMap<String, String>,
    pub install_hint: Option<String>,
    pub homepage: Option<String>,
    pub version: Option<String>,
    pub source: FfiAcpAgentSource,
    pub enabled: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAcpAgentAvailability {
    pub spec: FfiAcpAgentSpec,
    pub installed: bool,
    pub resolved_path: Option<String>,
    pub available_models: Vec<FfiProviderModelSpec>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAcpProbeResult {
    pub agent_id: String,
    pub ok: bool,
    pub protocol_version: Option<String>,
    pub server_name: Option<String>,
    pub server_version: Option<String>,
    pub capabilities_summary: Vec<String>,
    pub auth_methods: Vec<String>,
    pub latency_ms: u64,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiReasoningEffort {
    Off,
    Low,
    Medium,
    High,
    Xhigh,
    Max,
    Ultra,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSessionMode {
    Default,
    Plan,
    AcceptEdits,
    FullAccess,
    Custom { name: String },
    Auto,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiHostRouteMode {
    Auto,
    SshTunnel,
    DirectOnly,
    RelayOnly,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiConnectionState {
    Disconnected,
    ConnectingDirect,
    ConnectingRelay,
    OnlineDirect,
    OnlineRelay,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum FfiCoreEvent {
    FleetChanged {
        revision: u64,
    },
    HostChanged {
        revision: u64,
        host_id: String,
    },
    TimelineChanged {
        revision: u64,
        host_id: String,
        agent_id: String,
    },
    GitChanged {
        revision: u64,
        host_id: String,
        cwd: String,
    },
    TerminalChanged {
        revision: u64,
        host_id: String,
        slot: u8,
    },
    ComposerDraftChanged {
        revision: u64,
        host_id: String,
        scope_key: String,
    },
    UiPreferencesChanged {
        revision: u64,
    },
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiComposerDraftConfig {
    pub provider: Option<FfiProviderKind>,
    pub acp_agent_id: Option<String>,
    pub model: Option<String>,
    pub effort: Option<FfiReasoningEffort>,
    pub fast_mode: Option<bool>,
    pub mode: Option<FfiSessionMode>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiComposerDraftState {
    pub scope_key: String,
    pub text: String,
    pub config: Option<FfiComposerDraftConfig>,
    pub revision: u64,
    pub updated_at_ms: i64,
    pub origin_client_id: Option<String>,
}

#[uniffi::export(with_foreign)]
pub trait MobileCoreListener: Send + Sync {
    fn on_core_event(&self, event: FfiCoreEvent);
}
