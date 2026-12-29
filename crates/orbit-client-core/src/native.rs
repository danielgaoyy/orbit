use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, RwLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::{HostConnectionState, HostRouteMode, SavedHostProfile};
use futures_util::{SinkExt, StreamExt};
use orbit_crypto::{ClientHandshake, PairingOffer, SecureChannel, decode_key_32};
use orbit_protocol::{HostInfo, PROTOCOL_VERSION, TerminalBinaryFrame, WireMessage};
use orbit_relay_transport::connect_relay_ws;
use orbit_store::{OrbitStore, StoreError};
use serde::{Deserialize, Serialize};
use tokio::sync::{broadcast, mpsc};
use tokio_tungstenite::{
    connect_async_with_config,
    tungstenite::{
        Error as WsError, Message,
        client::IntoClientRequest,
        handshake::client::Request as WsClientRequest,
        http::{HeaderValue, header::AUTHORIZATION},
        protocol::{WebSocketConfig, frame::coding::CloseCode},
    },
};
use uuid::Uuid;

use crate::desktop_ops::{SshTunnelGuard, spawn_ssh_local_tunnel};

pub use orbit_protocol::{
    DIRECT_BIN_MEDIA, E2EE_FRAME_MEDIA, E2EE_FRAME_TERMINAL, E2EE_FRAME_WIRE, E2EE_FRAME_WIRE_JSON,
    MediaBinaryFrame,
};

/// Raw direct WS frame discriminator when sending binary over unencrypted LAN/TLS WebSocket:
/// `0x00` = Zstd-compressed `WireMessage`, `0x01..=0x04` = `TerminalBinaryFrame` opcodes!
pub const DIRECT_BIN_ZSTD_WIRE: u8 = 0x00;

const DIRECT_WS_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const IS_MOBILE_TARGET: bool = cfg!(any(
    target_os = "ios",
    target_os = "android",
    target_env = "ohos"
));
const DESKTOP_SSH_SUPPORTED: bool = cfg!(all(
    any(target_os = "macos", target_os = "linux"),
    not(target_env = "ohos")
));
const SESSION_PING_INTERVAL: Duration = if IS_MOBILE_TARGET {
    Duration::from_secs(25)
} else {
    Duration::from_secs(10)
};
const SESSION_LIVENESS_TIMEOUT: Duration = if IS_MOBILE_TARGET {
    Duration::from_secs(65)
} else {
    Duration::from_secs(35)
};
const AUTO_DIRECT_HEAD_START: Duration = Duration::from_millis(220);
const RELAY_CANDIDATE_STAGGER: Duration = Duration::from_millis(1000);
const MAX_RELAY_DIAL_CANDIDATES: usize = 3;

/// Connection tuning options for `connect_smart_with_options`.
#[derive(Debug, Clone, Default)]
pub struct ConnectSmartOptions {
    /// When true (cellular bearer or cached last-route was Relay), race Relay immediately
    /// in parallel with Direct (`0ms` head-start) instead of waiting `220ms` for LAN.
    pub prefer_relay_immediately: bool,
    /// Shared flag reflecting mobile app background state so idle keepalive pings pause
    /// cleanly while the app is suspended.
    pub app_in_background: Option<Arc<AtomicBool>>,
}

#[derive(Debug, Clone)]
#[allow(clippy::large_enum_variant)]
pub enum ClientInboundEvent {
    Wire(WireMessage),
    Terminal(TerminalBinaryFrame),
    Disconnected,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum OutboxSendError {
    EncodeFailed,
    TransportFailed,
}

#[derive(Debug)]
#[allow(clippy::large_enum_variant)]
pub(crate) enum OutboundPayload {
    Wire(WireMessage),
    Terminal(TerminalBinaryFrame),
    ConfirmedWire(
        WireMessage,
        tokio::sync::oneshot::Sender<Result<(), OutboxSendError>>,
    ),
}

type WireReceipt = Option<tokio::sync::oneshot::Sender<Result<(), OutboxSendError>>>;
type CiphertextWrite = (Vec<u8>, WireReceipt);

#[allow(clippy::large_enum_variant)]
enum OutboundFrame {
    Wire(WireMessage),
    Terminal(TerminalBinaryFrame),
}

impl OutboundPayload {
    fn into_parts(self) -> (OutboundFrame, WireReceipt) {
        match self {
            Self::Wire(w) => (OutboundFrame::Wire(w), None),
            Self::Terminal(t) => (OutboundFrame::Terminal(t), None),
            Self::ConfirmedWire(w, receipt) => (OutboundFrame::Wire(w), Some(receipt)),
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ClientCoreError {
    #[error("crypto error: {0}")]
    Crypto(#[from] orbit_crypto::CryptoError),
    #[error("protocol error: {0}")]
    Protocol(#[from] orbit_protocol::ProtocolError),
    #[error("store error: {0}")]
    Store(#[from] StoreError),
    #[error("cloud sync error: {0}")]
    CloudSync(#[from] crate::cloud_sync::CloudSyncError),
    #[error("websocket error: {0}")]
    Ws(Box<tokio_tungstenite::tungstenite::Error>),
    #[error("relay transport error: {0}")]
    RelayTransport(#[from] orbit_relay_transport::RelayTransportError),
    #[error("connection handshake failed: {0}")]
    Handshake(String),
    #[error("authentication failed: {0}")]
    Unauthorized(String),
    #[error("host identity mismatch (expected {expected}, got {actual})")]
    HostIdentityMismatch { expected: String, actual: String },
    #[error("no reachable direct endpoint, SSH tunnel, or relay configured")]
    Unreachable,
    #[error("channel closed")]
    ChannelClosed,
    #[error("lock poisoned")]
    LockPoisoned,
    #[error("{0}")]
    Transport(String),
}

impl From<orbit_os_ipc::IpcError> for ClientCoreError {
    fn from(err: orbit_os_ipc::IpcError) -> Self {
        if err.is_auth_error() {
            Self::Unauthorized(err.to_string())
        } else {
            match err {
                orbit_os_ipc::IpcError::HandshakeTimeout => Self::Handshake(err.to_string()),
                orbit_os_ipc::IpcError::Protocol(p) => Self::Protocol(p),
                other => Self::Transport(other.to_string()),
            }
        }
    }
}

impl ClientCoreError {
    /// Returns `true` when opening the client database failed because another Orbit process holds
    /// its exclusive advisory lock.
    pub fn is_database_locked(&self) -> bool {
        matches!(self, Self::Store(err) if err.is_database_locked())
    }

    /// Returns `true` when opening an encrypted database failed because no master key was supplied.
    pub fn is_master_key_required(&self) -> bool {
        matches!(self, Self::Store(err) if err.is_master_key_required())
    }

    /// Returns `true` when online backup seeding from a legacy source database failed.
    pub fn is_seed_failed(&self) -> bool {
        matches!(self, Self::Store(err) if err.is_seed_failed())
    }

    /// Returns `true` when the connection failed due to missing, invalid, or rejected
    /// `pairing_secret` authentication (Direct WS 401/403 or Relay E2EE `Noise_NKpsk0`).
    pub fn is_auth_error(&self) -> bool {
        matches!(
            self,
            Self::Unauthorized(_)
                | Self::Crypto(
                    orbit_crypto::CryptoError::InvalidPairingSecret
                        | orbit_crypto::CryptoError::AuthenticationFailed
                )
        ) || matches!(
            self,
            Self::Ws(ws_err)
                if matches!(ws_err.as_ref(), WsError::Http(resp) if matches!(resp.status().as_u16(), 401 | 403))
        )
    }
}

impl From<tokio_tungstenite::tungstenite::Error> for ClientCoreError {
    fn from(e: tokio_tungstenite::tungstenite::Error) -> Self {
        Self::Ws(Box::new(e))
    }
}

struct NativeWireRpcWaiter {
    matcher: Box<dyn FnMut(&WireMessage) -> bool + Send>,
    raw_rpc_error: bool,
    tx: tokio::sync::oneshot::Sender<Result<WireMessage, ClientCoreError>>,
}

#[derive(Default)]
struct NativeWireRpcMux {
    waiters: HashMap<Uuid, NativeWireRpcWaiter>,
}

impl NativeWireRpcMux {
    fn register<F>(
        &mut self,
        request_id: Uuid,
        raw_rpc_error: bool,
        matcher: F,
    ) -> tokio::sync::oneshot::Receiver<Result<WireMessage, ClientCoreError>>
    where
        F: FnMut(&WireMessage) -> bool + Send + 'static,
    {
        let (tx, rx) = tokio::sync::oneshot::channel();
        self.waiters.insert(
            request_id,
            NativeWireRpcWaiter {
                matcher: Box::new(matcher),
                raw_rpc_error,
                tx,
            },
        );
        rx
    }

    fn remove(&mut self, request_id: &Uuid) {
        self.waiters.remove(request_id);
    }

    fn try_resolve(&mut self, wire: &WireMessage) {
        if self.waiters.is_empty() {
            return;
        }
        if let WireMessage::RpcError {
            request_id: Some(rid),
            code,
            message,
        } = wire
            && let Some(waiter) = self.waiters.remove(rid)
        {
            if waiter.raw_rpc_error {
                let _ = waiter.tx.send(Ok(wire.clone()));
            } else {
                let _ = waiter.tx.send(Err(ClientCoreError::Transport(format!(
                    "[{code}] {message}"
                ))));
            }
            return;
        }
        let matched_id = self
            .waiters
            .iter_mut()
            .find_map(|(&req_id, waiter)| (waiter.matcher)(wire).then_some(req_id));
        if let Some(req_id) = matched_id
            && let Some(waiter) = self.waiters.remove(&req_id)
        {
            let _ = waiter.tx.send(Ok(wire.clone()));
        }
    }

    fn fail_all(&mut self, err_msg: Option<&str>) {
        for (_, waiter) in self.waiters.drain() {
            let err = match err_msg {
                Some(msg) => ClientCoreError::Transport(msg.to_string()),
                None => ClientCoreError::ChannelClosed,
            };
            let _ = waiter.tx.send(Err(err));
        }
    }
}

/// Isolated inbound delivery bus separating control `WireMessage` traffic, correlated RPC
/// oneshot waiters, binary media range waiters, and high-frequency PTY `TerminalBinaryFrame` traffic
/// so PTY or media bursts can never lag or fail control messages or in-flight RPCs.
type MediaMuxMap = Arc<
    std::sync::Mutex<
        HashMap<Uuid, tokio::sync::oneshot::Sender<Result<MediaBinaryFrame, (String, String)>>>,
    >,
>;

#[derive(Clone)]
struct SessionInboundBus {
    wire_events_tx: broadcast::Sender<ClientInboundEvent>,
    terminal_tx: broadcast::Sender<TerminalBinaryFrame>,
    events_tx: broadcast::Sender<ClientInboundEvent>,
    rpc_mux: Arc<std::sync::Mutex<NativeWireRpcMux>>,
    media_mux: MediaMuxMap,
}

impl SessionInboundBus {
    fn new(capacity: usize) -> Self {
        let (wire_events_tx, _) = broadcast::channel(capacity);
        let (terminal_tx, _) = broadcast::channel(capacity);
        let (events_tx, _) = broadcast::channel(capacity);
        Self {
            wire_events_tx,
            terminal_tx,
            events_tx,
            rpc_mux: Arc::new(std::sync::Mutex::new(NativeWireRpcMux::default())),
            media_mux: Arc::new(std::sync::Mutex::new(HashMap::new())),
        }
    }

    fn deliver_wire(&self, wire: WireMessage) {
        if let WireMessage::RpcError {
            request_id: Some(req_id),
            ref code,
            ref message,
        } = wire
            && let Ok(mut mux) = self.media_mux.lock()
            && let Some(tx) = mux.remove(&req_id)
        {
            let _ = tx.send(Err((code.clone(), message.clone())));
        }
        if let Ok(mut mux) = self.rpc_mux.lock() {
            mux.try_resolve(&wire);
        }
        let has_wire_sub = self.wire_events_tx.receiver_count() > 0;
        let has_legacy_sub = self.events_tx.receiver_count() > 0;
        if has_wire_sub && has_legacy_sub {
            let _ = self.events_tx.send(ClientInboundEvent::Wire(wire.clone()));
            let _ = self.wire_events_tx.send(ClientInboundEvent::Wire(wire));
        } else if has_wire_sub {
            let _ = self.wire_events_tx.send(ClientInboundEvent::Wire(wire));
        } else if has_legacy_sub {
            let _ = self.events_tx.send(ClientInboundEvent::Wire(wire));
        }
    }

    fn deliver_media(&self, frame: MediaBinaryFrame) {
        if let Ok(mut mux) = self.media_mux.lock()
            && let Some(tx) = mux.remove(&frame.request_id)
        {
            let _ = tx.send(Ok(frame));
        }
    }

    fn deliver_terminal(&self, term: TerminalBinaryFrame) {
        let has_term_sub = self.terminal_tx.receiver_count() > 0;
        let has_legacy_sub = self.events_tx.receiver_count() > 0;
        if has_term_sub && has_legacy_sub {
            let _ = self
                .events_tx
                .send(ClientInboundEvent::Terminal(term.clone()));
            let _ = self.terminal_tx.send(term);
        } else if has_term_sub {
            let _ = self.terminal_tx.send(term);
        } else if has_legacy_sub {
            let _ = self.events_tx.send(ClientInboundEvent::Terminal(term));
        }
    }

    fn deliver_disconnected(&self) {
        if let Ok(mut mux) = self.rpc_mux.lock() {
            mux.fail_all(None);
        }
        if let Ok(mut media) = self.media_mux.lock() {
            for (_, tx) in media.drain() {
                let _ = tx.send(Err((
                    "disconnected".to_string(),
                    "host disconnected".to_string(),
                )));
            }
        }
        if self.wire_events_tx.receiver_count() > 0 {
            let _ = self.wire_events_tx.send(ClientInboundEvent::Disconnected);
        }
        if self.events_tx.receiver_count() > 0 {
            let _ = self.events_tx.send(ClientInboundEvent::Disconnected);
        }
    }
}

struct SessionShutdownGuard {
    shutdown_tx: tokio::sync::watch::Sender<bool>,
}

impl SessionShutdownGuard {
    fn new(shutdown_tx: tokio::sync::watch::Sender<bool>) -> Self {
        Self { shutdown_tx }
    }

    fn close(&self) {
        let _ = self.shutdown_tx.send_replace(true);
    }

    fn is_closed(&self) -> bool {
        *self.shutdown_tx.borrow()
    }
}

impl Drop for SessionShutdownGuard {
    fn drop(&mut self) {
        let _ = self.shutdown_tx.send_replace(true);
    }
}

/// Live bidirectional connection to one Orbit Host (Direct WS, SSH Tunnel WS, or Noise E2EE over Relay).
#[derive(Clone)]
pub struct HostSessionHandle {
    pub mode: HostConnectionState,
    pub via_ssh_tunnel: bool,
    pub welcome_host: Option<HostInfo>,
    // Only set after the original host key and pairing secret authenticated
    // a session through a discovered successor.
    pub(crate) recovered_relay: Option<String>,
    out_tx: mpsc::Sender<OutboundPayload>,
    bus: SessionInboundBus,
    shutdown_guard: Option<Arc<SessionShutdownGuard>>,
    fleet_workspace_mirror: Option<Arc<OrbitStore>>,
    _ssh_tunnel: Option<Arc<SshTunnelGuard>>,
}

impl HostSessionHandle {
    #[cfg(test)]
    pub(crate) fn new_test_channel() -> (Self, mpsc::Receiver<OutboundPayload>) {
        let (out_tx, out_rx) = mpsc::channel(32);
        let (shutdown_tx, _shutdown_rx) = tokio::sync::watch::channel(false);
        let handle = Self {
            mode: HostConnectionState::OnlineDirect,
            via_ssh_tunnel: false,
            welcome_host: None,
            recovered_relay: None,
            out_tx,
            bus: SessionInboundBus::new(16),
            shutdown_guard: Some(Arc::new(SessionShutdownGuard::new(shutdown_tx))),
            fleet_workspace_mirror: None,
            _ssh_tunnel: None,
        };
        (handle, out_rx)
    }

    pub(crate) fn is_alive(&self) -> bool {
        !self.out_tx.is_closed()
            && self
                .shutdown_guard
                .as_ref()
                .is_none_or(|guard| !guard.is_closed())
    }

    pub(crate) fn close_gracefully(&self) {
        if let Some(ref guard) = self.shutdown_guard {
            guard.close();
        }
    }

    pub(crate) fn send_cancel_media_stream_nonblocking(&self, stream_id: u64) {
        if stream_id == 0 {
            return;
        }
        let _ = self
            .out_tx
            .try_send(OutboundPayload::Wire(WireMessage::CancelMediaStream {
                stream_id,
            }));
    }

    #[cfg(test)]
    pub(crate) fn inject_test_wire(&self, msg: WireMessage) {
        self.bus.deliver_wire(msg);
    }

    #[cfg(test)]
    pub(crate) fn inject_test_terminal(&self, frame: TerminalBinaryFrame) {
        self.bus.deliver_terminal(frame);
    }

    #[cfg(test)]
    pub(crate) fn inject_test_disconnected(&self) {
        self.bus.deliver_disconnected();
    }

    pub fn subscribe(&self) -> broadcast::Receiver<ClientInboundEvent> {
        self.bus.events_tx.subscribe()
    }

    /// Dispatch a `WireMessage::ReadMediaRange` request and await its zero-Base64 binary
    /// [`MediaBinaryFrame`] reply (or correlated `RpcError`).
    pub async fn request_media_range(
        &self,
        msg: WireMessage,
        request_id: Uuid,
        timeout: Duration,
    ) -> Result<MediaBinaryFrame, (String, String)> {
        struct MediaWaiterCleanup {
            mux: MediaMuxMap,
            request_id: Uuid,
        }
        impl Drop for MediaWaiterCleanup {
            fn drop(&mut self) {
                if let Ok(mut guard) = self.mux.lock() {
                    guard.remove(&self.request_id);
                }
            }
        }

        let (tx, rx) = tokio::sync::oneshot::channel();
        {
            let mut guard = self
                .bus
                .media_mux
                .lock()
                .map_err(|_| ("internal".to_string(), "media mux poisoned".to_string()))?;
            guard.insert(request_id, tx);
        }
        let _cleanup = MediaWaiterCleanup {
            mux: Arc::clone(&self.bus.media_mux),
            request_id,
        };
        if let Err(err) = self.send_wire(msg).await {
            return Err(("send_failed".to_string(), err.to_string()));
        }
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => Err((
                "disconnected".to_string(),
                "media channel closed".to_string(),
            )),
            Err(_) => Err(("timeout".to_string(), "media range timed out".to_string())),
        }
    }

    /// Subscribe strictly to control `WireMessage` and `Disconnected` events (isolated from
    /// high-frequency PTY `TerminalBinaryFrame` bursts).
    pub(crate) fn subscribe_wire(&self) -> broadcast::Receiver<ClientInboundEvent> {
        self.bus.wire_events_tx.subscribe()
    }

    /// Subscribe strictly to PTY `TerminalBinaryFrame` traffic.
    pub(crate) fn subscribe_terminal(&self) -> broadcast::Receiver<TerminalBinaryFrame> {
        self.bus.terminal_tx.subscribe()
    }

    /// Immediately fail all in-flight `request_by_id` / `request_voice` RPC waiters on this handle.
    pub(crate) fn fail_pending_rpcs(&self, reason: &str) {
        if let Ok(mut mux) = self.bus.rpc_mux.lock() {
            mux.fail_all(Some(reason));
        }
    }

    pub async fn send_wire(&self, msg: WireMessage) -> Result<(), ClientCoreError> {
        self.out_tx
            .send(OutboundPayload::Wire(msg))
            .await
            .map_err(|_| ClientCoreError::ChannelClosed)
    }

    /// Attempts a non-blocking send on the outbound channel; returns `Some(msg)` only if the
    /// channel is currently full so the caller can fall back to an async task.
    pub(crate) fn try_send_wire_or_return_if_full(&self, msg: WireMessage) -> Option<WireMessage> {
        match self.out_tx.try_send(OutboundPayload::Wire(msg)) {
            Ok(()) | Err(mpsc::error::TrySendError::Closed(_)) => None,
            Err(mpsc::error::TrySendError::Full(OutboundPayload::Wire(msg))) => Some(msg),
            Err(mpsc::error::TrySendError::Full(_)) => None,
        }
    }

    pub(crate) async fn reserve_wire_permit(
        &self,
    ) -> Result<mpsc::OwnedPermit<OutboundPayload>, ClientCoreError> {
        self.out_tx
            .clone()
            .reserve_owned()
            .await
            .map_err(|_| ClientCoreError::ChannelClosed)
    }

    pub(crate) fn is_closed(&self) -> bool {
        self.out_tx.is_closed()
    }

    pub(crate) fn same_channel(&self, other: &Self) -> bool {
        self.out_tx.same_channel(&other.out_tx)
    }

    pub(crate) async fn send_wire_confirmed(
        &self,
        msg: WireMessage,
    ) -> Result<(), OutboxSendError> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        self.out_tx
            .send(OutboundPayload::ConfirmedWire(msg, tx))
            .await
            .map_err(|_| OutboxSendError::TransportFailed)?;
        match rx.await {
            Ok(res) => res,
            Err(_) => Err(OutboxSendError::TransportFailed),
        }
    }

    pub async fn send_terminal(&self, frame: TerminalBinaryFrame) -> Result<(), ClientCoreError> {
        self.out_tx
            .send(OutboundPayload::Terminal(frame))
            .await
            .map_err(|_| ClientCoreError::ChannelClosed)
    }

    /// Send one host-local voice request and preserve machine-readable fallback errors.
    /// Correlated directly via the session's `rpc_mux` (zero `broadcast::channel` cloning).
    pub async fn request_voice(&self, msg: WireMessage) -> Result<WireMessage, VoiceRpcError> {
        let (id, seconds) = match &msg {
            WireMessage::DownloadVoiceModel { request_id, .. } => (*request_id, 660),
            WireMessage::TranscribeVoiceAudio { request_id, .. }
            | WireMessage::SynthesizeVoiceSpeech { request_id, .. } => (*request_id, 270),
            WireMessage::GetVoiceConfig { request_id }
            | WireMessage::UpdateVoiceConfig { request_id, .. }
            | WireMessage::DeleteVoiceModel { request_id, .. }
            | WireMessage::ApproveVoicePermission { request_id, .. }
            | WireMessage::ParseVoiceTranscript { request_id, .. } => (*request_id, 30),
            _ => return Err(VoiceRpcError::unexpected()),
        };
        let rx = {
            let mut mux = self
                .bus
                .rpc_mux
                .lock()
                .map_err(|_| VoiceRpcError::transport("lock poisoned".into()))?;
            mux.register(id, true, move |reply| match reply {
                WireMessage::VoiceConfigState { request_id, .. }
                | WireMessage::VoiceTranscriptionResult { request_id, .. }
                | WireMessage::VoiceSpeechResult { request_id, .. }
                | WireMessage::VoicePermissionResult { request_id, .. } => *request_id == id,
                _ => false,
            })
        };
        let deadline = tokio::time::Instant::now() + Duration::from_secs(seconds);
        if let Err(err) = tokio::time::timeout_at(deadline, self.send_wire(msg))
            .await
            .map_err(|_| ClientCoreError::Handshake("rpc request timed out".into()))
            .and_then(|res| res)
        {
            if let Ok(mut mux) = self.bus.rpc_mux.lock() {
                mux.remove(&id);
            }
            return Err(VoiceRpcError::transport(err.to_string()));
        }
        let reply = match tokio::time::timeout_at(deadline, rx).await {
            Ok(Ok(Ok(wire))) => wire,
            Ok(Ok(Err(err))) => return Err(VoiceRpcError::transport(err.to_string())),
            Ok(Err(_)) => {
                return Err(VoiceRpcError::transport(
                    ClientCoreError::ChannelClosed.to_string(),
                ));
            }
            Err(_) => {
                if let Ok(mut mux) = self.bus.rpc_mux.lock() {
                    mux.remove(&id);
                }
                return Err(VoiceRpcError::transport("rpc request timed out".into()));
            }
        };
        match reply {
            WireMessage::RpcError { code, message, .. } => Err(VoiceRpcError { code, message }),
            other => Ok(other),
        }
    }

    /// Perform a correlated request/response RPC call with timeout.
    pub async fn request<F>(
        &self,
        msg: WireMessage,
        timeout: Duration,
        matcher: F,
    ) -> Result<WireMessage, ClientCoreError>
    where
        F: FnMut(&WireMessage) -> bool,
    {
        self.request_matching(msg, timeout, matcher, true).await
    }

    /// Scope errors to a request on a multiplexed host connection.
    pub async fn request_for<F>(
        &self,
        msg: WireMessage,
        timeout: Duration,
        correlation: Option<Uuid>,
        matcher: F,
    ) -> Result<WireMessage, ClientCoreError>
    where
        F: FnMut(&WireMessage) -> bool,
    {
        let mut rx = self.subscribe_wire();
        let deadline = tokio::time::Instant::now() + timeout;
        tokio::time::timeout_at(deadline, self.send_wire(msg))
            .await
            .map_err(|_| ClientCoreError::Handshake("rpc send timed out".into()))??;
        recv_correlated_wire(&mut rx, deadline, correlation, matcher).await
    }

    /// Perform a request correlated by `request_id`, converting `RpcError` into `Err`.
    /// Routes directly through the session's `rpc_mux` (zero `broadcast::channel` N+1 cloning
    /// and immune to PTY binary bursts).
    pub async fn request_by_id<F>(
        &self,
        request_id: Uuid,
        msg: WireMessage,
        timeout: Duration,
        is_reply: F,
    ) -> Result<WireMessage, ClientCoreError>
    where
        F: FnMut(&WireMessage) -> bool + Send + 'static,
    {
        self.request_by_id_inner(request_id, msg, timeout, false, is_reply)
            .await
    }

    /// Like [`Self::request_by_id`], but returns `WireMessage::RpcError` as `Ok(...)` so callers
    /// can inspect structured error codes such as `mesh_retired` or `unknown_request`.
    pub async fn request_by_id_raw<F>(
        &self,
        request_id: Uuid,
        msg: WireMessage,
        timeout: Duration,
        is_reply: F,
    ) -> Result<WireMessage, ClientCoreError>
    where
        F: FnMut(&WireMessage) -> bool + Send + 'static,
    {
        self.request_by_id_inner(request_id, msg, timeout, true, is_reply)
            .await
    }

    async fn request_by_id_inner<F>(
        &self,
        request_id: Uuid,
        msg: WireMessage,
        timeout: Duration,
        raw_rpc_error: bool,
        is_reply: F,
    ) -> Result<WireMessage, ClientCoreError>
    where
        F: FnMut(&WireMessage) -> bool + Send + 'static,
    {
        let rx = {
            let mut mux = self
                .bus
                .rpc_mux
                .lock()
                .map_err(|_| ClientCoreError::LockPoisoned)?;
            mux.register(request_id, raw_rpc_error, is_reply)
        };
        let deadline = tokio::time::Instant::now() + timeout;
        if let Err(err) = tokio::time::timeout_at(deadline, self.send_wire(msg))
            .await
            .map_err(|_| ClientCoreError::Handshake("rpc request timed out".into()))
            .and_then(|res| res)
        {
            if let Ok(mut mux) = self.bus.rpc_mux.lock() {
                mux.remove(&request_id);
            }
            return Err(err);
        }
        match tokio::time::timeout_at(deadline, rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => Err(ClientCoreError::ChannelClosed),
            Err(_) => {
                if let Ok(mut mux) = self.bus.rpc_mux.lock() {
                    mux.remove(&request_id);
                }
                Err(ClientCoreError::Handshake("rpc request timed out".into()))
            }
        }
    }

    async fn request_matching<F>(
        &self,
        msg: WireMessage,
        timeout: Duration,
        mut matcher: F,
        fail_on_unmatched_error: bool,
    ) -> Result<WireMessage, ClientCoreError>
    where
        F: FnMut(&WireMessage) -> bool,
    {
        let mut rx = self.subscribe_wire();
        let deadline = tokio::time::Instant::now() + timeout;
        tokio::time::timeout_at(deadline, self.send_wire(msg))
            .await
            .map_err(|_| ClientCoreError::Handshake("rpc request timed out".into()))??;

        loop {
            if tokio::time::Instant::now() >= deadline {
                return Err(ClientCoreError::Handshake("rpc request timed out".into()));
            }
            match tokio::time::timeout_at(deadline, rx.recv()).await {
                Ok(Ok(ClientInboundEvent::Wire(w))) => {
                    if matcher(&w) {
                        if let Some(ref store) = self.fleet_workspace_mirror
                            && let WireMessage::WorkspaceCreated { workspace, .. }
                            | WireMessage::WorkspaceUpdated { workspace } = &w
                        {
                            let _ = store.upsert_workspace(workspace);
                        }
                        return Ok(w);
                    }
                    if fail_on_unmatched_error
                        && let WireMessage::RpcError {
                            request_id: None,
                            code,
                            message,
                        } = &w
                    {
                        return Err(ClientCoreError::Handshake(format!("[{code}] {message}")));
                    }
                }
                Ok(Ok(ClientInboundEvent::Disconnected))
                | Ok(Err(tokio::sync::broadcast::error::RecvError::Closed)) => {
                    return Err(ClientCoreError::ChannelClosed);
                }
                Ok(Err(tokio::sync::broadcast::error::RecvError::Lagged(_))) => {
                    return Err(ClientCoreError::Handshake(
                        "inbound event stream lagged".into(),
                    ));
                }
                Err(_) => {
                    return Err(ClientCoreError::Handshake("rpc request timed out".into()));
                }
                _ => continue,
            }
        }
    }
}

async fn recv_correlated_wire<F>(
    rx: &mut broadcast::Receiver<ClientInboundEvent>,
    deadline: tokio::time::Instant,
    correlation: Option<Uuid>,
    mut matcher: F,
) -> Result<WireMessage, ClientCoreError>
where
    F: FnMut(&WireMessage) -> bool,
{
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(ClientCoreError::Handshake("rpc request timed out".into()));
        }
        match tokio::time::timeout(remaining, rx.recv()).await {
            Ok(Ok(ClientInboundEvent::Wire(w))) => {
                if matcher(&w) {
                    return Ok(w);
                }
                if let WireMessage::RpcError {
                    code,
                    message,
                    request_id,
                } = &w
                    && (correlation.is_none() || correlation == *request_id)
                {
                    return Err(ClientCoreError::Handshake(format!("[{code}] {message}")));
                }
            }
            Ok(Ok(ClientInboundEvent::Disconnected) | Err(broadcast::error::RecvError::Closed)) => {
                return Err(ClientCoreError::ChannelClosed);
            }
            Ok(Err(broadcast::error::RecvError::Lagged(_))) => {
                return Err(ClientCoreError::Handshake(
                    "inbound event stream lagged".into(),
                ));
            }
            Ok(Ok(_)) => continue,
            Err(_) => {
                return Err(ClientCoreError::Handshake("rpc request timed out".into()));
            }
        }
    }
}

/// Structured daemon/transport error exposed to voice clients.
#[derive(Debug, Clone, Serialize, Deserialize, thiserror::Error)]
#[error("[{code}] {message}")]
pub struct VoiceRpcError {
    pub code: String,
    pub message: String,
}

impl VoiceRpcError {
    pub(crate) fn transport(message: String) -> Self {
        Self {
            code: "voice_transport_error".into(),
            message,
        }
    }
    pub(crate) fn unexpected() -> Self {
        Self {
            code: "voice_protocol_error".into(),
            message: "unexpected voice RPC".into(),
        }
    }
}

fn unix_ms_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Build an authenticated WebSocket upgrade request carrying `Authorization: Bearer <pairing_secret>`.
pub fn build_authenticated_ws_request(
    ws_url: &str,
    pairing_secret: &str,
) -> Result<WsClientRequest, ClientCoreError> {
    let secret = pairing_secret.trim();
    if secret.is_empty() {
        return Err(ClientCoreError::Unauthorized(
            "missing pairing_secret for direct WebSocket authentication".into(),
        ));
    }
    let normalized_url = orbit_crypto::normalize_ws_endpoint(ws_url);
    let mut req = normalized_url.as_str().into_client_request()?;
    let header_val = HeaderValue::from_str(&format!("Bearer {secret}")).map_err(|e| {
        ClientCoreError::Unauthorized(format!("invalid pairing_secret header: {e}"))
    })?;
    req.headers_mut().insert(AUTHORIZATION, header_val);
    Ok(req)
}

/// Connect directly to an Orbit Daemon WebSocket endpoint with Bearer auth, Zstd compression & 10s Ping keepalive.
pub async fn connect_direct(
    ws_url: &str,
    pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_direct_with_host_id("", ws_url, pairing_secret, replica, None).await
}

/// Connect directly to the local Orbit Daemon over `orbit-os-ipc` (`$ORBIT_HOME/run/daemon.sock`
/// on macOS/Linux, `\\.\pipe\orbit-daemon-<sha256>` on Windows) using 1-RTT mutual `pairing_secret`
/// HMAC-SHA256 authentication and zero-Zstd / zero-JSON binary `TimelineBinaryFrame` streaming.
pub async fn connect_local_ipc_verified(
    expected_host_id: &str,
    orbit_home: &std::path::Path,
    pairing_secret: &str,
    mesh_id: Option<&str>,
    app_in_background: Option<Arc<AtomicBool>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    let secret = pairing_secret.trim();
    if secret.is_empty() {
        return Err(ClientCoreError::Unauthorized(
            "missing pairing_secret for local IPC authentication".into(),
        ));
    }
    let (mut ipc_reader, mut ipc_writer) =
        orbit_os_ipc::connect_authenticated(orbit_home, secret).await?;

    let hello = WireMessage::Hello {
        client_id: Uuid::new_v4().to_string(),
        client_name: "orbit-client-ipc-v3".into(),
        protocol_version: PROTOCOL_VERSION,
        supports_zstd: false,
        mesh_id: mesh_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned),
        mesh_hosts: None,
    };
    tokio::time::timeout(
        Duration::from_millis(2500),
        ipc_writer.write_frame(&orbit_os_ipc::IpcFrame::Wire(Box::new(hello))),
    )
    .await
    .map_err(|_| ClientCoreError::Handshake("timed out sending local IPC Hello".into()))??;

    let mut welcome_host: Option<HostInfo> = None;
    let welcome_deadline = tokio::time::Instant::now() + Duration::from_millis(2500);
    while welcome_host.is_none() {
        let remaining = welcome_deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(ClientCoreError::Handshake(
                "timed out waiting for local IPC Welcome".into(),
            ));
        }
        let next_frame = tokio::time::timeout(remaining, ipc_reader.read_frame())
            .await
            .map_err(|_| {
                ClientCoreError::Handshake("timed out waiting for local IPC Welcome".into())
            })??;
        match next_frame {
            Some(orbit_os_ipc::IpcFrame::Wire(wire)) => {
                if let WireMessage::Welcome { host } = *wire {
                    welcome_host = Some(*host);
                }
            }
            None => return Err(ClientCoreError::ChannelClosed),
            _ => {}
        }
    }

    if let Some(ref host_info) = welcome_host
        && !expected_host_id.is_empty()
        && host_info.host_id != expected_host_id
    {
        return Err(ClientCoreError::HostIdentityMismatch {
            expected: expected_host_id.to_string(),
            actual: host_info.host_id.clone(),
        });
    }

    let (out_tx, mut out_rx) = mpsc::channel::<OutboundPayload>(256);
    let bus = SessionInboundBus::new(4096);
    let (shutdown_tx, shutdown_rx) = tokio::sync::watch::channel(false);
    let shutdown_guard = Arc::new(SessionShutdownGuard::new(shutdown_tx.clone()));
    let last_rx_ms = Arc::new(AtomicU64::new(unix_ms_now()));

    let ping_tx = out_tx.clone();
    let mut ping_shutdown = shutdown_rx.clone();
    let ping_last_rx = Arc::clone(&last_rx_ms);
    let ping_bg = app_in_background.clone();
    let idle_threshold_ms = (SESSION_PING_INTERVAL.as_millis() as u64).saturating_mul(7) / 10;
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(SESSION_PING_INTERVAL);
        interval.tick().await;
        loop {
            tokio::select! {
                res = ping_shutdown.changed() => {
                    if res.is_err() || *ping_shutdown.borrow() {
                        break;
                    }
                }
                _ = interval.tick() => {
                    if ping_bg.as_ref().is_some_and(|f| f.load(Ordering::Relaxed)) {
                        continue;
                    }
                    let now = unix_ms_now();
                    if now.saturating_sub(ping_last_rx.load(Ordering::Relaxed)) < idle_threshold_ms {
                        continue;
                    }
                    if ping_tx
                        .send(OutboundPayload::Wire(WireMessage::Ping { ts_ms: now }))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
            }
        }
    });

    let write_bus = bus.clone();
    let writer_shutdown_tx = shutdown_tx.clone();
    let mut writer_shutdown_rx = shutdown_rx.clone();
    tokio::spawn(async move {
        loop {
            tokio::select! {
                res = writer_shutdown_rx.changed() => {
                    if res.is_err() || *writer_shutdown_rx.borrow() {
                        break;
                    }
                }
                maybe_item = out_rx.recv() => {
                    let Some(item) = maybe_item else { break; };
                    let (data, receipt) = item.into_parts();
                    let write_res = match data {
                        OutboundFrame::Wire(WireMessage::Ping { ts_ms }) => {
                            ipc_writer.write_frame(&orbit_os_ipc::IpcFrame::Ping(ts_ms)).await
                        }
                        OutboundFrame::Wire(w) => {
                            ipc_writer.write_frame(&orbit_os_ipc::IpcFrame::Wire(Box::new(w))).await
                        }
                        OutboundFrame::Terminal(t) => {
                            ipc_writer.write_frame(&orbit_os_ipc::IpcFrame::Terminal(t)).await
                        }
                    };
                    if let Err(err) = write_res {
                        if let Some(receipt) = receipt {
                            let kind = match err {
                                orbit_os_ipc::IpcError::Protocol(_) => OutboxSendError::EncodeFailed,
                                _ => OutboxSendError::TransportFailed,
                            };
                            let _ = receipt.send(Err(kind));
                        }
                        let _ = writer_shutdown_tx.send(true);
                        write_bus.deliver_disconnected();
                        break;
                    }
                    if let Some(receipt) = receipt {
                        let _ = receipt.send(Ok(()));
                    }
                }
            }
        }
    });

    let read_bus = bus.clone();
    let owned_host_id = expected_host_id.to_string();
    let reader_shutdown_tx = shutdown_tx;
    let mut reader_shutdown_rx = shutdown_rx;
    let reader_last_rx = last_rx_ms;
    let reader_bg = app_in_background;
    tokio::spawn(async move {
        loop {
            tokio::select! {
                res = reader_shutdown_rx.changed() => {
                    if res.is_err() || *reader_shutdown_rx.borrow() {
                        break;
                    }
                }
                timed = tokio::time::timeout(SESSION_LIVENESS_TIMEOUT, ipc_reader.read_frame()) => {
                    match timed {
                        Ok(Ok(Some(frame))) => {
                            reader_last_rx.store(unix_ms_now(), Ordering::Relaxed);
                            match frame {
                                orbit_os_ipc::IpcFrame::Wire(wire) => {
                                    read_bus.deliver_wire(*wire);
                                }
                                orbit_os_ipc::IpcFrame::TimelineBinary(tb) => {
                                    if let Some(wire) = tb.into_wire_message() {
                                        read_bus.deliver_wire(wire);
                                    }
                                }
                                orbit_os_ipc::IpcFrame::Media(media) => {
                                    read_bus.deliver_media(media);
                                }
                                orbit_os_ipc::IpcFrame::Terminal(term) => {
                                    read_bus.deliver_terminal(term);
                                }
                                orbit_os_ipc::IpcFrame::Pong(ts_ms) => {
                                    read_bus.deliver_wire(WireMessage::Pong { ts_ms });
                                }
                                orbit_os_ipc::IpcFrame::Ping(_) => {}
                            }
                        }
                        Ok(Ok(None)) | Ok(Err(_)) => break,
                        Err(_) => {
                            if reader_bg.as_ref().is_some_and(|f| f.load(Ordering::Relaxed)) {
                                continue;
                            }
                            tracing::warn!(
                                host_id = %owned_host_id,
                                "local OS IPC session liveness timeout; disconnecting"
                            );
                            break;
                        }
                    }
                }
            }
        }
        let _ = reader_shutdown_tx.send(true);
        read_bus.deliver_disconnected();
    });

    Ok(HostSessionHandle {
        mode: HostConnectionState::OnlineDirect,
        via_ssh_tunnel: false,
        welcome_host,
        recovered_relay: None,
        out_tx,
        bus,
        shutdown_guard: Some(shutdown_guard),
        fleet_workspace_mirror: None,
        _ssh_tunnel: None,
    })
}

/// Connect directly to an Orbit Daemon WebSocket endpoint and verify `Welcome.host_id` matches `expected_host_id`.
pub async fn connect_direct_verified(
    expected_host_id: &str,
    ws_url: &str,
    pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_direct_with_host_id(expected_host_id, ws_url, pairing_secret, replica, None).await
}

async fn connect_direct_with_host_id(
    host_id: &str,
    ws_url: &str,
    pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
    ssh_tunnel: Option<Arc<SshTunnelGuard>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_direct_with_mesh_and_timeouts(
        host_id,
        ws_url,
        pairing_secret,
        replica,
        ssh_tunnel,
        None,
        DIRECT_WS_CONNECT_TIMEOUT,
        SESSION_PING_INTERVAL,
        SESSION_LIVENESS_TIMEOUT,
        None,
    )
    .await
}

async fn connect_direct_with_mesh_and_id(
    host_id: &str,
    ws_url: &str,
    pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
    ssh_tunnel: Option<Arc<SshTunnelGuard>>,
    mesh_id: Option<&str>,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_direct_with_mesh_and_timeouts(
        host_id,
        ws_url,
        pairing_secret,
        replica,
        ssh_tunnel,
        mesh_id,
        DIRECT_WS_CONNECT_TIMEOUT,
        SESSION_PING_INTERVAL,
        SESSION_LIVENESS_TIMEOUT,
        None,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn connect_direct_with_mesh_and_bg(
    host_id: &str,
    ws_url: &str,
    pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
    ssh_tunnel: Option<Arc<SshTunnelGuard>>,
    mesh_id: Option<&str>,
    app_in_background: Option<Arc<AtomicBool>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_direct_with_mesh_and_timeouts(
        host_id,
        ws_url,
        pairing_secret,
        replica,
        ssh_tunnel,
        mesh_id,
        DIRECT_WS_CONNECT_TIMEOUT,
        SESSION_PING_INTERVAL,
        SESSION_LIVENESS_TIMEOUT,
        app_in_background,
    )
    .await
}

#[cfg_attr(not(test), allow(dead_code))]
#[allow(clippy::too_many_arguments)]
async fn connect_direct_with_host_id_and_timeouts(
    host_id: &str,
    ws_url: &str,
    pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
    ssh_tunnel: Option<Arc<SshTunnelGuard>>,
    connect_timeout: Duration,
    ping_interval: Duration,
    liveness_timeout: Duration,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_direct_with_mesh_and_timeouts(
        host_id,
        ws_url,
        pairing_secret,
        replica,
        ssh_tunnel,
        None,
        connect_timeout,
        ping_interval,
        liveness_timeout,
        None,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn connect_direct_with_mesh_and_timeouts(
    host_id: &str,
    ws_url: &str,
    pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
    ssh_tunnel: Option<Arc<SshTunnelGuard>>,
    mesh_id: Option<&str>,
    connect_timeout: Duration,
    ping_interval: Duration,
    liveness_timeout: Duration,
    app_in_background: Option<Arc<AtomicBool>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    let req = build_authenticated_ws_request(ws_url, pairing_secret)?;
    let mut ws_cfg = WebSocketConfig::default();
    ws_cfg.max_frame_size = Some(orbit_protocol::MAX_WS_FRAME_BYTES);
    ws_cfg.max_message_size = Some(orbit_protocol::MAX_WS_FRAME_BYTES);
    let (ws_stream, _) = tokio::time::timeout(
        connect_timeout,
        connect_async_with_config(req, Some(ws_cfg), true),
    )
    .await
    .map_err(|_| ClientCoreError::Handshake("direct WebSocket connection timed out".into()))??;
    let (mut sink, mut stream) = ws_stream.split();

    let hello = WireMessage::Hello {
        client_id: Uuid::new_v4().to_string(),
        client_name: "orbit-client".into(),
        protocol_version: PROTOCOL_VERSION,
        supports_zstd: true,
        mesh_id: mesh_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned),
        mesh_hosts: None,
    };
    let hello_json = hello
        .to_json_string()
        .map_err(orbit_protocol::ProtocolError::from)?;
    tokio::time::timeout(
        Duration::from_millis(2500),
        sink.send(Message::Text(hello_json.into())),
    )
    .await
    .map_err(|_| ClientCoreError::Handshake("timed out sending daemon Hello".into()))??;

    // Verify `WireMessage::Welcome` BEFORE syncing any state so two users sharing a machine
    // can NEVER cross-connect or contaminate each other's local session replica!
    let mut welcome_host: Option<HostInfo> = None;
    let welcome_deadline = tokio::time::Instant::now() + Duration::from_millis(2500);
    while welcome_host.is_none() {
        let remaining = welcome_deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(ClientCoreError::Handshake(
                "timed out waiting for daemon Welcome".into(),
            ));
        }
        let next_msg = tokio::time::timeout(remaining, stream.next())
            .await
            .map_err(|_| {
                ClientCoreError::Handshake("timed out waiting for daemon Welcome".into())
            })?;
        match next_msg {
            Some(Ok(Message::Text(txt))) => {
                if let Ok(WireMessage::Welcome { host }) = WireMessage::from_json_str(&txt) {
                    welcome_host = Some(*host);
                }
            }
            Some(Ok(Message::Binary(bin))) if !bin.is_empty() && bin[0] == DIRECT_BIN_ZSTD_WIRE => {
                if let Ok(WireMessage::Welcome { host }) = WireMessage::decode_zstd(&bin[1..]) {
                    welcome_host = Some(*host);
                }
            }
            Some(Ok(Message::Close(_))) | None => {
                return Err(ClientCoreError::ChannelClosed);
            }
            Some(Err(e)) => return Err(e.into()),
            _ => {}
        }
    }

    if let Some(ref host_info) = welcome_host
        && !host_id.is_empty()
        && host_info.host_id != host_id
    {
        let _ = sink.close().await;
        return Err(ClientCoreError::HostIdentityMismatch {
            expected: host_id.to_string(),
            actual: host_info.host_id.clone(),
        });
    }

    let (out_tx, mut out_rx) = mpsc::channel::<OutboundPayload>(256);
    let bus = SessionInboundBus::new(4096);
    let (shutdown_tx, shutdown_rx) = tokio::sync::watch::channel(false);
    let shutdown_guard = Arc::new(SessionShutdownGuard::new(shutdown_tx.clone()));
    let last_rx_ms = Arc::new(AtomicU64::new(unix_ms_now()));
    let _ = replica;

    // Idle-only, background-aware WebSocket Ping keepalive so NAT/tunnels stay alive without
    // waking mobile radios while backgrounded or when inbound traffic is already flowing.
    let ping_tx = out_tx.clone();
    let mut ping_shutdown = shutdown_rx.clone();
    let ping_last_rx = Arc::clone(&last_rx_ms);
    let ping_bg = app_in_background.clone();
    let idle_threshold_ms = (ping_interval.as_millis() as u64).saturating_mul(7) / 10;
    tokio::spawn(async move {
        let _ = ping_tx
            .send(OutboundPayload::Wire(WireMessage::Ping {
                ts_ms: unix_ms_now(),
            }))
            .await;
        let mut interval = tokio::time::interval(ping_interval);
        interval.tick().await;
        loop {
            tokio::select! {
                res = ping_shutdown.changed() => {
                    if res.is_err() || *ping_shutdown.borrow() {
                        break;
                    }
                }
                _ = interval.tick() => {
                    if ping_bg.as_ref().is_some_and(|f| f.load(Ordering::Relaxed)) {
                        continue;
                    }
                    let now = unix_ms_now();
                    if now.saturating_sub(ping_last_rx.load(Ordering::Relaxed)) < idle_threshold_ms {
                        continue;
                    }
                    if ping_tx
                        .send(OutboundPayload::Wire(WireMessage::Ping {
                            ts_ms: now,
                        }))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
            }
        }
    });

    let write_bus = bus.clone();
    let tunnel_keep_writer = ssh_tunnel.clone();
    let writer_shutdown_tx = shutdown_tx.clone();
    let mut writer_shutdown_rx = shutdown_rx.clone();
    tokio::spawn(async move {
        let _hold = tunnel_keep_writer;
        loop {
            tokio::select! {
                res = writer_shutdown_rx.changed() => {
                    if res.is_err() || *writer_shutdown_rx.borrow() {
                        break;
                    }
                }
                maybe_item = out_rx.recv() => {
                    let Some(item) = maybe_item else { break; };
                    let (data, receipt) = item.into_parts();
                    let ws_msg = match data {
                        OutboundFrame::Wire(w) => {
                            match w.encode_zstd_prefixed(3, DIRECT_BIN_ZSTD_WIRE) {
                                Ok(framed) => Message::Binary(framed.into()),
                                Err(_) => {
                                    if let Some(receipt) = receipt {
                                        let _ = receipt.send(Err(OutboxSendError::EncodeFailed));
                                    }
                                    continue;
                                }
                            }
                        }
                        OutboundFrame::Terminal(t) => Message::Binary(t.encode().into()),
                    };
                    if sink.send(ws_msg).await.is_err() {
                        if let Some(receipt) = receipt {
                            let _ = receipt.send(Err(OutboxSendError::TransportFailed));
                        }
                        let _ = writer_shutdown_tx.send(true);
                        write_bus.deliver_disconnected();
                        break;
                    }
                    if let Some(receipt) = receipt {
                        let _ = receipt.send(Ok(()));
                    }
                }
            }
        }
        let _ = tokio::time::timeout(Duration::from_millis(150), sink.close()).await;
    });

    let read_bus = bus.clone();
    let owned_host_id = host_id.to_string();
    let tunnel_keep_reader = ssh_tunnel.clone();
    let reader_shutdown_tx = shutdown_tx.clone();
    let mut reader_shutdown_rx = shutdown_rx;
    let reader_last_rx = last_rx_ms;
    let reader_bg = app_in_background;
    tokio::spawn(async move {
        let _hold = tunnel_keep_reader;
        loop {
            tokio::select! {
                res = reader_shutdown_rx.changed() => {
                    if res.is_err() || *reader_shutdown_rx.borrow() {
                        break;
                    }
                }
                timed = tokio::time::timeout(liveness_timeout, stream.next()) => {
                    match timed {
                        Ok(Some(Ok(msg))) => {
                            reader_last_rx.store(unix_ms_now(), Ordering::Relaxed);
                            match msg {
                            Message::Text(txt) => match WireMessage::from_json_str(&txt) {
                                Ok(wire) => {
                                    read_bus.deliver_wire(wire);
                                }
                                Err(err) => {
                                    tracing::warn!(host_id = %owned_host_id, error = %err, bytes = txt.len(), "failed to decode direct JSON wire message");
                                }
                            },
                            Message::Binary(bin) if !bin.is_empty() => {
                                if bin[0] == DIRECT_BIN_ZSTD_WIRE {
                                    let compressed_len = bin.len();
                                    let decoded = if compressed_len >= 64 * 1024 {
                                        tokio::task::spawn_blocking(move || {
                                            WireMessage::decode_zstd(&bin[1..])
                                        })
                                        .await
                                        .map_err(|e| {
                                            orbit_protocol::ProtocolError::Compression(
                                                std::io::Error::other(e),
                                            )
                                        })
                                        .and_then(|r| r)
                                    } else {
                                        WireMessage::decode_zstd(&bin[1..])
                                    };
                                    match decoded {
                                        Ok(wire) => {
                                            read_bus.deliver_wire(wire);
                                        }
                                        Err(err) => {
                                            tracing::warn!(host_id = %owned_host_id, error = %err, compressed_bytes = compressed_len, "failed to decode direct zstd wire message");
                                        }
                                    }
                                } else if bin[0] == DIRECT_BIN_MEDIA {
                                    if let Ok(media) = MediaBinaryFrame::decode(&bin[1..]) {
                                        read_bus.deliver_media(media);
                                    }
                                } else if let Ok(term) = TerminalBinaryFrame::decode(&bin) {
                                    read_bus.deliver_terminal(term);
                                }
                            }
                            Message::Close(_) => break,
                            _ => {}
                            }
                        }
                        Ok(Some(Err(_))) | Ok(None) => break,
                        Err(_) => {
                            if reader_bg.as_ref().is_some_and(|f| f.load(Ordering::Relaxed)) {
                                continue;
                            }
                            tracing::warn!(
                                host_id = %owned_host_id,
                                "direct WebSocket session liveness timeout; disconnecting"
                            );
                            break;
                        }
                    }
                }
            }
        }
        let _ = reader_shutdown_tx.send(true);
        read_bus.deliver_disconnected();
    });

    Ok(HostSessionHandle {
        mode: HostConnectionState::OnlineDirect,
        via_ssh_tunnel: ssh_tunnel.is_some(),
        welcome_host,
        recovered_relay: None,
        out_tx,
        bus,
        shutdown_guard: Some(shutdown_guard),
        fleet_workspace_mirror: None,
        _ssh_tunnel: ssh_tunnel,
    })
}

/// Connect through an untrusted/self-hosted Relay using mutually authenticated
/// `Noise_NKpsk0_25519_ChaChaPoly_SHA256` E2EE with the host's `pairing_secret`.
pub async fn connect_via_relay(
    relay_base_url: &str,
    daemon_pubkey_b64: &str,
    pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_via_relay_with_host_id(
        "",
        relay_base_url,
        daemon_pubkey_b64,
        pairing_secret,
        replica,
    )
    .await
}

async fn connect_via_relay_with_host_id(
    host_id: &str,
    relay_base_url: &str,
    daemon_pubkey_b64: &str,
    pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_via_relay_with_timeouts(
        host_id,
        relay_base_url,
        daemon_pubkey_b64,
        pairing_secret,
        replica,
        None,
        SESSION_PING_INTERVAL,
        SESSION_LIVENESS_TIMEOUT,
        None,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn connect_via_relay_with_mesh(
    host_id: &str,
    relay_base_url: &str,
    daemon_pubkey_b64: &str,
    pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
    mesh_id: Option<&str>,
    app_in_background: Option<Arc<AtomicBool>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_via_relay_with_timeouts(
        host_id,
        relay_base_url,
        daemon_pubkey_b64,
        pairing_secret,
        replica,
        mesh_id,
        SESSION_PING_INTERVAL,
        SESSION_LIVENESS_TIMEOUT,
        app_in_background,
    )
    .await
}

/// Open a lightweight dedicated Noise E2EE Relay tunnel strictly for parallel media streaming
/// (`Hello.client_name = "orbit-media-lane"` so the daemon skips broadcast event subscriptions).
pub(crate) async fn connect_media_lane_via_relay(
    host_id: &str,
    relay_base_url: &str,
    daemon_pubkey_b64: &str,
    pairing_secret: &str,
    mesh_id: Option<&str>,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_via_relay_with_timeouts_and_client(
        host_id,
        relay_base_url,
        daemon_pubkey_b64,
        pairing_secret,
        None,
        mesh_id,
        SESSION_PING_INTERVAL,
        SESSION_LIVENESS_TIMEOUT,
        None,
        orbit_protocol::MEDIA_LANE_CLIENT_NAME,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn connect_via_relay_with_timeouts(
    host_id: &str,
    relay_base_url: &str,
    daemon_pubkey_b64: &str,
    pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
    mesh_id: Option<&str>,
    ping_interval: Duration,
    liveness_timeout: Duration,
    app_in_background: Option<Arc<AtomicBool>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_via_relay_with_timeouts_and_client(
        host_id,
        relay_base_url,
        daemon_pubkey_b64,
        pairing_secret,
        replica,
        mesh_id,
        ping_interval,
        liveness_timeout,
        app_in_background,
        "orbit-e2ee",
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn connect_via_relay_with_timeouts_and_client(
    host_id: &str,
    relay_base_url: &str,
    daemon_pubkey_b64: &str,
    pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
    mesh_id: Option<&str>,
    ping_interval: Duration,
    liveness_timeout: Duration,
    app_in_background: Option<Arc<AtomicBool>>,
    client_name: &str,
) -> Result<HostSessionHandle, ClientCoreError> {
    // Reject empty or malformed pairing_secret fail-closed BEFORE dialing the relay.
    let _ = orbit_crypto::derive_e2ee_psk(pairing_secret).map_err(|_| {
        ClientCoreError::Unauthorized(
            "missing or invalid pairing_secret for relay E2EE authentication".into(),
        )
    })?;
    let pubkey_bytes = decode_key_32(daemon_pubkey_b64)?;
    let (hs, msg1) = ClientHandshake::new(&pubkey_bytes, pairing_secret).map_err(|e| match e {
        orbit_crypto::CryptoError::InvalidPairingSecret
        | orbit_crypto::CryptoError::AuthenticationFailed => {
            ClientCoreError::Unauthorized(e.to_string())
        }
        other => ClientCoreError::Crypto(other),
    })?;
    let path_and_query = format!("/v1/client/{daemon_pubkey_b64}");

    let ws_stream = connect_relay_ws(relay_base_url, &path_and_query)
        .await
        .map_err(|err| {
            let detail = err.to_string();
            if detail.contains("502") {
                ClientCoreError::Handshake(
                    "Host daemon is not registered on Relay (502) — ensure the host daemon is running with this Relay configured".into(),
                )
            } else if detail.contains("403") {
                ClientCoreError::Handshake(
                    "Relay rejected host public key (403 Forbidden) — authorize this host on the Relay".into(),
                )
            } else {
                ClientCoreError::RelayTransport(err)
            }
        })?;
    let (mut sink, mut stream) = ws_stream.split();

    let msg2 = tokio::time::timeout(Duration::from_secs(10), async {
        sink.send(Message::Binary(msg1.into())).await?;
        while let Some(item) = stream.next().await {
            match item {
                Ok(Message::Binary(b)) => return Ok(b),
                Ok(Message::Ping(p)) => {
                    sink.send(Message::Pong(p)).await?;
                }
                Ok(Message::Pong(_)) => {}
                Ok(Message::Close(frame)) => {
                    let is_unauthorized = frame.as_ref().is_some_and(|f| {
                        f.code == CloseCode::Policy || f.reason.eq_ignore_ascii_case("unauthorized")
                    });
                    if is_unauthorized {
                        return Err(ClientCoreError::Unauthorized(
                            "relay E2EE authentication rejected by daemon".into(),
                        ));
                    }
                    return Err(ClientCoreError::Handshake(
                        "relay closed during E2EE handshake".into(),
                    ));
                }
                Ok(_) => {
                    return Err(ClientCoreError::Handshake(
                        "unexpected frame during relay E2EE handshake".into(),
                    ));
                }
                Err(e) => return Err(e.into()),
            }
        }
        Err(ClientCoreError::Handshake(
            "relay closed during E2EE handshake".into(),
        ))
    })
    .await
    .map_err(|_| ClientCoreError::Handshake("relay E2EE handshake timed out".into()))??;

    let write_chan: SecureChannel = hs.finalize(&msg2).map_err(|e| match e {
        orbit_crypto::CryptoError::InvalidPairingSecret
        | orbit_crypto::CryptoError::AuthenticationFailed => {
            ClientCoreError::Unauthorized(e.to_string())
        }
        other => ClientCoreError::Crypto(other),
    })?;

    let (ct_out_tx, mut ct_out_rx) = mpsc::channel::<CiphertextWrite>(256);
    let (ct_in_tx, ct_in_rx) = mpsc::channel::<Vec<u8>>(256);
    let (shutdown_tx, shutdown_rx) = tokio::sync::watch::channel(false);
    let shutdown_guard = Arc::new(SessionShutdownGuard::new(shutdown_tx.clone()));

    let writer_shutdown_tx = shutdown_tx.clone();
    let mut writer_shutdown_rx = shutdown_rx.clone();
    tokio::spawn(async move {
        loop {
            tokio::select! {
                res = writer_shutdown_rx.changed() => {
                    if res.is_err() || *writer_shutdown_rx.borrow() {
                        break;
                    }
                }
                maybe_ct = ct_out_rx.recv() => {
                    let Some((ct, receipt)) = maybe_ct else { break; };
                    if sink.send(Message::Binary(ct.into())).await.is_err() {
                        if let Some(receipt) = receipt {
                            let _ = receipt.send(Err(OutboxSendError::TransportFailed));
                        }
                        let _ = writer_shutdown_tx.send(true);
                        break;
                    }
                    if let Some(receipt) = receipt {
                        let _ = receipt.send(Ok(()));
                    }
                }
            }
        }
        let _ = tokio::time::timeout(Duration::from_millis(150), sink.close()).await;
    });

    let mut reader_shutdown_rx = shutdown_rx.clone();
    tokio::spawn(async move {
        loop {
            tokio::select! {
                res = reader_shutdown_rx.changed() => {
                    if res.is_err() || *reader_shutdown_rx.borrow() {
                        break;
                    }
                }
                maybe_msg = stream.next() => {
                    match maybe_msg {
                        Some(Ok(Message::Binary(ct))) => {
                            if ct_in_tx.send(ct.to_vec()).await.is_err() {
                                break;
                            }
                        }
                        Some(Ok(Message::Close(_))) | Some(Err(_)) | None => break,
                        Some(Ok(_)) => {}
                    }
                }
            }
        }
    });

    complete_e2ee_session_tasks(
        host_id,
        write_chan,
        ct_out_tx,
        ct_in_rx,
        replica,
        None,
        mesh_id.map(str::to_string),
        shutdown_tx,
        shutdown_rx,
        shutdown_guard,
        ping_interval,
        liveness_timeout,
        app_in_background,
        client_name,
    )
    .await
}

/// Connect to a remote LAN-isolated Daemon by tunneling end-to-end encrypted (`Noise_NKpsk0`)
/// frames through an already-online Peer Bridge Daemon session.
///
/// Security: The bridge Daemon ONLY forwards opaque encrypted bytes via `PeerBridgeOpen` /
/// `PeerBridgeData` and cannot decrypt credentials, prompts, or filesystem contents.
pub async fn connect_via_peer_bridge(
    bridge_session: &HostSessionHandle,
    target_host_id: &str,
    target_pubkey_b64: &str,
    target_pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_via_peer_bridge_with_mesh(
        bridge_session,
        target_host_id,
        target_pubkey_b64,
        target_pairing_secret,
        replica,
        None,
    )
    .await
}

pub async fn connect_via_peer_bridge_with_mesh(
    bridge_session: &HostSessionHandle,
    target_host_id: &str,
    target_pubkey_b64: &str,
    target_pairing_secret: &str,
    replica: Option<Arc<OrbitStore>>,
    mesh_id: Option<&str>,
) -> Result<HostSessionHandle, ClientCoreError> {
    use base64::{Engine as _, engine::general_purpose::STANDARD};

    let _ = orbit_crypto::derive_e2ee_psk(target_pairing_secret).map_err(|_| {
        ClientCoreError::Unauthorized(
            "missing or invalid pairing_secret for peer bridge E2EE authentication".into(),
        )
    })?;
    let pubkey_bytes = decode_key_32(target_pubkey_b64)?;
    let (hs, msg1) =
        ClientHandshake::new(&pubkey_bytes, target_pairing_secret).map_err(|e| match e {
            orbit_crypto::CryptoError::InvalidPairingSecret
            | orbit_crypto::CryptoError::AuthenticationFailed => {
                ClientCoreError::Unauthorized(e.to_string())
            }
            other => ClientCoreError::Crypto(other),
        })?;

    let mut bridge_events = bridge_session.subscribe();
    let request_id = Uuid::new_v4();
    let bridge_id = Uuid::new_v4();
    bridge_session
        .send_wire(WireMessage::PeerBridgeOpen {
            request_id,
            bridge_id,
            target_host_id: target_host_id.to_string(),
        })
        .await?;

    // Wait for bridge Daemon to open `/ws/e2ee` stream to target host
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            match bridge_events.recv().await {
                Ok(ClientInboundEvent::Wire(WireMessage::PeerBridgeOpened {
                    request_id: r,
                    bridge_id: b,
                })) if r == request_id && b == bridge_id => return Ok(()),
                Ok(ClientInboundEvent::Wire(WireMessage::RpcError {
                    request_id: Some(r),
                    code,
                    message,
                })) if r == request_id => {
                    return Err(ClientCoreError::Handshake(format!("{code}: {message}")));
                }
                Ok(ClientInboundEvent::Disconnected) | Err(_) => {
                    return Err(ClientCoreError::Unreachable);
                }
                _ => {}
            }
        }
    })
    .await
    .map_err(|_| ClientCoreError::Handshake("timed out opening peer bridge tunnel".into()))??;

    struct PeerBridgeCancelGuard {
        bridge_session: HostSessionHandle,
        bridge_id: Uuid,
        armed: bool,
    }
    impl Drop for PeerBridgeCancelGuard {
        fn drop(&mut self) {
            if self.armed {
                let bridge = self.bridge_session.clone();
                let bid = self.bridge_id;
                if let Ok(rt) = tokio::runtime::Handle::try_current() {
                    rt.spawn(async move {
                        let _ = bridge
                            .send_wire(WireMessage::PeerBridgeClosed {
                                bridge_id: bid,
                                reason: None,
                            })
                            .await;
                    });
                }
            }
        }
    }
    let mut bridge_cancel_guard = PeerBridgeCancelGuard {
        bridge_session: bridge_session.clone(),
        bridge_id,
        armed: true,
    };

    // Send Noise_NKpsk0 msg1 directly to target Daemon
    bridge_session
        .send_wire(WireMessage::PeerBridgeData {
            bridge_id,
            payload_b64: STANDARD.encode(&msg1),
        })
        .await?;

    // Await Noise msg2 from target Daemon via PeerBridgeData
    let msg2 = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            match bridge_events.recv().await {
                Ok(ClientInboundEvent::Wire(WireMessage::PeerBridgeData {
                    bridge_id: b,
                    payload_b64,
                })) if b == bridge_id => {
                    return STANDARD.decode(&payload_b64).map_err(|e| {
                        ClientCoreError::Handshake(format!("invalid base64 peer bridge msg2: {e}"))
                    });
                }
                Ok(ClientInboundEvent::Wire(WireMessage::PeerBridgeClosed {
                    bridge_id: b,
                    reason,
                })) if b == bridge_id => {
                    let is_unauth = reason
                        .as_deref()
                        .is_some_and(|r| r.to_ascii_lowercase().contains("unauthorized"));
                    if is_unauth {
                        return Err(ClientCoreError::Unauthorized(
                            "peer bridge E2EE authentication rejected by target daemon".into(),
                        ));
                    }
                    return Err(ClientCoreError::Handshake(format!(
                        "peer bridge closed during E2EE handshake: {}",
                        reason.unwrap_or_else(|| "closed".to_string())
                    )));
                }
                Ok(ClientInboundEvent::Disconnected) | Err(_) => {
                    return Err(ClientCoreError::Handshake(
                        "bridge disconnected during peer E2EE handshake".into(),
                    ));
                }
                _ => {}
            }
        }
    })
    .await
    .map_err(|_| ClientCoreError::Handshake("peer bridge E2EE handshake timed out".into()))??;

    let write_chan: SecureChannel = hs.finalize(&msg2).map_err(|e| match e {
        orbit_crypto::CryptoError::InvalidPairingSecret
        | orbit_crypto::CryptoError::AuthenticationFailed => {
            ClientCoreError::Unauthorized(e.to_string())
        }
        other => ClientCoreError::Crypto(other),
    })?;

    let (ct_out_tx, mut ct_out_rx) = mpsc::channel::<CiphertextWrite>(256);
    let (ct_in_tx, ct_in_rx) = mpsc::channel::<Vec<u8>>(256);
    let (shutdown_tx, shutdown_rx) = tokio::sync::watch::channel(false);
    let shutdown_guard = Arc::new(SessionShutdownGuard::new(shutdown_tx.clone()));

    let writer_bridge = bridge_session.clone();
    let writer_shutdown_tx = shutdown_tx.clone();
    let mut writer_shutdown_rx = shutdown_rx.clone();
    tokio::spawn(async move {
        loop {
            tokio::select! {
                res = writer_shutdown_rx.changed() => {
                    if res.is_err() || *writer_shutdown_rx.borrow() {
                        break;
                    }
                }
                maybe_ct = ct_out_rx.recv() => {
                    let Some((ct, receipt)) = maybe_ct else { break; };
                    if let Err(err) = writer_bridge
                        .send_wire_confirmed(WireMessage::PeerBridgeData {
                            bridge_id,
                            payload_b64: STANDARD.encode(&ct),
                        })
                        .await
                    {
                        if let Some(receipt) = receipt {
                            let _ = receipt.send(Err(err));
                        }
                        let _ = writer_shutdown_tx.send(true);
                        break;
                    }
                    if let Some(receipt) = receipt {
                        let _ = receipt.send(Ok(()));
                    }
                }
            }
        }
        let _ = writer_bridge
            .send_wire(WireMessage::PeerBridgeClosed {
                bridge_id,
                reason: None,
            })
            .await;
    });
    // Ownership of `PeerBridgeClosed` notification has now transferred to `peer_bridge_writer`
    // via `shutdown_guard`.
    bridge_cancel_guard.armed = false;

    let mut reader_shutdown_rx = shutdown_rx.clone();
    tokio::spawn(async move {
        loop {
            tokio::select! {
                res = reader_shutdown_rx.changed() => {
                    if res.is_err() || *reader_shutdown_rx.borrow() {
                        break;
                    }
                }
                ev = bridge_events.recv() => {
                    match ev {
                        Ok(ClientInboundEvent::Wire(WireMessage::PeerBridgeData {
                            bridge_id: b,
                            payload_b64,
                        })) if b == bridge_id => {
                            if let Ok(bytes) = STANDARD.decode(&payload_b64)
                                && ct_in_tx.send(bytes).await.is_err()
                            {
                                break;
                            }
                        }
                        Ok(ClientInboundEvent::Wire(WireMessage::PeerBridgeClosed {
                            bridge_id: b,
                            ..
                        })) if b == bridge_id => break,
                        Ok(ClientInboundEvent::Disconnected)
                        | Err(tokio::sync::broadcast::error::RecvError::Closed)
                        | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => break,
                        Ok(_) => {}
                    }
                }
            }
        }
    });

    complete_e2ee_session_tasks(
        target_host_id,
        write_chan,
        ct_out_tx,
        ct_in_rx,
        replica,
        Some(bridge_session.clone()),
        mesh_id.map(str::to_string),
        shutdown_tx,
        shutdown_rx,
        shutdown_guard,
        SESSION_PING_INTERVAL,
        SESSION_LIVENESS_TIMEOUT,
        None,
        "orbit-e2ee",
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn complete_e2ee_session_tasks(
    host_id: &str,
    write_chan: SecureChannel,
    ct_out_tx: mpsc::Sender<CiphertextWrite>,
    mut ct_in_rx: mpsc::Receiver<Vec<u8>>,
    replica: Option<Arc<OrbitStore>>,
    hold_bridge_session: Option<HostSessionHandle>,
    mesh_id: Option<String>,
    shutdown_tx: tokio::sync::watch::Sender<bool>,
    shutdown_rx: tokio::sync::watch::Receiver<bool>,
    shutdown_guard: Arc<SessionShutdownGuard>,
    ping_interval: Duration,
    liveness_timeout: Duration,
    app_in_background: Option<Arc<AtomicBool>>,
    client_name: &str,
) -> Result<HostSessionHandle, ClientCoreError> {
    let (mut chan_writer, mut chan_reader) = write_chan.split();

    {
        let hello = WireMessage::Hello {
            client_id: Uuid::new_v4().to_string(),
            client_name: client_name.into(),
            protocol_version: PROTOCOL_VERSION,
            supports_zstd: true,
            mesh_id: mesh_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned),
            mesh_hosts: None,
        };
        let plain = hello.encode_e2ee(true)?;
        let ct = chan_writer.seal_record(&plain)?;
        ct_out_tx
            .send((ct, None))
            .await
            .map_err(|_| ClientCoreError::ChannelClosed)?;
    }

    let (out_tx, mut out_rx) = mpsc::channel::<OutboundPayload>(256);
    let bus = SessionInboundBus::new(4096);
    let last_rx_ms = Arc::new(AtomicU64::new(unix_ms_now()));
    let _ = replica;

    let ping_tx = out_tx.clone();
    let mut ping_shutdown = shutdown_rx.clone();
    let ping_last_rx = Arc::clone(&last_rx_ms);
    let ping_bg = app_in_background.clone();
    let idle_threshold_ms = (ping_interval.as_millis() as u64).saturating_mul(7) / 10;
    tokio::spawn(async move {
        let _ = ping_tx
            .send(OutboundPayload::Wire(WireMessage::Ping {
                ts_ms: unix_ms_now(),
            }))
            .await;
        let mut interval = tokio::time::interval(ping_interval);
        interval.tick().await;
        loop {
            tokio::select! {
                res = ping_shutdown.changed() => {
                    if res.is_err() || *ping_shutdown.borrow() {
                        break;
                    }
                }
                _ = interval.tick() => {
                    if ping_bg.as_ref().is_some_and(|f| f.load(Ordering::Relaxed)) {
                        continue;
                    }
                    let now = unix_ms_now();
                    if now.saturating_sub(ping_last_rx.load(Ordering::Relaxed)) < idle_threshold_ms {
                        continue;
                    }
                    if ping_tx
                        .send(OutboundPayload::Wire(WireMessage::Ping {
                            ts_ms: now,
                        }))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
            }
        }
    });

    let write_bus = bus.clone();
    let writer_shutdown_tx = shutdown_tx.clone();
    let mut writer_shutdown_rx = shutdown_rx.clone();
    tokio::spawn(async move {
        let _keep_bridge = hold_bridge_session;
        loop {
            tokio::select! {
                res = writer_shutdown_rx.changed() => {
                    if res.is_err() || *writer_shutdown_rx.borrow() {
                        break;
                    }
                }
                maybe_item = out_rx.recv() => {
                    let Some(item) = maybe_item else { break; };
                    let (data, receipt) = item.into_parts();
                    let plain = match data {
                        OutboundFrame::Wire(w) => match w.encode_e2ee(true) {
                            Ok(frame) => frame,
                            Err(_) => {
                                if let Some(receipt) = receipt {
                                    let _ = receipt.send(Err(OutboxSendError::EncodeFailed));
                                }
                                continue;
                            }
                        },
                        OutboundFrame::Terminal(t) => {
                            let enc = t.encode();
                            let mut p = Vec::with_capacity(1 + enc.len());
                            p.push(E2EE_FRAME_TERMINAL);
                            p.extend_from_slice(&enc);
                            p
                        }
                    };
                    let Ok(ct) = chan_writer.seal_record(&plain) else {
                        if let Some(receipt) = receipt {
                            let _ = receipt.send(Err(OutboxSendError::TransportFailed));
                        }
                        let _ = writer_shutdown_tx.send(true);
                        write_bus.deliver_disconnected();
                        break;
                    };
                    if ct_out_tx.send((ct, receipt)).await.is_err() {
                        let _ = writer_shutdown_tx.send(true);
                        write_bus.deliver_disconnected();
                        break;
                    }
                }
            }
        }
    });

    let read_bus = bus.clone();
    let owned_host_id = host_id.to_string();
    let reader_shutdown_tx = shutdown_tx.clone();
    let mut reader_shutdown_rx = shutdown_rx;
    let reader_last_rx = last_rx_ms;
    let reader_bg = app_in_background;
    tokio::spawn(async move {
        loop {
            tokio::select! {
                res = reader_shutdown_rx.changed() => {
                    if res.is_err() || *reader_shutdown_rx.borrow() {
                        break;
                    }
                }
                timed = tokio::time::timeout(liveness_timeout, ct_in_rx.recv()) => {
                    match timed {
                        Ok(Some(ct)) => {
                            reader_last_rx.store(unix_ms_now(), Ordering::Relaxed);
                            let Ok(plain) = chan_reader.open_record(&ct) else {
                                break;
                            };
                            if plain.is_empty() {
                                continue;
                            }
                            match plain[0] {
                                E2EE_FRAME_WIRE | E2EE_FRAME_WIRE_JSON => {
                                    let plain_len = plain.len();
                                    let decoded = if plain_len >= 64 * 1024 {
                                        tokio::task::spawn_blocking(move || {
                                            WireMessage::decode_e2ee(&plain)
                                        })
                                        .await
                                        .map_err(|e| {
                                            orbit_protocol::ProtocolError::Compression(
                                                std::io::Error::other(e),
                                            )
                                        })
                                        .and_then(|r| r)
                                    } else {
                                        WireMessage::decode_e2ee(&plain)
                                    };
                                    match decoded {
                                        Ok(wire) => {
                                            read_bus.deliver_wire(wire);
                                        }
                                        Err(err) => {
                                            tracing::warn!(host_id = %owned_host_id, error = %err, compressed_bytes = plain_len, "failed to decode E2EE wire message");
                                        }
                                    }
                                }
                                E2EE_FRAME_TERMINAL => {
                                    if let Ok(term) = TerminalBinaryFrame::decode(&plain[1..]) {
                                        read_bus.deliver_terminal(term);
                                    }
                                }
                                E2EE_FRAME_MEDIA => {
                                    if let Ok(media) = MediaBinaryFrame::decode(&plain[1..]) {
                                        read_bus.deliver_media(media);
                                    }
                                }
                                _ => {}
                            }
                        }
                        Ok(None) => break,
                        Err(_) => {
                            if reader_bg.as_ref().is_some_and(|f| f.load(Ordering::Relaxed)) {
                                continue;
                            }
                            tracing::warn!(
                                host_id = %owned_host_id,
                                "E2EE session liveness timeout; disconnecting"
                            );
                            break;
                        }
                    }
                }
            }
        }
        let _ = reader_shutdown_tx.send(true);
        read_bus.deliver_disconnected();
    });

    Ok(HostSessionHandle {
        mode: HostConnectionState::OnlineRelay,
        via_ssh_tunnel: false,
        welcome_host: None,
        recovered_relay: None,
        out_tx,
        bus,
        shutdown_guard: Some(shutdown_guard),
        fleet_workspace_mirror: None,
        _ssh_tunnel: None,
    })
}

async fn try_connect_ssh_tunnel(
    profile: &SavedHostProfile,
    replica: Option<Arc<OrbitStore>>,
    mesh_id: Option<&str>,
) -> Result<HostSessionHandle, ClientCoreError> {
    if !DESKTOP_SSH_SUPPORTED {
        return Err(ClientCoreError::Unreachable);
    }
    let Some(alias) = profile.ssh_alias.clone().filter(|s| !s.trim().is_empty()) else {
        return Err(ClientCoreError::Unreachable);
    };
    let port = if profile.remote_daemon_port == 0 {
        6868
    } else {
        profile.remote_daemon_port
    };

    let guard = tokio::task::spawn_blocking(move || spawn_ssh_local_tunnel(&alias, port))
        .await
        .map_err(|e| ClientCoreError::Handshake(format!("Failed to spawn SSH task: {e}")))?
        .map_err(ClientCoreError::Handshake)?;

    let shared_guard = Arc::new(guard);
    let mut last_err = None;
    for _ in 0..45 {
        if shared_guard.has_exited() {
            let detail = shared_guard
                .take_stderr_summary()
                .unwrap_or_else(|| "SSH tunnel exited unexpectedly".into());
            return Err(ClientCoreError::Handshake(detail));
        }
        match tokio::time::timeout(
            Duration::from_millis(3000),
            connect_direct_with_mesh_and_id(
                &profile.host_id,
                &shared_guard.ws_url,
                &profile.pairing_secret,
                replica.clone(),
                Some(shared_guard.clone()),
                mesh_id,
            ),
        )
        .await
        {
            Ok(Ok(handle)) => return Ok(handle),
            Ok(Err(e @ ClientCoreError::HostIdentityMismatch { .. })) => return Err(e),
            Ok(Err(e)) if e.is_auth_error() => return Err(e),
            Ok(Err(e)) => last_err = Some(e),
            Err(_) => {}
        }
        tokio::time::sleep(Duration::from_millis(220)).await;
    }

    Err(last_err.unwrap_or_else(|| {
        ClientCoreError::Handshake("SSH port-forward connection timed out".into())
    }))
}

fn endpoint_priority_tier(ep: &str) -> u8 {
    orbit_crypto::direct_endpoint_priority_tier(ep)
}

fn has_custom_direct_endpoint(profile: &SavedHostProfile) -> bool {
    profile
        .custom_direct_endpoint
        .as_deref()
        .is_some_and(|s| !s.trim().is_empty())
}

async fn try_connect_direct_endpoints(
    profile: &SavedHostProfile,
    replica: Option<Arc<OrbitStore>>,
    mesh_id: Option<&str>,
    app_in_background: Option<Arc<AtomicBool>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    let has_custom = has_custom_direct_endpoint(profile);
    // Only dial explicitly paired/configured direct endpoints for this host — never speculatively
    // probe unconfigured local/emulator addresses with this host's Bearer credential!
    // Auto-discovered TUN benchmark fake-IP addresses (`198.18.0.0/15`) are skipped unless explicitly
    // configured via `custom_direct_endpoint`.
    let mut endpoints: Vec<String> = Vec::with_capacity(profile.direct_endpoints.len() + 1);
    if let Some(ref custom) = profile.custom_direct_endpoint
        && !custom.trim().is_empty()
    {
        let ep = orbit_crypto::normalize_ws_endpoint(custom);
        if !ep.is_empty() {
            endpoints.push(ep);
        }
    }
    for raw_ep in &profile.direct_endpoints {
        let ep = orbit_crypto::normalize_ws_endpoint(raw_ep);
        if !ep.is_empty()
            && !orbit_crypto::is_tun_benchmark_endpoint(&ep)
            && !endpoints.contains(&ep)
        {
            endpoints.push(ep);
        }
    }
    if !has_custom {
        endpoints.sort_by_key(|ep| endpoint_priority_tier(ep));
    }
    if endpoints.is_empty() {
        return Err(ClientCoreError::Unreachable);
    }

    // Happy-Eyeballs concurrent racing (60ms stagger, 2.2s overall cap) so dead TUN/VM adapters
    // never stall LAN Wi-Fi or delay Relay fallback
    let mut set = tokio::task::JoinSet::new();
    for (idx, ep) in endpoints.into_iter().enumerate() {
        let host_id = profile.host_id.clone();
        let pairing_secret = profile.pairing_secret.clone();
        let rep = replica.clone();
        let mesh = mesh_id.map(str::to_string);
        let bg = app_in_background.clone();
        let stagger_ms = (idx as u64) * 60;
        set.spawn(async move {
            if stagger_ms > 0 {
                tokio::time::sleep(Duration::from_millis(stagger_ms)).await;
            }
            tokio::time::timeout(
                Duration::from_millis(1500),
                connect_direct_with_mesh_and_bg(
                    &host_id,
                    &ep,
                    &pairing_secret,
                    rep,
                    None,
                    mesh.as_deref(),
                    bg,
                ),
            )
            .await
        });
    }

    let mut mismatch_err = None;
    let mut auth_err = None;
    let race_deadline = tokio::time::Instant::now() + Duration::from_millis(2200);
    loop {
        match tokio::time::timeout_at(race_deadline, set.join_next()).await {
            Ok(Some(Ok(Ok(Ok(handle))))) => {
                set.abort_all();
                return Ok(handle);
            }
            Ok(Some(Ok(Ok(Err(e @ ClientCoreError::HostIdentityMismatch { .. }))))) => {
                mismatch_err = Some(e);
            }
            Ok(Some(Ok(Ok(Err(e))))) if e.is_auth_error() => {
                auth_err = Some(e);
            }
            Ok(Some(_)) => {}
            Ok(None) => break,
            Err(_) => {
                set.abort_all();
                break;
            }
        }
    }
    Err(mismatch_err
        .or(auth_err)
        .unwrap_or(ClientCoreError::Unreachable))
}

fn build_relay_candidates(profile_relay: Option<&str>, fallback_relays: &[String]) -> Vec<String> {
    let mut modern_fallbacks: Vec<String> = Vec::new();
    for raw in fallback_relays {
        let trimmed = raw.trim();
        if trimmed.is_empty() || crate::cloud_sync::is_legacy_ssh_relay_without_ft(trimmed) {
            continue;
        }
        if !modern_fallbacks.iter().any(|existing| existing == trimmed) {
            modern_fallbacks.push(trimmed.to_string());
        }
    }

    let mut ordered = Vec::new();
    if let Some(primary) = profile_relay.map(str::trim).filter(|s| !s.is_empty()) {
        if crate::cloud_sync::is_legacy_ssh_relay_without_ft(primary) {
            // Legacy allowlist-only ssh+relay:// without `?ft=` stalls for 12s when dead;
            // try modern fleet relays (`?ft=` / Cloudflare Tunnel) before falling back to legacy SSH.
            for fb in modern_fallbacks {
                if fb != primary && !ordered.contains(&fb) {
                    ordered.push(fb);
                }
            }
            ordered.push(primary.to_string());
        } else {
            ordered.push(primary.to_string());
            for fb in modern_fallbacks {
                if !ordered.contains(&fb) {
                    ordered.push(fb);
                }
            }
        }
    } else {
        ordered.extend(modern_fallbacks);
    }
    ordered.truncate(MAX_RELAY_DIAL_CANDIDATES);
    ordered
}

async fn try_connect_relay_candidates(
    profile: &SavedHostProfile,
    fallback_relays: &[String],
    replica: Option<Arc<OrbitStore>>,
    mesh_id: Option<&str>,
    app_in_background: Option<Arc<AtomicBool>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    let configured = build_relay_candidates(profile.relay_url.as_deref(), fallback_relays);
    let error = match dial_relay_candidates(
        profile,
        configured,
        replica.clone(),
        mesh_id,
        app_in_background.clone(),
    )
    .await
    {
        Ok((handle, _)) => return Ok(handle),
        Err(e)
            if e.is_auth_error() || matches!(e, ClientCoreError::HostIdentityMismatch { .. }) =>
        {
            return Err(e);
        }
        Err(e) => e,
    };
    let Some(candidates) = crate::relay_discovery::discover_paired(profile).await else {
        return Err(error);
    };
    let (mut session, next) =
        dial_relay_candidates(profile, candidates, replica, mesh_id, app_in_background).await?;
    session.recovered_relay = Some(next);
    Ok(session)
}

async fn dial_relay_candidates(
    profile: &SavedHostProfile,
    mut candidates: Vec<String>,
    replica: Option<Arc<OrbitStore>>,
    mesh_id: Option<&str>,
    app_in_background: Option<Arc<AtomicBool>>,
) -> Result<(HostSessionHandle, String), ClientCoreError> {
    if candidates.len() <= 1 {
        let url = candidates.pop().ok_or(ClientCoreError::Unreachable)?;
        let session = connect_via_relay_with_mesh(
            &profile.host_id,
            &url,
            &profile.daemon_pubkey_b64,
            &profile.pairing_secret,
            replica,
            mesh_id,
            app_in_background,
        )
        .await?;
        return Ok((session, url));
    }

    // Staggered parallel relay race (250ms head-start per candidate) so a dead primary
    // relay never blocks fallback relays for the full 12s timeout.
    let mut set = tokio::task::JoinSet::new();
    for (idx, relay_url) in candidates.into_iter().enumerate() {
        let host_id = profile.host_id.clone();
        let pubkey = profile.daemon_pubkey_b64.clone();
        let secret = profile.pairing_secret.clone();
        let rep = replica.clone();
        let mesh = mesh_id.map(str::to_string);
        let bg = app_in_background.clone();
        let stagger = RELAY_CANDIDATE_STAGGER.saturating_mul(idx as u32);
        set.spawn(async move {
            if !stagger.is_zero() {
                tokio::time::sleep(stagger).await;
            }
            connect_via_relay_with_mesh(
                &host_id,
                &relay_url,
                &pubkey,
                &secret,
                rep,
                mesh.as_deref(),
                bg,
            )
            .await
            .map(|session| (session, relay_url))
        });
    }

    let mut first_err = None;
    while let Some(res) = set.join_next().await {
        match res {
            Ok(Ok(handle)) => {
                set.abort_all();
                return Ok(handle);
            }
            Ok(Err(e))
                if e.is_auth_error()
                    || matches!(e, ClientCoreError::HostIdentityMismatch { .. }) =>
            {
                set.abort_all();
                return Err(e);
            }
            Ok(Err(e)) => {
                if first_err.is_none() {
                    first_err = Some(e);
                }
            }
            Err(_) => {}
        }
    }
    Err(first_err.unwrap_or(ClientCoreError::Unreachable))
}

#[allow(clippy::too_many_arguments)]
async fn connect_auto<F>(
    profile: &SavedHostProfile,
    fallback_relays: &[String],
    replica: Option<Arc<OrbitStore>>,
    mesh_id: Option<&str>,
    has_ssh: bool,
    options: &ConnectSmartOptions,
    on_phase: &F,
) -> Result<HostSessionHandle, ClientCoreError>
where
    F: Fn(HostConnectionState) + Send + Sync,
{
    let mut last_ssh_err = None;
    let mut auth_err = None;
    let mut mismatch_err = None;
    let has_usable_direct = has_custom_direct_endpoint(profile)
        || profile
            .direct_endpoints
            .iter()
            .any(|ep| !ep.trim().is_empty() && !orbit_crypto::is_tun_benchmark_endpoint(ep));
    let has_relay =
        !build_relay_candidates(profile.relay_url.as_deref(), fallback_relays).is_empty();

    // Happy Eyeballs Direct-vs-Relay race (non-SSH):
    // Give LAN Direct a brief 220ms head-start (or 0ms on cellular / cached Relay route)
    // and then race Relay concurrently so unreachable LAN IPs NEVER stall Relay connects!
    if !has_ssh && has_usable_direct && has_relay {
        if options.prefer_relay_immediately {
            on_phase(HostConnectionState::ConnectingRelay);
        } else {
            on_phase(HostConnectionState::ConnectingDirect);
        }
        let direct_fut = try_connect_direct_endpoints(
            profile,
            replica.clone(),
            mesh_id,
            options.app_in_background.clone(),
        );
        let relay_head_start = if options.prefer_relay_immediately {
            Duration::ZERO
        } else {
            AUTO_DIRECT_HEAD_START
        };
        let relay_fut = async {
            if !relay_head_start.is_zero() {
                tokio::time::sleep(relay_head_start).await;
                on_phase(HostConnectionState::ConnectingRelay);
            }
            try_connect_relay_candidates(
                profile,
                fallback_relays,
                replica.clone(),
                mesh_id,
                options.app_in_background.clone(),
            )
            .await
        };
        tokio::pin!(direct_fut);
        tokio::pin!(relay_fut);

        let mut direct_done = false;
        let mut relay_done = false;
        let mut relay_err = None;

        while !direct_done || !relay_done {
            tokio::select! {
                res = &mut direct_fut, if !direct_done => {
                    direct_done = true;
                    match res {
                        Ok(h) => return Ok(h),
                        Err(e @ ClientCoreError::HostIdentityMismatch { .. }) => {
                            mismatch_err = Some(e);
                        }
                        Err(e) if e.is_auth_error() => {
                            auth_err = Some(e);
                        }
                        Err(_) => {}
                    }
                }
                res = &mut relay_fut, if !relay_done => {
                    relay_done = true;
                    match res {
                        Ok(h) => return Ok(h),
                        Err(e) if e.is_auth_error() => return Err(e),
                        Err(e) => {
                            relay_err = Some(e);
                        }
                    }
                }
            }
        }
        return Err(mismatch_err
            .or(auth_err)
            .or(relay_err)
            .unwrap_or(ClientCoreError::Unreachable));
    }

    if has_usable_direct || has_ssh {
        on_phase(HostConnectionState::ConnectingDirect);
    }
    if has_ssh && !has_custom_direct_endpoint(profile) {
        match try_connect_ssh_tunnel(profile, replica.clone(), mesh_id).await {
            Ok(h) => return Ok(h),
            Err(e @ ClientCoreError::HostIdentityMismatch { .. }) => {
                mismatch_err = Some(e);
            }
            Err(e) if e.is_auth_error() => auth_err = Some(e),
            Err(e) => last_ssh_err = Some(e),
        }
        match try_connect_direct_endpoints(
            profile,
            replica.clone(),
            mesh_id,
            options.app_in_background.clone(),
        )
        .await
        {
            Ok(h) => return Ok(h),
            Err(e @ ClientCoreError::HostIdentityMismatch { .. }) => {
                mismatch_err = Some(e);
            }
            Err(e) if e.is_auth_error() => auth_err = Some(e),
            Err(_) => {}
        }
    } else {
        if has_usable_direct {
            match try_connect_direct_endpoints(
                profile,
                replica.clone(),
                mesh_id,
                options.app_in_background.clone(),
            )
            .await
            {
                Ok(h) => return Ok(h),
                Err(e @ ClientCoreError::HostIdentityMismatch { .. }) => {
                    mismatch_err = Some(e);
                }
                Err(e) if e.is_auth_error() => auth_err = Some(e),
                Err(_) => {}
            }
        }
        if has_ssh {
            match try_connect_ssh_tunnel(profile, replica.clone(), mesh_id).await {
                Ok(h) => return Ok(h),
                Err(e @ ClientCoreError::HostIdentityMismatch { .. }) => {
                    mismatch_err = Some(e);
                }
                Err(e) if e.is_auth_error() => auth_err = Some(e),
                Err(e) => last_ssh_err = Some(e),
            }
        }
    }

    if has_relay {
        on_phase(HostConnectionState::ConnectingRelay);
        match try_connect_relay_candidates(
            profile,
            fallback_relays,
            replica,
            mesh_id,
            options.app_in_background.clone(),
        )
        .await
        {
            Ok(h) => return Ok(h),
            Err(e) if e.is_auth_error() => return Err(e),
            Err(e) => return Err(mismatch_err.or(auth_err).unwrap_or(e)),
        }
    }

    Err(mismatch_err
        .or(auth_err)
        .or(last_ssh_err)
        .unwrap_or(ClientCoreError::Unreachable))
}

/// Smart connector supporting `HostRouteMode` (`Auto`, `SshTunnel`, `DirectOnly`, `RelayOnly`)
/// with live phase notifications, Happy Eyeballs Direct-vs-Relay racing, and background keepalive tuning.
pub async fn connect_smart_with_options<F>(
    profile: &SavedHostProfile,
    fallback_relays: &[String],
    replica: Option<Arc<OrbitStore>>,
    mesh_id: Option<&str>,
    options: ConnectSmartOptions,
    on_phase: F,
) -> Result<HostSessionHandle, ClientCoreError>
where
    F: Fn(HostConnectionState) + Send + Sync,
{
    let has_ssh = DESKTOP_SSH_SUPPORTED
        && profile
            .ssh_alias
            .as_deref()
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false);

    match profile.route_mode {
        HostRouteMode::SshTunnel => {
            if DESKTOP_SSH_SUPPORTED {
                on_phase(HostConnectionState::ConnectingDirect);
                try_connect_ssh_tunnel(profile, replica, mesh_id).await
            } else {
                connect_auto(
                    profile,
                    fallback_relays,
                    replica,
                    mesh_id,
                    false,
                    &options,
                    &on_phase,
                )
                .await
            }
        }
        HostRouteMode::DirectOnly => {
            on_phase(HostConnectionState::ConnectingDirect);
            try_connect_direct_endpoints(profile, replica, mesh_id, options.app_in_background).await
        }
        HostRouteMode::RelayOnly => {
            if build_relay_candidates(profile.relay_url.as_deref(), fallback_relays).is_empty() {
                Err(ClientCoreError::Handshake(
                    "No E2EE relay URL configured".into(),
                ))
            } else {
                on_phase(HostConnectionState::ConnectingRelay);
                try_connect_relay_candidates(
                    profile,
                    fallback_relays,
                    replica,
                    mesh_id,
                    options.app_in_background,
                )
                .await
            }
        }
        HostRouteMode::Auto => {
            connect_auto(
                profile,
                fallback_relays,
                replica,
                mesh_id,
                has_ssh,
                &options,
                &on_phase,
            )
            .await
        }
    }
}

/// Smart connector supporting `HostRouteMode` (`Auto`, `SshTunnel`, `DirectOnly`, `RelayOnly`)
/// with live phase notifications and an explicit logical `mesh_id` stamped into `Hello`.
pub async fn connect_smart_with_mesh_and_progress<F>(
    profile: &SavedHostProfile,
    fallback_relays: &[String],
    replica: Option<Arc<OrbitStore>>,
    mesh_id: Option<&str>,
    on_phase: F,
) -> Result<HostSessionHandle, ClientCoreError>
where
    F: Fn(HostConnectionState) + Send + Sync,
{
    connect_smart_with_options(
        profile,
        fallback_relays,
        replica,
        mesh_id,
        ConnectSmartOptions::default(),
        on_phase,
    )
    .await
}

/// Smart connector supporting `HostRouteMode` (`Auto`, `SshTunnel`, `DirectOnly`, `RelayOnly`)
/// with live phase notifications as connection fallback progresses from Direct/SSH to Relay.
pub async fn connect_smart_with_fallback_relays_and_progress<F>(
    profile: &SavedHostProfile,
    fallback_relays: &[String],
    replica: Option<Arc<OrbitStore>>,
    on_phase: F,
) -> Result<HostSessionHandle, ClientCoreError>
where
    F: Fn(HostConnectionState) + Send + Sync,
{
    connect_smart_with_mesh_and_progress(profile, fallback_relays, replica, None, on_phase).await
}

/// Smart connector supporting `HostRouteMode` (`Auto`, `SshTunnel`, `DirectOnly`, `RelayOnly`),
/// racing or falling back across additional modern account-wide `fallback_relays` when a host's
/// cached `relay_url` is unset or a dead legacy `ssh+relay://` endpoint.
pub async fn connect_smart_with_fallback_relays(
    profile: &SavedHostProfile,
    fallback_relays: &[String],
    replica: Option<Arc<OrbitStore>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_smart_with_fallback_relays_and_progress(profile, fallback_relays, replica, |_| {}).await
}

/// Smart connector supporting `HostRouteMode` (`Auto`, `SshTunnel`, `DirectOnly`, `RelayOnly`):
/// - When an `ssh_alias` (`devbox`) is configured on Desktop in `Auto` mode, connects via dedicated SSH tunnel FIRST!
/// - On mobile (`!macos && !linux`), `SshTunnel` degrades gracefully to the `Auto` route (Direct -> E2EE Relay).
/// - Otherwise probes Direct WS -> SSH Tunnel -> Noise E2EE Relay.
pub async fn connect_smart(
    profile: &SavedHostProfile,
    replica: Option<Arc<OrbitStore>>,
) -> Result<HostSessionHandle, ClientCoreError> {
    connect_smart_with_fallback_relays(profile, &[], replica).await
}

/// Fleet coordinator embedded inside standalone CLI/mobile consumers.
pub struct MultiHostFleet {
    hosts: RwLock<HashMap<String, SavedHostProfile>>,
    sessions: RwLock<HashMap<String, HostSessionHandle>>,
    replica_store: Arc<OrbitStore>,
}

impl MultiHostFleet {
    pub fn open(local_db_path: impl AsRef<Path>) -> Result<Self, ClientCoreError> {
        Ok(Self {
            hosts: RwLock::new(HashMap::new()),
            sessions: RwLock::new(HashMap::new()),
            replica_store: Arc::new(OrbitStore::open(local_db_path)?),
        })
    }

    pub fn open_in_memory() -> Result<Self, ClientCoreError> {
        Ok(Self {
            hosts: RwLock::new(HashMap::new()),
            sessions: RwLock::new(HashMap::new()),
            replica_store: Arc::new(OrbitStore::open_in_memory()?),
        })
    }

    pub fn import_pairing_uri(&self, uri: &str) -> Result<SavedHostProfile, ClientCoreError> {
        let offer = PairingOffer::from_qr_uri(uri)?;
        let custom_name = offer.normalized_label();
        let profile = SavedHostProfile {
            host_id: offer.host_id.clone(),
            hostname: offer.hostname,
            custom_name,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: offer.daemon_pubkey_b64,
            direct_endpoints: offer.direct_endpoints,
            relay_url: offer.relay_url,
            pairing_secret: offer.pairing_secret,
            pairing_secret_updated_at_ms: unix_ms_now() as i64,
            mesh_participate: true,
            state: HostConnectionState::Disconnected,
        };
        self.hosts
            .write()
            .map_err(|_| ClientCoreError::LockPoisoned)?
            .insert(offer.host_id, profile.clone());
        Ok(profile)
    }

    pub async fn connect_host(&self, host_id: &str) -> Result<HostSessionHandle, ClientCoreError> {
        let profile = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| ClientCoreError::LockPoisoned)?;
            guard
                .get(host_id)
                .cloned()
                .ok_or(ClientCoreError::Unreachable)?
        };
        let mut handle = connect_smart(&profile, None).await?;
        handle.fleet_workspace_mirror = Some(self.replica_store.clone());
        {
            let mut guard = self
                .hosts
                .write()
                .map_err(|_| ClientCoreError::LockPoisoned)?;
            if let Some(h) = guard.get_mut(host_id) {
                h.state = handle.mode;
            }
        }
        if let Some(prev) = self
            .sessions
            .write()
            .map_err(|_| ClientCoreError::LockPoisoned)?
            .insert(host_id.to_string(), handle.clone())
        {
            prev.close_gracefully();
        }
        Ok(handle)
    }

    pub fn list_hosts(&self) -> Result<Vec<SavedHostProfile>, ClientCoreError> {
        let guard = self
            .hosts
            .read()
            .map_err(|_| ClientCoreError::LockPoisoned)?;
        Ok(guard.values().cloned().collect())
    }

    pub fn replica_store(&self) -> &Arc<OrbitStore> {
        &self.replica_store
    }
}

#[cfg(test)]
mod direct_auth_tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[tokio::test]
    async fn request_by_id_times_out_while_outbound_channel_is_full() {
        let (handle, out) = HostSessionHandle::new_test_channel();
        for _ in 0..out.max_capacity() {
            handle
                .send_wire(WireMessage::Ping { ts_ms: 0 })
                .await
                .expect("fill outbound channel");
        }

        let request_id = Uuid::new_v4();
        let request = handle.request_by_id(
            request_id,
            WireMessage::GetFimConfig { request_id },
            Duration::from_millis(20),
            move |msg| matches!(msg, WireMessage::FimConfigState { request_id: id, .. } if *id == request_id),
        );
        let result = tokio::time::timeout(Duration::from_secs(1), request)
            .await
            .expect("RPC deadline should expire while the outbound channel is full");

        assert!(matches!(
            result,
            Err(ClientCoreError::Handshake(message)) if message == "rpc request timed out"
        ));
        assert_eq!(out.len(), out.max_capacity());
    }

    #[tokio::test]
    async fn concurrent_fim_reads_ignore_sibling_rpc_errors() {
        let (handle, mut out) = HostSessionHandle::new_test_channel();
        let id = Uuid::new_v4();
        let request = handle.request_for(
            WireMessage::GetFimConfig { request_id: id },
            Duration::from_secs(2),
            Some(id),
            |msg| matches!(msg, WireMessage::FimConfigState { request_id, .. } if *request_id == id),
        );
        let reply = async {
            assert!(out.recv().await.is_some());
            handle.inject_test_wire(WireMessage::RpcError {
                request_id: Some(Uuid::new_v4()),
                code: "other".into(),
                message: "unrelated".into(),
            });
            handle.inject_test_wire(WireMessage::FimConfigState {
                request_id: id,
                config: Default::default(),
            });
        };
        let (result, ()) = tokio::join!(request, reply);
        assert!(matches!(
            result,
            Ok(WireMessage::FimConfigState { request_id, .. }) if request_id == id
        ));
    }

    #[tokio::test]
    async fn request_for_fails_promptly_on_lagged_stream_and_closed_channel() {
        let (handle, mut out) = HostSessionHandle::new_test_channel();
        let id = Uuid::new_v4();
        let start = std::time::Instant::now();
        let request = handle.request_for(
            WireMessage::GetFimConfig { request_id: id },
            Duration::from_secs(30),
            Some(id),
            |msg| matches!(msg, WireMessage::FimConfigState { request_id, .. } if *request_id == id),
        );
        let flood = async {
            assert!(out.recv().await.is_some());
            for _ in 0..32 {
                handle.inject_test_wire(WireMessage::RpcError {
                    request_id: Some(Uuid::new_v4()),
                    code: "noise".into(),
                    message: "unrelated".into(),
                });
            }
        };
        let (lagged_res, ()) = tokio::join!(request, flood);
        assert!(
            start.elapsed() < Duration::from_secs(2),
            "lagged request_for must not stall until timeout"
        );
        match lagged_res {
            Err(ClientCoreError::Handshake(msg)) => {
                assert!(msg.contains("lagged"), "unexpected error: {msg}");
            }
            other => panic!("expected Handshake lagged error, got {other:?}"),
        }

        let (handle2, mut out2) = HostSessionHandle::new_test_channel();
        let id2 = Uuid::new_v4();
        let start2 = std::time::Instant::now();
        let req2 = handle2.request_for(
            WireMessage::GetFimConfig { request_id: id2 },
            Duration::from_secs(30),
            Some(id2),
            |_| false,
        );
        let disc = async {
            assert!(out2.recv().await.is_some());
            handle2.inject_test_disconnected();
        };
        let (disc_res, ()) = tokio::join!(req2, disc);
        assert!(start2.elapsed() < Duration::from_secs(2));
        assert!(matches!(disc_res, Err(ClientCoreError::ChannelClosed)));

        let (tx, mut rx) = broadcast::channel::<ClientInboundEvent>(4);
        drop(tx);
        let start3 = std::time::Instant::now();
        let closed_res = recv_correlated_wire(
            &mut rx,
            tokio::time::Instant::now() + Duration::from_secs(30),
            Some(Uuid::new_v4()),
            |_| false,
        )
        .await;
        assert!(start3.elapsed() < Duration::from_secs(2));
        assert!(matches!(closed_res, Err(ClientCoreError::ChannelClosed)));
    }

    #[tokio::test]
    async fn connect_smart_never_probes_unconfigured_speculative_loopback() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind decoy listener");
        let addr = listener.local_addr().expect("addr");
        let saw_any_request = Arc::new(AtomicBool::new(false));
        let saw_bg = Arc::clone(&saw_any_request);

        let server = tokio::spawn(async move {
            if let Ok((mut sock, _)) = listener.accept().await {
                let mut buf = vec![0u8; 1024];
                let _ = sock.read(&mut buf).await;
                saw_bg.store(true, Ordering::SeqCst);
                let _ = sock
                    .write_all(b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n")
                    .await;
            }
        });

        // Profile points at NO direct endpoints even though `remote_daemon_port` matches our decoy
        // loopback listener: `connect_smart` MUST NOT speculatively dial `127.0.0.1:<port>` with the bearer token!
        let profile = SavedHostProfile {
            host_id: "host_expected_real".into(),
            hostname: "real-box".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::DirectOnly,
            remote_daemon_port: addr.port(),
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: Vec::new(),
            relay_url: None,
            pairing_secret: "super-secret-bearer-token-must-never-leak".into(),
            pairing_secret_updated_at_ms: 1,
            mesh_participate: true,
            state: HostConnectionState::Disconnected,
        };

        let err = connect_smart(&profile, None)
            .await
            .err()
            .expect("empty direct endpoints must fail unreachable");
        assert!(
            matches!(err, ClientCoreError::Unreachable),
            "expected Unreachable, got {err:?}"
        );
        assert!(
            !saw_any_request.load(Ordering::SeqCst),
            "connect_smart must NEVER speculatively dial unconfigured loopback addresses with bearer credentials"
        );
        server.abort();
    }

    #[tokio::test]
    async fn connect_via_relay_rejects_empty_secret_before_dialing_and_auto_preserves_auth_error() {
        let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keygen");

        // 1. Empty/whitespace pairing_secret must fail closed with Unauthorized BEFORE dialing relay
        for bad_secret in ["", "   ", "bad\nsecret"] {
            let err = connect_via_relay("ws://127.0.0.1:1", &kp.public_key_b64, bad_secret, None)
                .await
                .err()
                .expect("empty/invalid secret must fail");
            assert!(
                matches!(err, ClientCoreError::Unauthorized(_)) && err.is_auth_error(),
                "expected Unauthorized auth error for {bad_secret:?}, got {err:?}"
            );
        }

        // 2. Auto mode preserves Direct WS 401 auth error instead of swallowing it as Unreachable
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let addr = listener.local_addr().expect("addr");
        let server = tokio::spawn(async move {
            if let Ok((mut sock, _)) = listener.accept().await {
                let mut buf = vec![0u8; 1024];
                let _ = sock.read(&mut buf).await;
                let _ = sock
                    .write_all(b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n")
                    .await;
            }
        });

        let profile = SavedHostProfile {
            host_id: kp.host_id().expect("host_id"),
            hostname: "auto-auth-box".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: addr.port(),
            custom_direct_endpoint: None,
            daemon_pubkey_b64: kp.public_key_b64,
            direct_endpoints: vec![format!("ws://{addr}/ws")],
            relay_url: None,
            pairing_secret: "wrong-secret".into(),
            pairing_secret_updated_at_ms: 1,
            mesh_participate: true,
            state: HostConnectionState::Disconnected,
        };

        let err = connect_smart(&profile, None)
            .await
            .err()
            .expect("Auto mode must surface direct 401 auth rejection");
        assert!(
            err.is_auth_error(),
            "Auto mode must preserve auth error rather than returning Unreachable, got {err:?}"
        );
        server.abort();
    }

    #[tokio::test]
    async fn direct_and_e2ee_liveness_watchdogs_disconnect_silent_sessions_and_stay_alive_on_pong()
    {
        let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keygen");
        let host_id = kp.host_id().expect("host_id");
        let secret = orbit_crypto::generate_pairing_secret();

        // 1. Direct WS session with a silent server must trip the inbound liveness watchdog.
        let silent_listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind silent listener");
        let silent_addr = silent_listener.local_addr().expect("addr");
        let silent_hid = host_id.clone();
        let silent_pk = kp.public_key_b64.clone();
        let silent_srv = tokio::spawn(async move {
            let (sock, _) = silent_listener.accept().await.expect("accept");
            let mut ws = tokio_tungstenite::accept_async(sock)
                .await
                .expect("accept ws");
            while let Some(Ok(msg)) = ws.next().await {
                let is_hello = match &msg {
                    Message::Text(t) => matches!(
                        serde_json::from_str::<WireMessage>(t),
                        Ok(WireMessage::Hello { .. })
                    ),
                    Message::Binary(b) if !b.is_empty() && b[0] == DIRECT_BIN_ZSTD_WIRE => {
                        matches!(
                            WireMessage::decode_zstd(&b[1..]),
                            Ok(WireMessage::Hello { .. })
                        )
                    }
                    _ => false,
                };
                if is_hello {
                    let welcome = WireMessage::Welcome {
                        host: Box::new(HostInfo {
                            host_id: silent_hid.clone(),
                            hostname: "silent-direct".into(),
                            os: "linux".into(),
                            arch: "x86_64".into(),
                            public_key_b64: silent_pk.clone(),
                            protocol_version: PROTOCOL_VERSION,
                            daemon_version: "0.11.11".into(),
                            available_providers: vec![],
                            relay_url: None,
                            direct_endpoints: vec![],
                            board_cas_supported: false,
                            supports_safe_queue_flush: false,
                            composer_draft_sync_supported: false,
                            supports_rich_side_sessions: false,
                            supports_exact_create_mode: false,
                            supports_media_preview: false,
                            supports_cli_install: false,
                            supports_command_kernel_v2: false,
                        }),
                    };
                    let json = serde_json::to_string(&welcome).expect("welcome json");
                    ws.send(Message::Text(json.into()))
                        .await
                        .expect("send welcome");
                    // Stay silent forever without replying to Pings.
                    futures_util::future::pending::<()>().await;
                }
            }
        });

        let handle = connect_direct_with_host_id_and_timeouts(
            &host_id,
            &format!("ws://{silent_addr}/ws"),
            &secret,
            None,
            None,
            Duration::from_secs(2),
            Duration::from_millis(80),
            Duration::from_millis(300),
        )
        .await
        .expect("connect direct to silent server");
        let mut rx = handle.subscribe();
        let disconnected = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                match rx.recv().await {
                    Ok(ClientInboundEvent::Disconnected)
                    | Err(broadcast::error::RecvError::Closed) => return true,
                    Ok(_) => {}
                    Err(broadcast::error::RecvError::Lagged(_)) => {}
                }
            }
        })
        .await
        .unwrap_or(false);
        assert!(
            disconnected,
            "silent Direct WS session must disconnect cleanly"
        );
        silent_srv.abort();

        // 2. Direct WS session receiving Pong replies must stay alive past liveness_timeout.
        let pong_listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind pong listener");
        let pong_addr = pong_listener.local_addr().expect("addr");
        let pong_hid = host_id.clone();
        let pong_pk = kp.public_key_b64.clone();
        let pong_srv = tokio::spawn(async move {
            let (sock, _) = pong_listener.accept().await.expect("accept");
            let mut ws = tokio_tungstenite::accept_async(sock)
                .await
                .expect("accept ws");
            while let Some(Ok(msg)) = ws.next().await {
                let decoded = match &msg {
                    Message::Text(t) => serde_json::from_str::<WireMessage>(t).ok(),
                    Message::Binary(b) if !b.is_empty() && b[0] == DIRECT_BIN_ZSTD_WIRE => {
                        WireMessage::decode_zstd(&b[1..]).ok()
                    }
                    _ => None,
                };
                match decoded {
                    Some(WireMessage::Hello { .. }) => {
                        let welcome = WireMessage::Welcome {
                            host: Box::new(HostInfo {
                                host_id: pong_hid.clone(),
                                hostname: "pong-direct".into(),
                                os: "linux".into(),
                                arch: "x86_64".into(),
                                public_key_b64: pong_pk.clone(),
                                protocol_version: PROTOCOL_VERSION,
                                daemon_version: "0.11.11".into(),
                                available_providers: vec![],
                                relay_url: None,
                                direct_endpoints: vec![],
                                board_cas_supported: false,
                                supports_safe_queue_flush: false,
                                composer_draft_sync_supported: false,
                                supports_rich_side_sessions: false,
                                supports_exact_create_mode: false,
                                supports_media_preview: false,
                                supports_cli_install: false,
                                supports_command_kernel_v2: false,
                            }),
                        };
                        let json = serde_json::to_string(&welcome).expect("welcome json");
                        ws.send(Message::Text(json.into()))
                            .await
                            .expect("send welcome");
                    }
                    Some(WireMessage::Ping { ts_ms }) => {
                        let pong =
                            serde_json::to_string(&WireMessage::Pong { ts_ms }).expect("pong json");
                        if ws.send(Message::Text(pong.into())).await.is_err() {
                            break;
                        }
                    }
                    _ => {}
                }
            }
        });

        let alive_handle = connect_direct_with_host_id_and_timeouts(
            &host_id,
            &format!("ws://{pong_addr}/ws"),
            &secret,
            None,
            None,
            Duration::from_secs(2),
            Duration::from_millis(70),
            Duration::from_millis(320),
        )
        .await
        .expect("connect direct to pong server");
        let mut alive_rx = alive_handle.subscribe();
        let mut saw_pong = false;
        let mut saw_disconnect = false;
        let check_until = tokio::time::Instant::now() + Duration::from_millis(600);
        while tokio::time::Instant::now() < check_until {
            match tokio::time::timeout(Duration::from_millis(120), alive_rx.recv()).await {
                Ok(Ok(ClientInboundEvent::Wire(WireMessage::Pong { .. }))) => saw_pong = true,
                Ok(Ok(ClientInboundEvent::Disconnected))
                | Ok(Err(broadcast::error::RecvError::Closed)) => {
                    saw_disconnect = true;
                    break;
                }
                _ => {}
            }
        }
        assert!(saw_pong, "Pong keepalive reply must arrive");
        assert!(
            !saw_disconnect,
            "Direct WS session actively receiving Pongs must remain alive"
        );
        drop(alive_handle);
        pong_srv.abort();

        // 3. E2EE session task watchdog must trigger Disconnected + watch shutdown when silent.
        let pub_bytes = kp.public_bytes().expect("pub");
        let priv_bytes = kp.private_bytes().expect("priv");
        let (client_hs, msg1) =
            ClientHandshake::new(&pub_bytes, &secret).expect("client handshake");
        let (_daemon_chan, msg2) =
            orbit_crypto::DaemonHandshake::accept(&priv_bytes, &secret, &msg1)
                .expect("daemon accept");
        let write_chan = client_hs.finalize(&msg2).expect("finalize");
        let (ct_out_tx, mut ct_out_rx) = mpsc::channel::<CiphertextWrite>(16);
        let (_ct_in_tx, ct_in_rx) = mpsc::channel::<Vec<u8>>(16);
        let (shutdown_tx, shutdown_rx) = tokio::sync::watch::channel(false);
        let mut watch_rx = shutdown_rx.clone();

        tokio::spawn(async move {
            while let Some((_ct, receipt)) = ct_out_rx.recv().await {
                if let Some(r) = receipt {
                    let _ = r.send(Ok(()));
                }
            }
        });

        let shutdown_guard = Arc::new(SessionShutdownGuard::new(shutdown_tx.clone()));
        let e2ee_handle = complete_e2ee_session_tasks(
            &host_id,
            write_chan,
            ct_out_tx,
            ct_in_rx,
            None,
            None,
            None,
            shutdown_tx,
            shutdown_rx,
            shutdown_guard,
            Duration::from_millis(60),
            Duration::from_millis(220),
            None,
            "orbit-client-core-test",
        )
        .await
        .expect("complete e2ee tasks");
        let mut e2ee_rx = e2ee_handle.subscribe();
        let e2ee_disc = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                match e2ee_rx.recv().await {
                    Ok(ClientInboundEvent::Disconnected)
                    | Err(broadcast::error::RecvError::Closed) => return true,
                    _ => {}
                }
            }
        })
        .await
        .unwrap_or(false);
        assert!(e2ee_disc, "silent E2EE session must disconnect cleanly");
        let _ = watch_rx.changed().await;
        assert!(
            *watch_rx.borrow(),
            "E2EE liveness watchdog must signal shutdown watch channel"
        );
    }

    async fn spawn_http_503_listener() -> (std::net::SocketAddr, tokio::task::JoinHandle<()>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind rejector");
        let addr = listener.local_addr().expect("addr");
        let task = tokio::spawn(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                tokio::spawn(async move {
                    let mut buf = [0u8; 512];
                    let _ = sock.read(&mut buf).await;
                    let _ = sock
                        .write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n")
                        .await;
                });
            }
        });
        (addr, task)
    }

    #[tokio::test]
    async fn connect_smart_skips_tun_benchmark_endpoints_and_reports_phase_transitions() {
        // Use instant HTTP 503 responders rather than closed ports because Windows Winsock
        // retries TCP SYN for ~2s per closed loopback port before returning WSAECONNREFUSED.
        let (closed_direct_addr, direct_reject_task) = spawn_http_503_listener().await;
        let (closed_relay_addr, relay_reject_task) = spawn_http_503_listener().await;

        let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keygen");
        let host_id = kp.host_id().expect("host_id");

        // 1. With both a TUN fake-IP and a non-TUN unreachable endpoint, Auto emits ConnectingDirect -> ConnectingRelay.
        let profile_with_direct = SavedHostProfile {
            host_id: host_id.clone(),
            hostname: "phase-box".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: closed_direct_addr.port(),
            custom_direct_endpoint: None,
            daemon_pubkey_b64: kp.public_key_b64.clone(),
            direct_endpoints: vec![
                "ws://198.18.0.1:6868/ws".into(),
                format!("ws://{closed_direct_addr}/ws"),
            ],
            relay_url: Some(format!("ws://{closed_relay_addr}")),
            pairing_secret: "secret-phase-test-123456".into(),
            pairing_secret_updated_at_ms: 1,
            mesh_participate: true,
            state: HostConnectionState::Disconnected,
        };
        let phases = Arc::new(std::sync::Mutex::new(Vec::new()));
        let phases_cb = Arc::clone(&phases);
        let start = std::time::Instant::now();
        let err = connect_smart_with_fallback_relays_and_progress(
            &profile_with_direct,
            &[],
            None,
            move |phase| phases_cb.lock().expect("lock").push(phase),
        )
        .await
        .err()
        .expect("unreachable closed ports must fail");
        assert!(!err.is_auth_error());
        assert!(
            start.elapsed() < Duration::from_secs(2),
            "closed endpoints + closed relay must fail fast without TUN hang"
        );
        assert_eq!(
            *phases.lock().expect("lock"),
            vec![
                HostConnectionState::ConnectingDirect,
                HostConnectionState::ConnectingRelay,
            ]
        );

        // 2. When direct_endpoints only contains 198.18.* / 198.19.* TUN IPs, ConnectingDirect is skipped completely.
        let profile_tun_only = SavedHostProfile {
            direct_endpoints: vec![
                "ws://198.18.0.1:6868/ws".into(),
                "ws://198.19.10.2:6868/ws".into(),
            ],
            ..profile_with_direct
        };
        let tun_phases = Arc::new(std::sync::Mutex::new(Vec::new()));
        let tun_phases_cb = Arc::clone(&tun_phases);
        let tun_start = std::time::Instant::now();
        let _ = connect_smart_with_fallback_relays_and_progress(
            &profile_tun_only,
            &[],
            None,
            move |phase| tun_phases_cb.lock().expect("lock").push(phase),
        )
        .await
        .err()
        .expect("closed relay must fail");
        assert!(tun_start.elapsed() < Duration::from_secs(1));
        assert_eq!(
            *tun_phases.lock().expect("lock"),
            vec![HostConnectionState::ConnectingRelay]
        );
        direct_reject_task.abort();
        relay_reject_task.abort();
    }
}

#[cfg(test)]
mod voice_rpc_tests {
    use super::*;
    #[tokio::test]
    async fn concurrent_voice_calls_only_consume_their_own_reply_or_error()
    -> Result<(), Box<dyn std::error::Error>> {
        use orbit_protocol::VoiceApprovalSafety;
        let (session, mut requests) = HostSessionHandle::new_test_channel();
        let id = uuid::Uuid::new_v4();
        let other = uuid::Uuid::new_v4();
        let req = |request_id| WireMessage::ApproveVoicePermission {
            request_id,
            agent_id: "agent".into(),
            permission_request_id: "req".into(),
            confirmed: true,
        };
        let replies = async {
            for _ in 0..2 {
                assert!(requests.recv().await.is_some())
            }
            session.inject_test_wire(WireMessage::RpcError {
                request_id: Some(other),
                code: "other_error".into(),
                message: String::new(),
            });
            session.inject_test_wire(WireMessage::VoicePermissionResult {
                request_id: id,
                safety: VoiceApprovalSafety::RequiresVisualConfirmation,
            });
            Ok::<_, Box<dyn std::error::Error>>(())
        };
        let (a, b, sent) = tokio::join!(
            session.request_voice(req(id)),
            session.request_voice(req(other)),
            replies
        );
        sent?;
        assert!(
            matches!(a?, WireMessage::VoicePermissionResult { request_id, .. } if request_id == id)
        );
        assert_eq!(b.expect_err("correlated daemon error").code, "other_error");
        Ok(())
    }

    #[tokio::test]
    async fn request_by_id_isolated_from_pty_binary_bursts()
    -> Result<(), Box<dyn std::error::Error>> {
        let (session, mut outbound) = HostSessionHandle::new_test_channel();
        let req_id = uuid::Uuid::new_v4();

        let flood_and_reply = async {
            assert!(outbound.recv().await.is_some());
            // Flood 4,000 PTY binary frames (> broadcast buffer size 2048) while RPC is in flight.
            for idx in 0..4_000u32 {
                session.inject_test_terminal(TerminalBinaryFrame::Output {
                    slot: 1,
                    data: format!("pty burst line {idx}\r\n").into_bytes(),
                });
            }
            session.inject_test_wire(WireMessage::FimConfigState {
                request_id: req_id,
                config: orbit_protocol::FimConfig::default(),
            });
        };

        let rpc_fut = session.request_by_id(
            req_id,
            WireMessage::GetFimConfig { request_id: req_id },
            Duration::from_secs(2),
            move |msg| matches!(msg, WireMessage::FimConfigState { request_id: id, .. } if *id == req_id),
        );

        let (rpc_res, ()) = tokio::join!(rpc_fut, flood_and_reply);
        assert!(
            matches!(rpc_res?, WireMessage::FimConfigState { request_id, .. } if request_id == req_id),
            "PTY binary bursts must never lag or fail correlated in-flight RPCs"
        );
        Ok(())
    }

    #[tokio::test]
    async fn dropping_last_host_session_handle_signals_shutdown_without_zombie_leak() {
        let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
        let host_id = kp.host_id().expect("host_id");
        let secret = "orbit-drop-leak-guard-test-secret-0123456789";
        let pk = orbit_crypto::decode_key_32(&kp.public_key_b64).expect("pk");
        let priv_bytes = orbit_crypto::decode_key_32(&kp.private_key_b64).expect("priv");
        let (client_hs, msg1) = orbit_crypto::ClientHandshake::new(&pk, secret).expect("client hs");
        let (_server_chan, msg2) =
            orbit_crypto::DaemonHandshake::accept(&priv_bytes, secret, &msg1)
                .expect("daemon accept");
        let write_chan = client_hs.finalize(&msg2).expect("finalize");

        let (ct_out_tx, mut ct_out_rx) = mpsc::channel::<CiphertextWrite>(16);
        let (_ct_in_tx, ct_in_rx) = mpsc::channel::<Vec<u8>>(16);
        let (shutdown_tx, shutdown_rx) = tokio::sync::watch::channel(false);
        let mut watch_rx = shutdown_rx.clone();
        let shutdown_guard = Arc::new(SessionShutdownGuard::new(shutdown_tx.clone()));

        let handle = complete_e2ee_session_tasks(
            &host_id,
            write_chan,
            ct_out_tx,
            ct_in_rx,
            None,
            None,
            None,
            shutdown_tx,
            shutdown_rx,
            shutdown_guard,
            Duration::from_millis(50),
            Duration::from_secs(30),
            None,
            "orbit-leak-test",
        )
        .await
        .expect("complete e2ee");

        // Consume initial Hello + Ping so channel stays drained
        let _ = tokio::time::timeout(Duration::from_secs(1), ct_out_rx.recv()).await;

        // Dropping one clone while another clone still exists MUST keep the session alive.
        let clone_a = handle.clone();
        drop(clone_a);
        assert!(handle.is_alive());
        assert!(!*watch_rx.borrow());

        // Dropping the last external HostSessionHandle WITHOUT calling `close_gracefully()`
        // MUST immediately signal shutdown and terminate all background tasks (zero zombie loop).
        drop(handle);
        let closed = tokio::time::timeout(Duration::from_secs(1), async {
            if *watch_rx.borrow() {
                return true;
            }
            watch_rx.changed().await.is_ok() && *watch_rx.borrow()
        })
        .await
        .unwrap_or(false);
        assert!(
            closed,
            "dropping last HostSessionHandle must trigger SessionShutdownGuard"
        );

        // Drain any buffered frame and verify ct_out_rx closes once e2ee_writer exits.
        let channel_closed = tokio::time::timeout(Duration::from_secs(2), async {
            while ct_out_rx.recv().await.is_some() {}
            true
        })
        .await
        .unwrap_or(false);
        assert!(
            channel_closed,
            "background e2ee writer and ping tasks must exit cleanly after handle drop"
        );
    }

    #[test]
    fn build_relay_candidates_caps_candidates_and_prefers_modern_over_legacy() {
        let fallbacks: Vec<String> = (1..=10)
            .map(|i| format!("wss://relay-{i}.example.com?ft=tok_{i}"))
            .collect();
        let cands =
            build_relay_candidates(Some("wss://primary.example.com?ft=tok_primary"), &fallbacks);
        assert_eq!(cands.len(), MAX_RELAY_DIAL_CANDIDATES);
        assert_eq!(cands[0], "wss://primary.example.com?ft=tok_primary");
        assert_eq!(cands[1], "wss://relay-1.example.com?ft=tok_1");
        assert_eq!(cands[2], "wss://relay-2.example.com?ft=tok_2");
    }
}
