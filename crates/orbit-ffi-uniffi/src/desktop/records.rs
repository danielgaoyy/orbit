//! Typed UniFFI records and enums for the native desktop bridge (`--features desktop-ffi`).

use orbit_client_core::desktop_ops::{
    ExternalEditorInfo, ExternalEditorKind, LocalMachineInfo, SshHostItem, StagedAttachmentInfo,
};
use orbit_client_core::local_daemon::LocalDaemonSyncResult;

/// Request payload for `OrbitMobileCore::open_desktop`.
#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiDesktopOpenRequest {
    pub db_path: String,
    pub auto_discover_local_daemon: bool,
    pub master_key_bytes: Option<Vec<u8>>,
    pub require_exclusive_lock: bool,
    pub lock_retry_timeout_ms: Option<u32>,
    pub backup_seed_from: Option<String>,
    pub worker_threads: Option<u32>,
}

/// Chunk returned by pull-based [`crate::desktop::FfiTerminalByteStream::next_chunk`].
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiTerminalByteChunk {
    /// Raw PTY bytes (mapped to Swift `Data`). Empty when `closed == true`.
    pub bytes: Vec<u8>,
    /// `true` when the chunk represents a queue-overflow resync or daemon reconnect snapshot.
    /// Native terminal surfaces (`libghostty`) should emit full reset (`ESC c`) before feeding
    /// `bytes`.
    pub is_resync: bool,
    /// `true` when the stream has been closed/unsubscribed; callers should stop pulling.
    pub closed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiLocalMachineInfo {
    pub hostname: String,
    pub host_id: Option<String>,
    pub os_arch: String,
}

impl From<LocalMachineInfo> for FfiLocalMachineInfo {
    fn from(v: LocalMachineInfo) -> Self {
        Self {
            hostname: v.hostname,
            host_id: v.host_id,
            os_arch: v.os_arch,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSshHostItem {
    pub alias: String,
    pub host_name: String,
    pub user: Option<String>,
    pub port: Option<u16>,
    pub display_target: String,
}

impl From<SshHostItem> for FfiSshHostItem {
    fn from(v: SshHostItem) -> Self {
        Self {
            alias: v.alias,
            host_name: v.host_name,
            user: v.user,
            port: v.port,
            display_target: v.display_target,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiExternalEditorKind {
    Cursor,
    Zed,
    VsCode,
    Terminal,
    FileManager,
}

impl From<ExternalEditorKind> for FfiExternalEditorKind {
    fn from(v: ExternalEditorKind) -> Self {
        match v {
            ExternalEditorKind::Cursor => Self::Cursor,
            ExternalEditorKind::Zed => Self::Zed,
            ExternalEditorKind::VsCode => Self::VsCode,
            ExternalEditorKind::Terminal => Self::Terminal,
            ExternalEditorKind::FileManager => Self::FileManager,
        }
    }
}

impl From<FfiExternalEditorKind> for ExternalEditorKind {
    fn from(v: FfiExternalEditorKind) -> Self {
        match v {
            FfiExternalEditorKind::Cursor => Self::Cursor,
            FfiExternalEditorKind::Zed => Self::Zed,
            FfiExternalEditorKind::VsCode => Self::VsCode,
            FfiExternalEditorKind::Terminal => Self::Terminal,
            FfiExternalEditorKind::FileManager => Self::FileManager,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiExternalEditorInfo {
    pub kind: FfiExternalEditorKind,
    pub label: String,
    pub installed: bool,
}

impl From<ExternalEditorInfo> for FfiExternalEditorInfo {
    fn from(v: ExternalEditorInfo) -> Self {
        Self {
            kind: v.kind.into(),
            label: v.label,
            installed: v.installed,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiStagedAttachmentInfo {
    pub path: String,
    pub filename: String,
    pub size_bytes: u64,
}

impl From<StagedAttachmentInfo> for FfiStagedAttachmentInfo {
    fn from(v: StagedAttachmentInfo) -> Self {
        Self {
            path: v.path,
            filename: v.filename,
            size_bytes: v.size_bytes as u64,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiLocalDaemonSyncResult {
    pub status: String,
    pub daemon_version: Option<String>,
    pub source: String,
}

impl From<LocalDaemonSyncResult> for FfiLocalDaemonSyncResult {
    fn from(v: LocalDaemonSyncResult) -> Self {
        Self {
            status: v.status,
            daemon_version: v.daemon_version,
            source: v.source,
        }
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSshDaemonUpgradeResult {
    pub summary: String,
    pub upgraded_version: Option<String>,
    #[uniffi(default = None)]
    pub pair_uri: Option<String>,
}

impl std::fmt::Debug for FfiSshDaemonUpgradeResult {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("FfiSshDaemonUpgradeResult")
            .field("summary", &self.summary)
            .field("upgraded_version", &self.upgraded_version)
            .field("pair_uri", &self.pair_uri.as_ref().map(|_| "<redacted>"))
            .finish()
    }
}

/// Connection descriptor returned by [`crate::desktop::OrbitDesktopCore::open_term_relay`].
///
/// Security invariant (Invariant #4): `socket_path` and `auth_token_b64` MUST be passed to
/// `orbit term-relay` strictly via environment variables (`ORBIT_TERM_RELAY_SOCK` /
/// `ORBIT_TERM_RELAY_TOKEN`), NEVER interpolated into command strings or `argv`.
#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiTermRelaySession {
    pub relay_id: String,
    pub socket_path: String,
    pub auth_token_b64: String,
    pub orbit_cli_path: String,
}

impl std::fmt::Debug for FfiTermRelaySession {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("FfiTermRelaySession")
            .field("relay_id", &self.relay_id)
            .field("socket_path", &self.socket_path)
            .field("auth_token_b64", &"<redacted>")
            .field("orbit_cli_path", &self.orbit_cli_path)
            .finish()
    }
}
